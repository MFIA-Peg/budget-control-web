-- Single candidate migration derived from selected proof primitives, excluding redundant proof tables and RPCs. Not approved for production.
-- Financial projection primitives for the existing Budget formulas.
-- Not a replacement for reports until the shared-order billing deduplication,
-- department allocation, and intercompany consolidated parity are verified.
-- Existing frontend uses JavaScript binary64 math + Math.round. Preserve
-- that operation order for parity (including half-cent edge cases) rather
-- than silently introducing a new rounding policy.
CREATE FUNCTION project_budget_live.report_js_round(v double precision) RETURNS numeric
LANGUAGE sql IMMUTABLE SET search_path='' AS $$
 SELECT (floor(v)+CASE WHEN v-floor(v)>=0.5 THEN 1 ELSE 0 END)::numeric
$$;
CREATE FUNCTION project_budget_live.report_js_money(v double precision) RETURNS numeric
LANGUAGE sql IMMUTABLE SET search_path='' AS $$
 SELECT project_budget_live.report_js_round((v+2.220446049250313e-16::double precision)*100)
$$;
REVOKE ALL ON FUNCTION project_budget_live.report_js_round(double precision),project_budget_live.report_js_money(double precision) FROM PUBLIC,anon,authenticated;
CREATE FUNCTION project_budget_live.report_due_date(r jsonb) RETURNS date
LANGUAGE sql IMMUTABLE SET search_path='' AS $$
 SELECT CASE r->>'kind'
 WHEN 'Advance expected' THEN coalesce(project_budget_live.dt(nullif(r->>'due','')),project_budget_live.dt(nullif(r->>'date','')))
 WHEN 'Retention release' THEN project_budget_live.dt(nullif(r->>'due',''))
 ELSE CASE r->>'basis'
  WHEN 'After invoice' THEN coalesce(project_budget_live.dt(nullif(r->>'due','')),project_budget_live.dt(nullif(r->>'date',''))+project_budget_live.num(r->>'creditDays')::int)
  WHEN 'After milestone' THEN coalesce(project_budget_live.dt(nullif(r->>'due','')),project_budget_live.dt(nullif(r->>'milestone',''))+project_budget_live.num(r->>'creditDays')::int)
  ELSE project_budget_live.dt(nullif(r->>'due','')) END
 END
$$;
CREATE FUNCTION project_budget_live.report_hold_cents(r jsonb) RETURNS numeric
LANGUAGE sql IMMUTABLE SET search_path='' AS $$
 SELECT CASE WHEN r?'retentionAmount' AND r->>'retentionAmount' IS DISTINCT FROM ''
  THEN project_budget_live.report_js_money(project_budget_live.num(r->>'retentionAmount')::double precision)
  ELSE project_budget_live.report_js_round(project_budget_live.report_js_money(project_budget_live.num(r->>'gross')::double precision)::double precision*project_budget_live.num(r->>'hold')::double precision/100) END
$$;
-- No approval or VAT changes: these are the existing ex-VAT report amounts.
-- Keep undated expected receipts as NULL date, never force into a calendar month.
CREATE FUNCTION project_budget_live.report_billing_events(p_document jsonb,p_lane text)
RETURNS TABLE(metric text,event_date date,cents numeric)
LANGUAGE sql IMMUTABLE SET search_path='' AS $$
 WITH rows AS (
 SELECT r.value r,project_budget_live.report_js_money(project_budget_live.num(r.value->>'gross')::double precision) gross,
   project_budget_live.report_hold_cents(r.value) held
 FROM jsonb_array_elements(coalesce(p_document->'data'->p_lane->'billing','[]')) r
 ), legacy AS (SELECT EXISTS(SELECT FROM rows WHERE r->>'kind'='Retention release') has_release)
 SELECT 'invoicePlan',project_budget_live.dt(nullif(r->>'date','')),gross FROM rows WHERE p_lane='plan' AND r->>'kind'='Invoice'
 UNION ALL SELECT 'expect',project_budget_live.report_due_date(r),greatest(0,gross-held-project_budget_live.report_js_money(project_budget_live.num(r->>'advance')::double precision))
  FROM rows WHERE p_lane='plan' AND r->>'kind'='Invoice'
 UNION ALL SELECT 'expect',project_budget_live.dt(nullif(r->>'retentionDue','')),held FROM rows,legacy
  WHERE p_lane='plan' AND r->>'kind'='Invoice' AND NOT legacy.has_release AND held<>0
 UNION ALL SELECT 'advancePlan',coalesce(project_budget_live.dt(nullif(r->>'date','')),project_budget_live.report_due_date(r)),gross
  FROM rows WHERE p_lane='plan' AND r->>'kind'='Advance expected'
 UNION ALL SELECT 'expect',project_budget_live.report_due_date(r),gross FROM rows WHERE p_lane='plan' AND r->>'kind' IN ('Advance expected','Retention release')
 UNION ALL SELECT CASE r->>'kind'
  WHEN 'Issued invoice' THEN 'invoiceActual' WHEN 'Issued advance invoice' THEN 'advanceActual' ELSE 'received' END,
  project_budget_live.dt(nullif(r->>'date','')),gross
  FROM rows WHERE p_lane='actual' AND r->>'kind' IN ('Issued invoice','Issued advance invoice','Actual receipt','Advance received','Retention collected')
$$;
REVOKE ALL ON FUNCTION project_budget_live.report_due_date(jsonb),project_budget_live.report_hold_cents(jsonb),project_budget_live.report_billing_events(jsonb,text) FROM PUBLIC,anon,authenticated;

CREATE FUNCTION project_budget_live.report_financing_schedule(p_document jsonb,p_lane text,p_base_cents numeric,p_asof date,p_collection_lane text DEFAULT NULL)
RETURNS TABLE(start_date date,opening numeric,collected numeric,cost numeric,closing numeric)
LANGUAGE plpgsql IMMUTABLE SET search_path='' AS $$
DECLARE a date:=project_budget_live.dt(p_document->>'projectStart');b date:=project_budget_live.dt(p_document->>'projectEnd');
 finish date; latest date; months int; elapsed int; j int; balance numeric; rate numeric; principal numeric;
 admin_direct numeric; admin_rate numeric; date_prev date; collection_lane text:=coalesce(p_collection_lane,p_lane);
 dates date[]; amounts numeric[]; cursor_i int:=1; count_dates int;
BEGIN
 IF p_lane NOT IN ('plan','actual') OR collection_lane NOT IN ('plan','actual') OR p_asof IS NULL OR NOT isfinite(p_asof) OR a IS NULL OR b IS NULL OR b<a THEN RETURN; END IF;
 IF p_lane='actual' THEN b:=p_asof;IF b<a THEN RETURN;END IF;
 ELSE
  SELECT max(e.event_date) INTO latest FROM project_budget_live.report_billing_events(p_document,'plan') e WHERE e.metric='expect' AND e.cents>0;
  b:=greatest(b,project_budget_live.dt(p_document->>'projectFinalPayment'),latest);
 END IF;
 finish:=b+1;
 elapsed:=(extract(year FROM finish)::int-extract(year FROM a)::int)*12+extract(month FROM finish)::int-extract(month FROM a)::int;
 IF (a+make_interval(months=>elapsed))::date>finish THEN elapsed:=elapsed-1;END IF;
 months:=greatest(1,elapsed+CASE WHEN (a+make_interval(months=>elapsed))::date<finish THEN 1 ELSE 0 END);
 IF months>1200 THEN RETURN;END IF;
 admin_rate:=project_budget_live.num(p_document->'rates'->p_lane->>'admin');
 rate:=project_budget_live.num(CASE WHEN p_lane='actual' THEN coalesce(nullif(p_document->'rates'->'actual'->>'finance',''),p_document->'rates'->'plan'->>'finance') ELSE p_document->'rates'->'plan'->>'finance' END);
 SELECT coalesce(sum(project_budget_live.amount('administrative',r.value)*100),0) INTO admin_direct FROM jsonb_array_elements(coalesce(p_document->'data'->p_lane->'administrative','[]')) r;
 principal:=greatest(0,p_base_cents+admin_direct+project_budget_live.report_js_money(p_base_cents::double precision/100*admin_rate::double precision/100));balance:=principal;
 SELECT array_agg(q.event_date ORDER BY q.event_date),array_agg(q.cents ORDER BY q.event_date),count(*) INTO dates,amounts,count_dates FROM (
  SELECT e.event_date,sum(e.cents) cents FROM project_budget_live.report_billing_events(p_document,collection_lane) e
  WHERE e.metric=CASE WHEN collection_lane='plan' THEN 'expect' ELSE 'received' END
    AND e.event_date IS NOT NULL AND e.cents>0 AND (p_lane<>'actual' OR e.event_date<=p_asof)
  GROUP BY e.event_date) q;
 FOR j IN 0..months-1 LOOP
  start_date:=(a+make_interval(months=>j))::date;collected:=0;
  WHILE cursor_i<=count_dates AND dates[cursor_i]<=start_date LOOP collected:=collected+amounts[cursor_i];cursor_i:=cursor_i+1;END LOOP;
  balance:=greatest(0,balance-collected);opening:=balance;
  cost:=project_budget_live.report_js_money(balance::double precision/100*rate::double precision/100/12);balance:=balance+cost;closing:=balance;
  RETURN NEXT;IF balance=0 THEN EXIT;END IF;
 END LOOP;
END $$;
REVOKE ALL ON FUNCTION project_budget_live.report_financing_schedule(jsonb,text,numeric,date,text) FROM PUBLIC,anon,authenticated;


CREATE FUNCTION project_budget_live.report_workdays(a date,b date,pattern text)
RETURNS integer LANGUAGE sql IMMUTABLE SET search_path='' AS $$
 SELECT CASE WHEN a IS NULL OR b IS NULL OR b<a OR b-a+1>36600 THEN 0
   WHEN pattern NOT IN ('Sun–Thu','Mon–Fri') OR pattern IS NULL THEN b-a+1
   ELSE ((b-a+1)/7)*5+(
    SELECT count(*)::int FROM generate_series(0,(b-a+1)%7-1) n
    WHERE CASE pattern WHEN 'Sun–Thu' THEN extract(dow FROM a+n) NOT IN (5,6)
                   ELSE extract(dow FROM a+n) NOT IN (0,6) END)
 END
$$;
REVOKE ALL ON FUNCTION project_budget_live.report_workdays(date,date,text) FROM PUBLIC,anon,authenticated;


-- Private consolidation primitives, deliberately not exposed as a report RPC
-- until costs/overheads and exact department allocation are integrated.
-- Metadata and documents must be selected by the trusted server report scope.
CREATE FUNCTION project_budget_live.master_billing_signature(p_bill jsonb)
RETURNS jsonb LANGUAGE sql IMMUTABLE SET search_path='' AS $$
 SELECT coalesce(jsonb_agg(x ORDER BY x),'[]'::jsonb)
 FROM jsonb_array_elements(coalesce(p_bill,'[]')) x
