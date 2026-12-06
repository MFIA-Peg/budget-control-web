create or replace function public.budget_v2_new_project_manager_options()
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
 if not exists (select 1 from budget_v2.members where user_id=auth.uid() and active and system_admin) then
  raise exception 'System Administrator access required' using errcode='42501';
 end if;

 return coalesce((
  select jsonb_agg(jsonb_build_object('id',m.user_id,'name',m.display_name) order by m.display_name,m.user_id)
  from budget_v2.members m
  where budget_v2.pricing_project_manager_eligible(m.user_id)
    and exists (select 1 from budget_v2.pricing_project_managers a where a.user_id=m.user_id)
 ),'[]'::jsonb);
end;
$$;

create or replace function public.budget_v2_create_project_with_manager(p_source text, p_data jsonb)
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
 manager uuid;
 project bigint;
 values_without_manager jsonb;
begin
 if not exists (select 1 from budget_v2.members where user_id=auth.uid() and active and system_admin) then
  raise exception 'System Administrator access required' using errcode='42501';
 end if;
 if p_source is null or p_source not in ('budget','shared') or jsonb_typeof(p_data) is distinct from 'object'
    or nullif(p_data->>'id','') is not null then
  raise exception 'Invalid new project details';
 end if;

 manager:=nullif(p_data->>'project_manager_id','')::uuid;
 if manager is null or not (public.budget_v2_new_project_manager_options() @> jsonb_build_array(jsonb_build_object('id',manager))) then
  raise exception 'Select an active user already assigned as Project Manager';
 end if;
 values_without_manager:=p_data-'project_manager_id'-'id';
 if p_source='shared' then
  project:=public.budget_v2_shared_save_record('projects',null,values_without_manager);
 else
  project:=public.budget_v2_save_catalog('project',values_without_manager);
 end if;

 perform public.budget_v2_pricing_project_manager_permissions(manager,project,true);
 return project;
end;
$$;

revoke all on function public.budget_v2_new_project_manager_options() from public, anon;
revoke all on function public.budget_v2_create_project_with_manager(text,jsonb) from public, anon;
grant execute on function public.budget_v2_new_project_manager_options() to authenticated;
grant execute on function public.budget_v2_create_project_with_manager(text,jsonb) to authenticated;
