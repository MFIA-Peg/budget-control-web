BEGIN;
CREATE OR REPLACE FUNCTION workspace_org_private.finance_solo_eligible_bounded(p_actor uuid,p_company uuid) RETURNS boolean LANGUAGE sql STABLE SET search_path='' AS $f$
SELECT EXISTS(
 SELECT 1 FROM workspace_org_private.employee_home_org h JOIN budget_v2.members m ON m.user_id=h.user_id
 WHERE h.user_id=p_actor AND h.company_id=p_company AND m.active AND NOT m.system_admin AND m.removed_at IS NULL
 AND NOT EXISTS(SELECT 1 FROM pras_private.master_user_grants g WHERE g.member=p_actor AND g.enabled)
 AND EXISTS(
  SELECT 1 FROM workspace_org_private.pricing_assignment_grants a
   JOIN workspace_org_private.company_departments l ON l.company_id=a.company_id AND l.shared_department_id=a.shared_department_id
   JOIN budget_v2.shared_companies c ON c.id=l.company_id JOIN budget_v2.departments d ON d.id=l.shared_department_id
   WHERE a.member=p_actor AND a.company_id=p_company AND a.role_code='approver' AND a.permission_code='approve'
   AND coalesce(((workspace_org_private.pricing_assignment_catalog()->'roles'->'approver')-0) ? 'approve',false)
 )
 AND NOT EXISTS (
   SELECT 1 FROM (VALUES ('budget','approver'),('pras','finance')) AS x(portal,role)
   WHERE NOT EXISTS(
    SELECT 1 FROM pras_private.central_nodes n
    WHERE n.member=p_actor AND split_part(n.path,'/',1)=p_company::text
      AND n.path=concat_ws('/',p_company,split_part(n.path,'/',2),x.portal,x.role,'approve')
      AND coalesce((((pras_private.central_catalog()->'catalog'->x.portal->'roles'->x.role)-0) ? 'approve'),false)
      AND EXISTS(SELECT 1 FROM pras_private.central_portal_departments c WHERE c.company_id=p_company AND c.portal=x.portal AND c.department_id=split_part(n.path,'/',2))
      AND NOT EXISTS(SELECT 1 FROM generate_series(1,4) i WHERE NOT EXISTS(
       SELECT 1 FROM pras_private.central_nodes parent WHERE parent.member=n.member AND parent.path=array_to_string((string_to_array(n.path,'/'))[1:i],'/')))
   )
 )
)
$f$;
REVOKE ALL ON FUNCTION workspace_org_private.finance_solo_eligible_bounded(uuid,uuid) FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION workspace_org_private.finance_solo_allowed(p_company uuid, p_actor uuid)
 RETURNS boolean
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
BEGIN
 IF p_actor IS NULL OR p_actor IS DISTINCT FROM auth.uid() OR p_company IS NULL THEN RETURN false; END IF;
 -- An ordinary user without this explicit grant must not evaluate the remaining expensive eligibility tree.
 IF NOT EXISTS (SELECT 1 FROM workspace_org_private.finance_solo_grants g WHERE g.member=p_actor AND g.company_id=p_company AND g.enabled) THEN RETURN false; END IF;
 IF auth.jwt()->>'aal' IS DISTINCT FROM 'aal2' THEN RETURN false; END IF;
 IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(CASE WHEN jsonb_typeof(auth.jwt()->'amr')='array' THEN auth.jwt()->'amr' ELSE '[]'::jsonb END) a WHERE a->>'method' IN ('totp','mfa/totp')) THEN RETURN false; END IF;
 IF NOT EXISTS (SELECT 1 FROM auth.sessions s JOIN auth.users u ON u.id=s.user_id WHERE s.id::text=lower(coalesce(auth.jwt()->>'session_id','')) AND s.user_id=p_actor AND (s.not_after IS NULL OR s.not_after>now()) AND u.raw_app_meta_data->>'workspace_first_login_pending' IS DISTINCT FROM 'true') THEN RETURN false; END IF;
 RETURN workspace_org_private.finance_solo_eligible_bounded(p_actor,p_company);
