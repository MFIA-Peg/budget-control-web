-- Independent relational Master report optimization proof; not wired to public API.
-- Persist narrow financial metadata and event aggregates. Source documents stay
-- authoritative; only the actual financing input required for as-of is copied.
CREATE TABLE project_budget_live.report_budget_fact(
 budget_id uuid PRIMARY KEY REFERENCES project_budget_live.report_projection_state(budget_id) ON DELETE CASCADE,
 currency text NOT NULL,header_cents numeric(30,0),actual_present boolean NOT NULL,
 legacy_order_fallback boolean NOT NULL,actual_finance_doc jsonb
);
CREATE TABLE project_budget_live.report_billing_source(
 budget_id uuid NOT NULL REFERENCES project_budget_live.report_projection_state(budget_id) ON DELETE CASCADE,
 lane text NOT NULL,signature jsonb NOT NULL,explicit_allocation boolean NOT NULL,
 PRIMARY KEY(budget_id,lane)
);
CREATE TABLE project_budget_live.report_billing_period(
 budget_id uuid NOT NULL REFERENCES project_budget_live.report_projection_state(budget_id) ON DELETE CASCADE,
 lane text NOT NULL,department_key text NOT NULL,month date NOT NULL,metric text NOT NULL,cents numeric(30,0) NOT NULL,
 PRIMARY KEY(budget_id,lane,department_key,month,metric)
);
CREATE INDEX report_billing_month_idx ON project_budget_live.report_billing_period(month,budget_id);
CREATE TABLE project_budget_live.report_static_monthly(
 budget_id uuid NOT NULL REFERENCES project_budget_live.report_projection_state(budget_id) ON DELETE CASCADE,
 lane text NOT NULL,category text NOT NULL,department text NOT NULL,month date NOT NULL,cents numeric(30,0) NOT NULL,
 PRIMARY KEY(budget_id,lane,category,department,month)
);
CREATE INDEX report_static_monthly_period_idx ON project_budget_live.report_static_monthly(month,budget_id);
ALTER TABLE project_budget_live.report_budget_fact ENABLE ROW LEVEL SECURITY;
ALTER TABLE project_budget_live.report_billing_source ENABLE ROW LEVEL SECURITY;
ALTER TABLE project_budget_live.report_billing_period ENABLE ROW LEVEL SECURITY;
ALTER TABLE project_budget_live.report_static_monthly ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON project_budget_live.report_budget_fact,project_budget_live.report_billing_source,project_budget_live.report_billing_period,project_budget_live.report_static_monthly FROM PUBLIC,anon,authenticated;

CREATE FUNCTION project_budget_live.report_department_weights(p_doc jsonb,p_ordered text[])
RETURNS TABLE(department_key text,bps numeric,prior_bps numeric,explicit_allocation boolean)
LANGUAGE sql IMMUTABLE SET search_path='' AS $$
 WITH weights AS (
  SELECT k,ord,CASE WHEN cardinality(p_ordered)=1 THEN 10000::numeric
   WHEN a IS NOT NULL AND a>=0 AND a<=100 AND abs(a*100-round(a*100))<0.000001 THEN round(a*100) END bp
  FROM unnest(p_ordered) WITH ORDINALITY d(k,ord)
  CROSS JOIN LATERAL (SELECT nullif(p_doc->'departmentAllocation'->>d.k,'')::numeric a) raw
 ), valid AS (
  SELECT coalesce(sum(bp),0)=10000 AND coalesce(bool_and(bp IS NOT NULL),false) ok FROM weights
 )
 SELECT k,bp,coalesce(sum(bp) OVER(ORDER BY ord ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING),0),cardinality(p_ordered)>1
 FROM weights CROSS JOIN valid WHERE valid.ok
$$;
REVOKE ALL ON FUNCTION project_budget_live.report_department_weights(jsonb,text[]) FROM PUBLIC,anon,authenticated;

CREATE FUNCTION project_budget_live.refresh_report_relational_facts(p_id uuid,p_doc jsonb,p_keys text[])
RETURNS void LANGUAGE plpgsql SET search_path='' AS $$
DECLARE ordered text[]; actual_present boolean; finance_doc jsonb; allocation_confirmed boolean:=false;
BEGIN
 SELECT EXISTS(SELECT FROM jsonb_each(coalesce(p_doc->'data'->'actual','{}')) e WHERE jsonb_typeof(e.value)='array' AND jsonb_array_length(e.value)>0) INTO actual_present;
 -- Read only billing and direct administrative input for dynamic finance.
 IF project_budget_live.num(coalesce(nullif(p_doc->'rates'->'actual'->>'finance',''),p_doc->'rates'->'plan'->>'finance'))>0 THEN
  finance_doc:=jsonb_build_object('projectStart',p_doc->'projectStart','projectEnd',p_doc->'projectEnd','projectFinalPayment',p_doc->'projectFinalPayment',
    'rates',p_doc->'rates','data',jsonb_build_object('actual',jsonb_build_object('billing',coalesce(p_doc->'data'->'actual'->'billing','[]'),'administrative',coalesce(p_doc->'data'->'actual'->'administrative','[]'))));
 END IF;
 INSERT INTO project_budget_live.report_budget_fact VALUES(p_id,coalesce(upper(btrim(p_doc->>'currency')),''),CASE WHEN nullif(p_doc->>'projectValueBeforeVat','') IS NOT NULL THEN project_budget_live.report_js_round((p_doc->>'projectValueBeforeVat')::double precision*100) END,
 actual_present,NOT(coalesce((p_doc->>'independentReference')::boolean,false) OR nullif(p_doc->>'sourceCustomerId','') IS NOT NULL OR nullif(p_doc->>'sourceProjectId','') IS NOT NULL OR nullif(p_doc->>'sharedReferenceOrderId','') IS NOT NULL),finance_doc)
 ON CONFLICT(budget_id) DO UPDATE SET currency=excluded.currency,header_cents=excluded.header_cents,actual_present=excluded.actual_present,legacy_order_fallback=excluded.legacy_order_fallback,actual_finance_doc=excluded.actual_finance_doc;
 DELETE FROM project_budget_live.report_static_monthly WHERE budget_id=p_id;
 INSERT INTO project_budget_live.report_static_monthly SELECT budget_id,lane,category,department,month,sum(cents)
 FROM project_budget_live.report_static_lines WHERE budget_id=p_id GROUP BY budget_id,lane,category,department,month;
 DELETE FROM project_budget_live.report_billing_period WHERE budget_id=p_id;
 DELETE FROM project_budget_live.report_billing_source WHERE budget_id=p_id;
 IF NOT EXISTS(SELECT FROM unnest(ARRAY['plan','actual']) l WHERE jsonb_array_length(coalesce(p_doc->'data'->l->'billing','[]'))>0) THEN RETURN;END IF;
 ordered:=project_budget_live.report_participant_order(p_doc,p_keys);
 SELECT coalesce(bool_or(explicit_allocation),false) INTO allocation_confirmed FROM project_budget_live.report_department_weights(p_doc,ordered);
 INSERT INTO project_budget_live.report_billing_source
 SELECT p_id,l,project_budget_live.master_billing_signature(p_doc->'data'->l->'billing'),allocation_confirmed
 FROM unnest(ARRAY['plan','actual']) l WHERE jsonb_array_length(coalesce(p_doc->'data'->l->'billing','[]'))>0;
 INSERT INTO project_budget_live.report_billing_period
 WITH events AS MATERIALIZED (
  SELECT l lane,coalesce(date_trunc('month',e.event_date::timestamp)::date,'infinity'::date) AS month,
   CASE WHEN e.event_date IS NULL THEN 'unscheduled' ELSE e.metric END metric,e.cents
  FROM unnest(ARRAY['plan','actual']) l CROSS JOIN LATERAL project_budget_live.report_billing_events(p_doc,l) e
  WHERE e.event_date IS NOT NULL OR e.metric='expect'
 ), split AS (
  SELECT lane,''::text department_key,month,metric,cents FROM events
  UNION ALL SELECT e.lane,w.department_key,e.month,e.metric,
    project_budget_live.report_js_round(e.cents::double precision*(w.prior_bps+w.bps)::double precision/10000)-
    project_budget_live.report_js_round(e.cents::double precision*w.prior_bps::double precision/10000)
  FROM events e CROSS JOIN project_budget_live.report_department_weights(p_doc,ordered) w
 )
 SELECT p_id,lane,department_key,month,metric,sum(cents) FROM split GROUP BY lane,department_key,month,metric;
