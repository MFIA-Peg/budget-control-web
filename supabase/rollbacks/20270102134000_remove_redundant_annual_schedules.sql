BEGIN;
CREATE TABLE project_budget_live.annual_plan (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 company_id uuid NOT NULL REFERENCES pras_private.companies(id),
 fiscal_year integer NOT NULL CHECK(fiscal_year BETWEEN 2000 AND 2199),
 department_id bigint REFERENCES budget_v2.departments(id),
 month date NOT NULL,
 kind text NOT NULL CHECK(kind IN('company_overhead','department_overhead','sales_revenue','sales_cost')),
 category text NOT NULL CHECK(length(category) BETWEEN 1 AND 100),
 amount_sar numeric(18,2) NOT NULL CHECK(amount_sar>=0),
 source_ref text NOT NULL DEFAULT '' CHECK(length(source_ref)<=250),
 status text NOT NULL CHECK(status IN('draft','submitted','returned','approved')),
 version integer NOT NULL DEFAULT 1 CHECK(version>=1),
 created_by uuid NOT NULL DEFAULT auth.uid(),
 updated_by uuid NOT NULL DEFAULT auth.uid(),
 approved_by uuid,
 updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 CHECK(month=make_date(fiscal_year,extract(month FROM month)::integer,1)),
 CHECK((kind='company_overhead')=(department_id IS NULL)),
 CHECK((kind='sales_revenue')=(category='revenue')),
 CHECK((status='approved')=(approved_by IS NOT NULL))
);
CREATE UNIQUE INDEX annual_plan_dimension ON project_budget_live.annual_plan(company_id,fiscal_year,department_id,month,kind,category) NULLS NOT DISTINCT;
CREATE INDEX annual_plan_period ON project_budget_live.annual_plan(company_id,fiscal_year,month,status);

ALTER TABLE project_budget_live.annual_plan ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON project_budget_live.annual_plan FROM PUBLIC,anon,authenticated;
ALTER TABLE project_budget_live.annual_target DROP CONSTRAINT IF EXISTS annual_target_project_kinds_only;
CREATE OR REPLACE FUNCTION project_budget_live.annual_plan_json(r project_budget_live.annual_plan)
 RETURNS jsonb
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
 SELECT jsonb_build_object('id',r.id,'departmentId',r.department_id::text,'month',r.month,'kind',r.kind,'category',r.category,
 'amount',r.amount_sar,'sourceRef',r.source_ref,'status',r.status,'version',r.version)