$$;
CREATE FUNCTION project_budget_live.master_reference_financials(
 p_records jsonb,p_from date,p_to date)
RETURNS jsonb LANGUAGE sql STABLE SET search_path='' AS $$
 WITH records AS MATERIALIZED (
  SELECT x->'m' m,x->'o' o,
   CASE WHEN nullif(x->'m'->>'orderId','') IS NOT NULL THEN 'order:'||(x->'m'->>'orderId')
        WHEN nullif(x->'m'->>'projectId','') IS NOT NULL AND nullif(x->'m'->>'customerId','') IS NOT NULL
        THEN 'preliminary:'||(x->'m'->>'projectId')||'/'||(x->'m'->>'customerId')
        ELSE 'budget:'||(x->'o'->>'id') END ref
  FROM jsonb_array_elements(p_records) x
 ), headers AS MATERIALIZED (
  SELECT ref,count(*) n,count(DISTINCT (m->>'orderContractCents')::numeric) canonical_n,
    min((m->>'orderContractCents')::numeric) contract,
    min(CASE WHEN nullif(o->>'projectValueBeforeVat','') IS NOT NULL THEN project_budget_live.report_js_round((o->>'projectValueBeforeVat')::double precision*100) END) header
  FROM records GROUP BY ref
 ), sources AS MATERIALIZED (
  SELECT r.ref,lane,r.o,project_budget_live.master_billing_signature(r.o->'data'->lane->'billing') signature
  FROM records r CROSS JOIN unnest(ARRAY['plan','actual']) lane
  WHERE jsonb_array_length(coalesce(r.o->'data'->lane->'billing','[]'))>0
 ), lane_groups AS MATERIALIZED (
  SELECT s.ref,s.lane,count(*) sources,count(DISTINCT s.signature)>1 OR
   (s.ref LIKE 'preliminary:%' AND h.n>1 AND count(*)>1) conflict
  FROM sources s JOIN headers h ON h.ref=s.ref GROUP BY s.ref,s.lane,h.n
 ), selected AS (
  SELECT DISTINCT ON(s.ref,s.lane) s.ref,s.lane,s.o FROM sources s
  JOIN lane_groups g USING(ref,lane) WHERE NOT g.conflict ORDER BY s.ref,s.lane,s.o->>'id'
 ), events AS (
  SELECT CASE WHEN e.event_date IS NULL THEN 'unscheduled' ELSE e.metric END metric,sum(e.cents) cents
  FROM selected s CROSS JOIN LATERAL project_budget_live.report_billing_events(s.o,s.lane) e
  WHERE e.event_date BETWEEN p_from AND p_to OR(e.event_date IS NULL AND e.metric='expect')
  GROUP BY 1
 )
 SELECT jsonb_build_object(
  'financial',(SELECT jsonb_object_agg(k,coalesce(e.cents,0)) FROM unnest(ARRAY['invoicePlan','invoiceActual','advancePlan','advanceActual','expect','received','unscheduled']) k LEFT JOIN events e ON e.metric=k),
  'contractKnown',coalesce((SELECT sum(CASE WHEN canonical_n=1 THEN contract WHEN canonical_n=0 AND n=1 THEN header ELSE 0 END) FROM headers),0),
  'headerUnknown',coalesce((SELECT jsonb_agg(ref ORDER BY ref) FROM headers WHERE canonical_n<>1 AND NOT(canonical_n=0 AND n=1 AND header IS NOT NULL)),'[]'),
  'unallocated',coalesce((SELECT jsonb_agg(jsonb_build_object('key',ref,'lane',lane,'reason','Overlapping or different billing records for the same reference') ORDER BY ref,lane) FROM lane_groups WHERE conflict),'[]')
 )
$$;

CREATE FUNCTION project_budget_live.master_match_internal(p_rows jsonb)
RETURNS jsonb LANGUAGE sql IMMUTABLE SET search_path='' AS $$
 WITH entries AS MATERIALIZED (
  SELECT x,
   least(x->>'companyId',x->>'counterpartyCompanyId') a,
   greatest(x->>'companyId',x->>'counterpartyCompanyId') b,
   lower(btrim(x->>'internalReference')) ref,x->>'month' m,x->>'lane' lane,
   (x->>'cents')::numeric amount,x->>'direction' direction,
   (nullif(x->>'counterpartyCompanyId','') IS NOT NULL AND nullif(x->>'internalReference','') IS NOT NULL) complete
  FROM jsonb_array_elements(p_rows) x WHERE (x->>'internal')::boolean
 ), groups AS (
  SELECT a,b,ref,m,lane, count(*)=2
    AND count(*) FILTER(WHERE direction='cost')=1
    AND count(*) FILTER(WHERE direction='income')=1
    AND count(DISTINCT x->>'companyId')=2
    AND count(DISTINCT amount)=1 AS matched
  FROM entries WHERE complete GROUP BY a,b,ref,m,lane
 ), labels AS (
  SELECT e.*,coalesce(g.matched,false) matched
  FROM entries e LEFT JOIN groups g USING(a,b,ref,m,lane)
 )
 SELECT jsonb_build_object('matched',jsonb_build_object(
   'plan',coalesce(sum(amount) FILTER(WHERE matched AND direction='cost' AND lane='plan'),0),
   'actual',coalesce(sum(amount) FILTER(WHERE matched AND direction='cost' AND lane='actual'),0)),
   'matchedIds',coalesce(jsonb_agg(x->>'id' ORDER BY x->>'id') FILTER(WHERE matched),'[]'),
   'unresolved',coalesce(jsonb_agg(x ORDER BY x->>'id') FILTER(WHERE NOT matched),'[]'))
 FROM labels
$$;
REVOKE ALL ON FUNCTION project_budget_live.master_billing_signature(jsonb),project_budget_live.master_reference_financials(jsonb,date,date),project_budget_live.master_match_internal(jsonb) FROM PUBLIC,anon,authenticated;
-- Scope and version checks are evaluated in the same database transaction.
-- Do not accept browser-supplied context or source documents.
CREATE FUNCTION project_budget_live.master_reference_scope(p_year int,p_kind text,p_selection text,p_approved_only boolean)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path='' AS $$
DECLARE ctx jsonb; selected jsonb; stale boolean;
BEGIN
 IF p_kind IS NULL OR p_kind NOT IN ('project','company','group') OR nullif(p_selection,'') IS NULL OR p_approved_only IS NULL THEN
  RAISE EXCEPTION 'Unsupported master financial scope' USING ERRCODE='22023';
 END IF;
 ctx:=public.project_budget_master_rollup_workspace(p_year);
 IF p_kind='group' AND p_selection<>'group' THEN RAISE EXCEPTION 'Invalid group selection';END IF;
 IF p_kind='company' AND NOT EXISTS(SELECT FROM jsonb_array_elements(ctx->'companies') c WHERE c->>'id'=p_selection AND c->'reportKinds'?'company') THEN
  RAISE EXCEPTION 'Company report permission required' USING ERRCODE='42501';
 END IF;
 IF p_kind='group' AND NOT EXISTS(SELECT FROM jsonb_array_elements(ctx->'companies') c WHERE(c->>'companyComplete')::boolean) THEN
  RAISE EXCEPTION 'Complete company scope required' USING ERRCODE='42501';
 END IF;
 WITH scoped AS (
  SELECT m FROM jsonb_array_elements(ctx->'budgets') m
  WHERE m->'reportKinds'?(CASE WHEN p_kind='group' THEN 'company' ELSE p_kind END)
   AND CASE p_kind
    WHEN 'group' THEN EXISTS(SELECT FROM jsonb_array_elements(ctx->'companies') c WHERE c->>'id'=m->>'companyId' AND(c->>'companyComplete')::boolean)
    WHEN 'company' THEN m->>'companyId'=p_selection
    ELSE CASE WHEN nullif(m->>'projectId','') IS NULL THEN 'budget:'||(m->>'id') ELSE 'project:'||(m->>'projectId') END=p_selection END
 )
 SELECT coalesce(jsonb_agg(jsonb_build_object('m',s.m,'o',b.document||jsonb_build_object('id',b.id)) ORDER BY b.id)
  FILTER(WHERE b.stage<>'archived' AND(NOT p_approved_only OR b.stage='approved')),'[]'),
  coalesce(bool_or(b.id IS NULL OR b.version IS DISTINCT FROM(s.m->>'version')::int OR b.stage='archived'),false)
 INTO selected,stale
 FROM scoped s LEFT JOIN project_budget_live.budgets b ON b.id=(s.m->>'id')::uuid;
 IF stale THEN RAISE EXCEPTION 'Master Budget records changed. Refresh the shared register.' USING ERRCODE='40001'; END IF;
 IF p_kind='project' AND jsonb_array_length(selected)=0 AND NOT p_approved_only THEN
  RAISE EXCEPTION 'Project report permission required' USING ERRCODE='42501';
 END IF;
 RETURN selected;
END $$;
REVOKE ALL ON FUNCTION project_budget_live.master_reference_scope(int,text,text,boolean) FROM PUBLIC,anon,authenticated;

-- Private financial projection primitives. Not a public report or deployment.
-- p_keys must come from the authorized current catalog in its frontend order.
CREATE FUNCTION project_budget_live.report_norm(t text) RETURNS text LANGUAGE sql IMMUTABLE SET search_path='' AS $$
SELECT lower(regexp_replace(btrim(coalesce(t,'')),'\s+',' ','g'))
$$;
CREATE FUNCTION project_budget_live.report_raw_amount(k text,r jsonb) RETURNS double precision
LANGUAGE plpgsql IMMUTABLE SET search_path='' AS $$
DECLARE a date:=project_budget_live.dt(r->>'start');b date:=project_budget_live.dt(r->>'end');nd int:=coalesce(b-a+1,0);
 workers double precision:=coalesce(nullif(r->>'workers','')::double precision,1);
 rate double precision;factor double precision;days double precision; fraction double precision:=0;seg record;
