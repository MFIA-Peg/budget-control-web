-- Legacy grouped comparisons, independent budget records (not Master Budget).
-- Maintain only narrow department participant/allocation membership; cost and
-- billing amounts remain in the existing transactional report projections.
CREATE TABLE project_budget_live.report_legacy_departments(
 budget_id uuid NOT NULL REFERENCES project_budget_live.budgets(id) ON DELETE CASCADE,
 department_key text NOT NULL,label text NOT NULL,bps numeric,prior_bps numeric,
 PRIMARY KEY(budget_id,department_key)
);
ALTER TABLE project_budget_live.report_legacy_departments ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON project_budget_live.report_legacy_departments FROM PUBLIC,anon,authenticated;
CREATE INDEX report_legacy_department_key_idx ON project_budget_live.report_legacy_departments(department_key,budget_id);

CREATE FUNCTION project_budget_live.legacy_department_bp(p_value text)
RETURNS numeric LANGUAGE plpgsql IMMUTABLE SET search_path='' AS $$
DECLARE v numeric;
BEGIN
 IF p_value IS NULL OR p_value='' THEN RETURN NULL; END IF;
 v:=p_value::numeric;
 IF v BETWEEN 0 AND 100 AND abs(v*100-round(v*100))<0.000001 THEN RETURN round(v*100); END IF;
 RETURN NULL;
EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN RETURN NULL;
END $$;
REVOKE ALL ON FUNCTION project_budget_live.legacy_department_bp(text) FROM PUBLIC,anon,authenticated;

CREATE FUNCTION project_budget_live.legacy_department_parts(p_doc jsonb,p_keys text[])
RETURNS TABLE(department_key text,label text,bps numeric,prior_bps numeric)
LANGUAGE sql STABLE SET search_path='' SET jit=off AS $$
 WITH vals AS (
  SELECT p_doc->>'department' v,0 lane,0::bigint kord,0::bigint rord
  UNION ALL SELECT r.x->>'department',l.lane::int,k.ord,r.ord
   FROM unnest(ARRAY['plan','actual']) WITH ORDINALITY l(l, lane)
   CROSS JOIN unnest(p_keys) WITH ORDINALITY k(k,ord)
   CROSS JOIN LATERAL jsonb_array_elements(coalesce(p_doc->'data'->l.l->k.k,'[]')) WITH ORDINALITY r(x,ord)
  UNION ALL SELECT value,3,0,ord FROM jsonb_array_elements_text(coalesce(p_doc->'allocationDepartments','[]')) WITH ORDINALITY r(value,ord)
 ), reps AS (
  SELECT project_budget_live.report_norm(v) k,(array_agg(btrim(v) ORDER BY lane DESC,kord DESC,rord DESC))[1] label
  FROM vals WHERE btrim(coalesce(v,''))<>'' GROUP BY project_budget_live.report_norm(v)
 ), keys AS MATERIALIZED (SELECT project_budget_live.report_participant_order(p_doc,p_keys) ordered), ordered AS MATERIALIZED (
  SELECT x.k,x.ord,r.label,CASE WHEN cardinality(keys.ordered)=1 THEN 10000::numeric
   ELSE project_budget_live.legacy_department_bp(raw.a) END bp
  FROM keys CROSS JOIN LATERAL unnest(keys.ordered) WITH ORDINALITY x(k,ord) JOIN reps r USING(k)
  CROSS JOIN LATERAL (SELECT nullif(btrim(p_doc->'departmentAllocation'->>x.k),'') a) raw
 ), valid AS (
  SELECT coalesce(sum(bp),0)=10000 AND coalesce(bool_and(bp IS NOT NULL),false) ok FROM ordered
 )
 SELECT o.k,o.label,CASE WHEN v.ok THEN o.bp END,CASE WHEN v.ok THEN coalesce(sum(o.bp) OVER(ORDER BY o.ord ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING),0) END FROM ordered o CROSS JOIN valid v
 UNION ALL SELECT '__pending_department_allocation__','Unallocated financial amounts',10000,0 FROM valid WHERE NOT ok
$$;
REVOKE ALL ON FUNCTION project_budget_live.legacy_department_parts(jsonb,text[]) FROM PUBLIC,anon,authenticated;

CREATE FUNCTION project_budget_live.refresh_legacy_departments()
RETURNS trigger LANGUAGE plpgsql SET search_path='' AS $$
DECLARE doc jsonb;
BEGIN
 SELECT b.document INTO STRICT doc FROM project_budget_live.budgets b WHERE b.id=NEW.budget_id;
 DELETE FROM project_budget_live.report_legacy_departments WHERE budget_id=NEW.budget_id;
 INSERT INTO project_budget_live.report_legacy_departments SELECT NEW.budget_id,d.* FROM project_budget_live.legacy_department_parts(doc,NEW.catalog_keys) d;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION project_budget_live.refresh_legacy_departments() FROM PUBLIC,anon,authenticated;
