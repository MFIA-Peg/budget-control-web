-- Cost item comparison uses the same scoped rows as dashboard totals.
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
 ), secured_cost_items AS MATERIALIZED (
 SELECT l.month,l.category,sum(l.cents)/100 amount
 FROM secured b JOIN project_budget_live.report_static_monthly l ON l.budget_id=b.id
 WHERE l.lane='plan' AND l.month BETWEEN make_date(p_year,1,1) AND make_date(p_year,12,1)
 AND l.category NOT IN('admin','finance','reserve')
 AND (p_department IS NULL OR p_department=ANY(b.department_ids) AND (
   EXISTS(SELECT FROM budget_v2.departments d WHERE d.id=p_department AND lower(btrim(d.name))=lower(btrim(l.department)))
   OR cardinality(b.department_ids)=1 AND nullif(btrim(l.department),'') IS NULL))
 GROUP BY l.month,l.category
 ), costs AS (
 SELECT month,sum(amount) amount FROM secured_cost_items GROUP BY month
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
 ), actual_cost_items AS MATERIALIZED (
 SELECT make_date(fiscal_year,fiscal_month,1) AS month,cost_key category,sum(amount_sar) amount
 FROM project_budget_live.erp_actual_rollup WHERE company_id=p_company AND fiscal_year=p_year
 AND scope IN('company','department','project','sales') AND (p_department IS NULL OR department_id=p_department)
 GROUP BY 1,2
 ), actual_cost AS (
 SELECT month,sum(amount) amount FROM actual_cost_items GROUP BY month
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
 ), target_cost_summary AS (
 SELECT category,sum(amount_sar) amount FROM project_budget_live.annual_baseline
 WHERE company_id=p_company AND fiscal_year=p_year AND status='approved' AND kind='cost'
 AND department_id IN(SELECT id FROM company_depts) AND (p_department IS NULL OR department_id=p_department) GROUP BY category
 ), secured_cost_summary AS (
 SELECT category,sum(amount) amount FROM secured_cost_items GROUP BY category
 ), actual_cost_summary AS (
 SELECT category,sum(amount) amount FROM actual_cost_items GROUP BY category
 ), cost_item_keys AS (
 SELECT category FROM target_cost_summary UNION SELECT category FROM secured_cost_summary UNION SELECT category FROM actual_cost_summary
 ), cost_item_summary AS (
 SELECT coalesce(jsonb_agg(jsonb_build_object('key',k.category,'target',t.amount,'budget',b.amount,'actual',a.amount) ORDER BY k.category),'[]'::jsonb) items
 FROM cost_item_keys k LEFT JOIN target_cost_summary t USING(category) LEFT JOIN secured_cost_summary b USING(category) LEFT JOIN actual_cost_summary a USING(category)
 ), totals AS (
 SELECT CASE WHEN p_department IS NULL OR count(annual_revenue)=12 THEN sum(annual_revenue) END annual_revenue,CASE WHEN p_department IS NULL OR count(annual_cost)=12 THEN sum(annual_cost) END annual_cost,
 sum(secured_revenue) secured_revenue,sum(secured_cost) secured_cost,sum(actual_cost) actual_cost,sum(actual_sales) actual_sales,sum(project_recognized) project_recognized,sum(recognized_to_date) recognized_to_date,CASE WHEN count(actual_revenue)>0 AND count(actual_revenue)=count(actual_cost) THEN sum(actual_revenue) END actual_revenue,CASE WHEN count(actual_profit)>0 AND count(actual_profit)=count(actual_cost) THEN sum(actual_profit) END actual_profit,sum(actual_billing) actual_billing,count(actual_cost) actual_months,count(annual_revenue) baseline_revenue_months,count(annual_cost) baseline_cost_months, count(*) FILTER(WHERE basis='department_rollup_partial') partial_goal_months, sum(revenue_departments) revenue_department_months,sum(cost_departments) cost_department_months,sum(scoped_departments) expected_department_months,sum(cost_unclassified) cost_unclassified,sum(revenue_unclassified) revenue_unclassified,sum(line_count) unclassified_rows
 FROM rows
 )
 SELECT jsonb_build_object('companyId',p_company,'year',p_year,'departmentId',p_department::text,
 'costItems',(SELECT items FROM cost_item_summary),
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

CREATE OR REPLACE FUNCTION public.project_budget_project_coverage_report(p_company uuid,p_year integer,p_department bigint,p_project bigint)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE j jsonb;
BEGIN
 PERFORM project_budget_live.annual_identity();
 IF p_year IS NULL OR p_year NOT BETWEEN 2000 AND 2199 THEN RAISE EXCEPTION 'Invalid year';END IF;
 IF p_department IS NULL THEN
  IF NOT coalesce(project_budget_live.annual_read_company(p_company),false) THEN RAISE EXCEPTION 'Company report denied' USING ERRCODE='42501';END IF;
 ELSIF NOT coalesce(project_budget_live.annual_department(p_company,p_department),false) OR NOT coalesce(project_budget_live.annual_read_department(p_company,p_department),false) THEN RAISE EXCEPTION 'Department report denied' USING ERRCODE='42501';END IF;
 IF p_project IS NULL OR NOT coalesce(
   CASE WHEN p_department IS NOT NULL THEN project_budget_live.annual_validate_project(p_company,p_department,p_project)
   ELSE EXISTS(SELECT 1 FROM workspace_org_private.company_departments d WHERE d.company_id=p_company AND project_budget_live.annual_validate_project(p_company,d.shared_department_id,p_project)) END,false)
 THEN RAISE EXCEPTION 'Unknown or unauthorized project' USING ERRCODE='42501';END IF;
 WITH months AS (
 SELECT make_date(p_year,g,1) AS month FROM generate_series(1,12) g
 ), company_depts AS MATERIALIZED (
 SELECT DISTINCT shared_department_id id FROM workspace_org_private.company_departments WHERE company_id=p_company
 ), baseline AS (
 SELECT m.month,NULL::numeric revenue,NULL::numeric cost,'not_applicable_project'::text basis FROM months m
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
 WHERE b.workflow_company_id=p_company AND b.stage='approved' AND coalesce(o.project_id,b.reference_project_id)=p_project
 ), identified AS MATERIALIZED (
 SELECT *,count(*) OVER(PARTITION BY order_id) duplicate_count FROM candidates WHERE order_id IS NOT NULL
 ), secured AS MATERIALIZED (
 SELECT * FROM identified WHERE verified AND duplicate_count=1
 ), secured_cost_items AS MATERIALIZED (
 SELECT l.month,l.category,sum(l.cents)/100 amount
 FROM secured b JOIN project_budget_live.report_static_monthly l ON l.budget_id=b.id
 WHERE l.lane='plan' AND l.month BETWEEN make_date(p_year,1,1) AND make_date(p_year,12,1)
 AND l.category NOT IN('admin','finance','reserve')
 AND (p_department IS NULL OR p_department=ANY(b.department_ids) AND (
   EXISTS(SELECT FROM budget_v2.departments d WHERE d.id=p_department AND lower(btrim(d.name))=lower(btrim(l.department)))
   OR cardinality(b.department_ids)=1 AND nullif(btrim(l.department),'') IS NULL))
 GROUP BY l.month,l.category
 ), costs AS (
 SELECT month,sum(amount) amount FROM secured_cost_items GROUP BY month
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
 ), actual_cost_items AS MATERIALIZED (
 SELECT make_date(fiscal_year,fiscal_month,1) AS month,cost_key category,sum(amount_sar) amount
 FROM project_budget_live.erp_actual_rollup WHERE company_id=p_company AND fiscal_year=p_year
 AND scope='project' AND project_id=p_project AND (p_department IS NULL OR department_id=p_department)
 GROUP BY 1,2
 ), actual_cost AS (
 SELECT month,sum(amount) amount FROM actual_cost_items GROUP BY month
 ), actual_sales AS (
 SELECT make_date(fiscal_year,fiscal_month,1) AS month,sum(amount_sar) amount
 FROM project_budget_live.erp_sales_revenue_rollup WHERE false
 GROUP BY 1
 ), actual_project AS (
 SELECT make_date(fiscal_year,fiscal_month,1) AS month,sum(amount_sar) amount
 FROM project_budget_live.erp_project_revenue_rollup WHERE company_id=p_company AND fiscal_year=p_year AND project_id=p_project AND (p_department IS NULL OR department_id=p_department) GROUP BY 1
 ), quality AS (
 SELECT make_date(fiscal_year,fiscal_month,1) AS month,sum(line_count) all_exceptions,sum(line_count) FILTER(WHERE issue ~ '^(sales|project)_revenue_') revenue_exceptions
 FROM project_budget_live.erp_actual_exception_rollup WHERE company_id=p_company AND fiscal_year=p_year GROUP BY 1
 ), unresolved AS (
 SELECT make_date(fiscal_year,fiscal_month,1) AS month,sum(amount_sar) FILTER(WHERE issue !~ '^(sales|project)_revenue_') cost_unclassified,sum(-amount_sar) FILTER(WHERE issue ~ '^(sales|project)_revenue_') revenue_unclassified,sum(line_count) line_count
 FROM project_budget_live.erp_actual_exception_rollup WHERE false GROUP BY 1
 ), rows AS (
 SELECT m.month,b.revenue annual_revenue,b.cost annual_cost,b.basis,
 coalesce(s.revenue,0) secured_revenue,coalesce(c.amount,0) secured_cost,
 CASE WHEN a.month IS NOT NULL AND (x.amount IS NOT NULL OR pr.amount IS NOT NULL) THEN coalesce(x.amount,0) END actual_cost,
 sa.amount actual_sales,s.actual_billing,pr.amount project_recognized,
 CASE WHEN sa.amount IS NOT NULL OR pr.amount IS NOT NULL THEN coalesce(sa.amount,0)+coalesce(pr.amount,0) END recognized_to_date,
 CASE WHEN a.closed AND a.latest_through >= (m.month+interval '1 month - 1 day')::date AND coalesce(q.revenue_exceptions,0)=0 AND (sa.amount IS NOT NULL OR pr.amount IS NOT NULL) THEN coalesce(sa.amount,0)+coalesce(pr.amount,0) END actual_revenue,
 CASE WHEN a.closed AND a.latest_through >= (m.month+interval '1 month - 1 day')::date AND coalesce(q.all_exceptions,0)=0 AND (sa.amount IS NOT NULL OR pr.amount IS NOT NULL) THEN coalesce(sa.amount,0)+coalesce(pr.amount,0)-coalesce(x.amount,0) END actual_profit,
 a.latest_through,a.closed,u.cost_unclassified,u.revenue_unclassified,u.line_count
 FROM months m JOIN baseline b USING(month) LEFT JOIN bill s USING(month) LEFT JOIN costs c USING(month) LEFT JOIN active a USING(month) LEFT JOIN actual_cost x USING(month) LEFT JOIN actual_sales sa USING(month) LEFT JOIN unresolved u USING(month) LEFT JOIN actual_project pr USING(month) LEFT JOIN quality q USING(month)
 ), target_cost_summary AS (
 SELECT NULL::text category,NULL::numeric amount WHERE false
 ), secured_cost_summary AS (
 SELECT category,sum(amount) amount FROM secured_cost_items GROUP BY category
 ), actual_cost_summary AS (
 SELECT category,sum(amount) amount FROM actual_cost_items GROUP BY category
 ), cost_item_keys AS (
 SELECT category FROM target_cost_summary UNION SELECT category FROM secured_cost_summary UNION SELECT category FROM actual_cost_summary
 ), cost_item_summary AS (
 SELECT coalesce(jsonb_agg(jsonb_build_object('key',k.category,'target',t.amount,'budget',b.amount,'actual',a.amount) ORDER BY k.category),'[]'::jsonb) items
 FROM cost_item_keys k LEFT JOIN target_cost_summary t USING(category) LEFT JOIN secured_cost_summary b USING(category) LEFT JOIN actual_cost_summary a USING(category)
 ), totals AS (
 SELECT CASE WHEN count(annual_revenue)=12 THEN sum(annual_revenue) END annual_revenue,CASE WHEN count(annual_cost)=12 THEN sum(annual_cost) END annual_cost,
 sum(secured_revenue) secured_revenue,sum(secured_cost) secured_cost,sum(actual_cost) actual_cost,sum(actual_sales) actual_sales,sum(project_recognized) project_recognized,sum(recognized_to_date) recognized_to_date,CASE WHEN count(actual_revenue)>0 AND count(actual_revenue)=count(actual_cost) THEN sum(actual_revenue) END actual_revenue,CASE WHEN count(actual_profit)>0 AND count(actual_profit)=count(actual_cost) THEN sum(actual_profit) END actual_profit,sum(actual_billing) actual_billing,count(actual_cost) actual_months,count(annual_revenue) baseline_revenue_months,count(annual_cost) baseline_cost_months,sum(cost_unclassified) cost_unclassified,sum(revenue_unclassified) revenue_unclassified,sum(line_count) unclassified_rows
 FROM rows
 )
 SELECT jsonb_build_object('companyId',p_company,'year',p_year,'departmentId',p_department::text,'projectId',p_project::text,
 'costItems',(SELECT items FROM cost_item_summary),
 'monthly',(SELECT jsonb_agg(jsonb_build_object('month',month,'annualRevenue',annual_revenue,'annualCost',annual_cost,'annualProfit',annual_revenue-annual_cost,'securedRevenue',secured_revenue,'securedCost',secured_cost,'securedProfit',secured_revenue-secured_cost,
 'actualCost',actual_cost,'actualSalesRevenue',actual_sales,'actualProjectBilling',actual_billing,'actualProjectRecognizedRevenue',project_recognized,'recognizedRevenueToDate',recognized_to_date,'actualRevenue',actual_revenue,'actualProfit',actual_profit,
 'coveragePct',CASE WHEN annual_revenue>0 THEN secured_revenue/annual_revenue*100 END,'revenueGap',annual_revenue-secured_revenue,'actualThrough',latest_through,'closed',coalesce(closed,false),'baselineBasis',basis,'unclassifiedCost',cost_unclassified,'unclassifiedRevenue',revenue_unclassified,'unclassifiedRows',line_count) ORDER BY month) FROM rows),
 'totals',jsonb_build_object('annualRevenue',annual_revenue,'annualCost',annual_cost,'annualProfit',annual_revenue-annual_cost,'securedRevenue',secured_revenue,'securedCost',secured_cost,'securedProfit',secured_revenue-secured_cost,
 'actualCost',actual_cost,'actualSalesRevenue',actual_sales,'actualProjectBilling',actual_billing,'actualProjectRecognizedRevenue',project_recognized,'recognizedRevenueToDate',recognized_to_date,'actualRevenue',actual_revenue,'actualProfit',actual_profit,'coveragePct',CASE WHEN annual_revenue>0 THEN secured_revenue/annual_revenue*100 END,'revenueGap',annual_revenue-secured_revenue,
 'actualMonths',actual_months,'baselineRevenueMonths',baseline_revenue_months,'baselineCostMonths',baseline_cost_months,'unclassifiedCost',cost_unclassified,'unclassifiedRevenue',revenue_unclassified,'unclassifiedRows',unclassified_rows),
 'counts',jsonb_build_object('secured',(SELECT count(*) FROM secured WHERE p_department IS NULL OR p_department=ANY(department_ids)),
 'missingBilling',(SELECT count(*) FROM secured b WHERE (p_department IS NULL OR p_department=ANY(department_ids)) AND NOT EXISTS(SELECT FROM project_budget_live.report_billing_source x WHERE x.budget_id=b.id AND x.lane='plan')), 'excluded',(SELECT count(*) FROM candidates x WHERE (p_department IS NULL OR p_department=ANY(department_ids)) AND NOT EXISTS(SELECT FROM secured y WHERE y.id=x.id))),
 'warnings',jsonb_build_array('The annual company/department goal is not allocated to individual projects. Project comparison uses approved secured work; missing values are not zero.','Secured includes uniquely linked approved client PO budgets with current SAR projections. Multiple approved budgets for one order, preliminary, missing/invalid links or stale projections excluded for reconciliation.','Secured excludes legacy computed overhead, financing and reserves to avoid mixing company/department allowances; department billing shown only for verified reconciled allocations.','Actual costs are posted ERP mapped lines only, not purchases or payments. Missing months null; coverage can be partial. Actual revenue uses approved posted ERP revenue and contra-revenue only. Project invoice billing is separate. Open-period recognized revenue is partial to date; comparable actual profit requires a closed complete month and no unresolved ledger lines.','Direct Sales annual targets do not establish secured work.'))
 INTO j FROM totals;
 RETURN j;
END $$;
REVOKE ALL ON FUNCTION public.project_budget_project_coverage_report(uuid,integer,bigint,bigint) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.project_budget_project_coverage_report(uuid,integer,bigint,bigint) TO authenticated;