END $$;
REVOKE ALL ON FUNCTION project_budget_live.refresh_report_relational_facts(uuid,jsonb,text[]) FROM PUBLIC,anon,authenticated;


-- Integrate narrow projection into the same transaction (including explicit catalog rebuild).
CREATE OR REPLACE FUNCTION project_budget_live.refresh_report_projection(p_id uuid,p_version int,p_company uuid,p_document jsonb)
RETURNS void LANGUAGE plpgsql SET search_path='' AS $$
DECLARE keys text[]:=project_budget_live.report_used_catalog_keys(p_company,p_document);static_doc jsonb:=p_document;
BEGIN
 -- Existing saved custom keys must be in the retained company catalog.
 IF EXISTS(SELECT FROM unnest(ARRAY['plan','actual']) l CROSS JOIN LATERAL jsonb_each(coalesce(p_document->'data'->l,'{}')) x
 WHERE x.key<>'billing' AND jsonb_typeof(x.value)='array' AND jsonb_array_length(x.value)>0 AND NOT(x.key=ANY(keys))) THEN
  RAISE EXCEPTION 'Budget projection category catalog mismatch';
 END IF;
 INSERT INTO project_budget_live.report_projection_state VALUES(p_id,p_version,p_company,keys)
 ON CONFLICT(budget_id) DO UPDATE SET version=excluded.version,company_id=excluded.company_id,catalog_keys=excluded.catalog_keys;
 DELETE FROM project_budget_live.report_static_lines WHERE budget_id=p_id;
 DELETE FROM project_budget_live.report_finance_weights WHERE budget_id=p_id;
 INSERT INTO project_budget_live.report_finance_weights
 SELECT p_id,l,row_number() OVER(PARTITION BY l ORDER BY k.kord,r.rord,p.month),
 coalesce(r.value->>'department',''),k.key,p.cents
 FROM unnest(ARRAY['plan','actual']) l CROSS JOIN unnest(keys) WITH ORDINALITY k(key,kord)
 CROSS JOIN LATERAL jsonb_array_elements(coalesce(p_document->'data'->l->k.key,'[]')) WITH ORDINALITY r(value,rord)
 CROSS JOIN LATERAL project_budget_live.report_line_parts(k.key,r.value) p;
 DELETE FROM project_budget_live.report_plan_finance_charges WHERE budget_id=p_id;
 INSERT INTO project_budget_live.report_plan_finance_charges
 SELECT p_id,f.start_date,f.cost FROM (
  SELECT coalesce(sum(cents) FILTER(WHERE category<>'administrative'),0) base FROM project_budget_live.report_finance_weights WHERE budget_id=p_id AND lane='plan'
 ) t CROSS JOIN LATERAL project_budget_live.report_financing_schedule(p_document,'plan',t.base,DATE '2000-01-01') f
 WHERE f.cost<>0 AND project_budget_live.num(p_document->'rates'->'plan'->>'finance')>0;

 -- Finance remains explicitly as-of, not persisted at save-time.
 static_doc:=jsonb_set(static_doc,'{rates}',jsonb_build_object(
  'plan',coalesce(static_doc->'rates'->'plan','{}')||'{"finance":0}'::jsonb,
  'actual',coalesce(static_doc->'rates'->'actual','{}')||'{"finance":0}'::jsonb));
 INSERT INTO project_budget_live.report_static_lines
 SELECT p_id,l,p.* FROM unnest(ARRAY['plan','actual']) l
 CROSS JOIN LATERAL project_budget_live.report_cost_lines(static_doc,l,keys,DATE '2000-01-01') p;
 PERFORM project_budget_live.refresh_report_relational_facts(p_id,p_document,keys);
END $$;
CREATE FUNCTION project_budget_live.master_relational_org(p_year int)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path='' AS $$
DECLARE companies jsonb; depts jsonb; extras jsonb;
BEGIN
 PERFORM budget_v2.require_operations_identity();
 PERFORM project_budget_live.workflow_actor_session();
 IF auth.jwt()->>'aal' IS DISTINCT FROM 'aal2' THEN RAISE EXCEPTION 'Verified identity required' USING ERRCODE='42501'; END IF;
 IF p_year IS NULL OR p_year NOT BETWEEN 2000 AND 2200 THEN RAISE EXCEPTION 'Choose a valid reporting year'; END IF;
 WITH allowed AS MATERIALIZED (
  SELECT d.company_id,d.shared_department_id,project_budget_live.report_kinds(d.company_id,ARRAY[d.shared_department_id]) kinds
  FROM workspace_org_private.company_departments d
 ), scoped AS MATERIALIZED (
  SELECT * FROM allowed WHERE kinds && ARRAY['project','department','company']
 ), totals AS (
  SELECT a.company_id, bool_and('company'=ANY(a.kinds)) company_complete
  FROM allowed a WHERE EXISTS(SELECT 1 FROM scoped s WHERE s.company_id=a.company_id) GROUP BY a.company_id
 )
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',c.id,'name',c.name,'companyComplete',t.company_complete,
 'canManage',t.company_complete AND project_budget_live.master_finance_access(c.id),'reportKinds',
 (SELECT to_jsonb(array_agg(DISTINCT k ORDER BY k)) FROM scoped s CROSS JOIN LATERAL unnest(s.kinds) k WHERE s.company_id=t.company_id)) ORDER BY c.name),'[]'),
 (SELECT coalesce(jsonb_agg(jsonb_build_object('companyId',s.company_id,'id',s.shared_department_id::text,'name',d.name,'reportKinds',to_jsonb(s.kinds)) ORDER BY s.company_id,d.name),'[]')
 FROM scoped s JOIN budget_v2.departments d ON d.id=s.shared_department_id)
 INTO companies,depts FROM totals t JOIN pras_private.companies c ON c.id=t.company_id;

 -- For counterparty, conceal ID/ref if the other company's full report is not authorized.
 WITH allowed_companies AS MATERIALIZED (
  SELECT (c->>'id')::uuid id,(c->>'companyComplete')::boolean full_scope FROM jsonb_array_elements(companies) c
 ), allowed_departments AS MATERIALIZED (
  SELECT (d->>'companyId')::uuid company_id,(d->>'id')::bigint department_id FROM jsonb_array_elements(depts) d
  WHERE d->'reportKinds' ? 'department'
 )
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',e.id,'companyId',e.company_id,'departmentId',e.department_id::text,'month',e.month,'lane',e.lane,
 'category',e.category,'sourceRef',e.source_ref,'cents',e.amount_sar*100,'direction',e.direction,
 'internal',e.counterparty_company_id IS NOT NULL,'counterpartyCompanyId',CASE WHEN other.full_scope THEN e.counterparty_company_id END,
 'internalReference',CASE WHEN other.full_scope THEN e.internal_reference END,'version',e.version)
 ORDER BY e.month,e.id),'[]') INTO extras
 FROM project_budget_live.master_nonproject_amounts e
 JOIN allowed_companies owner ON owner.id=e.company_id
 LEFT JOIN allowed_companies other ON other.id=e.counterparty_company_id
 WHERE e.month>=make_date(p_year,1,1) AND e.month<make_date(p_year+1,1,1)
 AND (owner.full_scope OR EXISTS(SELECT 1 FROM allowed_departments d WHERE d.company_id=e.company_id AND d.department_id=e.department_id));

 RETURN jsonb_build_object('companies',companies,'departments',depts,'extras',extras);