END $function$
;
CREATE OR REPLACE FUNCTION workspace_org_private.finance_solo_any() RETURNS boolean LANGUAGE sql STABLE SET search_path='' AS $f$ SELECT EXISTS(SELECT FROM workspace_org_private.finance_solo_grants g WHERE g.member=auth.uid() AND g.enabled AND workspace_org_private.finance_solo_allowed(g.company_id,g.member)) $f$;
CREATE OR REPLACE VIEW pras_private.central_effective AS WITH service_links AS MATERIALIZED (
 SELECT p.*,project_budget_live.workflow_company_department(p.service_company_id,'finance') AS source_finance,
 project_budget_live.workflow_company_department(p.service_company_id,'procurement') AS source_procurement
 FROM workspace_org_private.company_business_profile p WHERE p.service_company_id IS NOT NULL
 ) SELECT group_central_local.member,
    group_central_local.path,
    group_central_local.company_id,
    group_central_local.department_id,
    group_central_local.portal
   FROM workspace_org_private.group_central_local
UNION
 SELECT e.member,
    concat_ws('/'::text, p.company_id, d.id, e.portal,
        CASE
            WHEN ((e.portal = 'pras'::text) AND (split_part(e.path, '/'::text, 4) = 'manager'::text) AND (source.shared_id = p.source_procurement)) THEN 'procurement'::text
            ELSE split_part(e.path, '/'::text, 4)
        END, split_part(e.path, '/'::text, 5)) AS path,
    p.company_id,
    (d.id)::text AS department_id,
    e.portal
   FROM (((((workspace_org_private.group_central_local e
     JOIN service_links p ON ((p.service_company_id = e.company_id)))
     JOIN pras_private.departments source ON (((source.id)::text = e.department_id)))
     JOIN workspace_org_private.company_departments l ON ((l.company_id = p.company_id)))
     JOIN pras_private.departments d ON ((d.shared_id = l.shared_department_id)))
     JOIN pras_private.central_paths valid ON (((valid.depth = 5) AND (valid.path = concat_ws('/'::text, p.company_id, d.id, e.portal,
        CASE
            WHEN ((e.portal = 'pras'::text) AND (split_part(e.path, '/'::text, 4) = 'manager'::text) AND (source.shared_id = p.source_procurement)) THEN 'procurement'::text
            ELSE split_part(e.path, '/'::text, 4)
        END, split_part(e.path, '/'::text, 5))))))
  WHERE (((source.shared_id = p.source_finance) AND (((e.portal = 'budget'::text) AND (split_part(e.path, '/'::text, 4) = ANY (ARRAY['entry'::text, 'approver'::text, 'actuals'::text, 'report'::text]))) OR ((e.portal = 'pras'::text) AND (split_part(e.path, '/'::text, 4) = ANY (ARRAY['finance'::text, 'bank'::text, 'treasury'::text, 'accounting'::text, 'report'::text]))))) OR ((source.shared_id = p.source_procurement) AND (((e.portal = 'budget'::text) AND (split_part(e.path, '/'::text, 4) = ANY (ARRAY['controller'::text, 'entry'::text, 'procurement_manager'::text, 'actuals'::text, 'report'::text]))) OR ((e.portal = 'pras'::text) AND ((split_part(e.path, '/'::text, 4) = ANY (ARRAY['creator'::text, 'procurement'::text, 'report'::text])) OR ((split_part(e.path, '/'::text, 4) = 'manager'::text) AND (split_part(e.path, '/'::text, 5) = 'review'::text)))))));
CREATE OR REPLACE VIEW workspace_org_private.pricing_effective_assignments AS WITH service_links AS MATERIALIZED (
 SELECT p.*,project_budget_live.workflow_company_department(p.service_company_id,'finance') AS source_finance,
 project_budget_live.workflow_company_department(p.service_company_id,'procurement') AS source_procurement
 FROM workspace_org_private.company_business_profile p WHERE p.service_company_id IS NOT NULL
 ) SELECT group_pricing_local.member,
    group_pricing_local.company_id,
    group_pricing_local.department_id,
    group_pricing_local.path,
    group_pricing_local.role_code,
    group_pricing_local.permission_code,
    group_pricing_local.company,
    group_pricing_local.department
   FROM workspace_org_private.group_pricing_local
