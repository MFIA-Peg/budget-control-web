CREATE TABLE project_budget_live.annual_baseline (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 company_id uuid NOT NULL REFERENCES pras_private.companies(id),
 fiscal_year integer NOT NULL CHECK(fiscal_year BETWEEN 2000 AND 2199),
 department_id bigint REFERENCES budget_v2.departments(id),
 month date NOT NULL,
 kind text NOT NULL CHECK(kind IN('revenue','cost')),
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
 CHECK((kind='revenue')=(category='revenue')),
 CHECK((status='approved')=(approved_by IS NOT NULL))
);
CREATE UNIQUE INDEX annual_baseline_dimension ON project_budget_live.annual_baseline(company_id,fiscal_year,department_id,month,kind,category) NULLS NOT DISTINCT;
CREATE INDEX annual_baseline_period ON project_budget_live.annual_baseline(company_id,fiscal_year,month,status);

CREATE TABLE project_budget_live.baseline_events(
 event_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,company_id uuid NOT NULL,record_id uuid NOT NULL,action text NOT NULL,actor uuid NOT NULL DEFAULT auth.uid(),at_time timestamptz NOT NULL DEFAULT clock_timestamp(),reason text NOT NULL DEFAULT '',before_record jsonb,after_record jsonb NOT NULL
);
ALTER TABLE project_budget_live.annual_baseline ENABLE ROW LEVEL SECURITY;
ALTER TABLE project_budget_live.baseline_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON project_budget_live.annual_baseline,project_budget_live.baseline_events FROM PUBLIC,anon,authenticated;
REVOKE ALL ON SEQUENCE project_budget_live.baseline_events_event_id_seq FROM PUBLIC,anon,authenticated;
CREATE FUNCTION project_budget_live.baseline_event(co uuid,entity text,rid uuid,act text,why text,before_row jsonb,after_row jsonb) RETURNS void LANGUAGE sql SET search_path='' AS $$
 INSERT INTO project_budget_live.baseline_events(company_id,record_id,action,reason,before_record,after_record) VALUES(co,rid,act,coalesce(why,''),before_row,after_row)
$$;
CREATE FUNCTION project_budget_live.baseline_json(x project_budget_live.annual_baseline) RETURNS jsonb LANGUAGE sql STABLE SET search_path='' AS $$
 SELECT jsonb_build_object('id',x.id,'version',x.version,'departmentId',x.department_id::text,'month',x.month,'kind',x.kind,'category',x.category,'amount',x.amount_sar,'status',x.status,'sourceRef',x.source_ref)
$$;
REVOKE ALL ON FUNCTION project_budget_live.baseline_event(uuid,text,uuid,text,text,jsonb,jsonb),project_budget_live.baseline_json(project_budget_live.annual_baseline) FROM PUBLIC,anon,authenticated;
CREATE FUNCTION public.project_budget_baseline_save(p_company uuid,p_year integer,p_rows jsonb,p_force_draft boolean DEFAULT false) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE j jsonb; oldrow project_budget_live.annual_baseline; newrow project_budget_live.annual_baseline; d bigint; m date; k text;c text; a numeric; sr text; rid uuid; finance boolean; outrows jsonb:='[]';
BEGIN
 PERFORM project_budget_live.annual_identity();
 IF jsonb_typeof(p_rows) IS DISTINCT FROM 'array' OR jsonb_array_length(p_rows) NOT BETWEEN 1 AND 1440 THEN RAISE EXCEPTION 'Enter 1–1440 monthly rows';END IF;
 finance:=project_budget_live.annual_finance(p_company) AND NOT coalesce(p_force_draft,false);
 FOR j IN SELECT value FROM jsonb_array_elements(p_rows) LOOP
  d:=nullif(j->>'departmentId','')::bigint;m:=(j->>'month')::date;k:=j->>'kind';c:=btrim(j->>'category');a:=(j->>'amount')::numeric;sr:=coalesce(btrim(j->>'sourceRef'),'');rid:=nullif(j->>'id','')::uuid;
  PERFORM project_budget_live.annual_validate_period(p_year,m);
  IF NOT coalesce(project_budget_live.annual_edit(p_company,d),false) THEN RAISE EXCEPTION 'Annual plan edit permission required' USING ERRCODE='42501';END IF;
  IF k IS NULL OR k NOT IN('revenue','cost')
   OR c IS NULL OR (CASE WHEN k='revenue' THEN c<>'revenue' ELSE NOT(c=ANY(project_budget_live.report_catalog_keys(p_company))) END)
   OR (rid IS NULL AND k<>'revenue' AND NOT EXISTS(SELECT FROM jsonb_array_elements(project_budget_live.company_cost_categories(p_company)) x WHERE x->>'category_key'=c AND coalesce((x->>'enabled')::boolean,false)))
   OR a IS NULL OR a<0 OR a<>round(a,2) OR a>9999999999999999.99 OR length(sr)>250 THEN RAISE EXCEPTION 'Invalid annual plan amount, scope or category';END IF;
  IF rid IS NULL THEN
   INSERT INTO project_budget_live.annual_baseline(company_id,fiscal_year,department_id,month,kind,category,amount_sar,source_ref,status,approved_by)
    VALUES(p_company,p_year,d,m,k,c,a,sr,CASE WHEN finance THEN 'approved' ELSE 'draft' END,CASE WHEN finance THEN auth.uid() END) RETURNING * INTO newrow;
   PERFORM project_budget_live.baseline_event(p_company,'plan',newrow.id,CASE WHEN finance THEN 'finance_direct' ELSE 'draft' END,'',NULL,to_jsonb(newrow));
  ELSE
   SELECT * INTO oldrow FROM project_budget_live.annual_baseline x WHERE x.id=rid AND x.company_id=p_company AND x.fiscal_year=p_year FOR UPDATE;
   IF NOT FOUND OR oldrow.department_id IS DISTINCT FROM d THEN RAISE EXCEPTION 'Unknown or unauthorized annual row' USING ERRCODE='42501';END IF;
   IF oldrow.version IS DISTINCT FROM (j->>'version')::integer THEN RAISE EXCEPTION 'Row changed; refresh';END IF;
   IF oldrow.status NOT IN('draft','returned') THEN RAISE EXCEPTION 'Approved or submitted annual budget cannot be edited';END IF;
   IF oldrow.month<>m OR oldrow.kind<>k OR oldrow.category<>c THEN RAISE EXCEPTION 'Scope and category cannot change on an existing row';END IF;
   UPDATE project_budget_live.annual_baseline SET amount_sar=a,source_ref=sr,status=CASE WHEN finance THEN 'approved' ELSE 'draft' END,approved_by=CASE WHEN finance THEN auth.uid() END,version=version+1,updated_by=auth.uid(),updated_at=clock_timestamp() WHERE id=rid RETURNING * INTO newrow;
   PERFORM project_budget_live.baseline_event(p_company,'plan',newrow.id,CASE WHEN finance THEN 'finance_direct' ELSE 'edit' END,'',to_jsonb(oldrow),to_jsonb(newrow));
  END IF;
  outrows:=outrows||jsonb_build_array(project_budget_live.baseline_json(newrow));
 END LOOP;
 RETURN jsonb_build_object('rows',outrows);
