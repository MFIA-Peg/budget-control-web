-- Candidate for legacy comparison totals, not Master Budget: independent
-- records are deliberately summed, without contract dedup or intercompany
-- elimination, and user-selected inclusive day ranges are retained.
-- Private projection data remains inaccessible to API roles.
CREATE FUNCTION project_budget_live.legacy_portfolio_scope(p_kind text,p_customer text,p_project text,p_request uuid)
RETURNS TABLE(budget_id uuid,version int,company_id uuid)
LANGUAGE sql STABLE SET search_path='' AS $$
 WITH candidates AS MATERIALIZED (
  SELECT b.id,b.version,b.workflow_company_id,b.department_ids FROM project_budget_live.budgets b
  WHERE b.stage<>'archived' AND(p_customer IS NULL OR project_budget_live.report_norm(b.document->>'customer')=p_customer)
   AND(p_project IS NULL OR project_budget_live.report_norm(b.document->>'project')=p_project)
   AND(p_request IS NULL OR b.id=p_request)
 ), scopes AS MATERIALIZED (
  SELECT DISTINCT workflow_company_id,department_ids FROM candidates
 ), authorized_scopes AS MATERIALIZED (
  SELECT s.* FROM scopes s WHERE p_kind=ANY(project_budget_live.report_kinds(s.workflow_company_id,s.department_ids))
 )
 SELECT b.id,b.version,b.workflow_company_id FROM candidates b WHERE EXISTS(
 SELECT FROM authorized_scopes a WHERE a.workflow_company_id=b.workflow_company_id AND a.department_ids IS NOT DISTINCT FROM b.department_ids)
$$;
REVOKE ALL ON FUNCTION project_budget_live.legacy_portfolio_scope(text,text,text,uuid) FROM PUBLIC,anon,authenticated;

CREATE INDEX budget_legacy_customer_id_idx ON project_budget_live.budgets(project_budget_live.report_norm(document->>'customer'),id) WHERE stage<>'archived';
CREATE INDEX budget_legacy_project_id_idx ON project_budget_live.budgets(project_budget_live.report_norm(document->>'project'),id) WHERE stage<>'archived';

