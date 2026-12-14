CREATE OR REPLACE FUNCTION public.budget_v2_pras_beneficiary_role_settings(p_company_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform pras_private.require_admin();
  return jsonb_build_object(
    'roles',coalesce((select jsonb_agg(jsonb_build_object(
      'user_id',r.user_id,'name',m.display_name,'role',r.role_code,'active',m.active and m.removed_at is null and (
        m.system_admin or exists(select 1 from budget_v2.pras_portal_access p where p.user_id=r.user_id)
      )
    ) order by m.display_name) from pras_private.beneficiary_review_roles r
      join budget_v2.members m on m.user_id=r.user_id where r.company_id=p_company_id),'[]'::jsonb),
    'requests','[]'::jsonb
  );
end;
$function$;
