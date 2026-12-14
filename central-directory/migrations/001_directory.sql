begin;

create schema directory_private;
revoke all on schema directory_private from public, anon, authenticated;
grant usage on schema directory_private to authenticated;

-- Administrators are bootstrapped in the independent identity project by its operator.
create table directory_private.administrators (
  user_id uuid primary key references auth.users(id) on delete restrict
);
alter table directory_private.administrators enable row level security;

create function directory_private.active_verified_session()
returns boolean language sql stable security definer set search_path = ''
as $$
  select (select auth.uid()) is not null
    and (select auth.jwt()->>'aal') = 'aal2'
    and exists (
      select 1 from auth.sessions s
      where s.user_id=(select auth.uid())
        and s.id::text=(select auth.jwt()->>'session_id')
        and (s.not_after is null or s.not_after>now())
    )
$$;

create function directory_private.can_administer()
returns boolean language sql stable security definer set search_path = ''
as $$
  select directory_private.active_verified_session()
    and exists (select 1 from directory_private.administrators a where a.user_id=(select auth.uid()))
$$;
revoke all on function directory_private.active_verified_session(), directory_private.can_administer() from public, anon;
grant execute on function directory_private.can_administer() to authenticated;

create table public.directory_members (
  id uuid primary key references auth.users(id) on delete restrict,
  display_name text not null check (length(trim(display_name)) between 1 and 150),
  active boolean not null default true
);

-- Old actor IDs map to independent identities. Historical application records keep their old IDs.
create table public.directory_legacy_identities (
  source text not null check (length(trim(source)) between 1 and 80),
  legacy_user_id uuid not null,
  member_id uuid not null references public.directory_members(id),
  primary key (source,legacy_user_id),
  unique (source,member_id)
);

create table public.directory_portals (
  code text primary key check (code ~ '^[a-z][a-z0-9_]{0,39}$'),
  name text not null
);

create table public.directory_departments (
  id uuid primary key default gen_random_uuid(),
  portal_code text not null references public.directory_portals(code),
  source_catalog text,
  legacy_id bigint,
  name text not null check (length(trim(name)) between 1 and 150),
  check ((source_catalog is null)=(legacy_id is null)),
  unique (portal_code,id),
  unique (portal_code,source_catalog,legacy_id)
);

create table public.directory_projects (
  id uuid primary key default gen_random_uuid(),
  portal_code text not null references public.directory_portals(code),
  source_catalog text,
  legacy_id bigint,
  name text not null check (length(trim(name)) between 1 and 150),
  check ((source_catalog is null)=(legacy_id is null)),
  unique (portal_code,id),
  unique (portal_code,source_catalog,legacy_id)
);

create table public.directory_project_departments (
  portal_code text not null,
  project_id uuid not null,
  department_id uuid not null,
  primary key (portal_code,project_id,department_id),
  foreign key (portal_code,project_id) references public.directory_projects(portal_code,id),
  foreign key (portal_code,department_id) references public.directory_departments(portal_code,id)
);

create table public.directory_portal_access (
  member_id uuid not null references public.directory_members(id),
  portal_code text not null references public.directory_portals(code),
  enabled boolean not null default true,
  primary key (member_id,portal_code)
);

create table public.directory_department_access (
  member_id uuid not null,
  portal_code text not null,
  department_id uuid not null,
  primary key (member_id,portal_code,department_id),
  foreign key (member_id,portal_code) references public.directory_portal_access(member_id,portal_code),
  foreign key (portal_code,department_id) references public.directory_departments(portal_code,id)
);

create table public.directory_project_access (
  member_id uuid not null,
  portal_code text not null,
  department_id uuid not null,
  project_id uuid not null,
  primary key (member_id,portal_code,department_id,project_id),
  foreign key (member_id,portal_code,department_id)
    references public.directory_department_access(member_id,portal_code,department_id),
  foreign key (portal_code,project_id,department_id)
    references public.directory_project_departments(portal_code,project_id,department_id)
);

-- Each existing application's permission vocabulary must be reconciled before granting live access.
create table public.directory_portal_permissions (
  member_id uuid not null,
  portal_code text not null,
  permission_key text not null check (permission_key ~ '^[a-z][a-z0-9_.-]{0,79}$'),
  primary key (member_id,portal_code,permission_key),
  foreign key (member_id,portal_code) references public.directory_portal_access(member_id,portal_code)
);