UNION
 SELECT e.member,
    p.company_id,
    d.id AS department_id,
    concat_ws('/'::text, p.company_id, d.id, 'pricing', e.role_code, e.permission_code) AS path,
    e.role_code,
    e.permission_code,
    c.name AS company,
    d.name AS department
   FROM ((((workspace_org_private.group_pricing_local e
     JOIN service_links p ON ((p.service_company_id = e.company_id)))
     JOIN workspace_org_private.company_departments l ON ((l.company_id = p.company_id)))
     JOIN budget_v2.departments d ON ((d.id = l.shared_department_id)))
     JOIN pras_private.companies c ON ((c.id = p.company_id)))
  WHERE (((e.department_id = p.source_finance) AND (e.role_code = 'approver'::text) AND (e.permission_code = ANY (ARRAY['approve'::text, 'return'::text, 'read'::text, 'export'::text]))) OR ((e.department_id = p.source_procurement) AND (((e.role_code = 'entry'::text) AND (e.permission_code = ANY (ARRAY['add'::text, 'edit'::text, 'delete'::text, 'submit'::text, 'issue'::text, 'read'::text, 'export'::text]))) OR ((d.id = p.service_anchor_department_id) AND (e.role_code = 'reviewer'::text) AND (e.permission_code = ANY (ARRAY['review'::text, 'return'::text, 'read'::text, 'export'::text]))))));

CREATE OR REPLACE FUNCTION workspace_org_private.pricing_access_from_verified_assignments(assigned jsonb) RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path='' AS $f$
DECLARE v_review boolean;v_approve boolean;v_add boolean;v_edit boolean;v_issue boolean;v_submit boolean;v_solo boolean;
BEGIN
 SELECT coalesce(bool_or(a.role_code='reviewer' AND a.permission_code='review'),false),
 coalesce(bool_or(a.role_code='approver' AND a.permission_code='approve'),false),
 coalesce(bool_or(a.role_code='entry' AND a.permission_code='add'),false),
 coalesce(bool_or(a.role_code='entry' AND a.permission_code='edit'),false),
 coalesce(bool_or(a.role_code='entry' AND a.permission_code='issue'),false),
 coalesce(bool_or(a.role_code='entry' AND a.permission_code='submit'),false)
 INTO v_review,v_approve,v_add,v_edit,v_issue,v_submit
 FROM jsonb_to_recordset(coalesce(assigned,'[]')) a(department_id bigint,role_code text,permission_code text)
 WHERE EXISTS(SELECT 1 FROM pras_private.departments d WHERE d.shared_id=a.department_id);
 v_solo:=workspace_org_private.finance_solo_any();
 RETURN jsonb_build_object('can_enter',v_review OR v_approve OR v_add OR v_edit OR v_submit,'can_manage',false,'pricing_admin',false,'scoped_assignment',true,
 'scoped_technical',(assigned @> '[{"portal":"pricing","role_code":"reviewer","permission_code":"technical_review"}]'::jsonb OR assigned @> '[{"portal":"pricing","role_code":"project_manager","permission_code":"technical_review"}]'::jsonb),
 'scoped_finance_return',assigned @> '[{"portal":"pricing","role_code":"approver","permission_code":"return"}]'::jsonb,
 'can_approve',v_approve,'workflow_supervisor',false,'finance_solo_mode',v_solo,'scoped_review',v_review,'scoped_finance',v_approve,'scoped_issue',v_issue,
 'permissions',jsonb_build_object('can_enter',v_add OR v_edit OR v_submit,'can_read',v_solo,'can_submit',v_submit,'can_review',v_review,'can_add',v_add,'can_edit',v_edit,'can_delete',false,'can_approve',v_approve,'can_issue',v_issue));