-- Reuse the existing transactional report-projection state upsert. It runs on
-- every changed budget document and explicit used-category projection repair;
-- version-only workflow transitions update just version, not catalog_keys.
-- A failed source write or projection rebuild rolls this derived table back.
-- No existing budget documents are changed during backfill.
INSERT INTO project_budget_live.report_legacy_departments
SELECT b.id,d.* FROM project_budget_live.budgets b JOIN project_budget_live.report_projection_state s ON s.budget_id=b.id
CROSS JOIN LATERAL project_budget_live.legacy_department_parts(b.document,s.catalog_keys) d;
CREATE TRIGGER report_legacy_departments_refresh AFTER INSERT OR UPDATE OF catalog_keys ON project_budget_live.report_projection_state FOR EACH ROW EXECUTE FUNCTION project_budget_live.refresh_legacy_departments();

CREATE FUNCTION project_budget_live.legacy_group_scope(p_kind text,p_key text)
RETURNS TABLE(budget_id uuid,version int,company_id uuid)
LANGUAGE sql STABLE SET search_path='' AS $$
 SELECT s.* FROM project_budget_live.legacy_portfolio_scope(p_kind,CASE WHEN p_kind='customer' THEN nullif(p_key,'') END,CASE WHEN p_kind='project' THEN nullif(p_key,'') END,NULL) s
 WHERE p_kind<>'department' OR nullif(p_key,'') IS NULL OR EXISTS(SELECT FROM project_budget_live.report_legacy_departments d WHERE d.budget_id=s.budget_id AND d.department_key=p_key)
$$;
REVOKE ALL ON FUNCTION project_budget_live.legacy_group_scope(text,text) FROM PUBLIC,anon,authenticated;

CREATE FUNCTION project_budget_live.legacy_department_summary(p_key text,p_from date,p_to date)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path='' SET jit=off AS $$
DECLARE as_of date:=(now() AT TIME ZONE 'Asia/Riyadh')::date;
 bounds_from date:=date_trunc('month',p_from::timestamp)::date;
 bounds_to date:=date_trunc('month',p_to::timestamp)::date;
 partial_first boolean:=p_from IS NOT NULL AND p_from<>bounds_from;
 partial_last boolean:=p_to IS NOT NULL AND p_to<>(bounds_to+interval '1 month -1 day')::date;
 result jsonb; stale boolean; count_records bigint;
