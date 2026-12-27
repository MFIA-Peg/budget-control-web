-- Deployment-specific snapshot checks were performed against the private rollback checkpoint.
BEGIN;
LOCK TABLE project_budget_live.budgets, "budget_boq_private"."revision", "budget_boq_private"."po_phase_source", "budget_boq_private"."po_phase_quantity", "project_budget_live"."report_phase_totals", "budget_boq_private"."contract", "budget_boq_private"."line", "budget_boq_private"."allocation", "budget_boq_private"."bucket", "budget_boq_private"."work_item", "budget_boq_private"."entitlement", "budget_boq_private"."certificate", "budget_boq_private"."measurement_reviewer", "budget_boq_private"."invoice_reference", "budget_boq_private"."invoice_application", "budget_boq_private"."advance_invoice_reference", "budget_boq_private"."advance_invoice_allocation", "budget_boq_private"."invoice_recovery", "budget_boq_private"."audit_event", "budget_boq_private"."official_invoice_identity", "budget_boq_private"."advance_cash_basis", "budget_boq_private"."advance_cash_line", "budget_boq_private"."advance_receipt", "budget_boq_private"."advance_receipt_allocation", "budget_boq_private"."invoice_cash_basis", "budget_boq_private"."invoice_cash_line", "budget_boq_private"."receipt", "budget_boq_private"."receipt_allocation", "budget_boq_private"."budget_plan", "budget_boq_private"."source_invoice_sync", "budget_boq_private"."source_receipt_raw", "budget_boq_private"."source_receipt_split", "budget_boq_private"."source_manual_split", "budget_boq_private"."source_po_advance_sync", "budget_boq_private"."source_po_advance_raw", "budget_boq_private"."source_po_advance_split", "budget_boq_private"."source_po_advance_manual", "budget_boq_private"."official_source_refresh_state" IN ACCESS EXCLUSIVE MODE;
DO $check$ BEGIN
 IF EXISTS (SELECT FROM budget_boq_private.allocation) OR EXISTS (SELECT FROM budget_boq_private.bucket) OR EXISTS (SELECT FROM budget_boq_private.work_item) OR EXISTS (SELECT FROM budget_boq_private.certificate) OR EXISTS (SELECT FROM budget_boq_private.entitlement) THEN RAISE EXCEPTION 'Reconcile dependent quantity or financial records before retirement'; END IF;
 IF EXISTS(SELECT FROM project_budget_live.budgets WHERE stage<>'draft') OR EXISTS(SELECT FROM budget_boq_private.revision WHERE state<>'draft') THEN RAISE EXCEPTION 'Reconcile approved budgets and contract baselines before retirement'; END IF;
 IF EXISTS(SELECT FROM project_budget_live.budgets WHERE document ? 'boqPlan' OR coalesce(jsonb_array_length(document#>'{projectLifecycleActual,payments}'),0)>0 OR coalesce(document#>'{projectLifecycleActual,progress}','{}')<>'{}'::jsonb) THEN RAISE EXCEPTION 'Financial or progress links require reconciliation'; END IF;
 IF EXISTS(SELECT FROM project_budget_live.budgets b CROSS JOIN LATERAL jsonb_each(b.document->'data') lane CROSS JOIN LATERAL jsonb_each(lane.value) cat CROSS JOIN LATERAL jsonb_array_elements(cat.value) r WHERE nullif(r->>'phaseId','') IS NOT NULL OR r ?| ARRAY['poInvoiceItems','poRevisionId'] OR r->>'invoiceInputMode' IN ('PO Details','Contract Percentage','BOQ')) THEN RAISE EXCEPTION 'Existing invoice or cost has a link requiring reconciliation'; END IF;
END $check$;
DROP TRIGGER "budget_phase_document_guard" ON "project_budget_live"."budgets";
DROP TRIGGER "budget_phase_totals_refresh" ON "project_budget_live"."budgets";
DROP TRIGGER "boq_gate_budget_workflow" ON "project_budget_live"."budgets";
DROP TRIGGER "boq_projection_guard" ON "project_budget_live"."budgets";
DROP TRIGGER "protect_po_matrix_phases" ON "project_budget_live"."budgets";
DROP TRIGGER "validate_po_phase_executor" ON "project_budget_live"."budgets";
DROP TRIGGER "guard_po_executor_cost_rows" ON "project_budget_live"."budgets";
DROP TRIGGER "guard_expected_invoice_details" ON "project_budget_live"."budgets";
CREATE OR REPLACE FUNCTION project_budget_live.validate_project_definition(doc jsonb, strict boolean)
 RETURNS void LANGUAGE plpgsql SET search_path TO '' AS $function$
DECLARE l jsonb:=doc->'projectLifecycle'; a jsonb:=coalesce(doc->'projectLifecycleActual','{}'); r jsonb; j record; ln text; typ text:=doc->>'type'; models text[]; refs text[]; ref text; start_mode text; revenue_mode text; ps date; pe date;
BEGIN
 IF l IS NULL THEN IF a<>'{}'::jsonb THEN RAISE EXCEPTION 'Actual project payments require a project definition'; END IF; RETURN; END IF;
 IF jsonb_typeof(l) IS DISTINCT FROM 'object' OR l->>'version' IS DISTINCT FROM '1' OR l->>'type' IS DISTINCT FROM typ OR l ?| ARRAY['phases','nextPhase'] OR doc ? 'boqPlan' THEN RAISE EXCEPTION 'Invalid project definition'; END IF;
 CASE typ
 WHEN 'Build & Operate / Monthly Rental' THEN models:=ARRAY['Monthly rental','Production quantity','Fixed + production','Milestone / mixed'];
 WHEN 'Industrial Construction & Fabrication' THEN models:=ARRAY['Milestones','Progress billing','Fixed lump sum','Mixed'];
 WHEN 'Local or Imported Supply' THEN models:=ARRAY['Delivery batches','Single delivery','Milestones','Mixed'];
 WHEN 'Technical Services' THEN models:=ARRAY['One-time service','Recurring service','Milestones','Mixed'];
 ELSE RAISE EXCEPTION 'Unknown project type';
 END CASE;
 IF NOT coalesce((l->>'billingModel')=ANY(models),false) OR l->>'billingTiming' IS NOT NULL AND l->>'billingTiming' NOT IN ('Monthly / Periodic','Milestone / Progress') THEN RAISE EXCEPTION 'Invalid billing structure'; END IF;
 IF typ='Local or Imported Supply' AND coalesce(l->>'mode','') NOT IN ('Local supply','Imported supply','Mixed supply') OR typ='Technical Services' AND coalesce(l->>'mode','') NOT IN ('One-time','Periodic') THEN RAISE EXCEPTION 'Select project delivery or service mode'; END IF;
 IF length(coalesce(l->>'deliveryTerms',''))>1000 OR length(coalesce(l->>'acceptanceCriteria',''))>1000 OR octet_length(l::text)>200000 THEN RAISE EXCEPTION 'Project definition too large'; END IF;
 IF coalesce(l->>'retentionEnabled','') NOT IN ('Yes','No') OR l->>'retentionEnabled'='No' AND project_budget_live.num(doc->>'retentionPct')>0 OR strict AND l->>'retentionEnabled'='Yes' AND project_budget_live.num(doc->>'retentionPct')<=0 THEN RAISE EXCEPTION 'Complete retention percentage or select No'; END IF;
 IF nullif(l->>'contractQuantity','') IS NOT NULL AND project_budget_live.num(l->>'contractQuantity')<=0 THEN RAISE EXCEPTION 'Contracted quantity must be positive'; END IF;
 IF strict THEN
  ps:=project_budget_live.dt(doc->>'projectStart');pe:=project_budget_live.dt(doc->>'projectEnd');
  IF ps IS NULL OR pe IS NULL OR ps>pe OR project_budget_live.dt(doc->>'projectDelivery') IS NULL OR btrim(coalesce(l->>'deliveryTerms',''))='' OR btrim(coalesce(l->>'acceptanceCriteria',''))='' THEN RAISE EXCEPTION 'Complete project dates, delivery and acceptance before submission'; END IF;
  IF typ='Build & Operate / Monthly Rental' THEN
   start_mode:=doc#>>'{rentalPlan,startMode}';revenue_mode:=doc#>>'{rentalPlan,revenueMode}';
   IF start_mode IS NULL OR revenue_mode IS NULL THEN RAISE EXCEPTION 'Complete the rental contract'; END IF;
   IF revenue_mode<>'Fixed monthly' AND (project_budget_live.num(l->>'contractQuantity')<=0 OR btrim(coalesce(l->>'unit',''))='' OR project_budget_live.num(doc#>>'{rentalPlan,forecast}')<=0) THEN RAISE EXCEPTION 'Contracted production quantity, unit and monthly forecast are required'; END IF;
  ELSIF typ='Local or Imported Supply' AND l->>'mode'<>'Local supply' AND (btrim(coalesce(l->>'origin',''))='' OR btrim(coalesce(l->>'incoterm',''))='') THEN RAISE EXCEPTION 'Complete origin and import terms';
  ELSIF typ='Technical Services' AND l->>'mode'='Periodic' AND btrim(coalesce(l->>'frequency',''))='' THEN RAISE EXCEPTION 'Complete service recurrence'; END IF;
 END IF;
 FOREACH ln IN ARRAY ARRAY['plan','actual'] LOOP
  FOR j IN SELECT key,value FROM jsonb_each(coalesce(doc->'data'->ln,'{}')) LOOP
   FOR r IN SELECT value FROM jsonb_array_elements(j.value) LOOP
    IF r ?| ARRAY['phaseId','phaseCode','phaseIds','phaseAmounts','phaseForecast','poInvoiceItems','poRevisionId'] OR r->>'invoiceInputMode' IN ('PO Details','Contract Percentage','BOQ') THEN RAISE EXCEPTION 'Only direct project cost and invoice records are supported'; END IF;
    IF j.key<>'billing' AND typ='Build & Operate / Monthly Rental' AND coalesce(r->>'rentalPhase','') NOT IN ('Setup','Operations') THEN RAISE EXCEPTION 'Select setup or operations for each rental cost'; END IF;
   END LOOP;
  END LOOP;
 END LOOP;
 IF jsonb_typeof(a) IS DISTINCT FROM 'object' OR a-'payments'<>'{}'::jsonb THEN RAISE EXCEPTION 'Invalid actual payment schedule'; END IF;
 FOR j IN SELECT value FROM jsonb_array_elements(jsonb_build_array(coalesce(l->'payments','[]'),coalesce(a->'payments','[]'))) LOOP
  IF jsonb_typeof(j.value) IS DISTINCT FROM 'array' OR jsonb_array_length(j.value)>500 THEN RAISE EXCEPTION 'Invalid payment schedule'; END IF;
  refs:='{}';
  FOR r IN SELECT value FROM jsonb_array_elements(j.value) LOOP
   ref:=lower(trim(coalesce(r->>'ref','')));IF ref='' OR length(ref)>120 OR ref=ANY(refs) OR r ?| ARRAY['phaseId','phaseCode'] OR project_budget_live.dt(r->>'date') IS NULL OR project_budget_live.num(r->>'amount')<=0 THEN RAISE EXCEPTION 'Each payment needs a unique reference, date and positive amount'; END IF;refs:=array_append(refs,ref);
  END LOOP;
 END LOOP;
END $function$;

CREATE OR REPLACE FUNCTION project_budget_live.guard_project_definition()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
 IF TG_OP='INSERT' THEN
  IF coalesce(NEW.document->'projectLifecycleActual','{}')<>'{}'::jsonb THEN RAISE EXCEPTION 'Create a plan without actual payment activity' USING ERRCODE='42501'; END IF;
 ELSE
  IF OLD.document ? 'projectLifecycle' AND NOT (NEW.document ? 'projectLifecycle') THEN RAISE EXCEPTION 'A saved project definition cannot be removed'; END IF;
  IF OLD.stage='draft' AND NEW.document->'projectLifecycleActual' IS DISTINCT FROM OLD.document->'projectLifecycleActual' THEN RAISE EXCEPTION 'Use the separately assigned Actual Payments action' USING ERRCODE='42501'; END IF;
  IF OLD.stage<>'draft' AND NEW.document->'projectLifecycle' IS DISTINCT FROM OLD.document->'projectLifecycle' THEN RAISE EXCEPTION 'Approved project definition and payment plan are locked' USING ERRCODE='42501'; END IF;
 END IF;
 PERFORM project_budget_live.validate_project_definition(NEW.document,NEW.stage IN ('submitted','reviewed','procurement_reviewed','approved'));
 RETURN NEW;
END $function$
;
CREATE OR REPLACE FUNCTION project_budget_live.guard_project_billing()
 RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS $function$
DECLARE d jsonb:=new.document; rows jsonb:=coalesce(new.document#>'{data,plan,billing}','[]'); total numeric; advance numeric; cap numeric; po bigint; order_cap numeric; used numeric;
BEGIN
 IF d ? 'boqPlan' OR EXISTS(select from jsonb_array_elements(rows) x where x->>'invoiceInputMode' IN ('PO Details','Contract Percentage','BOQ') OR x ?| ARRAY['poInvoiceItems','poRevisionId','phaseId','phaseIds','phaseAmounts']) THEN RAISE EXCEPTION 'Only direct invoice forecasts are supported'; END IF;
 IF d->>'expectedBillingVersion' IS DISTINCT FROM '1' THEN RETURN new; END IF;
 IF d->>'commercialTermsVersion' IS DISTINCT FROM '1' OR jsonb_array_length(rows)>120 THEN RAISE EXCEPTION 'Expected billing requires contract terms and up to 120 invoices'; END IF;
 total:=coalesce((select sum(nullif(x->>'gross','')::numeric) from jsonb_array_elements(rows) x where x->>'kind'='Invoice'),0);
 advance:=coalesce((select sum(nullif(x->>'gross','')::numeric) from jsonb_array_elements(rows) x where x->>'kind'='Advance expected'),0);
 IF d->>'advanceTreatment'='Part of contract billing allocation' THEN total:=total+advance; END IF;
 cap:=nullif(d->>'projectValueBeforeVat','')::numeric;
 IF cap IS NULL OR cap<0 OR total>cap THEN RAISE EXCEPTION 'Expected invoices exceed budget contract allocation'; END IF;
 po:=coalesce(new.reference_order_id,new.source_order_id);
 IF po IS NULL THEN RETURN new; END IF;
 SELECT o.contract_value INTO order_cap FROM budget_v2.orders o WHERE o.id=po AND o.project_id=new.reference_project_id FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Client purchase order is outside the budget scope'; END IF;
 IF order_cap IS NULL OR order_cap<=0 THEN RETURN new; END IF;
 SELECT coalesce(sum(CASE WHEN x->>'kind'='Invoice' OR (x->>'kind'='Advance expected' AND b.document->>'advanceTreatment'='Part of contract billing allocation') THEN nullif(x->>'gross','')::numeric ELSE 0 END),0) INTO used FROM project_budget_live.budgets b CROSS JOIN LATERAL jsonb_array_elements(coalesce(b.document#>'{data,plan,billing}','[]')) x WHERE b.id<>new.id AND b.workflow_company_id=new.workflow_company_id AND b.reference_project_id=new.reference_project_id AND b.stage<>'archived' AND coalesce(b.reference_order_id,b.source_order_id)=po;
 IF used+total>order_cap THEN RAISE EXCEPTION 'Expected invoices across departments exceed the client PO value'; END IF;
 RETURN new;
END $function$;

CREATE OR REPLACE FUNCTION workspace_operations_impl.project_budget_action(p_id uuid, p_version integer, p_action text, p_payload jsonb DEFAULT NULL::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE old project_budget_live.budgets; saved project_budget_live.budgets; doc jsonb; o record; ids bigint[]; current_ids bigint[]; source_id bigint; po_key text; ref text;
 has_record boolean; rights jsonb; co_id uuid; owner_id bigint; independent boolean; reference_customer bigint; reference_project bigint; reference_order bigint; project_ref record; order_ref record;
BEGIN
 PERFORM project_budget_live.workflow_actor_session();
 SELECT * INTO old FROM project_budget_live.budgets b WHERE b.id=p_id FOR UPDATE;has_record:=FOUND;
 IF has_record THEN
  current_ids:=project_budget_live.effective(old.department_ids,old.source_order_id);
  rights:=project_budget_live.workflow_assignment_state(old);
  co_id:=old.workflow_company_id;owner_id:=old.workflow_owner_department_id;
  IF old.stage='archived' OR rights->'mayView' IS DISTINCT FROM 'true'::jsonb THEN RAISE EXCEPTION 'Budget is not available' USING ERRCODE='42501'; END IF;
  IF p_version IS DISTINCT FROM old.version THEN RAISE EXCEPTION 'This budget changed in another session. Reload before saving.' USING ERRCODE='40001'; END IF;
 ELSIF p_action IS DISTINCT FROM 'save' OR p_version IS DISTINCT FROM 0 THEN RAISE EXCEPTION 'Budget is not available' USING ERRCODE='42501';
 END IF;
 IF p_action='save_project_payments' THEN
  IF NOT has_record OR old.stage<>'approved' OR rights->'mayEditOtherActuals' IS DISTINCT FROM 'true'::jsonb OR old.document#>>'{projectLifecycle,version}' IS DISTINCT FROM '1' THEN
   RAISE EXCEPTION 'Actual payment entry is not assigned for this approved budget' USING ERRCODE='42501';
  END IF;
  IF jsonb_typeof(p_payload) IS DISTINCT FROM 'object' OR p_payload-'payments'<>'{}'::jsonb OR octet_length(p_payload::text)>300000 THEN
   RAISE EXCEPTION 'Only actual payment entries are accepted' USING ERRCODE='22023';
  END IF;
  doc:=jsonb_set(old.document,'{projectLifecycleActual}',p_payload,true);
  PERFORM project_budget_live.validate_project_definition(doc,true);
  UPDATE project_budget_live.budgets SET document=doc,version=version+1,updated_at=clock_timestamp() WHERE id=p_id RETURNING * INTO saved;
 ELSIF p_action='save_actual_excel' THEN
  IF NOT has_record OR rights->'mayEnterActualCosts' IS DISTINCT FROM 'true'::jsonb OR rights->'mayEditOtherActuals' IS DISTINCT FROM 'true'::jsonb THEN
   RAISE EXCEPTION 'Both actual cost and billing entry permissions are required for combined Excel import' USING ERRCODE='42501';
  END IF;
  IF jsonb_typeof(p_payload) IS DISTINCT FROM 'object' OR jsonb_typeof(p_payload->'costs') IS DISTINCT FROM 'object' OR jsonb_typeof(p_payload->'billing') IS DISTINCT FROM 'array'
     OR p_payload-'costs'-'billing'<>'{}'::jsonb OR octet_length(p_payload::text)>1500000 THEN
   RAISE EXCEPTION 'Combined Excel import accepts cost groups and billing entries only' USING ERRCODE='22023';
  END IF;
  doc:=project_budget_live.patch_actuals_only(old.document,p_payload->'costs');
  doc:=jsonb_set(doc,'{data,actual,billing}',p_payload->'billing',true);
  ids:=project_budget_live.validate_document(doc,project_budget_live.shared_depts(old.source_order_id));
  IF NOT (ids <@ current_ids AND current_ids <@ ids) THEN RAISE EXCEPTION 'Actual Excel import cannot change the budget department scope' USING ERRCODE='42501'; END IF;
  PERFORM project_budget_live.replace_keys(p_id,doc);
  UPDATE project_budget_live.budgets SET document=doc,version=version+1,updated_at=clock_timestamp() WHERE id=p_id RETURNING * INTO saved;
 ELSIF p_action='save_actual_costs' THEN
  IF NOT has_record OR rights->'mayEnterActualCosts' IS DISTINCT FROM 'true'::jsonb THEN
   RAISE EXCEPTION 'Actual cost entry is not assigned for this approved budget' USING ERRCODE='42501';
  END IF;
  IF octet_length(p_payload::text)>1500000 THEN RAISE EXCEPTION 'Actual cost payload too large' USING ERRCODE='22023'; END IF;
  doc:=project_budget_live.patch_actuals_only(old.document,p_payload);
  ids:=project_budget_live.validate_document(doc,project_budget_live.shared_depts(old.source_order_id));
  IF NOT (ids <@ current_ids AND current_ids <@ ids) THEN RAISE EXCEPTION 'Actual costs cannot change the budget department scope' USING ERRCODE='42501'; END IF;
  PERFORM project_budget_live.replace_keys(p_id,doc);
  UPDATE project_budget_live.budgets SET document=doc,version=version+1,updated_at=clock_timestamp() WHERE id=p_id RETURNING * INTO saved;
 ELSIF p_action IN ('save_billing_actuals','save_rental_actuals','save_overhead_actuals') THEN
  IF NOT has_record OR rights->'mayEditOtherActuals' IS DISTINCT FROM 'true'::jsonb THEN
   RAISE EXCEPTION 'This actual entry section is not assigned for this budget' USING ERRCODE='42501';
  END IF;
  IF octet_length(p_payload::text)>1500000 THEN RAISE EXCEPTION 'Actuals payload too large' USING ERRCODE='22023'; END IF;
  IF p_action='save_billing_actuals' AND jsonb_typeof(p_payload)='array' THEN
   doc:=jsonb_set(old.document,'{data,actual,billing}',p_payload,true);
  ELSIF p_action='save_rental_actuals' AND jsonb_typeof(p_payload)='object'
    AND old.document->>'type'='Build & Operate / Monthly Rental' THEN
   doc:=jsonb_set(old.document,'{rentalActual}',p_payload,true);
  ELSIF p_action='save_overhead_actuals' AND jsonb_typeof(p_payload)='object'
    AND NOT EXISTS(select from jsonb_each_text(p_payload) x where
     x.key NOT IN ('admin','finance','reserve') OR coalesce(x.value,'!') !~ '^(|[0-9]{1,3}(\.[0-9]{1,4})?)$'
     OR CASE WHEN coalesce(x.value,'') ~ '^[0-9]{1,3}(\.[0-9]{1,4})?$' THEN x.value::numeric>100 ELSE false END)
  THEN
   doc:=jsonb_set(old.document,'{rates}',coalesce(old.document->'rates','{}'::jsonb)||jsonb_build_object('actual',p_payload),true);
  ELSE RAISE EXCEPTION 'This section only accepts its own actual fields' USING ERRCODE='22023';END IF;
  ids:=project_budget_live.validate_document(doc,project_budget_live.shared_depts(old.source_order_id));
  IF NOT (ids <@ current_ids AND current_ids <@ ids) THEN RAISE EXCEPTION 'Actuals cannot change the budget department scope' USING ERRCODE='42501'; END IF;
  PERFORM project_budget_live.replace_keys(p_id,doc);
  UPDATE project_budget_live.budgets SET document=doc,version=version+1,updated_at=clock_timestamp() WHERE id=p_id RETURNING * INTO saved;
 ELSIF p_action='save' THEN
  IF has_record AND (old.stage<>'draft' OR rights->'mayEdit' IS DISTINCT FROM 'true'::jsonb) THEN
   RAISE EXCEPTION 'Only the assigned initiator may edit a draft plan' USING ERRCODE='42501';
  END IF;
  IF NOT has_record THEN
   SELECT h.company_id,h.shared_department_id INTO co_id,owner_id FROM workspace_org_private.employee_home_org h WHERE h.user_id=auth.uid();
   co_id:=coalesce(nullif(p_payload->>'companyId','')::uuid,co_id);
   owner_id:=coalesce(nullif(p_payload->>'departmentId','')::bigint,project_budget_live.dept(p_payload->>'department'));
   IF NOT project_budget_live.master_scope(co_id,owner_id) OR NOT project_budget_live.workflow_role_allowed(co_id,owner_id,'entry','add') THEN
    RAISE EXCEPTION 'Initiator permission required in the primary department' USING ERRCODE='42501';
   END IF;
  END IF;
  IF p_id IS NULL OR jsonb_typeof(p_payload) IS DISTINCT FROM 'object' OR octet_length(p_payload::text)>1500000 THEN RAISE EXCEPTION 'Invalid budget payload'; END IF;
  ref:=CASE WHEN has_record THEN old.temporary_ref ELSE upper(p_payload->>'ref') END;
  doc:=p_payload - ARRAY['id','ref','sharedOrderId','version','workflow','updatedAt','mayEdit','maySubmit','mayView','mayReview','mayReviewSecond','mayApprove','mayReturn','mayEnterActualCosts','mayEditOtherActuals','mayViewReports','mayExportReports','mayReopen','mayArchive','createdBy','sample','approvedBudget','projectValueHeaderVersion','companyName','company','sourceCustomerId','sourceProjectId','sharedReferenceOrderId','independentReference','referenceCompanyName','referenceDepartmentName'];
  IF has_record AND (nullif(p_payload->>'companyId','')::uuid IS NOT NULL AND (p_payload->>'companyId')::uuid IS DISTINCT FROM co_id OR nullif(p_payload->>'departmentId','')::bigint IS NOT NULL AND (p_payload->>'departmentId')::bigint IS DISTINCT FROM owner_id) THEN
   RAISE EXCEPTION 'A saved budget cannot change its company or owner department' USING ERRCODE='42501';
  END IF;
  doc:=doc||jsonb_build_object('companyName',(select c.name from pras_private.companies c where c.id=co_id),'companyId',co_id,'departmentId',owner_id,'department',(select d.name from budget_v2.departments d where d.id=owner_id));
  IF NOT has_record OR old.document->>'projectValueHeaderVersion'='1' THEN
   doc:=doc||jsonb_build_object('projectValueHeaderVersion',1);
  END IF;
  IF coalesce(doc->>'type','') NOT IN ('Build & Operate / Monthly Rental','Industrial Construction & Fabrication','Local or Imported Supply','Technical Services') THEN RAISE EXCEPTION 'Choose a project type'; END IF;
  IF length(coalesce(doc->>'customer',''))>300 OR length(coalesce(doc->>'project',''))>300 THEN RAISE EXCEPTION 'Project and customer names are too long'; END IF;
  independent:=CASE WHEN has_record THEN old.reference_project_id IS NOT NULL ELSE
   nullif(p_payload->>'sourceProjectId','') IS NOT NULL OR nullif(p_payload->>'sourceCustomerId','') IS NOT NULL OR coalesce(p_payload->>'independentReference','false')='true' END;
  IF independent THEN
   reference_customer:=nullif(p_payload->>'sourceCustomerId','')::bigint;
   reference_project:=nullif(p_payload->>'sourceProjectId','')::bigint;
   IF has_record AND (reference_customer IS DISTINCT FROM old.reference_customer_id OR reference_project IS DISTINCT FROM old.reference_project_id) THEN
    RAISE EXCEPTION 'A saved independent budget retains its original shared project and customer' USING ERRCODE='42501';
   END IF;
   SELECT p.name project,c.name customer,d.name department,co.name company INTO project_ref
   FROM budget_v2.projects p JOIN budget_v2.customers c ON c.id=p.customer_id
   LEFT JOIN budget_v2.departments d ON d.id=p.department_id LEFT JOIN workspace_org_private.company_departments l ON l.shared_department_id=d.id
   LEFT JOIN pras_private.companies co ON co.id=l.company_id
   WHERE p.id=reference_project AND c.id=reference_customer AND (p.budget_shared_global OR
    (project_budget_live.master_scope(l.company_id,d.id) AND EXISTS(SELECT FROM budget_v2.department_customers dc WHERE dc.customer_id=c.id AND dc.department_id=d.id)))
   FOR SHARE OF p,c;
   IF NOT FOUND THEN RAISE EXCEPTION 'Choose a registered shared customer and project' USING ERRCODE='42501'; END IF;
   doc:=doc||jsonb_build_object('customer',project_ref.customer,'project',project_ref.project,
     'referenceCompanyName',project_ref.company,'referenceDepartmentName',project_ref.department);
   IF doc->>'orderStatus'='Purchase order received' THEN
    reference_order:=coalesce(nullif(p_payload->>'sharedReferenceOrderId','')::bigint,nullif(p_payload->>'sharedOrderId','')::bigint);
    IF nullif(p_payload->>'sharedReferenceOrderId','') IS NOT NULL AND nullif(p_payload->>'sharedOrderId','') IS NOT NULL
      AND (p_payload->>'sharedReferenceOrderId')::bigint IS DISTINCT FROM (p_payload->>'sharedOrderId')::bigint THEN
       RAISE EXCEPTION 'Conflicting shared purchase order references';
    END IF;
    SELECT ord.order_number,ord.code erp_code,d.name department,co.name company INTO order_ref
    FROM budget_v2.orders ord JOIN budget_v2.projects p ON p.id=ord.project_id
    JOIN budget_v2.departments d ON d.id=coalesce(ord.primary_department_id,p.department_id)
    JOIN workspace_org_private.company_departments l ON l.shared_department_id=d.id JOIN pras_private.companies co ON co.id=l.company_id
    WHERE ord.id=reference_order AND ord.project_id=reference_project AND coalesce(ord.customer_id,p.customer_id)=reference_customer
     AND project_budget_live.master_scope(l.company_id,d.id) AND nullif(btrim(ord.order_number),'') IS NOT NULL
    FOR SHARE OF ord;
    IF NOT FOUND THEN RAISE EXCEPTION 'Choose the shared purchase order belonging to the selected project and customer' USING ERRCODE='42501'; END IF;
    PERFORM project_budget_live.dt(doc->>'poDate');
    doc:=doc||jsonb_build_object('po',order_ref.order_number,'clientPurchaseRequestNumber',order_ref.erp_code,
     'referenceCompanyName',order_ref.company,'referenceDepartmentName',order_ref.department);
   ELSIF doc->>'orderStatus'='Preliminary — awaiting purchase order' THEN
    doc:=doc||jsonb_build_object('po','','poDate','','clientPurchaseRequestNumber',ref);
   ELSE RAISE EXCEPTION 'Choose a valid purchase order status'; END IF;
   IF has_record AND old.reference_order_id IS NOT NULL AND old.reference_order_id IS DISTINCT FROM reference_order THEN
    RAISE EXCEPTION 'The linked shared client purchase order cannot be changed';
   END IF;
  ELSIF doc->>'orderStatus'='Purchase order received' THEN
   source_id:=nullif(p_payload->>'sharedOrderId','')::bigint;
   SELECT a.order_number,p.name project,coalesce(c.name,'') customer,d.name department,d.id shared_department,a.contract_value,a.code erp_code INTO o
   FROM budget_v2.orders a JOIN budget_v2.projects p ON p.id=a.project_id JOIN budget_v2.departments d ON d.id=coalesce(a.primary_department_id,p.department_id)
   LEFT JOIN budget_v2.customers c ON c.id=coalesce(a.customer_id,p.customer_id) WHERE a.id=source_id;
   IF NOT FOUND OR project_budget_live.norm(o.order_number)='' OR o.shared_department IS DISTINCT FROM owner_id
     OR EXISTS(select 1 from unnest(project_budget_live.shared_depts(source_id)) q(id)
       where (select count(*) from workspace_org_private.company_departments d where d.shared_department_id=q.id)<>1
          or not exists(select 1 from workspace_org_private.company_departments d where d.shared_department_id=q.id and d.company_id=co_id)) THEN RAISE EXCEPTION 'Choose an accessible client purchase order from Shared Data' USING ERRCODE='42501'; END IF;
   PERFORM project_budget_live.dt(doc->>'poDate');
   IF o.contract_value IS NOT NULL AND o.contract_value>0 AND nullif(btrim(doc->>'projectValueBeforeVat'),'') IS NOT NULL THEN
    IF (doc->>'projectValueBeforeVat') !~ '^[0-9]{1,15}(\.[0-9]{1,2})?$' THEN
      RAISE EXCEPTION 'Invalid project value excluding VAT' USING ERRCODE='22023';
    ELSIF (doc->>'projectValueBeforeVat')::numeric<>o.contract_value THEN
      RAISE EXCEPTION 'Value excluding VAT must match the registered client purchase order';
    END IF;
   END IF;
   po_key:=project_budget_live.norm(o.order_number);
   doc:=doc||jsonb_build_object('po',o.order_number,'customer',o.customer,'project',o.project,'department',o.department,'clientPurchaseRequestNumber',o.erp_code);
  ELSIF doc->>'orderStatus'='Preliminary — awaiting purchase order' THEN
   IF has_record AND old.source_order_id IS NOT NULL THEN RAISE EXCEPTION 'A linked client purchase order cannot be removed from this budget'; END IF;
   doc:=doc||jsonb_build_object('po','','poDate','','clientPurchaseRequestNumber',ref);
  ELSE RAISE EXCEPTION 'Choose a valid purchase order status'; END IF;
  IF btrim(coalesce(doc->>'customer',''))='' OR btrim(coalesce(doc->>'project',''))='' THEN RAISE EXCEPTION 'Customer and project are required'; END IF;
  IF project_budget_live.dt(doc->>'projectEnd')<project_budget_live.dt(doc->>'projectStart') OR project_budget_live.num(doc->>'advancePct')+project_budget_live.num(doc->>'retentionPct')>100 THEN RAISE EXCEPTION 'Project dates or budget rates are invalid'; END IF;
  ids:=project_budget_live.validate_document(doc,CASE WHEN independent THEN ARRAY[owner_id] ELSE project_budget_live.shared_depts(source_id) END);
  IF independent AND ids IS DISTINCT FROM ARRAY[owner_id] THEN
    RAISE EXCEPTION 'Enter costs only for this budget owner department; use separate budgets for the other departments' USING ERRCODE='42501';
  END IF;
  IF project_budget_live.dept(doc->>'department') IS DISTINCT FROM owner_id
   OR (owner_id=any(ids)) IS DISTINCT FROM true
   OR NOT project_budget_live.workflow_allowed_for_all(co_id,ids,'entry',CASE WHEN has_record THEN 'edit' ELSE 'add' END) THEN
    RAISE EXCEPTION 'Initiator access is required in every department on this budget' USING ERRCODE='42501';
  END IF;
  IF has_record AND old.source_order_id IS NOT NULL AND old.source_order_id IS DISTINCT FROM source_id THEN RAISE EXCEPTION 'The linked client purchase order cannot be changed'; END IF;
  IF has_record THEN
   IF doc->'data'->'actual' IS DISTINCT FROM old.document->'data'->'actual'
     OR doc->'rates'->'actual' IS DISTINCT FROM old.document->'rates'->'actual'
     OR doc->'rentalActual' IS DISTINCT FROM old.document->'rentalActual' THEN
    RAISE EXCEPTION 'Use the separately assigned Actual Costs action' USING ERRCODE='42501';
   END IF;
   UPDATE project_budget_live.budgets SET document=doc,source_order_id=source_id,order_key=po_key,reference_customer_id=reference_customer,reference_project_id=reference_project,reference_order_id=reference_order,department_ids=ids,version=version+1,updated_at=clock_timestamp() WHERE id=p_id RETURNING * INTO saved;
  ELSE
   IF EXISTS(select from jsonb_each(coalesce(doc->'data'->'actual','{}'::jsonb)) e
     where jsonb_typeof(e.value)<>'array' or case when jsonb_typeof(e.value)='array' then jsonb_array_length(e.value) else 0 end>0)
    OR EXISTS(select from jsonb_each_text(coalesce(doc->'rates'->'actual','{}'::jsonb)) e where coalesce(e.value,'') not in ('','0','0.0','0.00'))
    OR (doc ? 'rentalActual' AND doc->'rentalActual' NOT IN ('{}'::jsonb,'null'::jsonb)) THEN
    RAISE EXCEPTION 'Create the plan without actual costs or billing' USING ERRCODE='42501';
   END IF;
   INSERT INTO project_budget_live.budgets(id,temporary_ref,source_order_id,order_key,department_ids,document,workflow_company_id,workflow_owner_department_id,reference_customer_id,reference_project_id,reference_order_id)
    VALUES(p_id,ref,source_id,po_key,ids,doc,co_id,owner_id,reference_customer,reference_project,reference_order) RETURNING * INTO saved;
  END IF;
  PERFORM project_budget_live.replace_keys(p_id,doc);
 ELSE
  IF p_action='submit' AND rights->'maySubmit'='true'::jsonb THEN
    IF old.document->>'orderStatus'='Purchase order received' AND project_budget_live.dt(old.document->>'poDate') IS NULL THEN
      RAISE EXCEPTION 'Enter the client purchase order date before submitting for review';
    END IF;
    IF old.document->>'projectValueHeaderVersion'='1' AND
      (nullif(btrim(old.document->>'projectValueBeforeVat'),'') IS NULL OR nullif(btrim(old.document->>'projectValueAfterVat'),'') IS NULL) THEN
      RAISE EXCEPTION 'Enter both project values (excluding and including VAT) before submitting';
    END IF;
    IF NOT EXISTS(SELECT 1 FROM jsonb_each(old.document->'data'->'plan') j WHERE j.key<>'billing' AND jsonb_array_length(j.value)>0) THEN RAISE EXCEPTION 'Save planned costs before submitting'; END IF;
    UPDATE project_budget_live.budgets SET stage='submitted',submitted_by=auth.uid(),reviewed_by=NULL,procurement_reviewed_by=NULL,approved_by=NULL WHERE id=p_id;
   ELSIF p_action='review' AND rights->'mayReview'='true'::jsonb THEN
    UPDATE project_budget_live.budgets SET stage='reviewed',reviewed_by=auth.uid() WHERE id=p_id;
   ELSIF p_action='review_second' AND rights->'mayReviewSecond'='true'::jsonb THEN
    UPDATE project_budget_live.budgets SET stage='procurement_reviewed',procurement_reviewed_by=auth.uid() WHERE id=p_id;
   ELSIF p_action='approve' AND rights->'mayApprove'='true'::jsonb THEN
    UPDATE project_budget_live.budgets SET stage='approved',approved_by=auth.uid() WHERE id=p_id;
   ELSIF p_action='return' AND rights->'mayReturn'='true'::jsonb THEN
    UPDATE project_budget_live.budgets SET
     stage=CASE old.stage WHEN 'procurement_reviewed' THEN 'reviewed' WHEN 'reviewed' THEN 'submitted' ELSE 'draft' END,
     submitted_by=CASE WHEN old.stage='submitted' THEN NULL ELSE old.submitted_by END,
     reviewed_by=CASE WHEN old.stage='procurement_reviewed' THEN old.reviewed_by ELSE NULL END,
     procurement_reviewed_by=NULL,approved_by=NULL WHERE id=p_id;
   ELSIF p_action='reopen' AND rights->'mayReopen'='true'::jsonb THEN
    UPDATE project_budget_live.budgets SET stage='draft',submitted_by=NULL,reviewed_by=NULL,procurement_reviewed_by=NULL,approved_by=NULL WHERE id=p_id;
   ELSIF p_action='archive' AND rights->'mayArchive'='true'::jsonb THEN
    UPDATE project_budget_live.budgets SET stage='archived',source_order_id=NULL,order_key=NULL WHERE id=p_id;
    DELETE FROM project_budget_live.detail_keys WHERE budget_id=p_id;
  ELSE RAISE EXCEPTION 'This workflow action is not available to this user' USING ERRCODE='42501';
  END IF;
  UPDATE project_budget_live.budgets SET version=version+1,updated_at=clock_timestamp() WHERE id=p_id RETURNING * INTO saved;
 END IF;
 INSERT INTO project_budget_live.events(budget_id,version,action,snapshot) VALUES(p_id,saved.version,p_action,CASE WHEN p_action IN ('approve','archive') THEN saved.document END);
 RETURN project_budget_live.pack(saved);
END $function$
;
CREATE OR REPLACE FUNCTION project_budget_live.validate_commercial_document(doc jsonb, submitted boolean DEFAULT false)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE net numeric; rate numeric; vat numeric; adv_rate numeric; rec_rate numeric; ret_rate numeric;
 target numeric; treatment text; advance_dt date; advance_due date; rs jsonb; r jsonb; amt numeric; h numeric; a numeric;
 vat_line numeric; regular_total numeric:=0; recovered numeric:=0; tax_rec numeric:=0; next_tax numeric; adv_vat numeric; total numeric;
 due date; ret_due date; payment_basis text; payment_days int; count_advance int:=0; basis_values text[]:=ARRAY['Invoice date','Milestone date','Customer delivery','Project closure','Fixed date'];
BEGIN
 IF doc->>'commercialTermsVersion' IS DISTINCT FROM '1' THEN RETURN; END IF;
 net:=nullif(doc->>'projectValueBeforeVat','')::numeric;
 rate:=project_budget_live.commercial_percent(doc->>'projectVatRate','VAT rate',true);
 IF net<0 OR (net IS NOT NULL AND round(net,2)<>net) THEN RAISE EXCEPTION 'Invalid project net value'; END IF;
 IF net IS NULL OR rate IS NULL THEN
  IF submitted OR coalesce(jsonb_array_length(doc#>'{data,plan,billing}'),0)>0 THEN RAISE EXCEPTION 'Enter project value and VAT rate before billing or submission'; END IF;
  IF nullif(doc->>'projectVatAmount','') IS NOT NULL OR nullif(doc->>'projectValueAfterVat','') IS NOT NULL THEN RAISE EXCEPTION 'Project tax requires net value and rate'; END IF;
 ELSE
  vat:=round(net*rate/100,2);
  IF nullif(doc->>'projectVatAmount','')::numeric IS DISTINCT FROM vat OR nullif(doc->>'projectValueAfterVat','')::numeric IS DISTINCT FROM net+vat THEN RAISE EXCEPTION 'Project VAT or gross value does not match the rate'; END IF;
 END IF;
 IF coalesce(doc->>'advanceEnabled','') NOT IN ('Yes','No') THEN RAISE EXCEPTION 'Choose whether advance applies'; END IF;
 adv_rate:=project_budget_live.commercial_percent(coalesce(doc->>'advancePct','0'),'Advance percentage');
 rec_rate:=project_budget_live.commercial_percent(coalesce(doc->>'advanceRecoveryPct','0'),'Advance recovery percentage');
 ret_rate:=project_budget_live.commercial_percent(coalesce(doc->>'retentionPct','0'),'Retention percentage');
  treatment:=coalesce(nullif(doc->>'advanceTreatment',''),'Recovered from later invoices');
  IF treatment NOT IN ('Recovered from later invoices','Part of contract billing allocation') THEN RAISE EXCEPTION 'Invalid advance treatment';END IF;
  IF doc->>'advanceEnabled'='No' AND (adv_rate<>0 OR rec_rate<>0) OR doc->>'advanceEnabled'='Yes' AND (adv_rate<=0 OR (treatment='Recovered from later invoices' AND rec_rate<=0) OR (treatment='Part of contract billing allocation' AND rec_rate<>0)) THEN RAISE EXCEPTION 'Invalid advance payment settings'; END IF;
 IF NOT coalesce((doc->>'paymentBasis')=ANY(basis_values),false) OR NOT coalesce((doc->>'retentionBasis')=ANY(basis_values),false) THEN RAISE EXCEPTION 'Invalid payment or retention basis'; END IF;
 PERFORM project_budget_live.commercial_days(doc->>'paymentDays'),project_budget_live.commercial_days(doc->>'retentionDays'),project_budget_live.commercial_days(doc->>'advancePaymentDays');
 IF net IS NULL OR rate IS NULL THEN RETURN; END IF;
 target:=round(net*adv_rate/100,2);
 advance_dt:=nullif(doc->>'advanceInvoiceDate','')::date;
 advance_due:=advance_dt+project_budget_live.commercial_days(doc->>'advancePaymentDays');
 rs:=coalesce(doc#>'{data,plan,billing}','[]'::jsonb);
 IF EXISTS (SELECT FROM jsonb_array_elements(rs) x WHERE nullif(x->>'forecastCollectionDays','') IS NOT NULL) THEN
   IF doc->>'type' IS DISTINCT FROM 'Industrial Construction & Fabrication' OR doc->>'constructionBudgetVersion' IS DISTINCT FROM '1' THEN RAISE EXCEPTION 'Collection Days applies only to construction forecast invoices'; END IF;
   FOR r IN SELECT value FROM jsonb_array_elements(rs) WHERE nullif(value->>'forecastCollectionDays','') IS NOT NULL LOOP
     IF jsonb_typeof(r->'forecastCollectionDays') NOT IN ('number','string') OR r->>'forecastCollectionDays' !~ '^[0-9]{1,4}$' OR (r->>'forecastCollectionDays')::int>3650 THEN RAISE EXCEPTION 'Invalid forecast collection days'; END IF;
     IF r->>'kind'='Advance expected' THEN advance_due:=advance_dt+(r->>'forecastCollectionDays')::int; END IF;
   END LOOP;
 END IF;
 IF target>0 AND advance_dt IS NULL AND (submitted OR jsonb_array_length(rs)>0) THEN RAISE EXCEPTION 'Enter the advance invoice date'; END IF;
 FOR r IN SELECT x.value FROM jsonb_array_elements(rs) WITH ORDINALITY x(value,ord) ORDER BY CASE WHEN x.value->>'kind'='Invoice' THEN 0 ELSE 1 END,x.value->>'date',x.ord LOOP
  amt:=nullif(r->>'gross','')::numeric;
  IF amt IS NULL OR amt<=0 OR round(amt,2)<>amt THEN RAISE EXCEPTION 'Invalid planned invoice amount'; END IF;
  IF r->>'kind'='Invoice' THEN
   regular_total:=regular_total+amt;
   IF r->>'invoiceInputMode'='Percentage' THEN
    IF amt<>round(net*project_budget_live.commercial_percent(r->>'billingPercent','Invoice percentage')/100,2) THEN RAISE EXCEPTION 'Invoice percentage and amount disagree'; END IF;
   END IF;
   IF r ?| ARRAY['paymentBasis','paymentDays','collectionOverride','retentionOverride'] THEN RAISE EXCEPTION 'Invoice payment and retention conditions come only from Budget Information'; END IF;
   payment_basis:=doc->>'paymentBasis';
   payment_days:=project_budget_live.commercial_days(doc->>'paymentDays');
   due:=CASE WHEN nullif(r->>'forecastCollectionDays','') IS NOT NULL THEN nullif(r->>'date','')::date+(r->>'forecastCollectionDays')::int ELSE project_budget_live.commercial_due(doc,r,payment_basis,payment_days,'paymentFixedDate') END;
   ret_due:=CASE WHEN ret_rate>0 THEN project_budget_live.commercial_due(doc,r,doc->>'retentionBasis',project_budget_live.commercial_days(doc->>'retentionDays'),'retentionFixedDate') ELSE NULL END;
   IF due IS NULL OR due<nullif(r->>'date','')::date OR (ret_rate>0 AND (ret_due IS NULL OR ret_due<nullif(r->>'date','')::date)) OR due IS DISTINCT FROM nullif(r->>'due','')::date OR ret_due IS DISTINCT FROM nullif(r->>'retentionDue','')::date THEN RAISE EXCEPTION 'Invoice due dates do not match payment/retention conditions'; END IF;
   h:=round(amt*ret_rate/100,2);
   a:=least(target-recovered,round(amt*rec_rate/100,2),amt-h);
   IF nullif(r->>'hold','')::numeric IS DISTINCT FROM ret_rate OR nullif(r->>'advance','')::numeric IS DISTINCT FROM a OR r ? 'retentionAmount' THEN RAISE EXCEPTION 'Invoice retention or advance recovery does not match contract'; END IF;
   IF a>0 AND (advance_due IS NULL OR advance_due>due) THEN RAISE EXCEPTION 'Advance receipt must precede its recovery'; END IF;
   recovered:=recovered+a;next_tax:=round(recovered*rate/100,2);adv_vat:=next_tax-tax_rec;tax_rec:=next_tax;
  ELSIF r->>'kind'='Advance expected' THEN
   count_advance:=count_advance+1;h:=0;a:=0;adv_vat:=0;
   IF target<=0 OR amt<>target OR nullif(r->>'date','')::date IS DISTINCT FROM advance_dt OR nullif(r->>'due','')::date IS DISTINCT FROM advance_due THEN RAISE EXCEPTION 'Advance invoice does not match contract terms'; END IF;
  ELSE RAISE EXCEPTION 'Use regular or advance invoice only in commercial schedule'; END IF;
  vat_line:=round(amt*rate/100,2);
  total:=amt+vat_line;
  IF nullif(r->>'vatRate','')::numeric IS DISTINCT FROM rate OR nullif(r->>'vatAmount','')::numeric IS DISTINCT FROM vat_line
   OR nullif(r->>'totalWithVat','')::numeric IS DISTINCT FROM total OR nullif(r->>'advanceVatApplied','')::numeric IS DISTINCT FROM adv_vat
   OR nullif(r->>'netCollectibleWithVat','')::numeric IS DISTINCT FROM total-h-a-adv_vat THEN RAISE EXCEPTION 'Invoice VAT and net collectible must match the calculated values'; END IF;
 END LOOP;
 IF count_advance<>(CASE WHEN target>0 AND advance_dt IS NOT NULL THEN 1 ELSE 0 END) THEN RAISE EXCEPTION 'The schedule requires exactly one calculated advance invoice when applicable'; END IF;
 -- Actual invoices retain their recorded amount and issue date. Contract terms and rates cannot be overridden.
 FOR r IN SELECT value FROM jsonb_array_elements(coalesce(doc#>'{data,actual,billing}','[]'::jsonb)) WHERE value->>'kind' IN ('Issued invoice','Issued advance invoice') LOOP
  IF r ?| ARRAY['paymentBasis','paymentDays','collectionOverride','retentionOverride','retentionAmount','forecastCollectionDays'] THEN RAISE EXCEPTION 'Invoice payment and retention conditions come only from Budget Information'; END IF;
  IF nullif(r->>'vatRate','')::numeric IS DISTINCT FROM rate THEN RAISE EXCEPTION 'Invoice VAT rate must match Budget Information'; END IF;
  IF r->>'kind'='Issued advance invoice' THEN
   due:=nullif(r->>'date','')::date+project_budget_live.commercial_days(doc->>'advancePaymentDays');
   ret_due:=NULL;
  ELSE
   due:=project_budget_live.commercial_due(doc,r,doc->>'paymentBasis',project_budget_live.commercial_days(doc->>'paymentDays'),'paymentFixedDate');
   ret_due:=CASE WHEN ret_rate>0 THEN project_budget_live.commercial_due(doc,r,doc->>'retentionBasis',project_budget_live.commercial_days(doc->>'retentionDays'),'retentionFixedDate') ELSE NULL END;
   IF nullif(r->>'hold','')::numeric IS DISTINCT FROM ret_rate OR nullif(r->>'recoveryPct','')::numeric IS DISTINCT FROM rec_rate THEN RAISE EXCEPTION 'Invoice retention and recovery percentages must match Budget Information'; END IF;
   IF r->>'invoiceInputMode'='Percentage' THEN IF nullif(r->>'gross','')::numeric IS DISTINCT FROM round(net*project_budget_live.commercial_percent(r->>'billingPercent','Invoice progress percentage')/100,2) THEN RAISE EXCEPTION 'Actual invoice amount and progress percentage disagree'; END IF; END IF;
  END IF;
  IF due IS NULL OR due<nullif(r->>'date','')::date OR (r->>'kind'='Issued invoice' AND ret_rate>0 AND (ret_due IS NULL OR ret_due<nullif(r->>'date','')::date)) OR due IS DISTINCT FROM nullif(r->>'due','')::date OR ret_due IS DISTINCT FROM nullif(r->>'retentionDue','')::date THEN RAISE EXCEPTION 'Actual invoice due dates must follow Budget Information'; END IF;
 END LOOP;
 IF treatment='Part of contract billing allocation' AND regular_total+target>net THEN RAISE EXCEPTION 'Regular invoices and included advance cannot exceed contract value';END IF;
 IF submitted AND regular_total>=net AND recovered<target AND treatment='Recovered from later invoices' THEN RAISE EXCEPTION 'The full invoice schedule has an unrecovered advance. Adjust the recovery percentage before submitting'; END IF;
END $function$;
CREATE OR REPLACE FUNCTION project_budget_live.validate_invoice_pricing(doc jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE l jsonb:=doc->'projectLifecycle'; method text:=l->>'pricingMethod';
  ln text; r jsonb; fixed_base numeric; total numeric; fixed_pct numeric; fixed_total numeric;
  qty numeric; rate numeric; fixed_value numeric; unit_value numeric; value_expected numeric;
  has_unit boolean;
BEGIN
 IF method IS NULL OR method='' THEN RETURN; END IF;
 IF method NOT IN ('Lump Sum','Unit Rate','Mixed') OR doc->>'type'='Build & Operate / Monthly Rental'
  OR doc->>'commercialTermsVersion' IS DISTINCT FROM '1' THEN RAISE EXCEPTION 'Invalid invoice pricing method'; END IF;
 IF method='Lump Sum' THEN RETURN; END IF;
 total:=nullif(doc->>'projectValueBeforeVat','')::numeric;
 IF method='Mixed' AND nullif(l->>'fixedContractValue','') IS NOT NULL THEN
  fixed_base:=nullif(l->>'fixedContractValue','')::numeric;
  IF total IS NULL OR fixed_base<=0 OR fixed_base>=total OR round(fixed_base,2)<>fixed_base THEN
   RAISE EXCEPTION 'Fixed contract portion must be positive and less than total project value'; END IF;
 END IF;
 FOREACH ln IN ARRAY ARRAY['plan','actual'] LOOP
  fixed_total:=0;
  FOR r IN SELECT value FROM jsonb_array_elements(coalesce(doc->'data'->ln->'billing','[]'::jsonb))
    WHERE value->>'kind' IN ('Invoice','Issued invoice') LOOP
   IF ln='plan' AND r->>'kind'='Invoice' AND doc->>'type'='Industrial Construction & Fabrication' AND doc->>'constructionBudgetVersion'='1' AND r->>'constructionForecast'='true' AND r->>'invoiceInputMode' IN ('Percentage','Fixed Amount') THEN
    IF coalesce(nullif(r->>'gross',''),'0')::numeric<=0 OR r ? 'poInvoiceItems' OR r ? 'poRevisionId' THEN RAISE EXCEPTION 'Invalid project-level forecast billing'; END IF;
    CONTINUE;
   END IF;
   IF r->>'invoiceInputMode' IS DISTINCT FROM 'Measured' THEN RAISE EXCEPTION 'Measured invoice pricing inputs are required'; END IF;
   fixed_pct:=coalesce(project_budget_live.commercial_percent(nullif(r->>'fixedBillingPct',''),'Fixed component progress',true),0);
   IF method='Unit Rate' AND fixed_pct<>0 THEN RAISE EXCEPTION 'Fixed component only applies to Mixed billing'; END IF;
   IF method='Mixed' AND fixed_base IS NULL THEN RAISE EXCEPTION 'Define fixed contract portion before billing'; END IF;
   fixed_total:=fixed_total+fixed_pct;
   fixed_value:=round(coalesce(fixed_base,0)*fixed_pct/100,2);
   has_unit:=nullif(btrim(r->>'invoiceQty'),'') IS NOT NULL OR nullif(btrim(r->>'invoiceRate'),'') IS NOT NULL OR nullif(btrim(r->>'invoiceUnit'),'') IS NOT NULL;
   unit_value:=0;
   IF has_unit OR method='Unit Rate' THEN
    IF coalesce(r->>'invoiceQty','') !~ '^[0-9]{1,12}(\.[0-9]{1,4})?$' OR coalesce(r->>'invoiceRate','') !~ '^[0-9]{1,12}(\.[0-9]{1,4})?$'
      OR coalesce(length(btrim(r->>'invoiceUnit')),0) NOT BETWEEN 1 AND 60 THEN
     RAISE EXCEPTION 'Enter valid invoice quantity, unit and agreed rate'; END IF;
    qty:=(r->>'invoiceQty')::numeric; rate:=(r->>'invoiceRate')::numeric;
    IF qty<=0 OR rate<=0 THEN RAISE EXCEPTION 'Invoice quantity and agreed rate must be positive'; END IF;
    unit_value:=round(qty*rate,2);
   END IF;
   value_expected:=fixed_value+unit_value;
   IF value_expected<=0 OR value_expected>999999999999.99 OR nullif(r->>'gross','')::numeric IS DISTINCT FROM value_expected THEN
    RAISE EXCEPTION 'Invoice amount does not match pricing inputs'; END IF;
  END LOOP;
  IF fixed_total>100 THEN RAISE EXCEPTION 'Total fixed component billing cannot exceed 100 percent'; END IF;
 END LOOP;
END $function$;

REVOKE ALL ON FUNCTION project_budget_live.validate_project_definition(jsonb,boolean), project_budget_live.guard_project_definition(), project_budget_live.guard_project_billing() FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER budget_project_definition_guard BEFORE INSERT OR UPDATE ON project_budget_live.budgets FOR EACH ROW EXECUTE FUNCTION project_budget_live.guard_project_definition();
CREATE TRIGGER budget_project_billing_guard BEFORE INSERT OR UPDATE ON project_budget_live.budgets FOR EACH ROW EXECUTE FUNCTION project_budget_live.guard_project_billing();
-- Remove only planning metadata, never alter stored cost, invoice, purchase or payment amounts.
CREATE TEMP TABLE original_budget_money ON COMMIT DROP AS SELECT id, document->'data' data, document->'constructionPurchases' purchases, document->'rates' rates FROM project_budget_live.budgets;
UPDATE project_budget_live.budgets b SET
 document=jsonb_set(jsonb_set(b.document,'{projectLifecycle}',(b.document->'projectLifecycle')-'phases'-'nextPhase',true),'{data}',
 (SELECT jsonb_object_agg(l.key,(SELECT coalesce(jsonb_object_agg(c.key,(SELECT coalesce(jsonb_agg(r.value-'phaseId'-'phaseCode'-'phaseIds'-'phaseAmounts'-'phaseForecast' ORDER BY r.ord),'[]'::jsonb) FROM jsonb_array_elements(c.value) WITH ORDINALITY r(value,ord))), '{}'::jsonb) FROM jsonb_each(l.value) c)) FROM jsonb_each(b.document->'data') l),true),
 version=version+1,updated_at=clock_timestamp() WHERE b.document ? 'projectLifecycle';
DO $verify$ BEGIN
 IF EXISTS(SELECT FROM original_budget_money o JOIN project_budget_live.budgets b USING(id) WHERE o.purchases IS DISTINCT FROM b.document->'constructionPurchases' OR o.rates IS DISTINCT FROM b.document->'rates' OR (SELECT jsonb_object_agg(l.key,(SELECT coalesce(jsonb_object_agg(c.key,(SELECT coalesce(jsonb_agg(r.value-'phaseId'-'phaseCode'-'phaseIds'-'phaseAmounts'-'phaseForecast' ORDER BY r.ord),'[]'::jsonb) FROM jsonb_array_elements(c.value) WITH ORDINALITY r(value,ord))), '{}'::jsonb) FROM jsonb_each(l.value) c)) FROM jsonb_each(o.data) l) IS DISTINCT FROM b.document->'data') THEN RAISE EXCEPTION 'Financial preservation check failed'; END IF;
END $verify$;

DROP FUNCTION "public"."project_budget_boq_action"(p_action text, p_order bigint, p_budget uuid, p_revision bigint, p_expected_version integer, p_payload jsonb) RESTRICT;
DROP FUNCTION "public"."project_budget_boq_assign_source_receipt"(p_revision bigint, p_kind text, p_receipt bigint, p_expected_amount numeric, p_lines jsonb, p_reason text) RESTRICT;
DROP FUNCTION "public"."project_budget_boq_budget_summary"(p_budget uuid, p_after text, p_limit integer) RESTRICT;
DROP FUNCTION "public"."project_budget_boq_cash_report"(p_revision bigint, p_budget uuid, p_from date, p_to date, p_offset integer, p_limit integer) RESTRICT;
DROP FUNCTION "public"."project_budget_boq_confirm_source_mapping"(p_order bigint, p_source_po bigint) RESTRICT;
DROP FUNCTION "public"."project_budget_boq_contract_terms"(p_budget uuid, p_order bigint) RESTRICT;
DROP FUNCTION "public"."project_budget_boq_control_summary"(p_revision bigint, p_budget uuid) RESTRICT;
DROP FUNCTION "public"."project_budget_boq_forecast"(p_revision bigint, p_budget uuid) RESTRICT;
DROP FUNCTION "public"."project_budget_boq_official_source_status"(p_revision bigint) RESTRICT;
DROP FUNCTION "public"."project_budget_boq_pending_source_allocations"(p_revision bigint, p_kind text, p_after bigint, p_limit integer) RESTRICT;
DROP FUNCTION "public"."project_budget_boq_portfolio"(p_company uuid, p_scope text, p_after text, p_limit integer) RESTRICT;
DROP FUNCTION "public"."project_budget_boq_refresh_draft_terms"(p_budget uuid, p_order bigint, p_revision bigint, p_expected_version integer) RESTRICT;
DROP FUNCTION "public"."project_budget_boq_register"(p_revision bigint, p_budget uuid, p_kind text, p_before bigint, p_limit integer) RESTRICT;
DROP FUNCTION "public"."project_budget_boq_source_mapping_status"(p_revision bigint) RESTRICT;
DROP FUNCTION "public"."project_budget_boq_source_preview"(p_order bigint, p_action text, p_source_invoice bigint) RESTRICT;
DROP FUNCTION "public"."project_budget_boq_sync_official_advance"(p_revision bigint, p_policy text) RESTRICT;
DROP FUNCTION "public"."project_budget_boq_sync_official_invoice"(p_revision bigint, p_invoice bigint, p_source_invoice bigint, p_policy text) RESTRICT;
DROP FUNCTION "public"."project_budget_boq_workspace"(p_order bigint, p_budget uuid) RESTRICT;
DROP FUNCTION "public"."project_budget_phase_portfolio"(p_approved_only boolean) RESTRICT;
DROP FUNCTION "public"."project_budget_po_phase_context"(p_budget uuid, p_order bigint) RESTRICT;
DROP FUNCTION "public"."project_budget_po_phase_items"(p_budget uuid, p_phase text) RESTRICT;
DROP FUNCTION "public"."project_budget_po_quantity_matrix"(p_budget uuid) RESTRICT;
DROP FUNCTION "public"."project_budget_po_quantity_matrix_save"(p_budget uuid, p_budget_version integer, p_revision bigint, p_revision_version integer, p_matrix_version integer, p_rows jsonb) RESTRICT;
DROP FUNCTION "project_budget_live"."guard_phase_document"() RESTRICT;
DROP FUNCTION "project_budget_live"."phase_totals_trigger"() RESTRICT;
DROP FUNCTION "project_budget_live"."refresh_phase_totals"(p_id uuid, p_doc jsonb) RESTRICT;
DROP FUNCTION "project_budget_live"."validate_phase_document"(doc jsonb, strict boolean) RESTRICT;
DROP FUNCTION "project_budget_live"."validate_phase_payments"(phases text[], rows jsonb) RESTRICT;
DROP TABLE project_budget_live.report_phase_totals RESTRICT;
DROP TRIGGER "protect_po_matrix_line" ON "budget_boq_private"."line";
DROP TRIGGER "guard_po_phase_work_item" ON "budget_boq_private"."work_item";
DROP TABLE budget_boq_private.po_phase_quantity, budget_boq_private.po_phase_source RESTRICT;
DROP FUNCTION "budget_boq_private"."guard_expected_billing_phase_quantity"() RESTRICT;
DROP FUNCTION "budget_boq_private"."guard_expected_invoice_details"() RESTRICT;
DROP FUNCTION "budget_boq_private"."guard_po_executor_cost_rows"() RESTRICT;
DROP FUNCTION "budget_boq_private"."guard_po_matrix_existing_work"() RESTRICT;
DROP FUNCTION "budget_boq_private"."guard_po_phase_work_item"() RESTRICT;
DROP FUNCTION "budget_boq_private"."protect_po_matrix_line"() RESTRICT;
DROP FUNCTION "budget_boq_private"."protect_po_matrix_phases"() RESTRICT;
DROP FUNCTION "budget_boq_private"."validate_po_phase_executor"() RESTRICT;
DROP VIEW budget_boq_private.line_reconciliation RESTRICT;
DELETE FROM budget_boq_private.line WHERE revision_id IN (SELECT id FROM budget_boq_private.revision WHERE state='draft');
DO $verify$ BEGIN IF EXISTS(SELECT FROM budget_boq_private.line) THEN RAISE EXCEPTION 'Old contractual quantity records remain'; END IF; END $verify$;
COMMIT;