END $f$;
REVOKE ALL ON FUNCTION workspace_org_private.pricing_access_from_verified_assignments(jsonb) FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.budget_v2_pricing_access()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_admin boolean;v_manage boolean;v_member boolean;v_global_enter boolean;v_global_review boolean;v_global_approve boolean;v_global_add boolean;v_global_edit boolean;v_global_delete boolean;v_read boolean;v_enter boolean;v_submit boolean;v_review boolean;v_approve boolean;v_add boolean;v_edit boolean;v_delete boolean;v_issue boolean;v_scoped_submit boolean;
begin
 IF workspace_org_private.pricing_uses_scoped_roles() THEN
 RETURN workspace_org_private.pricing_access_from_verified_assignments(public.budget_v2_my_pricing_assignments());
 end if;
 select exists(select 1 from budget_v2.members where user_id=auth.uid() and active and system_admin),
        exists(select 1 from budget_v2.members where user_id=auth.uid() and active and (finance_admin or system_admin)),
        exists(select 1 from budget_v2.pricing_members where user_id=auth.uid() and active and can_read),
        exists(select 1 from budget_v2.pricing_members where user_id=auth.uid() and active and can_enter),
        exists(select 1 from budget_v2.pricing_members where user_id=auth.uid() and active and can_review),
        exists(select 1 from budget_v2.pricing_members where user_id=auth.uid() and active and can_approve),
        exists(select 1 from budget_v2.pricing_members where user_id=auth.uid() and active and can_add),
        exists(select 1 from budget_v2.pricing_members where user_id=auth.uid() and active and can_edit),
        exists(select 1 from budget_v2.pricing_members where user_id=auth.uid() and active and can_delete)
 into v_admin,v_manage,v_member,v_global_enter,v_global_review,v_global_approve,v_global_add,v_global_edit,v_global_delete;
 v_read:=v_admin or (v_member and exists(select 1 from budget_v2.member_department_access where user_id=auth.uid() and can_view));
 v_enter:=v_admin or (v_member and v_global_enter and exists(select 1 from budget_v2.member_department_access where user_id=auth.uid() and can_view and (can_add or can_edit)));
 v_submit:=v_admin or (v_member and v_global_add and exists(select 1 from budget_v2.member_department_access where user_id=auth.uid() and role_code='data_entry' and (can_add or can_edit)));
 v_review:=v_admin or (v_member and v_global_review and exists(select 1 from budget_v2.member_department_access where user_id=auth.uid() and role_code='reviewer' and can_review));
 v_approve:=v_admin or (v_member and v_global_approve and exists(select 1 from budget_v2.member_department_access where user_id=auth.uid() and role_code='final_approver' and can_final_approve));
 v_add:=v_admin or (v_member and v_global_add and exists(select 1 from budget_v2.member_department_access where user_id=auth.uid() and can_add));
 v_edit:=v_admin or (v_member and v_global_edit and exists(select 1 from budget_v2.member_department_access where user_id=auth.uid() and can_edit));
 v_delete:=v_admin or (v_member and v_global_delete and exists(select 1 from budget_v2.member_department_access where user_id=auth.uid() and can_delete));
 return jsonb_build_object('can_enter',v_read or v_admin,'can_manage',v_manage,'pricing_admin',v_admin,'can_approve',v_approve,
  'workflow_supervisor',budget_v2.pricing_workflow_supervisor(auth.uid()),
  'permissions',jsonb_build_object('can_enter',v_enter,'can_read',v_read,'can_submit',v_submit,'can_review',v_review,'can_add',v_add,'can_edit',v_edit,'can_delete',v_delete,'can_approve',v_approve));