END $$;
REVOKE ALL ON FUNCTION project_budget_live.master_relational_org(int) FROM PUBLIC,anon,authenticated;
CREATE FUNCTION project_budget_live.master_relational_scope(p_kind text,p_selection text,p_company uuid,p_department bigint,p_approved_only boolean,p_org jsonb)
RETURNS TABLE(budget_id uuid,version int,company_id uuid,department_ids bigint[],ref_key text,canonical_contract numeric,belongs boolean)
LANGUAGE sql STABLE SET search_path='' AS $$
 WITH allowed_company AS MATERIALIZED (
  SELECT (c->>'id')::uuid id,(c->>'companyComplete')::boolean complete FROM jsonb_array_elements(p_org->'companies') c
  WHERE CASE p_kind WHEN 'company' THEN c->>'id'=p_selection AND c->'reportKinds'?'company'
    WHEN 'department' THEN c->>'id'=p_company::text WHEN 'group' THEN(c->>'companyComplete')::boolean ELSE c->'reportKinds'?'project' END
 ), department_authority AS MATERIALIZED (
  SELECT (d->>'companyId')::uuid company_id,(d->>'id')::bigint department_id,d->'reportKinds' kinds FROM jsonb_array_elements(p_org->'departments') d
 ), candidates AS MATERIALIZED (
  SELECT b.id,b.version,b.workflow_company_id,b.department_ids,b.reference_project_id,b.reference_customer_id,b.reference_order_id,b.source_order_id
  FROM project_budget_live.budgets b JOIN allowed_company c ON c.id=b.workflow_company_id
  WHERE b.stage<>'archived' AND(NOT p_approved_only OR b.stage='approved')
 ), scopes AS MATERIALIZED (
  SELECT DISTINCT workflow_company_id,department_ids FROM candidates
 ), rights AS MATERIALIZED (
  SELECT s.*,project_budget_live.report_kinds(s.workflow_company_id,s.department_ids) kinds FROM scopes s
 ), meta AS MATERIALIZED (
  SELECT b.id,b.version,b.workflow_company_id,b.department_ids,
   CASE WHEN coalesce(b.reference_order_id,b.source_order_id) IS NOT NULL THEN 'order:'||coalesce(b.reference_order_id,b.source_order_id)::text
    WHEN coalesce(b.reference_project_id,o.project_id) IS NOT NULL AND coalesce(b.reference_customer_id,o.customer_id,proj.customer_id) IS NOT NULL THEN 'preliminary:'||coalesce(b.reference_project_id,o.project_id)::text||'/'||coalesce(b.reference_customer_id,o.customer_id,proj.customer_id)::text
    ELSE 'budget:'||b.id::text END ref_key,
   CASE WHEN o.contract_value>0 AND EXISTS(SELECT FROM workspace_org_private.company_departments owner
     LEFT JOIN department_authority d ON d.company_id=owner.company_id AND d.department_id=owner.shared_department_id
     WHERE owner.company_id=b.workflow_company_id AND owner.shared_department_id=coalesce(o.primary_department_id,proj.department_id)
       AND(d.kinds?'company' OR owner.shared_department_id=ANY(b.department_ids)))
    THEN round(o.contract_value*100) END canonical_contract,
   CASE WHEN p_kind='department' THEN p_department=ANY(b.department_ids) ELSE true END belongs
  FROM candidates b JOIN rights r USING(workflow_company_id,department_ids)
  LEFT JOIN budget_v2.orders o ON o.id=coalesce(b.reference_order_id,b.source_order_id)
  LEFT JOIN budget_v2.projects proj ON proj.id=coalesce(b.reference_project_id,o.project_id)
  WHERE (CASE WHEN p_kind='group' THEN 'company' ELSE p_kind END)=ANY(r.kinds)
   AND(p_kind<>'project' OR CASE WHEN coalesce(b.reference_project_id,o.project_id) IS NULL THEN 'budget:'||b.id::text ELSE 'project:'||coalesce(b.reference_project_id,o.project_id)::text END=p_selection)
   AND(p_kind<>'department' OR EXISTS(SELECT FROM department_authority d WHERE d.company_id=p_company AND d.department_id=p_department AND d.kinds?'department'))
 ), refs AS (SELECT DISTINCT ref_key FROM meta WHERE belongs)
 SELECT m.id,m.version,m.workflow_company_id,m.department_ids,m.ref_key,m.canonical_contract,m.belongs
 FROM meta m WHERE p_kind<>'department' OR m.ref_key IN(SELECT ref_key FROM refs)
$$;
REVOKE ALL ON FUNCTION project_budget_live.master_relational_scope(text,text,uuid,bigint,boolean,jsonb) FROM PUBLIC,anon,authenticated;