BEGIN
 IF r->>'mode' IS DISTINCT FROM 'Detailed' THEN RETURN project_budget_live.num(r->>'amount')::double precision;END IF;
 IF k='labor' THEN
  factor:=1+project_budget_live.num(r->>'benefits')::double precision/100;
  rate:=project_budget_live.num(r->>'laborRate')::double precision;
  days:=coalesce(nullif(r->>'days','')::double precision,project_budget_live.report_workdays(a,b,coalesce(nullif(r->>'pattern',''),CASE WHEN nullif(r->>'laborBasis','') IS NULL THEN 'Sun–Thu' ELSE 'All days' END)));
  CASE r->>'laborBasis'
   WHEN 'Monthly' THEN RETURN rate/30*nd*factor*workers;
   WHEN 'Daily' THEN RETURN rate*days*factor*workers;
   WHEN 'Hourly' THEN RETURN rate*project_budget_live.num(r->>'laborHours')::double precision*factor*workers;
   ELSE RETURN coalesce(project_budget_live.num(r->>'monthly')::double precision/nullif(project_budget_live.num(r->>'divisor')::double precision,0),0)*days*factor*workers;
  END CASE;
 ELSIF k='equipment' THEN
  RETURN nd*coalesce(nullif(project_budget_live.num(r->>'daily')::double precision,0),project_budget_live.num(r->>'monthly')::double precision/nullif(project_budget_live.num(r->>'divisor')::double precision,0),0);
 ELSIF k='assets' THEN
  IF nd<1 OR nd>36600 THEN RETURN 0;END IF;
  FOR seg IN SELECT m,(least(b,(m+interval '1 month -1 day')::date)-greatest(a,m::date)+1)::double precision/extract(day from m+interval '1 month -1 day')::double precision w
    FROM generate_series(date_trunc('month',a::timestamp),date_trunc('month',b::timestamp),interval '1 month') m ORDER BY m LOOP
    fraction:=fraction+seg.w;
  END LOOP;
  rate:=project_budget_live.num(r->>'life')::double precision;
  RETURN coalesce(greatest(0,project_budget_live.num(r->>'cost')::double precision-project_budget_live.num(r->>'residual')::double precision)/nullif(rate,0),0)*least(rate,fraction)*least(100,coalesce(nullif(r->>'allocation','')::double precision,100))/100;
 ELSIF k IN ('contract','administrative') OR k LIKE 'custom_amount_%' THEN RETURN project_budget_live.num(r->>'amount')::double precision;
 ELSE RETURN project_budget_live.num(r->>'qty')::double precision*project_budget_live.num(r->>'rate')::double precision;
 END IF;
END $$;

CREATE FUNCTION project_budget_live.report_line_parts(k text,r jsonb)
RETURNS TABLE(month date,start_date date,last_date date,pattern text,cents numeric)
LANGUAGE sql IMMUTABLE SET search_path='' AS $$
 WITH bounds AS (
  SELECT CASE r->>'mode' WHEN 'Monthly' THEN project_budget_live.dt((r->>'date')||'-01')
    WHEN 'Weekly' THEN project_budget_live.dt(r->>'date') ELSE project_budget_live.dt(CASE WHEN k IN ('labor','equipment','contract','assets') THEN r->>'start' ELSE r->>'date' END) END a,
   CASE r->>'mode' WHEN 'Monthly' THEN (project_budget_live.dt((r->>'date')||'-01')+interval '1 month -1 day')::date
    WHEN 'Weekly' THEN project_budget_live.dt(r->>'date')+6 ELSE project_budget_live.dt(CASE WHEN k IN ('labor','equipment','contract','assets') THEN r->>'end' ELSE r->>'date' END) END b,
   CASE WHEN k='labor' AND r->>'mode'='Detailed' AND coalesce(r->>'laborBasis','') IN ('','Daily') AND nullif(r->>'days','') IS NULL
    THEN coalesce(nullif(r->>'pattern',''),CASE WHEN nullif(r->>'laborBasis','') IS NULL THEN 'Sun–Thu' ELSE 'All days' END) ELSE '' END pattern
 ), segments AS (
  SELECT m::date AS month,greatest(a,m::date) s,least(b,(m+interval '1 month -1 day')::date) e,extract(day from m+interval '1 month -1 day')::double precision md,pattern
  FROM bounds CROSS JOIN LATERAL generate_series(date_trunc('month',a::timestamp),date_trunc('month',b::timestamp),interval '1 month') m WHERE b-a+1 BETWEEN 1 AND 36600
 ), weights AS (
  SELECT *,CASE WHEN k='assets' AND r->>'mode'='Detailed' THEN (e-s+1)::double precision/md
    WHEN pattern<>'' THEN project_budget_live.report_workdays(s,e,pattern)::double precision ELSE (e-s+1)::double precision END w
  FROM segments
 ), running AS (
  SELECT *,sum(w) OVER(ORDER BY month ROWS UNBOUNDED PRECEDING) run,sum(w) OVER(ORDER BY month ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) total,
  project_budget_live.report_js_money(project_budget_live.report_raw_amount(k,r))::double precision amount FROM weights
 ), split AS (
  SELECT *,project_budget_live.report_js_round(amount*run/nullif(total,0)) v FROM running WHERE total>0
 )
 SELECT month,s,e,pattern,v-lag(v,1,0::numeric) OVER(ORDER BY month) FROM split
$$;

CREATE FUNCTION project_budget_live.report_cost_lines(p_doc jsonb,p_lane text,p_keys text[],p_asof date)
RETURNS TABLE(category text,department text,month date,start_date date,last_date date,pattern text,cents numeric)
LANGUAGE sql IMMUTABLE SET search_path='' AS $$
 WITH direct AS MATERIALIZED (
  SELECT keys.key category,coalesce(src.r->>'department','') department,part.*,
   row_number() OVER(ORDER BY keys.kord,src.rord,part.month) position
  FROM unnest(p_keys) WITH ORDINALITY keys(key,kord)
  CROSS JOIN LATERAL jsonb_array_elements(coalesce(p_doc->'data'->p_lane->keys.key,'[]')) WITH ORDINALITY src(r,rord)
  CROSS JOIN LATERAL project_budget_live.report_line_parts(keys.key,src.r) part
  WHERE keys.key<>'billing'
 ), totals AS (
  SELECT coalesce(sum(d.cents) FILTER(WHERE d.category<>'administrative'),0) base,coalesce(sum(d.cents),0) all_cost FROM direct d
 ), overhead AS (
  SELECT k category,project_budget_live.report_js_money(t.base::double precision/100*project_budget_live.num(p_doc->'rates'->p_lane->>k)::double precision/100) target,NULL::date charge,t.base denominator
  FROM totals t CROSS JOIN unnest(ARRAY['admin','reserve']) k
  UNION ALL SELECT 'finance',f.cost,f.start_date,t.all_cost FROM totals t
   CROSS JOIN LATERAL project_budget_live.report_financing_schedule(p_doc,p_lane,t.base,p_asof) f
   WHERE project_budget_live.num(CASE WHEN p_lane='actual' THEN coalesce(nullif(p_doc->'rates'->'actual'->>'finance',''),p_doc->'rates'->'plan'->>'finance') ELSE p_doc->'rates'->'plan'->>'finance' END)>0
 ), shares AS (
  SELECT o.category,d.department,coalesce(date_trunc('month',o.charge::timestamp)::date,d.month) AS month,
   coalesce(o.charge,d.start_date) start_date,coalesce(o.charge,d.last_date) last_date,CASE WHEN o.charge IS NULL THEN d.pattern ELSE '' END pattern,
   o.charge,d.position,project_budget_live.report_js_round(o.target::double precision*
   sum(CASE WHEN o.charge IS NULL AND d.category='administrative' THEN 0 ELSE d.cents END) OVER(PARTITION BY o.category,o.charge ORDER BY d.position ROWS UNBOUNDED PRECEDING)::double precision/o.denominator::double precision) v
  FROM overhead o CROSS JOIN direct d WHERE o.denominator<>0 AND o.target<>0
 ), allocated AS (
  SELECT s.category,s.department,s.month,s.start_date,s.last_date,s.pattern,s.v-lag(s.v,1,0::numeric) OVER(PARTITION BY s.category,s.charge ORDER BY s.position) cents FROM shares s
 )
 SELECT d.category,d.department,d.month,d.start_date,d.last_date,d.pattern,d.cents FROM direct d
 UNION ALL SELECT * FROM allocated WHERE cents<>0
$$;
REVOKE ALL ON FUNCTION project_budget_live.report_norm(text),project_budget_live.report_raw_amount(text,jsonb),project_budget_live.report_line_parts(text,jsonb),project_budget_live.report_cost_lines(jsonb,text,text[],date) FROM PUBLIC,anon,authenticated;

-- Use the exact browser cents for explicit administrative amounts in financed principal.
-- Existing valid persisted amounts are unchanged; this is reporting only.
CREATE OR REPLACE FUNCTION project_budget_live.report_financing_schedule(p_document jsonb,p_lane text,p_base_cents numeric,p_asof date,p_collection_lane text DEFAULT NULL)
RETURNS TABLE(start_date date,opening numeric,collected numeric,cost numeric,closing numeric)
LANGUAGE plpgsql IMMUTABLE SET search_path='' AS $$
DECLARE a date:=project_budget_live.dt(p_document->>'projectStart');b date:=project_budget_live.dt(p_document->>'projectEnd');
 finish date; latest date; months int; elapsed int; j int; balance numeric; rate numeric; principal numeric;
 admin_direct numeric; admin_rate numeric; date_prev date; collection_lane text:=coalesce(p_collection_lane,p_lane);
 dates date[]; amounts numeric[]; cursor_i int:=1; count_dates int;
BEGIN
 IF p_lane NOT IN ('plan','actual') OR collection_lane NOT IN ('plan','actual') OR p_asof IS NULL OR NOT isfinite(p_asof) OR a IS NULL OR b IS NULL OR b<a THEN RETURN; END IF;
 IF p_lane='actual' THEN b:=p_asof;IF b<a THEN RETURN;END IF;
 ELSE
  SELECT max(e.event_date) INTO latest FROM project_budget_live.report_billing_events(p_document,'plan') e WHERE e.metric='expect' AND e.cents>0;
  b:=greatest(b,project_budget_live.dt(p_document->>'projectFinalPayment'),latest);
 END IF;
 finish:=b+1;
 elapsed:=(extract(year FROM finish)::int-extract(year FROM a)::int)*12+extract(month FROM finish)::int-extract(month FROM a)::int;
 IF (a+make_interval(months=>elapsed))::date>finish THEN elapsed:=elapsed-1;END IF;
 months:=greatest(1,elapsed+CASE WHEN (a+make_interval(months=>elapsed))::date<finish THEN 1 ELSE 0 END);
 IF months>1200 THEN RETURN;END IF;
 admin_rate:=project_budget_live.num(p_document->'rates'->p_lane->>'admin');
 rate:=project_budget_live.num(CASE WHEN p_lane='actual' THEN coalesce(nullif(p_document->'rates'->'actual'->>'finance',''),p_document->'rates'->'plan'->>'finance') ELSE p_document->'rates'->'plan'->>'finance' END);
 SELECT coalesce(sum(project_budget_live.report_js_money(project_budget_live.report_raw_amount('administrative',r.value))),0) INTO admin_direct FROM jsonb_array_elements(coalesce(p_document->'data'->p_lane->'administrative','[]')) r;
 principal:=greatest(0,p_base_cents+admin_direct+project_budget_live.report_js_money(p_base_cents::double precision/100*admin_rate::double precision/100));balance:=principal;
 SELECT array_agg(q.event_date ORDER BY q.event_date),array_agg(q.cents ORDER BY q.event_date),count(*) INTO dates,amounts,count_dates FROM (
  SELECT e.event_date,sum(e.cents) cents FROM project_budget_live.report_billing_events(p_document,collection_lane) e
  WHERE e.metric=CASE WHEN collection_lane='plan' THEN 'expect' ELSE 'received' END
    AND e.event_date IS NOT NULL AND e.cents>0 AND (p_lane<>'actual' OR e.event_date<=p_asof)
  GROUP BY e.event_date) q;
 FOR j IN 0..months-1 LOOP
  start_date:=(a+make_interval(months=>j))::date;collected:=0;
  WHILE cursor_i<=count_dates AND dates[cursor_i]<=start_date LOOP collected:=collected+amounts[cursor_i];cursor_i:=cursor_i+1;END LOOP;
  balance:=greatest(0,balance-collected);opening:=balance;
  cost:=project_budget_live.report_js_money(balance::double precision/100*rate::double precision/100/12);balance:=balance+cost;closing:=balance;
  RETURN NEXT;IF balance=0 THEN EXIT;END IF;
 END LOOP;
