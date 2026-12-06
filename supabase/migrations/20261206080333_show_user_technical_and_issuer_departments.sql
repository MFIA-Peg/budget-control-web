CREATE OR REPLACE FUNCTION public.budget_v2_user_portal_department_permissions(p_email text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_target uuid; result jsonb;
begin
 if not exists(select 1 from budget_v2.members where user_id=auth.uid() and active and (finance_admin or system_admin)) then
  raise exception 'Finance manager or system administrator permission required' using errcode='42501';
 end if;
 select id into v_target from auth.users where lower(email)=lower(btrim(p_email)) and email_confirmed_at is not null;
 if v_target is null then raise exception 'Verified member not found'; end if;
 select jsonb_build_object(
  'project_manager_departments',coalesce((
   select jsonb_agg(jsonb_build_object('department_id',d.id,'department_name',d.name) order by d.name,d.id)
   from budget_v2.departments d where exists (
    select 1 from budget_v2.orders o join budget_v2.projects p on p.id=o.project_id
    where o.project_manager_id=v_target and (
     d.id=coalesce(o.primary_department_id,p.department_id)
     or exists(select 1 from budget_v2.order_departments od where od.order_id=o.id and od.department_id=d.id)
    )
   )
  ),'[]'::jsonb),
  'po_issuer_departments',coalesce((
   select jsonb_agg(jsonb_build_object('department_id',d.id,'department_name',d.name) order by d.name,d.id)
   from budget_v2.pricing_po_issuers a join budget_v2.departments d on d.id=a.department_id
   where a.user_id=v_target
  ),'[]'::jsonb),
  'budget',coalesce((select jsonb_agg(jsonb_build_object('department_id',d.id,'department_name',d.name,'role_code',coalesce(x.role_code,'restricted'),'can_view',coalesce(x.can_view,false),'can_add',coalesce(x.can_add,false),'can_edit',coalesce(x.can_edit,false),'can_delete',coalesce(x.can_delete,false),'can_review',coalesce(x.can_review,false),'can_final_approve',coalesce(x.can_final_approve,false),'can_export',coalesce(x.can_export,false)) order by d.name) from budget_v2.departments d left join budget_v2.portal_department_permissions x on x.user_id=v_target and x.portal_code='budget' and x.department_id=d.id),'[]'::jsonb),
  'supplier_pricing',coalesce((select jsonb_agg(jsonb_build_object('department_id',d.id,'department_name',d.name,'role_code',coalesce(x.role_code,'restricted'),'can_view',coalesce(x.can_view,false),'can_add',coalesce(x.can_add,false),'can_edit',coalesce(x.can_edit,false),'can_delete',coalesce(x.can_delete,false),'can_review',coalesce(x.can_review,false),'can_final_approve',coalesce(x.can_final_approve,false),'can_export',coalesce(x.can_export,false)) order by d.name) from budget_v2.departments d left join budget_v2.portal_department_permissions x on x.user_id=v_target and x.portal_code='supplier_pricing' and x.department_id=d.id),'[]'::jsonb)
 ) into result;
 return result;
end
$function$;