END $$;
CREATE FUNCTION public.project_budget_baseline_action(p_company uuid,p_id uuid,p_version integer,p_action text,p_reason text DEFAULT '') RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE o project_budget_live.annual_baseline; n project_budget_live.annual_baseline; st text;
BEGIN
 PERFORM project_budget_live.annual_identity();
 SELECT * INTO o FROM project_budget_live.annual_baseline WHERE id=p_id AND company_id=p_company FOR UPDATE;
 IF NOT FOUND OR NOT coalesce(project_budget_live.annual_edit(p_company,o.department_id),false) THEN RAISE EXCEPTION 'Unknown or unauthorized annual row' USING ERRCODE='42501';END IF;
 IF p_version IS DISTINCT FROM o.version THEN RAISE EXCEPTION 'Row changed; refresh';END IF;
 IF p_action='submit' AND o.status IN('draft','returned') THEN st:='submitted';
 ELSIF p_action='approve' AND o.status='submitted' AND project_budget_live.annual_finance(p_company) THEN st:='approved';
 ELSIF p_action='return' AND o.status='submitted' AND project_budget_live.annual_finance(p_company) AND length(btrim(coalesce(p_reason,'')))>0 THEN st:='returned';
 ELSE RAISE EXCEPTION 'Invalid or unauthorized annual plan action' USING ERRCODE='42501';END IF;
 UPDATE project_budget_live.annual_baseline SET status=st,approved_by=CASE WHEN st='approved' THEN auth.uid() END,version=version+1,updated_by=auth.uid(),updated_at=clock_timestamp() WHERE id=p_id RETURNING * INTO n;
 PERFORM project_budget_live.baseline_event(p_company,'plan',p_id,p_action,p_reason,to_jsonb(o),to_jsonb(n));
 RETURN project_budget_live.baseline_json(n);
END $$;

CREATE FUNCTION public.project_budget_baseline_workspace(p_company uuid,p_year integer) RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE j jsonb;
BEGIN
 -- Existing workspace has same company, scope and MFA validation; discard other plan data.
 j:=public.project_budget_annual_workspace(p_company,p_year);
 RETURN (j-'projects'-'plans'-'targets')||jsonb_build_object('rows',coalesce((SELECT jsonb_agg(project_budget_live.baseline_json(b) ORDER BY b.month,b.department_id,b.kind,b.category) FROM project_budget_live.annual_baseline b
 WHERE b.company_id=p_company AND b.fiscal_year=p_year AND ((b.department_id IS NULL AND project_budget_live.annual_read_company(p_company)) OR (b.department_id IS NOT NULL AND project_budget_live.annual_read_department(p_company,b.department_id)))),'[]'::jsonb));