$function$;
CREATE OR REPLACE FUNCTION public.project_budget_annual_plan_save(p_company uuid, p_year integer, p_rows jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE j jsonb; oldrow project_budget_live.annual_plan; newrow project_budget_live.annual_plan; d bigint; m date; k text;c text; a numeric; sr text; rid uuid; finance boolean; outrows jsonb:='[]';
BEGIN
 PERFORM project_budget_live.annual_identity();
 IF jsonb_typeof(p_rows) IS DISTINCT FROM 'array' OR jsonb_array_length(p_rows) NOT BETWEEN 1 AND 1440 THEN RAISE EXCEPTION 'Enter 1–1440 monthly rows';END IF;
 finance:=project_budget_live.annual_finance(p_company);
 FOR j IN SELECT value FROM jsonb_array_elements(p_rows) LOOP
  d:=nullif(j->>'departmentId','')::bigint;m:=(j->>'month')::date;k:=j->>'kind';c:=btrim(j->>'category');a:=(j->>'amount')::numeric;sr:=coalesce(btrim(j->>'sourceRef'),'');rid:=nullif(j->>'id','')::uuid;
  PERFORM project_budget_live.annual_validate_period(p_year,m);
  IF NOT coalesce(project_budget_live.annual_edit(p_company,d),false) THEN RAISE EXCEPTION 'Annual plan edit permission required' USING ERRCODE='42501';END IF;
  IF k IS NULL OR k NOT IN('company_overhead','department_overhead','sales_revenue','sales_cost') OR (k='company_overhead')<>(d IS NULL)
   OR c IS NULL OR (CASE WHEN k='sales_revenue' THEN c<>'revenue' ELSE NOT(c=ANY(project_budget_live.report_catalog_keys(p_company))) END)
   OR (rid IS NULL AND k<>'sales_revenue' AND NOT EXISTS(SELECT FROM jsonb_array_elements(project_budget_live.company_cost_categories(p_company)) x WHERE x->>'category_key'=c AND coalesce((x->>'enabled')::boolean,false)))
   OR a IS NULL OR a<0 OR a<>round(a,2) OR a>9999999999999999.99 OR length(sr)>250 THEN RAISE EXCEPTION 'Invalid annual plan amount, scope or category';END IF;
  -- Existing nonproject schedules remain intact. Prevent entering a second annual baseline for their scope/month.
  IF EXISTS(SELECT 1 FROM project_budget_live.master_nonproject_amounts x WHERE x.company_id=p_company AND x.month=m AND x.lane='plan' AND x.department_id IS NOT DISTINCT FROM d)
  THEN RAISE EXCEPTION 'Existing non-project plan schedule for this scope/month; reconcile legacy schedule before adding annual plan';END IF;
  IF rid IS NULL THEN
   INSERT INTO project_budget_live.annual_plan(company_id,fiscal_year,department_id,month,kind,category,amount_sar,source_ref,status,approved_by)
    VALUES(p_company,p_year,d,m,k,c,a,sr,CASE WHEN finance THEN 'approved' ELSE 'draft' END,CASE WHEN finance THEN auth.uid() END) RETURNING * INTO newrow;
   PERFORM project_budget_live.annual_event(p_company,'plan',newrow.id,CASE WHEN finance THEN 'finance_direct' ELSE 'draft' END,'',NULL,to_jsonb(newrow));
  ELSE
   SELECT * INTO oldrow FROM project_budget_live.annual_plan x WHERE x.id=rid AND x.company_id=p_company AND x.fiscal_year=p_year FOR UPDATE;
   IF NOT FOUND OR oldrow.department_id IS DISTINCT FROM d THEN RAISE EXCEPTION 'Unknown or unauthorized annual row' USING ERRCODE='42501';END IF;
   IF oldrow.version IS DISTINCT FROM (j->>'version')::integer THEN RAISE EXCEPTION 'Row changed; refresh';END IF;
   IF oldrow.status NOT IN('draft','returned') THEN RAISE EXCEPTION 'Approved or submitted annual budget cannot be edited';END IF;
   IF oldrow.month<>m OR oldrow.kind<>k OR oldrow.category<>c THEN RAISE EXCEPTION 'Scope and category cannot change on an existing row';END IF;
   UPDATE project_budget_live.annual_plan SET amount_sar=a,source_ref=sr,status=CASE WHEN finance THEN 'approved' ELSE 'draft' END,approved_by=CASE WHEN finance THEN auth.uid() END,version=version+1,updated_by=auth.uid(),updated_at=clock_timestamp() WHERE id=rid RETURNING * INTO newrow;
   PERFORM project_budget_live.annual_event(p_company,'plan',newrow.id,CASE WHEN finance THEN 'finance_direct' ELSE 'edit' END,'',to_jsonb(oldrow),to_jsonb(newrow));
  END IF;
  outrows:=outrows||jsonb_build_array(project_budget_live.annual_plan_json(newrow));
 END LOOP;
 RETURN jsonb_build_object('rows',outrows);
END $function$;
CREATE OR REPLACE FUNCTION public.project_budget_annual_plan_action(p_company uuid, p_id uuid, p_version integer, p_action text, p_reason text DEFAULT ''::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE o project_budget_live.annual_plan; n project_budget_live.annual_plan; st text;
BEGIN
 PERFORM project_budget_live.annual_identity();
 SELECT * INTO o FROM project_budget_live.annual_plan WHERE id=p_id AND company_id=p_company FOR UPDATE;
 IF NOT FOUND OR NOT coalesce(project_budget_live.annual_edit(p_company,o.department_id),false) THEN RAISE EXCEPTION 'Unknown or unauthorized annual row' USING ERRCODE='42501';END IF;
 IF p_version IS DISTINCT FROM o.version THEN RAISE EXCEPTION 'Row changed; refresh';END IF;
 IF p_action='submit' AND o.status IN('draft','returned') THEN st:='submitted';
 ELSIF p_action='approve' AND o.status='submitted' AND project_budget_live.annual_finance(p_company) THEN st:='approved';
 ELSIF p_action='return' AND o.status='submitted' AND project_budget_live.annual_finance(p_company) AND length(btrim(coalesce(p_reason,'')))>0 THEN st:='returned';
 ELSE RAISE EXCEPTION 'Invalid or unauthorized annual plan action' USING ERRCODE='42501';END IF;
 UPDATE project_budget_live.annual_plan SET status=st,approved_by=CASE WHEN st='approved' THEN auth.uid() END,version=version+1,updated_by=auth.uid(),updated_at=clock_timestamp() WHERE id=p_id RETURNING * INTO n;
 PERFORM project_budget_live.annual_event(p_company,'plan',p_id,p_action,p_reason,to_jsonb(o),to_jsonb(n));
 RETURN project_budget_live.annual_plan_json(n);
END $function$;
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
END $function$;
CREATE OR REPLACE FUNCTION project_budget_live.annual_ledger(co uuid, y integer, approved_only boolean)
 RETURNS TABLE(month date, department_id bigint, project_id bigint, project_key text, kind text, category text, lane text, amount numeric, source text)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
WITH active_month AS MATERIALIZED (
 SELECT make_date(m.fiscal_year,m.fiscal_month,1) AS month FROM project_budget_live.erp_month m WHERE m.company_id=co AND m.fiscal_year=y AND m.active_batch_id IS NOT NULL
), budgets AS MATERIALIZED (
 SELECT b.id,b.version,b.department_ids,coalesce(b.reference_project_id,o.project_id) p,
 CASE WHEN coalesce(b.reference_project_id,o.project_id) IS NULL THEN 'budget:'||b.id::text ELSE 'project:'||coalesce(b.reference_project_id,o.project_id)::text END pkey,
 CASE WHEN coalesce(b.reference_order_id,b.source_order_id) IS NOT NULL THEN 'order:'||coalesce(b.reference_order_id,b.source_order_id)::text
 WHEN coalesce(b.reference_project_id,o.project_id) IS NOT NULL AND coalesce(b.reference_customer_id,o.customer_id,x.customer_id) IS NOT NULL THEN 'preliminary:'||coalesce(b.reference_project_id,o.project_id)::text||'/'||coalesce(b.reference_customer_id,o.customer_id,x.customer_id)::text
 ELSE 'budget:'||b.id::text END refkey
 FROM project_budget_live.budgets b LEFT JOIN budget_v2.orders o ON o.id=coalesce(b.reference_order_id,b.source_order_id)
 LEFT JOIN budget_v2.projects x ON x.id=coalesce(b.reference_project_id,o.project_id)
 WHERE b.workflow_company_id=co AND b.stage<>'archived' AND (NOT approved_only OR b.stage='approved')
), static AS (
 SELECT l.month,coalesce((SELECT CASE WHEN count(*)=1 THEN max(d.id) END FROM budget_v2.departments d JOIN workspace_org_private.company_departments w ON w.shared_department_id=d.id AND w.company_id=co
   WHERE d.id=ANY(b.department_ids) AND lower(btrim(d.name))=lower(btrim(l.department))),CASE WHEN nullif(btrim(l.department),'') IS NULL AND cardinality(b.department_ids)=1 THEN b.department_ids[1] END) dept,
 b.p,b.pkey,CASE WHEN l.category IN('admin','finance','reserve') THEN 'legacy_computed' WHEN l.category IN('administrative', 'custom_quantity_7039772e44361f723a593e1d10487e38', 'custom_quantity_a65d4d280b0d660cd4a4a1100864d13f', 'custom_quantity_2082f98dc01e17e46774bb69cb298bc3', 'custom_quantity_2e699b934ca649188f08a0e0c0157d57', 'custom_quantity_0f2e1f88678972a7de7245f2ada2e999') THEN 'project_overhead' ELSE 'project_direct' END kind,
 l.category,l.lane,l.cents/100 amount,'project_budget' source
 FROM budgets b JOIN project_budget_live.report_static_monthly l ON l.budget_id=b.id
 WHERE l.month>=make_date(y,1,1) AND l.month<make_date(y+1,1,1)
 AND (l.lane='plan' OR l.lane='actual' AND NOT EXISTS(SELECT 1 FROM active_month a WHERE a.month=l.month))
), computed_financing AS (
 SELECT date_trunc('month',f.start_date)::date AS month,CASE WHEN cardinality(b.department_ids)=1 THEN b.department_ids[1] END dept,b.p,b.pkey,
 'legacy_computed' kind,'finance' category,'plan' lane,f.cost/100 amount,'project_budget' source
 FROM budgets b JOIN project_budget_live.report_plan_finance_charges f ON f.budget_id=b.id
 WHERE f.start_date>=make_date(y,1,1) AND f.start_date<make_date(y+1,1,1)
 -- Static projection may already contain finance; prefer one fact source.
 AND NOT EXISTS(SELECT 1 FROM project_budget_live.report_static_monthly x WHERE x.budget_id=b.id AND x.lane='plan' AND x.category='finance' AND x.month=date_trunc('month',f.start_date)::date)
), billing_sources AS (
 SELECT b.*,s.lane,s.signature,s.explicit_allocation FROM budgets b JOIN project_budget_live.report_billing_source s ON s.budget_id=b.id
), unique_billing AS (
 SELECT refkey,lane,count(*) group_size FROM billing_sources GROUP BY refkey,lane
 HAVING count(DISTINCT signature)=1 AND (refkey NOT LIKE 'preliminary:%' OR count(*)=1)
), chosen AS (
 SELECT DISTINCT ON (s.refkey,s.lane) s.*,u.group_size FROM billing_sources s JOIN unique_billing u USING(refkey,lane) ORDER BY s.refkey,s.lane,s.id
), billing_month AS (
 SELECT c.id,c.p,c.pkey,c.department_ids,c.lane,c.group_size,c.explicit_allocation,e.month,
 sum(e.cents) FILTER(WHERE e.department_key='') total,
 sum(e.cents) FILTER(WHERE e.department_key<>'') parts
 FROM chosen c JOIN project_budget_live.report_billing_period e ON e.budget_id=c.id AND e.lane=c.lane
 WHERE e.month>=make_date(y,1,1) AND e.month<make_date(y+1,1,1)
 AND e.metric=CASE WHEN c.lane='plan' THEN 'invoicePlan' ELSE 'invoiceActual' END GROUP BY c.id,c.p,c.pkey,c.department_ids,c.lane,c.group_size,c.explicit_allocation,e.month
), billing AS (
 -- Assign to one department only when the source scope has one department. Multi-department explicit allocation is valid only when department rows reconcile to the top-level amount.
 SELECT b.month,CASE WHEN b.group_size=1 AND cardinality(b.department_ids)=1 THEN b.department_ids[1] END dept,b.p,b.pkey,'project_revenue' kind,'revenue' category,b.lane,b.total/100 amount,'project_billings' source
 FROM billing_month b WHERE b.total IS NOT NULL AND (b.group_size=1 AND cardinality(b.department_ids)=1 OR NOT b.explicit_allocation OR b.parts IS DISTINCT FROM b.total)
 UNION ALL
 SELECT b.month,coalesce((SELECT CASE WHEN count(*)=1 THEN max(d.id) END FROM budget_v2.departments d JOIN workspace_org_private.company_departments w ON w.shared_department_id=d.id AND w.company_id=co
 WHERE d.id=ANY(b.department_ids) AND lower(btrim(d.name))=lower(btrim(e.department_key))),NULL),b.p,b.pkey,'project_revenue','revenue',b.lane,e.cents/100,'project_billings'
 FROM billing_month b JOIN project_budget_live.report_billing_period e ON e.budget_id=b.id AND e.lane=b.lane AND e.month=b.month
 WHERE NOT(b.group_size=1 AND cardinality(b.department_ids)=1) AND b.explicit_allocation AND b.parts=b.total AND e.department_key<>'' AND e.metric=CASE WHEN b.lane='plan' THEN 'invoicePlan' ELSE 'invoiceActual' END
), plan AS (
 SELECT x.month,x.department_id,NULL::bigint,NULL::text,x.kind,x.category,'plan',x.amount_sar,'annual_plan'
 FROM project_budget_live.annual_plan x WHERE x.company_id=co AND x.fiscal_year=y AND (NOT approved_only OR x.status='approved')
), legacy AS (
 SELECT x.month,x.department_id,NULL::bigint,NULL::text,
 CASE WHEN x.direction='income' AND x.lane='actual' AND EXISTS(SELECT 1 FROM project_budget_live.erp_sales_revenue_rollup z WHERE z.company_id=co AND make_date(z.fiscal_year,z.fiscal_month,1)=x.month AND z.department_id=x.department_id) THEN 'legacy_computed' WHEN x.direction='income' THEN 'legacy_nonproject_income' WHEN x.department_id IS NULL THEN 'company_overhead' ELSE 'department_overhead' END,
 'legacy:'||x.category,x.lane,x.amount_sar,'legacy_nonproject'
 FROM project_budget_live.master_nonproject_amounts x WHERE x.company_id=co AND x.month>=make_date(y,1,1) AND x.month<make_date(y+1,1,1)
 AND (x.lane='plan' OR x.lane='actual' AND (x.direction='income' OR NOT EXISTS(SELECT 1 FROM active_month a WHERE a.month=x.month)))
 -- Prevent double-counting an old and new annual plan at same scope/month, even if the legacy screen was used later.
 AND (x.lane<>'plan' OR NOT EXISTS(SELECT 1 FROM project_budget_live.annual_plan p WHERE p.company_id=co AND p.fiscal_year=y AND p.month=x.month AND p.department_id IS NOT DISTINCT FROM x.department_id AND (NOT approved_only OR p.status='approved')))
), erp AS (
 SELECT make_date(x.fiscal_year,x.fiscal_month,1),x.department_id,x.project_id,CASE WHEN x.project_id IS NOT NULL THEN 'project:'||x.project_id::text END,
 CASE WHEN x.cost_key='finance' THEN 'finance_cost' WHEN x.cost_key='zakat' THEN 'zakat_cost' WHEN x.cost_key='other_expense' OR x.cost_role='non_operating' THEN 'other_expense'
 WHEN x.scope='company' THEN 'company_overhead' WHEN x.scope='department' THEN 'department_overhead' WHEN x.scope='sales' THEN 'sales_cost'
 WHEN x.scope='project' AND (x.cost_key IN('administrative', 'custom_quantity_7039772e44361f723a593e1d10487e38', 'custom_quantity_a65d4d280b0d660cd4a4a1100864d13f', 'custom_quantity_2082f98dc01e17e46774bb69cb298bc3', 'custom_quantity_2e699b934ca649188f08a0e0c0157d57', 'custom_quantity_0f2e1f88678972a7de7245f2ada2e999') OR x.cost_role='overhead') THEN 'project_overhead' ELSE 'project_direct' END,
 x.cost_key,'actual',sum(x.amount_sar),'erp'
 FROM project_budget_live.erp_actual_rollup x JOIN active_month a ON a.month=make_date(x.fiscal_year,x.fiscal_month,1)
 WHERE x.company_id=co AND x.fiscal_year=y AND x.scope IN('company','department','project','sales')
 GROUP BY x.fiscal_year,x.fiscal_month,x.department_id,x.project_id,x.scope,x.cost_key,x.cost_role
)
SELECT make_date(x.fiscal_year,x.fiscal_month,1),x.department_id,NULL::bigint,NULL::text,'sales_revenue','revenue','actual',sum(x.amount_sar),'erp_sales'
 FROM project_budget_live.erp_sales_revenue_rollup x WHERE x.company_id=co AND x.fiscal_year=y GROUP BY x.fiscal_year,x.fiscal_month,x.department_id
 UNION ALL SELECT * FROM static UNION ALL SELECT * FROM computed_financing UNION ALL SELECT * FROM billing UNION ALL SELECT * FROM plan UNION ALL SELECT * FROM legacy UNION ALL SELECT * FROM erp
$function$;
CREATE OR REPLACE FUNCTION public.project_budget_annual_report(p_company uuid, p_year integer, p_department bigint DEFAULT NULL::bigint, p_project bigint DEFAULT NULL::bigint, p_approved_only boolean DEFAULT true)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE res jsonb; full_scope boolean; coverage jsonb; exc jsonb; warnings jsonb; found_project boolean; reconciliation jsonb; unresolved_total numeric; unresolved_revenue numeric;
BEGIN
 PERFORM project_budget_live.annual_identity();
 PERFORM project_budget_live.annual_validate_period(p_year,make_date(p_year,1,1));
 IF p_approved_only IS NULL THEN RAISE EXCEPTION 'Invalid report mode';END IF;
 full_scope:=project_budget_live.annual_read_company(p_company);
 IF NOT ((p_department IS NULL AND full_scope) OR (p_department IS NOT NULL AND project_budget_live.annual_department(p_company,p_department) AND (full_scope OR 'department'=ANY(project_budget_live.report_kinds(p_company,ARRAY[p_department]))))) THEN
  RAISE EXCEPTION 'Annual budget report permission required' USING ERRCODE='42501'; END IF;
 IF p_project IS NOT NULL THEN
  IF p_department IS NOT NULL THEN found_project:=project_budget_live.annual_validate_project(p_company,p_department,p_project);
  ELSE SELECT EXISTS(SELECT 1 FROM workspace_org_private.company_departments d WHERE d.company_id=p_company AND project_budget_live.annual_validate_project(p_company,d.shared_department_id,p_project)) INTO found_project; END IF;
  IF NOT found_project THEN RAISE EXCEPTION 'Unknown or unauthorized project' USING ERRCODE='42501'; END IF;
 END IF;
 IF EXISTS(SELECT 1 FROM project_budget_live.budgets b LEFT JOIN project_budget_live.report_projection_state s ON s.budget_id=b.id LEFT JOIN project_budget_live.report_budget_fact f ON f.budget_id=b.id
 WHERE b.workflow_company_id=p_company AND b.stage<>'archived' AND (NOT p_approved_only OR b.stage='approved') AND (s.budget_id IS NULL OR f.budget_id IS NULL OR s.version<>b.version OR s.catalog_keys IS DISTINCT FROM project_budget_live.report_filter_used_keys(project_budget_live.report_catalog_keys(p_company),s.catalog_keys) OR f.currency NOT IN('','SAR'))) THEN
  RAISE EXCEPTION 'Budget projection stale, incomplete or currency unavailable; refresh the existing report projection' USING ERRCODE='40001';
 END IF;
 WITH active AS MATERIALIZED (
 SELECT make_date(m.fiscal_year,m.fiscal_month,1) m,m.latest_through,m.closed FROM project_budget_live.erp_month m WHERE m.company_id=p_company AND m.fiscal_year=p_year AND m.active_batch_id IS NOT NULL
 ), original AS MATERIALIZED (
 SELECT l.month,l.department_id,l.project_id,l.project_key,l.kind,l.category,
 coalesce(sum(l.amount) FILTER(WHERE l.lane='plan'),0) budgeted,
 sum(l.amount) FILTER(WHERE l.lane='actual') raw_actual,
 bool_or(l.lane='plan') plan_present,bool_or(l.lane='actual') actual_present,
 bool_or(l.source='legacy_nonproject') legacy
 FROM project_budget_live.annual_ledger(p_company,p_year,p_approved_only) l
 GROUP BY l.month,l.department_id,l.project_id,l.project_key,l.kind,l.category
 ), base AS MATERIALIZED (
 SELECT o.*,
 o.budgeted*(1-coalesce(t.reduction_pct,0)/100) target,
 CASE WHEN o.kind IN('sales_revenue','project_revenue','legacy_nonproject_income','legacy_computed') THEN o.raw_actual
 WHEN EXISTS(SELECT 1 FROM active a WHERE a.m=o.month) THEN coalesce(o.raw_actual,0) ELSE o.raw_actual END actual,
 t.id IS NOT NULL target_defined,
 CASE WHEN o.kind IN('sales_revenue','project_revenue','legacy_nonproject_income','legacy_computed') THEN o.actual_present ELSE o.actual_present OR EXISTS(SELECT 1 FROM active a WHERE a.m=o.month) END actual_available
 FROM original o LEFT JOIN project_budget_live.annual_target t ON t.company_id=p_company AND t.fiscal_year=p_year
 AND t.month=o.month AND t.department_id IS NOT DISTINCT FROM o.department_id AND t.project_id IS NOT DISTINCT FROM o.project_id
 AND t.kind=o.kind AND t.category=o.category AND t.status='approved'
 ), recipients AS MATERIALIZED (
 -- Allocations use positive net direct cost per child; negative refunds never create negative allocation weights.
 SELECT month,department_id,project_id,coalesce(project_key,'sales:'||department_id::text) child,
 greatest(coalesce(sum(budgeted),0),0) plan_weight,greatest(coalesce(sum(actual),0),0) actual_weight
 FROM base WHERE department_id IS NOT NULL AND kind IN('project_direct','sales_cost')
 GROUP BY month,department_id,project_id,coalesce(project_key,'sales:'||department_id::text)
 ), weights AS MATERIALIZED (
 SELECT month,department_id,sum(plan_weight) pw,sum(actual_weight) aw FROM recipients GROUP BY month,department_id
 ), company_ratio AS (
 SELECT w.*,sum(pw) OVER(PARTITION BY month) pt,sum(aw) OVER(PARTITION BY month) atotal,
 sum(pw) OVER(PARTITION BY month ORDER BY department_id ROWS UNBOUNDED PRECEDING) pcum,
 sum(aw) OVER(PARTITION BY month ORDER BY department_id ROWS UNBOUNDED PRECEDING) acum
 FROM weights w
 ), company_to_dept AS MATERIALIZED (
 SELECT b.month,w.department_id,NULL::bigint project_id,NULL::text project_key,'company_to_department' stage,b.category,'company_overhead' source_kind,
 CASE WHEN pt>0 THEN round(b.budgeted*pcum/pt,8)-round(b.budgeted*(pcum-pw)/pt,8) ELSE 0 END budgeted,
 CASE WHEN pt>0 THEN round(b.target*pcum/pt,8)-round(b.target*(pcum-pw)/pt,8) ELSE 0 END target,
 CASE WHEN atotal>0 AND b.actual IS NOT NULL THEN round(b.actual*acum/atotal,8)-round(b.actual*(acum-aw)/atotal,8) WHEN b.actual IS NOT NULL THEN 0 END actual
 FROM base b JOIN company_ratio w USING(month) WHERE b.department_id IS NULL AND b.kind='company_overhead' AND (pt>0 OR atotal>0)
 ), dept_pools AS (
 SELECT month,department_id,category,'department_overhead' source_kind,sum(budgeted) budgeted,sum(target) target,sum(actual) actual FROM base WHERE kind='department_overhead' AND department_id IS NOT NULL GROUP BY month,department_id,category
 UNION ALL SELECT month,department_id,category,source_kind,budgeted,target,actual FROM company_to_dept
 ), dept_ratio AS (
 SELECT r.*,sum(plan_weight) OVER(PARTITION BY month,department_id) pt,
 sum(actual_weight) OVER(PARTITION BY month,department_id) atotal,
 sum(plan_weight) OVER(PARTITION BY month,department_id ORDER BY child ROWS UNBOUNDED PRECEDING) pcum,
 sum(actual_weight) OVER(PARTITION BY month,department_id ORDER BY child ROWS UNBOUNDED PRECEDING) acum FROM recipients r
 ), dept_to_child AS MATERIALIZED (
 SELECT b.month,w.department_id,w.project_id,w.child project_key,CASE WHEN w.child LIKE 'sales:%' THEN 'department_to_sales' ELSE 'department_to_project' END stage,b.category,b.source_kind,
 CASE WHEN pt>0 THEN round(b.budgeted*pcum/pt,8)-round(b.budgeted*(pcum-plan_weight)/pt,8) ELSE 0 END budgeted,
 CASE WHEN pt>0 THEN round(b.target*pcum/pt,8)-round(b.target*(pcum-plan_weight)/pt,8) ELSE 0 END target,
 CASE WHEN atotal>0 AND b.actual IS NOT NULL THEN round(b.actual*acum/atotal,8)-round(b.actual*(acum-actual_weight)/atotal,8) WHEN b.actual IS NOT NULL THEN 0 END actual
 FROM dept_pools b JOIN dept_ratio w USING(month,department_id) WHERE pt>0 OR atotal>0
 ), alloc AS MATERIALIZED (
 SELECT * FROM company_to_dept UNION ALL SELECT * FROM dept_to_child
 ), undistributed AS (
 SELECT b.month,b.department_id,b.category,b.kind source_kind,b.budgeted-coalesce(sum(a.budgeted),0) budgeted,b.target-coalesce(sum(a.target),0) target,
 CASE WHEN b.actual IS NOT NULL THEN b.actual-coalesce(sum(a.actual),0) END actual
 FROM base b LEFT JOIN company_to_dept a ON b.month=a.month AND b.category=a.category WHERE b.kind='company_overhead' AND b.department_id IS NULL
 GROUP BY b.month,b.department_id,b.category,b.kind,b.budgeted,b.target,b.actual
 UNION ALL
 SELECT b.month,b.department_id,b.category,b.source_kind,b.budgeted-coalesce(sum(a.budgeted),0),b.target-coalesce(sum(a.target),0),
 CASE WHEN b.actual IS NOT NULL THEN b.actual-coalesce(sum(a.actual),0) END
 FROM dept_pools b LEFT JOIN dept_to_child a ON b.month=a.month AND b.department_id=a.department_id AND b.category=a.category AND b.source_kind=a.source_kind
 GROUP BY b.month,b.department_id,b.category,b.source_kind,b.budgeted,b.target,b.actual
 ), visible AS MATERIALIZED (
 SELECT b.* FROM base b WHERE (p_department IS NULL OR b.department_id=p_department) AND (p_project IS NULL OR b.project_id=p_project)
 ), visible_alloc AS MATERIALIZED (
 SELECT a.* FROM alloc a WHERE (p_department IS NULL OR a.department_id=p_department) AND (p_project IS NULL OR a.project_id=p_project)
 ), cost_totals AS (
 SELECT coalesce(sum(budgeted),0) budgeted,coalesce(sum(target),0) target,sum(actual) actual,bool_or(actual_available) available
 FROM visible WHERE kind NOT IN('sales_revenue','project_revenue','legacy_nonproject_income','legacy_computed')
 ), amounts_added AS (
 -- Add only the incoming allocation at the requested level; never add both allocation stages.
 SELECT coalesce(sum(budgeted),0) budgeted,coalesce(sum(target),0) target,sum(actual) actual FROM visible_alloc
 WHERE (p_project IS NOT NULL AND stage='department_to_project') OR (p_project IS NULL AND p_department IS NOT NULL AND stage='company_to_department')
 ), revenues AS (
 SELECT coalesce(sum(budgeted),0) budgeted,coalesce(sum(target),0) target,sum(actual) actual FROM visible WHERE kind IN('sales_revenue','project_revenue','legacy_nonproject_income')
 ), totals AS (
 SELECT c.budgeted+a.budgeted estimated,c.target+a.target targeted,
 CASE WHEN c.actual IS NOT NULL OR a.actual IS NOT NULL THEN coalesce(c.actual,0)+coalesce(a.actual,0)
 WHEN EXISTS(SELECT 1 FROM active) THEN 0 END actual,
 r.budgeted rb,r.target rt,r.actual ra,NOT EXISTS(SELECT FROM visible WHERE kind='sales_revenue' AND plan_present) revenue_covered,coalesce(c.available,false) OR EXISTS(SELECT 1 FROM active) available
 FROM cost_totals c CROSS JOIN amounts_added a CROSS JOIN revenues r
 ), monthly_base AS (
 SELECT month,sum(budgeted) budgeted,sum(target) target,sum(actual) actual FROM visible WHERE kind NOT IN('sales_revenue','project_revenue','legacy_nonproject_income','legacy_computed') GROUP BY month
 ), monthly_added AS (
 SELECT month,sum(budgeted) budgeted,sum(target) target,sum(actual) actual FROM visible_alloc
 WHERE (p_project IS NOT NULL AND stage='department_to_project') OR (p_project IS NULL AND p_department IS NOT NULL AND stage='company_to_department') GROUP BY month
 ), monthly_revenue AS (
 SELECT month,sum(budgeted) budgeted,sum(target) target,sum(actual) actual,sum(actual) FILTER(WHERE kind='sales_revenue') sales_actual,sum(actual) FILTER(WHERE kind='project_revenue') project_billing,sum(actual) FILTER(WHERE kind='legacy_nonproject_income') legacy_income FROM visible WHERE kind IN('sales_revenue','project_revenue','legacy_nonproject_income') GROUP BY month
 ), monthly AS (
 SELECT make_date(p_year,g,1) AS month,
 coalesce(b.budgeted,0)+coalesce(a.budgeted,0) budgeted,coalesce(b.target,0)+coalesce(a.target,0) target,
 CASE WHEN b.actual IS NOT NULL OR a.actual IS NOT NULL OR x.m IS NOT NULL THEN coalesce(b.actual,0)+coalesce(a.actual,0) END actual,
 coalesce(r.budgeted,0) revenue_budgeted,coalesce(r.target,0) revenue_target,r.actual revenue_actual,r.sales_actual,r.project_billing,r.legacy_income,
 x.latest_through,x.closed
 FROM generate_series(1,12) g LEFT JOIN monthly_base b ON b.month=make_date(p_year,g,1) LEFT JOIN monthly_added a ON a.month=make_date(p_year,g,1)
 LEFT JOIN monthly_revenue r ON r.month=make_date(p_year,g,1) LEFT JOIN active x ON x.m=make_date(p_year,g,1)
 )
 SELECT jsonb_build_object('companyId',p_company,'year',p_year,'departmentId',p_department::text,'projectId',p_project::text,'approvedOnly',p_approved_only,
 'rows',coalesce((SELECT jsonb_agg(jsonb_build_object('month',b.month,'departmentId',b.department_id::text,'projectId',b.project_id::text,'projectKey',b.project_key,'kind',b.kind,'category',b.category,'budgeted',b.budgeted,'target',b.target,'actual',b.actual,'actualAvailable',b.actual_available,'targetDefined',b.target_defined,'planPresent',b.plan_present,'legacy',b.legacy)
 ORDER BY b.month,b.department_id,b.project_key,b.kind,b.category) FROM visible b WHERE b.kind<>'legacy_computed'),'[]'),
 'memo',coalesce((SELECT jsonb_agg(jsonb_build_object('month',b.month,'departmentId',b.department_id::text,'projectId',b.project_id::text,'projectKey',b.project_key,'category',b.category,'budgeted',b.budgeted,'actual',b.actual)) FROM visible b WHERE b.kind='legacy_computed'),'[]'),
 'allocations',coalesce((SELECT jsonb_agg(jsonb_build_object('month',a.month,'departmentId',a.department_id::text,'projectId',a.project_id::text,'projectKey',a.project_key,'stage',a.stage,'category',a.category,'sourceKind',a.source_kind,'budgeted',a.budgeted,'target',a.target,'actual',a.actual) ORDER BY a.month,a.department_id,a.project_key,a.stage,a.category) FROM visible_alloc a),'[]'),
 'undistributed',coalesce((SELECT jsonb_agg(jsonb_build_object('month',u.month,'departmentId',u.department_id::text,'category',u.category,'sourceKind',u.source_kind,'budgeted',u.budgeted,'target',u.target,'actual',u.actual))
 FROM undistributed u WHERE p_project IS NULL AND (p_department IS NULL OR u.department_id=p_department) AND (abs(u.budgeted)>0.000001 OR abs(u.target)>0.000001 OR abs(coalesce(u.actual,0))>0.000001)),'[]'),
 'monthly',coalesce((SELECT jsonb_agg(jsonb_build_object('month',month,'budgeted',budgeted,'target',target,'actual',actual,'revenueBudgeted',revenue_budgeted,'revenueTarget',revenue_target,'revenueActual',revenue_actual,'actualSalesRevenue',sales_actual,'actualProjectBilling',project_billing,'actualLegacyIncome',legacy_income,'actualThrough',latest_through,'closed',coalesce(closed,false)) ORDER BY month) FROM monthly),'[]'),
 'totals',jsonb_build_object('budgeted',estimated,'target',targeted,'actual',actual,'revenueBudgeted',rb,'revenueTarget',rt,'revenueActual',ra,'profitBudgeted',rb-estimated,'profitTarget',rt-targeted,'profitActual',NULL::numeric,'billingLessClassifiedCost',NULL::numeric,'actualSalesRevenue',(SELECT sum(actual) FROM visible WHERE kind='sales_revenue'),'actualProjectRecognizedRevenue',(SELECT sum(q.amount_sar) FROM project_budget_live.erp_project_revenue_rollup q WHERE q.company_id=p_company AND q.fiscal_year=p_year AND (p_department IS NULL OR q.department_id=p_department) AND (p_project IS NULL OR q.project_id=p_project)),'actualProjectBilling',(SELECT sum(actual) FROM visible WHERE kind='project_revenue'),'actualLegacyIncome',(SELECT sum(actual) FROM visible WHERE kind='legacy_nonproject_income'),'revenueActualComplete',false,'actualAvailable',available,'actualComplete',((SELECT count(*) FROM active WHERE closed)=12 AND NOT EXISTS(SELECT FROM project_budget_live.erp_actual_exception_rollup x WHERE x.company_id=p_company AND x.fiscal_year=p_year AND x.line_count>0))),
 'revenueBasis','Project billings + approved direct sales GL revenue, not cash receipts or complete recognized revenue') INTO res FROM totals;
 SELECT coalesce(jsonb_agg(jsonb_build_object('month',make_date(m.fiscal_year,m.fiscal_month,1),'through',m.latest_through,'closed',m.closed) ORDER BY m.fiscal_month),'[]') INTO coverage FROM project_budget_live.erp_month m WHERE m.company_id=p_company AND m.fiscal_year=p_year AND m.active_batch_id IS NOT NULL;
 IF full_scope AND p_department IS NULL AND p_project IS NULL THEN
 SELECT coalesce(jsonb_agg(jsonb_build_object('month',make_date(x.fiscal_year,x.fiscal_month,1),'issue',x.issue,'count',x.line_count,'amount',x.amount_sar)),'[]'),coalesce(sum(x.amount_sar) FILTER(WHERE x.issue !~ '^(sales|project)_revenue_'),0),coalesce(sum(-x.amount_sar) FILTER(WHERE x.issue ~ '^(sales|project)_revenue_'),0) INTO exc,unresolved_total,unresolved_revenue FROM project_budget_live.erp_actual_exception_rollup x WHERE x.company_id=p_company AND x.fiscal_year=p_year;
 WITH a AS (
  SELECT fiscal_month FROM project_budget_live.erp_month WHERE company_id=p_company AND fiscal_year=p_year AND active_batch_id IS NOT NULL
 ), known AS (
  SELECT fiscal_month,sum(amount_sar) amount FROM project_budget_live.erp_actual_rollup x WHERE company_id=p_company AND fiscal_year=p_year AND scope IN('company','department','project','sales') GROUP BY fiscal_month
 ), unknowns AS (
  SELECT fiscal_month,sum(amount_sar) FILTER(WHERE issue !~ '^(sales|project)_revenue_') amount,sum(line_count) FILTER(WHERE issue !~ '^(sales|project)_revenue_') lines,sum(-amount_sar) FILTER(WHERE issue ~ '^(sales|project)_revenue_') revenue_unclassified FROM project_budget_live.erp_actual_exception_rollup WHERE company_id=p_company AND fiscal_year=p_year GROUP BY fiscal_month
 )
 SELECT jsonb_build_object('monthly',coalesce(jsonb_agg(jsonb_build_object('month',make_date(p_year,a.fiscal_month,1),'knownClassified',coalesce(k.amount,0),'unclassified',coalesce(u.amount,0),'unclassifiedRows',coalesce(u.lines,0),'unclassifiedRevenue',coalesce(u.revenue_unclassified,0),'sourceCostNet',coalesce(k.amount,0)+coalesce(u.amount,0)) ORDER BY a.fiscal_month),'[]'),
 'knownClassified',coalesce(sum(k.amount),0),'unclassifiedRevenue',coalesce(sum(u.revenue_unclassified),0),'unclassified',coalesce(sum(u.amount),0),'sourceCostNet',coalesce(sum(k.amount),0)+coalesce(sum(u.amount),0),'basis','Mapped costs plus mutually exclusive unresolved ERP ledger lines; unresolved classification is not confirmed cost')
 INTO reconciliation FROM a LEFT JOIN known k USING(fiscal_month) LEFT JOIN unknowns u USING(fiscal_month);
 res:=jsonb_set(res,'{totals}',res->'totals'||jsonb_build_object('actualClassified',(res->'totals'->>'actual')::numeric,
 'actualIncludingUnclassified',CASE WHEN (res->'totals'->>'actual') IS NOT NULL THEN (res->'totals'->>'actual')::numeric+unresolved_total END,'unclassified',unresolved_total,'unclassifiedRevenue',unresolved_revenue));
 ELSE exc:='[]';reconciliation:=NULL;END IF;
 warnings:=jsonb_build_array('Actual ERP cost supersedes displayed manual cost for its active month; original records retained. Actual costs are not payments.','Only original costs are included at company level. Allocation rows are memo for lower levels.','Project computed admin/finance/reserve shown separately; not added to avoid double counting.','Project billings are not recognized sales or collections; approved direct sales GL revenue is separate from billed project amounts; legacy overlapping income shown as memo. Conflicting billing schedules are omitted pending reconciliation in the existing master report.','Unapproved target rows do not affect the comparison; no target means budget unchanged.');
 IF EXISTS(SELECT 1 FROM project_budget_live.master_nonproject_amounts x JOIN project_budget_live.annual_plan p ON p.company_id=x.company_id AND p.month=x.month AND p.department_id IS NOT DISTINCT FROM x.department_id
 WHERE x.company_id=p_company AND x.lane='plan' AND p.fiscal_year=p_year AND (p_department IS NULL OR x.department_id=p_department) AND (NOT p_approved_only OR p.status='approved'))
 THEN warnings:=warnings||jsonb_build_array('Existing legacy plan overlaps annual schedule; legacy rows omitted for that scope/month pending reconciliation.'); END IF;
 IF full_scope AND EXISTS(SELECT 1 FROM jsonb_array_elements(res->'rows') r WHERE r->>'departmentId' IS NULL AND r->>'projectKey' IS NOT NULL) THEN warnings:=warnings||jsonb_build_array('Some project rows lack a unique department match. Retained at company total only; not allocated to a department.'); END IF;
 RETURN res||jsonb_build_object('coverage',coverage,'exceptions',exc,'reconciliation',reconciliation,'warnings',warnings);
END $function$;
CREATE OR REPLACE FUNCTION public.project_budget_department_bulk(p_company uuid, p_department bigint, p_year integer, p_rows jsonb, p_confirm text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE j jsonb; x record; m date; k text; c text; amount_value numeric; sr text; center text; pr bigint; po bigint; fp text; prior project_budget_live.department_bulk_batch; nr project_budget_live.annual_plan; goals jsonb; plans jsonb; preparations jsonb; summary jsonb; saved_goals jsonb; saved_plans jsonb:='[]'; output jsonb;
BEGIN
 PERFORM project_budget_live.annual_identity();
 IF p_company IS NULL OR p_department IS NULL OR NOT coalesce(project_budget_live.annual_edit(p_company,p_department),false) THEN RAISE EXCEPTION 'Department planning permission required' USING ERRCODE='42501'; END IF;
 IF p_year IS NULL OR p_year NOT BETWEEN 2000 AND 2199 OR jsonb_typeof(p_rows) IS DISTINCT FROM 'array' OR jsonb_array_length(p_rows) NOT BETWEEN 1 AND 1440 OR octet_length(p_rows::text)>1000000 THEN RAISE EXCEPTION 'Invalid workbook row count or fiscal year' USING ERRCODE='22023'; END IF;
 fp:=md5(p_rows::text);
 IF p_confirm IS NOT NULL AND p_confirm<>fp THEN RAISE EXCEPTION 'Workbook changed after preview' USING ERRCODE='22023'; END IF;
 -- Serializes repeated imports for the exact department/year. The financial
 -- tables' unique constraints still arbitrate concurrent normal edits.
 IF p_confirm IS NOT NULL THEN PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(p_company::text||'/'||p_department::text||'/'||p_year::text,0)); END IF;
 SELECT * INTO prior FROM project_budget_live.department_bulk_batch b WHERE b.company_id=p_company AND b.department_id=p_department AND b.fiscal_year=p_year AND b.fingerprint=fp;
 IF FOUND THEN
  IF prior.source_rows IS DISTINCT FROM p_rows THEN RAISE EXCEPTION 'Import fingerprint collision'; END IF;
  RETURN prior.result||jsonb_build_object('alreadyImported',true);
 END IF;
 FOR j IN SELECT value FROM jsonb_array_elements(p_rows) LOOP
  IF jsonb_typeof(j) IS DISTINCT FROM 'object' OR j - ARRAY['kind','month','category','amount','sourceRef','centerPath','projectId','orderId','lineId'] <> '{}'::jsonb THEN RAISE EXCEPTION 'Invalid workbook fields';END IF;
  k:=j->>'kind';m:=(j->>'month')::date;c:=btrim(j->>'category');amount_value:=(j->>'amount')::numeric;sr:=coalesce(btrim(j->>'sourceRef'),'');center:=coalesce(btrim(j->>'centerPath'),'');pr:=nullif(j->>'projectId','')::bigint;po:=nullif(j->>'orderId','')::bigint;
  PERFORM project_budget_live.annual_validate_period(p_year,m);
  IF k IS NULL OR k NOT IN ('goal_revenue','goal_cost','goal_capital','department_overhead','sales_revenue','sales_cost','project_prepare_revenue','project_prepare_cost') OR c IS NULL OR c IS DISTINCT FROM j->>'category' OR j->>'month' IS DISTINCT FROM to_char(m,'YYYY-MM-DD') OR amount_value IS NULL OR amount_value<0 OR amount_value<>round(amount_value,2) OR amount_value>9999999999999999.99
   OR length(sr) NOT BETWEEN 1 AND 200 OR length(center)>200 OR center~'(^/|/$|//|[[:space:]]/|/[[:space:]])' OR coalesce(j->>'lineId','')!~'^[A-Za-z0-9_-]{1,80}$'
   OR (k IN ('goal_revenue','sales_revenue','project_prepare_revenue'))<>(c='revenue')
   OR ((k='goal_capital')<>(c='capital_asset_additions'))
   OR (c NOT IN('revenue','capital_asset_additions') AND NOT EXISTS(SELECT FROM jsonb_array_elements(project_budget_live.company_cost_categories(p_company)) v WHERE v->>'category_key'=c AND coalesce((v->>'enabled')::boolean,false)))
   THEN RAISE EXCEPTION 'Invalid row kind, category, amount, reference or center path'; END IF;
  IF k LIKE 'project_prepare_%' THEN
   IF pr IS NULL OR po IS NULL OR pr::text IS DISTINCT FROM j->>'projectId' OR po::text IS DISTINCT FROM j->>'orderId' OR NOT coalesce(project_budget_live.annual_validate_project(p_company,p_department,pr),false)
    OR NOT coalesce(project_budget_live.workflow_role_allowed(p_company,p_department,'entry','add'),false)
    OR workspace_org_private.shared_project_order_company(po) IS DISTINCT FROM p_company
    OR NOT EXISTS(SELECT FROM budget_v2.orders o WHERE o.id=po AND o.project_id=pr AND (o.primary_department_id=p_department OR p_department=ANY(o.secondary_department_ids)))
    THEN RAISE EXCEPTION 'Project preparation requires an existing authorized project and exact order' USING ERRCODE='42501'; END IF;
  ELSIF pr IS NOT NULL OR po IS NOT NULL THEN RAISE EXCEPTION 'Only project preparation rows may contain project and order IDs'; END IF;
 END LOOP;
 IF EXISTS(SELECT FROM jsonb_array_elements(p_rows) q GROUP BY lower(q->>'lineId') HAVING count(*)>1)
 OR EXISTS(SELECT FROM jsonb_array_elements(p_rows) q GROUP BY q->>'kind',q->>'month',q->>'category',lower(coalesce(btrim(q->>'centerPath'),'')),lower(btrim(q->>'sourceRef')),q->>'projectId',q->>'orderId' HAVING count(*)>1)
 THEN RAISE EXCEPTION 'Duplicate workbook line or source reference';END IF;
 -- Never sum an explicit parent total with children for the same lane/month/category.
 IF EXISTS(SELECT FROM jsonb_array_elements(p_rows) a CROSS JOIN jsonb_array_elements(p_rows) b WHERE a->>'lineId'<>b->>'lineId' AND a->>'kind'=b->>'kind' AND a->>'month'=b->>'month' AND a->>'category'=b->>'category' AND a->>'projectId' IS NOT DISTINCT FROM b->>'projectId' AND a->>'orderId' IS NOT DISTINCT FROM b->>'orderId'
  AND (coalesce(btrim(a->>'centerPath'),'')='' AND coalesce(btrim(b->>'centerPath'),'')<>'' OR lower(left(coalesce(btrim(b->>'centerPath'),''),length(coalesce(btrim(a->>'centerPath'),''))+1))=lower(coalesce(btrim(a->>'centerPath'),''))||'/'))
 THEN RAISE EXCEPTION 'Parent and child totals overlap; enter leaf-only rows';END IF;
 SELECT coalesce(jsonb_agg(jsonb_build_object('departmentId',p_department,'month',m1,'kind',kind1,'category',cat,'amount',amt,'sourceRef','Department workbook '||fp) ORDER BY m1,kind1,cat),'[]') INTO goals FROM (
 SELECT q->>'month' m1,CASE q->>'kind' WHEN 'goal_revenue' THEN 'revenue' WHEN 'goal_capital' THEN 'capital' ELSE 'cost' END kind1,q->>'category' cat,sum((q->>'amount')::numeric) amt FROM jsonb_array_elements(p_rows) q WHERE q->>'kind' IN('goal_revenue','goal_cost','goal_capital') GROUP BY 1,2,3) g;
 SELECT coalesce(jsonb_agg(jsonb_build_object('month',m1,'kind',kind1,'category',cat,'amount',amt) ORDER BY m1,kind1,cat),'[]') INTO plans FROM (
 SELECT q->>'month' m1,q->>'kind' kind1,q->>'category' cat,sum((q->>'amount')::numeric) amt FROM jsonb_array_elements(p_rows) q WHERE q->>'kind' IN('department_overhead','sales_revenue','sales_cost') GROUP BY 1,2,3) g;
 SELECT coalesce(jsonb_agg(q ORDER BY q->>'projectId',q->>'orderId',q->>'lineId'),'[]') INTO preparations FROM jsonb_array_elements(p_rows) q WHERE q->>'kind' LIKE 'project_prepare_%';
 IF EXISTS(SELECT FROM jsonb_array_elements(goals||plans) q WHERE (q->>'amount')::numeric>9999999999999999.99) THEN RAISE EXCEPTION 'Aggregated budget amount exceeds supported range';END IF;
 IF EXISTS(SELECT FROM jsonb_array_elements(goals) q JOIN project_budget_live.annual_baseline b ON b.company_id=p_company AND b.department_id=p_department AND b.fiscal_year=p_year AND b.month=(q->>'month')::date AND b.kind=q->>'kind' AND b.category=q->>'category')
 OR EXISTS(SELECT FROM jsonb_array_elements(plans) q JOIN project_budget_live.annual_plan b ON b.company_id=p_company AND b.department_id=p_department AND b.fiscal_year=p_year AND b.month=(q->>'month')::date AND b.kind=q->>'kind' AND b.category=q->>'category')
 OR EXISTS(SELECT FROM jsonb_array_elements(plans) q JOIN project_budget_live.master_nonproject_amounts b ON b.company_id=p_company AND b.department_id=p_department AND b.month=(q->>'month')::date AND b.lane='plan')
 THEN RAISE EXCEPTION 'Workbook overlaps an existing goal or non-project schedule. No rows changed; reconcile manually.';END IF;
 summary:=jsonb_build_object('fingerprint',fp,'goalRows',goals,'planRows',plans,'projectPreparations',preparations,'sourceCount',jsonb_array_length(p_rows),'alreadyImported',false);
 IF p_confirm IS NULL THEN RETURN summary; END IF;
 IF jsonb_array_length(goals)>0 THEN saved_goals:=public.project_budget_baseline_save(p_company,p_year,goals,true); ELSE saved_goals:=jsonb_build_object('rows','[]'::jsonb);END IF;
 FOR x IN SELECT * FROM jsonb_to_recordset(plans) z(month date,kind text,category text,amount numeric) LOOP
  INSERT INTO project_budget_live.annual_plan(company_id,fiscal_year,department_id,month,kind,category,amount_sar,source_ref,status,approved_by)
  VALUES(p_company,p_year,p_department,x.month,x.kind,x.category,x.amount,'Department workbook '||fp,'draft',NULL) RETURNING * INTO nr;
  PERFORM project_budget_live.annual_event(p_company,'plan',nr.id,'draft','Department workbook '||fp,NULL,to_jsonb(nr));
  saved_plans:=saved_plans||jsonb_build_array(project_budget_live.annual_plan_json(nr));
 END LOOP;
 output:=summary||jsonb_build_object('savedGoals',saved_goals,'savedPlans',saved_plans,'committed',true);
 INSERT INTO project_budget_live.department_bulk_batch(company_id,department_id,fiscal_year,fingerprint,source_rows,result) VALUES(p_company,p_department,p_year,fp,p_rows,output);
 RETURN output;
END $function$;
CREATE OR REPLACE FUNCTION public.project_budget_annual_target_save(p_company uuid, p_year integer, p_rows jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE j jsonb; oldrow project_budget_live.annual_target; newrow project_budget_live.annual_target; currentrow project_budget_live.annual_target;
 d bigint; p bigint; m date; k text;c text; a numeric; rid uuid; finance boolean; outrows jsonb:='[]'; revise_reason text;
BEGIN
 PERFORM project_budget_live.annual_identity();
 IF jsonb_typeof(p_rows) IS DISTINCT FROM 'array' OR jsonb_array_length(p_rows) NOT BETWEEN 1 AND 1440 THEN RAISE EXCEPTION 'Enter 1–1440 monthly target rows';END IF;
 finance:=project_budget_live.annual_finance(p_company);
 FOR j IN SELECT value FROM jsonb_array_elements(p_rows) LOOP
  d:=nullif(j->>'departmentId','')::bigint;p:=nullif(j->>'projectId','')::bigint;m:=(j->>'month')::date;k:=j->>'kind';c:=btrim(j->>'category');a:=(j->>'percent')::numeric;rid:=nullif(j->>'id','')::uuid;revise_reason:=coalesce(btrim(j->>'reason'),'');
  PERFORM project_budget_live.annual_validate_period(p_year,m);
  IF NOT coalesce(project_budget_live.annual_edit(p_company,d),false) OR NOT project_budget_live.annual_validate_project(p_company,d,p) THEN RAISE EXCEPTION 'Target edit permission or project scope required' USING ERRCODE='42501';END IF;
  IF k IS NULL OR k NOT IN('company_overhead','department_overhead','project_overhead','project_direct','sales_cost')
   OR (k='company_overhead')<>(d IS NULL) OR (k IN('project_overhead','project_direct'))<>(p IS NOT NULL)
   OR c IS NULL OR NOT(c=ANY(project_budget_live.report_catalog_keys(p_company)))
   OR (k='project_direct' AND c='administrative')
   OR a IS NULL OR a NOT BETWEEN 0 AND 100 OR a<>round(a,4) THEN RAISE EXCEPTION 'Invalid target scope, category or reduction percentage';END IF;
  -- Serialize revisions for a natural target identity, including when no target row exists yet.
  PERFORM pg_advisory_xact_lock(hashtextextended(concat_ws('|',p_company,p_year,coalesce(d::text,'-'),coalesce(p::text,'-'),m,k,c),0));
  SELECT * INTO currentrow FROM project_budget_live.annual_target x WHERE x.company_id=p_company AND x.fiscal_year=p_year AND x.department_id IS NOT DISTINCT FROM d
   AND x.project_id IS NOT DISTINCT FROM p AND x.month=m AND x.kind=k AND x.category=c AND x.status='approved' FOR UPDATE;
  IF currentrow.id IS NOT NULL AND finance AND length(revise_reason)=0 THEN RAISE EXCEPTION 'Provide a reason for an approved target revision';END IF;
  IF rid IS NOT NULL THEN
   SELECT * INTO oldrow FROM project_budget_live.annual_target x WHERE x.id=rid AND x.company_id=p_company AND x.fiscal_year=p_year FOR UPDATE;
   IF NOT FOUND OR oldrow.department_id IS DISTINCT FROM d OR oldrow.project_id IS DISTINCT FROM p THEN RAISE EXCEPTION 'Unknown or unauthorized target' USING ERRCODE='42501';END IF;
   IF oldrow.version IS DISTINCT FROM (j->>'version')::int THEN RAISE EXCEPTION 'Target changed; refresh';END IF;
   IF oldrow.month<>m OR oldrow.kind<>k OR oldrow.category<>c OR oldrow.status NOT IN('draft','returned','approved') THEN RAISE EXCEPTION 'Target identity or stage cannot change';END IF;
   IF oldrow.status='approved' AND oldrow.id IS DISTINCT FROM currentrow.id THEN RAISE EXCEPTION 'Target has been superseded';END IF;
   IF oldrow.status='draft' AND oldrow.base_active_id IS DISTINCT FROM currentrow.id THEN RAISE EXCEPTION 'Target baseline changed; create a fresh proposal';END IF;
  ELSE
   IF finance AND currentrow.id IS NOT NULL THEN RAISE EXCEPTION 'Select the currently approved target when revising';END IF;
   oldrow:=NULL;
  END IF;
  IF finance AND currentrow.id IS NOT NULL THEN
    UPDATE project_budget_live.annual_target SET status='superseded',version=version+1,updated_by=auth.uid(),updated_at=clock_timestamp() WHERE id=currentrow.id;
    PERFORM project_budget_live.annual_event(p_company,'target',currentrow.id,'superseded',revise_reason,to_jsonb(currentrow),to_jsonb(x)) FROM project_budget_live.annual_target x WHERE x.id=currentrow.id;
  END IF;
  IF oldrow.id IS NOT NULL AND oldrow.status IN('draft','returned') THEN
   UPDATE project_budget_live.annual_target SET reduction_pct=a,base_active_id=currentrow.id,status=CASE WHEN finance THEN 'approved' ELSE 'draft' END,approved_by=CASE WHEN finance THEN auth.uid() END,
   version=version+1,updated_by=auth.uid(),updated_at=clock_timestamp() WHERE id=oldrow.id RETURNING * INTO newrow;
  ELSE
   INSERT INTO project_budget_live.annual_target(company_id,fiscal_year,department_id,project_id,month,kind,category,reduction_pct,status,approved_by,base_active_id)
   VALUES(p_company,p_year,d,p,m,k,c,a,CASE WHEN finance THEN 'approved' ELSE 'draft' END,CASE WHEN finance THEN auth.uid() END,currentrow.id) RETURNING * INTO newrow;
  END IF;
  PERFORM project_budget_live.annual_event(p_company,'target',newrow.id,CASE WHEN finance THEN 'finance_direct' ELSE 'proposal' END,revise_reason,CASE WHEN oldrow.id=newrow.id THEN to_jsonb(oldrow) END,to_jsonb(newrow));
  outrows:=outrows||jsonb_build_array(project_budget_live.annual_target_json(newrow));
 END LOOP;
 RETURN jsonb_build_object('rows',outrows);
END $function$;

REVOKE ALL ON FUNCTION project_budget_live.annual_plan_json(project_budget_live.annual_plan) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.project_budget_annual_plan_save(uuid,integer,jsonb),public.project_budget_annual_plan_action(uuid,uuid,integer,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.project_budget_annual_plan_save(uuid,integer,jsonb),public.project_budget_annual_plan_action(uuid,uuid,integer,text,text) TO authenticated;
COMMIT;