create table public.directory_department_permissions (
  member_id uuid not null,
  portal_code text not null,
  department_id uuid not null,
  permission_key text not null check (permission_key ~ '^[a-z][a-z0-9_.-]{0,79}$'),
  primary key (member_id,portal_code,department_id,permission_key),
  foreign key (member_id,portal_code,department_id)
    references public.directory_department_access(member_id,portal_code,department_id)
);

create table public.directory_project_permissions (
  member_id uuid not null,
  portal_code text not null,
  department_id uuid not null,
  project_id uuid not null,
  permission_key text not null check (permission_key ~ '^[a-z][a-z0-9_.-]{0,79}$'),
  primary key (member_id,portal_code,department_id,project_id,permission_key),
  foreign key (member_id,portal_code,department_id,project_id)
    references public.directory_project_access(member_id,portal_code,department_id,project_id)
);

do $guard$
declare name text;
begin
  foreach name in array array[
    'directory_members','directory_legacy_identities','directory_portals','directory_departments',
    'directory_projects','directory_project_departments','directory_portal_access',
    'directory_department_access','directory_project_access','directory_portal_permissions',
    'directory_department_permissions','directory_project_permissions'
  ] loop
    execute format('alter table public.%I enable row level security', name);
    execute format('revoke all on public.%I from public, anon, authenticated', name);
    execute format('grant select, insert, update, delete on public.%I to authenticated', name);
    execute format(
      'create policy directory_admin on public.%I to authenticated using ((select directory_private.can_administer())) with check ((select directory_private.can_administer()))',
      name
    );
  end loop;
end
$guard$;

-- Applications can read only the signed-in member's current access for the requested portal.
create function directory_private.my_portal_access(p_portal text)
returns jsonb language sql stable security definer set search_path = ''
as $$
  select coalesce((
    select jsonb_build_object(
      'member_id',m.id,
      'enabled',true,
      'permissions',coalesce((select jsonb_agg(p.permission_key order by p.permission_key)
        from public.directory_portal_permissions p where p.member_id=m.id and p.portal_code=a.portal_code),'[]'::jsonb),
      'departments',coalesce((select jsonb_agg(d.department_id order by d.department_id)
        from public.directory_department_access d where d.member_id=m.id and d.portal_code=a.portal_code),'[]'::jsonb),
      'department_permissions',coalesce((select jsonb_agg(jsonb_build_object(
        'department_id',d.department_id,'permission',d.permission_key) order by d.department_id,d.permission_key)
        from public.directory_department_permissions d where d.member_id=m.id and d.portal_code=a.portal_code),'[]'::jsonb),
      'projects',coalesce((select jsonb_agg(jsonb_build_object('project_id',p.project_id,'department_id',p.department_id) order by p.department_id,p.project_id)
        from public.directory_project_access p where p.member_id=m.id and p.portal_code=a.portal_code),'[]'::jsonb),
      'project_permissions',coalesce((select jsonb_agg(jsonb_build_object(
        'project_id',p.project_id,'department_id',p.department_id,'permission',p.permission_key)
        order by p.department_id,p.project_id,p.permission_key)
        from public.directory_project_permissions p where p.member_id=m.id and p.portal_code=a.portal_code),'[]'::jsonb)
    )
    from public.directory_members m
    join public.directory_portal_access a on a.member_id=m.id
    where m.id=(select auth.uid()) and m.active and a.enabled and a.portal_code=p_portal
      and directory_private.active_verified_session()
  ),jsonb_build_object('enabled',false))
$$;
revoke all on function directory_private.my_portal_access(text) from public, anon;
grant execute on function directory_private.my_portal_access(text) to authenticated;

create function public.directory_my_portal_access(p_portal text)
returns jsonb language sql stable security invoker set search_path = ''
as $$ select directory_private.my_portal_access(p_portal) $$;
revoke all on function public.directory_my_portal_access(text) from public, anon;
grant execute on function public.directory_my_portal_access(text) to authenticated;

insert into public.directory_portals(code,name) values
  ('budget','Project Budgeting'),
  ('supplier_pricing','Supplier Pricing'),
  ('pras','Payments Management');

commit;
