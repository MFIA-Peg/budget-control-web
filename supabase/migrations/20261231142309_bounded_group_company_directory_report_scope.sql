BEGIN;
-- Reuse the proven bounded role predicate instead of expanding the whole
-- central_effective group permission view for every company/department.
CREATE OR REPLACE FUNCTION project_budget_live.report_kinds(p_company uuid,p_departments bigint[])
RETURNS text[] LANGUAGE plpgsql STABLE SET search_path='' AS $f$
DECLARE supported CONSTANT text[]:=ARRAY['request','department','customer','project','company']; finance_dept bigint; kind text; result text[]:='{}';
BEGIN
 IF p_company IS NULL THEN RETURN result;END IF;
 finance_dept:=project_budget_live.workflow_company_department(p_company,'finance');
 IF finance_dept IS NOT NULL AND (
   project_budget_live.workflow_role_allowed(p_company,finance_dept,'approver','approve') OR
   project_budget_live.workflow_role_allowed(p_company,finance_dept,'approver','return')
 ) THEN RETURN supported;END IF;
 IF coalesce(cardinality(p_departments),0)=0 OR EXISTS(SELECT 1 FROM unnest(p_departments) d WHERE d IS NULL OR NOT project_budget_live.master_scope(p_company,d)) THEN RETURN result;END IF;
 IF project_budget_live.controller_allowed(p_company) THEN RETURN supported;END IF;
 FOREACH kind IN ARRAY supported LOOP
  IF NOT EXISTS(SELECT 1 FROM unnest(p_departments) d WHERE NOT project_budget_live.workflow_role_allowed(p_company,d,'report',kind||'_comparison')) THEN
   result:=array_append(result,kind);
  END IF;
 END LOOP;
 RETURN result;
END $f$;

CREATE OR REPLACE FUNCTION project_budget_live.master_company_complete(p_company uuid)
RETURNS boolean LANGUAGE sql STABLE SET search_path='' AS $f$
 SELECT coalesce(cardinality(d.ids)>0 AND 'company'=ANY(project_budget_live.report_kinds(p_company,d.ids)),false)
 FROM (SELECT array_agg(shared_department_id) ids FROM workspace_org_private.company_departments WHERE company_id=p_company) d
$f$;

CREATE OR REPLACE FUNCTION project_budget_live.annual_scope_directory(p_company uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path='' AS $f$
DECLARE full_scope boolean; finance boolean; controller boolean; departments jsonb;
BEGIN
 full_scope:=coalesce(project_budget_live.annual_read_company(p_company),false);
 finance:=full_scope AND coalesce(project_budget_live.master_finance_access(p_company),false);
 controller:=CASE WHEN finance THEN false ELSE coalesce(project_budget_live.controller_allowed(p_company),false) END;
 WITH ds AS MATERIALIZED (
  SELECT DISTINCT d.id,d.name,project_budget_live.annual_department(p_company,d.id) valid
  FROM workspace_org_private.company_departments l JOIN budget_v2.departments d ON d.id=l.shared_department_id WHERE l.company_id=p_company
 ), edits AS MATERIALIZED (
  SELECT id,name,valid,CASE WHEN NOT valid THEN false WHEN finance OR controller THEN true ELSE coalesce(project_budget_live.workflow_role_allowed(p_company,id,'reviewer','review'),false) END can_edit FROM ds
 ), reads AS MATERIALIZED (
  SELECT id,name,can_edit,CASE WHEN finance THEN true WHEN NOT valid THEN false WHEN can_edit THEN true ELSE coalesce('department'=ANY(project_budget_live.report_kinds(p_company,ARRAY[id])),false) END can_read FROM edits
 )
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',id::text,'name',name,'canEdit',can_edit,'canRead',can_read) ORDER BY name,id),'[]'::jsonb)
 INTO departments FROM reads WHERE full_scope OR can_read;
 RETURN jsonb_build_object('canCompany',full_scope,'canFinance',finance,'canEditCompany',finance,'departments',departments);
END $f$;

-- Category-management previously required both verified shared-data session
-- and effective budget Finance approval. The latter is now bounded and
-- already implies the former Finance role, avoiding a second full projection.
CREATE OR REPLACE FUNCTION project_budget_live.can_manage_cost_categories(p_company uuid)
RETURNS boolean LANGUAGE sql STABLE SET search_path='' AS $f$
 SELECT coalesce(workspace_org_private.shared_data_session()
 AND project_budget_live.workflow_role_allowed(p_company,project_budget_live.workflow_company_department(p_company,'finance'),'approver','approve'),false)
$f$;

COMMIT;
