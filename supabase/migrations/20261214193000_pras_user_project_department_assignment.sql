CREATE OR REPLACE FUNCTION public.budget_v2_pras_functional_directory()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform pras_private.require_admin();
  return jsonb_build_object(
    'roles',coalesce((select jsonb_agg(to_jsonb(r)-'changed_by'-'changed_at' order by name,id) from pras_private.functional_roles r),'[]'::jsonb),
    'companies',coalesce((select jsonb_agg(jsonb_build_object('id',id,'name',name) order by name,id) from pras_private.companies),'[]'::jsonb),
    'users',coalesce((select jsonb_agg(jsonb_build_object('id',m.user_id,'name',m.display_name,'email',u.email,'pras_access',p.user_id is not null) order by m.display_name,m.user_id)
      from budget_v2.members m left join budget_v2.pras_portal_access p on p.user_id=m.user_id join auth.users u on u.id=m.user_id
      where m.active and m.removed_at is null and not m.system_admin),'[]'::jsonb),
    'departments',coalesce((select jsonb_agg(jsonb_build_object('id',id::text,'name',name) order by name,id) from pras_private.departments),'[]'::jsonb),
    'projects',coalesce((select jsonb_agg(jsonb_build_object('id',p.id::text,'name',p.name,'departments',
      (select coalesce(jsonb_agg(d.department_id::text order by d.department_id),'[]'::jsonb) from (
        select p.department_id union select pd.department_id from pras_private.project_departments pd where pd.project_id=p.id
      ) d where d.department_id is not null)) order by p.name,p.id) from pras_private.projects p),'[]'::jsonb),
    'units',coalesce((select jsonb_agg(jsonb_build_object('id',u.id,'company_id',u.company_id,'name',u.name,'departments',
      coalesce((select jsonb_agg(ud.department_id::text order by ud.department_id) from pras_private.management_unit_departments ud where ud.unit_id=u.id),'[]'::jsonb))
      order by u.name,u.id) from pras_private.management_units u),'[]'::jsonb),
    'requester_departments',coalesce((select jsonb_agg(jsonb_build_object(
      'user_id',r.user_id,'company_id',r.company_id,'department_id',r.department_id::text))
      from pras_private.requester_departments r),'[]'::jsonb),
    'assignments',coalesce((select jsonb_agg(to_jsonb(a)-'changed_by'-'changed_at'
      ||jsonb_build_object('department_id',a.department_id::text,'project_id',a.project_id::text,
        'user_name',m.display_name,'user_email',u.email) order by m.display_name,a.id)
      from pras_private.functional_assignments a join budget_v2.members m on m.user_id=a.user_id
      join auth.users u on u.id=a.user_id),'[]'::jsonb));
end;
$function$;

create function public.budget_v2_pras_save_user_project_assignment(
  p_id uuid,p_user uuid,p_role uuid,p_company uuid,p_department bigint,p_project bigint,p_grant boolean
) returns void language plpgsql security definer set search_path='' as $$
begin
  perform pras_private.require_admin();
  if p_department is null or p_project is null or not pras_private.project_in_department(p_project,p_department) then
    raise exception 'Choose a project linked to the selected department' using errcode='22023';
  end if;
  if not exists(select 1 from pras_private.requester_departments r
      where r.user_id=p_user and r.company_id=p_company and r.department_id=p_department)
    and not exists(select 1 from pras_private.functional_assignments a
      where a.user_id=p_user and a.company_id=p_company and a.project_id is null
        and (a.department_id=p_department or (a.department_id is null and (a.unit_id is null
          or exists(select 1 from pras_private.management_unit_departments ud where ud.unit_id=a.unit_id
            and ud.company_id=a.company_id and ud.department_id=p_department))))) then
    raise exception 'Assign this department to the user before assigning a project' using errcode='22023';
  end if;
  perform public.budget_v2_pras_save_scoped_assignment(p_id,p_user,p_role,p_company,p_department,p_project,p_grant);
end;
$$;
revoke all on function public.budget_v2_pras_save_user_project_assignment(uuid,uuid,uuid,uuid,bigint,bigint,boolean) from public,anon;
grant execute on function public.budget_v2_pras_save_user_project_assignment(uuid,uuid,uuid,uuid,bigint,bigint,boolean) to authenticated;
