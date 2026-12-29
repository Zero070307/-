-- The ledger is part of the same versioned state as students and attendance.
-- No student or attendance rows are replaced during installation.
set local lock_timeout = '5s';
alter table public.app_state_meta add column movements jsonb not null default '[]'::jsonb
  check (jsonb_typeof(movements) = 'array');

-- Compute the opening balance or changes made by a previously cached client.
create function public.studio_balance_changes(incoming jsonb, opening boolean, label text)
returns jsonb language sql volatile security invoker set search_path = '' as $$
  with balances as (
    select s, c->>'type' as course, (c->>'hours')::integer as hours,
           case when opening then 0 else coalesce(old.hours, 0) end as prior
    from jsonb_array_elements(incoming->'students') s
    cross join lateral jsonb_array_elements(s->'courses') c
    left join public.student_courses old
      on old.student_id = s->>'id' and old.course_type = c->>'type'
  )
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', gen_random_uuid()::text, 'studentId', s->>'id', 'studentName', s->>'name',
    'studentNo', coalesce(s->>'studentNo',''), 'className', coalesce(s->>'className',''),
    'course', course, 'before', prior, 'after', hours,
    'kind', case when opening then '初始课时' else '手动调整' end,
    'note', label, 'time', now()
  ) order by s->>'id', course), '[]'::jsonb)
  from balances where hours <> prior;
$$;
revoke all on function public.studio_balance_changes(jsonb,boolean,text) from public, anon, authenticated, service_role;

-- Keep a restorable pre-upgrade copy including the original balances.
insert into public.app_snapshots(state,reason) values(public.current_app_state(),'课时明细上线前');
update public.app_state_meta set movements =
  public.studio_balance_changes(public.current_app_state(),true,'启用明细时的剩余课时')
where singleton;

create or replace function public.current_app_state()
returns jsonb
language sql
stable
set search_path = public
as $$
  select jsonb_build_object(
    'movements', (select movements from public.app_state_meta where singleton),
    'students', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'id', s.id,
        'studentNo', s.student_no,
        'name', s.name,
        'phone', s.phone,
        'className', s.class_name,
        'courses', coalesce((
          select jsonb_agg(jsonb_build_object('type', c.course_type, 'hours', c.hours) order by c.course_type)
          from public.student_courses c where c.student_id = s.id
        ), '[]'::jsonb),
        'note', s.note,
        'createdAt', s.created_at,
        'archived', s.archived
      ) order by s.created_at), '[]'::jsonb)
      from public.students s
    ),
    'history', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'id', h.id,
        'studentId', h.student_id,
        'studentName', h.student_name,
        'className', h.class_name,
        'course', h.course,
        'time', h.attended_at,
        'remainHours', h.remain_hours,
        'note', h.note,
        'archiveName', h.archive_name
      ) order by h.attended_at), '[]'::jsonb)
      from public.attendance_records h
    )
  );
$$;

-- Keep the original transactional replacement routine private.
alter function public.replace_app_state(jsonb) rename to replace_studio_records;
create function public.replace_app_state(p_state jsonb)
returns void language plpgsql security invoker set search_path = '' as $$
declare
  entries jsonb;
begin
  if jsonb_typeof(p_state->'students') is distinct from 'array' or
     jsonb_typeof(p_state->'history') is distinct from 'array' then
    raise exception 'Incomplete studio state';
  end if;
  perform public.replace_studio_records(p_state);
  -- Snapshots made before the ledger existed only contain the original records.
  entries := coalesce(p_state->'movements',
    public.studio_balance_changes(public.current_app_state(),true,'旧版本恢复余额'));
  if jsonb_typeof(entries) is distinct from 'array' then
    raise exception 'Missing hour ledger';
  end if;
  if exists (
    with lines as (
      select item, ord, item->>'studentId' as student_id, item->>'course' as course,
             (item->>'before')::integer as prior, (item->>'after')::integer as balance,
             count(*) over (partition by item->>'id') as copies
      from jsonb_array_elements(entries) with ordinality as x(item,ord)
    ), checked as (
      select *, lag(balance,1,0) over (partition by student_id,course order by ord) as expected,
             row_number() over (partition by student_id,course order by ord desc) as recency
      from lines
    )
    select 1 from checked m
    full join public.student_courses c on m.student_id = c.student_id and m.course = c.course_type
    where (coalesce(m.recency,1) = 1 and c.hours is not null and coalesce(m.balance,0) <> c.hours)
       or (m.ord is not null and (m.copies <> 1 or m.prior is distinct from m.expected
           or m.balance is null or m.balance < 0 or not (m.item ?& array[
             'id','studentId','studentName','studentNo','className','course','kind','time','note','before','after'])
           or jsonb_typeof(m.item->'before') <> 'number' or jsonb_typeof(m.item->'after') <> 'number'
           or exists (select 1 from jsonb_each(m.item) f where f.key in
             ('id','studentId','studentName','studentNo','className','course','kind','time','note')
             and (jsonb_typeof(f.value) <> 'string' or (f.key not in ('studentNo','className','note') and f.value = '""'::jsonb)))
           or not isfinite((m.item->>'time')::timestamptz)))
  ) then raise exception 'Invalid hour ledger or balance mismatch'; end if;
  update public.app_state_meta set movements = entries where singleton;
end;
$$;
revoke all on function public.replace_app_state(jsonb) from public, anon, authenticated, service_role;
revoke all on function public.replace_studio_records(jsonb) from public, anon, authenticated, service_role;

create or replace function public.save_state_with_snapshot(p_state jsonb, p_reason text, p_expected_version bigint)
returns bigint
language plpgsql
security definer
set search_path = public
as $$
declare current_version bigint;
declare previous_entries jsonb;
begin
  select version into current_version from public.app_state_meta where singleton = true for update;
  if current_version is null or current_version is distinct from p_expected_version then
    raise exception 'stale state version';
  end if;
  select movements into previous_entries from public.app_state_meta where singleton;
  if not (p_state ? 'movements') then
    -- An open tab using the previous UI can still submit its normal saves.
    p_state := p_state || jsonb_build_object('movements',previous_entries ||
      public.studio_balance_changes(p_state,false,'旧版页面 · ' || coalesce(p_reason,'更新课时')));
  elsif p_reason is distinct from '导入备份' and exists (
    select 1 from jsonb_array_elements(previous_entries) with ordinality old(item,ord)
    where (p_state->'movements')->(ord::int-1) is distinct from old.item
  ) then
    raise exception 'Previous hour ledger was modified';
  end if;
  insert into public.app_snapshots (state, reason) values (public.current_app_state(), left(coalesce(p_reason, '更新数据'), 120));
  perform public.replace_app_state(p_state);
  update public.app_state_meta set version = current_version + 1, updated_at = now() where singleton = true;
  delete from public.app_snapshots where created_at < now() - interval '30 days';
  return current_version + 1;
end;
$$;

-- Abort installation if the opening entries do not exactly cover the live balances.
do $$
begin
  if not exists (select from public.app_state_meta where singleton)
     or exists (
       with opening as (
         select m->>'studentId' as student_id, m->>'course' as course_type,
                (m->>'after')::integer as hours
         from public.app_state_meta meta cross join lateral jsonb_array_elements(meta.movements) m
         where meta.singleton
       )
       select 1 from opening o full join public.student_courses c using(student_id,course_type)
       where coalesce(c.hours,0) is distinct from coalesce(o.hours,0)
     ) then
    raise exception 'Opening balances do not match';
  end if;
end;
$$;
