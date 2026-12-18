-- Organization membership is not access to any workspace, user, or authority.
create schema workspace_org_private;
revoke all on schema workspace_org_private from public, anon, authenticated;
create table workspace_org_private.company_departments (
 company_id uuid not null references pras_private.companies(id),
 shared_department_id bigint not null references budget_v2.departments(id),
 primary key(company_id,shared_department_id)
);
alter table workspace_org_private.company_departments enable row level security;
revoke all on workspace_org_private.company_departments from public, anon, authenticated;

-- The owner explicitly confirmed these twelve existing Power Energy departments.
do $seed$
declare v_company uuid; added integer;
begin
 select id into strict v_company from budget_v2.shared_companies where code='PEG';
 insert into workspace_org_private.company_departments(company_id,shared_department_id)
  select v_company,id from budget_v2.departments
  where code::text in ('001','002','003','005','006','007','008','009','010','011','012','013');
 get diagnostics added = row_count;
 if added<>12 then raise exception 'Expected twelve confirmed Power Energy departments'; end if;
end $seed$;

create or replace function workspace_admin_impl.budget_v2_tree_read(p_user uuid)
returns jsonb language plpgsql security definer set search_path='' as $fn$
declare target text; nodes jsonb; directory jsonb; active_sections jsonb;
begin
 perform pras_private.require_functional_admin();
 select display_name into target from budget_v2.members
 where user_id=p_user and user_id<>auth.uid() and active and not system_admin and removed_at is null;
 if not found then raise exception 'Invalid target' using errcode='42501'; end if;
 select coalesce(jsonb_agg(path order by path),'[]') into nodes
 from pras_private.central_nodes join pras_private.central_paths using(path) where member=p_user;
 with existing_sections as (
  select company_id,company,department_id,department,jsonb_agg(portal order by portal) as portals
  from pras_private.central_portal_departments group by 1,2,3,4
 ), directory_sections as (
  select m.company_id,c.name company,'org-'||s.id::text department_id,s.name department,'[]'::jsonb portals
  from workspace_org_private.company_departments m
  join budget_v2.shared_companies c on c.id=m.company_id
  join budget_v2.departments s on s.id=m.shared_department_id
  where not exists (
   select from existing_sections p join pras_private.departments d on d.id::text=p.department_id
   where p.company_id=m.company_id and d.shared_id=m.shared_department_id
  )
 )
 select (select coalesce(jsonb_agg(to_jsonb(o) order by company,company_id,department,department_id),'[]') from existing_sections o),
        (select coalesce(jsonb_agg(to_jsonb(o) order by company,company_id,department,department_id),'[]') from directory_sections o)
 into active_sections,directory;
 return pras_private.central_catalog() || jsonb_build_object(
  'name',target,'keys',nodes,'version',md5(nodes::text),'centers',active_sections,'directory_only',directory);
end $fn$;