END $$;
-- The exact authorized participant order is passed by trusted server code.
-- A collation migration is required before integrating default browser locale
-- ordering. Reject any missing or unexpected department rather than assume.
CREATE FUNCTION project_budget_live.report_department_billing(p_doc jsonb,p_lane text,p_dept text,p_ordered_departments text[],p_keys text[],p_from date,p_to date)
RETURNS jsonb LANGUAGE plpgsql IMMUTABLE SET search_path='' AS $$
DECLARE actual_keys text[]; supplied_keys text[]; weights numeric[]; n int; full_allocation boolean; total numeric; cumulative numeric; target_weight numeric; value jsonb;
BEGIN
 SELECT array_agg(DISTINCT project_budget_live.report_norm(v) ORDER BY project_budget_live.report_norm(v)) INTO actual_keys
 FROM (SELECT p_doc->>'department' v UNION ALL
 SELECT x.value FROM jsonb_array_elements_text(coalesce(p_doc->'allocationDepartments','[]')) x
 UNION ALL SELECT r->>'department' FROM unnest(ARRAY['plan','actual']) l CROSS JOIN unnest(p_keys) k
 CROSS JOIN LATERAL jsonb_array_elements(coalesce(p_doc->'data'->l->k,'[]')) r) s WHERE btrim(coalesce(v,''))<>'';
 SELECT array_agg(DISTINCT x ORDER BY x) INTO supplied_keys FROM unnest(p_ordered_departments) x;
 IF actual_keys IS DISTINCT FROM supplied_keys OR cardinality(p_ordered_departments) IS DISTINCT FROM cardinality(supplied_keys) THEN
  RAISE EXCEPTION 'Participant order does not match source document';
 END IF;
 n:=coalesce(cardinality(actual_keys),0);
 IF n=1 THEN weights:=ARRAY[10000::numeric];ELSE
 SELECT array_agg(CASE WHEN a IS NOT NULL AND a>=0 AND a<=100 AND abs(a*100-round(a*100))<0.000001 THEN round(a*100) END ORDER BY ord)
 INTO weights FROM unnest(p_ordered_departments) WITH ORDINALITY d(k,ord)
 CROSS JOIN LATERAL (SELECT nullif(p_doc->'departmentAllocation'->>d.k,'')::numeric a) a;
 END IF;
 SELECT coalesce(sum(w),0),coalesce(bool_and(w IS NOT NULL),false) INTO total,full_allocation FROM unnest(weights) w;
 full_allocation:=full_allocation AND total=10000;
 IF NOT full_allocation THEN RETURN jsonb_build_object('confirmed',false,'explicitlyAllocated',false,'financial','{}'::jsonb); END IF;
 SELECT coalesce(sum(weights[q.i]) FILTER(WHERE q.i<array_position(p_ordered_departments,p_dept)),0), coalesce(weights[array_position(p_ordered_departments,p_dept)],0)
 INTO cumulative,target_weight FROM generate_subscripts(weights,1) q(i);
 SELECT coalesce(jsonb_object_agg(metric,cents),'{}') INTO value FROM (
   SELECT CASE WHEN event_date IS NULL THEN 'unscheduled' ELSE metric END metric,
   sum(project_budget_live.report_js_round(e.cents::double precision*(cumulative+target_weight)::double precision/10000)
      -project_budget_live.report_js_round(e.cents::double precision*cumulative::double precision/10000)) cents
   FROM project_budget_live.report_billing_events(p_doc,p_lane) e
   WHERE e.event_date BETWEEN p_from AND p_to OR(e.event_date IS NULL AND e.metric='expect') GROUP BY 1
 ) t;
 RETURN jsonb_build_object('confirmed',true,'explicitlyAllocated',n>1,'financial',value);
END $$;
REVOKE ALL ON FUNCTION project_budget_live.report_department_billing(jsonb,text,text,text[],text[],date,date) FROM PUBLIC,anon,authenticated;

-- Period clipping follows the existing cumulative-day allocation (including
-- exact work calendars); supports monthly and arbitrary date ranges.
CREATE FUNCTION project_budget_live.report_filtered_cents(p_cents numeric,p_start date,p_last date,p_pattern text,p_from date,p_to date)
RETURNS numeric LANGUAGE sql IMMUTABLE SET search_path='' AS $$
 WITH b AS (SELECT greatest(p_from,p_start) a,least(p_to,p_last) z),
 w AS (SELECT a,z,project_budget_live.report_workdays(p_start,p_last,p_pattern) all_days,
 project_budget_live.report_workdays(p_start,z,p_pattern) elapsed,
 CASE WHEN a>p_start THEN project_budget_live.report_workdays(p_start,a-1,p_pattern) ELSE 0 END earlier FROM b)
 SELECT CASE WHEN a>z OR all_days=0 THEN 0 ELSE
  project_budget_live.report_js_round(p_cents::double precision*elapsed/all_days)-
  project_budget_live.report_js_round(p_cents::double precision*earlier/all_days) END FROM w
$$;
REVOKE ALL ON FUNCTION project_budget_live.report_filtered_cents(numeric,date,date,text,date,date) FROM PUBLIC,anon,authenticated;

-- Internal trusted-context integration for department reports. No browser grant.
CREATE FUNCTION project_budget_live.master_department_scope(p_year int,p_company uuid,p_department bigint,p_approved_only boolean)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path='' AS $$
DECLARE ctx jsonb; chosen jsonb; full_scope boolean; stale boolean; dept_label text; bucket_ids jsonb;
BEGIN
 IF p_company IS NULL OR p_department IS NULL OR p_approved_only IS NULL THEN RAISE EXCEPTION 'Invalid department scope' USING ERRCODE='22023';END IF;
 ctx:=public.project_budget_master_rollup_workspace(p_year);
 SELECT (c->>'companyComplete')::boolean INTO full_scope FROM jsonb_array_elements(ctx->'companies') c WHERE c->>'id'=p_company::text;
 SELECT d->>'name' INTO dept_label FROM jsonb_array_elements(ctx->'departments') d
 WHERE d->>'companyId'=p_company::text AND d->>'id'=p_department::text AND d->'reportKinds'?'department';
 IF dept_label IS NULL THEN RAISE EXCEPTION 'Department report permission required' USING ERRCODE='42501';END IF;
 WITH metadata AS MATERIALIZED (
  SELECT m,CASE WHEN nullif(m->>'orderId','') IS NOT NULL THEN 'order:'||(m->>'orderId')
   WHEN nullif(m->>'projectId','') IS NOT NULL AND nullif(m->>'customerId','') IS NOT NULL THEN 'preliminary:'||(m->>'projectId')||'/'||(m->>'customerId')
   ELSE 'budget:'||(m->>'id') END ref
  FROM jsonb_array_elements(ctx->'budgets') m WHERE m->>'companyId'=p_company::text AND m->'reportKinds'?'department'
 ), scoped AS MATERIALIZED (
  SELECT m.*,b.document,b.id,b.stage,b.version,
    m.m->'departmentIds'?p_department::text belongs
  FROM metadata m LEFT JOIN project_budget_live.budgets b ON b.id=(m.m->>'id')::uuid
 ), active AS MATERIALIZED (
  SELECT * FROM scoped WHERE stage<>'archived' AND(NOT p_approved_only OR stage='approved')
 ), refs AS (SELECT DISTINCT ref FROM active WHERE belongs)
 SELECT coalesce((SELECT jsonb_agg(jsonb_build_object('m',s.m,'o',s.document||jsonb_build_object('id',s.id)) ORDER BY id) FROM active s JOIN refs USING(ref)),'[]'),
  coalesce((SELECT jsonb_agg(id ORDER BY id) FROM active WHERE belongs),'[]'),
  coalesce((SELECT bool_or(s.id IS NULL OR s.version IS DISTINCT FROM(s.m->>'version')::int OR s.stage='archived') FROM scoped s),false)
 INTO chosen,bucket_ids,stale;
 IF stale THEN RAISE EXCEPTION 'Master Budget records changed. Refresh the shared register.' USING ERRCODE='40001'; END IF;
 RETURN jsonb_build_object('records',chosen,'bucketIds',bucket_ids,'companyComplete',full_scope,'department',project_budget_live.report_norm(dept_label));
END $$;

-- p_participants maps each authorized source id to its verified JS-equivalent
-- canonical department order. This is still private proof-only until catalog
-- ordering and collation are fixed for all locale edge cases.
CREATE FUNCTION project_budget_live.master_department_reference_financials(p_scope jsonb,p_participants jsonb,p_keys text[],p_from date,p_to date)
RETURNS jsonb LANGUAGE sql STABLE SET search_path='' AS $$
 WITH records AS MATERIALIZED (
  SELECT x->'m' m,x->'o' o,
   CASE WHEN nullif(x->'m'->>'orderId','') IS NOT NULL THEN 'order:'||(x->'m'->>'orderId')
        WHEN nullif(x->'m'->>'projectId','') IS NOT NULL AND nullif(x->'m'->>'customerId','') IS NOT NULL
        THEN 'preliminary:'||(x->'m'->>'projectId')||'/'||(x->'m'->>'customerId') ELSE 'budget:'||(x->'o'->>'id') END ref
  FROM jsonb_array_elements(p_scope->'records') x
 ), baseline AS (
  SELECT project_budget_live.master_reference_financials(p_scope->'records',p_from,p_to) v
 ), headers AS (
  SELECT ref,count(*) n FROM records GROUP BY ref
 ), sources AS MATERIALIZED (
  SELECT r.ref,lane,r.o,project_budget_live.master_billing_signature(r.o->'data'->lane->'billing') signature
  FROM records r CROSS JOIN unnest(ARRAY['plan','actual']) lane WHERE jsonb_array_length(coalesce(r.o->'data'->lane->'billing','[]'))>0
 ), lane_groups AS (
  SELECT s.ref,s.lane,h.n,count(DISTINCT s.signature)>1 OR(s.ref LIKE 'preliminary:%' AND h.n>1 AND count(*)>1) conflict
  FROM sources s JOIN headers h USING(ref) GROUP BY s.ref,s.lane,h.n
 ), selected AS (
  SELECT DISTINCT ON(s.ref,s.lane) s.ref,s.lane,s.o,g.n FROM sources s JOIN lane_groups g USING(ref,lane) WHERE NOT g.conflict ORDER BY s.ref,s.lane,s.o->>'id'
 ), split AS MATERIALIZED (
  SELECT s.ref,s.lane,s.n,project_budget_live.report_department_billing(s.o,s.lane,p_scope->>'department',
   ARRAY(SELECT jsonb_array_elements_text(p_participants->(s.o->>'id'))),p_keys,p_from,p_to) v
  FROM selected s
 ), rejected AS (
  SELECT jsonb_build_object('key',ref,'lane',lane,'reason','Department billing allocation not confirmed') v FROM split
  WHERE NOT coalesce((p_scope->>'companyComplete')::boolean,false) OR(n>1 AND NOT(v->>'explicitlyAllocated')::boolean)
 ), sums AS (
  SELECT k,sum(x::text::numeric) cents FROM split s CROSS JOIN LATERAL jsonb_each(s.v->'financial') e(k,x)
  WHERE coalesce((p_scope->>'companyComplete')::boolean,false) AND(s.n=1 OR(s.v->>'explicitlyAllocated')::boolean) GROUP BY k
 )
 SELECT b.v||jsonb_build_object(
   'unallocated',(b.v->'unallocated')||coalesce((SELECT jsonb_agg(v ORDER BY v->>'key',v->>'lane') FROM rejected),'[]'),
   'financial',(SELECT jsonb_object_agg(k,coalesce(s.cents,0)) FROM unnest(ARRAY['invoicePlan','invoiceActual','advancePlan','advanceActual','expect','received','unscheduled']) k LEFT JOIN sums s USING(k))
 ) FROM baseline b
