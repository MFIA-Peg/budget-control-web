-- Legacy Company Comparison (not Master Budget). The existing relational
-- portfolio aggregate preserves independent budget sums and inclusive dates.
-- Include only company-report-authorized requests, with bounded PO metadata.
CREATE FUNCTION public.project_budget_company_comparison_summary(p_from date DEFAULT NULL,p_to date DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' SET jit=off AS $$
DECLARE result jsonb; may_export boolean; fingerprint text; label_overrides jsonb;
 bounds_from date:=date_trunc('month',p_from::timestamp)::date;
 bounds_to date:=date_trunc('month',p_to::timestamp)::date;
 partial_first boolean:=p_from IS NOT NULL AND p_from<>bounds_from;
 partial_last boolean:=p_to IS NOT NULL AND p_to<>(bounds_to+interval '1 month -1 day')::date;
BEGIN
 -- The called summary validates identity, report scope, dates and projection.
 result:=public.project_budget_legacy_portfolio_summary('company',NULL,NULL,NULL,p_from,p_to);
 -- Print authorization is separate from report-read permission. Check the
 -- complete authorized scope, not the visible page or a user's role label.
 -- Built-in category names can differ across companies. Preserve the old
 -- rule: one nonzero contributing label is displayed; mixed labels use the
 -- default. The extra cost lookup runs only for renamed categories.
 WITH scoped AS MATERIALIZED (
  SELECT * FROM project_budget_live.legacy_portfolio_scope('company',NULL,NULL,NULL)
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
  WHERE ((partial_first AND l.month=bounds_from) OR(partial_last AND l.month=bounds_to))
  AND (bounds_from IS NULL OR l.month>=bounds_from) AND (bounds_to IS NULL OR l.month<=bounds_to)
  GROUP BY s.company_id,l.category,l.start_date,l.last_date,l.pattern,l.cents
 ), contributors AS (
  SELECT DISTINCT s.company_id,l.category FROM changed k JOIN project_budget_live.report_static_monthly l ON l.category=k.category JOIN scoped s USING(budget_id)
  WHERE l.cents<>0 AND (bounds_from IS NULL OR l.month>=bounds_from) AND (bounds_to IS NULL OR l.month<=bounds_to)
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
REVOKE ALL ON FUNCTION public.project_budget_company_comparison_summary(date,date) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.project_budget_company_comparison_summary(date,date) TO authenticated;

-- Detail projection computed only for explicitly chosen requests, preserving
-- old row pairing by normalized department, item and unit, with class exact.
CREATE FUNCTION project_budget_live.legacy_company_detail_rows(p_doc jsonb,p_keys text[],p_asof date,p_from date,p_to date)
RETURNS TABLE(row_key text,month text,department text,cost_class text,category text,description text,plan numeric,actual numeric)
-- This narrowly scoped per-budget function has a high planner estimate for
-- lateral JSON/month expansion; disabling JIT avoids compiling tiny detail
-- pages repeatedly. It is restored automatically on function exit.
LANGUAGE sql IMMUTABLE SET search_path='' SET jit=off AS $$
 WITH direct AS MATERIALIZED (
  SELECT l.lane,k.key category,src.r->>'department' department,src.r->>'class' cost_class,
   coalesce(nullif(src.r->>'item',''),nullif(src.r->>'job',''),'Summary') item,coalesce(src.r->>'unit','') unit,part.*,
   row_number() OVER(PARTITION BY l.lane ORDER BY k.kord,src.rord,part.month) position
  FROM unnest(ARRAY['plan','actual']) l(lane) CROSS JOIN unnest(p_keys) WITH ORDINALITY k(key,kord)
  CROSS JOIN LATERAL jsonb_array_elements(coalesce(p_doc->'data'->l.lane->k.key,'[]')) WITH ORDINALITY src(r,rord)
  CROSS JOIN LATERAL project_budget_live.report_line_parts(k.key,src.r) part WHERE k.key<>'billing'
 ), totals AS (
  SELECT lane,coalesce(sum(cents) FILTER(WHERE category<>'administrative'),0) base,coalesce(sum(cents),0) all_cost FROM direct GROUP BY lane
 ), overhead AS (
  SELECT t.lane,k category,project_budget_live.report_js_money(t.base::double precision/100*project_budget_live.num(p_doc->'rates'->t.lane->>k)::double precision/100) target,NULL::date charge,t.base denominator
  FROM totals t CROSS JOIN unnest(ARRAY['admin','reserve']) k
  UNION ALL SELECT t.lane,'finance',f.cost,f.start_date,t.all_cost FROM totals t
   CROSS JOIN LATERAL project_budget_live.report_financing_schedule(p_doc,t.lane,t.base,p_asof) f
   WHERE project_budget_live.num(CASE WHEN t.lane='actual' THEN coalesce(nullif(p_doc->'rates'->'actual'->>'finance',''),p_doc->'rates'->'plan'->>'finance') ELSE p_doc->'rates'->'plan'->>'finance' END)>0
 ), shares AS (
  SELECT d.lane,o.category,d.department,'Project overhead'::text cost_class,
   (CASE o.category WHEN 'admin' THEN 'Administrative costs' WHEN 'finance' THEN 'Financing costs' ELSE 'Contingency reserve' END)::text item,''::text unit,
   coalesce(date_trunc('month',o.charge::timestamp)::date,d.month) AS month,
   coalesce(o.charge,d.start_date) start_date,coalesce(o.charge,d.last_date) last_date,CASE WHEN o.charge IS NULL THEN d.pattern ELSE '' END pattern,
   d.position,o.charge,project_budget_live.report_js_round(o.target::double precision*
   sum(CASE WHEN o.charge IS NULL AND d.category='administrative' THEN 0 ELSE d.cents END) OVER(PARTITION BY d.lane,o.category,o.charge ORDER BY d.position ROWS UNBOUNDED PRECEDING)::double precision/o.denominator::double precision) v
  FROM overhead o JOIN direct d ON d.lane=o.lane WHERE o.denominator<>0 AND o.target<>0
 ), allocated AS (
  SELECT s.lane,s.category,s.department,s.cost_class,s.item,s.unit,s.month,s.start_date,s.last_date,s.pattern,s.position,
   s.v-lag(s.v,1,0::numeric) OVER(PARTITION BY s.lane,s.category,s.charge ORDER BY s.position) cents FROM shares s
 ), combined AS (
  SELECT d.lane,d.category,d.department,d.cost_class,d.item,d.unit,d.month,d.start_date,d.last_date,d.pattern,d.position,d.cents FROM direct d
  UNION ALL SELECT * FROM allocated WHERE cents<>0
 ), clipped AS (
  SELECT c.*,project_budget_live.report_filtered_cents(c.cents,c.start_date,c.last_date,c.pattern,p_from,p_to) part FROM combined c
 ), paired AS (
  SELECT jsonb_build_array(to_char(c.month,'YYYY-MM'),c.category,project_budget_live.report_norm(c.department),c.cost_class,project_budget_live.report_norm(c.item),project_budget_live.report_norm(c.unit))::text key,
   to_char(c.month,'YYYY-MM') AS month,(array_agg(c.department ORDER BY c.lane DESC,c.position))[1] department,c.cost_class,c.category,
   (array_agg(c.item||CASE WHEN c.unit<>'' THEN ' · '||c.unit ELSE '' END ORDER BY c.lane DESC,c.position))[1] description,
   coalesce(sum(part) FILTER(WHERE lane='plan'),0) plan,coalesce(sum(part) FILTER(WHERE lane='actual'),0) actual
  FROM clipped c WHERE c.part<>0 GROUP BY c.month,c.category,project_budget_live.report_norm(c.department),c.cost_class,project_budget_live.report_norm(c.item),project_budget_live.report_norm(c.unit)
 ) SELECT key,month,department,cost_class,category,description,plan,actual FROM paired
$$;
REVOKE ALL ON FUNCTION project_budget_live.legacy_company_detail_rows(jsonb,text[],date,date,date) FROM PUBLIC,anon,authenticated;

CREATE FUNCTION public.project_budget_company_comparison_detail(p_id uuid,p_version int,p_from date DEFAULT NULL,p_to date DEFAULT NULL,p_after text DEFAULT NULL,p_limit int DEFAULT 50)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE lim int:=least(50,greatest(1,coalesce(p_limit,50))); existing project_budget_live.budgets; rows jsonb; as_of date:=(now() AT TIME ZONE 'Asia/Riyadh')::date;
BEGIN
 PERFORM budget_v2.require_operations_identity();PERFORM project_budget_live.workflow_actor_session();
 IF (p_from IS NOT NULL AND NOT isfinite(p_from)) OR (p_to IS NOT NULL AND NOT isfinite(p_to)) OR(p_from IS NOT NULL AND p_to IS NOT NULL AND p_from>p_to) OR length(coalesce(p_after,''))>24000 THEN RAISE EXCEPTION 'Invalid company detail filter' USING ERRCODE='22023'; END IF;
 SELECT * INTO existing FROM project_budget_live.budgets b WHERE b.id=p_id AND b.stage<>'archived';
 IF NOT FOUND OR NOT 'company'=ANY(project_budget_live.report_kinds(existing.workflow_company_id,existing.department_ids)) THEN RAISE EXCEPTION 'Company report permission required' USING ERRCODE='42501'; END IF;
 IF p_version IS DISTINCT FROM existing.version THEN RAISE EXCEPTION 'Request changed. Refresh report.' USING ERRCODE='40001'; END IF;
 SELECT coalesce(jsonb_agg(to_jsonb(r) ORDER BY r.row_key COLLATE pg_catalog."C"),'[]'::jsonb) INTO rows FROM (
 SELECT * FROM project_budget_live.legacy_company_detail_rows(existing.document,project_budget_live.report_catalog_keys(existing.workflow_company_id),as_of,p_from,p_to) d
 WHERE p_after IS NULL OR d.row_key COLLATE pg_catalog."C">p_after COLLATE pg_catalog."C" ORDER BY d.row_key COLLATE pg_catalog."C" LIMIT lim+1) r;
 IF jsonb_array_length(rows)>lim THEN RETURN jsonb_build_object('records',rows-lim,'after',rows->(lim-1)->>'row_key','asOf',as_of); END IF;
 RETURN jsonb_build_object('records',rows,'after',NULL,'asOf',as_of);
END $$;
REVOKE ALL ON FUNCTION public.project_budget_company_comparison_detail(uuid,int,date,date,text,int) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.project_budget_company_comparison_detail(uuid,int,date,date,text,int) TO authenticated;

CREATE FUNCTION public.project_budget_company_comparison_orders(p_after uuid DEFAULT NULL,p_limit int DEFAULT 50,p_search text DEFAULT NULL,p_export boolean DEFAULT false,p_detail boolean DEFAULT false,p_from date DEFAULT NULL,p_to date DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE lim int:=least(50,greatest(1,coalesce(p_limit,50))); terms tsquery; found_rows jsonb; export_ok boolean; as_of date:=(now() AT TIME ZONE 'Asia/Riyadh')::date;
BEGIN
 PERFORM budget_v2.require_operations_identity();
 PERFORM project_budget_live.workflow_actor_session();
 IF NOT 'company'=ANY(project_budget_live.available_report_kinds()) THEN
  RAISE EXCEPTION 'Company report permission required' USING ERRCODE='42501';
 END IF;
 IF p_export IS NULL OR p_detail IS NULL OR p_detail AND NOT p_export OR (p_export AND nullif(btrim(p_search),'') IS NOT NULL) OR (p_from IS NOT NULL AND NOT isfinite(p_from)) OR (p_to IS NOT NULL AND NOT isfinite(p_to)) OR(p_from IS NOT NULL AND p_to IS NOT NULL AND p_from>p_to) THEN RAISE EXCEPTION 'Invalid company report page options' USING ERRCODE='22023'; END IF;
 IF p_export THEN
  SELECT coalesce(bool_and(project_budget_live.workflow_allowed_for_all(workflow_company_id,department_ids,'report','export')),false) INTO export_ok
  FROM (SELECT DISTINCT b.workflow_company_id,b.department_ids FROM project_budget_live.legacy_portfolio_scope('company',NULL,NULL,NULL) s JOIN project_budget_live.budgets b ON b.id=s.budget_id) scopes;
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
  SELECT * FROM scopes s WHERE 'company'=ANY(project_budget_live.report_kinds(s.workflow_company_id,s.department_ids))
 ), chosen AS MATERIALIZED (
  SELECT b.* FROM project_budget_live.budgets b
  WHERE b.stage<>'archived' AND (p_after IS NULL OR b.id>p_after)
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
  'details',CASE WHEN p_detail THEN (SELECT coalesce(jsonb_agg(to_jsonb(d) ORDER BY d.row_key COLLATE pg_catalog."C"),'[]') FROM project_budget_live.legacy_company_detail_rows(b.document,project_budget_live.report_catalog_keys(b.workflow_company_id),as_of,p_from,p_to) d) ELSE NULL END) ORDER BY b.id),'[]'::jsonb)
 INTO found_rows FROM chosen b;
 IF jsonb_array_length(found_rows)>lim THEN RETURN jsonb_build_object('records',found_rows-lim,'after',found_rows->(lim-1)->>'id'); END IF;
 RETURN jsonb_build_object('records',found_rows,'after',NULL);
END $$;
REVOKE ALL ON FUNCTION public.project_budget_company_comparison_orders(uuid,int,text,boolean,boolean,date,date) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.project_budget_company_comparison_orders(uuid,int,text,boolean,boolean,date,date) TO authenticated;
