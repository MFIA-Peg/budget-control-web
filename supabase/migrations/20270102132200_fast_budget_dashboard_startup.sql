BEGIN;
-- Only add import capability flags to the already-authorized annual directory.
-- The ERP catalog and every import operation retain their existing server-side guard.
CREATE OR REPLACE FUNCTION project_budget_live.annual_scope_directory(p_company uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE full_scope boolean; finance boolean; erp_finance boolean; controller boolean; departments jsonb;
BEGIN
 full_scope:=coalesce(project_budget_live.annual_read_company(p_company),false);
 erp_finance:=coalesce(project_budget_live.master_finance_access(p_company),false);
 finance:=full_scope AND erp_finance;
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
 RETURN jsonb_build_object('canCompany',full_scope,'canFinance',finance,'canEditCompany',finance,'canImport',erp_finance OR controller,'erpFinance',erp_finance,'departments',departments);
END $function$
;

-- Keep the current access, catalog and annual directory authorization checks.
-- Run the three lightweight/necessary reads on one database connection.
CREATE OR REPLACE FUNCTION public.project_budget_dashboard_startup()
 RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path TO ''
AS $function$
DECLARE a jsonb; c jsonb; d jsonb; directory_error text;
BEGIN
 a:=public.budget_v2_access();
 IF coalesce((a->>'system_admin')::boolean,false) THEN
  RETURN jsonb_build_object('access',a);
 END IF;
 c:=public.project_budget_catalog();
 BEGIN
  d:=public.project_budget_annual_company_directory();
 EXCEPTION WHEN OTHERS THEN
  directory_error:=SQLERRM;
 END;
 RETURN jsonb_build_object('access',a,'catalog',c,'directory',d,'directoryError',directory_error);
END $function$;
REVOKE ALL ON FUNCTION public.project_budget_dashboard_startup() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.project_budget_dashboard_startup() TO authenticated;

-- Batch only company-wide reports. Each item calls the existing guarded RPC,
-- keeping its exact calculations, authorization, and missing-data semantics.
CREATE OR REPLACE FUNCTION public.project_budget_group_coverage_report(p_companies uuid[],p_year integer)
 RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path TO ''
AS $function$
DECLARE c uuid; seen uuid[]:='{}'; r jsonb; result jsonb:='[]';
BEGIN
 IF p_year IS NULL OR p_year NOT BETWEEN 2000 AND 2199 OR p_companies IS NULL OR cardinality(p_companies)>25 THEN
  RAISE EXCEPTION 'Invalid company group or financial year' USING ERRCODE='22023';
 END IF;
 FOREACH c IN ARRAY p_companies LOOP
  IF c IS NULL OR c=ANY(seen) THEN CONTINUE; END IF;
  seen:=array_append(seen,c);
  BEGIN
   r:=public.project_budget_coverage_report(c,p_year,NULL);
  EXCEPTION WHEN OTHERS THEN
   r:=NULL;
  END;
  result:=result||jsonb_build_array(jsonb_build_object('company_id',c,'report',r));
 END LOOP;
 RETURN result;
END $function$;
REVOKE ALL ON FUNCTION public.project_budget_group_coverage_report(uuid[],integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.project_budget_group_coverage_report(uuid[],integer) TO authenticated;
COMMIT;