BEGIN
 WITH scope AS MATERIALIZED (
  SELECT * FROM project_budget_live.legacy_group_scope('department',p_key)
 ), cats AS MATERIALIZED (
  SELECT company_id,project_budget_live.report_catalog_keys(company_id) keys FROM (SELECT DISTINCT company_id FROM scope) c
 ), facts AS MATERIALIZED (
  SELECT s.*,f.actual_finance_doc,CASE WHEN p_key IS NULL THEN '' WHEN p_key='__pending_department_allocation__' THEN '' ELSE p_key END billing_key,CASE WHEN p_key IS NULL THEN 10000 ELSE d.bps END billing_bps,CASE WHEN p_key IS NULL THEN 0 ELSE d.prior_bps END billing_prior,(f.budget_id IS NULL OR state.budget_id IS NULL OR state.version<>s.version OR state.catalog_keys IS DISTINCT FROM project_budget_live.report_filter_used_keys(c.keys,state.catalog_keys)) stale
  FROM scope s JOIN cats c USING(company_id) LEFT JOIN project_budget_live.report_projection_state state USING(budget_id)
  LEFT JOIN project_budget_live.report_budget_fact f USING(budget_id) LEFT JOIN project_budget_live.report_legacy_departments d ON d.budget_id=s.budget_id AND d.department_key=p_key
 ), weights AS (
  SELECT w.budget_id,w.lane,sum(w.cents) FILTER(WHERE w.category<>'administrative') base,sum(w.cents) all_cost
  FROM project_budget_live.report_finance_weights w JOIN facts b USING(budget_id)
  WHERE (w.lane='plan' AND EXISTS(SELECT FROM project_budget_live.report_plan_finance_charges c WHERE c.budget_id=w.budget_id AND (p_from IS NULL OR c.start_date>=p_from) AND(p_to IS NULL OR c.start_date<=p_to))) OR (w.lane='actual' AND b.actual_finance_doc IS NOT NULL) GROUP BY w.budget_id,w.lane
 ), charges AS MATERIALIZED (
  SELECT f.budget_id,'plan'::text lane,f.start_date,f.cost,w.all_cost FROM project_budget_live.report_plan_finance_charges f JOIN facts b USING(budget_id) JOIN weights w ON w.budget_id=f.budget_id AND w.lane='plan' AND w.all_cost<>0
  WHERE (p_from IS NULL OR f.start_date>=p_from) AND(p_to IS NULL OR f.start_date<=p_to)
  UNION ALL SELECT w.budget_id,'actual',f.start_date,f.cost,w.all_cost
  FROM weights w JOIN facts b USING(budget_id) CROSS JOIN LATERAL project_budget_live.report_financing_schedule(b.actual_finance_doc,'actual',coalesce(w.base,0),as_of) f
  WHERE w.lane='actual' AND b.actual_finance_doc IS NOT NULL AND w.all_cost<>0 AND(p_from IS NULL OR f.start_date>=p_from) AND(p_to IS NULL OR f.start_date<=p_to)
 ), running_weights AS MATERIALIZED (
  SELECT w.budget_id,w.lane,w.department,w.cents,sum(w.cents) OVER(PARTITION BY w.budget_id,w.lane ORDER BY w.position ROWS UNBOUNDED PRECEDING) cumulative
  FROM project_budget_live.report_finance_weights w JOIN (SELECT DISTINCT budget_id,lane FROM charges WHERE p_key IS NOT NULL AND cost<>0) c USING(budget_id,lane)
 ), finance AS (
  SELECT date_trunc('month',c.start_date::timestamp)::date AS month,c.lane,sum(c.cost) cents FROM charges c WHERE p_key IS NULL GROUP BY 1,2
  UNION ALL SELECT date_trunc('month',c.start_date::timestamp)::date,c.lane,sum(project_budget_live.report_js_round(c.cost::double precision*w.cumulative::double precision/c.all_cost::double precision)-project_budget_live.report_js_round(c.cost::double precision*(w.cumulative-w.cents)::double precision/c.all_cost::double precision))
  FROM charges c JOIN running_weights w USING(budget_id,lane) WHERE project_budget_live.report_norm(w.department)=p_key GROUP BY 1,2
 ), boundary_lines AS MATERIALIZED (
  -- Calculate identical clipping inputs once and multiply by the number of
  -- source line-parts. Rounding remains per source line, not aggregate.
  SELECT l.month,l.lane,l.category,l.start_date,l.last_date,l.pattern,l.cents,count(*) n
  FROM project_budget_live.report_static_lines l JOIN facts b USING(budget_id)
  WHERE (p_key IS NULL OR project_budget_live.report_norm(l.department)=p_key) AND (bounds_from IS NULL OR l.month>=bounds_from) AND (bounds_to IS NULL OR l.month<=bounds_to)
  AND((partial_first AND l.month=bounds_from) OR(partial_last AND l.month=bounds_to))
  GROUP BY l.month,l.lane,l.category,l.start_date,l.last_date,l.pattern,l.cents
 ), cost_parts AS (
  SELECT l.month,l.lane,l.category,sum(l.cents) cents
  FROM project_budget_live.report_static_monthly l JOIN facts b USING(budget_id)
  WHERE (p_key IS NULL OR project_budget_live.report_norm(l.department)=p_key) AND (bounds_from IS NULL OR l.month>=bounds_from) AND (bounds_to IS NULL OR l.month<=bounds_to)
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
  WHERE e.department_key=b.billing_key AND b.billing_bps IS NOT NULL AND (e.metric='unscheduled' OR(
   (bounds_from IS NULL OR e.month>=bounds_from) AND (bounds_to IS NULL OR e.month<=bounds_to) AND isfinite(e.month)
   AND NOT(partial_first AND e.month=bounds_from) AND NOT(partial_last AND e.month=bounds_to)))
  GROUP BY e.month,e.metric
 ), boundary_billing AS MATERIALIZED (
  -- Whole-month billing uses its relational projection. Boundary months
  -- preserve exact individual events and legacy retention semantics.
  SELECT p.lane,b.document->'data'->p.lane->'billing' bills,p.billing_bps,p.billing_prior,count(*) n
  FROM (SELECT DISTINCT e.budget_id,e.lane,b.billing_bps,b.billing_prior FROM project_budget_live.report_billing_period e JOIN facts b USING(budget_id)
    WHERE e.department_key=b.billing_key AND b.billing_bps IS NOT NULL AND((partial_first AND e.month=bounds_from) OR(partial_last AND e.month=bounds_to))) p
  JOIN project_budget_live.budgets b ON b.id=p.budget_id GROUP BY p.lane,b.document->'data'->p.lane->'billing',p.billing_bps,p.billing_prior
 ), partial_billing AS (
  SELECT date_trunc('month',e.event_date::timestamp)::date AS month,e.metric,sum(p.n*(project_budget_live.report_js_round(e.cents::double precision*(p.billing_prior+p.billing_bps)::double precision/10000)-project_budget_live.report_js_round(e.cents::double precision*p.billing_prior::double precision/10000))) cents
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
 RETURN result;
END $$;
REVOKE ALL ON FUNCTION project_budget_live.legacy_department_summary(text,date,date) FROM PUBLIC,anon,authenticated;

CREATE FUNCTION public.project_budget_grouped_comparison_summary(p_kind text,p_key text DEFAULT NULL,p_from date DEFAULT NULL,p_to date DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' SET jit=off AS $$
DECLARE result jsonb; may_export boolean; fingerprint text; label_overrides jsonb;
 bounds_from date:=date_trunc('month',p_from::timestamp)::date;
 bounds_to date:=date_trunc('month',p_to::timestamp)::date;
 partial_first boolean:=p_from IS NOT NULL AND p_from<>bounds_from;
 partial_last boolean:=p_to IS NOT NULL AND p_to<>(bounds_to+interval '1 month -1 day')::date;
BEGIN
 -- The called summary validates identity, report scope, dates and projection.
 PERFORM budget_v2.require_operations_identity();PERFORM project_budget_live.workflow_actor_session();
 IF p_kind IS NULL OR p_kind NOT IN ('department','customer','project') OR length(coalesce(p_key,''))>240 OR (p_from IS NOT NULL AND NOT isfinite(p_from)) OR (p_to IS NOT NULL AND NOT isfinite(p_to)) OR (p_from IS NOT NULL AND p_to IS NOT NULL AND p_from>p_to) THEN RAISE EXCEPTION 'Invalid grouped comparison filter' USING ERRCODE='22023'; END IF;
 IF NOT p_kind=ANY(project_budget_live.available_report_kinds()) THEN RAISE EXCEPTION 'Comparison report permission required' USING ERRCODE='42501'; END IF;
 p_key:=nullif(p_key,'');
 IF p_kind='department' THEN
  IF EXISTS(SELECT FROM project_budget_live.legacy_group_scope('department',NULL) s WHERE NOT EXISTS(SELECT FROM project_budget_live.report_legacy_departments d WHERE d.budget_id=s.budget_id)) THEN RAISE EXCEPTION 'Department participation projection incomplete' USING ERRCODE='40001'; END IF;
  result:=project_budget_live.legacy_department_summary(p_key,p_from,p_to);
 ELSE result:=public.project_budget_legacy_portfolio_summary(p_kind,CASE WHEN p_kind='customer' THEN p_key END,CASE WHEN p_kind='project' THEN p_key END,NULL,p_from,p_to); END IF;
 -- Print authorization is separate from report-read permission. Check the
 -- complete authorized scope, not the visible page or a user's role label.
 -- Built-in category names can differ across companies. Preserve the old
 -- rule: one nonzero contributing label is displayed; mixed labels use the
 -- default. The extra cost lookup runs only for renamed categories.
 WITH scoped AS MATERIALIZED (
  SELECT * FROM project_budget_live.legacy_group_scope(p_kind,p_key)
 ), scopes AS MATERIALIZED (
  SELECT DISTINCT b.workflow_company_id,b.department_ids FROM scoped s JOIN project_budget_live.budgets b ON b.id=s.budget_id
 ), labels AS MATERIALIZED (
  SELECT c.company_id,x->>'category_key' category,x->>'label' label,d.label default_label
  FROM (SELECT DISTINCT company_id FROM scoped) c
  CROSS JOIN LATERAL jsonb_array_elements(project_budget_live.company_cost_categories(c.company_id)) x
  JOIN project_budget_live.default_cost_categories() d ON d.category_key=x->>'category_key'
 ), changed AS MATERIALIZED (
  SELECT DISTINCT category FROM labels WHERE label<>default_label
 ), boundary_candidates AS MATERIALIZED (
  -- Only the existence of a nonzero clipped line matters for a label. Group
  -- equal clipping inputs before evaluating the exact legacy rounding.
  SELECT s.company_id,l.category,l.start_date,l.last_date,l.pattern,l.cents
  FROM changed k JOIN project_budget_live.report_static_lines l ON l.category=k.category JOIN scoped s USING(budget_id)
  WHERE (p_kind<>'department' OR p_key IS NULL OR project_budget_live.report_norm(l.department)=p_key) AND ((partial_first AND l.month=bounds_from) OR(partial_last AND l.month=bounds_to))
  AND (bounds_from IS NULL OR l.month>=bounds_from) AND (bounds_to IS NULL OR l.month<=bounds_to)
  GROUP BY s.company_id,l.category,l.start_date,l.last_date,l.pattern,l.cents
 ), contributors AS (
  SELECT DISTINCT s.company_id,l.category FROM changed k JOIN project_budget_live.report_static_monthly l ON l.category=k.category JOIN scoped s USING(budget_id)
  WHERE (p_kind<>'department' OR p_key IS NULL OR project_budget_live.report_norm(l.department)=p_key) AND l.cents<>0 AND (bounds_from IS NULL OR l.month>=bounds_from) AND (bounds_to IS NULL OR l.month<=bounds_to)
  AND NOT(partial_first AND l.month=bounds_from) AND NOT(partial_last AND l.month=bounds_to)
  UNION SELECT DISTINCT company_id,category FROM boundary_candidates l
  WHERE project_budget_live.report_filtered_cents(l.cents,l.start_date,l.last_date,l.pattern,p_from,p_to)<>0
 ), unique_labels AS (
  SELECT l.category,min(l.label) label FROM contributors c JOIN labels l USING(company_id,category) GROUP BY l.category HAVING count(DISTINCT l.label)=1
 )
 SELECT (SELECT coalesce(bool_and(project_budget_live.workflow_allowed_for_all(workflow_company_id,department_ids,'report','export')),false) FROM scopes),
 (SELECT md5(coalesce(string_agg(budget_id::text||':'||version::text,',' ORDER BY budget_id),'')) FROM scoped),
 (SELECT coalesce(jsonb_object_agg(category,label),'{}'::jsonb) FROM unique_labels)
 INTO may_export,fingerprint,label_overrides;
 RETURN result||jsonb_build_object('mayExport',may_export,'fingerprint',fingerprint,'labelOverrides',label_overrides);
END $$;
REVOKE ALL ON FUNCTION public.project_budget_grouped_comparison_summary(text,text,date,date) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.project_budget_grouped_comparison_summary(text,text,date,date) TO authenticated;

CREATE FUNCTION public.project_budget_grouped_comparison_detail(p_kind text,p_key text,p_id uuid,p_version int,p_from date DEFAULT NULL,p_to date DEFAULT NULL,p_after text DEFAULT NULL,p_limit int DEFAULT 50)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE lim int:=least(50,greatest(1,coalesce(p_limit,50))); existing project_budget_live.budgets; rows jsonb; as_of date:=(now() AT TIME ZONE 'Asia/Riyadh')::date;
BEGIN
 PERFORM budget_v2.require_operations_identity();PERFORM project_budget_live.workflow_actor_session();
 IF p_kind IS NULL OR p_kind NOT IN ('department','customer','project') OR length(coalesce(p_key,''))>240 OR (p_from IS NOT NULL AND NOT isfinite(p_from)) OR (p_to IS NOT NULL AND NOT isfinite(p_to)) OR(p_from IS NOT NULL AND p_to IS NOT NULL AND p_from>p_to) OR length(coalesce(p_after,''))>24000 THEN RAISE EXCEPTION 'Invalid company detail filter' USING ERRCODE='22023'; END IF;
 SELECT * INTO existing FROM project_budget_live.budgets b WHERE b.id=p_id AND b.stage<>'archived';
 IF NOT FOUND OR NOT p_kind=ANY(project_budget_live.report_kinds(existing.workflow_company_id,existing.department_ids)) OR (nullif(p_key,'') IS NOT NULL AND NOT(CASE p_kind WHEN 'department' THEN EXISTS(SELECT FROM project_budget_live.report_legacy_departments m WHERE m.budget_id=p_id AND m.department_key=p_key) ELSE project_budget_live.report_norm(existing.document->>p_kind)=p_key END)) THEN RAISE EXCEPTION 'Comparison report permission required' USING ERRCODE='42501'; END IF;
 IF p_version IS DISTINCT FROM existing.version THEN RAISE EXCEPTION 'Request changed. Refresh report.' USING ERRCODE='40001'; END IF;
 SELECT coalesce(jsonb_agg(to_jsonb(r) ORDER BY r.row_key COLLATE pg_catalog."C"),'[]'::jsonb) INTO rows FROM (
 SELECT * FROM project_budget_live.legacy_company_detail_rows(existing.document,project_budget_live.report_catalog_keys(existing.workflow_company_id),as_of,p_from,p_to) d
 WHERE (p_kind<>'department' OR nullif(p_key,'') IS NULL OR project_budget_live.report_norm(d.department)=p_key) AND (p_after IS NULL OR d.row_key COLLATE pg_catalog."C">p_after COLLATE pg_catalog."C") ORDER BY d.row_key COLLATE pg_catalog."C" LIMIT lim+1) r;
 IF jsonb_array_length(rows)>lim THEN RETURN jsonb_build_object('records',rows-lim,'after',rows->(lim-1)->>'row_key','asOf',as_of); END IF;
 RETURN jsonb_build_object('records',rows,'after',NULL,'asOf',as_of);
END $$;
REVOKE ALL ON FUNCTION public.project_budget_grouped_comparison_detail(text,text,uuid,int,date,date,text,int) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.project_budget_grouped_comparison_detail(text,text,uuid,int,date,date,text,int) TO authenticated;

CREATE FUNCTION public.project_budget_grouped_comparison_orders(p_kind text,p_key text DEFAULT NULL,p_after uuid DEFAULT NULL,p_limit int DEFAULT 50,p_search text DEFAULT NULL,p_export boolean DEFAULT false,p_detail boolean DEFAULT false,p_from date DEFAULT NULL,p_to date DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE lim int:=least(50,greatest(1,coalesce(p_limit,50))); terms tsquery; found_rows jsonb; export_ok boolean; as_of date:=(now() AT TIME ZONE 'Asia/Riyadh')::date;
BEGIN
 PERFORM budget_v2.require_operations_identity();
 PERFORM project_budget_live.workflow_actor_session();
 IF p_kind IS NULL OR p_kind NOT IN ('department','customer','project') OR length(coalesce(p_key,''))>240 THEN RAISE EXCEPTION 'Invalid grouped report selection' USING ERRCODE='22023'; END IF;
 IF NOT p_kind=ANY(project_budget_live.available_report_kinds()) THEN
  RAISE EXCEPTION 'Company report permission required' USING ERRCODE='42501';
 END IF;
 IF p_export IS NULL OR p_detail IS NULL OR p_detail AND NOT p_export OR (p_export AND nullif(btrim(p_search),'') IS NOT NULL) OR (p_from IS NOT NULL AND NOT isfinite(p_from)) OR (p_to IS NOT NULL AND NOT isfinite(p_to)) OR(p_from IS NOT NULL AND p_to IS NOT NULL AND p_from>p_to) THEN RAISE EXCEPTION 'Invalid company report page options' USING ERRCODE='22023'; END IF;
 IF p_export THEN
  SELECT coalesce(bool_and(project_budget_live.workflow_allowed_for_all(workflow_company_id,department_ids,'report','export')),false) INTO export_ok
  FROM (SELECT DISTINCT b.workflow_company_id,b.department_ids FROM project_budget_live.legacy_group_scope(p_kind,p_key) s JOIN project_budget_live.budgets b ON b.id=s.budget_id) scopes;
  IF NOT export_ok THEN RAISE EXCEPTION 'Full company report export permission required' USING ERRCODE='42501'; END IF;
 END IF;
 IF length(coalesce(p_search,''))>240 THEN RAISE EXCEPTION 'Search is limited to 240 characters' USING ERRCODE='22023'; END IF;
 IF nullif(btrim(p_search),'') IS NOT NULL THEN
  SELECT (string_agg(quote_literal(tok)||':*',' & '))::tsquery INTO terms
  FROM unnest(tsvector_to_array(to_tsvector('pg_catalog.simple'::regconfig,p_search))) tok;
  IF terms IS NULL THEN RETURN jsonb_build_object('records','[]'::jsonb,'after',NULL); END IF;
 END IF;
 WITH scopes AS MATERIALIZED (
  SELECT DISTINCT workflow_company_id,department_ids FROM project_budget_live.budgets WHERE stage<>'archived'
 ), authorized_scopes AS MATERIALIZED (
  SELECT * FROM scopes s WHERE p_kind=ANY(project_budget_live.report_kinds(s.workflow_company_id,s.department_ids))
 ), chosen AS MATERIALIZED (
  SELECT b.* FROM project_budget_live.budgets b
  WHERE b.stage<>'archived' AND (p_after IS NULL OR b.id>p_after)
  AND (nullif(p_key,'') IS NULL OR p_kind='department' AND EXISTS(SELECT FROM project_budget_live.report_legacy_departments d WHERE d.budget_id=b.id AND d.department_key=p_key) OR p_kind='customer' AND project_budget_live.report_norm(b.document->>'customer')=p_key OR p_kind='project' AND project_budget_live.report_norm(b.document->>'project')=p_key)
  AND (terms IS NULL OR project_budget_live.register_search_vector(b.temporary_ref,b.stage,b.document)@@terms)
  AND EXISTS(SELECT FROM authorized_scopes a WHERE a.workflow_company_id=b.workflow_company_id AND a.department_ids IS NOT DISTINCT FROM b.department_ids)
  ORDER BY b.id LIMIT lim+1
 )
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',b.id,'ref',b.temporary_ref,'version',b.version,
  'budgetNumber',b.document->'budgetNumber','po',b.document->'po','orderStatus',b.document->'orderStatus','poDate',b.document->'poDate',
  'customer',b.document->'customer','project',b.document->'project','department',b.document->'department',
  -- Only the billing rows needed for the existing exact budget-period ledger.
  -- No cost lines, attachments, approval history, or complete documents.
  'data',jsonb_build_object('plan',jsonb_build_object('billing',coalesce(b.document->'data'->'plan'->'billing','[]')),
   'actual',jsonb_build_object('billing',coalesce(b.document->'data'->'actual'->'billing','[]'))),
  'details',CASE WHEN p_detail THEN (SELECT coalesce(jsonb_agg(to_jsonb(d) ORDER BY d.row_key COLLATE pg_catalog."C"),'[]') FROM project_budget_live.legacy_company_detail_rows(b.document,project_budget_live.report_catalog_keys(b.workflow_company_id),as_of,p_from,p_to) d WHERE p_kind<>'department' OR nullif(p_key,'') IS NULL OR project_budget_live.report_norm(d.department)=p_key) ELSE NULL END) ORDER BY b.id),'[]'::jsonb)
 INTO found_rows FROM chosen b;
 IF jsonb_array_length(found_rows)>lim THEN RETURN jsonb_build_object('records',found_rows-lim,'after',found_rows->(lim-1)->>'id'); END IF;
 RETURN jsonb_build_object('records',found_rows,'after',NULL);