$$;
REVOKE ALL ON FUNCTION project_budget_live.master_department_scope(int,uuid,bigint,boolean),project_budget_live.master_department_reference_financials(jsonb,jsonb,text[],date,date) FROM PUBLIC,anon,authenticated;

-- Candidate shadow projection, deliberately no automatic backfill. Every new
-- budget/write gets an incremental transactional projection; prior records
-- require an explicit bounded backfill before any report uses these rows.
CREATE TABLE project_budget_live.report_projection_state(
 budget_id uuid PRIMARY KEY REFERENCES project_budget_live.budgets(id) ON DELETE CASCADE,
 version int NOT NULL,company_id uuid NOT NULL,catalog_keys text[] NOT NULL
);
CREATE TABLE project_budget_live.report_static_lines(
 budget_id uuid NOT NULL REFERENCES project_budget_live.report_projection_state(budget_id) ON DELETE CASCADE,
 lane text NOT NULL,
 category text NOT NULL,
 department text NOT NULL,
 month date NOT NULL,start_date date NOT NULL,last_date date NOT NULL,pattern text NOT NULL,
 cents numeric(30,0) NOT NULL
);
CREATE TABLE project_budget_live.report_finance_weights(
 budget_id uuid NOT NULL REFERENCES project_budget_live.report_projection_state(budget_id) ON DELETE CASCADE,
 lane text NOT NULL,position bigint NOT NULL,department text NOT NULL,
 category text NOT NULL,cents numeric(30,0) NOT NULL,PRIMARY KEY(budget_id,lane,position)
);
ALTER TABLE project_budget_live.report_finance_weights ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON project_budget_live.report_finance_weights FROM PUBLIC,anon,authenticated;
CREATE TABLE project_budget_live.report_plan_finance_charges(
 budget_id uuid NOT NULL REFERENCES project_budget_live.report_projection_state(budget_id) ON DELETE CASCADE,
 start_date date NOT NULL,cost numeric(30,0) NOT NULL,PRIMARY KEY(budget_id,start_date)
);
ALTER TABLE project_budget_live.report_plan_finance_charges ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON project_budget_live.report_plan_finance_charges FROM PUBLIC,anon,authenticated;
CREATE INDEX report_plan_finance_period_idx ON project_budget_live.report_plan_finance_charges(start_date,budget_id);
CREATE INDEX report_static_budget_idx ON project_budget_live.report_static_lines(budget_id,lane,month);
CREATE INDEX report_static_period_idx ON project_budget_live.report_static_lines(month,budget_id);
ALTER TABLE project_budget_live.report_projection_state ENABLE ROW LEVEL SECURITY;
ALTER TABLE project_budget_live.report_static_lines ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON project_budget_live.report_projection_state,project_budget_live.report_static_lines FROM PUBLIC,anon,authenticated;
CREATE FUNCTION project_budget_live.report_catalog_keys(p_company uuid) RETURNS text[]
LANGUAGE sql STABLE SET search_path='' AS $$
 SELECT ARRAY['materials','labor','equipment','services','contract','assets','supplies','administrative']||
 ARRAY(SELECT x->>'category_key' FROM jsonb_array_elements(project_budget_live.company_cost_categories(p_company)) WITH ORDINALITY c(x,ord)
 WHERE x->>'category_key'~'^custom_(amount|quantity)_[0-9a-f]{32}$' ORDER BY ord)
$$;
-- Persist only used category keys in relative catalog order. Unused additions,
-- renames and disabling categories must not invalidate historical reports.
CREATE FUNCTION project_budget_live.report_filter_used_keys(p_catalog text[],p_used text[])
RETURNS text[] LANGUAGE sql IMMUTABLE SET search_path='' AS $$
 SELECT ARRAY(SELECT k FROM unnest(p_catalog) WITH ORDINALITY x(k,ord) WHERE k=ANY(p_used) ORDER BY ord)
$$;
CREATE FUNCTION project_budget_live.report_used_catalog_keys(p_company uuid,p_document jsonb)
RETURNS text[] LANGUAGE plpgsql STABLE SET search_path='' AS $$
DECLARE all_keys text[]:=project_budget_live.report_catalog_keys(p_company); used text[]; ordered text[];
BEGIN
 SELECT ARRAY(SELECT DISTINCT x.key FROM unnest(ARRAY['plan','actual']) lane
 CROSS JOIN LATERAL jsonb_each(coalesce(p_document->'data'->lane,'{}')) x
 WHERE x.key<>'billing' AND jsonb_typeof(x.value)='array' AND jsonb_array_length(x.value)>0) INTO used;
 ordered:=project_budget_live.report_filter_used_keys(all_keys,used);
 IF cardinality(ordered)<>cardinality(used) THEN
  RAISE EXCEPTION 'Budget projection category catalog mismatch: used category missing; restore its definition before rebuilding' USING ERRCODE='40001';
 END IF;
 RETURN ordered;
END $$;
REVOKE ALL ON FUNCTION project_budget_live.report_filter_used_keys(text[],text[]),project_budget_live.report_used_catalog_keys(uuid,jsonb) FROM PUBLIC,anon,authenticated;

CREATE FUNCTION project_budget_live.refresh_report_projection(p_id uuid,p_version int,p_company uuid,p_document jsonb)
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
END $$;
CREATE FUNCTION project_budget_live.report_projection_trigger() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF TG_OP='UPDATE' AND NEW.document IS NOT DISTINCT FROM OLD.document AND NEW.workflow_company_id IS NOT DISTINCT FROM OLD.workflow_company_id
 AND EXISTS(SELECT FROM project_budget_live.report_projection_state s WHERE s.budget_id=NEW.id AND s.catalog_keys=project_budget_live.report_filter_used_keys(project_budget_live.report_catalog_keys(NEW.workflow_company_id),s.catalog_keys)) THEN
  UPDATE project_budget_live.report_projection_state SET version=NEW.version WHERE budget_id=NEW.id;
 ELSE
  PERFORM project_budget_live.refresh_report_projection(NEW.id,NEW.version,NEW.workflow_company_id,NEW.document);
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER budget_report_projection_sync AFTER INSERT OR UPDATE OF document,version,workflow_company_id
 ON project_budget_live.budgets FOR EACH ROW EXECUTE FUNCTION project_budget_live.report_projection_trigger();

-- Trusted-only read. A missing, stale or changed-catalog projection fails
-- closed. Finance is recomputed through the explicit requested business date.
CREATE FUNCTION project_budget_live.report_projected_cost_lines(p_id uuid,p_version int,p_lane text,p_asof date)
RETURNS TABLE(category text,department text,month date,start_date date,last_date date,pattern text,cents numeric)
LANGUAGE plpgsql STABLE SET search_path='' AS $$
DECLARE b project_budget_live.budgets%ROWTYPE;s project_budget_live.report_projection_state%ROWTYPE;
BEGIN
 IF p_asof IS NULL OR p_lane IS NULL OR p_lane NOT IN('plan','actual') THEN RAISE EXCEPTION 'Invalid projection read';END IF;
 SELECT * INTO b FROM project_budget_live.budgets WHERE id=p_id AND version=p_version;
 SELECT * INTO s FROM project_budget_live.report_projection_state WHERE budget_id=p_id AND version=p_version;
 IF b.id IS NULL OR s.budget_id IS NULL OR s.catalog_keys IS DISTINCT FROM project_budget_live.report_filter_used_keys(project_budget_live.report_catalog_keys(b.workflow_company_id),s.catalog_keys) THEN
  RAISE EXCEPTION 'Budget projection is stale or incomplete. If used categories were reordered, rebuild the affected projection before reviewing totals.' USING ERRCODE='40001';
 END IF;
 RETURN QUERY SELECT p.category,p.department,p.month,p.start_date,p.last_date,p.pattern,p.cents FROM project_budget_live.report_static_lines p WHERE p.budget_id=p_id AND p.lane=p_lane
;
 RETURN QUERY WITH w AS MATERIALIZED (
  SELECT q.department,q.position,q.cents,q.category FROM project_budget_live.report_finance_weights q WHERE q.budget_id=p_id AND q.lane=p_lane
 ), totals AS (
  SELECT coalesce(sum(w.cents) FILTER(WHERE w.category<>'administrative'),0) base,coalesce(sum(w.cents),0) all_cost FROM w
 ), charges AS (
  SELECT f.start_date,f.cost,t.all_cost FROM totals t CROSS JOIN LATERAL project_budget_live.report_financing_schedule(b.document,'actual',t.base,p_asof) f
  WHERE p_lane='actual' AND t.all_cost<>0 AND f.cost<>0 AND project_budget_live.num(coalesce(nullif(b.document->'rates'->'actual'->>'finance',''),b.document->'rates'->'plan'->>'finance'))>0
  UNION ALL SELECT f.start_date,f.cost,t.all_cost FROM totals t JOIN project_budget_live.report_plan_finance_charges f ON f.budget_id=p_id WHERE p_lane='plan' AND t.all_cost<>0
 ), split AS (
 SELECT w.department,w.position,f.start_date charge,project_budget_live.report_js_round(f.cost::double precision*sum(w.cents) OVER(PARTITION BY f.start_date ORDER BY w.position ROWS UNBOUNDED PRECEDING)::double precision/f.all_cost::double precision) v
 FROM w CROSS JOIN charges f
 ), derived AS (
 SELECT s2.department,s2.charge,s2.v-lag(s2.v,1,0::numeric) OVER(PARTITION BY s2.charge ORDER BY s2.position) amount FROM split s2
 )
 SELECT 'finance'::text,d.department,date_trunc('month',d.charge::timestamp)::date,d.charge,d.charge,''::text,d.amount FROM derived d WHERE d.amount<>0;
