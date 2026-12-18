-- Existing employee profile affiliation only. This never changes authority.
create function public.budget_v2_employee_home_read(p_user uuid)
returns jsonb language plpgsql stable security definer set search_path='' as $f$
declare home jsonb;
begin
 perform budget_v2.require_workspace_system_admin();
 if not exists(select 1 from budget_v2.members m where m.user_id=p_user and m.active and m.removed_at is null)
 then raise exception 'Employee profile unavailable' using errcode='42501';end if;
 select jsonb_build_object('company_id',h.company_id,'department_id',h.shared_department_id::text) into home
 from workspace_org_private.employee_home_org h where h.user_id=p_user;
 return jsonb_build_object('home',home,'choices',public.budget_v2_employee_organization_options());
end
$f$;
revoke all on function public.budget_v2_employee_home_read(uuid) from public,anon;
grant execute on function public.budget_v2_employee_home_read(uuid) to authenticated;

create function public.budget_v2_employee_home_save(
 p_user uuid,p_company uuid,p_department bigint,p_expected_company uuid,p_expected_department bigint
) returns jsonb language plpgsql security definer set search_path='' as $f$
declare old_company uuid; old_department bigint;
begin
 perform budget_v2.require_workspace_system_admin();
 perform 1 from budget_v2.members where user_id=p_user and active and not system_admin and removed_at is null for update;
 if not found then raise exception 'Employee profile unavailable' using errcode='42501';end if;
 select h.company_id,h.shared_department_id into old_company,old_department
 from workspace_org_private.employee_home_org h where h.user_id=p_user for update;
 if old_company is distinct from p_expected_company or old_department is distinct from p_expected_department then
  raise exception 'Company or department changed. Reopen Edit User before saving.' using errcode='40001';end if;
 if p_company is null or p_department is null or not exists(
  select 1 from workspace_org_private.company_departments d where d.company_id=p_company and d.shared_department_id=p_department) then
  raise exception 'Select a department in the chosen company.' using errcode='22023';end if;
 insert into workspace_org_private.employee_home_org(user_id,company_id,shared_department_id)
 values(p_user,p_company,p_department) on conflict(user_id) do update
 set company_id=excluded.company_id,shared_department_id=excluded.shared_department_id;
 return jsonb_build_object('company_id',p_company,'department_id',p_department::text);
end
$f$;
revoke all on function public.budget_v2_employee_home_save(uuid,uuid,bigint,uuid,bigint) from public,anon;
grant execute on function public.budget_v2_employee_home_save(uuid,uuid,bigint,uuid,bigint) to authenticated;