END $$;
REVOKE ALL ON FUNCTION public.project_budget_grouped_comparison_orders(text,text,uuid,int,text,boolean,boolean,date,date) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.project_budget_grouped_comparison_orders(text,text,uuid,int,text,boolean,boolean,date,date) TO authenticated;

-- Paged group selection and billing comparisons. Whole-month projections are
-- used for totals; exact individual event rounding applies to boundary dates.
CREATE FUNCTION public.project_budget_grouped_comparison_groups(p_kind text,p_after text DEFAULT NULL,p_limit int DEFAULT 50,p_search text DEFAULT NULL,p_from date DEFAULT NULL,p_to date DEFAULT NULL,p_export boolean DEFAULT false,p_financial boolean DEFAULT true)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' SET jit=off AS $$
DECLARE lim int:=least(50,greatest(1,coalesce(p_limit,50))); rows jsonb; export_ok boolean; stale boolean; search text:=project_budget_live.report_norm(p_search);
 bounds_from date:=date_trunc('month',p_from::timestamp)::date; bounds_to date:=date_trunc('month',p_to::timestamp)::date;
 partial_first boolean:=p_from IS NOT NULL AND p_from<>bounds_from;
 partial_last boolean:=p_to IS NOT NULL AND p_to<>(bounds_to+interval '1 month -1 day')::date;