END $$;
REVOKE ALL ON FUNCTION project_budget_live.report_catalog_keys(uuid),project_budget_live.refresh_report_projection(uuid,int,uuid,jsonb),project_budget_live.report_projection_trigger(),project_budget_live.report_projected_cost_lines(uuid,int,text,date) FROM PUBLIC,anon,authenticated;

-- Integrated private Master Budget model. All arguments are server-derived.
-- No PUBLIC/authenticated execute permission. Full source data must never be
-- returned to a caller; this function returns only financial aggregate fields.
CREATE FUNCTION project_budget_live.master_projected_model(
 p_kind text,p_scope jsonb,p_companies jsonb,p_departments jsonb,p_extras jsonb,p_participants jsonb,p_keys text[],p_from date,p_to date,p_asof date,p_projected boolean DEFAULT true)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path='' AS $$
DECLARE result jsonb; revenue jsonb; internal jsonb; scope_records jsonb; warnings text[]:=ARRAY[]::text[];
BEGIN
 IF p_kind IS NULL OR p_kind NOT IN('project','department','company','group') OR p_from IS NULL OR p_to IS NULL OR p_to<p_from OR p_asof IS NULL THEN RAISE EXCEPTION 'Invalid master report period';END IF;
 SELECT coalesce(jsonb_agg(r),'[]') INTO scope_records FROM jsonb_array_elements(p_scope->'records') r
 WHERE p_kind<>'department' OR p_scope->'bucketIds'?(r->'o'->>'id');
 IF EXISTS(SELECT FROM jsonb_array_elements(scope_records) r WHERE nullif(upper(btrim(r->'o'->>'currency')),'') IS DISTINCT FROM 'SAR' AND nullif(btrim(r->'o'->>'currency'),'') IS NOT NULL) THEN
  RAISE EXCEPTION 'A project budget has an unavailable SAR conversion.';
 END IF;
 IF p_kind='department' THEN revenue:=project_budget_live.master_department_reference_financials(p_scope,p_participants,p_keys,p_from,p_to);
 ELSE revenue:=project_budget_live.master_reference_financials(scope_records,p_from,p_to);END IF;
 SELECT coalesce(jsonb_agg(e),'[]') INTO p_extras FROM jsonb_array_elements(p_extras) e WHERE (e->>'month')::date BETWEEN p_from AND p_to;
 internal:=CASE WHEN p_kind='group' THEN project_budget_live.master_match_internal(p_extras) ELSE '{"matched":{"plan":0,"actual":0},"matchedIds":[],"unresolved":[]}'::jsonb END;
 WITH r AS MATERIALIZED (
  SELECT x->'m' m,x->'o' o,(x->'m'->>'id')::uuid id FROM jsonb_array_elements(scope_records) x
 ), weights AS MATERIALIZED (
  SELECT w.* FROM project_budget_live.report_finance_weights w JOIN r ON r.id=w.budget_id WHERE p_projected
 ), bases AS (
  SELECT budget_id,lane,coalesce(sum(cents) FILTER(WHERE category<>'administrative'),0) base,coalesce(sum(cents),0) all_cost FROM weights GROUP BY budget_id,lane
 ), charges AS MATERIALIZED (
  SELECT b.budget_id,b.lane,b.all_cost,f.start_date,f.cost
  FROM bases b JOIN r ON r.id=b.budget_id CROSS JOIN LATERAL project_budget_live.report_financing_schedule(r.o,'actual',b.base,p_asof) f
  WHERE b.lane='actual' AND b.all_cost<>0 AND f.cost<>0 AND f.start_date BETWEEN p_from AND p_to
   AND project_budget_live.num(coalesce(nullif(r.o->'rates'->'actual'->>'finance',''),r.o->'rates'->'plan'->>'finance'))>0
  UNION ALL SELECT b.budget_id,b.lane,b.all_cost,f.start_date,f.cost FROM bases b JOIN project_budget_live.report_plan_finance_charges f USING(budget_id)
  WHERE b.lane='plan' AND b.all_cost<>0 AND f.start_date BETWEEN p_from AND p_to
 ), allocated AS (
  SELECT c.budget_id,c.lane,w.department,w.position,c.start_date,
    project_budget_live.report_js_round(c.cost::double precision*sum(w.cents) OVER(PARTITION BY c.budget_id,c.lane,c.start_date ORDER BY w.position ROWS UNBOUNDED PRECEDING)::double precision/c.all_cost::double precision) v
  FROM charges c JOIN weights w USING(budget_id,lane) WHERE p_kind='department'
 ), derived AS (
  SELECT budget_id,lane,department,start_date,v-lag(v,1,0::numeric) OVER(PARTITION BY budget_id,lane,start_date ORDER BY position) amount FROM allocated
 ), raw_lines AS (
  SELECT r.id,l.lane,l.category,l.department,l.month,l.start_date,l.last_date,l.pattern,l.cents
  FROM r JOIN project_budget_live.report_static_lines l ON l.budget_id=r.id WHERE p_projected AND l.month BETWEEN date_trunc('month',p_from::timestamp)::date AND date_trunc('month',p_to::timestamp)::date
  UNION ALL SELECT c.budget_id,c.lane,'finance','',date_trunc('month',c.start_date::timestamp)::date,c.start_date,c.start_date,'',c.cost FROM charges c WHERE p_kind<>'department'
  UNION ALL SELECT d.budget_id,d.lane,'finance',d.department,date_trunc('month',d.start_date::timestamp)::date,d.start_date,d.start_date,'',d.amount FROM derived d WHERE d.amount<>0
  UNION ALL SELECT r.id,lane,l.category,l.department,l.month,l.start_date,l.last_date,l.pattern,l.cents
   FROM r CROSS JOIN unnest(ARRAY['plan','actual']) lane CROSS JOIN LATERAL project_budget_live.report_cost_lines(r.o,lane,p_keys,p_asof) l WHERE NOT p_projected
 ), lines AS (
  SELECT l.category,l.lane,l.department,
    CASE WHEN p_kind='department' THEN coalesce((SELECT CASE WHEN count(*)=1 THEN max(d->>'id') END FROM jsonb_array_elements(p_departments) d
     WHERE d->>'companyId'=r.m->>'companyId' AND lower(btrim(d->>'name'))=lower(btrim(l.department)) AND r.m->'departmentIds'?(d->>'id')),
     CASE WHEN nullif(btrim(l.department),'') IS NULL AND jsonb_array_length(r.m->'departmentIds')=1 THEN r.m->'departmentIds'->>0 END) END department_id,
    CASE WHEN l.start_date>=p_from AND l.last_date<=p_to THEN l.cents ELSE project_budget_live.report_filtered_cents(l.cents,l.start_date,l.last_date,l.pattern,p_from,p_to) END amount
  FROM raw_lines l JOIN r ON r.id=l.id
 ), included AS (
  SELECT * FROM lines WHERE amount<>0 AND(p_kind<>'department' OR department_id=p_scope->>'departmentId')
 ), categories AS (
  SELECT category,coalesce(sum(amount) FILTER(WHERE lane='plan'),0) plan,coalesce(sum(amount) FILTER(WHERE lane='actual'),0) actual
  FROM included GROUP BY category
 ), costs AS (
  SELECT coalesce(jsonb_object_agg(category,jsonb_build_object('plan',plan,'actual',actual)) FILTER(WHERE category NOT IN('admin','finance','reserve')),'{}') costs,
   coalesce(jsonb_object_agg(category,jsonb_build_object('plan',plan,'actual',actual)) FILTER(WHERE category IN('admin','finance','reserve')),'{}') computed,
   coalesce(sum(plan) FILTER(WHERE category NOT IN('admin','finance','reserve')),0) project_plan,
   coalesce(sum(actual) FILTER(WHERE category NOT IN('admin','finance','reserve')),0) project_actual,
   coalesce(sum(plan) FILTER(WHERE category IN('admin','finance','reserve')),0) allocation_plan,
   coalesce(sum(actual) FILTER(WHERE category IN('admin','finance','reserve')),0) allocation_actual FROM categories
 ), extra AS (
  SELECT e, (e->>'cents')::numeric cents FROM jsonb_array_elements(p_extras) e WHERE NOT(internal->'matchedIds'?(e->>'id'))
 ), extra_cats AS (
  SELECT CASE WHEN nullif(e->>'departmentId','') IS NULL THEN 'common:' ELSE 'department:' END||(e->>'category') category,
   coalesce(sum(cents) FILTER(WHERE e->>'lane'='plan'),0) plan,coalesce(sum(cents) FILTER(WHERE e->>'lane'='actual'),0) actual
  FROM extra WHERE e->>'direction'='cost' GROUP BY 1
 ), ex AS (
  SELECT coalesce(jsonb_object_agg(category,jsonb_build_object('plan',plan,'actual',actual)),'{}') extras,
   coalesce(sum(plan),0) overhead_plan,coalesce(sum(actual),0) overhead_actual FROM extra_cats
 ), income AS (
  SELECT coalesce(sum(cents) FILTER(WHERE e->>'lane'='plan'),0) plan,coalesce(sum(cents) FILTER(WHERE e->>'lane'='actual'),0) actual FROM extra WHERE e->>'direction'='income'
 ), total AS (
  SELECT c.*,ex.*,income.plan income_plan,income.actual income_actual,
   project_plan+CASE WHEN p_kind='project' THEN allocation_plan ELSE overhead_plan END total_plan,
   project_actual+CASE WHEN p_kind='project' THEN allocation_actual ELSE overhead_actual END total_actual,
   (revenue->'financial'->>'invoicePlan')::numeric+income.plan sales_plan,
   (revenue->'financial'->>'invoiceActual')::numeric+income.actual sales_actual
  FROM costs c CROSS JOIN ex CROSS JOIN income
 )
 SELECT jsonb_build_object(
  'records',jsonb_array_length(scope_records),
  'actualCount',(SELECT count(*) FROM r WHERE EXISTS(SELECT FROM jsonb_each(coalesce(r.o->'data'->'actual','{}')) e WHERE jsonb_typeof(e.value)='array' AND jsonb_array_length(e.value)>0)),
  'costs',costs,'computed',computed,'extras',extras,
  'project',jsonb_build_object('plan',project_plan,'actual',project_actual),
  'allocations',jsonb_build_object('plan',allocation_plan,'actual',allocation_actual),
  'overhead',jsonb_build_object('plan',overhead_plan,'actual',overhead_actual),
  'extraIncome',jsonb_build_object('plan',income_plan,'actual',income_actual),
  'total',jsonb_build_object('plan',total_plan,'actual',total_actual),
  'sales',jsonb_build_object('plan',sales_plan,'actual',sales_actual),
  'profit',jsonb_build_object('plan',sales_plan-total_plan,'actual',sales_actual-total_actual),
  'internal',internal,'revenue',revenue,
  'unassigned',(SELECT jsonb_build_object('plan',coalesce(sum(amount) FILTER(WHERE lane='plan'),0),'actual',coalesce(sum(amount) FILTER(WHERE lane='actual'),0)) FROM lines WHERE p_kind='department' AND department_id IS NULL)
 ) INTO result FROM total;
 IF (result->'unassigned'->>'plan')::numeric<>0 OR (result->'unassigned'->>'actual')::numeric<>0 THEN
  warnings:=array_append(warnings,'Some old cost lines do not resolve to a canonical department; omitted from this department.');
 END IF;
 IF p_kind<>'project' THEN
  IF jsonb_array_length(p_extras)=0 THEN warnings:=array_append(warnings,'No non-project expense schedule entered; overhead is unknown, not confirmed zero.');
  ELSIF NOT EXISTS(SELECT FROM jsonb_array_elements(p_extras) e WHERE e->>'lane'='plan') OR NOT EXISTS(SELECT FROM jsonb_array_elements(p_extras) e WHERE e->>'lane'='actual') THEN
   warnings:=array_append(warnings,'Non-project estimated or actual expense coverage is missing.');
  END IF;
 END IF;
 IF p_kind='company' AND EXISTS(SELECT FROM jsonb_array_elements(p_companies) c WHERE p_scope->'companyIds'?(c->>'id') AND NOT(c->>'companyComplete')::boolean) THEN
  warnings:=array_append(warnings,'Partial company report scope. Common overhead and company-wide totals are unavailable.');
 END IF;
 IF p_kind='department' AND NOT coalesce((p_scope->>'companyComplete')::boolean,false) THEN
  warnings:=array_append(warnings,'Authorized department report only. Company-wide completeness cannot be verified.');
 END IF;
 IF p_kind='group' THEN
  IF jsonb_array_length(p_scope->'companyIds')<2 THEN warnings:=array_append(warnings,'Only one or no fully report-authorized company is available.');END IF;
  IF jsonb_array_length(internal->'unresolved')>0 THEN warnings:=array_append(warnings,jsonb_array_length(internal->'unresolved')||' internal schedule entries have no matching reciprocal record. They remain included.');END IF;
  warnings:=array_append(warnings,'Only explicitly matched non-project internal items are eliminated; unclassified project intercompany transactions cannot be eliminated.');
 END IF;
 IF jsonb_array_length(revenue->'unallocated')>0 THEN warnings:=array_append(warnings,jsonb_array_length(revenue->'unallocated')||' billing schedules cannot be safely consolidated; excluded from known billing.');END IF;
 IF jsonb_array_length(revenue->'headerUnknown')>0 THEN warnings:=array_append(warnings,jsonb_array_length(revenue->'headerUnknown')||' contract values are missing, conflicting, or unresolved.');END IF;
 IF (result->>'actualCount')::int=0 AND (result->>'records')::int>0 THEN warnings:=array_append(warnings,'No project actuals entered; zeros are recorded amounts, not evidence that no costs occurred.'); END IF;
 RETURN result||jsonb_build_object('unknown',warnings);
