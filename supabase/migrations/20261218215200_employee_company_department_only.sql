-- Employee profile affiliation only; never an authorization source.
create table workspace_org_private.employee_home_org (
 user_id uuid primary key references budget_v2.members(user_id) on delete cascade,
 company_id uuid not null, shared_department_id bigint not null,
 foreign key(company_id,shared_department_id)
 references workspace_org_private.company_departments(company_id,shared_department_id) on delete restrict
);
revoke all on workspace_org_private.employee_home_org from public,anon,authenticated;

create function public.budget_v2_employee_organization_options()
returns jsonb language plpgsql stable security definer set search_path='' as $f$
declare result jsonb;
begin
 perform budget_v2.require_workspace_system_admin();
 select coalesce(jsonb_agg(q order by q->>'name',q->>'id'),'[]') into result from (
 select jsonb_build_object('id',c.id,'name',c.name,'departments',coalesce((
   select jsonb_agg(jsonb_build_object('id',s.id::text,'name',s.name) order by s.name,s.id)
   from workspace_org_private.company_departments d join budget_v2.departments s on s.id=d.shared_department_id
   where d.company_id=c.id),'[]'::jsonb)) q from budget_v2.shared_companies c
 ) x;
 return result;
end $f$;
revoke all on function public.budget_v2_employee_organization_options() from public,anon;
grant execute on function public.budget_v2_employee_organization_options() to authenticated;

create function public.budget_v2_provision_auth_profile_with_org(
 p_user_id uuid,p_username text,p_address text,p_company_id uuid,p_shared_department_id bigint
) returns void language plpgsql security definer set search_path='' as $f$
begin
 if not exists(select 1 from workspace_org_private.company_departments
   where company_id=p_company_id and shared_department_id=p_shared_department_id) then
   raise exception 'Select a department in the chosen company' using errcode='22023';
 end if;
 perform public.budget_v2_provision_auth_profile(p_user_id,p_username,p_address);
 insert into workspace_org_private.employee_home_org(user_id,company_id,shared_department_id)
 values(p_user_id,p_company_id,p_shared_department_id);
end $f$;
revoke all on function public.budget_v2_provision_auth_profile_with_org(uuid,text,text,uuid,bigint) from public,anon,authenticated;
grant execute on function public.budget_v2_provision_auth_profile_with_org(uuid,text,text,uuid,bigint) to service_role;
