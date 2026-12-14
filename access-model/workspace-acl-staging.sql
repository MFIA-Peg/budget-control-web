-- Staging only. Existing portal grants are untouched.
create schema workspace_acl;
revoke all on schema workspace_acl from public, anon, authenticated;

create table workspace_acl.role_catalog (
 portal text not null,
 role text not null,
 label text not null,
 permissions text[] not null,
 primary key (portal, role)
);
insert into workspace_acl.role_catalog values
 ('budget','creator','منشئ بيانات',array['view','add','edit','delete','print','excel_export']),
 ('budget','budget_manager','مدير موازنات',array['view','initial_approval','final_approval','print','excel_export']),
 ('pricing','creator','منشئ',array['view','add','edit','delete','print','excel_export']),
 ('pricing','project_manager','مدير مشروع',array['view','initial_approval']),
 ('pricing','purchasing_manager','مدير مشتريات',array['view','initial_approval']),
 ('pricing','finance_manager','مدير مالي',array['view','final_approval']),
 ('pricing','order_creator','منشئ أوامر شراء موردين',array['view','add','print']),
 ('pras','creator','منشئ',array['view','add','edit','delete']),
 ('pras','department_manager','مدير قسم',array['view','initial_approval']),
 ('pras','project_manager','مدير مشروع',array['view','initial_approval']),
 ('pras','finance_manager','مدير مالي',array['view','initial_approval','final_approval']),
 ('pras','custodian','أمين عهدة نقدية',array['view','add','edit']),
 ('pras','bank_officer','مسؤول بنوك',array['view','add','edit']),
 ('pras','accountant','محاسب',array['view','add','edit']),
 ('pras','final_approver','معتمد نهائي',array['view','final_approval']);

create table workspace_acl.assignment (
 user_id uuid primary key references auth.users(id),
 revision bigint not null default 0,
 tree jsonb not null default '[]',
 changed_by uuid references auth.users(id),
 changed_at timestamptz not null default now()
);
alter table workspace_acl.assignment enable row level security;
alter table workspace_acl.role_catalog enable row level security;

create function workspace_acl.is_admin() returns boolean
language sql stable security invoker set search_path = ''
as $$
 select exists (select 1 from budget_v2.members m
  where m.user_id=auth.uid() and m.active and m.removed_at is null and m.system_admin)
$$;

create function public.workspace_acl_read(p_user uuid) returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare result jsonb;
begin
 if not workspace_acl.is_admin() then raise exception 'Administrator required' using errcode='42501'; end if;
 select jsonb_build_object('revision',a.revision,'tree',a.tree) into result
 from workspace_acl.assignment a where a.user_id=p_user;
 return coalesce(result,jsonb_build_object('revision',0,'tree','[]'::jsonb))
  || jsonb_build_object('roles',(select jsonb_agg(to_jsonb(c) order by c.portal,c.role) from workspace_acl.role_catalog c));
end
$$;

create function public.workspace_acl_save(p_user uuid,p_revision bigint,p_tree jsonb) returns bigint
language plpgsql security definer set search_path = ''
as $$
declare dept jsonb; portal_entry jsonb; role_entry jsonb; dept_id bigint; next_revision bigint;
begin
 if not workspace_acl.is_admin() then raise exception 'Administrator required' using errcode='42501'; end if;
 if not exists(select 1 from budget_v2.members m where m.user_id=p_user and m.active and m.removed_at is null and not m.system_admin) then
  raise exception 'An active non-administrator member is required' using errcode='22023';
 end if;
 if jsonb_typeof(p_tree) is distinct from 'array' then raise exception 'Invalid assignment tree' using errcode='22023'; end if;
 if exists(select 1 from jsonb_array_elements(p_tree) d group by d->>'id' having count(*)>1) then
  raise exception 'Duplicate department' using errcode='22023';
 end if;
 for dept in select value from jsonb_array_elements(p_tree) loop
  dept_id := (dept->>'id')::bigint;
  if not exists(select 1 from budget_v2.departments d where d.id=dept_id)
     or jsonb_typeof(dept->'portals') is distinct from 'array' then
   raise exception 'Invalid department' using errcode='22023';
  end if;
  if exists(select 1 from jsonb_array_elements(dept->'portals') p group by p->>'id' having count(*)>1) then
   raise exception 'Duplicate portal' using errcode='22023';
  end if;
  for portal_entry in select value from jsonb_array_elements(dept->'portals') loop
   if not exists(select 1 from workspace_acl.role_catalog c where c.portal=portal_entry->>'id')
      or jsonb_typeof(portal_entry->'roles') is distinct from 'array' then raise exception 'Invalid portal' using errcode='22023'; end if;
   if exists(select 1 from jsonb_array_elements(portal_entry->'roles') r group by r->>'id' having count(*)>1) then
    raise exception 'Duplicate role' using errcode='22023';
   end if;
   for role_entry in select value from jsonb_array_elements(portal_entry->'roles') loop
    if jsonb_typeof(role_entry->'permissions') is distinct from 'array' then raise exception 'Invalid permissions' using errcode='22023'; end if;
    if not exists(select 1 from workspace_acl.role_catalog c where c.portal=portal_entry->>'id' and c.role=role_entry->>'id'
     and not exists(select 1 from jsonb_array_elements(role_entry->'permissions') p
      where jsonb_typeof(p) <> 'string' or not (p #>> '{}') = any(c.permissions))) then
     raise exception 'Invalid role or permission' using errcode='22023';
    end if;
   end loop;
  end loop;
 end loop;
 insert into workspace_acl.assignment(user_id) values(p_user) on conflict do nothing;
 update workspace_acl.assignment set revision=revision+1, tree=p_tree, changed_by=auth.uid(), changed_at=now()
 where user_id=p_user and revision=p_revision returning revision into next_revision;
 if next_revision is null then raise exception 'Assignments changed. Reopen and retry.' using errcode='40001'; end if;
 return next_revision;
end
$$;

-- Call only with department and actors obtained from the stored business record.
-- This scope check supplements the portal's transaction-level checks.
create function workspace_acl.allows(p_department bigint,p_portal text,p_permission text)
returns boolean language sql stable security definer set search_path = ''
as $$
 select exists (
  select 1 from workspace_acl.assignment a
  join budget_v2.members m on m.user_id=a.user_id and m.active and m.removed_at is null
  cross join lateral jsonb_array_elements(a.tree) d
  cross join lateral jsonb_array_elements(d->'portals') p
  cross join lateral jsonb_array_elements(p->'roles') r
  join workspace_acl.role_catalog c on c.portal=p->>'id' and c.role=r->>'id'
  where a.user_id=auth.uid() and (d->>'id')::bigint=p_department
   and c.portal=p_portal and p_permission=any(c.permissions) and (r->'permissions') ? p_permission
 )
$$;
revoke all on function workspace_acl.is_admin() from public, anon, authenticated;
revoke all on function workspace_acl.allows(bigint,text,text) from public, anon, authenticated;
revoke all on function public.workspace_acl_read(uuid) from public, anon, authenticated;
revoke all on function public.workspace_acl_save(uuid,bigint,jsonb) from public, anon, authenticated;
grant execute on function public.workspace_acl_read(uuid) to authenticated;
grant execute on function public.workspace_acl_save(uuid,bigint,jsonb) to authenticated;