END $$;
REVOKE ALL ON FUNCTION project_budget_live.master_projected_model(text,jsonb,jsonb,jsonb,jsonb,jsonb,text[],date,date,date,boolean) FROM PUBLIC,anon,authenticated;

-- Explicit ICU en-US comparator (production PostgreSQL has en-US-x-icu).
-- Existing JS uses localeCompare without specifying locale; actual current
-- department names reconcile, but differing client locale/ICU versions may
-- allocate one cent differently. Do not deploy before approving explicit
-- shared ordering and running a real browser parity check.
CREATE FUNCTION project_budget_live.report_participant_order(p_doc jsonb,p_keys text[]) RETURNS text[]
LANGUAGE plpgsql STABLE SET search_path='' AS $$
DECLARE ordered text[];
BEGIN
 IF NOT EXISTS(SELECT FROM pg_catalog.pg_collation WHERE collname='en-US-x-icu' AND collprovider='i') THEN
  RAISE EXCEPTION 'Required ICU en-US collation unavailable';
 END IF;
 EXECUTE $q$
 WITH keys AS (
  SELECT DISTINCT project_budget_live.report_norm(v) k FROM (
    SELECT $1->>'department' v UNION ALL SELECT x.value FROM jsonb_array_elements_text(coalesce($1->'allocationDepartments','[]')) x
    UNION ALL SELECT r->>'department' FROM unnest(ARRAY['plan','actual']) l CROSS JOIN unnest($2) k
     CROSS JOIN LATERAL jsonb_array_elements(coalesce($1->'data'->l->k,'[]')) r
   ) s WHERE btrim(coalesce(v,''))<>'')
 SELECT coalesce(array_agg(k ORDER BY k COLLATE pg_catalog."en-US-x-icu",k COLLATE pg_catalog."C"),ARRAY[]::text[]) FROM keys
 $q$ INTO ordered USING p_doc,p_keys;
 RETURN ordered;
END $$;

CREATE FUNCTION project_budget_live.report_participants_map(p_records jsonb,p_keys text[]) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path='' AS $$
DECLARE ordered jsonb;
BEGIN
 IF NOT EXISTS(SELECT FROM pg_catalog.pg_collation WHERE collname='en-US-x-icu' AND collprovider='i') THEN
  RAISE EXCEPTION 'Required ICU en-US collation unavailable';
 END IF;
 EXECUTE $q$
 WITH records AS MATERIALIZED (
  SELECT r->'o' o,r->'o'->>'id' id FROM jsonb_array_elements($1) r
 ), keys AS (
  SELECT DISTINCT r.id,project_budget_live.report_norm(v) k FROM records r CROSS JOIN LATERAL (
    SELECT r.o->>'department' v UNION ALL SELECT x.value FROM jsonb_array_elements_text(coalesce(r.o->'allocationDepartments','[]')) x
    UNION ALL SELECT l2->>'department' FROM unnest(ARRAY['plan','actual']) lane CROSS JOIN unnest($2) k
     CROSS JOIN LATERAL jsonb_array_elements(coalesce(r.o->'data'->lane->k,'[]')) l2
   ) s WHERE btrim(coalesce(v,''))<>''
 ), groups AS (SELECT id,array_agg(k ORDER BY k COLLATE pg_catalog."en-US-x-icu",k COLLATE pg_catalog."C") k FROM keys GROUP BY id)
 SELECT coalesce(jsonb_object_agg(r.id,to_jsonb(coalesce(g.k,ARRAY[]::text[]))),'{}') FROM records r LEFT JOIN groups g USING(id)
 $q$ INTO ordered USING p_records,p_keys;
 RETURN ordered;
END $$;
REVOKE ALL ON FUNCTION project_budget_live.report_participants_map(jsonb,text[]) FROM PUBLIC,anon,authenticated;

