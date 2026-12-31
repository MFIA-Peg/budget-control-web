BEGIN;
-- Reuse the already-authorized department directory instead of rechecking the
-- company-wide finance and reporting permissions for every project and saved row.
CREATE OR REPLACE FUNCTION public.project_budget_annual_workspace(p_company uuid, p_year integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE ds jsonb; ps jsonb; ts jsonb; projects jsonb; canall boolean; isfinance boolean; scope jsonb;
BEGIN
 PERFORM project_budget_live.annual_identity();
 PERFORM project_budget_live.annual_validate_period(p_year,make_date(p_year,1,1));
 scope:=project_budget_live.annual_scope_directory(p_company);
 canall:=coalesce((scope->>'canCompany')::boolean,false);isfinance:=coalesce((scope->>'canFinance')::boolean,false);ds:=scope->'departments';
 IF NOT canall AND jsonb_array_length(ds)=0 THEN RAISE EXCEPTION 'Annual budget access required' USING ERRCODE='42501';END IF;
 SELECT coalesce(jsonb_agg(project_budget_live.annual_plan_json(x) ORDER BY month,department_id,kind,category),'[]') INTO ps
 FROM project_budget_live.annual_plan x WHERE company_id=p_company AND fiscal_year=p_year
 AND (canall OR EXISTS(SELECT 1 FROM jsonb_array_elements(ds) d WHERE (d->>'canRead')::boolean AND (d->>'id')::bigint=x.department_id));
 SELECT coalesce(jsonb_agg(project_budget_live.annual_target_json(x) ORDER BY month,department_id,project_id,kind,category),'[]') INTO ts
 FROM project_budget_live.annual_target x WHERE company_id=p_company AND fiscal_year=p_year AND status<>'superseded'
 AND (canall OR EXISTS(SELECT 1 FROM jsonb_array_elements(ds) d WHERE (d->>'canRead')::boolean AND (d->>'id')::bigint=x.department_id));
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',p.id::text,'name',p.name,'departmentId',d->>'id','companyId',p_company,'canEdit',coalesce((d->>'canEdit')::boolean,false)) ORDER BY p.name,d->>'id'),'[]') INTO projects
 FROM jsonb_array_elements(ds) d JOIN (
  SELECT x.id,x.department_id,x.name FROM budget_v2.projects x
  UNION
  SELECT x.id,pd.department_id,x.name FROM budget_v2.projects x JOIN budget_v2.project_departments pd ON pd.project_id=x.id
  UNION
  SELECT x.id,pd.primary_department_id,x.name FROM budget_v2.projects x JOIN workspace_org_private.shared_project_department_definition pd ON pd.project_id=x.id WHERE pd.company_id=p_company
  UNION
  SELECT x.id,di.id,x.name FROM budget_v2.projects x JOIN budget_v2.orders o ON o.project_id=x.id
  CROSS JOIN LATERAL unnest(array_prepend(o.primary_department_id,coalesce(o.secondary_department_ids,ARRAY[]::bigint[]))) di(id)
  UNION
  SELECT x.id,di.id,x.name FROM project_budget_live.budgets b LEFT JOIN budget_v2.orders o ON o.id=coalesce(b.reference_order_id,b.source_order_id)
  JOIN budget_v2.projects x ON x.id=coalesce(b.reference_project_id,o.project_id)
  CROSS JOIN LATERAL unnest(b.department_ids) di(id)
  WHERE b.workflow_company_id=p_company AND b.stage<>'archived'
 ) p ON p.department_id=(d->>'id')::bigint
 WHERE project_budget_live.annual_department(p_company,p.department_id) AND workspace_org_private.shared_project_company_exists(p_company,p.id);
 RETURN jsonb_build_object('companyId',p_company,'year',p_year,'canFinance',isfinance,'canCompany',canall,'canEditCompany',isfinance,'departments',ds,'projects',projects,
 'categories',(SELECT coalesce(jsonb_agg(jsonb_build_object('key',c->>'category_key','label',c->>'label','enabled',coalesce((c->>'enabled')::boolean,false),'basis',c->>'basis') ORDER BY ord),'[]') FROM jsonb_array_elements(project_budget_live.company_cost_categories(p_company)) WITH ORDINALITY item(c,ord)),
 'plans',ps,'targets',ts);
END $function$
;
COMMIT;