BEGIN
 PERFORM budget_v2.require_operations_identity();PERFORM project_budget_live.workflow_actor_session();
 IF p_kind IS NULL OR p_kind NOT IN ('department','customer','project') OR length(coalesce(p_after,''))>240 OR length(coalesce(p_search,''))>240 OR p_export IS NULL OR p_financial IS NULL OR (p_export AND (search<>'' OR NOT p_financial)) OR (p_from IS NOT NULL AND NOT isfinite(p_from)) OR (p_to IS NOT NULL AND NOT isfinite(p_to)) OR(p_from IS NOT NULL AND p_to IS NOT NULL AND p_from>p_to) THEN RAISE EXCEPTION 'Invalid group comparison filters' USING ERRCODE='22023'; END IF;
 IF NOT p_kind=ANY(project_budget_live.available_report_kinds()) THEN RAISE EXCEPTION 'Comparison report permission required' USING ERRCODE='42501'; END IF;
 IF p_export THEN
  SELECT coalesce(bool_and(project_budget_live.workflow_allowed_for_all(workflow_company_id,department_ids,'report','export')),false) INTO export_ok FROM (SELECT DISTINCT b.workflow_company_id,b.department_ids FROM project_budget_live.legacy_group_scope(p_kind,NULL) s JOIN project_budget_live.budgets b ON b.id=s.budget_id) scopes;
  IF NOT export_ok THEN RAISE EXCEPTION 'Full comparison export permission required' USING ERRCODE='42501'; END IF;
 END IF;
 WITH scope AS MATERIALIZED (SELECT * FROM project_budget_live.legacy_group_scope(p_kind,NULL)),
 catalog AS MATERIALIZED (SELECT company_id,project_budget_live.report_catalog_keys(company_id) keys FROM (SELECT DISTINCT company_id FROM scope WHERE p_financial) c),
 stale_scope AS (SELECT EXISTS(SELECT FROM scope s JOIN catalog c USING(company_id) LEFT JOIN project_budget_live.report_projection_state p USING(budget_id) LEFT JOIN project_budget_live.report_budget_fact f USING(budget_id) WHERE p.budget_id IS NULL OR f.budget_id IS NULL OR p.version<>s.version OR p.catalog_keys IS DISTINCT FROM project_budget_live.report_filter_used_keys(c.keys,p.catalog_keys)) OR (p_kind='department' AND EXISTS(SELECT FROM scope s WHERE NOT EXISTS(SELECT FROM project_budget_live.report_legacy_departments d WHERE d.budget_id=s.budget_id))) stale),
 members AS MATERIALIZED (
  SELECT s.budget_id,project_budget_live.report_norm(b.document->>p_kind) key,b.document->>p_kind label,''::text billing_key,10000::numeric bps,0::numeric prior_bps
  FROM scope s JOIN project_budget_live.budgets b ON b.id=s.budget_id WHERE p_kind IN ('customer','project')
  UNION ALL SELECT s.budget_id,d.department_key,d.label,CASE WHEN d.department_key='__pending_department_allocation__' THEN '' ELSE d.department_key END,d.bps,d.prior_bps
  FROM scope s JOIN project_budget_live.report_legacy_departments d USING(budget_id) WHERE p_kind='department'
 ), labels AS (
  SELECT DISTINCT ON (key COLLATE pg_catalog."C") key,label FROM members WHERE key<>'' ORDER BY key COLLATE pg_catalog."C",budget_id DESC
 ), chosen AS MATERIALIZED (
  SELECT * FROM labels WHERE (p_after IS NULL OR key COLLATE pg_catalog."C">p_after COLLATE pg_catalog."C") AND (search='' OR strpos(project_budget_live.report_norm(label),search)>0 OR strpos(key,search)>0)
  ORDER BY key COLLATE pg_catalog."C" LIMIT lim+1
 ), chosen_members AS MATERIALIZED (
  SELECT m.* FROM members m JOIN chosen c USING(key) WHERE p_financial AND m.bps IS NOT NULL
 ), whole AS (
  SELECT m.key,e.metric,sum(e.cents) cents FROM chosen_members m JOIN project_budget_live.report_billing_period e USING(budget_id)
  WHERE e.department_key=m.billing_key AND (e.metric='unscheduled' OR ((bounds_from IS NULL OR e.month>=bounds_from) AND(bounds_to IS NULL OR e.month<=bounds_to) AND isfinite(e.month) AND NOT(partial_first AND e.month=bounds_from) AND NOT(partial_last AND e.month=bounds_to))) GROUP BY m.key,e.metric
 ), boundary AS MATERIALIZED (
  SELECT p.key,p.lane,b.document->'data'->p.lane->'billing' bills,p.bps,p.prior_bps,count(*) n
  FROM (SELECT DISTINCT m.key,e.budget_id,e.lane,m.bps,m.prior_bps FROM chosen_members m JOIN project_budget_live.report_billing_period e USING(budget_id) WHERE e.department_key=m.billing_key AND((partial_first AND e.month=bounds_from) OR(partial_last AND e.month=bounds_to))) p
  JOIN project_budget_live.budgets b ON b.id=p.budget_id GROUP BY p.key,p.lane,b.document->'data'->p.lane->'billing',p.bps,p.prior_bps
 ), clipped AS (
  SELECT p.key,e.metric,sum(p.n*(project_budget_live.report_js_round(e.cents::double precision*(p.bps+p.prior_bps)::double precision/10000)-project_budget_live.report_js_round(e.cents::double precision*p.prior_bps::double precision/10000))) cents
  FROM boundary p CROSS JOIN LATERAL project_budget_live.report_billing_events(jsonb_build_object('data',jsonb_build_object(p.lane,jsonb_build_object('billing',coalesce(p.bills,'[]')))),p.lane) e
  WHERE e.event_date IS NOT NULL AND(p_from IS NULL OR e.event_date>=p_from) AND(p_to IS NULL OR e.event_date<=p_to)
  AND((partial_first AND date_trunc('month',e.event_date::timestamp)::date=bounds_from) OR(partial_last AND date_trunc('month',e.event_date::timestamp)::date=bounds_to)) GROUP BY p.key,e.metric
 ), metrics AS (
  SELECT key,jsonb_object_agg(metric,cents) tot FROM(SELECT key,metric,sum(cents) cents FROM (SELECT * FROM whole UNION ALL SELECT * FROM clipped) m GROUP BY key,metric) v GROUP BY key
 )
 SELECT coalesce(jsonb_agg(jsonb_build_object('key',c.key,'label',c.label,'tot',jsonb_build_object('expect',0,'received',0,'invoicePlan',0,'invoiceActual',0,'advancePlan',0,'advanceActual',0,'unscheduled',0)||coalesce(m.tot,'{}')) ORDER BY c.key COLLATE pg_catalog."C"),'[]'::jsonb),(SELECT stale_scope.stale FROM stale_scope) INTO rows,stale FROM chosen c LEFT JOIN metrics m USING(key);
 IF stale THEN RAISE EXCEPTION 'Budget projection is stale or incomplete' USING ERRCODE='40001'; END IF;
 IF jsonb_array_length(rows)>lim THEN RETURN jsonb_build_object('records',rows-lim,'after',rows->(lim-1)->>'key'); END IF;
 RETURN jsonb_build_object('records',rows,'after',NULL);
END $$;
REVOKE ALL ON FUNCTION public.project_budget_grouped_comparison_groups(text,text,int,text,date,date,boolean,boolean) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.project_budget_grouped_comparison_groups(text,text,int,text,date,date,boolean,boolean) TO authenticated;