CREATE FUNCTION project_budget_live.master_projected_scope_report(p_year int,p_month int,p_kind text,p_selection text,p_company uuid,p_department bigint,p_approved_only boolean,p_asof date,p_monthly boolean DEFAULT false)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path='' AS $$
DECLARE ctx jsonb; scoped jsonb; records jsonb; companies jsonb; extras jsonb; participants jsonb; keys text[]; period_start date; period_end date; model jsonb; m jsonb; monthly jsonb; i int;
BEGIN
 IF p_year IS NULL OR p_year NOT BETWEEN 2000 AND 2200 OR p_month IS NULL OR p_month NOT BETWEEN 0 AND 12 OR p_asof IS NULL OR NOT isfinite(p_asof)
 OR p_kind IS NULL OR p_kind NOT IN('project','department','company','group') OR p_approved_only IS NULL THEN RAISE EXCEPTION 'Invalid master report arguments';END IF;
 ctx:=public.project_budget_master_rollup_workspace(p_year); -- identity/MFA and report grants
 period_start:=make_date(p_year,CASE WHEN p_month=0 THEN 1 ELSE p_month END,1);
 period_end:=CASE WHEN p_month=0 THEN make_date(p_year,12,31) ELSE (period_start+interval '1 month -1 day')::date END;
 IF p_kind='department' THEN
  scoped:=project_budget_live.master_department_scope(p_year,p_company,p_department,p_approved_only)||jsonb_build_object('departmentId',p_department::text);
  companies:=jsonb_build_array(p_company);
 ELSE
  records:=project_budget_live.master_reference_scope(p_year,p_kind,p_selection,p_approved_only);
  SELECT coalesce(jsonb_agg(c->>'id' ORDER BY c->>'id'),'[]') INTO companies FROM jsonb_array_elements(ctx->'companies') c
   WHERE CASE p_kind WHEN 'group' THEN(c->>'companyComplete')::boolean WHEN 'company' THEN c->>'id'=p_selection ELSE EXISTS(SELECT FROM jsonb_array_elements(records) r WHERE r->'m'->>'companyId'=c->>'id') END;
  scoped:=jsonb_build_object('records',records);
 END IF;
 scoped:=scoped||jsonb_build_object('companyIds',companies);
 -- The union's custom keys retain company catalog order. Custom identifiers
 -- are globally unique; relative order within each company is preserved.
 SELECT ARRAY['materials','labor','equipment','services','contract','assets','supplies','administrative']||
 ARRAY(SELECT k FROM(
 SELECT DISTINCT ON(k) k,c.ord co,kord FROM jsonb_array_elements(companies) WITH ORDINALITY c(id,ord)
 CROSS JOIN LATERAL unnest(project_budget_live.report_catalog_keys((c.id#>>'{}')::uuid)) WITH ORDINALITY k(k,kord)
 WHERE k~'^custom_(amount|quantity)_[0-9a-f]{32}$' ORDER BY k,c.ord,kord) z ORDER BY co,kord) INTO keys;
 IF p_kind='department' THEN
  participants:=project_budget_live.report_participants_map(scoped->'records',keys);
 ELSE participants:='{}';END IF;
 SELECT coalesce(jsonb_agg(e),'[]') INTO extras FROM jsonb_array_elements(ctx->'extras') e
 WHERE p_kind<>'project' AND companies?(e->>'companyId') AND CASE p_kind
 WHEN 'department' THEN e->>'departmentId'=p_department::text
 WHEN 'company' THEN EXISTS(SELECT FROM jsonb_array_elements(ctx->'companies') c WHERE c->>'id'=p_selection AND(c->>'companyComplete')::boolean)
 ELSE true END;
 -- Every selected source has current version and catalog projection checked
 -- in the model's projected path. Also reject stale revenue-only copies.
 IF EXISTS(WITH catalogs AS MATERIALIZED (
   SELECT c.id#>>'{}' company_id,project_budget_live.report_catalog_keys((c.id#>>'{}')::uuid) keys
   FROM jsonb_array_elements(companies) c(id)
  )
  SELECT FROM jsonb_array_elements(scoped->'records') r
  LEFT JOIN catalogs c ON c.company_id=r->'m'->>'companyId'
  LEFT JOIN project_budget_live.report_projection_state s ON s.budget_id=(r->'m'->>'id')::uuid AND s.version=(r->'m'->>'version')::int
  WHERE s.budget_id IS NULL OR c.keys IS NULL OR s.catalog_keys IS DISTINCT FROM project_budget_live.report_filter_used_keys(c.keys,s.catalog_keys)) THEN
  RAISE EXCEPTION 'Budget projection is stale or incomplete. If used categories were reordered, rebuild the affected projection before reviewing totals.' USING ERRCODE='40001';
 END IF;
 model:=project_budget_live.master_projected_model(p_kind,scoped,ctx->'companies',ctx->'departments',extras,participants,keys,period_start,period_end,p_asof,true);
 IF NOT p_monthly THEN RETURN model;END IF;
 monthly:='[]';
 FOR i IN 1..12 LOOP
  m:=project_budget_live.master_projected_model(p_kind,scoped,ctx->'companies',ctx->'departments',extras,participants,keys,make_date(p_year,i,1),(make_date(p_year,i,1)+interval '1 month -1 day')::date,p_asof,true);
  monthly:=monthly||jsonb_build_array(jsonb_build_object('month',to_char(make_date(p_year,i,1),'YYYY-MM'),'costs',m->'total','billing',m->'sales',
    'collections',jsonb_build_object('plan',m->'revenue'->'financial'->'expect','actual',m->'revenue'->'financial'->'received'),'internal',m->'internal'->'matched'));
 END LOOP;
 RETURN jsonb_build_object('model',model,'monthly',monthly);
END $$;
REVOKE ALL ON FUNCTION project_budget_live.report_participant_order(jsonb,text[]),project_budget_live.master_projected_scope_report(int,int,text,text,uuid,bigint,boolean,date,boolean) FROM PUBLIC,anon,authenticated;

-- Isolated candidate API. Depends on tested private projection proofs.
-- Do not deploy the preceding experimental migrations wholesale; consolidate
-- them and rehearse actual authenticated workload and locale before release.
CREATE FUNCTION public.project_budget_master_report_options(p_year int,p_kind text,p_approved_only boolean,p_search text DEFAULT '',p_after text DEFAULT NULL,p_expense_after uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE ctx jsonb; result jsonb; expenses jsonb; selection_rows jsonb; after_key text; expense_key uuid; allowed text[];
BEGIN
 IF p_year IS NULL OR p_year NOT BETWEEN 2000 AND 2200 OR p_kind IS NULL OR p_kind NOT IN('project','department','company','group') OR p_approved_only IS NULL OR length(coalesce(p_search,''))>150 THEN
 RAISE EXCEPTION 'Invalid Master Budget options';END IF;
 PERFORM budget_v2.require_operations_identity();
 PERFORM project_budget_live.workflow_actor_session();
 IF auth.jwt()->>'aal' IS DISTINCT FROM 'aal2' THEN RAISE EXCEPTION 'Verified identity required' USING ERRCODE='42501';END IF;
 ctx:=public.project_budget_master_rollup_workspace(p_year); -- centralized identity, AAL2, per-scope report kinds
 SELECT ARRAY(SELECT DISTINCT k FROM jsonb_array_elements(ctx->'companies') c CROSS JOIN LATERAL jsonb_array_elements_text(c->'reportKinds') k WHERE k IN('project','department','company')) INTO allowed;
 IF EXISTS(SELECT FROM jsonb_array_elements(ctx->'companies') c WHERE(c->>'companyComplete')::boolean) THEN allowed:=allowed||ARRAY['group'];END IF;
 IF NOT p_kind=ANY(allowed) THEN
  RETURN jsonb_build_object('allowedKinds',to_jsonb(allowed),'options','[]'::jsonb,'after',NULL,'companies',ctx->'companies','departments',ctx->'departments','extras','[]'::jsonb,'expenseAfter',NULL);
 END IF;
 WITH candidates AS (
  SELECT c->>'id' key,c->>'name' label,c->>'id' company_id,NULL::text department_id FROM jsonb_array_elements(ctx->'companies') c WHERE p_kind='company' AND c->'reportKinds'?'company'
  UNION ALL SELECT (d->>'companyId')||'/'||(d->>'id'),(c->>'name')||' · '||(d->>'name'),d->>'companyId',d->>'id'
  FROM jsonb_array_elements(ctx->'departments') d JOIN LATERAL jsonb_array_elements(ctx->'companies') c ON c->>'id'=d->>'companyId'
  WHERE p_kind='department' AND d->'reportKinds'?'department'
  UNION ALL SELECT 'group','Authorized complete companies',NULL,NULL WHERE p_kind='group'
  UNION ALL SELECT CASE WHEN nullif(m->>'projectId','') IS NULL THEN 'budget:'||(m->>'id') ELSE 'project:'||(m->>'projectId') END,
   coalesce(m->>'project',b.document->>'project','Unregistered project')||' · '||coalesce(m->>'customer',b.document->>'customer','No customer'),NULL,NULL
  FROM jsonb_array_elements(ctx->'budgets') m JOIN project_budget_live.budgets b ON b.id=(m->>'id')::uuid AND b.version=(m->>'version')::int
  WHERE p_kind='project' AND m->'reportKinds'?'project' AND b.stage<>'archived' AND(NOT p_approved_only OR b.stage='approved')
 ), grouped AS (
  SELECT DISTINCT ON(key) * FROM candidates ORDER BY key,label
 ), paged AS MATERIALIZED (
  SELECT * FROM grouped WHERE(p_after IS NULL OR key COLLATE "C">p_after COLLATE "C")
    AND (coalesce(btrim(p_search),'')='' OR strpos(lower(label),lower(btrim(p_search)))>0 OR strpos(lower(key),lower(btrim(p_search)))>0)
  ORDER BY key COLLATE "C" LIMIT 51
 ), first50 AS (SELECT * FROM paged ORDER BY key COLLATE "C" LIMIT 50)
 SELECT coalesce(jsonb_agg(jsonb_build_object('key',key,'label',label,'companyId',company_id,'departmentId',department_id) ORDER BY key COLLATE "C"),'[]'),
  CASE WHEN (SELECT count(*) FROM paged)>50 THEN max(key COLLATE "C") END
 INTO selection_rows,after_key FROM first50;
 WITH paged AS MATERIALIZED (
  SELECT e FROM jsonb_array_elements(ctx->'extras') e WHERE (p_expense_after IS NULL OR(e->>'id')::uuid>p_expense_after)
   AND EXISTS(SELECT FROM jsonb_array_elements(ctx->'companies') c WHERE c->>'id'=e->>'companyId' AND(c->>'canManage')::boolean)
  ORDER BY(e->>'id')::uuid LIMIT 51
 ), first50 AS(SELECT e FROM paged ORDER BY(e->>'id')::uuid LIMIT 50)
 SELECT coalesce(jsonb_agg(e ORDER BY e->>'month',e->>'id'),'[]'),
 CASE WHEN(SELECT count(*) FROM paged)>50 THEN (max(e->>'id'))::uuid END INTO expenses,expense_key FROM first50;
 RETURN jsonb_build_object('allowedKinds',to_jsonb(allowed),'options',selection_rows,'after',after_key,'companies',ctx->'companies','departments',ctx->'departments','extras',expenses,'expenseAfter',expense_key);
END $$;

CREATE FUNCTION public.project_budget_master_report(p_year int,p_month int,p_kind text,p_selection text,p_company uuid DEFAULT NULL,p_department bigint DEFAULT NULL,p_approved_only boolean DEFAULT true,p_monthly boolean DEFAULT false)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE asof date:=(statement_timestamp() AT TIME ZONE 'Asia/Riyadh')::date; model jsonb; monthly jsonb; m jsonb; i int;
BEGIN
 PERFORM budget_v2.require_operations_identity();
 PERFORM project_budget_live.workflow_actor_session();
 IF auth.jwt()->>'aal' IS DISTINCT FROM 'aal2' THEN RAISE EXCEPTION 'Verified identity required' USING ERRCODE='42501';END IF;
 IF p_monthly IS NULL OR nullif(p_selection,'') IS NULL OR(p_kind='department' AND p_selection IS DISTINCT FROM(p_company::text||'/'||p_department::text)) THEN RAISE EXCEPTION 'Invalid report selection';END IF;
 m:=project_budget_live.master_projected_scope_report(p_year,p_month,p_kind,p_selection,p_company,p_department,p_approved_only,asof,p_monthly);
 IF p_monthly THEN model:=m->'model';monthly:=m->'monthly';ELSE model:=m;END IF;
 -- No source document IDs, internal counterpart IDs or conflicting references
 -- are returned to the browser. Coverage warning counts are preserved.
 model:=model-'internal'-'revenue'||jsonb_build_object('internal',jsonb_build_object('matched',model->'internal'->'matched'),
  'revenue',jsonb_build_object('financial',model->'revenue'->'financial','contractKnown',model->'revenue'->'contractKnown'));
 RETURN jsonb_build_object('model',model,'monthly',monthly,'asOf',asof);
END $$;
REVOKE ALL ON FUNCTION public.project_budget_master_report_options(int,text,boolean,text,text,uuid),public.project_budget_master_report(int,int,text,text,uuid,bigint,boolean,boolean) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.project_budget_master_report_options(int,text,boolean,text,text,uuid),public.project_budget_master_report(int,int,text,text,uuid,bigint,boolean,boolean) TO authenticated;

-- Explicit bounded repair for authorized Budget Finance Managers only.
-- Does not modify original budget documents, approvals or versions.
CREATE FUNCTION public.project_budget_reproject_changed_categories(p_company uuid,p_after uuid DEFAULT NULL,p_limit int DEFAULT 25)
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
  FROM project_budget_live.budgets b LEFT JOIN project_budget_live.report_projection_state s ON s.budget_id=b.id
  WHERE b.workflow_company_id=p_company AND b.stage<>'archived' AND(p_after IS NULL OR b.id>p_after)
   AND(s.budget_id IS NULL OR s.version<>b.version OR s.catalog_keys IS DISTINCT FROM project_budget_live.report_filter_used_keys(keys,s.catalog_keys))
  ORDER BY b.id LIMIT p_limit FOR UPDATE OF b
 LOOP
  PERFORM project_budget_live.refresh_report_projection(current_row.id,current_row.version,current_row.workflow_company_id,current_row.document);
  repaired:=repaired+1;last_id:=current_row.id;
 END LOOP;
 SELECT EXISTS(SELECT FROM project_budget_live.budgets b LEFT JOIN project_budget_live.report_projection_state s ON s.budget_id=b.id
  WHERE b.workflow_company_id=p_company AND b.stage<>'archived' AND(last_id IS NOT NULL AND b.id>last_id)
  AND(s.budget_id IS NULL OR s.version<>b.version OR s.catalog_keys IS DISTINCT FROM project_budget_live.report_filter_used_keys(keys,s.catalog_keys))) INTO more;
 RETURN jsonb_build_object('repaired',repaired,'after',CASE WHEN more THEN last_id END,'hasMore',more);
END $$;
REVOKE ALL ON FUNCTION public.project_budget_reproject_changed_categories(uuid,uuid,int) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.project_budget_reproject_changed_categories(uuid,uuid,int) TO authenticated;