end
$function$
;
CREATE OR REPLACE FUNCTION public.budget_v2_workspace_home_discovery()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare pricing jsonb:='{"can_enter":false}'; assigned jsonb:='[]'; legacy_shared boolean:=false; scoped_shared jsonb:='false'; pm boolean:=false; issuer boolean:=false; pras boolean:=false; budget boolean:=false; monitor boolean:=false;
begin
 perform budget_v2.require_operations_identity();
 begin assigned:=public.budget_v2_my_pricing_assignments(); exception when others then null; end;
 begin IF workspace_org_private.pricing_uses_scoped_roles() THEN pricing:=workspace_org_private.pricing_access_from_verified_assignments(assigned); ELSE pricing:=public.budget_v2_pricing_access(); END IF; exception when others then null; end;
 begin legacy_shared:=public.budget_v2_shared_history_access(); exception when others then null; end;
 begin scoped_shared:=public.budget_v2_scoped_shared_data('access'); exception when others then null; end;
 begin pm:=public.budget_v2_pricing_project_manager_access(); exception when others then null; end;
 begin IF workspace_org_private.pricing_uses_scoped_roles() THEN issuer:=coalesce((pricing->>'scoped_issue')::boolean,false); ELSE issuer:=public.budget_v2_pricing_line_inbox_access(); END IF; exception when others then null; end;
 begin pras:=public.budget_v2_pras_access(); exception when others then null; end;
 begin perform project_budget_live.workflow_actor_session();budget:=true; exception when others then null; end;
 begin monitor:=public.budget_v2_workflow_monitoring_access(); exception when others then null; end;
 return jsonb_build_array(pricing,assigned,legacy_shared,scoped_shared,pm,issuer,pras,budget,monitor);
end $function$
;
CREATE OR REPLACE FUNCTION public.budget_v2_access()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select jsonb_build_object(
  'active_account',exists(select 1 from budget_v2.members m where m.user_id=auth.uid() and m.active and m.removed_at is null),
  'finance_admin',coalesce((select finance_admin from budget_v2.members where user_id=auth.uid() and active),false),
  'system_admin',coalesce((select system_admin from budget_v2.members where user_id=auth.uid() and active),false),
  'role_code',coalesce((select case
   when finance_admin or system_admin then 'finance_admin'
   when exists(select 1 from budget_v2.portal_department_permissions a where a.user_id=m.user_id and a.portal_code='budget' and (a.can_add or a.can_edit)) then 'data_entry'
   when exists(select 1 from budget_v2.portal_department_permissions a where a.user_id=m.user_id and a.portal_code='budget' and a.can_review) then 'reviewer'
   when exists(select 1 from budget_v2.portal_department_permissions a where a.user_id=m.user_id and a.portal_code='budget' and a.can_final_approve) then 'approver'
   when exists(select 1 from budget_v2.portal_department_permissions a where a.user_id=m.user_id and a.portal_code='budget' and a.can_view) then 'report_viewer'
   else role_code end from budget_v2.members m where user_id=auth.uid() and active),'restricted'),
  'can_view',exists(select 1 from budget_v2.members m where user_id=auth.uid() and active and (finance_admin or system_admin or exists(select 1 from budget_v2.portal_department_permissions a where a.user_id=m.user_id and a.portal_code='budget' and a.can_view))),
  'can_input',exists(select 1 from budget_v2.members m where user_id=auth.uid() and active and (finance_admin or system_admin or exists(select 1 from budget_v2.portal_department_permissions a where a.user_id=m.user_id and a.portal_code='budget' and (a.can_add or a.can_edit)))),
  'can_review',exists(select 1 from budget_v2.members m where user_id=auth.uid() and active and (finance_admin or system_admin or exists(select 1 from budget_v2.portal_department_permissions a where a.user_id=m.user_id and a.portal_code='budget' and a.can_review))),
  'can_approve',exists(select 1 from budget_v2.members m where user_id=auth.uid() and active and (finance_admin or system_admin or exists(select 1 from budget_v2.portal_department_permissions a where a.user_id=m.user_id and a.portal_code='budget' and a.can_final_approve))),
  'can_report',exists(select 1 from budget_v2.members m where user_id=auth.uid() and active and (finance_admin or system_admin or exists(select 1 from budget_v2.portal_department_permissions a where a.user_id=m.user_id and a.portal_code='budget' and a.can_export)))
 );
$function$
;
CREATE OR REPLACE FUNCTION public.project_budget_home_access() RETURNS boolean LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $f$
BEGIN
 PERFORM budget_v2.require_operations_identity();
 PERFORM project_budget_live.workflow_actor_session();
 RETURN true;
EXCEPTION WHEN insufficient_privilege THEN RETURN false;
END $f$;
REVOKE ALL ON FUNCTION public.project_budget_home_access() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.project_budget_home_access() TO authenticated;
COMMIT;