CREATE FUNCTION project_budget_live.master_relational_report(p_year int,p_month int,p_kind text,p_selection text,p_company uuid,p_department bigint,p_approved_only boolean,p_asof date)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path='' AS $$
DECLARE org jsonb; complete boolean; dept text; company_ids jsonb; period_extras jsonb; internal jsonb; p_from date;p_to date; result jsonb; stale boolean; warnings text[]:=ARRAY[]::text[];
BEGIN
 IF p_kind IS NULL OR p_kind NOT IN('project','department','company','group') OR p_month IS NULL OR p_month NOT BETWEEN 0 AND 12 OR p_approved_only IS NULL OR p_asof IS NULL THEN RAISE EXCEPTION 'Invalid report arguments';END IF;
 org:=project_budget_live.master_relational_org(p_year);
 p_from:=make_date(p_year,CASE WHEN p_month=0 THEN 1 ELSE p_month END,1);
 p_to:=CASE WHEN p_month=0 THEN make_date(p_year,12,31) ELSE(p_from+interval '1 month -1 day')::date END;
 IF p_kind='department' THEN
  SELECT lower(btrim(d->>'name')) INTO dept FROM jsonb_array_elements(org->'departments') d WHERE d->>'companyId'=p_company::text AND d->>'id'=p_department::text AND d->'reportKinds'?'department';
  IF dept IS NULL OR p_selection IS DISTINCT FROM(p_company::text||'/'||p_department::text) THEN RAISE EXCEPTION 'Department report permission required' USING ERRCODE='42501';END IF;
  SELECT (c->>'companyComplete')::boolean INTO complete FROM jsonb_array_elements(org->'companies') c WHERE c->>'id'=p_company::text;
  company_ids:=jsonb_build_array(p_company);
 ELSIF p_kind='company' THEN
  SELECT (c->>'companyComplete')::boolean INTO complete FROM jsonb_array_elements(org->'companies') c WHERE c->>'id'=p_selection AND c->'reportKinds'?'company';
  IF complete IS NULL THEN RAISE EXCEPTION 'Company report permission required' USING ERRCODE='42501';END IF;
  company_ids:=jsonb_build_array(p_selection);
 ELSIF p_kind='group' THEN
  SELECT coalesce(jsonb_agg(c->>'id'),'[]') INTO company_ids FROM jsonb_array_elements(org->'companies') c WHERE(c->>'companyComplete')::boolean;
  IF p_selection<>'group' OR jsonb_array_length(company_ids)=0 THEN RAISE EXCEPTION 'Complete company scope required' USING ERRCODE='42501';END IF;
 ELSE company_ids:='[]';END IF;
 SELECT coalesce(jsonb_agg(e),'[]') INTO period_extras FROM jsonb_array_elements(org->'extras') e WHERE p_kind<>'project' AND company_ids?(e->>'companyId')
 AND (e->>'month')::date BETWEEN p_from AND p_to AND CASE p_kind WHEN 'department' THEN e->>'departmentId'=p_department::text WHEN 'company' THEN complete ELSE true END;
 internal:=CASE WHEN p_kind='group' THEN project_budget_live.master_match_internal(period_extras) ELSE '{"matched":{"plan":0,"actual":0},"matchedIds":[],"unresolved":[]}'::jsonb END;
 WITH scope AS MATERIALIZED (
  SELECT * FROM project_budget_live.master_relational_scope(p_kind,p_selection,p_company,p_department,p_approved_only,org)
 ), catalog AS MATERIALIZED (
  SELECT company_id,project_budget_live.report_catalog_keys(company_id) keys FROM(SELECT DISTINCT company_id FROM scope) c
 ), facts AS MATERIALIZED (
  SELECT s.*,f.currency,f.header_cents,f.actual_present,f.actual_finance_doc,
   (f.budget_id IS NULL OR state.budget_id IS NULL OR state.version<>s.version OR state.catalog_keys IS DISTINCT FROM project_budget_live.report_filter_used_keys(cat.keys,state.catalog_keys)) stale
  FROM scope s JOIN catalog cat USING(company_id)
  LEFT JOIN project_budget_live.report_projection_state state USING(budget_id)
  LEFT JOIN project_budget_live.report_budget_fact f USING(budget_id)
 ), bucket AS MATERIALIZED (SELECT * FROM facts WHERE belongs),
 headers AS MATERIALIZED (
  SELECT ref_key,count(*) n,count(DISTINCT canonical_contract) canonical_n,min(canonical_contract) contract,min(header_cents) header
  FROM facts GROUP BY ref_key
 ), billing_sources AS MATERIALIZED (
  SELECT f.budget_id,f.ref_key,b.lane,b.signature,b.explicit_allocation FROM facts f JOIN project_budget_live.report_billing_source b USING(budget_id)
 ), lane_groups AS (
  SELECT s.ref_key,s.lane,h.n,count(DISTINCT s.signature)>1 OR(s.ref_key LIKE 'preliminary:%' AND h.n>1 AND count(*)>1) conflict
  FROM billing_sources s JOIN headers h USING(ref_key) GROUP BY s.ref_key,s.lane,h.n
 ), selected AS (
  SELECT DISTINCT ON(s.ref_key,s.lane) s.*,g.n FROM billing_sources s JOIN lane_groups g USING(ref_key,lane) WHERE NOT g.conflict ORDER BY s.ref_key,s.lane,s.budget_id
 ), revenue_groups AS (
  SELECT CASE WHEN p_kind='department' AND(NOT coalesce(complete,false) OR(n>1 AND NOT explicit_allocation)) THEN false ELSE true END accepted,s.* FROM selected s
 ), billing AS (
  SELECT e.metric,sum(e.cents) cents FROM revenue_groups r JOIN project_budget_live.report_billing_period e USING(budget_id,lane)
  WHERE accepted AND e.department_key=CASE WHEN p_kind='department' THEN project_budget_live.report_norm(dept) ELSE '' END
   AND(e.month BETWEEN p_from AND p_to OR e.month='infinity'::date AND e.metric='unscheduled') GROUP BY e.metric
 ), revenue AS (
  SELECT jsonb_build_object('financial',(SELECT jsonb_object_agg(k,coalesce(b.cents,0)) FROM unnest(ARRAY['invoicePlan','invoiceActual','advancePlan','advanceActual','expect','received','unscheduled']) k LEFT JOIN billing b ON b.metric=k),
   'contractKnown',coalesce((SELECT sum(CASE WHEN canonical_n=1 THEN contract WHEN canonical_n=0 AND n=1 THEN header ELSE 0 END) FROM headers),0),
   'headerUnknown',coalesce((SELECT jsonb_agg(ref_key ORDER BY ref_key) FROM headers WHERE canonical_n<>1 AND NOT(canonical_n=0 AND n=1 AND header IS NOT NULL)),'[]'),
   'unallocated',coalesce((SELECT jsonb_agg(jsonb_build_object('key',ref_key,'lane',lane,'reason','Overlapping or different billing records for the same reference') ORDER BY ref_key,lane) FROM lane_groups WHERE conflict),'[]')
    ||coalesce((SELECT jsonb_agg(jsonb_build_object('key',ref_key,'lane',lane,'reason','Department billing allocation not confirmed') ORDER BY ref_key,lane) FROM revenue_groups WHERE NOT accepted),'[]')) v
 ), weights AS MATERIALIZED (
  SELECT w.* FROM project_budget_live.report_finance_weights w JOIN bucket b USING(budget_id)
  WHERE p_kind='department' OR w.lane='actual' AND b.actual_finance_doc IS NOT NULL
 ), bases AS (
  SELECT budget_id,lane,coalesce(sum(cents) FILTER(WHERE category<>'administrative'),0) base,coalesce(sum(cents),0) all_cost FROM weights GROUP BY budget_id,lane
 ), charges AS MATERIALIZED (
  SELECT b.budget_id,b.lane,b.all_cost,f.start_date,f.cost FROM bases b JOIN bucket r USING(budget_id)
   CROSS JOIN LATERAL project_budget_live.report_financing_schedule(r.actual_finance_doc,'actual',b.base,p_asof) f
  WHERE b.lane='actual' AND r.actual_finance_doc IS NOT NULL AND b.all_cost<>0 AND f.cost<>0 AND f.start_date BETWEEN p_from AND p_to
  UNION ALL SELECT f.budget_id,'plan',b.all_cost,f.start_date,f.cost FROM project_budget_live.report_plan_finance_charges f JOIN bucket r USING(budget_id)
   LEFT JOIN bases b ON b.budget_id=f.budget_id AND b.lane='plan'
   WHERE f.start_date BETWEEN p_from AND p_to
 ), allocated AS (
  SELECT c.budget_id,c.lane,w.department,w.position,c.start_date,
   project_budget_live.report_js_round(c.cost::double precision*sum(w.cents) OVER(PARTITION BY c.budget_id,c.lane,c.start_date ORDER BY w.position ROWS UNBOUNDED PRECEDING)::double precision/nullif(c.all_cost,0)::double precision) v
  FROM charges c JOIN weights w USING(budget_id,lane) WHERE p_kind='department'
 ), derived AS (
  SELECT budget_id,lane,department,start_date,v-lag(v,1,0::numeric) OVER(PARTITION BY budget_id,lane,start_date ORDER BY position) amount FROM allocated
 ), raw_lines AS (
  SELECT l.budget_id,l.lane,l.category,l.department,l.cents amount FROM project_budget_live.report_static_monthly l JOIN bucket b USING(budget_id) WHERE l.month BETWEEN p_from AND p_to
  UNION ALL SELECT budget_id,lane,'finance','',cost FROM charges WHERE p_kind<>'department'
  UNION ALL SELECT budget_id,lane,'finance',department,amount FROM derived WHERE amount<>0
 ), lines AS (
  SELECT l.*,
   CASE WHEN p_kind='department' THEN coalesce((SELECT CASE WHEN count(*)=1 THEN max(d->>'id') END FROM jsonb_array_elements(org->'departments') d WHERE d->>'companyId'=b.company_id::text AND lower(btrim(d->>'name'))=lower(btrim(l.department)) AND(d->>'id')::bigint=ANY(b.department_ids)),
    CASE WHEN nullif(btrim(l.department),'') IS NULL AND cardinality(b.department_ids)=1 THEN b.department_ids[1]::text END) END department_id
  FROM raw_lines l JOIN bucket b USING(budget_id)
 ), categories AS (
  SELECT category,coalesce(sum(amount) FILTER(WHERE lane='plan'),0) plan,coalesce(sum(amount) FILTER(WHERE lane='actual'),0) actual FROM lines
  WHERE amount<>0 AND(p_kind<>'department' OR department_id=p_department::text) GROUP BY category
 ), costs AS (
  SELECT coalesce(jsonb_object_agg(category,jsonb_build_object('plan',plan,'actual',actual)) FILTER(WHERE category NOT IN('admin','finance','reserve')),'{}') costs,
   coalesce(jsonb_object_agg(category,jsonb_build_object('plan',plan,'actual',actual)) FILTER(WHERE category IN('admin','finance','reserve')),'{}') computed,
   coalesce(sum(plan) FILTER(WHERE category NOT IN('admin','finance','reserve')),0) project_plan,coalesce(sum(actual) FILTER(WHERE category NOT IN('admin','finance','reserve')),0) project_actual,
   coalesce(sum(plan) FILTER(WHERE category IN('admin','finance','reserve')),0) allocation_plan,coalesce(sum(actual) FILTER(WHERE category IN('admin','finance','reserve')),0) allocation_actual FROM categories
 ), extra AS (
  SELECT e,(e->>'cents')::numeric cents FROM jsonb_array_elements(period_extras) e WHERE NOT(internal->'matchedIds'?(e->>'id'))
 ), extra_cats AS (
  SELECT CASE WHEN nullif(e->>'departmentId','') IS NULL THEN 'common:' ELSE 'department:' END||(e->>'category') category,coalesce(sum(cents) FILTER(WHERE e->>'lane'='plan'),0) plan,coalesce(sum(cents) FILTER(WHERE e->>'lane'='actual'),0) actual FROM extra WHERE e->>'direction'='cost' GROUP BY 1
 ), ex AS (
  SELECT coalesce(jsonb_object_agg(category,jsonb_build_object('plan',plan,'actual',actual)),'{}') extras,coalesce(sum(plan),0) overhead_plan,coalesce(sum(actual),0) overhead_actual FROM extra_cats
 ), income AS (
  SELECT coalesce(sum(cents) FILTER(WHERE e->>'lane'='plan'),0) plan,coalesce(sum(cents) FILTER(WHERE e->>'lane'='actual'),0) actual FROM extra WHERE e->>'direction'='income'
 ), total AS (
  SELECT c.*,ex.*,income.plan income_plan,income.actual income_actual,revenue.v revenue_json,
   project_plan+CASE WHEN p_kind='project' THEN allocation_plan ELSE overhead_plan END total_plan,
   project_actual+CASE WHEN p_kind='project' THEN allocation_actual ELSE overhead_actual END total_actual,
   (revenue.v->'financial'->>'invoicePlan')::numeric+income.plan sales_plan,(revenue.v->'financial'->>'invoiceActual')::numeric+income.actual sales_actual
  FROM costs c CROSS JOIN ex CROSS JOIN income CROSS JOIN revenue
 )
 SELECT jsonb_build_object('records',(SELECT count(*) FROM bucket),'actualCount',(SELECT count(*) FROM bucket WHERE actual_present),
 'costs',costs,'computed',computed,'extras',total.extras,'project',jsonb_build_object('plan',project_plan,'actual',project_actual),'allocations',jsonb_build_object('plan',allocation_plan,'actual',allocation_actual),
 'overhead',jsonb_build_object('plan',overhead_plan,'actual',overhead_actual),'extraIncome',jsonb_build_object('plan',income_plan,'actual',income_actual),'total',jsonb_build_object('plan',total_plan,'actual',total_actual),'sales',jsonb_build_object('plan',sales_plan,'actual',sales_actual),'profit',jsonb_build_object('plan',sales_plan-total_plan,'actual',sales_actual-total_actual),
 'internal',internal,'revenue',revenue_json,'unassigned',(SELECT jsonb_build_object('plan',coalesce(sum(amount) FILTER(WHERE lane='plan'),0),'actual',coalesce(sum(amount) FILTER(WHERE lane='actual'),0)) FROM lines WHERE p_kind='department' AND department_id IS NULL),
 'invalidCurrency',(SELECT count(*) FROM bucket WHERE currency NOT IN('','SAR'))),
 coalesce((SELECT bool_or(f.stale) FROM facts f),false) INTO result,stale FROM total;
 IF stale THEN RAISE EXCEPTION 'Budget projection is stale or incomplete' USING ERRCODE='40001';END IF;
 IF (result->>'invalidCurrency')::int>0 THEN RAISE EXCEPTION 'A project budget has an unavailable SAR conversion.';END IF;
 IF p_kind='project' AND NOT p_approved_only AND (result->>'records')::int=0 THEN RAISE EXCEPTION 'Project report permission required' USING ERRCODE='42501';END IF;
 IF (result->'unassigned'->>'plan')::numeric<>0 OR(result->'unassigned'->>'actual')::numeric<>0 THEN warnings:=array_append(warnings,'Some old cost lines do not resolve to a canonical department; omitted from this department.');END IF;
 IF p_kind<>'project' THEN
  IF jsonb_array_length(period_extras)=0 THEN warnings:=array_append(warnings,'No non-project expense schedule entered; overhead is unknown, not confirmed zero.');
  ELSIF NOT EXISTS(SELECT FROM jsonb_array_elements(period_extras) e WHERE e->>'lane'='plan') OR NOT EXISTS(SELECT FROM jsonb_array_elements(period_extras) e WHERE e->>'lane'='actual') THEN warnings:=array_append(warnings,'Non-project estimated or actual expense coverage is missing.');END IF;
 END IF;
 IF p_kind='company' AND NOT complete THEN warnings:=array_append(warnings,'Partial company report scope. Common overhead and company-wide totals are unavailable.');END IF;
 IF p_kind='department' AND NOT complete THEN warnings:=array_append(warnings,'Authorized department report only. Company-wide completeness cannot be verified.');END IF;
 IF p_kind='group' THEN
  IF jsonb_array_length(company_ids)<2 THEN warnings:=array_append(warnings,'Only one or no fully report-authorized company is available.');END IF;
  IF jsonb_array_length(internal->'unresolved')>0 THEN warnings:=array_append(warnings,jsonb_array_length(internal->'unresolved')||' internal schedule entries have no matching reciprocal record. They remain included.');END IF;
  warnings:=array_append(warnings,'Only explicitly matched non-project internal items are eliminated; unclassified project intercompany transactions cannot be eliminated.');
 END IF;
 IF jsonb_array_length(result->'revenue'->'unallocated')>0 THEN warnings:=array_append(warnings,jsonb_array_length(result->'revenue'->'unallocated')||' billing schedules cannot be safely consolidated; excluded from known billing.');END IF;
 IF jsonb_array_length(result->'revenue'->'headerUnknown')>0 THEN warnings:=array_append(warnings,jsonb_array_length(result->'revenue'->'headerUnknown')||' contract values are missing, conflicting, or unresolved.');END IF;
 IF (result->>'actualCount')::int=0 AND(result->>'records')::int>0 THEN warnings:=array_append(warnings,'No project actuals entered; zeros are recorded amounts, not evidence that no costs occurred.');END IF;
 RETURN result-'invalidCurrency'||jsonb_build_object('unknown',warnings);
