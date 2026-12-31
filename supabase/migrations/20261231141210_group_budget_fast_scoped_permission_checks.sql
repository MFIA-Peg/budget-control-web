BEGIN;
-- Bounded authorization lookups. The role predicates mirror the existing
-- central path rules without expanding the large effective-permission view
-- for each department, customer and project catalog row.
CREATE OR REPLACE FUNCTION project_budget_live.controller_allowed(p_company uuid)
RETURNS boolean LANGUAGE sql STABLE SET search_path='' AS $f$
 WITH scope AS (
 SELECT p_company company_id,false shared
 UNION ALL
 SELECT p.service_company_id,true FROM workspace_org_private.company_business_profile p
 JOIN workspace_org_private.company_business_profile parent ON parent.company_id=p.service_company_id AND parent.service_company_id IS NULL
 WHERE p.company_id=p_company
 )
 SELECT EXISTS(
 SELECT 1 FROM scope s
 JOIN workspace_org_private.employee_home_org h ON h.company_id=s.company_id AND h.user_id=auth.uid()
 JOIN budget_v2.members m ON m.user_id=h.user_id AND m.active AND NOT m.system_admin AND m.removed_at IS NULL
 JOIN workspace_org_private.company_departments l ON l.company_id=h.company_id AND l.shared_department_id=h.shared_department_id
 JOIN pras_private.departments d ON d.shared_id=h.shared_department_id
 JOIN pras_private.central_nodes n ON n.member=h.user_id AND n.path=concat_ws('/',h.company_id,d.id,'budget','controller','manage_company')
 WHERE (NOT s.shared OR h.shared_department_id=project_budget_live.workflow_company_department(s.company_id,'procurement'))
 AND NOT EXISTS(SELECT 1 FROM generate_series(1,4) i WHERE NOT EXISTS(
   SELECT 1 FROM pras_private.central_nodes ancestor WHERE ancestor.member=n.member AND ancestor.path=array_to_string((string_to_array(n.path,'/'))[1:i],'/'))))
$f$;

CREATE OR REPLACE FUNCTION project_budget_live.workflow_role_allowed(p_company uuid,p_shared_department bigint,p_role text,p_permission text)
RETURNS boolean LANGUAGE plpgsql STABLE SET search_path='' AS $f$
DECLARE actor uuid:=auth.uid(); native_id bigint; leaf text; controller boolean; service_company uuid; finance_department bigint; procurement_department bigint;
BEGIN
 IF actor IS NULL OR p_company IS NULL OR p_shared_department IS NULL OR NOT project_budget_live.master_scope(p_company,p_shared_department)
 OR NOT coalesce(((project_budget_live.budget_tree_catalog()->'roles'->p_role)-0) ? p_permission,false)
 OR NOT EXISTS(SELECT 1 FROM budget_v2.members m WHERE m.user_id=actor AND m.active AND NOT m.system_admin AND m.removed_at IS NULL) THEN RETURN false; END IF;
 controller:=project_budget_live.controller_allowed(p_company);
 IF controller THEN
  IF p_role IN ('reviewer','procurement_manager','approver') THEN RETURN false;END IF;
  IF (p_role,p_permission) IN (('controller','manage_company'),('entry','add'),('entry','edit'),('entry','submit'),('actuals','enter'),('report','request_comparison'),('report','department_comparison'),('report','customer_comparison'),('report','project_comparison'),('report','company_comparison')) THEN RETURN true;END IF;
 ELSIF p_role='controller' THEN RETURN false;
 END IF;
 SELECT d.id INTO native_id FROM pras_private.departments d WHERE d.shared_id=p_shared_department;
 IF native_id IS NULL THEN RETURN false;END IF;
 IF workspace_org_private.finance_solo_allowed(p_company,actor) THEN RETURN true;END IF;
 leaf:=concat_ws('/',p_company,native_id,'budget',p_role,p_permission);
 IF EXISTS(SELECT 1 FROM pras_private.central_nodes n WHERE n.member=actor AND n.path=leaf
   AND NOT EXISTS(SELECT 1 FROM generate_series(1,4) i WHERE NOT EXISTS(SELECT 1 FROM pras_private.central_nodes a WHERE a.member=actor AND a.path=array_to_string((string_to_array(n.path,'/'))[1:i],'/')))
   AND NOT (p_role='approver' AND EXISTS(SELECT 1 FROM workspace_org_private.operational_master_portal_scope o WHERE o.member=actor AND o.company_id=p_company))) THEN RETURN true; END IF;
 IF (p_role,p_permission) IN (('entry','add'),('entry','edit'),('entry','submit'),('reviewer','review'),('reviewer','return'),('procurement_manager','review_second'),('procurement_manager','return'),('report','read'),('report','export'),('actuals','enter'))
 AND EXISTS(SELECT 1 FROM workspace_org_private.operational_master_portal_scope o WHERE o.member=actor AND o.company_id=p_company) THEN RETURN true;END IF;
 -- Shared-services authorization is derived from explicit source roles. A parent
 -- cannot itself be served by another parent; no recursive company chains.
 SELECT p.service_company_id INTO service_company FROM workspace_org_private.company_business_profile p
 JOIN workspace_org_private.company_business_profile parent ON parent.company_id=p.service_company_id AND parent.service_company_id IS NULL
 WHERE p.company_id=p_company;
 IF service_company IS NOT NULL THEN
  finance_department:=project_budget_live.workflow_company_department(service_company,'finance');
  procurement_department:=project_budget_live.workflow_company_department(service_company,'procurement');
  IF p_role IN ('entry','approver','actuals','report') AND project_budget_live.workflow_role_allowed(service_company,finance_department,p_role,p_permission) THEN RETURN true;END IF;
  IF p_role IN ('controller','entry','procurement_manager','actuals','report') AND project_budget_live.workflow_role_allowed(service_company,procurement_department,p_role,p_permission) THEN RETURN true;END IF;
 END IF;
 RETURN false;
END $f$;

COMMIT;
