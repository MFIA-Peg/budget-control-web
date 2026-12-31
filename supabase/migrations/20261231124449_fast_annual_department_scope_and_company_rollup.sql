-- Compact authorized department directory. Keep existing scope and edit checks, avoid
-- repeating the same company/finance/controller checks for every project and row.
CREATE FUNCTION project_budget_live.annual_scope_directory(p_company uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path='' AS $$
DECLARE full_scope boolean; finance boolean; controller boolean; departments jsonb;
BEGIN
 full_scope:=coalesce(project_budget_live.annual_read_company(p_company),false);
 finance:=coalesce(project_budget_live.annual_finance(p_company),false);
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
END $$;
REVOKE ALL ON FUNCTION project_budget_live.annual_scope_directory(uuid) FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE FUNCTION public.project_budget_annual_company_directory()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE result jsonb:='[]'::jsonb; c record; access jsonb;
BEGIN
 PERFORM project_budget_live.annual_identity();
 FOR c IN SELECT id,name FROM pras_private.companies ORDER BY name,id LOOP
  access:=project_budget_live.annual_scope_directory(c.id);
  IF (access->>'canCompany')::boolean OR jsonb_array_length(access->'departments')>0 THEN
   result:=result||jsonb_build_array(access||jsonb_build_object('company_id',c.id,'name',c.name,
    'can_manage',project_budget_live.can_manage_cost_categories(c.id),'categories',project_budget_live.company_cost_categories(c.id)));
  END IF;
 END LOOP;RETURN result;
END $$;
REVOKE ALL ON FUNCTION public.project_budget_annual_company_directory() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.project_budget_annual_company_directory() TO authenticated;

CREATE OR REPLACE FUNCTION public.project_budget_baseline_workspace(p_company uuid,p_year integer)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE access jsonb; rows jsonb;
BEGIN
 PERFORM project_budget_live.annual_identity();
 PERFORM project_budget_live.annual_validate_period(p_year,make_date(p_year,1,1));
 access:=project_budget_live.annual_scope_directory(p_company);
 IF NOT (access->>'canCompany')::boolean AND jsonb_array_length(access->'departments')=0 THEN
  RAISE EXCEPTION 'Annual budget access required' USING ERRCODE='42501';END IF;
 SELECT coalesce(jsonb_agg(project_budget_live.baseline_json(b) ORDER BY b.month,b.department_id,b.kind,b.category),'[]'::jsonb)
 INTO rows FROM project_budget_live.annual_baseline b WHERE b.company_id=p_company AND b.fiscal_year=p_year
 AND ((b.department_id IS NULL AND (access->>'canCompany')::boolean) OR b.department_id IN(
   SELECT (d->>'id')::bigint FROM jsonb_array_elements(access->'departments') d WHERE (d->>'canRead')::boolean));
 RETURN access||jsonb_build_object('companyId',p_company,'year',p_year,
 'categories',(SELECT coalesce(jsonb_agg(jsonb_build_object('key',c->>'category_key','label',c->>'label','enabled',coalesce((c->>'enabled')::boolean,false),'basis',c->>'basis') ORDER BY ord),'[]') FROM jsonb_array_elements(project_budget_live.company_cost_categories(p_company)) WITH ORDINALITY item(c,ord)),
 'rows',rows);
END $$;
REVOKE ALL ON FUNCTION public.project_budget_baseline_workspace(uuid,integer) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.project_budget_baseline_workspace(uuid,integer) TO authenticated;

CREATE FUNCTION public.project_budget_annual_project_choices(p_company uuid,p_department bigint DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE access jsonb; result jsonb;
BEGIN
 PERFORM project_budget_live.annual_identity();
 access:=project_budget_live.annual_scope_directory(p_company);
 IF p_department IS NULL THEN
  IF NOT (access->>'canCompany')::boolean THEN RAISE EXCEPTION 'Company report denied' USING ERRCODE='42501';END IF;
 ELSIF NOT EXISTS(SELECT FROM jsonb_array_elements(access->'departments') d WHERE (d->>'id')::bigint=p_department AND (d->>'canRead')::boolean) THEN
  RAISE EXCEPTION 'Department report denied' USING ERRCODE='42501';END IF;
 WITH ds AS MATERIALIZED (
  SELECT (d->>'id')::bigint id FROM jsonb_array_elements(access->'departments') d
  WHERE p_department IS NULL OR (d->>'id')::bigint=p_department
 ), candidates AS MATERIALIZED (
  SELECT x.id,x.department_id,x.name FROM budget_v2.projects x
  UNION SELECT x.id,pd.department_id,x.name FROM budget_v2.projects x JOIN budget_v2.project_departments pd ON pd.project_id=x.id
  UNION SELECT x.id,pd.primary_department_id,x.name FROM budget_v2.projects x JOIN workspace_org_private.shared_project_department_definition pd ON pd.project_id=x.id WHERE pd.company_id=p_company
  UNION SELECT x.id,di.id,x.name FROM budget_v2.projects x JOIN budget_v2.orders o ON o.project_id=x.id CROSS JOIN LATERAL unnest(array_prepend(o.primary_department_id,coalesce(o.secondary_department_ids,ARRAY[]::bigint[]))) di(id)
  UNION SELECT x.id,di.id,x.name FROM project_budget_live.budgets b LEFT JOIN budget_v2.orders o ON o.id=coalesce(b.reference_order_id,b.source_order_id)
  JOIN budget_v2.projects x ON x.id=coalesce(b.reference_project_id,o.project_id) CROSS JOIN LATERAL unnest(b.department_ids) di(id)
  WHERE b.workflow_company_id=p_company AND b.stage<>'archived'
 ), exact_projects AS (
  SELECT DISTINCT c.id,c.name FROM candidates c JOIN ds d ON d.id=c.department_id
  WHERE project_budget_live.annual_department(p_company,c.department_id)
  AND workspace_org_private.shared_project_company_exists(p_company,c.id)
 )
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',id::text,'name',name) ORDER BY name,id),'[]'::jsonb) INTO result FROM exact_projects;
 RETURN result;
END $$;
REVOKE ALL ON FUNCTION public.project_budget_annual_project_choices(uuid,bigint) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.project_budget_annual_project_choices(uuid,bigint) TO authenticated;
-- Company goals are automatic rollups. No business records are changed.
CREATE OR REPLACE FUNCTION public.project_budget_baseline_save(p_company uuid,p_year integer,p_rows jsonb,p_force_draft boolean DEFAULT false) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE j jsonb; oldrow project_budget_live.annual_baseline; newrow project_budget_live.annual_baseline; d bigint; m date; k text;c text; a numeric; sr text; rid uuid; finance boolean; outrows jsonb:='[]';
BEGIN
 PERFORM project_budget_live.annual_identity();
 IF jsonb_typeof(p_rows) IS DISTINCT FROM 'array' OR jsonb_array_length(p_rows) NOT BETWEEN 1 AND 1440 THEN RAISE EXCEPTION 'Enter 1–1440 monthly rows';END IF;
 finance:=project_budget_live.annual_finance(p_company) AND NOT coalesce(p_force_draft,false);
 FOR j IN SELECT value FROM jsonb_array_elements(p_rows) LOOP
  d:=nullif(j->>'departmentId','')::bigint;m:=(j->>'month')::date;k:=j->>'kind';c:=btrim(j->>'category');a:=(j->>'amount')::numeric;sr:=coalesce(btrim(j->>'sourceRef'),'');rid:=nullif(j->>'id','')::uuid;
  PERFORM project_budget_live.annual_validate_period(p_year,m);
  IF d IS NULL THEN RAISE EXCEPTION 'Company annual goals are calculated from department goals; choose a department' USING ERRCODE='22023';END IF;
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
CREATE OR REPLACE FUNCTION public.project_budget_baseline_action(p_company uuid,p_id uuid,p_version integer,p_action text,p_reason text DEFAULT '') RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE o project_budget_live.annual_baseline; n project_budget_live.annual_baseline; st text;
BEGIN
 PERFORM project_budget_live.annual_identity();
 SELECT * INTO o FROM project_budget_live.annual_baseline WHERE id=p_id AND company_id=p_company FOR UPDATE;
 IF NOT FOUND OR NOT coalesce(project_budget_live.annual_edit(p_company,o.department_id),false) THEN RAISE EXCEPTION 'Unknown or unauthorized annual row' USING ERRCODE='42501';END IF;
 IF o.department_id IS NULL THEN RAISE EXCEPTION 'Company annual goals are read-only rollups' USING ERRCODE='22023';END IF;
 IF p_version IS DISTINCT FROM o.version THEN RAISE EXCEPTION 'Row changed; refresh';END IF;
 IF p_action='submit' AND o.status IN('draft','returned') THEN st:='submitted';
 ELSIF p_action='approve' AND o.status='submitted' AND project_budget_live.annual_finance(p_company) THEN st:='approved';
 ELSIF p_action='return' AND o.status='submitted' AND project_budget_live.annual_finance(p_company) AND length(btrim(coalesce(p_reason,'')))>0 THEN st:='returned';
 ELSE RAISE EXCEPTION 'Invalid or unauthorized annual plan action' USING ERRCODE='42501';END IF;
 UPDATE project_budget_live.annual_baseline SET status=st,approved_by=CASE WHEN st='approved' THEN auth.uid() END,version=version+1,updated_by=auth.uid(),updated_at=clock_timestamp() WHERE id=p_id RETURNING * INTO n;
 PERFORM project_budget_live.baseline_event(p_company,'plan',p_id,p_action,p_reason,to_jsonb(o),to_jsonb(n));
 RETURN project_budget_live.baseline_json(n);
END $$;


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
 SELECT month,sum(revenue) revenue,sum(cost) cost,count(revenue) revenue_departments,count(cost) cost_departments
 FROM bas WHERE department_id IS NOT NULL GROUP BY month
 ), baseline AS (
 SELECT m.month,CASE WHEN p_department IS NOT NULL THEN d.revenue ELSE r.revenue END revenue,
 CASE WHEN p_department IS NOT NULL THEN d.cost ELSE r.cost END cost,
 CASE WHEN p_department IS NOT NULL THEN CASE WHEN d.month IS NULL THEN 'missing' ELSE 'department' END
 WHEN r.month IS NULL THEN 'missing'
 WHEN r.revenue_departments=(SELECT count(*) FROM company_depts) AND r.cost_departments=(SELECT count(*) FROM company_depts) THEN 'department_rollup_complete'
 ELSE 'department_rollup_partial' END basis,
 CASE WHEN p_department IS NOT NULL THEN CASE WHEN d.revenue IS NOT NULL THEN 1 ELSE 0 END ELSE coalesce(r.revenue_departments,0) END revenue_departments,
 CASE WHEN p_department IS NOT NULL THEN CASE WHEN d.cost IS NOT NULL THEN 1 ELSE 0 END ELSE coalesce(r.cost_departments,0) END cost_departments,
 CASE WHEN p_department IS NOT NULL THEN 1 ELSE (SELECT count(*) FROM company_depts) END scoped_departments
 FROM months m LEFT JOIN bas d ON d.month=m.month AND d.department_id=p_department LEFT JOIN rollup r ON r.month=m.month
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
 SELECT m.month,b.revenue annual_revenue,b.cost annual_cost,b.basis,b.revenue_departments,b.cost_departments,b.scoped_departments,
 coalesce(s.revenue,0) secured_revenue,coalesce(c.amount,0) secured_cost,
 CASE WHEN a.month IS NOT NULL THEN coalesce(x.amount,0) END actual_cost,
 sa.amount actual_sales,s.actual_billing,pr.amount project_recognized,
 CASE WHEN sa.amount IS NOT NULL OR pr.amount IS NOT NULL THEN coalesce(sa.amount,0)+coalesce(pr.amount,0) END recognized_to_date,
 CASE WHEN a.closed AND a.latest_through >= (m.month+interval '1 month - 1 day')::date AND coalesce(q.revenue_exceptions,0)=0 AND (sa.amount IS NOT NULL OR pr.amount IS NOT NULL) THEN coalesce(sa.amount,0)+coalesce(pr.amount,0) END actual_revenue,
 CASE WHEN a.closed AND a.latest_through >= (m.month+interval '1 month - 1 day')::date AND coalesce(q.all_exceptions,0)=0 AND (sa.amount IS NOT NULL OR pr.amount IS NOT NULL) THEN coalesce(sa.amount,0)+coalesce(pr.amount,0)-coalesce(x.amount,0) END actual_profit,
 a.latest_through,a.closed,u.cost_unclassified,u.revenue_unclassified,u.line_count
 FROM months m JOIN baseline b USING(month) LEFT JOIN bill s USING(month) LEFT JOIN costs c USING(month) LEFT JOIN active a USING(month) LEFT JOIN actual_cost x USING(month) LEFT JOIN actual_sales sa USING(month) LEFT JOIN unresolved u USING(month) LEFT JOIN actual_project pr USING(month) LEFT JOIN quality q USING(month)
 ), totals AS (
 SELECT CASE WHEN p_department IS NULL OR count(annual_revenue)=12 THEN sum(annual_revenue) END annual_revenue,CASE WHEN p_department IS NULL OR count(annual_cost)=12 THEN sum(annual_cost) END annual_cost,
 sum(secured_revenue) secured_revenue,sum(secured_cost) secured_cost,sum(actual_cost) actual_cost,sum(actual_sales) actual_sales,sum(project_recognized) project_recognized,sum(recognized_to_date) recognized_to_date,CASE WHEN count(actual_revenue)>0 AND count(actual_revenue)=count(actual_cost) THEN sum(actual_revenue) END actual_revenue,CASE WHEN count(actual_profit)>0 AND count(actual_profit)=count(actual_cost) THEN sum(actual_profit) END actual_profit,sum(actual_billing) actual_billing,count(actual_cost) actual_months,count(annual_revenue) baseline_revenue_months,count(annual_cost) baseline_cost_months, count(*) FILTER(WHERE basis='department_rollup_partial') partial_goal_months, sum(revenue_departments) revenue_department_months,sum(cost_departments) cost_department_months,sum(scoped_departments) expected_department_months,sum(cost_unclassified) cost_unclassified,sum(revenue_unclassified) revenue_unclassified,sum(line_count) unclassified_rows
 FROM rows
 )
 SELECT jsonb_build_object('companyId',p_company,'year',p_year,'departmentId',p_department::text,
 'monthly',(SELECT jsonb_agg(jsonb_build_object('month',month,'annualRevenue',annual_revenue,'annualCost',annual_cost,'annualProfit',CASE WHEN p_department IS NOT NULL OR revenue_departments=scoped_departments AND cost_departments=scoped_departments THEN annual_revenue-annual_cost END,'securedRevenue',secured_revenue,'securedCost',secured_cost,'securedProfit',secured_revenue-secured_cost,
 'actualCost',actual_cost,'actualSalesRevenue',actual_sales,'actualProjectBilling',actual_billing,'actualProjectRecognizedRevenue',project_recognized,'recognizedRevenueToDate',recognized_to_date,'actualRevenue',actual_revenue,'actualProfit',actual_profit,
 'coveragePct',CASE WHEN annual_revenue>0 THEN secured_revenue/annual_revenue*100 END,'revenueGap',annual_revenue-secured_revenue,'actualThrough',latest_through,'closed',coalesce(closed,false),'baselineBasis',basis,'revenueDepartments',revenue_departments,'costDepartments',cost_departments,'scopedDepartments',scoped_departments,'unclassifiedCost',cost_unclassified,'unclassifiedRevenue',revenue_unclassified,'unclassifiedRows',line_count) ORDER BY month) FROM rows),
 'totals',jsonb_build_object('annualRevenue',annual_revenue,'annualCost',annual_cost,'annualProfit',CASE WHEN p_department IS NOT NULL OR revenue_department_months=expected_department_months AND cost_department_months=expected_department_months THEN annual_revenue-annual_cost END,'securedRevenue',secured_revenue,'securedCost',secured_cost,'securedProfit',secured_revenue-secured_cost,
 'actualCost',actual_cost,'actualSalesRevenue',actual_sales,'actualProjectBilling',actual_billing,'actualProjectRecognizedRevenue',project_recognized,'recognizedRevenueToDate',recognized_to_date,'actualRevenue',actual_revenue,'actualProfit',actual_profit,'coveragePct',CASE WHEN annual_revenue>0 THEN secured_revenue/annual_revenue*100 END,'revenueGap',annual_revenue-secured_revenue,
 'actualMonths',actual_months,'baselineRevenueMonths',baseline_revenue_months,'baselineCostMonths',baseline_cost_months,'partialGoalMonths',partial_goal_months,'revenueDepartmentMonths',revenue_department_months,'costDepartmentMonths',cost_department_months,'expectedDepartmentMonths',expected_department_months,'unclassifiedCost',cost_unclassified,'unclassifiedRevenue',revenue_unclassified,'unclassifiedRows',unclassified_rows),
 'counts',jsonb_build_object('secured',(SELECT count(*) FROM secured WHERE p_department IS NULL OR p_department=ANY(department_ids)),
 'missingBilling',(SELECT count(*) FROM secured b WHERE (p_department IS NULL OR p_department=ANY(department_ids)) AND NOT EXISTS(SELECT FROM project_budget_live.report_billing_source x WHERE x.budget_id=b.id AND x.lane='plan')), 'excluded',(SELECT count(*) FROM candidates x WHERE (p_department IS NULL OR p_department=ANY(department_ids)) AND NOT EXISTS(SELECT FROM secured y WHERE y.id=x.id))),
 'warnings',jsonb_build_array('Annual baseline is original approved department goals, never added to secured orders. Missing months are not zero.','Company goals are calculated exclusively by summing approved department goals. Totals are partial until every department has provided all months; missing values are not converted to zero. Legacy company goal entries, if any, are excluded.','Secured includes uniquely linked approved client PO budgets with current SAR projections. Multiple approved budgets for one order, preliminary, missing/invalid links or stale projections excluded for reconciliation.','Secured excludes legacy computed overhead, financing and reserves to avoid mixing company/department allowances; department billing shown only for verified reconciled allocations.','Actual costs are posted ERP mapped lines only, not purchases or payments. Missing months null; coverage can be partial. Actual revenue uses approved posted ERP revenue and contra-revenue only. Project invoice billing is separate. Open-period recognized revenue is partial to date; comparable actual profit requires a closed complete month and no unresolved ledger lines.','Direct Sales annual targets do not establish secured work.'))
 INTO j FROM totals;
 RETURN j;
END $$;
REVOKE ALL ON FUNCTION public.project_budget_coverage_report(uuid,integer,bigint) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.project_budget_coverage_report(uuid,integer,bigint) TO authenticated;
