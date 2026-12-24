-- Candidate: versioned project phase validation, independent actual progress/payments.
-- No migration of existing budgets, no change to public grants or existing role definitions.
CREATE OR REPLACE FUNCTION project_budget_live.validate_phase_payments(phases text[], rows jsonb)
RETURNS void LANGUAGE plpgsql SET search_path='' AS $$
DECLARE r jsonb; refs text[]:='{}'; ref text;
BEGIN
 IF jsonb_typeof(rows) IS DISTINCT FROM 'array' OR jsonb_array_length(rows)>500 THEN RAISE EXCEPTION 'Invalid project payment schedule'; END IF;
 FOR r IN SELECT value FROM jsonb_array_elements(rows) LOOP
  ref:=lower(btrim(coalesce(r->>'ref','')));
  IF ref='' OR length(ref)>120 OR ref=ANY(refs) OR NOT coalesce((r->>'phaseId')=ANY(phases),false)
    OR project_budget_live.dt(r->>'date') IS NULL OR project_budget_live.num(r->>'amount')<=0 OR length(coalesce(r->>'description',''))>300 THEN
   RAISE EXCEPTION 'Each payment requires a unique reference, phase, date and positive amount';
  END IF;
  refs:=array_append(refs,ref);
 END LOOP;
END $$;
CREATE OR REPLACE FUNCTION project_budget_live.validate_phase_document(doc jsonb, strict boolean)
RETURNS void LANGUAGE plpgsql SET search_path='' AS $$
DECLARE l jsonb:=doc->'projectLifecycle'; a jsonb:=coalesce(doc->'projectLifecycleActual','{}'); p jsonb; r jsonb; j record; ln text; kind text; typ text:=doc->>'type'; kinds text[]; models text[]; codes text[]:='{}'; names text[]:='{}'; used_kinds text[]:='{}'; ref text; nm text; st date; en date; ps date; pe date; pct numeric:=0; q numeric; next_phase integer; start_mode text; revenue_mode text;
BEGIN
 IF l IS NULL THEN
  IF a<>'{}'::jsonb THEN RAISE EXCEPTION 'Actual phase activity requires a project definition'; END IF;
  RETURN;
 END IF;
 IF jsonb_typeof(l) IS DISTINCT FROM 'object' OR l->>'version' IS DISTINCT FROM '1' OR l->>'type' IS DISTINCT FROM typ OR jsonb_typeof(l->'phases') IS DISTINCT FROM 'array' OR jsonb_array_length(l->'phases')>50 THEN RAISE EXCEPTION 'Invalid project phase definition'; END IF;
 IF coalesce(l->>'nextPhase','') !~ '^[0-9]{1,4}$' THEN RAISE EXCEPTION 'Invalid phase sequence'; END IF;
 next_phase:=(l->>'nextPhase')::integer;IF next_phase NOT BETWEEN 1 AND 1000 THEN RAISE EXCEPTION 'Invalid phase sequence'; END IF;
 CASE typ
 WHEN 'Build & Operate / Monthly Rental' THEN kinds:=ARRAY['Foundation / construction','Operating','Handover'];models:=ARRAY['Monthly rental','Production quantity','Fixed + production','Milestone / mixed'];
 WHEN 'Industrial Construction & Fabrication' THEN kinds:=ARRAY['Construction / fabrication','Testing / acceptance','Handover'];models:=ARRAY['Milestones','Progress billing','Fixed lump sum','Mixed'];
 WHEN 'Local or Imported Supply' THEN kinds:=ARRAY['Procurement','Logistics / import','Delivery / acceptance'];models:=ARRAY['Delivery batches','Single delivery','Milestones','Mixed'];
 WHEN 'Technical Services' THEN kinds:=ARRAY['Mobilization','One-time service','Recurring service','Acceptance'];models:=ARRAY['One-time service','Recurring service','Milestones','Mixed'];
 ELSE RAISE EXCEPTION 'Unknown project type';
 END CASE;
 IF NOT coalesce((l->>'billingModel')=ANY(models),false) THEN RAISE EXCEPTION 'Invalid project billing structure'; END IF;
 IF typ='Local or Imported Supply' AND coalesce(l->>'mode','') NOT IN ('Local supply','Imported supply','Mixed supply') OR typ='Technical Services' AND coalesce(l->>'mode','') NOT IN ('One-time','Periodic') THEN RAISE EXCEPTION 'Select the project delivery or service mode'; END IF;
 IF length(coalesce(l->>'deliveryTerms',''))>1000 OR length(coalesce(l->>'acceptanceCriteria',''))>1000 OR octet_length(l::text)>200000 THEN RAISE EXCEPTION 'Project definition too large'; END IF;
 ps:=project_budget_live.dt(doc->>'projectStart');pe:=project_budget_live.dt(doc->>'projectEnd');
 FOR p IN SELECT value FROM jsonb_array_elements(l->'phases') LOOP
  ref:=p->>'code';nm:=lower(btrim(coalesce(p->>'name','')));kind:=p->>'kind';
  IF coalesce(ref,'') !~ '^P[0-9]{3}$' OR substring(ref,2)::integer>=next_phase OR ref=ANY(codes) OR nm='' OR length(nm)>100 OR nm=ANY(names) OR NOT coalesce(kind=ANY(kinds),false) THEN RAISE EXCEPTION 'Each phase needs a distinct code, name and type'; END IF;
  codes:=array_append(codes,ref);names:=array_append(names,nm);used_kinds:=array_append(used_kinds,kind);
  st:=project_budget_live.dt(p->>'start');en:=project_budget_live.dt(p->>'end');
  IF st>en OR st<ps OR en>pe OR strict AND (st IS NULL OR en IS NULL) THEN RAISE EXCEPTION 'Phase dates must be ordered and within project dates'; END IF;
  q:=project_budget_live.num(p->>'billingPct');IF q>100 THEN RAISE EXCEPTION 'Invalid phase invoice percentage'; END IF;pct:=pct+q;
  PERFORM project_budget_live.dt(p->>'invoiceDate');
  IF length(coalesce(p->>'deliverable',''))>1000 THEN RAISE EXCEPTION 'Phase deliverable too long'; END IF;
  IF strict AND typ='Build & Operate / Monthly Rental' THEN
   IF kind='Operating' AND (st<project_budget_live.dt(doc#>>'{rentalPlan,plannedStart}') OR en>project_budget_live.dt(doc#>>'{rentalPlan,end}')) THEN RAISE EXCEPTION 'Operating phase outside rental period'; END IF;
   IF kind='Foundation / construction' AND (doc#>>'{rentalPlan,startMode}'='Operate from start' OR st<project_budget_live.dt(doc#>>'{rentalPlan,setupStart}') OR en>=project_budget_live.dt(doc#>>'{rentalPlan,plannedStart}')) THEN RAISE EXCEPTION 'Setup must precede commissioning'; END IF;
  END IF;
 END LOOP;
 IF coalesce(l->>'retentionEnabled','') NOT IN ('Yes','No') OR l->>'retentionEnabled'='No' AND project_budget_live.num(doc->>'retentionPct')>0 OR strict AND l->>'retentionEnabled'='Yes' AND project_budget_live.num(doc->>'retentionPct')<=0 THEN RAISE EXCEPTION 'Complete retention percentage or select No'; END IF;
 IF pct>100 THEN RAISE EXCEPTION 'Phase billing percentages cannot exceed 100 percent'; END IF;
 IF nullif(l->>'contractQuantity','') IS NOT NULL AND project_budget_live.num(l->>'contractQuantity')<=0 THEN RAISE EXCEPTION 'Contracted quantity must be positive'; END IF;
 IF strict THEN
  IF ps IS NULL OR pe IS NULL OR project_budget_live.dt(doc->>'projectDelivery') IS NULL OR cardinality(codes)=0 OR btrim(coalesce(l->>'deliveryTerms',''))='' OR btrim(coalesce(l->>'acceptanceCriteria',''))='' THEN RAISE EXCEPTION 'Complete project dates, phases, delivery and acceptance before submission'; END IF;
  IF typ='Build & Operate / Monthly Rental' THEN
   start_mode:=doc#>>'{rentalPlan,startMode}';revenue_mode:=doc#>>'{rentalPlan,revenueMode}';
   IF start_mode IS NULL OR revenue_mode IS NULL OR NOT ('Operating'=ANY(used_kinds)) OR start_mode='Set up then operate' AND NOT ('Foundation / construction'=ANY(used_kinds)) THEN RAISE EXCEPTION 'Complete the rental operation and setup phases'; END IF;
   IF revenue_mode<>'Fixed monthly' AND (project_budget_live.num(l->>'contractQuantity')<=0 OR btrim(coalesce(l->>'unit',''))='' OR project_budget_live.num(doc#>>'{rentalPlan,forecast}')<=0) THEN RAISE EXCEPTION 'Contracted production quantity, unit and monthly forecast are required'; END IF;
  ELSIF typ='Industrial Construction & Fabrication' AND NOT ('Construction / fabrication'=ANY(used_kinds)) THEN RAISE EXCEPTION 'Define construction work phases';
  ELSIF typ='Local or Imported Supply' AND (NOT ('Procurement'=ANY(used_kinds)) OR NOT ('Delivery / acceptance'=ANY(used_kinds)) OR l->>'mode'<>'Local supply' AND (btrim(coalesce(l->>'origin',''))='' OR btrim(coalesce(l->>'incoterm',''))='')) THEN RAISE EXCEPTION 'Complete procurement, delivery, origin and import terms';
  ELSIF typ='Technical Services' AND (NOT ((CASE WHEN l->>'mode'='Periodic' THEN 'Recurring service' ELSE 'One-time service' END)=ANY(used_kinds)) OR l->>'mode'='Periodic' AND btrim(coalesce(l->>'frequency',''))='') THEN RAISE EXCEPTION 'Complete service phases and recurrence'; END IF;
 END IF;
 FOREACH ln IN ARRAY ARRAY['plan','actual'] LOOP
  FOR j IN SELECT key,value FROM jsonb_each(coalesce(doc->'data'->ln,'{}')) LOOP
   FOR r IN SELECT value FROM jsonb_array_elements(j.value) LOOP
    IF j.key='billing' AND coalesce(r->>'kind','') NOT IN ('Invoice','Issued invoice') THEN CONTINUE; END IF;
    IF NOT coalesce((r->>'phaseId')=ANY(codes),false) THEN RAISE EXCEPTION 'Each cost and regular invoice requires an existing execution phase'; END IF;
    IF j.key<>'billing' AND typ='Build & Operate / Monthly Rental' AND r->>'rentalPhase' IS DISTINCT FROM (SELECT CASE WHEN v->>'kind'='Foundation / construction' THEN 'Setup' ELSE 'Operations' END FROM jsonb_array_elements(l->'phases') v WHERE v->>'code'=r->>'phaseId') THEN RAISE EXCEPTION 'Rental stage does not match the execution phase'; END IF;
   END LOOP;
  END LOOP;
 END LOOP;
 PERFORM project_budget_live.validate_phase_payments(codes,coalesce(l->'payments','[]'));
 IF jsonb_typeof(a) IS DISTINCT FROM 'object' OR a-'payments'-'progress'<>'{}'::jsonb OR jsonb_typeof(coalesce(a->'progress','{}')) IS DISTINCT FROM 'object' THEN RAISE EXCEPTION 'Invalid actual project activity'; END IF;
 PERFORM project_budget_live.validate_phase_payments(codes,coalesce(a->'payments','[]'));
 FOR j IN SELECT key,value FROM jsonb_each(coalesce(a->'progress','{}')) LOOP
  r:=j.value;st:=project_budget_live.dt(r->>'start');en:=project_budget_live.dt(r->>'end');q:=project_budget_live.num(r->>'percent');
  IF NOT j.key=ANY(codes) OR jsonb_typeof(r) IS DISTINCT FROM 'object' OR r-'start'-'end'-'percent'<>'{}'::jsonb OR q>100 OR en IS NOT NULL AND (st IS NULL OR en<st OR q<>100) OR q>0 AND st IS NULL THEN RAISE EXCEPTION 'Invalid actual phase start, completion or progress'; END IF;
 END LOOP;
END $$;
CREATE OR REPLACE FUNCTION project_budget_live.guard_phase_document() RETURNS trigger LANGUAGE plpgsql SET search_path='' AS $$
BEGIN
 IF TG_OP='INSERT' THEN
  IF coalesce(NEW.document->'projectLifecycleActual','{}')<>'{}'::jsonb THEN RAISE EXCEPTION 'Create a plan without actual phase activity' USING ERRCODE='42501'; END IF;
 ELSE
  IF OLD.document ? 'projectLifecycle' AND NOT (NEW.document ? 'projectLifecycle') THEN RAISE EXCEPTION 'A phase-based definition cannot be removed'; END IF;
  IF OLD.stage='draft' AND NEW.document->'projectLifecycleActual' IS DISTINCT FROM OLD.document->'projectLifecycleActual' THEN RAISE EXCEPTION 'Use the separately assigned Actual Progress & Payments action' USING ERRCODE='42501'; END IF;
  IF OLD.stage<>'draft' AND NEW.document->'projectLifecycle' IS DISTINCT FROM OLD.document->'projectLifecycle' THEN RAISE EXCEPTION 'Approved project phases and payment plan are locked' USING ERRCODE='42501'; END IF;
 END IF;
 PERFORM project_budget_live.validate_phase_document(NEW.document,NEW.stage IN ('submitted','reviewed','procurement_reviewed','approved'));
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION project_budget_live.validate_phase_payments(text[],jsonb),project_budget_live.validate_phase_document(jsonb,boolean),project_budget_live.guard_phase_document() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER budget_phase_document_guard BEFORE INSERT OR UPDATE OF document,stage ON project_budget_live.budgets FOR EACH ROW EXECUTE FUNCTION project_budget_live.guard_phase_document();
-- Reuse the existing audited budget action, optimistic lock, company/department scope and actual entry permission.
DO $phase_action$
DECLARE definition text:=pg_get_functiondef('workspace_operations_impl.project_budget_action(uuid,integer,text,jsonb)'::regprocedure);
 needle text:=$needle$ IF p_action='save_actual_excel' THEN$needle$;
 replacement text:=$replace$ IF p_action='save_project_payments' THEN
  IF NOT has_record OR old.stage<>'approved' OR rights->'mayEditOtherActuals' IS DISTINCT FROM 'true'::jsonb OR old.document#>>'{projectLifecycle,version}' IS DISTINCT FROM '1' THEN
   RAISE EXCEPTION 'Actual progress and payment entry is not assigned for this approved budget' USING ERRCODE='42501';
  END IF;
  IF jsonb_typeof(p_payload) IS DISTINCT FROM 'object' OR p_payload-'payments'-'progress'<>'{}'::jsonb OR octet_length(p_payload::text)>300000 THEN
   RAISE EXCEPTION 'Only actual progress and payment entries are accepted' USING ERRCODE='22023';
  END IF;
  doc:=jsonb_set(old.document,'{projectLifecycleActual}',p_payload,true);
  PERFORM project_budget_live.validate_phase_document(doc,true);
  UPDATE project_budget_live.budgets SET document=doc,version=version+1,updated_at=clock_timestamp() WHERE id=p_id RETURNING * INTO saved;
 ELSIF p_action='save_actual_excel' THEN$replace$;
BEGIN
 IF position('save_project_payments' in definition)>0 OR (length(definition)-length(replace(definition,needle,'')))<>length(needle) THEN RAISE EXCEPTION 'Expected budget action branch not found exactly once'; END IF;
 EXECUTE replace(definition,needle,replacement);
END $phase_action$;

-- Bounded administrative dashboard: full-project direct costs grouped by legal
-- company, project type and phase type; existing Master Budget remains authoritative
-- for overhead allocations, consolidated contracts and intercompany eliminations.
CREATE TABLE project_budget_live.report_phase_totals(
 budget_id uuid NOT NULL REFERENCES project_budget_live.budgets(id) ON DELETE CASCADE,
 phase_code text NOT NULL, phase_kind text NOT NULL, project_type text NOT NULL,
 plan_cents numeric(30,0) NOT NULL, actual_cents numeric(30,0) NOT NULL,
 planned_payment_cents numeric(30,0) NOT NULL, actual_payment_cents numeric(30,0) NOT NULL,
 started boolean NOT NULL, completed boolean NOT NULL,
 PRIMARY KEY(budget_id,phase_code)
);
ALTER TABLE project_budget_live.report_phase_totals ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON project_budget_live.report_phase_totals FROM PUBLIC,anon,authenticated;
CREATE FUNCTION project_budget_live.refresh_phase_totals(p_id uuid,p_doc jsonb)
RETURNS void LANGUAGE plpgsql SET search_path='' AS $$
BEGIN
 DELETE FROM project_budget_live.report_phase_totals WHERE budget_id=p_id;
 IF p_doc#>>'{projectLifecycle,version}' IS DISTINCT FROM '1' THEN RETURN; END IF;
 INSERT INTO project_budget_live.report_phase_totals
 WITH cost AS (
  SELECT r->>'phaseId' code,ln.lane,
   sum(project_budget_live.report_js_money(project_budget_live.report_raw_amount(c.key,r))) cents
  FROM unnest(ARRAY['plan','actual']) ln(lane)
  CROSS JOIN LATERAL jsonb_each(p_doc->'data'->ln.lane) c(key,value)
  CROSS JOIN LATERAL jsonb_array_elements(c.value) r
  WHERE c.key<>'billing' GROUP BY 1,2
 ), payment AS (
  SELECT r->>'phaseId' code,'plan' lane,sum(round(project_budget_live.num(r->>'amount')*100)) cents FROM jsonb_array_elements(coalesce(p_doc#>'{projectLifecycle,payments}','[]')) r GROUP BY 1
  UNION ALL
  SELECT r->>'phaseId','actual',sum(round(project_budget_live.num(r->>'amount')*100)) FROM jsonb_array_elements(coalesce(p_doc#>'{projectLifecycleActual,payments}','[]')) r GROUP BY 1
 )
 SELECT p_id,p->>'code',p->>'kind',p_doc->>'type',
 coalesce((SELECT cents FROM cost WHERE code=p->>'code' AND lane='plan'),0),
 coalesce((SELECT cents FROM cost WHERE code=p->>'code' AND lane='actual'),0),
 coalesce((SELECT cents FROM payment WHERE code=p->>'code' AND lane='plan'),0),
 coalesce((SELECT cents FROM payment WHERE code=p->>'code' AND lane='actual'),0),
 coalesce(nullif(p_doc->'projectLifecycleActual'->'progress'->(p->>'code')->>'start','') IS NOT NULL,false),
 coalesce(nullif(p_doc->'projectLifecycleActual'->'progress'->(p->>'code')->>'end','') IS NOT NULL,false)
 FROM jsonb_array_elements(p_doc#>'{projectLifecycle,phases}') p;
END $$;
CREATE FUNCTION project_budget_live.phase_totals_trigger() RETURNS trigger LANGUAGE plpgsql SET search_path='' AS $$
BEGIN PERFORM project_budget_live.refresh_phase_totals(NEW.id,NEW.document);RETURN NEW;END $$;
CREATE TRIGGER budget_phase_totals_refresh AFTER INSERT OR UPDATE OF document ON project_budget_live.budgets FOR EACH ROW EXECUTE FUNCTION project_budget_live.phase_totals_trigger();
DO $$DECLARE b record; BEGIN FOR b IN SELECT id,document FROM project_budget_live.budgets WHERE document#>>'{projectLifecycle,version}'='1' LOOP PERFORM project_budget_live.refresh_phase_totals(b.id,b.document);END LOOP;END$$;
REVOKE ALL ON FUNCTION project_budget_live.refresh_phase_totals(uuid,jsonb),project_budget_live.phase_totals_trigger() FROM PUBLIC,anon,authenticated;
CREATE FUNCTION public.project_budget_phase_portfolio(p_approved_only boolean DEFAULT true)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' SET jit=off AS $$
DECLARE result jsonb;
BEGIN
 PERFORM budget_v2.require_operations_identity();PERFORM project_budget_live.workflow_actor_session();
 IF NOT coalesce('company'=ANY(project_budget_live.available_report_kinds()),false) THEN RAISE EXCEPTION 'Company report permission required' USING ERRCODE='42501';END IF;
 WITH scope AS MATERIALIZED (SELECT * FROM project_budget_live.legacy_portfolio_scope('company',NULL,NULL,NULL)),
 filtered AS MATERIALIZED (SELECT s.budget_id,s.company_id FROM scope s JOIN project_budget_live.budgets b ON b.id=s.budget_id WHERE NOT coalesce(p_approved_only,true) OR b.stage='approved'),
 grouped AS (
 SELECT f.company_id,c.name company,t.project_type,t.phase_kind,count(*) phases,count(*) FILTER(WHERE started) started,count(*) FILTER(WHERE completed) completed,sum(plan_cents) estimated,sum(actual_cents) actual,sum(planned_payment_cents) planned_payments,sum(actual_payment_cents) actual_payments
 FROM filtered f JOIN project_budget_live.report_phase_totals t ON t.budget_id=f.budget_id JOIN pras_private.companies c ON c.id=f.company_id
 GROUP BY f.company_id,c.name,t.project_type,t.phase_kind
 )
 SELECT jsonb_build_object('rows',coalesce((SELECT jsonb_agg(to_jsonb(g) ORDER BY company_id,project_type,phase_kind) FROM grouped g),'[]'::jsonb),'budget_count',(SELECT count(DISTINCT t.budget_id) FROM filtered f JOIN project_budget_live.report_phase_totals t ON t.budget_id=f.budget_id)) INTO result;
 RETURN result;
END $$;
REVOKE ALL ON FUNCTION public.project_budget_phase_portfolio(boolean) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.project_budget_phase_portfolio(boolean) TO authenticated;