END $$;
REVOKE ALL ON FUNCTION public.project_budget_baseline_workspace(uuid,integer),public.project_budget_baseline_save(uuid,integer,jsonb,boolean),public.project_budget_baseline_action(uuid,uuid,integer,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.project_budget_baseline_workspace(uuid,integer),public.project_budget_baseline_save(uuid,integer,jsonb,boolean),public.project_budget_baseline_action(uuid,uuid,integer,text,text) TO authenticated;
-- Three independent lanes. Approved annual baseline is not the secured order budget.
CREATE FUNCTION public.project_budget_coverage_report(p_company uuid,p_year integer,p_department bigint DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE j jsonb;
BEGIN
 PERFORM project_budget_live.annual_identity();
 IF p_year IS NULL OR p_year NOT BETWEEN 2000 AND 2199 THEN RAISE EXCEPTION 'Invalid year';END IF;
 IF p_department IS NULL THEN
  IF NOT project_budget_live.annual_read_company(p_company) THEN RAISE EXCEPTION 'Company report denied' USING ERRCODE='42501';END IF;
 ELSIF NOT project_budget_live.annual_department(p_company,p_department) OR NOT project_budget_live.annual_read_department(p_company,p_department) THEN RAISE EXCEPTION 'Department report denied' USING ERRCODE='42501';END IF;
 WITH months AS (
 SELECT make_date(p_year,g,1) AS month FROM generate_series(1,12) g
 ), company_depts AS MATERIALIZED (
 SELECT DISTINCT shared_department_id id FROM workspace_org_private.company_departments WHERE company_id=p_company
 ), bas AS MATERIALIZED (
 SELECT month,department_id,sum(amount_sar) FILTER(WHERE kind='revenue') revenue,sum(amount_sar) FILTER(WHERE kind='cost') cost
 FROM project_budget_live.annual_baseline WHERE company_id=p_company AND fiscal_year=p_year AND status='approved'
 AND (department_id IS NULL OR department_id IN(SELECT id FROM company_depts))
 GROUP BY month,department_id
 ), rollup AS (
 SELECT month,CASE WHEN count(revenue)=(SELECT count(*) FROM company_depts) AND count(revenue)>0 THEN sum(revenue) END revenue,
 CASE WHEN count(cost)=(SELECT count(*) FROM company_depts) AND count(cost)>0 THEN sum(cost) END cost
 FROM bas WHERE department_id IS NOT NULL GROUP BY month
 ), baseline AS (
 SELECT m.month,CASE WHEN p_department IS NOT NULL THEN d.revenue WHEN c.month IS NOT NULL THEN c.revenue ELSE r.revenue END revenue,
 CASE WHEN p_department IS NOT NULL THEN d.cost WHEN c.month IS NOT NULL THEN c.cost ELSE r.cost END cost,
 CASE WHEN p_department IS NOT NULL THEN CASE WHEN d.month IS NULL THEN 'missing' ELSE 'department' END WHEN c.month IS NOT NULL THEN 'explicit_company' WHEN r.revenue IS NOT NULL AND r.cost IS NOT NULL THEN 'department_rollup' WHEN r.month IS NOT NULL THEN 'incomplete_department_rollup' ELSE 'missing' END basis
 FROM months m LEFT JOIN bas d ON d.month=m.month AND d.department_id=p_department LEFT JOIN bas c ON c.month=m.month AND c.department_id IS NULL LEFT JOIN rollup r ON r.month=m.month
 ), candidates AS MATERIALIZED (
 SELECT b.id,b.version,b.department_ids,b.reference_project_id,coalesce(b.reference_order_id,b.source_order_id) order_id,o.project_id,
 (o.id IS NOT NULL AND o.project_id IS NOT NULL AND (b.reference_project_id IS NULL OR b.reference_project_id=o.project_id)
 AND workspace_org_private.shared_project_company_exists(p_company,o.project_id)
 AND workspace_org_private.shared_project_order_company(o.id)=p_company AND nullif(btrim(o.order_number),'') IS NOT NULL
 AND (b.document->>'orderStatus' IS NULL OR b.document->>'orderStatus'='Purchase order received')
 AND (b.reference_order_id IS NULL OR b.source_order_id IS NULL OR b.reference_order_id=b.source_order_id)
 AND cardinality(b.department_ids)>0
 AND b.department_ids <@ ARRAY(SELECT id FROM company_depts)
 AND b.department_ids <@ array_prepend(o.primary_department_id,coalesce(o.secondary_department_ids,'{}'::bigint[]))
 AND EXISTS(SELECT FROM project_budget_live.report_projection_state x JOIN project_budget_live.report_budget_fact f ON f.budget_id=x.budget_id WHERE x.budget_id=b.id AND x.version=b.version AND x.company_id=p_company AND f.currency='SAR')
 ) verified
 FROM project_budget_live.budgets b LEFT JOIN budget_v2.orders o ON o.id=coalesce(b.reference_order_id,b.source_order_id)
 WHERE b.workflow_company_id=p_company AND b.stage='approved'
 ), identified AS MATERIALIZED (
 SELECT *,count(*) OVER(PARTITION BY order_id) duplicate_count FROM candidates WHERE order_id IS NOT NULL
 ), secured AS MATERIALIZED (
 SELECT * FROM identified WHERE verified AND duplicate_count=1
 ), costs AS (
 SELECT l.month,sum(l.cents)/100 amount
 FROM secured b JOIN project_budget_live.report_static_monthly l ON l.budget_id=b.id
 WHERE l.lane='plan' AND l.month BETWEEN make_date(p_year,1,1) AND make_date(p_year,12,1)
 AND l.category NOT IN('admin','finance','reserve')
 AND (p_department IS NULL OR p_department=ANY(b.department_ids) AND (
   EXISTS(SELECT FROM budget_v2.departments d WHERE d.id=p_department AND lower(btrim(d.name))=lower(btrim(l.department)))
   OR cardinality(b.department_ids)=1 AND nullif(btrim(l.department),'') IS NULL))
 GROUP BY l.month
 ), billing AS MATERIALIZED (
 SELECT b.id,b.department_ids,s.lane,s.explicit_allocation,e.month,
 sum(e.cents) FILTER(WHERE e.department_key='') total,
 sum(e.cents) FILTER(WHERE e.department_key<>'') parts,
 sum(e.cents) FILTER(WHERE e.department_key<>'' AND EXISTS(SELECT FROM budget_v2.departments d WHERE d.id=p_department AND lower(btrim(d.name))=lower(btrim(e.department_key)))) dept_part
 FROM secured b JOIN project_budget_live.report_billing_source s ON s.budget_id=b.id JOIN project_budget_live.report_billing_period e ON e.budget_id=b.id AND e.lane=s.lane
 WHERE e.month BETWEEN make_date(p_year,1,1) AND make_date(p_year,12,1)
 AND e.metric=CASE WHEN s.lane='plan' THEN 'invoicePlan' ELSE 'invoiceActual' END
 GROUP BY b.id,b.department_ids,s.lane,s.explicit_allocation,e.month
 ), bill AS (
 SELECT month,sum(CASE WHEN p_department IS NULL THEN total WHEN cardinality(department_ids)=1 AND p_department=department_ids[1] THEN total WHEN p_department=ANY(department_ids) AND explicit_allocation AND parts=total THEN dept_part END) FILTER(WHERE lane='plan')/100 revenue,
 sum(CASE WHEN p_department IS NULL THEN total WHEN cardinality(department_ids)=1 AND p_department=department_ids[1] THEN total WHEN p_department=ANY(department_ids) AND explicit_allocation AND parts=total THEN dept_part END) FILTER(WHERE lane='actual')/100 actual_billing
 FROM billing GROUP BY month
 ), active AS MATERIALIZED (
 SELECT make_date(fiscal_year,fiscal_month,1) AS month,latest_through,closed FROM project_budget_live.erp_month WHERE company_id=p_company AND fiscal_year=p_year AND active_batch_id IS NOT NULL
 ), actual_cost AS (
 SELECT make_date(fiscal_year,fiscal_month,1) AS month,sum(amount_sar) amount
 FROM project_budget_live.erp_actual_rollup WHERE company_id=p_company AND fiscal_year=p_year
 AND scope IN('company','department','project','sales') AND (p_department IS NULL OR department_id=p_department)
 GROUP BY 1
 ), actual_sales AS (
 SELECT make_date(fiscal_year,fiscal_month,1) AS month,sum(amount_sar) amount
 FROM project_budget_live.erp_sales_revenue_rollup WHERE company_id=p_company AND fiscal_year=p_year AND (p_department IS NULL OR department_id=p_department)
 GROUP BY 1
 ), unresolved AS (
 SELECT make_date(fiscal_year,fiscal_month,1) AS month,sum(amount_sar) FILTER(WHERE issue NOT LIKE 'sales_revenue_%') cost_unclassified,sum(-amount_sar) FILTER(WHERE issue LIKE 'sales_revenue_%') revenue_unclassified,sum(line_count) line_count
 FROM project_budget_live.erp_actual_exception_rollup WHERE p_department IS NULL AND company_id=p_company AND fiscal_year=p_year GROUP BY 1
 ), rows AS (
 SELECT m.month,b.revenue annual_revenue,b.cost annual_cost,b.basis,
 coalesce(s.revenue,0) secured_revenue,coalesce(c.amount,0) secured_cost,
 CASE WHEN a.month IS NOT NULL THEN coalesce(x.amount,0) END actual_cost,
 sa.amount actual_sales,s.actual_billing,
 a.latest_through,a.closed,u.cost_unclassified,u.revenue_unclassified,u.line_count
 FROM months m JOIN baseline b USING(month) LEFT JOIN bill s USING(month) LEFT JOIN costs c USING(month) LEFT JOIN active a USING(month) LEFT JOIN actual_cost x USING(month) LEFT JOIN actual_sales sa USING(month) LEFT JOIN unresolved u USING(month)
 ), totals AS (
 SELECT CASE WHEN count(annual_revenue)=12 THEN sum(annual_revenue) END annual_revenue,CASE WHEN count(annual_cost)=12 THEN sum(annual_cost) END annual_cost,
 sum(secured_revenue) secured_revenue,sum(secured_cost) secured_cost,sum(actual_cost) actual_cost,sum(actual_sales) actual_sales,sum(actual_billing) actual_billing,count(actual_cost) actual_months,count(annual_revenue) baseline_revenue_months,count(annual_cost) baseline_cost_months,sum(cost_unclassified) cost_unclassified,sum(revenue_unclassified) revenue_unclassified,sum(line_count) unclassified_rows
 FROM rows
 )
 SELECT jsonb_build_object('companyId',p_company,'year',p_year,'departmentId',p_department::text,
 'monthly',(SELECT jsonb_agg(jsonb_build_object('month',month,'annualRevenue',annual_revenue,'annualCost',annual_cost,'annualProfit',annual_revenue-annual_cost,'securedRevenue',secured_revenue,'securedCost',secured_cost,'securedProfit',secured_revenue-secured_cost,
 'actualCost',actual_cost,'actualSalesRevenue',actual_sales,'actualProjectBilling',actual_billing,'actualRevenue',NULL::numeric,'actualProfit',NULL::numeric,
 'coveragePct',CASE WHEN annual_revenue>0 THEN secured_revenue/annual_revenue*100 END,'revenueGap',annual_revenue-secured_revenue,'actualThrough',latest_through,'closed',coalesce(closed,false),'baselineBasis',basis,'unclassifiedCost',cost_unclassified,'unclassifiedRevenue',revenue_unclassified,'unclassifiedRows',line_count) ORDER BY month) FROM rows),
 'totals',jsonb_build_object('annualRevenue',annual_revenue,'annualCost',annual_cost,'annualProfit',annual_revenue-annual_cost,'securedRevenue',secured_revenue,'securedCost',secured_cost,'securedProfit',secured_revenue-secured_cost,
 'actualCost',actual_cost,'actualSalesRevenue',actual_sales,'actualProjectBilling',actual_billing,'actualRevenue',NULL::numeric,'actualProfit',NULL::numeric,'coveragePct',CASE WHEN annual_revenue>0 THEN secured_revenue/annual_revenue*100 END,'revenueGap',annual_revenue-secured_revenue,
 'actualMonths',actual_months,'baselineRevenueMonths',baseline_revenue_months,'baselineCostMonths',baseline_cost_months,'unclassifiedCost',cost_unclassified,'unclassifiedRevenue',revenue_unclassified,'unclassifiedRows',unclassified_rows),
 'counts',jsonb_build_object('secured',(SELECT count(*) FROM secured WHERE p_department IS NULL OR p_department=ANY(department_ids)),
 'missingBilling',(SELECT count(*) FROM secured b WHERE (p_department IS NULL OR p_department=ANY(department_ids)) AND NOT EXISTS(SELECT FROM project_budget_live.report_billing_source x WHERE x.budget_id=b.id AND x.lane='plan')), 'excluded',(SELECT count(*) FROM candidates x WHERE (p_department IS NULL OR p_department=ANY(department_ids)) AND NOT EXISTS(SELECT FROM secured y WHERE y.id=x.id))),
 'warnings',jsonb_build_array('Annual baseline is original approved goals, never added to secured orders. Missing months are not zero; full-year baseline totals require 12 approved months.','Explicit company monthly goals represent the entire company and override department rollup for that month; a fallback rollup requires every department and excludes separately managed overhead unless included in department allowances.','Secured includes uniquely linked approved client PO budgets with current SAR projections. Multiple approved budgets for one order, preliminary, missing/invalid links or stale projections excluded for reconciliation.','Secured excludes legacy computed overhead, financing and reserves to avoid mixing company/department allowances; department billing shown only for verified reconciled allocations.','Actual costs are posted ERP mapped lines only, not purchases or payments. Missing months null; coverage can be partial. Actual recognized sales GL and project issued billings are separate; recognized total actual revenue/profit remains unavailable.','Direct Sales annual targets do not establish secured work.'))
 INTO j FROM totals;
 RETURN j;
END $$;
REVOKE ALL ON FUNCTION public.project_budget_coverage_report(uuid,integer,bigint) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.project_budget_coverage_report(uuid,integer,bigint) TO authenticated;
-- Recognized ERP project revenue extension. No live actuals may have been imported before this migration.

DO $$ BEGIN IF EXISTS(SELECT FROM project_budget_live.erp_month WHERE active_batch_id IS NOT NULL) OR EXISTS(SELECT FROM project_budget_live.erp_import_batch WHERE state='staging') THEN RAISE EXCEPTION 'Active or staged ERP actuals require reconciliation before revenue extension'; END IF; END $$;

ALTER TABLE project_budget_live.erp_actual_lines DROP CONSTRAINT erp_sales_revenue_check, ADD CONSTRAINT erp_sales_revenue_check CHECK(cost_key IS DISTINCT FROM 'revenue' OR (scope IN ('sales','project') AND cost_role='non_operating'));

CREATE FUNCTION project_budget_live.erp_project_revenue_dimension(p_company uuid,r jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path TO '' AS $$
DECLARE a project_budget_live.erp_mapping%rowtype;d project_budget_live.erp_mapping%rowtype;p project_budget_live.erp_mapping%rowtype;
 category text:=project_budget_live.erp_norm(r->>'account_category');flag text:=project_budget_live.erp_norm(r->>'expense_flag');
 cost_key text;cost_role text; issue text;dept bigint;proj bigint;allowed_depts bigint[];candidate_project bigint;candidate_count bigint;candidate_depts bigint[];scope text;dept_code text:=btrim(coalesce(r->>'department_code',''));dept_name text:=btrim(coalesce(r->>'department_name',''));project_code text:=btrim(coalesce(r->>'project_code',''));project_name text:=btrim(coalesce(r->>'project_name',''));
BEGIN
 cost_key:='revenue';cost_role:='non_operating';
 IF project_budget_live.erp_norm(dept_code)<>'' OR project_budget_live.erp_norm(dept_name)<>'' THEN
  SELECT * INTO d FROM project_budget_live.erp_mapping WHERE company_id=p_company AND kind='department' AND code=dept_code;
  IF d.code IS NULL OR project_budget_live.erp_norm(d.name)<>project_budget_live.erp_norm(dept_name) THEN issue:='department_mapping_required';
  ELSIF d.target->>'scope'='company' THEN dept:=NULL;
  ELSE dept:=(d.target->>'department_id')::bigint;IF NOT coalesce(project_budget_live.master_scope(p_company,dept),false) THEN issue:='department_scope_changed';END IF;END IF;
 END IF;
 IF issue IS NULL AND d.target->>'scope'='company' AND d.target->>'override_project'='true' THEN
  scope:='company';dept:=NULL;proj:=NULL;
 ELSIF project_budget_live.erp_norm(project_code)<>'' OR project_budget_live.erp_norm(project_name)<>'' THEN
  SELECT * INTO p FROM project_budget_live.erp_mapping WHERE company_id=p_company AND kind='project' AND code=project_code;
  -- A new project can inherit an explicit, unique ERP identity already stored in the official customer order code. No fuzzy matching and no production project creation.
  IF p.code IS NULL AND issue IS NULL AND project_code ~ '^[0-9]+$' AND project_budget_live.erp_norm(project_name)<>'' THEN
   WITH matches AS (
    SELECT DISTINCT o.project_id,ad.dept_id department_id FROM budget_v2.orders o
    CROSS JOIN LATERAL regexp_match(btrim(coalesce(o.code,'')),'^([0-9]+)([[:space:]]*:[[:space:]]*|[[:space:]]*-[[:space:]]*|[[:space:]]+)(.+)$') rx(parts)
    CROSS JOIN LATERAL unnest(array_prepend(o.primary_department_id,coalesce(o.secondary_department_ids,'{}'::bigint[]))) AS ad(dept_id)
    WHERE ltrim(substring(btrim(o.code) FROM '^([0-9]+)'), '0')=ltrim(project_code,'0') AND ltrim(rx.parts[1],'0')=ltrim(project_code,'0') AND project_budget_live.erp_norm(rx.parts[3])=project_budget_live.erp_norm(project_name)
     AND COALESCE(project_budget_live.erp_project_scope_ok(p_company,ad.dept_id,o.project_id),false)
   ) SELECT count(DISTINCT project_id),min(project_id),array_agg(DISTINCT department_id ORDER BY department_id) INTO candidate_count,candidate_project,candidate_depts FROM matches;
   IF candidate_count=1 AND cardinality(candidate_depts)>0 THEN
    p.code:=project_code;p.name:=project_name;p.target:=jsonb_build_object('scope','project','project_id',candidate_project,'department_ids',candidate_depts);
   END IF;
  END IF;
  IF p.code IS NULL OR project_budget_live.erp_norm(p.name)<>project_budget_live.erp_norm(project_name) THEN issue:=coalesce(issue,'project_mapping_required');
  ELSIF issue IS NULL THEN
   scope:=p.target->>'scope';
   IF scope='source' THEN scope:=CASE WHEN dept IS NULL THEN 'company' ELSE 'department' END;proj:=NULL;
   ELSIF scope='company' THEN dept:=NULL;proj:=NULL;
   ELSIF scope='project' THEN
    SELECT array_agg(v::bigint ORDER BY v::bigint) INTO allowed_depts FROM jsonb_array_elements_text(p.target->'department_ids') v;
    proj:=(p.target->>'project_id')::bigint;
    IF dept IS NULL THEN
      IF cardinality(allowed_depts)=1 THEN dept:=allowed_depts[1];ELSE issue:='project_department_ambiguous';END IF;
    ELSIF NOT COALESCE(dept=ANY(allowed_depts),false) THEN issue:='project_department_conflict';END IF;
    IF issue IS NULL AND NOT COALESCE(project_budget_live.erp_project_scope_ok(p_company,dept,proj),false) THEN issue:='project_scope_changed';END IF;
   ELSE
    IF p.target->>'use_source_department'='true' THEN
      IF dept IS NULL THEN issue:='overhead_department_required';END IF;
    ELSE
      IF dept IS NOT NULL AND dept IS DISTINCT FROM (p.target->>'department_id')::bigint THEN issue:='project_department_conflict';END IF;
      dept:=(p.target->>'department_id')::bigint;
    END IF;proj:=NULL;
    IF issue IS NULL AND NOT COALESCE(project_budget_live.master_scope(p_company,dept),false) THEN issue:='department_scope_changed';END IF;
   END IF;
  END IF;
 ELSE scope:=CASE WHEN dept IS NULL THEN 'company' ELSE 'department' END;END IF;
 IF issue IS NOT NULL OR scope IS DISTINCT FROM 'project' THEN RETURN jsonb_build_object('scope','exception','issue','project_revenue_'||coalesce(issue,'project_mapping_required')); END IF;
 RETURN jsonb_build_object('scope',scope,'department_id',dept,'project_id',proj,'cost_key',cost_key,'cost_role',cost_role);
END $$;

REVOKE ALL ON FUNCTION project_budget_live.erp_project_revenue_dimension(uuid,jsonb) FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE FUNCTION project_budget_live.erp_classify(p_company uuid,r jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path='' AS $$
DECLARE s project_budget_live.sales_reference%rowtype; a project_budget_live.sales_revenue_account%rowtype; old jsonb; d project_budget_live.erp_mapping%rowtype;
 cat text:=project_budget_live.erp_norm(r->>'account_category'); flag text:=project_budget_live.erp_norm(r->>'expense_flag'); source_code text:=btrim(coalesce(r->>'project_code',''));
BEGIN
 SELECT * INTO s FROM project_budget_live.sales_reference WHERE company_id=p_company AND sales_reference.code=ltrim(source_code,'0');
 IF NOT FOUND THEN
  SELECT * INTO a FROM project_budget_live.sales_revenue_account WHERE company_id=p_company AND code=r->>'account_code';
  IF FOUND THEN
   old:=project_budget_live.erp_classify_without_sales(p_company,r||jsonb_build_object('project_code','','project_name','','department_code','','department_name',''));
   IF NOT a.enabled OR project_budget_live.erp_norm(a.name) IS DISTINCT FROM project_budget_live.erp_norm(r->>'account_name') OR a.category IS DISTINCT FROM cat OR a.expense_flag IS DISTINCT FROM flag OR old->>'scope' IS DISTINCT FROM 'ignore' THEN RETURN jsonb_build_object('scope','exception','issue','project_revenue_account_conflict'); END IF;
   RETURN project_budget_live.erp_project_revenue_dimension(p_company,r);
  ELSIF cat='revenue' THEN RETURN jsonb_build_object('scope','exception','issue','project_revenue_mapping_required'); END IF;
  RETURN project_budget_live.erp_classify_without_sales(p_company,r);
 END IF;
 -- Disabled references must not silently fall back to a project or department.
 -- Non-cost/non-revenue balance sheet lines are ignored before dimension checks.
 old:=project_budget_live.erp_classify_without_sales(p_company,r||jsonb_build_object('project_code','','project_name','','department_code','','department_name',''));
 SELECT * INTO a FROM project_budget_live.sales_revenue_account WHERE company_id=p_company AND sales_revenue_account.code=r->>'account_code';
 IF old->>'scope'='ignore' AND a.code IS NULL AND cat<>'revenue' THEN RETURN old; END IF;
 -- Previously approved corporate-cost override takes precedence over project/sales dimensions.
 -- It is not a revenue override: exact sales revenue/account mismatches still stay unresolved.
 IF a.code IS NULL AND cat<>'revenue' AND old->>'scope'='company' AND old->>'cost_key' IS NOT NULL THEN
  SELECT * INTO d FROM project_budget_live.erp_mapping WHERE company_id=p_company AND kind='department' AND erp_mapping.code=btrim(r->>'department_code');
  IF d.code IS NOT NULL AND project_budget_live.erp_norm(d.name)=project_budget_live.erp_norm(r->>'department_name') AND d.target->>'scope'='company' AND d.target->>'override_project'='true' THEN
   RETURN project_budget_live.erp_classify_without_sales(p_company,r);
  END IF;
 END IF;
 IF NOT s.enabled OR project_budget_live.erp_norm(s.name)<>project_budget_live.erp_norm(r->>'project_name') OR EXISTS(SELECT FROM project_budget_live.erp_mapping m WHERE m.company_id=p_company AND m.kind='project' AND ltrim(m.code,'0')=s.code AND m.target->>'scope'='project') OR EXISTS(SELECT FROM budget_v2.orders o CROSS JOIN LATERAL unnest(array_prepend(o.primary_department_id,coalesce(o.secondary_department_ids,'{}'::bigint[]))) dd(dept) WHERE ltrim(substring(btrim(o.code) FROM '^([0-9]+)'),'0')=s.code AND project_budget_live.erp_project_scope_ok(p_company,dd.dept,o.project_id)) THEN RETURN jsonb_build_object('scope','exception','issue',CASE WHEN a.code IS NOT NULL OR cat='revenue' THEN 'sales_revenue_reference_mismatch' ELSE 'sales_reference_mismatch' END);END IF;
 IF NOT coalesce(project_budget_live.master_scope(p_company,s.department_id),false) THEN RETURN jsonb_build_object('scope','exception','issue',CASE WHEN a.code IS NOT NULL OR cat='revenue' THEN 'sales_revenue_department_scope_changed' ELSE 'sales_department_scope_changed' END);END IF;
 IF project_budget_live.erp_norm(r->>'department_code')<>'' OR project_budget_live.erp_norm(r->>'department_name')<>'' THEN
  SELECT * INTO d FROM project_budget_live.erp_mapping WHERE company_id=p_company AND kind='department' AND erp_mapping.code=btrim(r->>'department_code');
  IF d.code IS NULL OR project_budget_live.erp_norm(d.name)<>project_budget_live.erp_norm(r->>'department_name') OR d.target->>'scope' IS DISTINCT FROM 'department' OR (d.target->>'department_id')::bigint IS DISTINCT FROM s.department_id THEN RETURN jsonb_build_object('scope','exception','issue',CASE WHEN a.code IS NOT NULL OR cat='revenue' THEN 'sales_revenue_department_conflict' ELSE 'sales_department_conflict' END); END IF;
 END IF;
 IF a.code IS NOT NULL THEN
  IF NOT a.enabled OR project_budget_live.erp_norm(a.name)<>project_budget_live.erp_norm(r->>'account_name') OR a.category IS DISTINCT FROM cat OR a.expense_flag IS DISTINCT FROM flag OR old->>'scope' IS DISTINCT FROM 'ignore' THEN RETURN jsonb_build_object('scope','exception','issue','sales_revenue_account_conflict'); END IF;
  RETURN jsonb_build_object('scope','sales','department_id',s.department_id,'project_id',NULL,'cost_key','revenue','cost_role','non_operating');
 ELSIF cat='revenue' THEN RETURN jsonb_build_object('scope','exception','issue','sales_revenue_mapping_required');
 ELSIF old->>'scope'='exception' THEN RETURN old;
 END IF;
 RETURN old||jsonb_build_object('scope',CASE WHEN old->>'cost_role'='direct' THEN 'sales' ELSE 'department' END,'department_id',s.department_id,'project_id',NULL);
END $$;

CREATE VIEW project_budget_live.erp_project_revenue_rollup AS
 SELECT m.company_id,m.fiscal_year,m.fiscal_month,d.trans_date,d.department_id,d.project_id,d.dr_sar,d.cr_sar,d.cr_sar-d.dr_sar amount_sar,d.line_count
 FROM project_budget_live.erp_month m JOIN project_budget_live.erp_actual_daily d ON d.month_id=m.id AND d.batch_id=m.active_batch_id
 WHERE d.scope='project' AND d.cost_key='revenue';
REVOKE ALL ON TABLE project_budget_live.erp_project_revenue_rollup FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE FUNCTION project_budget_live.erp_preview_core(p_batch uuid) RETURNS jsonb
LANGUAGE sql STABLE SET search_path TO '' AS $$
 WITH counts AS (
 SELECT month_id,coalesce(sum(dr_sar-cr_sar) FILTER(WHERE scope<>'exception' AND cost_key<>'revenue'),0) mapped_cost_amount,coalesce(sum(cr_sar-dr_sar) FILTER(WHERE scope='sales' AND cost_key='revenue'),0) sales_revenue_amount,coalesce(sum(cr_sar-dr_sar) FILTER(WHERE scope='project' AND cost_key='revenue'),0) project_revenue_amount,count(*) FILTER(WHERE scope<>'exception') mapped_rows,count(*) FILTER(WHERE scope='exception') exception_rows,
 COALESCE(sum(dr_sar) FILTER(WHERE scope<>'exception'),0) mapped_dr,COALESCE(sum(cr_sar) FILTER(WHERE scope<>'exception'),0) mapped_cr,
 COALESCE(sum(dr_sar) FILTER(WHERE scope='exception'),0) exception_dr,COALESCE(sum(cr_sar) FILTER(WHERE scope='exception'),0) exception_cr
 FROM project_budget_live.erp_actual_lines WHERE batch_id=p_batch GROUP BY month_id
 ), p AS (
 SELECT m.fiscal_year,m.fiscal_month,t.coverage_from,t.coverage_to,m.closed,t.previous_batch_id,
  t.expected_rows,t.received_rows,t.expected_posted,t.posted_rows,t.expected_dr,t.expected_cr,t.source_dr,t.source_cr,t.ignored_rows,t.ignored_dr,t.ignored_cr,
  coalesce(c.mapped_cost_amount,0) mapped_cost_amount,coalesce(c.sales_revenue_amount,0) sales_revenue_amount,coalesce(c.project_revenue_amount,0) project_revenue_amount,coalesce(c.mapped_rows,0) mapped_rows,coalesce(c.mapped_dr,0) mapped_dr,coalesce(c.mapped_cr,0) mapped_cr,coalesce(c.exception_rows,0) exception_rows,
  coalesce(c.exception_dr,0) exception_dr,coalesce(c.exception_cr,0) exception_cr,
  (t.received_rows=t.expected_rows AND t.posted_rows=t.expected_posted AND t.source_dr=t.expected_dr AND t.source_cr=t.expected_cr
   AND t.posted_rows=t.ignored_rows+coalesce(c.mapped_rows,0)+coalesce(c.exception_rows,0)
   AND t.source_dr=t.ignored_dr+coalesce(c.mapped_dr,0)+coalesce(c.exception_dr,0)
   AND t.source_cr=t.ignored_cr+coalesce(c.mapped_cr,0)+coalesce(c.exception_cr,0)
   AND m.active_batch_id IS NOT DISTINCT FROM t.previous_batch_id AND m.closed=t.was_closed) reconciled
 FROM project_budget_live.erp_import_period t JOIN project_budget_live.erp_month m ON m.id=t.month_id LEFT JOIN counts c ON c.month_id=m.id
 WHERE t.batch_id=p_batch
 ), result AS (
 SELECT jsonb_build_object('batch',b.id,'state',b.state,'mapping_version',b.map_version,'last_chunk',b.last_chunk,'sha256',b.sha256,'as_of',b.as_of,
 'ready',b.state='staging' AND b.map_version=(SELECT version FROM project_budget_live.erp_map_revision WHERE company_id=b.company_id) AND COALESCE(bool_and(p.reconciled),false),
 'periods',COALESCE(jsonb_agg(to_jsonb(p)||jsonb_build_object('mapped_amount',p.mapped_dr-p.mapped_cr,'exception_amount',p.exception_dr-p.exception_cr) ORDER BY p.fiscal_year,p.fiscal_month),'[]'::jsonb)) j
 FROM project_budget_live.erp_import_batch b JOIN p ON true WHERE b.id=p_batch GROUP BY b.id
 ) SELECT j||jsonb_build_object('token',encode(sha256(convert_to(j::text,'UTF8')),'hex')) FROM result
$$;

CREATE OR REPLACE FUNCTION public.project_budget_annual_report(p_company uuid,p_year integer,p_department bigint DEFAULT NULL,p_project bigint DEFAULT NULL,p_approved_only boolean DEFAULT true)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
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
END $$;

-- Three independent lanes. Approved annual baseline is not the secured order budget.
CREATE OR REPLACE FUNCTION public.project_budget_coverage_report(p_company uuid,p_year integer,p_department bigint DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE j jsonb;
BEGIN
 PERFORM project_budget_live.annual_identity();
 IF p_year IS NULL OR p_year NOT BETWEEN 2000 AND 2199 THEN RAISE EXCEPTION 'Invalid year';END IF;
 IF p_department IS NULL THEN
  IF NOT project_budget_live.annual_read_company(p_company) THEN RAISE EXCEPTION 'Company report denied' USING ERRCODE='42501';END IF;
 ELSIF NOT project_budget_live.annual_department(p_company,p_department) OR NOT project_budget_live.annual_read_department(p_company,p_department) THEN RAISE EXCEPTION 'Department report denied' USING ERRCODE='42501';END IF;
 WITH months AS (
 SELECT make_date(p_year,g,1) AS month FROM generate_series(1,12) g
 ), company_depts AS MATERIALIZED (
 SELECT DISTINCT shared_department_id id FROM workspace_org_private.company_departments WHERE company_id=p_company
 ), bas AS MATERIALIZED (
 SELECT month,department_id,sum(amount_sar) FILTER(WHERE kind='revenue') revenue,sum(amount_sar) FILTER(WHERE kind='cost') cost
 FROM project_budget_live.annual_baseline WHERE company_id=p_company AND fiscal_year=p_year AND status='approved'
 AND (department_id IS NULL OR department_id IN(SELECT id FROM company_depts))
 GROUP BY month,department_id
 ), rollup AS (
 SELECT month,CASE WHEN count(revenue)=(SELECT count(*) FROM company_depts) AND count(revenue)>0 THEN sum(revenue) END revenue,
 CASE WHEN count(cost)=(SELECT count(*) FROM company_depts) AND count(cost)>0 THEN sum(cost) END cost
 FROM bas WHERE department_id IS NOT NULL GROUP BY month
 ), baseline AS (
 SELECT m.month,CASE WHEN p_department IS NOT NULL THEN d.revenue WHEN c.month IS NOT NULL THEN c.revenue ELSE r.revenue END revenue,
 CASE WHEN p_department IS NOT NULL THEN d.cost WHEN c.month IS NOT NULL THEN c.cost ELSE r.cost END cost,
 CASE WHEN p_department IS NOT NULL THEN CASE WHEN d.month IS NULL THEN 'missing' ELSE 'department' END WHEN c.month IS NOT NULL THEN 'explicit_company' WHEN r.revenue IS NOT NULL AND r.cost IS NOT NULL THEN 'department_rollup' WHEN r.month IS NOT NULL THEN 'incomplete_department_rollup' ELSE 'missing' END basis
 FROM months m LEFT JOIN bas d ON d.month=m.month AND d.department_id=p_department LEFT JOIN bas c ON c.month=m.month AND c.department_id IS NULL LEFT JOIN rollup r ON r.month=m.month
 ), candidates AS MATERIALIZED (
 SELECT b.id,b.version,b.department_ids,b.reference_project_id,coalesce(b.reference_order_id,b.source_order_id) order_id,o.project_id,
 (o.id IS NOT NULL AND o.project_id IS NOT NULL AND (b.reference_project_id IS NULL OR b.reference_project_id=o.project_id)
 AND workspace_org_private.shared_project_company_exists(p_company,o.project_id)
 AND workspace_org_private.shared_project_order_company(o.id)=p_company AND nullif(btrim(o.order_number),'') IS NOT NULL
 AND (b.document->>'orderStatus' IS NULL OR b.document->>'orderStatus'='Purchase order received')
 AND (b.reference_order_id IS NULL OR b.source_order_id IS NULL OR b.reference_order_id=b.source_order_id)
 AND cardinality(b.department_ids)>0
 AND b.department_ids <@ ARRAY(SELECT id FROM company_depts)
 AND b.department_ids <@ array_prepend(o.primary_department_id,coalesce(o.secondary_department_ids,'{}'::bigint[]))
 AND EXISTS(SELECT FROM project_budget_live.report_projection_state x JOIN project_budget_live.report_budget_fact f ON f.budget_id=x.budget_id WHERE x.budget_id=b.id AND x.version=b.version AND x.company_id=p_company AND f.currency='SAR')
 ) verified
 FROM project_budget_live.budgets b LEFT JOIN budget_v2.orders o ON o.id=coalesce(b.reference_order_id,b.source_order_id)
 WHERE b.workflow_company_id=p_company AND b.stage='approved'
 ), identified AS MATERIALIZED (
 SELECT *,count(*) OVER(PARTITION BY order_id) duplicate_count FROM candidates WHERE order_id IS NOT NULL
 ), secured AS MATERIALIZED (
 SELECT * FROM identified WHERE verified AND duplicate_count=1
 ), costs AS (
 SELECT l.month,sum(l.cents)/100 amount
 FROM secured b JOIN project_budget_live.report_static_monthly l ON l.budget_id=b.id
 WHERE l.lane='plan' AND l.month BETWEEN make_date(p_year,1,1) AND make_date(p_year,12,1)
 AND l.category NOT IN('admin','finance','reserve')
 AND (p_department IS NULL OR p_department=ANY(b.department_ids) AND (
   EXISTS(SELECT FROM budget_v2.departments d WHERE d.id=p_department AND lower(btrim(d.name))=lower(btrim(l.department)))
   OR cardinality(b.department_ids)=1 AND nullif(btrim(l.department),'') IS NULL))
 GROUP BY l.month
 ), billing AS MATERIALIZED (
 SELECT b.id,b.department_ids,s.lane,s.explicit_allocation,e.month,
 sum(e.cents) FILTER(WHERE e.department_key='') total,
 sum(e.cents) FILTER(WHERE e.department_key<>'') parts,
 sum(e.cents) FILTER(WHERE e.department_key<>'' AND EXISTS(SELECT FROM budget_v2.departments d WHERE d.id=p_department AND lower(btrim(d.name))=lower(btrim(e.department_key)))) dept_part
 FROM secured b JOIN project_budget_live.report_billing_source s ON s.budget_id=b.id JOIN project_budget_live.report_billing_period e ON e.budget_id=b.id AND e.lane=s.lane
 WHERE e.month BETWEEN make_date(p_year,1,1) AND make_date(p_year,12,1)
 AND e.metric=CASE WHEN s.lane='plan' THEN 'invoicePlan' ELSE 'invoiceActual' END
 GROUP BY b.id,b.department_ids,s.lane,s.explicit_allocation,e.month
 ), bill AS (
 SELECT month,sum(CASE WHEN p_department IS NULL THEN total WHEN cardinality(department_ids)=1 AND p_department=department_ids[1] THEN total WHEN p_department=ANY(department_ids) AND explicit_allocation AND parts=total THEN dept_part END) FILTER(WHERE lane='plan')/100 revenue,
 sum(CASE WHEN p_department IS NULL THEN total WHEN cardinality(department_ids)=1 AND p_department=department_ids[1] THEN total WHEN p_department=ANY(department_ids) AND explicit_allocation AND parts=total THEN dept_part END) FILTER(WHERE lane='actual')/100 actual_billing
 FROM billing GROUP BY month
 ), active AS MATERIALIZED (
 SELECT make_date(fiscal_year,fiscal_month,1) AS month,latest_through,closed FROM project_budget_live.erp_month WHERE company_id=p_company AND fiscal_year=p_year AND active_batch_id IS NOT NULL
 ), actual_cost AS (
 SELECT make_date(fiscal_year,fiscal_month,1) AS month,sum(amount_sar) amount
 FROM project_budget_live.erp_actual_rollup WHERE company_id=p_company AND fiscal_year=p_year
 AND scope IN('company','department','project','sales') AND (p_department IS NULL OR department_id=p_department)
 GROUP BY 1
 ), actual_sales AS (
 SELECT make_date(fiscal_year,fiscal_month,1) AS month,sum(amount_sar) amount
 FROM project_budget_live.erp_sales_revenue_rollup WHERE company_id=p_company AND fiscal_year=p_year AND (p_department IS NULL OR department_id=p_department)
 GROUP BY 1
 ), actual_project AS (
 SELECT make_date(fiscal_year,fiscal_month,1) AS month,sum(amount_sar) amount
 FROM project_budget_live.erp_project_revenue_rollup WHERE company_id=p_company AND fiscal_year=p_year AND (p_department IS NULL OR department_id=p_department) GROUP BY 1
 ), quality AS (
 SELECT make_date(fiscal_year,fiscal_month,1) AS month,sum(line_count) all_exceptions,sum(line_count) FILTER(WHERE issue ~ '^(sales|project)_revenue_') revenue_exceptions
 FROM project_budget_live.erp_actual_exception_rollup WHERE company_id=p_company AND fiscal_year=p_year GROUP BY 1
 ), unresolved AS (
 SELECT make_date(fiscal_year,fiscal_month,1) AS month,sum(amount_sar) FILTER(WHERE issue !~ '^(sales|project)_revenue_') cost_unclassified,sum(-amount_sar) FILTER(WHERE issue ~ '^(sales|project)_revenue_') revenue_unclassified,sum(line_count) line_count
 FROM project_budget_live.erp_actual_exception_rollup WHERE p_department IS NULL AND company_id=p_company AND fiscal_year=p_year GROUP BY 1
 ), rows AS (
 SELECT m.month,b.revenue annual_revenue,b.cost annual_cost,b.basis,
 coalesce(s.revenue,0) secured_revenue,coalesce(c.amount,0) secured_cost,
 CASE WHEN a.month IS NOT NULL THEN coalesce(x.amount,0) END actual_cost,
 sa.amount actual_sales,s.actual_billing,pr.amount project_recognized,
 CASE WHEN sa.amount IS NOT NULL OR pr.amount IS NOT NULL THEN coalesce(sa.amount,0)+coalesce(pr.amount,0) END recognized_to_date,
 CASE WHEN a.closed AND a.latest_through >= (m.month+interval '1 month - 1 day')::date AND coalesce(q.revenue_exceptions,0)=0 AND (sa.amount IS NOT NULL OR pr.amount IS NOT NULL) THEN coalesce(sa.amount,0)+coalesce(pr.amount,0) END actual_revenue,
 CASE WHEN a.closed AND a.latest_through >= (m.month+interval '1 month - 1 day')::date AND coalesce(q.all_exceptions,0)=0 AND (sa.amount IS NOT NULL OR pr.amount IS NOT NULL) THEN coalesce(sa.amount,0)+coalesce(pr.amount,0)-coalesce(x.amount,0) END actual_profit,
 a.latest_through,a.closed,u.cost_unclassified,u.revenue_unclassified,u.line_count
 FROM months m JOIN baseline b USING(month) LEFT JOIN bill s USING(month) LEFT JOIN costs c USING(month) LEFT JOIN active a USING(month) LEFT JOIN actual_cost x USING(month) LEFT JOIN actual_sales sa USING(month) LEFT JOIN unresolved u USING(month) LEFT JOIN actual_project pr USING(month) LEFT JOIN quality q USING(month)
 ), totals AS (
 SELECT CASE WHEN count(annual_revenue)=12 THEN sum(annual_revenue) END annual_revenue,CASE WHEN count(annual_cost)=12 THEN sum(annual_cost) END annual_cost,
 sum(secured_revenue) secured_revenue,sum(secured_cost) secured_cost,sum(actual_cost) actual_cost,sum(actual_sales) actual_sales,sum(project_recognized) project_recognized,sum(recognized_to_date) recognized_to_date,CASE WHEN count(actual_revenue)>0 AND count(actual_revenue)=count(actual_cost) THEN sum(actual_revenue) END actual_revenue,CASE WHEN count(actual_profit)>0 AND count(actual_profit)=count(actual_cost) THEN sum(actual_profit) END actual_profit,sum(actual_billing) actual_billing,count(actual_cost) actual_months,count(annual_revenue) baseline_revenue_months,count(annual_cost) baseline_cost_months,sum(cost_unclassified) cost_unclassified,sum(revenue_unclassified) revenue_unclassified,sum(line_count) unclassified_rows
 FROM rows
 )
 SELECT jsonb_build_object('companyId',p_company,'year',p_year,'departmentId',p_department::text,
 'monthly',(SELECT jsonb_agg(jsonb_build_object('month',month,'annualRevenue',annual_revenue,'annualCost',annual_cost,'annualProfit',annual_revenue-annual_cost,'securedRevenue',secured_revenue,'securedCost',secured_cost,'securedProfit',secured_revenue-secured_cost,
 'actualCost',actual_cost,'actualSalesRevenue',actual_sales,'actualProjectBilling',actual_billing,'actualProjectRecognizedRevenue',project_recognized,'recognizedRevenueToDate',recognized_to_date,'actualRevenue',actual_revenue,'actualProfit',actual_profit,
 'coveragePct',CASE WHEN annual_revenue>0 THEN secured_revenue/annual_revenue*100 END,'revenueGap',annual_revenue-secured_revenue,'actualThrough',latest_through,'closed',coalesce(closed,false),'baselineBasis',basis,'unclassifiedCost',cost_unclassified,'unclassifiedRevenue',revenue_unclassified,'unclassifiedRows',line_count) ORDER BY month) FROM rows),
 'totals',jsonb_build_object('annualRevenue',annual_revenue,'annualCost',annual_cost,'annualProfit',annual_revenue-annual_cost,'securedRevenue',secured_revenue,'securedCost',secured_cost,'securedProfit',secured_revenue-secured_cost,
 'actualCost',actual_cost,'actualSalesRevenue',actual_sales,'actualProjectBilling',actual_billing,'actualProjectRecognizedRevenue',project_recognized,'recognizedRevenueToDate',recognized_to_date,'actualRevenue',actual_revenue,'actualProfit',actual_profit,'coveragePct',CASE WHEN annual_revenue>0 THEN secured_revenue/annual_revenue*100 END,'revenueGap',annual_revenue-secured_revenue,
 'actualMonths',actual_months,'baselineRevenueMonths',baseline_revenue_months,'baselineCostMonths',baseline_cost_months,'unclassifiedCost',cost_unclassified,'unclassifiedRevenue',revenue_unclassified,'unclassifiedRows',unclassified_rows),
 'counts',jsonb_build_object('secured',(SELECT count(*) FROM secured WHERE p_department IS NULL OR p_department=ANY(department_ids)),
 'missingBilling',(SELECT count(*) FROM secured b WHERE (p_department IS NULL OR p_department=ANY(department_ids)) AND NOT EXISTS(SELECT FROM project_budget_live.report_billing_source x WHERE x.budget_id=b.id AND x.lane='plan')), 'excluded',(SELECT count(*) FROM candidates x WHERE (p_department IS NULL OR p_department=ANY(department_ids)) AND NOT EXISTS(SELECT FROM secured y WHERE y.id=x.id))),
 'warnings',jsonb_build_array('Annual baseline is original approved goals, never added to secured orders. Missing months are not zero; full-year baseline totals require 12 approved months.','Explicit company monthly goals represent the entire company and override department rollup for that month; a fallback rollup requires every department and excludes separately managed overhead unless included in department allowances.','Secured includes uniquely linked approved client PO budgets with current SAR projections. Multiple approved budgets for one order, preliminary, missing/invalid links or stale projections excluded for reconciliation.','Secured excludes legacy computed overhead, financing and reserves to avoid mixing company/department allowances; department billing shown only for verified reconciled allocations.','Actual costs are posted ERP mapped lines only, not purchases or payments. Missing months null; coverage can be partial. Actual revenue uses approved posted ERP revenue and contra-revenue only. Project invoice billing is separate. Open-period recognized revenue is partial to date; comparable actual profit requires a closed complete month and no unresolved ledger lines.','Direct Sales annual targets do not establish secured work.'))
 INTO j FROM totals;
 RETURN j;
END $$;
REVOKE ALL ON FUNCTION public.project_budget_coverage_report(uuid,integer,bigint) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.project_budget_coverage_report(uuid,integer,bigint) TO authenticated;


UPDATE project_budget_live.erp_map_revision m SET version=version+1 WHERE EXISTS(SELECT FROM project_budget_live.sales_revenue_account a WHERE a.company_id=m.company_id);
-- Optional department workbook: all financial inserts remain draft.
-- Apply AFTER annual baseline migration. Project preparations are reconciliation
-- records only; no secured budget or project/order definition is created.
CREATE TABLE project_budget_live.department_bulk_batch(
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 company_id uuid NOT NULL REFERENCES pras_private.companies(id),
 department_id bigint NOT NULL REFERENCES budget_v2.departments(id),
 fiscal_year integer NOT NULL CHECK(fiscal_year BETWEEN 2000 AND 2199),
 fingerprint text NOT NULL CHECK(length(fingerprint)=32),
 source_rows jsonb NOT NULL,
 result jsonb NOT NULL,
 created_by uuid NOT NULL DEFAULT auth.uid(),
 created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 UNIQUE(company_id,department_id,fiscal_year,fingerprint)
);
ALTER TABLE project_budget_live.department_bulk_batch ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE project_budget_live.department_bulk_batch FROM PUBLIC,anon,authenticated;
CREATE FUNCTION public.project_budget_department_bulk(p_company uuid,p_department bigint,p_year int,p_rows jsonb,p_confirm text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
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
  IF k IS NULL OR k NOT IN ('goal_revenue','goal_cost','department_overhead','sales_revenue','sales_cost','project_prepare_revenue','project_prepare_cost') OR c IS NULL OR c IS DISTINCT FROM j->>'category' OR j->>'month' IS DISTINCT FROM to_char(m,'YYYY-MM-DD') OR amount_value IS NULL OR amount_value<0 OR amount_value<>round(amount_value,2) OR amount_value>9999999999999999.99
   OR length(sr) NOT BETWEEN 1 AND 200 OR length(center)>200 OR center~'(^/|/$|//|[[:space:]]/|/[[:space:]])' OR coalesce(j->>'lineId','')!~'^[A-Za-z0-9_-]{1,80}$'
   OR (k IN ('goal_revenue','sales_revenue','project_prepare_revenue'))<>(c='revenue')
   OR (c<>'revenue' AND NOT EXISTS(SELECT FROM jsonb_array_elements(project_budget_live.company_cost_categories(p_company)) v WHERE v->>'category_key'=c AND coalesce((v->>'enabled')::boolean,false)))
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
 SELECT q->>'month' m1,CASE q->>'kind' WHEN 'goal_revenue' THEN 'revenue' ELSE 'cost' END kind1,q->>'category' cat,sum((q->>'amount')::numeric) amt FROM jsonb_array_elements(p_rows) q WHERE q->>'kind' IN('goal_revenue','goal_cost') GROUP BY 1,2,3) g;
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
END $$;
REVOKE ALL ON FUNCTION public.project_budget_department_bulk(uuid,bigint,int,jsonb,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.project_budget_department_bulk(uuid,bigint,int,jsonb,text) TO authenticated;