END $$;
REVOKE ALL ON FUNCTION project_budget_live.master_relational_report(int,int,text,text,uuid,bigint,boolean,date) FROM PUBLIC,anon,authenticated;
-- Narrow selection page; only canonical project/owner columns, not budget
-- documents, are scanned for linked projects. Unlinked legacy names are
-- extracted only on that exceptional row.
CREATE INDEX budget_master_project_seek_idx ON project_budget_live.budgets(workflow_company_id,reference_project_id,id) WHERE stage<>'archived';
CREATE FUNCTION project_budget_live.master_relational_options(p_year int,p_kind text,p_approved_only boolean,p_search text DEFAULT '',p_after text DEFAULT NULL,p_expense_after uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path='' AS $$
DECLARE org jsonb; opts jsonb; after_key text; expense_rows jsonb; expense_key uuid; allowed text[];
BEGIN
 IF p_year IS NULL OR p_year NOT BETWEEN 2000 AND 2200 OR p_kind IS NULL OR p_kind NOT IN('project','department','company','group') OR p_approved_only IS NULL OR length(coalesce(p_search,''))>150 THEN RAISE EXCEPTION 'Invalid Master Budget options';END IF;
 org:=project_budget_live.master_relational_org(p_year);
 SELECT ARRAY(SELECT DISTINCT k FROM jsonb_array_elements(org->'companies') c CROSS JOIN LATERAL jsonb_array_elements_text(c->'reportKinds') k WHERE k IN('project','department','company')) INTO allowed;
 IF EXISTS(SELECT FROM jsonb_array_elements(org->'companies') c WHERE(c->>'companyComplete')::boolean) THEN allowed:=allowed||ARRAY['group'];END IF;
 IF NOT p_kind=ANY(allowed) THEN RETURN jsonb_build_object('allowedKinds',to_jsonb(allowed),'options','[]'::jsonb,'after',NULL,'companies',org->'companies','departments',org->'departments','extras','[]'::jsonb,'expenseAfter',NULL);END IF;
 WITH company_scope AS MATERIALIZED (
  SELECT(c->>'id')::uuid id FROM jsonb_array_elements(org->'companies') c WHERE c->'reportKinds'?'project' AND p_kind='project'
 ), scope_keys AS MATERIALIZED (
  SELECT DISTINCT b.workflow_company_id,b.department_ids FROM project_budget_live.budgets b JOIN company_scope c ON c.id=b.workflow_company_id
  WHERE b.stage<>'archived' AND(NOT p_approved_only OR b.stage='approved')
 ), rights AS MATERIALIZED (
  SELECT s.* FROM scope_keys s WHERE 'project'=ANY(project_budget_live.report_kinds(s.workflow_company_id,s.department_ids))
 ), projects AS MATERIALIZED (
  SELECT DISTINCT coalesce(b.reference_project_id,o.project_id) project_id,coalesce(b.reference_customer_id,o.customer_id,proj.customer_id) customer_id
  FROM project_budget_live.budgets b JOIN rights r USING(workflow_company_id,department_ids)
  LEFT JOIN budget_v2.orders o ON o.id=coalesce(b.reference_order_id,b.source_order_id)
  LEFT JOIN budget_v2.projects proj ON proj.id=coalesce(b.reference_project_id,o.project_id)
  WHERE b.stage<>'archived' AND(NOT p_approved_only OR b.stage='approved') AND coalesce(b.reference_project_id,o.project_id) IS NOT NULL
 ), candidates AS (
  SELECT c->>'id' key,c->>'name' label,c->>'id' company_id,NULL::text department_id FROM jsonb_array_elements(org->'companies') c WHERE p_kind='company' AND c->'reportKinds'?'company'
  UNION ALL SELECT(d->>'companyId')||'/'||(d->>'id'),(c->>'name')||' · '||(d->>'name'),d->>'companyId',d->>'id'
   FROM jsonb_array_elements(org->'departments') d JOIN LATERAL jsonb_array_elements(org->'companies') c ON c->>'id'=d->>'companyId' WHERE p_kind='department' AND d->'reportKinds'?'department'
  UNION ALL SELECT 'group','Authorized complete companies',NULL,NULL WHERE p_kind='group'
  UNION ALL SELECT 'project:'||p.project_id::text,coalesce(proj.name,'Unregistered project')||' · '||coalesce(c.name,'No customer'),NULL,NULL
   FROM projects p LEFT JOIN budget_v2.projects proj ON proj.id=p.project_id LEFT JOIN budget_v2.customers c ON c.id=p.customer_id
  UNION ALL SELECT 'budget:'||b.id::text,coalesce(b.document->>'project','Unregistered project')||' · '||coalesce(b.document->>'customer','No customer'),NULL,NULL
   FROM project_budget_live.budgets b JOIN rights r USING(workflow_company_id,department_ids)
   LEFT JOIN budget_v2.orders o ON o.id=coalesce(b.reference_order_id,b.source_order_id)
   WHERE b.stage<>'archived' AND(NOT p_approved_only OR b.stage='approved') AND coalesce(b.reference_project_id,o.project_id) IS NULL
 ), grouped AS (SELECT DISTINCT ON(key) * FROM candidates ORDER BY key,label), page AS MATERIALIZED (
  SELECT * FROM grouped WHERE(p_after IS NULL OR key COLLATE "C">p_after COLLATE "C") AND(coalesce(btrim(p_search),'')='' OR strpos(lower(label),lower(btrim(p_search)))>0 OR strpos(lower(key),lower(btrim(p_search)))>0)
  ORDER BY key COLLATE "C" LIMIT 51
 ), first50 AS(SELECT * FROM page ORDER BY key COLLATE "C" LIMIT 50)
 SELECT coalesce(jsonb_agg(jsonb_build_object('key',key,'label',label,'companyId',company_id,'departmentId',department_id) ORDER BY key COLLATE "C"),'[]'),
 CASE WHEN(SELECT count(*) FROM page)>50 THEN max(key COLLATE "C") END INTO opts,after_key FROM first50;
 WITH page AS MATERIALIZED (
  SELECT e FROM jsonb_array_elements(org->'extras') e WHERE(p_expense_after IS NULL OR(e->>'id')::uuid>p_expense_after)
   AND EXISTS(SELECT FROM jsonb_array_elements(org->'companies') c WHERE c->>'id'=e->>'companyId' AND(c->>'canManage')::boolean)
  ORDER BY(e->>'id')::uuid LIMIT 51
 ), first50 AS(SELECT e FROM page ORDER BY(e->>'id')::uuid LIMIT 50)
 SELECT coalesce(jsonb_agg(e ORDER BY e->>'month',e->>'id'),'[]'),CASE WHEN(SELECT count(*) FROM page)>50 THEN(max(e->>'id'))::uuid END INTO expense_rows,expense_key FROM first50;
 RETURN jsonb_build_object('allowedKinds',to_jsonb(allowed),'options',opts,'after',after_key,'companies',org->'companies','departments',org->'departments','extras',expense_rows,'expenseAfter',expense_key);
END $$;
REVOKE ALL ON FUNCTION project_budget_live.master_relational_options(int,text,boolean,text,text,uuid) FROM PUBLIC,anon,authenticated;

-- One annual scope pass and GROUP BY month for the existing 12-month chart.
-- Undated receipts never enter the month series. Finance allocations are
-- included only for project totals; other levels treat them as memo.
CREATE FUNCTION project_budget_live.master_relational_monthly(p_year int,p_kind text,p_selection text,p_company uuid,p_department bigint,p_approved_only boolean,p_asof date)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path='' AS $$
DECLARE org jsonb; complete boolean; dept text; company_ids jsonb; period_extras jsonb; internal jsonb; p_from date;p_to date; result jsonb; stale boolean; invalid_currency boolean; records_count bigint;
BEGIN
 IF p_kind IS NULL OR p_kind NOT IN('project','department','company','group') OR p_approved_only IS NULL OR p_asof IS NULL THEN RAISE EXCEPTION 'Invalid report arguments';END IF;
 org:=project_budget_live.master_relational_org(p_year);
 p_from:=make_date(p_year,1,1);p_to:=make_date(p_year,12,31);
 IF p_kind='department' THEN
  SELECT lower(btrim(d->>'name')) INTO dept FROM jsonb_array_elements(org->'departments') d WHERE d->>'companyId'=p_company::text AND d->>'id'=p_department::text AND d->'reportKinds'?'department';
  IF dept IS NULL OR p_selection IS DISTINCT FROM(p_company::text||'/'||p_department::text) THEN RAISE EXCEPTION 'Department report permission required' USING ERRCODE='42501';END IF;
  SELECT(c->>'companyComplete')::boolean INTO complete FROM jsonb_array_elements(org->'companies') c WHERE c->>'id'=p_company::text;
  company_ids:=jsonb_build_array(p_company);
 ELSIF p_kind='company' THEN
  SELECT(c->>'companyComplete')::boolean INTO complete FROM jsonb_array_elements(org->'companies') c WHERE c->>'id'=p_selection AND c->'reportKinds'?'company';
  IF complete IS NULL THEN RAISE EXCEPTION 'Company report permission required' USING ERRCODE='42501';END IF;
  company_ids:=jsonb_build_array(p_selection);
 ELSIF p_kind='group' THEN
  SELECT coalesce(jsonb_agg(c->>'id'),'[]') INTO company_ids FROM jsonb_array_elements(org->'companies') c WHERE(c->>'companyComplete')::boolean;
  IF p_selection<>'group' OR jsonb_array_length(company_ids)=0 THEN RAISE EXCEPTION 'Complete company scope required' USING ERRCODE='42501';END IF;
 ELSE company_ids:='[]';END IF;
 SELECT coalesce(jsonb_agg(e),'[]') INTO period_extras FROM jsonb_array_elements(org->'extras') e WHERE p_kind<>'project' AND company_ids?(e->>'companyId') AND CASE p_kind WHEN 'department' THEN e->>'departmentId'=p_department::text WHEN 'company' THEN complete ELSE true END;
 internal:=CASE WHEN p_kind='group' THEN project_budget_live.master_match_internal(period_extras) ELSE '{"matched":{"plan":0,"actual":0},"matchedIds":[],"unresolved":[]}'::jsonb END;
 WITH scope AS MATERIALIZED (
  SELECT * FROM project_budget_live.master_relational_scope(p_kind,p_selection,p_company,p_department,p_approved_only,org)
 ), catalog AS MATERIALIZED (
  SELECT company_id,project_budget_live.report_catalog_keys(company_id) keys FROM(SELECT DISTINCT company_id FROM scope) c
 ), facts AS MATERIALIZED (
  SELECT s.*,f.currency,f.actual_finance_doc,
   (f.budget_id IS NULL OR state.budget_id IS NULL OR state.version<>s.version OR state.catalog_keys IS DISTINCT FROM project_budget_live.report_filter_used_keys(cat.keys,state.catalog_keys)) stale
  FROM scope s JOIN catalog cat USING(company_id) LEFT JOIN project_budget_live.report_projection_state state USING(budget_id) LEFT JOIN project_budget_live.report_budget_fact f USING(budget_id)
 ), bucket AS MATERIALIZED(SELECT * FROM facts WHERE belongs),
 headers AS(SELECT ref_key,count(*) n FROM facts GROUP BY ref_key),
 sources AS MATERIALIZED(SELECT f.budget_id,f.ref_key,b.lane,b.signature,b.explicit_allocation FROM facts f JOIN project_budget_live.report_billing_source b USING(budget_id)),
 lane_groups AS(
  SELECT s.ref_key,s.lane,h.n,count(DISTINCT s.signature)>1 OR(s.ref_key LIKE 'preliminary:%' AND h.n>1 AND count(*)>1) conflict
  FROM sources s JOIN headers h USING(ref_key) GROUP BY s.ref_key,s.lane,h.n
 ), selected AS(
  SELECT DISTINCT ON(s.ref_key,s.lane) s.*,g.n FROM sources s JOIN lane_groups g USING(ref_key,lane) WHERE NOT g.conflict ORDER BY s.ref_key,s.lane,s.budget_id
 ), billing AS(
  SELECT e.month,coalesce(sum(e.cents) FILTER(WHERE metric='invoicePlan'),0) invoice_plan,coalesce(sum(e.cents) FILTER(WHERE metric='invoiceActual'),0) invoice_actual,
   coalesce(sum(e.cents) FILTER(WHERE metric='expect'),0) expect,coalesce(sum(e.cents) FILTER(WHERE metric='received'),0) received
  FROM selected r JOIN project_budget_live.report_billing_period e USING(budget_id,lane)
  WHERE(p_kind<>'department' OR coalesce(complete,false) AND(r.n=1 OR r.explicit_allocation))
   AND e.department_key=CASE WHEN p_kind='department' THEN project_budget_live.report_norm(dept) ELSE '' END
   AND e.month BETWEEN p_from AND p_to GROUP BY e.month
 ), direct AS(
  SELECT l.month,l.lane,sum(l.cents) cents FROM project_budget_live.report_static_monthly l JOIN bucket b USING(budget_id)
  WHERE l.month BETWEEN p_from AND p_to AND(p_kind='project' OR l.category NOT IN('admin','finance','reserve'))
   AND(p_kind<>'department' OR coalesce((SELECT CASE WHEN count(*)=1 THEN max(d->>'id') END FROM jsonb_array_elements(org->'departments') d WHERE d->>'companyId'=b.company_id::text AND lower(btrim(d->>'name'))=lower(btrim(l.department)) AND (d->>'id')::bigint=ANY(b.department_ids)),CASE WHEN nullif(btrim(l.department),'') IS NULL AND cardinality(b.department_ids)=1 THEN b.department_ids[1]::text END)=p_department::text)
  GROUP BY l.month,l.lane
 ), base AS(
  SELECT w.budget_id,coalesce(sum(w.cents) FILTER(WHERE w.category<>'administrative'),0) base,coalesce(sum(w.cents),0) all_cost
  FROM project_budget_live.report_finance_weights w JOIN bucket b USING(budget_id) WHERE p_kind='project' AND w.lane='actual' AND b.actual_finance_doc IS NOT NULL GROUP BY w.budget_id
 ), finance AS(
  SELECT date_trunc('month',f.start_date::timestamp)::date AS month,'plan'::text lane,sum(f.cost) cents FROM project_budget_live.report_plan_finance_charges f JOIN bucket b USING(budget_id)
  WHERE p_kind='project' AND f.start_date BETWEEN p_from AND p_to GROUP BY 1
  UNION ALL SELECT date_trunc('month',f.start_date::timestamp)::date,'actual',sum(f.cost) FROM base w JOIN bucket b USING(budget_id)
   CROSS JOIN LATERAL project_budget_live.report_financing_schedule(b.actual_finance_doc,'actual',w.base,p_asof) f WHERE w.all_cost<>0 AND f.start_date BETWEEN p_from AND p_to GROUP BY 1
 ), extra AS(
  SELECT(e->>'month')::date AS month,e->>'lane' lane,e->>'direction' direction,(e->>'cents')::numeric cents,internal->'matchedIds'?(e->>'id') matched
  FROM jsonb_array_elements(period_extras) e
 ), cost_source AS(
  SELECT * FROM direct UNION ALL SELECT * FROM finance UNION ALL SELECT month,lane,cents FROM extra WHERE direction='cost' AND NOT matched
 ), costs AS(
  SELECT month,coalesce(sum(cents) FILTER(WHERE lane='plan'),0) plan,coalesce(sum(cents) FILTER(WHERE lane='actual'),0) actual FROM cost_source GROUP BY month
 ), income AS(
  SELECT month,coalesce(sum(cents) FILTER(WHERE lane='plan'),0) plan,coalesce(sum(cents) FILTER(WHERE lane='actual'),0) actual FROM extra WHERE direction='income' AND NOT matched GROUP BY month
 ), matched AS(
  SELECT month,coalesce(sum(cents) FILTER(WHERE lane='plan'),0) plan,coalesce(sum(cents) FILTER(WHERE lane='actual'),0) actual FROM extra WHERE direction='cost' AND matched GROUP BY month
 )
 SELECT jsonb_agg(jsonb_build_object('month',to_char(m,'YYYY-MM'),'costs',jsonb_build_object('plan',coalesce(c.plan,0),'actual',coalesce(c.actual,0)),
 'billing',jsonb_build_object('plan',coalesce(b.invoice_plan,0)+coalesce(i.plan,0),'actual',coalesce(b.invoice_actual,0)+coalesce(i.actual,0)),
 'collections',jsonb_build_object('plan',coalesce(b.expect,0),'actual',coalesce(b.received,0)),'internal',jsonb_build_object('plan',coalesce(t.plan,0),'actual',coalesce(t.actual,0))) ORDER BY m),
 coalesce((SELECT bool_or(f.stale) FROM facts f),false),coalesce((SELECT bool_or(currency NOT IN('','SAR')) FROM bucket),false),(SELECT count(*) FROM bucket)
 INTO result,stale,invalid_currency,records_count
 FROM generate_series(p_from::timestamp,p_to::timestamp,interval '1 month') m
 LEFT JOIN costs c ON c.month=m::date LEFT JOIN billing b ON b.month=m::date LEFT JOIN income i ON i.month=m::date LEFT JOIN matched t ON t.month=m::date;
 IF stale THEN RAISE EXCEPTION 'Budget projection is stale or incomplete' USING ERRCODE='40001';END IF;
 IF invalid_currency THEN RAISE EXCEPTION 'A project budget has an unavailable SAR conversion.';END IF;
 IF p_kind='project' AND NOT p_approved_only AND records_count=0 THEN RAISE EXCEPTION 'Project report permission required' USING ERRCODE='42501';END IF;
 RETURN result;
END $$;
REVOKE ALL ON FUNCTION project_budget_live.master_relational_monthly(int,text,text,uuid,bigint,boolean,date) FROM PUBLIC,anon,authenticated;

-- Repair covers missing narrow facts as well as stale category order.
CREATE OR REPLACE FUNCTION project_budget_live.report_projection_trigger() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF TG_OP='UPDATE' AND NEW.document IS NOT DISTINCT FROM OLD.document AND NEW.workflow_company_id IS NOT DISTINCT FROM OLD.workflow_company_id
 AND EXISTS(SELECT FROM project_budget_live.report_budget_fact f WHERE f.budget_id=NEW.id)
 AND EXISTS(SELECT FROM project_budget_live.report_projection_state s WHERE s.budget_id=NEW.id AND s.catalog_keys=project_budget_live.report_filter_used_keys(project_budget_live.report_catalog_keys(NEW.workflow_company_id),s.catalog_keys)) THEN
  UPDATE project_budget_live.report_projection_state SET version=NEW.version WHERE budget_id=NEW.id;
 ELSE
  PERFORM project_budget_live.refresh_report_projection(NEW.id,NEW.version,NEW.workflow_company_id,NEW.document);
 END IF;
 RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION public.project_budget_reproject_changed_categories(p_company uuid,p_after uuid DEFAULT NULL,p_limit int DEFAULT 25)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE keys text[]; current_row record; repaired int:=0; last_id uuid; more boolean;
BEGIN
 PERFORM budget_v2.require_operations_identity();
 PERFORM project_budget_live.workflow_actor_session();
 IF auth.jwt()->>'aal' IS DISTINCT FROM 'aal2' OR p_company IS NULL OR NOT project_budget_live.can_manage_cost_categories(p_company) THEN
  RAISE EXCEPTION 'Verified Budget Finance permissions required' USING ERRCODE='42501';
 END IF;
 IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 50 THEN RAISE EXCEPTION 'Projection repair batch must contain 1 to 50 budgets' USING ERRCODE='22023';END IF;
 keys:=project_budget_live.report_catalog_keys(p_company);
 FOR current_row IN
  SELECT b.id,b.version,b.workflow_company_id,b.document
  FROM project_budget_live.budgets b LEFT JOIN project_budget_live.report_projection_state s ON s.budget_id=b.id LEFT JOIN project_budget_live.report_budget_fact f ON f.budget_id=b.id
  WHERE b.workflow_company_id=p_company AND b.stage<>'archived' AND(p_after IS NULL OR b.id>p_after)
   AND(f.budget_id IS NULL OR s.budget_id IS NULL OR s.version<>b.version OR s.catalog_keys IS DISTINCT FROM project_budget_live.report_filter_used_keys(keys,s.catalog_keys))
  ORDER BY b.id LIMIT p_limit FOR UPDATE OF b
 LOOP
  PERFORM project_budget_live.refresh_report_projection(current_row.id,current_row.version,current_row.workflow_company_id,current_row.document);
  repaired:=repaired+1;last_id:=current_row.id;
 END LOOP;
 SELECT EXISTS(SELECT FROM project_budget_live.budgets b LEFT JOIN project_budget_live.report_projection_state s ON s.budget_id=b.id LEFT JOIN project_budget_live.report_budget_fact f ON f.budget_id=b.id
  WHERE b.workflow_company_id=p_company AND b.stage<>'archived' AND(last_id IS NOT NULL AND b.id>last_id)
  AND(f.budget_id IS NULL OR s.budget_id IS NULL OR s.version<>b.version OR s.catalog_keys IS DISTINCT FROM project_budget_live.report_filter_used_keys(keys,s.catalog_keys))) INTO more;
 RETURN jsonb_build_object('repaired',repaired,'after',CASE WHEN more THEN last_id END,'hasMore',more);
END $$;