CREATE FUNCTION public.project_budget_legacy_portfolio_summary(
 p_kind text,p_customer text DEFAULT NULL,p_project text DEFAULT NULL,p_request uuid DEFAULT NULL,p_from date DEFAULT NULL,p_to date DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE as_of date:=(now() AT TIME ZONE 'Asia/Riyadh')::date;
 bounds_from date:=date_trunc('month',p_from::timestamp)::date;
 bounds_to date:=date_trunc('month',p_to::timestamp)::date;
 partial_first boolean:=p_from IS NOT NULL AND p_from<>bounds_from;
 partial_last boolean:=p_to IS NOT NULL AND p_to<>(bounds_to+interval '1 month -1 day')::date;
 result jsonb; stale boolean; count_records bigint;
BEGIN
 PERFORM budget_v2.require_operations_identity();
 PERFORM project_budget_live.workflow_actor_session();
 IF p_kind IS NULL OR p_kind NOT IN ('company','customer','project')
 OR length(coalesce(p_customer,''))>240 OR length(coalesce(p_project,''))>240
 OR (p_from IS NOT NULL AND NOT isfinite(p_from)) OR (p_to IS NOT NULL AND NOT isfinite(p_to))
 OR (p_from IS NOT NULL AND p_to IS NOT NULL AND p_from>p_to) THEN RAISE EXCEPTION 'Invalid comparison filters' USING ERRCODE='22023';END IF;
 IF NOT p_kind=ANY(project_budget_live.available_report_kinds()) THEN RAISE EXCEPTION 'Comparison report permission required' USING ERRCODE='42501';END IF;

 WITH scope AS MATERIALIZED (
  SELECT * FROM project_budget_live.legacy_portfolio_scope(p_kind,NULLIF(p_customer,''),NULLIF(p_project,''),p_request)
 ), cats AS MATERIALIZED (
  SELECT company_id,project_budget_live.report_catalog_keys(company_id) keys FROM (SELECT DISTINCT company_id FROM scope) c
 ), facts AS MATERIALIZED (
  SELECT s.*,f.actual_finance_doc,(f.budget_id IS NULL OR state.budget_id IS NULL OR state.version<>s.version OR state.catalog_keys IS DISTINCT FROM project_budget_live.report_filter_used_keys(c.keys,state.catalog_keys)) stale
  FROM scope s JOIN cats c USING(company_id) LEFT JOIN project_budget_live.report_projection_state state USING(budget_id)
  LEFT JOIN project_budget_live.report_budget_fact f USING(budget_id)
 ), weights AS (
  SELECT w.budget_id,w.lane,sum(w.cents) FILTER(WHERE w.category<>'administrative') base,sum(w.cents) all_cost
  FROM project_budget_live.report_finance_weights w JOIN facts b USING(budget_id)
  WHERE w.lane='plan' OR w.lane='actual' AND b.actual_finance_doc IS NOT NULL GROUP BY w.budget_id,w.lane
 ), finance AS (
  SELECT date_trunc('month',f.start_date::timestamp)::date AS month,'plan'::text lane,sum(f.cost) cents
  FROM project_budget_live.report_plan_finance_charges f JOIN facts b USING(budget_id) JOIN weights w ON w.budget_id=f.budget_id AND w.lane='plan' AND w.all_cost<>0
  WHERE (p_from IS NULL OR f.start_date>=p_from) AND(p_to IS NULL OR f.start_date<=p_to) GROUP BY 1
  UNION ALL SELECT date_trunc('month',f.start_date::timestamp)::date,'actual',sum(f.cost)
  FROM weights w JOIN facts b USING(budget_id) CROSS JOIN LATERAL project_budget_live.report_financing_schedule(b.actual_finance_doc,'actual',coalesce(w.base,0),as_of) f
  WHERE w.lane='actual' AND b.actual_finance_doc IS NOT NULL AND w.all_cost<>0 AND(p_from IS NULL OR f.start_date>=p_from) AND(p_to IS NULL OR f.start_date<=p_to) GROUP BY 1
 ), boundary_lines AS MATERIALIZED (
  -- Calculate identical clipping inputs once and multiply by the number of
  -- source line-parts. Rounding remains per source line, not aggregate.
  SELECT l.month,l.lane,l.category,l.start_date,l.last_date,l.pattern,l.cents,count(*) n
  FROM project_budget_live.report_static_lines l JOIN facts b USING(budget_id)
  WHERE (bounds_from IS NULL OR l.month>=bounds_from) AND (bounds_to IS NULL OR l.month<=bounds_to)
  AND((partial_first AND l.month=bounds_from) OR(partial_last AND l.month=bounds_to))
  GROUP BY l.month,l.lane,l.category,l.start_date,l.last_date,l.pattern,l.cents
 ), cost_parts AS (
  SELECT l.month,l.lane,l.category,sum(l.cents) cents
  FROM project_budget_live.report_static_monthly l JOIN facts b USING(budget_id)
  WHERE (bounds_from IS NULL OR l.month>=bounds_from) AND (bounds_to IS NULL OR l.month<=bounds_to)
  AND NOT(partial_first AND l.month=bounds_from) AND NOT(partial_last AND l.month=bounds_to)
  GROUP BY l.month,l.lane,l.category
  UNION ALL SELECT l.month,l.lane,l.category,sum(l.n*project_budget_live.report_filtered_cents(l.cents,l.start_date,l.last_date,l.pattern,p_from,p_to))
  FROM boundary_lines l
  GROUP BY l.month,l.lane,l.category
  UNION ALL SELECT month,lane,'finance',cents FROM finance
 ), categories AS (
  SELECT category,coalesce(sum(cents) FILTER(WHERE lane='plan'),0) plan,coalesce(sum(cents) FILTER(WHERE lane='actual'),0) actual FROM cost_parts GROUP BY category
 ), full_billing AS (
  SELECT e.month,e.metric,sum(e.cents) cents FROM project_budget_live.report_billing_period e JOIN facts b USING(budget_id)
  WHERE e.department_key='' AND (e.metric='unscheduled' OR(
   (bounds_from IS NULL OR e.month>=bounds_from) AND (bounds_to IS NULL OR e.month<=bounds_to) AND isfinite(e.month)
   AND NOT(partial_first AND e.month=bounds_from) AND NOT(partial_last AND e.month=bounds_to)))
  GROUP BY e.month,e.metric
 ), boundary_billing AS MATERIALIZED (
  -- Whole-month billing uses its relational projection. Boundary months
  -- preserve exact individual events and legacy retention semantics.
  SELECT p.lane,b.document->'data'->p.lane->'billing' bills,count(*) n
  FROM (SELECT DISTINCT e.budget_id,e.lane FROM project_budget_live.report_billing_period e JOIN facts b USING(budget_id)
    WHERE e.department_key='' AND((partial_first AND e.month=bounds_from) OR(partial_last AND e.month=bounds_to))) p
  JOIN project_budget_live.budgets b ON b.id=p.budget_id GROUP BY p.lane,b.document->'data'->p.lane->'billing'
 ), partial_billing AS (
  SELECT date_trunc('month',e.event_date::timestamp)::date AS month,e.metric,sum(p.n*e.cents) cents
  FROM boundary_billing p CROSS JOIN LATERAL project_budget_live.report_billing_events(jsonb_build_object('data',jsonb_build_object(p.lane,jsonb_build_object('billing',coalesce(p.bills,'[]')))),p.lane) e
  WHERE e.event_date IS NOT NULL AND(p_from IS NULL OR e.event_date>=p_from) AND(p_to IS NULL OR e.event_date<=p_to)
  AND((partial_first AND date_trunc('month',e.event_date::timestamp)::date=bounds_from) OR(partial_last AND date_trunc('month',e.event_date::timestamp)::date=bounds_to))
  GROUP BY 1,e.metric
 ), metric_parts AS (
  SELECT month,lane metric,sum(cents) cents FROM cost_parts GROUP BY month,lane
  UNION ALL SELECT * FROM full_billing UNION ALL SELECT * FROM partial_billing
 ), metric_totals AS (
  SELECT metric,sum(cents) cents FROM metric_parts GROUP BY metric
 ), monthly AS (
  SELECT month,jsonb_object_agg(metric,cents) AS metric_values FROM(
   SELECT month,metric,sum(cents) cents FROM metric_parts WHERE isfinite(month) GROUP BY month,metric HAVING sum(cents)<>0
  ) m GROUP BY month
 ), chart_range AS (
  SELECT coalesce(bounds_from,min(month)) a,coalesce(bounds_to,max(month)) z FROM monthly
 ), chart AS (
  SELECT (r.a IS NOT NULL AND r.z IS NOT NULL AND r.z>=r.a AND r.z>=r.a+interval '360 months') overflow,
  coalesce((SELECT jsonb_agg(jsonb_build_object('month',to_char(g.m,'YYYY-MM'),'plan',0,'actual',0,'expect',0,'received',0,'invoicePlan',0,'invoiceActual',0,'advancePlan',0,'advanceActual',0)||coalesce(x.metric_values,'{}') ORDER BY g.m)
    FROM generate_series(r.a::timestamp,least(r.z,(r.a+interval '359 months')::date)::timestamp,interval '1 month') g(m)
    LEFT JOIN monthly x ON x.month=g.m::date
    WHERE r.a IS NOT NULL AND r.z IS NOT NULL AND r.z>=r.a AND r.z<r.a+interval '360 months'),'[]') points FROM chart_range r
 )
 SELECT jsonb_build_object('count',(SELECT count(*) FROM facts),'singleId',(SELECT CASE WHEN count(*)=1 THEN min(budget_id::text) END FROM facts),'asOf',as_of,
  'tot',jsonb_build_object('plan',0,'actual',0,'expect',0,'received',0,'invoicePlan',0,'invoiceActual',0,'advancePlan',0,'advanceActual',0,'unscheduled',0)||coalesce((SELECT jsonb_object_agg(metric,cents) FROM metric_totals),'{}'),
  'categories',coalesce((SELECT jsonb_object_agg(category,jsonb_build_object('plan',plan,'actual',actual)) FROM categories),'{}'),
  'points',(SELECT points FROM chart),'overflow',coalesce((SELECT overflow FROM chart),false)),
  coalesce((SELECT bool_or(f.stale) FROM facts f),false),(SELECT count(*) FROM facts)
 INTO result,stale,count_records;
 IF stale THEN RAISE EXCEPTION 'Budget projection is stale or incomplete' USING ERRCODE='40001'; END IF;
 IF p_request IS NOT NULL AND count_records=0 THEN RAISE EXCEPTION 'Comparison request is not available' USING ERRCODE='42501'; END IF;
 RETURN result;
END $$;
REVOKE ALL ON FUNCTION public.project_budget_legacy_portfolio_summary(text,text,text,uuid,date,date) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.project_budget_legacy_portfolio_summary(text,text,text,uuid,date,date) TO authenticated;

-- Bounded lazy selectors for the portfolio dashboard. Report permission is
-- rechecked for each request. Labels are drawn only from authorized budgets.
CREATE FUNCTION public.project_budget_legacy_portfolio_options(
 p_dimension text,p_customer text DEFAULT NULL,p_project text DEFAULT NULL,p_after text DEFAULT NULL,p_search text DEFAULT NULL,p_limit int DEFAULT 50)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE lim int:=least(50,greatest(1,coalesce(p_limit,50))); rows jsonb; search text:=project_budget_live.report_norm(p_search);
BEGIN
 PERFORM budget_v2.require_operations_identity();
 PERFORM project_budget_live.workflow_actor_session();
 IF p_dimension IS NULL OR p_dimension NOT IN('customer','project','request') OR length(coalesce(p_search,''))>240 OR length(coalesce(p_after,''))>240
 OR length(coalesce(p_customer,''))>240 OR length(coalesce(p_project,''))>240 THEN RAISE EXCEPTION 'Invalid dashboard filter' USING ERRCODE='22023';END IF;
 IF NOT 'company'=ANY(project_budget_live.available_report_kinds()) THEN RAISE EXCEPTION 'Company report permission required' USING ERRCODE='42501';END IF;
 WITH authorized AS MATERIALIZED (
  SELECT budget_id FROM project_budget_live.legacy_portfolio_scope('company',
  CASE WHEN p_dimension IN('project','request') THEN nullif(p_customer,'') END,
  CASE WHEN p_dimension='request' THEN nullif(p_project,'') END,NULL)
 ), candidates AS (
  SELECT b.id,CASE p_dimension WHEN 'customer' THEN project_budget_live.report_norm(b.document->>'customer')
   WHEN 'project' THEN project_budget_live.report_norm(b.document->>'project') ELSE b.id::text END AS key,
  CASE p_dimension WHEN 'customer' THEN b.document->>'customer' WHEN 'project' THEN b.document->>'project'
   ELSE coalesce(nullif(btrim(b.document->>'po'),''),b.temporary_ref,'Purchase order number required')||' · '||coalesce(nullif(b.document->>'budgetNumber',''),b.temporary_ref,b.id::text) END label
  FROM authorized a JOIN project_budget_live.budgets b ON b.id=a.budget_id
 ), distincts AS (
  SELECT DISTINCT ON(key COLLATE pg_catalog."C") key,label FROM candidates WHERE key<>''
  ORDER BY key COLLATE pg_catalog."C",id DESC
 ), chosen AS (
  SELECT * FROM distincts WHERE (p_after IS NULL OR key COLLATE pg_catalog."C">p_after COLLATE pg_catalog."C")
  AND(search='' OR strpos(project_budget_live.report_norm(label),search)>0 OR strpos(project_budget_live.report_norm(key),search)>0)
  ORDER BY key COLLATE pg_catalog."C" LIMIT lim+1
 )
 SELECT coalesce(jsonb_agg(jsonb_build_object('key',key,'label',label) ORDER BY key COLLATE pg_catalog."C"),'[]') INTO rows FROM chosen;
 IF jsonb_array_length(rows)>lim THEN RETURN jsonb_build_object('records',rows-lim,'after',rows->(lim-1)->>'key'); END IF;
 RETURN jsonb_build_object('records',rows,'after',NULL);
END $$;
CREATE FUNCTION public.project_budget_legacy_portfolio_open(p_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE existing project_budget_live.budgets;
BEGIN
 PERFORM budget_v2.require_operations_identity();PERFORM project_budget_live.workflow_actor_session();
 SELECT * INTO existing FROM project_budget_live.budgets b WHERE b.id=p_id AND b.stage<>'archived';
 IF NOT FOUND OR NOT('company'=ANY(project_budget_live.report_kinds(existing.workflow_company_id,existing.department_ids))) THEN
  RAISE EXCEPTION 'Company report permission required' USING ERRCODE='42501';
 END IF;
 RETURN project_budget_live.pack(existing);
END $$;
REVOKE ALL ON FUNCTION public.project_budget_legacy_portfolio_options(text,text,text,text,text,int),public.project_budget_legacy_portfolio_open(uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.project_budget_legacy_portfolio_options(text,text,text,text,text,int),public.project_budget_legacy_portfolio_open(uuid) TO authenticated;
