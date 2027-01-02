BEGIN;
SET LOCAL lock_timeout='5s';


-- Budget-only role evaluation. Shared master, pricing and PRAS grants remain intact.
CREATE OR REPLACE FUNCTION project_budget_live.budget_scope_flags(co uuid,d bigint)
RETURNS jsonb LANGUAGE sql STABLE SET search_path='' AS $$
 WITH scope AS (
 SELECT concat_ws('/',co,native.id,'budget') prefix FROM pras_private.departments native
 JOIN workspace_org_private.company_departments link ON link.shared_department_id=native.shared_id AND link.company_id=co
 WHERE native.shared_id=d AND project_budget_live.master_scope(co,d)
 AND EXISTS(SELECT 1 FROM budget_v2.members m WHERE m.user_id=auth.uid() AND m.active AND NOT m.system_admin AND m.removed_at IS NULL)
 ), grants AS MATERIALIZED (
 SELECT split_part(n.path,'/',4) role,split_part(n.path,'/',5) perm
 FROM scope s JOIN pras_private.central_nodes n ON n.member=auth.uid() AND n.path LIKE s.prefix||'/%'
 WHERE array_length(string_to_array(n.path,'/'),1)=5
 AND NOT EXISTS(SELECT 1 FROM generate_series(1,4) i WHERE NOT EXISTS(
  SELECT 1 FROM pras_private.central_nodes a WHERE a.member=n.member AND a.path=array_to_string((string_to_array(n.path,'/'))[1:i],'/')))
 )
 SELECT jsonb_build_object('manager',coalesce(bool_or(role='reviewer' AND perm IN('review','return')),false),
 'add',coalesce(bool_or(role='entry' AND perm='add'),false),
 'edit',coalesce(bool_or(role='entry' AND perm='edit'),false),
 'submit',coalesce(bool_or(role='entry' AND perm='submit'),false),
 'report',coalesce(jsonb_agg(perm) FILTER(WHERE role='report'),'[]'::jsonb)) FROM grants
$$;

CREATE OR REPLACE FUNCTION project_budget_live.budget_scoped_role(co uuid,d bigint,r text,p text)
RETURNS boolean LANGUAGE plpgsql STABLE SET search_path='' AS $$
DECLARE f jsonb; fin boolean; controller boolean;
BEGIN
 IF auth.uid() IS NULL OR NOT coalesce(project_budget_live.master_scope(co,d),false) THEN RETURN false; END IF;
 fin:=coalesce(project_budget_live.master_finance_access(co),false);
 controller:=CASE WHEN fin THEN false ELSE coalesce(project_budget_live.controller_allowed(co),false) END;
 IF fin THEN RETURN (r='entry' AND p IN('add','edit','submit')) OR (r='actuals' AND p='enter') OR (r='report' AND (p IN('request_comparison','department_comparison','customer_comparison','project_comparison','company_comparison') OR (p='export' AND project_budget_live.workflow_role_allowed(co,d,'report','export')))); END IF;
 IF controller THEN RETURN (r='entry' AND p IN('add','edit','submit')) OR (r='actuals' AND p='enter') OR (r='report' AND p IN('request_comparison','department_comparison','customer_comparison','project_comparison','company_comparison')); END IF;
 f:=project_budget_live.budget_scope_flags(co,d);
 IF r='entry' THEN RETURN NOT (f->>'manager')::boolean AND p IN('add','edit','submit') AND coalesce((f->>p)::boolean,false); END IF;
 IF r='report' THEN
  IF p='company_comparison' THEN RETURN false; END IF;
  RETURN (p IN('request_comparison','department_comparison','customer_comparison','project_comparison') AND ((f->>'manager')::boolean OR (f->>'add')::boolean OR (f->>'edit')::boolean OR (f->>'submit')::boolean))
   OR (p IN('request_comparison','department_comparison','customer_comparison','project_comparison','export') AND (f->'report') ? p);
 END IF;
 RETURN false;
END $$;
REVOKE ALL ON FUNCTION project_budget_live.budget_scope_flags(uuid,bigint),project_budget_live.budget_scoped_role(uuid,bigint,text,text) FROM PUBLIC,anon,authenticated;


CREATE OR REPLACE FUNCTION project_budget_live.workflow_allowed_for_all(p_company uuid, p_departments bigint[], p_role text, p_permission text)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 select p_company is not null and coalesce(cardinality(p_departments),0)>0
  and not exists(select from unnest(p_departments) d where
   d is null or not project_budget_live.budget_scoped_role(p_company,d,p_role,p_permission))
$function$
;


CREATE OR REPLACE FUNCTION project_budget_live.report_kinds(p_company uuid,p_departments bigint[])
RETURNS text[] LANGUAGE plpgsql STABLE SET search_path='' AS $$
DECLARE supported CONSTANT text[]:=ARRAY['request','department','customer','project','company']; s text; result text[]:='{}';
BEGIN
 IF p_company IS NULL THEN RETURN result;END IF;
 IF coalesce(project_budget_live.master_finance_access(p_company),false) OR coalesce(project_budget_live.controller_allowed(p_company),false) THEN RETURN supported; END IF;
 IF coalesce(cardinality(p_departments),0)=0 OR EXISTS(SELECT FROM unnest(p_departments) d WHERE NOT coalesce(project_budget_live.master_scope(p_company,d),false)) THEN RETURN result;END IF;
 WITH flags AS MATERIALIZED (SELECT project_budget_live.budget_scope_flags(p_company,d) f FROM unnest(p_departments) d)
 SELECT coalesce(array_agg(k),'{}'::text[]) INTO result FROM unnest(ARRAY['request','department','customer','project']) k
 WHERE NOT EXISTS(SELECT FROM flags WHERE NOT ((f->>'manager')::boolean OR (f->>'add')::boolean OR (f->>'edit')::boolean OR (f->>'submit')::boolean OR (f->'report') ? (k||'_comparison')));
 RETURN result;
END $$;
CREATE OR REPLACE FUNCTION project_budget_live.available_report_kinds()
RETURNS text[] LANGUAGE plpgsql STABLE SET search_path='' AS $$
DECLARE co uuid; result text[]:='{}'; r text[];
BEGIN
 FOR co IN SELECT id FROM pras_private.companies LOOP
  IF coalesce(project_budget_live.master_finance_access(co),false) OR coalesce(project_budget_live.controller_allowed(co),false) THEN RETURN ARRAY['request','department','customer','project','company']; END IF;
  FOR r IN WITH flags AS MATERIALIZED (SELECT project_budget_live.budget_scope_flags(co,shared_department_id) f FROM workspace_org_private.company_departments WHERE company_id=co)
   SELECT ARRAY(SELECT k FROM unnest(ARRAY['request','department','customer','project']) k WHERE EXISTS(SELECT FROM flags WHERE (f->>'manager')::boolean OR (f->>'add')::boolean OR (f->>'edit')::boolean OR (f->>'submit')::boolean OR (f->'report') ? (k||'_comparison')))
  LOOP result:=result||r;END LOOP;
 END LOOP;
 RETURN ARRAY(SELECT DISTINCT unnest(result));
END $$;
CREATE OR REPLACE FUNCTION project_budget_live.annual_edit(co uuid,d bigint)
RETURNS boolean LANGUAGE sql STABLE SET search_path='' AS $$
 SELECT (project_budget_live.annual_finance(co) AND (d IS NULL OR project_budget_live.annual_department(co,d)))
 OR (d IS NOT NULL AND project_budget_live.budget_scoped_role(co,d,'entry','edit'))
$$;
CREATE OR REPLACE FUNCTION project_budget_live.annual_scope_directory(p_company uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path='' AS $$
DECLARE finance boolean;controller boolean;departments jsonb;
BEGIN
 finance:=coalesce(project_budget_live.master_finance_access(p_company),false);
 controller:=CASE WHEN finance THEN false ELSE coalesce(project_budget_live.controller_allowed(p_company),false) END;
 WITH ds AS MATERIALIZED (
  SELECT DISTINCT d.id,d.name,project_budget_live.annual_department(p_company,d.id) valid
  FROM workspace_org_private.company_departments l JOIN budget_v2.departments d ON d.id=l.shared_department_id WHERE l.company_id=p_company
 ), flags AS MATERIALIZED (
  SELECT *,CASE WHEN finance OR controller THEN '{}'::jsonb ELSE project_budget_live.budget_scope_flags(p_company,id) END f FROM ds
 ), rights AS MATERIALIZED (
 SELECT id,name,valid AND (finance OR controller OR (NOT (f->>'manager')::boolean AND (f->>'edit')::boolean)) can_edit,
  valid AND (finance OR controller OR (NOT (f->>'manager')::boolean AND (f->>'submit')::boolean)) can_submit,
  valid AND (finance OR controller OR (f->>'manager')::boolean OR (f->>'add')::boolean OR (f->>'edit')::boolean OR (f->>'submit')::boolean OR (f->'report') ? 'department_comparison') can_read
 FROM flags)
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',id::text,'name',name,'canEdit',coalesce(can_edit,false),'canSubmit',coalesce(can_submit,false),'canRead',coalesce(can_read,false)) ORDER BY name,id),'[]') INTO departments FROM rights WHERE can_read;
 RETURN jsonb_build_object('canCompany',finance OR controller,'canFinance',finance,'canEditCompany',finance,'canImport',finance OR controller,'erpFinance',finance,'departments',departments);
END $$;


CREATE OR REPLACE FUNCTION project_budget_live.workflow_assignment_state(b project_budget_live.budgets)
RETURNS jsonb LANGUAGE sql STABLE SET search_path='' AS $$
 WITH authority AS MATERIALIZED (
 SELECT coalesce(project_budget_live.master_finance_access(b.workflow_company_id),false) fin,
 coalesce(project_budget_live.controller_allowed(b.workflow_company_id),false) controller,
 coalesce(project_budget_live.workflow_role_allowed(b.workflow_company_id,project_budget_live.workflow_company_department(b.workflow_company_id,'finance'),'approver','return'),false) fin_return
 ), ordinary AS MATERIALIZED (
 SELECT fin,controller,fin_return,
 CASE WHEN fin OR controller THEN true ELSE project_budget_live.workflow_allowed_for_all(b.workflow_company_id,b.department_ids,'entry','edit') END entry_edit,
 CASE WHEN fin OR controller THEN true ELSE project_budget_live.workflow_allowed_for_all(b.workflow_company_id,b.department_ids,'entry','submit') END entry_submit,
 CASE WHEN fin OR controller THEN ARRAY['request','department','customer','project','company'] ELSE project_budget_live.report_kinds(b.workflow_company_id,b.department_ids) END report_kinds,
 CASE WHEN controller THEN false ELSE project_budget_live.workflow_allowed_for_all(b.workflow_company_id,b.department_ids,'report','export') END report_export
 FROM authority
 )
 SELECT jsonb_build_object(
 'mayView',project_budget_live.is_system_admin() OR fin OR controller OR entry_edit OR entry_submit OR cardinality(report_kinds)>0,
 'mayEdit',b.stage='draft' AND entry_edit,'maySubmit',b.stage='draft' AND entry_submit,'maySubmitDirect',b.stage='draft' AND entry_submit,
 'mayReview',false,'mayReviewSecond',false,
 'mayApprove',fin AND ((b.stage='draft' AND b.created_by=auth.uid()) OR (b.stage IN('submitted','reviewed','procurement_reviewed','finance_submitted') AND b.submitted_by IS NOT NULL AND (auth.uid() IS DISTINCT FROM b.submitted_by OR b.created_by=auth.uid()))),
 'mayReturn',fin_return AND b.stage IN('submitted','reviewed','procurement_reviewed','finance_submitted'),
 'mayEnterActualCosts',b.stage='approved' AND (fin OR controller),'mayEditOtherActuals',b.stage<>'archived' AND fin,
 'mayViewOwnBudgetSummary',coalesce(auth.uid()=b.created_by AND b.stage<>'archived' AND (entry_edit OR entry_submit),false),
 'mayViewReports',cardinality(report_kinds)>0,'mayViewReportKinds',to_jsonb(report_kinds),'mayExportReports',report_export,
 'mayArchive',b.stage='draft' AND project_budget_live.is_system_admin(),'mayReopen',b.stage='approved' AND fin
 ) FROM ordinary
$$;
-- Preserve pre-existing approved legacy rows. Relax only the direct-finance branch
-- to support the creator's own finance approval and legacy pending approvals.
DO $$
DECLARE prior text;
BEGIN
 SELECT pg_get_constraintdef(oid) INTO STRICT prior FROM pg_constraint WHERE conrelid='project_budget_live.budgets'::regclass AND conname='budgets_verified_dual_review';
 EXECUTE 'ALTER TABLE project_budget_live.budgets DROP CONSTRAINT budgets_verified_dual_review';
 EXECUTE 'ALTER TABLE project_budget_live.budgets ADD CONSTRAINT budgets_verified_dual_review CHECK (('|| substring(prior from 8 for char_length(prior)-8) ||') OR (direct_finance AND stage IN (''approved'',''archived'') AND submitted_by IS NOT NULL AND approved_by IS NOT NULL AND (approved_by<>submitted_by OR (created_by IS NOT NULL AND approved_by=created_by)))) NOT VALID';
END $$;
ALTER TABLE project_budget_live.budgets VALIDATE CONSTRAINT budgets_verified_dual_review;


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
   IF NOT project_budget_live.master_scope(co_id,owner_id) OR NOT project_budget_live.budget_scoped_role(co_id,owner_id,'entry','add') THEN
    RAISE EXCEPTION 'Initiator permission required in the primary department' USING ERRCODE='42501';
   END IF;
  END IF;
  IF p_id IS NULL OR jsonb_typeof(p_payload) IS DISTINCT FROM 'object' OR octet_length(p_payload::text)>1500000 THEN RAISE EXCEPTION 'Invalid budget payload'; END IF;
  ref:=CASE WHEN has_record THEN old.temporary_ref ELSE upper(p_payload->>'ref') END;
  doc:=p_payload - ARRAY['id','ref','sharedOrderId','version','workflow','updatedAt','mayEdit','maySubmit','maySubmitDirect','mayView','mayReview','mayReviewSecond','mayApprove','mayReturn','mayEnterActualCosts','mayEditOtherActuals','mayViewReports','mayExportReports','mayReopen','mayArchive','createdBy','sample','approvedBudget','projectValueHeaderVersion','companyName','company','sourceCustomerId','sourceProjectId','sharedReferenceOrderId','independentReference','referenceCompanyName','referenceDepartmentName'];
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
  IF (p_action='submit' AND rights->'maySubmit'='true'::jsonb) OR (p_action='submit_direct_finance' AND rights->'maySubmitDirect'='true'::jsonb) THEN
    IF old.document->>'orderStatus'='Purchase order received' AND project_budget_live.dt(old.document->>'poDate') IS NULL THEN
      RAISE EXCEPTION 'Enter the client purchase order date before submitting for review';
    END IF;
    IF old.document->>'projectValueHeaderVersion'='1' AND
      (nullif(btrim(old.document->>'projectValueBeforeVat'),'') IS NULL OR nullif(btrim(old.document->>'projectValueAfterVat'),'') IS NULL) THEN
      RAISE EXCEPTION 'Enter both project values (excluding and including VAT) before submitting';
    END IF;
    IF NOT EXISTS(SELECT 1 FROM jsonb_each(old.document->'data'->'plan') j WHERE j.key<>'billing' AND jsonb_array_length(j.value)>0) THEN RAISE EXCEPTION 'Save planned costs before submitting'; END IF;
    UPDATE project_budget_live.budgets SET stage='finance_submitted', direct_finance=true,submitted_by=auth.uid(),reviewed_by=NULL,procurement_reviewed_by=NULL,approved_by=NULL WHERE id=p_id;
   ELSIF p_action='approve' AND rights->'mayApprove'='true'::jsonb THEN
    IF old.stage='draft' THEN
      IF old.document->>'orderStatus'='Purchase order received' AND project_budget_live.dt(old.document->>'poDate') IS NULL THEN RAISE EXCEPTION 'Enter the client purchase order date before approval'; END IF;
      IF old.document->>'projectValueHeaderVersion'='1' AND (nullif(btrim(old.document->>'projectValueBeforeVat'),'') IS NULL OR nullif(btrim(old.document->>'projectValueAfterVat'),'') IS NULL) THEN RAISE EXCEPTION 'Enter both project values before approval'; END IF;
      IF NOT EXISTS(SELECT FROM jsonb_each(old.document->'data'->'plan') j WHERE j.key<>'billing' AND jsonb_array_length(j.value)>0) THEN RAISE EXCEPTION 'Save planned costs before approval'; END IF;
    END IF;
    UPDATE project_budget_live.budgets SET stage='approved',direct_finance=true,submitted_by=coalesce(old.submitted_by,auth.uid()),approved_by=auth.uid() WHERE id=p_id;
   ELSIF p_action='return' AND rights->'mayReturn'='true'::jsonb THEN
    UPDATE project_budget_live.budgets SET stage='draft',direct_finance=false,submitted_by=NULL,reviewed_by=NULL,procurement_reviewed_by=NULL,approved_by=NULL WHERE id=p_id;
   ELSIF p_action='reopen' AND rights->'mayReopen'='true'::jsonb THEN
    UPDATE project_budget_live.budgets SET stage='draft',direct_finance=false,submitted_by=NULL,reviewed_by=NULL,procurement_reviewed_by=NULL,approved_by=NULL WHERE id=p_id;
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


CREATE OR REPLACE FUNCTION workspace_operations_impl.project_budget_act_on_behalf(p_id uuid, p_version integer, p_action text, p_reason text, p_payload jsonb DEFAULT NULL::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
 acting_user uuid:=auth.uid();
 b project_budget_live.budgets;
 task_role text;
 owner_id uuid;
 result jsonb;
 normalized_reason text:=regexp_replace(p_reason,'^[[:space:]]+|[[:space:]]+$','','g');
 existing_event_id bigint;
BEGIN
 PERFORM project_budget_live.require_member();
 IF acting_user IS NULL OR NOT EXISTS (
  SELECT 1 FROM budget_v2.members m
  WHERE m.user_id=acting_user AND m.active AND m.removed_at IS NULL AND (m.finance_admin OR m.system_admin)
 ) THEN
  RAISE EXCEPTION 'Act on Behalf requires an active Finance Manager or System Administrator' USING ERRCODE='42501';
 END IF;
 IF normalized_reason IS NULL OR char_length(normalized_reason) NOT BETWEEN 1 AND 500 THEN
  RAISE EXCEPTION 'Enter a reason of up to 500 characters' USING ERRCODE='22023';
 END IF;
 IF p_action IS NULL OR p_action NOT IN ('save','submit','submit_direct_finance','approve','return')
    OR (p_action IS DISTINCT FROM 'save' AND p_payload IS NOT NULL) THEN
  RAISE EXCEPTION 'This action is not supported on behalf of another role' USING ERRCODE='22023';
 END IF;
 SELECT * INTO b FROM project_budget_live.budgets x WHERE x.id=p_id FOR UPDATE;
 IF NOT FOUND OR b.stage='archived'
    OR NOT project_budget_live.all_allowed(project_budget_live.effective(b.department_ids,b.source_order_id),'view') THEN
  RAISE EXCEPTION 'Budget is not available' USING ERRCODE='42501';
 END IF;
 IF b.version IS DISTINCT FROM p_version THEN
  RAISE EXCEPTION 'This budget changed in another session. Reload before acting.' USING ERRCODE='40001';
 END IF;
 task_role:=CASE
  WHEN p_action IN ('save','submit','submit_direct_finance') AND b.stage='draft' THEN 'budget_data_entry'
  WHEN p_action='save' AND b.stage IN ('submitted','reviewed','approved') THEN 'budget_actuals_entry'
  WHEN p_action IN ('approve','return') AND b.stage IN ('submitted','reviewed','procurement_reviewed','finance_submitted') THEN 'budget_final_approver'
 END;
 IF task_role IS NULL THEN
  RAISE EXCEPTION 'This action is not available at the current budget stage' USING ERRCODE='42501';
 END IF;
 -- Original author is known for a draft. Otherwise there is a shared role queue
 -- rather than a specific person. Do not label a prior reviewer as an assignee.
 owner_id:=CASE WHEN task_role='budget_data_entry' THEN b.created_by END;
 -- Normal action enforces existing department, payload, stage, plan-lock and
 -- actor separation rules; it runs using the real signed-in user, not an alias.
 result:=public.project_budget_action(p_id,p_version,p_action,p_payload);
 SELECT e.id INTO STRICT existing_event_id FROM project_budget_live.events e
 WHERE e.budget_id=p_id AND e.version=(result->>'version')::int
   AND e.action=p_action AND e.actor=acting_user;
 INSERT INTO project_budget_live.on_behalf_events(event_id,prior_stage,original_role,original_owner,reason)
 VALUES(existing_event_id,b.stage,task_role,owner_id,normalized_reason);
 RETURN result;
END
$function$
;




CREATE OR REPLACE FUNCTION public.project_budget_annual_target_action(p_company uuid, p_id uuid, p_version integer, p_action text, p_reason text DEFAULT ''::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE o project_budget_live.annual_target; n project_budget_live.annual_target; currentrow project_budget_live.annual_target; st text;
BEGIN
 PERFORM project_budget_live.annual_identity();
 -- Natural-key lock before row lock, same order as save.
 SELECT * INTO o FROM project_budget_live.annual_target WHERE id=p_id AND company_id=p_company;
 IF NOT FOUND OR NOT coalesce(project_budget_live.annual_edit(p_company,o.department_id),false) THEN RAISE EXCEPTION 'Unknown or unauthorized target' USING ERRCODE='42501';END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(concat_ws('|',o.company_id,o.fiscal_year,coalesce(o.department_id::text,'-'),coalesce(o.project_id::text,'-'),o.month,o.kind,o.category),0));
 SELECT * INTO o FROM project_budget_live.annual_target WHERE id=p_id AND company_id=p_company FOR UPDATE;
 IF p_version IS DISTINCT FROM o.version THEN RAISE EXCEPTION 'Target changed; refresh';END IF;
 IF p_action='submit' AND o.status IN('draft','returned') AND (project_budget_live.annual_finance(p_company) OR (o.department_id IS NOT NULL AND project_budget_live.budget_scoped_role(p_company,o.department_id,'entry','submit'))) THEN st:='submitted';
 ELSIF p_action='approve' AND (o.status='submitted' OR (o.status IN('draft','returned') AND o.created_by=auth.uid())) AND project_budget_live.annual_finance(p_company) THEN st:='approved';
 ELSIF p_action='return' AND o.status='submitted' AND project_budget_live.annual_finance(p_company) AND length(btrim(coalesce(p_reason,'')))>0 THEN st:='returned';
 ELSE RAISE EXCEPTION 'Invalid or unauthorized target action' USING ERRCODE='42501';END IF;
 IF st='approved' THEN
  SELECT * INTO currentrow FROM project_budget_live.annual_target x WHERE x.company_id=o.company_id AND x.fiscal_year=o.fiscal_year AND x.department_id IS NOT DISTINCT FROM o.department_id
   AND x.project_id IS NOT DISTINCT FROM o.project_id AND x.month=o.month AND x.kind=o.kind AND x.category=o.category AND x.status='approved' FOR UPDATE;
  IF o.base_active_id IS DISTINCT FROM currentrow.id THEN RAISE EXCEPTION 'Approved target changed; return and create a fresh proposal';END IF;
  IF currentrow.id IS NOT NULL AND length(btrim(coalesce(p_reason,'')))=0 THEN RAISE EXCEPTION 'Provide a reason for target revision';END IF;
  IF currentrow.id IS NOT NULL THEN
   UPDATE project_budget_live.annual_target SET status='superseded',version=version+1,updated_by=auth.uid(),updated_at=clock_timestamp() WHERE id=currentrow.id;
   PERFORM project_budget_live.annual_event(p_company,'target',currentrow.id,'superseded',p_reason,to_jsonb(currentrow),to_jsonb(x)) FROM project_budget_live.annual_target x WHERE x.id=currentrow.id;
  END IF;
 END IF;
 UPDATE project_budget_live.annual_target SET status=st,approved_by=CASE WHEN st='approved' THEN auth.uid() END,version=version+1,updated_by=auth.uid(),updated_at=clock_timestamp() WHERE id=p_id RETURNING * INTO n;
 PERFORM project_budget_live.annual_event(p_company,'target',p_id,p_action,p_reason,to_jsonb(o),to_jsonb(n));
 RETURN project_budget_live.annual_target_json(n);
END $function$
;


CREATE OR REPLACE FUNCTION public.project_budget_baseline_action(p_company uuid, p_id uuid, p_version integer, p_action text, p_reason text DEFAULT ''::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE o project_budget_live.annual_baseline; n project_budget_live.annual_baseline; st text;
BEGIN
 PERFORM project_budget_live.annual_identity();
 SELECT * INTO o FROM project_budget_live.annual_baseline WHERE id=p_id AND company_id=p_company FOR UPDATE;
 IF NOT FOUND OR NOT coalesce(project_budget_live.annual_edit(p_company,o.department_id),false) THEN RAISE EXCEPTION 'Unknown or unauthorized annual row' USING ERRCODE='42501';END IF;
 IF o.department_id IS NULL THEN RAISE EXCEPTION 'Company annual goals are read-only rollups' USING ERRCODE='22023';END IF;
 IF p_version IS DISTINCT FROM o.version THEN RAISE EXCEPTION 'Row changed; refresh';END IF;
 IF p_action='submit' AND o.status IN('draft','returned') AND (project_budget_live.annual_finance(p_company) OR (o.department_id IS NOT NULL AND project_budget_live.budget_scoped_role(p_company,o.department_id,'entry','submit'))) THEN st:='submitted';
 ELSIF p_action='approve' AND (o.status='submitted' OR (o.status IN('draft','returned') AND o.created_by=auth.uid())) AND project_budget_live.annual_finance(p_company) THEN st:='approved';
 ELSIF p_action='return' AND o.status='submitted' AND project_budget_live.annual_finance(p_company) AND length(btrim(coalesce(p_reason,'')))>0 THEN st:='returned';
 ELSE RAISE EXCEPTION 'Invalid or unauthorized annual plan action' USING ERRCODE='42501';END IF;
 UPDATE project_budget_live.annual_baseline SET status=st,approved_by=CASE WHEN st='approved' THEN auth.uid() END,version=version+1,updated_by=auth.uid(),updated_at=clock_timestamp() WHERE id=p_id RETURNING * INTO n;
 PERFORM project_budget_live.baseline_event(p_company,'plan',p_id,p_action,p_reason,to_jsonb(o),to_jsonb(n));
 RETURN project_budget_live.baseline_json(n);
END $function$
;


CREATE OR REPLACE FUNCTION public.project_budget_baseline_scope_action(p_company uuid, p_year integer, p_department bigint, p_rows jsonb, p_action text, p_reason text DEFAULT ''::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE item jsonb; row_id uuid; row_version integer; result jsonb:='[]'; scope jsonb; finance boolean; o project_budget_live.annual_baseline; n project_budget_live.annual_baseline; st text;
BEGIN
 PERFORM project_budget_live.annual_identity();
 PERFORM project_budget_live.annual_validate_period(p_year,make_date(p_year,1,1));
 IF p_action IS NULL OR p_action NOT IN('submit','approve','return') OR jsonb_typeof(p_rows) IS DISTINCT FROM 'array' OR jsonb_array_length(p_rows) NOT BETWEEN 1 AND 1440 THEN RAISE EXCEPTION 'Invalid annual budget action';END IF;
 IF p_department IS NULL THEN RAISE EXCEPTION 'Company annual goals are read-only rollups' USING ERRCODE='22023';END IF;
 scope:=project_budget_live.annual_scope_directory(p_company);finance:=coalesce((scope->>'canFinance')::boolean,false);
 IF NOT EXISTS(SELECT 1 FROM jsonb_array_elements(scope->'departments') x WHERE (x->>'id')::bigint=p_department AND (x->>'canEdit')::boolean) THEN RAISE EXCEPTION 'Annual budget scope edit denied' USING ERRCODE='42501';END IF;
 IF (SELECT count(DISTINCT value->>'id') FROM jsonb_array_elements(p_rows))<>jsonb_array_length(p_rows) THEN RAISE EXCEPTION 'Duplicate or missing annual budget row';END IF;
 FOR item IN SELECT value FROM jsonb_array_elements(p_rows) ORDER BY value->>'id' LOOP
  row_id:=(item->>'id')::uuid;row_version:=(item->>'version')::integer;
  SELECT * INTO o FROM project_budget_live.annual_baseline b WHERE b.id=row_id AND b.company_id=p_company AND b.fiscal_year=p_year AND b.department_id=p_department FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Unknown or unauthorized annual scope row' USING ERRCODE='42501';END IF;
  IF row_version IS DISTINCT FROM o.version THEN RAISE EXCEPTION 'Row changed; refresh';END IF;
  IF p_action='submit' AND o.status IN('draft','returned') AND (finance OR project_budget_live.budget_scoped_role(p_company,p_department,'entry','submit')) THEN st:='submitted';
  ELSIF p_action='approve' AND (o.status='submitted' OR (o.status IN('draft','returned') AND o.created_by=auth.uid())) AND finance THEN st:='approved';
  ELSIF p_action='return' AND o.status='submitted' AND finance AND length(btrim(coalesce(p_reason,'')))>0 THEN st:='returned';
  ELSE RAISE EXCEPTION 'Invalid or unauthorized annual plan action' USING ERRCODE='42501';END IF;
  UPDATE project_budget_live.annual_baseline SET status=st,approved_by=CASE WHEN st='approved' THEN auth.uid() END,version=version+1,updated_by=auth.uid(),updated_at=clock_timestamp() WHERE id=row_id RETURNING * INTO n;
  PERFORM project_budget_live.baseline_event(p_company,'plan',row_id,p_action,p_reason,to_jsonb(o),to_jsonb(n));
  result:=result||jsonb_build_array(project_budget_live.baseline_json(n));
 END LOOP;
 RETURN jsonb_build_object('rows',result);
END $function$
;




CREATE OR REPLACE FUNCTION project_budget_live.annual_target_json(r project_budget_live.annual_target)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 SELECT jsonb_build_object('ownDraft',coalesce(r.created_by=auth.uid() AND r.status IN('draft','returned'),false),'id',r.id,'departmentId',r.department_id::text,'projectId',r.project_id::text,'month',r.month,'kind',r.kind,'category',r.category,
 'percent',r.reduction_pct,'status',r.status,'version',r.version,'baseActiveId',r.base_active_id)
$function$
;


CREATE OR REPLACE FUNCTION project_budget_live.baseline_json(x project_budget_live.annual_baseline)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 SELECT jsonb_build_object('ownDraft',coalesce(x.created_by=auth.uid() AND x.status IN('draft','returned'),false),'id',x.id,'version',x.version,'departmentId',x.department_id::text,'month',x.month,'kind',x.kind,'category',x.category,'amount',x.amount_sar,'status',x.status,'sourceRef',x.source_ref,'fundingBasis',x.funding_basis_sar,'financeRate',x.annual_finance_rate)
$function$
;


CREATE OR REPLACE FUNCTION public.project_budget_register_page(p_after uuid DEFAULT NULL::uuid, p_limit integer DEFAULT 50, p_search text DEFAULT NULL::text, p_stage text DEFAULT NULL::text, p_company uuid DEFAULT NULL::uuid, p_department bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE lim int:=least(50,greatest(1,coalesce(p_limit,50))); terms tsquery; found_rows jsonb;
BEGIN
 PERFORM budget_v2.require_operations_identity();
 PERFORM project_budget_live.workflow_actor_session();
 IF length(coalesce(p_search,''))>240 THEN RAISE EXCEPTION 'Search is limited to 240 characters' USING ERRCODE='22023'; END IF;
 IF p_stage IS NOT NULL AND p_stage NOT IN ('draft','submitted','reviewed','procurement_reviewed','finance_submitted','approved') THEN
  RAISE EXCEPTION 'Invalid Budget status' USING ERRCODE='22023'; END IF;
 IF nullif(btrim(p_search),'') IS NOT NULL THEN
  -- Prefix tokens permit typing the start of a reference or name. quote_literal
  -- makes arbitrary punctuation safe; no dynamic SQL or wildcard interpolation.
  SELECT (string_agg(quote_literal(tok)||':*',' & '))::tsquery INTO terms
  FROM unnest(tsvector_to_array(to_tsvector('pg_catalog.simple'::regconfig,p_search))) tok;
  IF terms IS NULL THEN RETURN jsonb_build_object('records','[]'::jsonb,'after',NULL); END IF;
 END IF;
 SELECT coalesce(jsonb_agg(project_budget_live.register_header(q.b,q.rights) ORDER BY (q.b).id),'[]'::jsonb) INTO found_rows
 FROM (
   SELECT b AS b,rights.v rights FROM project_budget_live.budgets b
   CROSS JOIN LATERAL (SELECT project_budget_live.workflow_assignment_state(b) v OFFSET 0) rights
   WHERE b.stage<>'archived' AND (p_after IS NULL OR b.id>p_after)
    AND (p_stage IS NULL OR b.stage=p_stage OR (p_stage='finance_submitted' AND b.stage IN('submitted','reviewed','procurement_reviewed')))
    AND (p_company IS NULL OR b.workflow_company_id=p_company)
    AND (p_department IS NULL OR b.workflow_owner_department_id=p_department)
    AND (terms IS NULL OR project_budget_live.register_search_vector(b.temporary_ref,b.stage,b.document)@@terms)
    AND rights.v->'mayView'='true'::jsonb
   ORDER BY b.id LIMIT lim+1
 ) q;
 IF jsonb_array_length(found_rows)>lim THEN RETURN jsonb_build_object('records',found_rows-lim,'after',found_rows->(lim-1)->>'id'); END IF;
 RETURN jsonb_build_object('records',found_rows,'after',NULL);
END $function$
;


CREATE OR REPLACE FUNCTION project_budget_live.personal_budget_pending_count()
 RETURNS bigint
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
declare n bigint; master_count bigint; j jsonb; v_actor uuid:=auth.uid();
begin
 perform project_budget_live.workflow_actor_session();
 select count(*) into n from project_budget_live.budgets b
 cross join lateral (select project_budget_live.workflow_assignment_state(b) as rights) a
 left join lateral (select e.action from project_budget_live.events e where e.budget_id=b.id
  and e.version<=b.version and e.action in('submit','submit_direct_finance','review','review_second','approve','return','reopen','archive') order by e.version desc,e.id desc limit 1) ev on true
 where (a.rights->'mayView')='true'::jsonb and
  ((b.stage='submitted' and (a.rights->'mayReview')='true'::jsonb)
   or (b.stage='reviewed' and (a.rights->'mayReviewSecond')='true'::jsonb)
   or (b.stage in('submitted','reviewed','procurement_reviewed','finance_submitted') and (a.rights->'mayApprove')='true'::jsonb)
   or (b.stage in('submitted','reviewed','procurement_reviewed','finance_submitted') and (a.rights->'mayReturn')='true'::jsonb)
   or (b.stage='draft' and ev.action='return' and b.created_by=v_actor and ((a.rights->'mayEdit')='true'::jsonb or (a.rights->'maySubmit')='true'::jsonb)));
 j:=public.project_budget_master_workspace();
 select count(distinct x->>'id') into master_count from jsonb_array_elements(j->'requests') x
 where x->'can_review'='true'::jsonb or x->'can_approve'='true'::jsonb or x->'can_return'='true'::jsonb
 or (x->>'state'='returned' and x->>'created_by'=v_actor::text and (j->'can_start'='true'::jsonb or j->'can_edit'='true'::jsonb));
 return n+master_count;
end $function$
;


CREATE OR REPLACE FUNCTION project_budget_live.finance_monitor_budget_rows()
 RETURNS TABLE(company_id uuid, company text, department text, reference text, work_type text, stage text, owner text, waiting_since timestamp with time zone, due_date date)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
  PERFORM budget_v2.require_operations_identity();
  RETURN QUERY
  WITH masters AS (
    SELECT r.company_id AS co,r.department_id AS dep,r.id::text AS ref,
           CASE r.kind WHEN 'customer' THEN 'Customer' WHEN 'project' THEN 'Project'
                       WHEN 'cpr' THEN 'Client Purchase Request' END AS typ,
           CASE r.state WHEN 'department' THEN 'Department Review' WHEN 'finance' THEN 'Finance Approval'
                        ELSE 'Returned' END AS st,
           CASE r.state WHEN 'department' THEN 'Department Manager (role)' WHEN 'finance' THEN 'Finance Manager (role)'
                        ELSE COALESCE(NULLIF(btrim(m.display_name),''),'Initiator (role)') END AS own,
           r.stage_entered_at AS since
    FROM project_budget_live.master_requests r
    LEFT JOIN budget_v2.members m ON m.user_id=r.created_by AND m.active AND m.removed_at IS NULL
    WHERE r.state IN ('department','finance','returned') AND r.kind IN ('customer','project','cpr')
      AND project_budget_live.master_scope(r.company_id,r.department_id)
  ), budgets AS (
    SELECT b.workflow_company_id AS co,b.workflow_owner_department_id AS dep,
           COALESCE(NULLIF(b.temporary_ref,''),b.id::text) AS ref,'Project Budget'::text AS typ,
           (CASE b.stage WHEN 'submitted' THEN 'Finance Approval' WHEN 'reviewed' THEN 'Finance Approval'
                         WHEN 'finance_submitted' THEN 'Finance Approval' WHEN 'procurement_reviewed' THEN 'Finance Approval' ELSE 'Initiator Correction' END) ||
             CASE WHEN ev.action='return' THEN ' (Returned)' ELSE '' END AS st,
           CASE b.stage WHEN 'submitted' THEN 'Finance Manager (role)' WHEN 'reviewed' THEN 'Finance Manager (role)'
                        WHEN 'finance_submitted' THEN 'Finance Manager (role)' WHEN 'procurement_reviewed' THEN 'Finance Manager (role)'
                        ELSE COALESCE(NULLIF(btrim(m.display_name),''),'Initiator (role)') END AS own,
           ev.at AS since
    FROM project_budget_live.budgets b
    LEFT JOIN LATERAL (
      SELECT e.action,e.at
      FROM project_budget_live.events e
      WHERE e.budget_id=b.id AND e.version<=b.version
        AND e.action IN ('submit','submit_direct_finance','review','review_second','approve','return','reopen','archive')
      ORDER BY e.version DESC,e.id DESC LIMIT 1
    ) ev ON TRUE
    LEFT JOIN budget_v2.members m ON m.user_id=b.created_by AND m.active AND m.removed_at IS NULL
    WHERE b.stage IN ('submitted','reviewed','procurement_reviewed','finance_submitted') OR (b.stage='draft' AND ev.action='return')
  ), flow AS (SELECT * FROM masters UNION ALL SELECT * FROM budgets)
  SELECT f.co,c.name::text,d.name::text,f.ref,f.typ,f.st,f.own,f.since,NULL::date
  FROM flow f
  JOIN workspace_org_private.company_departments cd ON cd.company_id=f.co AND cd.shared_department_id=f.dep
  JOIN budget_v2.departments d ON d.id=cd.shared_department_id
  JOIN pras_private.companies c ON c.id=f.co
  WHERE project_budget_live.workflow_role_allowed(f.co,project_budget_live.workflow_company_department(f.co,'finance'),'approver','approve');
END;
$function$
;


CREATE OR REPLACE FUNCTION project_budget_live.editor_companies()
RETURNS jsonb LANGUAGE sql STABLE SET search_path='' AS $$
 WITH authority AS MATERIALIZED (
 SELECT c.id,coalesce(project_budget_live.master_finance_access(c.id),false) fin,coalesce(project_budget_live.controller_allowed(c.id),false) controller FROM pras_private.companies c
 ), raw AS MATERIALIZED (
 SELECT l.company_id,d.id,d.name,project_budget_live.master_scope(l.company_id,d.id) scoped,a.fin,a.controller,
 CASE WHEN a.fin OR a.controller THEN '{}'::jsonb ELSE project_budget_live.budget_scope_flags(l.company_id,d.id) END f
 FROM workspace_org_private.company_departments l JOIN budget_v2.departments d ON d.id=l.shared_department_id JOIN authority a ON a.id=l.company_id
 ), flags AS MATERIALIZED (
 SELECT *,scoped AND (fin OR controller OR (NOT coalesce((f->>'manager')::boolean,false) AND coalesce((f->>'add')::boolean,false))) can_create_budget,
 scoped AND (fin OR controller OR (NOT coalesce((f->>'manager')::boolean,false) AND coalesce((f->>'edit')::boolean,false))) can_edit_budget,
 scoped AND (fin OR controller OR (NOT coalesce((f->>'manager')::boolean,false) AND coalesce((f->>'submit')::boolean,false))) can_submit
 FROM raw
 )
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',c.id,'name',c.name,'departments',
 (SELECT coalesce(jsonb_agg(jsonb_build_object('id',d.id,'name',d.name,
 'can_create_budget',d.can_create_budget,'can_edit_budget',d.can_edit_budget,'can_start',d.can_create_budget AND d.can_submit,'can_edit',d.can_edit_budget AND d.can_submit) ORDER BY d.name,d.id),'[]'::jsonb)
 FROM flags d WHERE d.company_id=c.id)) ORDER BY c.name,c.id),'[]'::jsonb)
 FROM pras_private.companies c WHERE EXISTS(SELECT FROM flags d WHERE d.company_id=c.id AND (d.can_create_budget OR d.can_edit_budget))
$$;


CREATE OR REPLACE FUNCTION workspace_operations_impl.project_budget_catalog()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare depts jsonb; orders jsonb; caps jsonb; co_id uuid; home_department bigint; companies jsonb; shared_orders jsonb;
begin
 perform project_budget_live.workflow_actor_session();
 select h.company_id,h.shared_department_id into co_id,home_department
 from workspace_org_private.employee_home_org h where h.user_id=auth.uid();
 companies:=project_budget_live.editor_companies();
 caps:=coalesce(public.budget_v2_access(),'{}'::jsonb)||jsonb_build_object('can_view',true,'can_input',
   exists(select from jsonb_array_elements(companies) c cross join lateral jsonb_array_elements(c->'departments') d where d->'can_create_budget'='true'::jsonb));
 caps:=caps||jsonb_build_object('report_scopes',to_jsonb(project_budget_live.available_report_kinds()));
 select coalesce(jsonb_agg(jsonb_build_object('name',d.name,'id',d.id,'company_id',l.company_id) order by d.name),'[]'::jsonb) into depts
 from budget_v2.departments d join workspace_org_private.company_departments l on l.shared_department_id=d.id
 where project_budget_live.master_scope(l.company_id,d.id) and EXISTS(SELECT FROM jsonb_array_elements(companies) c CROSS JOIN LATERAL jsonb_array_elements(c->'departments') x WHERE c->>'id'=l.company_id::text AND x->>'id'=d.id::text AND (x->'can_create_budget'='true'::jsonb OR x->'can_edit_budget'='true'::jsonb));
 select coalesce(jsonb_agg(to_jsonb(x) order by x.po),'[]'::jsonb) into orders from (
  select o.id,o.order_number po,coalesce(c.name,'') customer,p.name project,d.name department,d.id department_id,l.company_id,
  p.id project_id,c.id customer_id,o.code erp_code,o.client_po_date,o.contract_value,NULL::numeric gross_value,o.billing_type project_billing_type,o.cost_category project_category,o.billing_type billing_type, o.start_date project_definition_start,o.end_date project_definition_end,o.delivery_date,o.final_payment_date,
  to_char(o.start_date,'YYYY-MM-DD') project_start,to_char(o.end_date,'YYYY-MM-DD') project_end
  from budget_v2.orders o join budget_v2.projects p on p.id=o.project_id
  join budget_v2.departments d on d.id=coalesce(o.primary_department_id,p.department_id)
  join workspace_org_private.company_departments l on l.shared_department_id=d.id
  left join budget_v2.customers c on c.id=coalesce(o.customer_id,p.customer_id)
  where project_budget_live.master_scope(l.company_id,d.id) and nullif(btrim(o.order_number),'') is not null
   and (select count(*) from workspace_org_private.company_departments l where l.shared_department_id=d.id)=1
   and not exists(select from unnest(project_budget_live.shared_depts(o.id)) x(dep) where not project_budget_live.master_scope(l.company_id,x.dep))
   and cardinality(project_budget_live.shared_depts(o.id))>0 AND NOT EXISTS(SELECT FROM unnest(project_budget_live.shared_depts(o.id)) dep WHERE NOT EXISTS(SELECT FROM jsonb_array_elements(companies) cp CROSS JOIN LATERAL jsonb_array_elements(cp->'departments') x WHERE cp->>'id'=l.company_id::text AND x->>'id'=dep::text AND x->'can_create_budget'='true'::jsonb))
 ) x;
 if jsonb_array_length(companies)=0 then shared_orders:='[]'::jsonb;
 else
 SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY x.po,x.id),'[]'::jsonb) INTO shared_orders FROM (
  SELECT o.id,o.order_number po,o.code erp_code,p.id project_id,p.name project,c.id customer_id,c.name customer,
   d.id department_id,d.name department_name,l.company_id,co.name company_name,o.cost_category project_category,
   CASE WHEN EXISTS(SELECT FROM jsonb_array_elements(companies) c CROSS JOIN LATERAL jsonb_array_elements(c->'departments') x WHERE c->>'id'=l.company_id::text AND x->>'id'=d.id::text AND (x->'can_create_budget'='true'::jsonb OR x->'can_edit_budget'='true'::jsonb)) THEN o.start_date END project_definition_start,
   CASE WHEN EXISTS(SELECT FROM jsonb_array_elements(companies) c CROSS JOIN LATERAL jsonb_array_elements(c->'departments') x WHERE c->>'id'=l.company_id::text AND x->>'id'=d.id::text AND (x->'can_create_budget'='true'::jsonb OR x->'can_edit_budget'='true'::jsonb)) THEN o.end_date END project_definition_end,
   CASE WHEN EXISTS(SELECT FROM jsonb_array_elements(companies) c CROSS JOIN LATERAL jsonb_array_elements(c->'departments') x WHERE c->>'id'=l.company_id::text AND x->>'id'=d.id::text AND (x->'can_create_budget'='true'::jsonb OR x->'can_edit_budget'='true'::jsonb)) THEN o.delivery_date END delivery_date,
   CASE WHEN EXISTS(SELECT FROM jsonb_array_elements(companies) c CROSS JOIN LATERAL jsonb_array_elements(c->'departments') x WHERE c->>'id'=l.company_id::text AND x->>'id'=d.id::text AND (x->'can_create_budget'='true'::jsonb OR x->'can_edit_budget'='true'::jsonb)) THEN o.final_payment_date END final_payment_date,o.billing_type,
   CASE WHEN EXISTS(SELECT FROM jsonb_array_elements(companies) c CROSS JOIN LATERAL jsonb_array_elements(c->'departments') x WHERE c->>'id'=l.company_id::text AND x->>'id'=d.id::text AND (x->'can_create_budget'='true'::jsonb OR x->'can_edit_budget'='true'::jsonb)) THEN o.client_po_date END client_po_date
  FROM budget_v2.orders o JOIN budget_v2.projects p ON p.id=o.project_id
  JOIN budget_v2.customers c ON c.id=coalesce(o.customer_id,p.customer_id)
  JOIN budget_v2.departments d ON d.id=coalesce(o.primary_department_id,p.department_id)
  JOIN workspace_org_private.company_departments l ON l.shared_department_id=d.id JOIN pras_private.companies co ON co.id=l.company_id
  WHERE project_budget_live.master_scope(l.company_id,d.id) AND nullif(btrim(o.order_number),'') IS NOT NULL
   AND c.id=p.customer_id AND (p.budget_shared_global OR (EXISTS(SELECT FROM workspace_org_private.company_departments lp WHERE lp.shared_department_id=p.department_id AND project_budget_live.master_scope(lp.company_id,p.department_id))
    AND EXISTS(SELECT FROM budget_v2.department_customers dc WHERE dc.customer_id=p.customer_id AND dc.department_id=p.department_id)))
 ) x;
 end if;
 return jsonb_build_object('access',caps,'departments',depts,'orders',orders,'companies',companies,'company_id',co_id,'company',(select c.name from pras_private.companies c where c.id=co_id),'shared_orders',shared_orders);
end
$function$
;


CREATE OR REPLACE FUNCTION public.project_budget_department_bulk(p_company uuid, p_department bigint, p_year integer, p_rows jsonb, p_confirm text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE j jsonb; x record; m date; k text; c text; amount_value numeric; sr text; center text; pr bigint; po bigint; fp text; prior project_budget_live.department_bulk_batch; goals jsonb; preparations jsonb; summary jsonb; saved_goals jsonb; output jsonb;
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
  IF k IS NULL OR k NOT IN ('goal_revenue','goal_cost','goal_capital','project_prepare_revenue','project_prepare_cost') OR c IS NULL OR c IS DISTINCT FROM j->>'category' OR j->>'month' IS DISTINCT FROM to_char(m,'YYYY-MM-DD') OR amount_value IS NULL OR amount_value<0 OR amount_value<>round(amount_value,2) OR amount_value>9999999999999999.99
   OR length(sr) NOT BETWEEN 1 AND 200 OR length(center)>200 OR center~'(^/|/$|//|[[:space:]]/|/[[:space:]])' OR coalesce(j->>'lineId','')!~'^[A-Za-z0-9_-]{1,80}$'
   OR (k IN ('goal_revenue','project_prepare_revenue'))<>(c='revenue')
   OR ((k='goal_capital')<>(c='capital_asset_additions'))
   OR (c NOT IN('revenue','capital_asset_additions') AND NOT EXISTS(SELECT FROM jsonb_array_elements(project_budget_live.company_cost_categories(p_company)) v WHERE v->>'category_key'=c AND coalesce((v->>'enabled')::boolean,false)))
   THEN RAISE EXCEPTION 'Invalid row kind, category, amount, reference or center path'; END IF;
  IF k LIKE 'project_prepare_%' THEN
   IF pr IS NULL OR po IS NULL OR pr::text IS DISTINCT FROM j->>'projectId' OR po::text IS DISTINCT FROM j->>'orderId' OR NOT coalesce(project_budget_live.annual_validate_project(p_company,p_department,pr),false)
    OR NOT coalesce(project_budget_live.budget_scoped_role(p_company,p_department,'entry','add'),false)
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
 SELECT q->>'month' m1,CASE q->>'kind' WHEN 'goal_revenue' THEN 'revenue' WHEN 'goal_capital' THEN 'capital' ELSE 'cost' END kind1,q->>'category' cat,sum((q->>'amount')::numeric) amt FROM jsonb_array_elements(p_rows) q WHERE q->>'kind' IN('goal_revenue','goal_cost','goal_capital') GROUP BY 1,2,3) g;
 SELECT coalesce(jsonb_agg(q ORDER BY q->>'projectId',q->>'orderId',q->>'lineId'),'[]') INTO preparations FROM jsonb_array_elements(p_rows) q WHERE q->>'kind' LIKE 'project_prepare_%';
 IF EXISTS(SELECT FROM jsonb_array_elements(goals) q WHERE (q->>'amount')::numeric>9999999999999999.99) THEN RAISE EXCEPTION 'Aggregated budget amount exceeds supported range';END IF;
 IF EXISTS(SELECT FROM jsonb_array_elements(goals) q JOIN project_budget_live.annual_baseline b ON b.company_id=p_company AND b.department_id=p_department AND b.fiscal_year=p_year AND b.month=(q->>'month')::date AND b.kind=q->>'kind' AND b.category=q->>'category')
 THEN RAISE EXCEPTION 'Workbook overlaps an existing annual goal. No rows changed; reconcile manually.';END IF;
 summary:=jsonb_build_object('fingerprint',fp,'goalRows',goals,'projectPreparations',preparations,'sourceCount',jsonb_array_length(p_rows),'alreadyImported',false);
 IF p_confirm IS NULL THEN RETURN summary; END IF;
 IF jsonb_array_length(goals)>0 THEN saved_goals:=public.project_budget_baseline_save(p_company,p_year,goals,true); ELSE saved_goals:=jsonb_build_object('rows','[]'::jsonb);END IF;
 output:=summary||jsonb_build_object('savedGoals',saved_goals,'committed',true);
 INSERT INTO project_budget_live.department_bulk_batch(company_id,department_id,fiscal_year,fingerprint,source_rows,result) VALUES(p_company,p_department,p_year,fp,p_rows,output);
 RETURN output;
END $function$;

CREATE OR REPLACE FUNCTION public.project_budget_department_project_batch(p_company uuid, p_department bigint, p_docs jsonb, p_confirm text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
 SET lock_timeout TO '3s'
AS $function$
DECLARE fp text; prior project_budget_live.department_project_batch;j jsonb; h jsonb; headers jsonb; orders bigint[]; saved project_budget_live.budgets; ids jsonb:='[]'; outcome jsonb; order_id bigint; draft_id uuid;
BEGIN
 PERFORM project_budget_live.annual_identity();
 IF p_company IS NULL OR p_department IS NULL OR NOT coalesce(project_budget_live.annual_edit(p_company,p_department),false)
 OR NOT coalesce(project_budget_live.budget_scoped_role(p_company,p_department,'entry','add'),false) THEN RAISE EXCEPTION 'Initiator permission required in department' USING ERRCODE='42501';END IF;
 IF jsonb_typeof(p_docs) IS DISTINCT FROM 'array' OR jsonb_array_length(p_docs) NOT BETWEEN 1 AND 10 OR octet_length(p_docs::text)>1500000 THEN RAISE EXCEPTION 'Invalid detailed project batch';END IF;
 fp:=encode(sha256(convert_to(p_docs::text,'UTF8')),'hex');IF p_confirm IS NOT NULL AND p_confirm<>fp THEN RAISE EXCEPTION 'Project batch changed after preview';END IF;
 IF p_confirm IS NOT NULL THEN
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(p_company::text||'/'||p_department::text||'/projects',0));
  -- Conflicts with normal INSERT/UPDATE/DELETE row-exclusive locks. Acquire
  -- before the existing-budget check; readers unaffected, wait bounded by 3s.
  LOCK TABLE project_budget_live.budgets IN SHARE ROW EXCLUSIVE MODE;
 END IF;
 SELECT * INTO prior FROM project_budget_live.department_project_batch b WHERE b.company_id=p_company AND b.department_id=p_department AND b.fingerprint=fp;
 IF FOUND THEN
  IF EXISTS(SELECT FROM jsonb_array_elements(prior.result->'drafts') d WHERE NOT EXISTS(
   SELECT FROM project_budget_live.budgets b WHERE b.id=(d->>'id')::uuid AND b.workflow_company_id=p_company AND b.workflow_owner_department_id=p_department
   AND b.reference_order_id=(d->>'orderId')::bigint AND b.version>=(d->>'version')::int)) THEN RAISE EXCEPTION 'Previously imported draft identity unavailable; reconcile existing batch without another import';END IF;
  RETURN prior.result||jsonb_build_object('alreadyImported',true);
 END IF;
 SELECT array_agg((v->>'sharedReferenceOrderId')::bigint) INTO orders FROM jsonb_array_elements(p_docs) v;
 IF p_confirm IS NOT NULL THEN PERFORM 1 FROM budget_v2.orders o WHERE o.id=ANY(orders) ORDER BY o.id FOR SHARE; END IF;
 headers:=public.project_budget_department_project_headers(p_company,p_department,orders);
 IF EXISTS(SELECT FROM jsonb_array_elements(p_docs) v GROUP BY v->>'id' HAVING count(*)>1) THEN RAISE EXCEPTION 'Duplicate draft identifier';END IF;
 FOR j IN SELECT value FROM jsonb_array_elements(p_docs) LOOP
  draft_id:=(j->>'id')::uuid;order_id:=(j->>'sharedReferenceOrderId')::bigint;
  SELECT v INTO h FROM jsonb_array_elements(headers) v WHERE (v->>'orderId')::bigint=order_id;
  IF h IS NULL OR h->>'existingBudget' IS DISTINCT FROM 'false' OR draft_id IS NULL OR EXISTS(SELECT FROM project_budget_live.budgets b WHERE b.id=draft_id)
  OR (j->>'companyId')::uuid IS DISTINCT FROM p_company OR (j->>'departmentId')::bigint IS DISTINCT FROM p_department
  OR j->>'independentReference' IS DISTINCT FROM 'true' OR j->>'type' IS DISTINCT FROM 'Industrial Construction & Fabrication'
  OR j->>'constructionBudgetVersion' IS DISTINCT FROM '1' OR j->>'orderStatus' IS DISTINCT FROM 'Purchase order received'
  OR (j->>'sharedOrderId')::bigint IS DISTINCT FROM order_id OR (j->>'sourceProjectId')::bigint IS DISTINCT FROM (h->>'projectId')::bigint
  OR (j->>'sourceCustomerId')::bigint IS DISTINCT FROM (h->>'customerId')::bigint OR j->>'po' IS DISTINCT FROM h->>'po'
  OR (j->>'projectValueBeforeVat')::numeric IS NULL OR (j->>'projectValueBeforeVat')::numeric<=0 OR (h->>'contractValue')::numeric IS NULL OR (j->>'projectValueBeforeVat')::numeric>(h->>'contractValue')::numeric
  OR (h->>'start' IS NOT NULL AND j->>'projectStart' IS DISTINCT FROM h->>'start') OR(h->>'end' IS NOT NULL AND j->>'projectEnd' IS DISTINCT FROM h->>'end')
  OR (h->>'delivery' IS NOT NULL AND j->>'projectDelivery' IS DISTINCT FROM h->>'delivery') OR(h->>'final' IS NOT NULL AND j->>'projectFinalPayment' IS DISTINCT FROM h->>'final') OR(h->>'poDate' IS NOT NULL AND j->>'poDate' IS DISTINCT FROM h->>'poDate')
  OR jsonb_typeof(j#>'{data,actual}') IS DISTINCT FROM 'object' OR EXISTS(SELECT FROM jsonb_each(j#>'{data,actual}') a WHERE a.value<>'[]'::jsonb)
  OR NOT EXISTS(SELECT FROM jsonb_each(j#>'{data,plan}') a WHERE a.key<>'billing' AND jsonb_array_length(a.value)>0)
  THEN RAISE EXCEPTION 'Project document identity, terms or initial draft state invalid; existing budgets are never overwritten' USING ERRCODE='22023'; END IF;
 END LOOP;
 -- Whole-batch save with normal server-side validators, keys, projections,
 -- security checks and draft workflow. Preview discards all effects.
 BEGIN
  FOR j IN SELECT value FROM jsonb_array_elements(p_docs) LOOP
   draft_id:=(j->>'id')::uuid;order_id:=(j->>'sharedReferenceOrderId')::bigint;
   PERFORM public.project_budget_action(draft_id,0,'save',j);
   SELECT * INTO saved FROM project_budget_live.budgets b WHERE b.id=draft_id;
   IF NOT FOUND OR saved.stage<>'draft' OR saved.version<>1 OR saved.workflow_company_id IS DISTINCT FROM p_company OR saved.workflow_owner_department_id IS DISTINCT FROM p_department OR saved.reference_order_id IS DISTINCT FROM order_id THEN RAISE EXCEPTION 'Save did not produce the requested independent draft';END IF;
   ids:=ids||jsonb_build_array(jsonb_build_object('id',saved.id,'orderId',saved.reference_order_id::text,'projectId',saved.reference_project_id::text,'stage',saved.stage,'version',saved.version));
  END LOOP;
  IF p_confirm IS NULL THEN RAISE SQLSTATE 'ZB001' USING MESSAGE='Discard preview savepoint';END IF;
 EXCEPTION WHEN SQLSTATE 'ZB001' THEN
  IF p_confirm IS NOT NULL THEN RAISE;END IF;
 END;
 outcome:=jsonb_build_object('fingerprint',fp,'drafts',ids,'committed',p_confirm IS NOT NULL,'alreadyImported',false,'projectCount',jsonb_array_length(p_docs));
 IF p_confirm IS NOT NULL THEN INSERT INTO project_budget_live.department_project_batch(company_id,department_id,fingerprint,result) VALUES(p_company,p_department,fp,outcome);END IF;
 RETURN outcome;
END $function$
;


CREATE OR REPLACE FUNCTION public.project_budget_department_project_choices(p_company uuid, p_department bigint, p_search text DEFAULT ''::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE rows jsonb;
BEGIN
 PERFORM project_budget_live.annual_identity();
 IF p_company IS NULL OR p_department IS NULL OR NOT coalesce(project_budget_live.annual_edit(p_company,p_department),false)
 OR NOT coalesce(project_budget_live.budget_scoped_role(p_company,p_department,'entry','add'),false) THEN RAISE EXCEPTION 'Initiator permission required in selected department' USING ERRCODE='42501';END IF;
 IF length(coalesce(p_search,''))>120 THEN RAISE EXCEPTION 'Search term too long';END IF;
 SELECT coalesce(jsonb_agg(to_jsonb(q)),'[]') INTO rows FROM (
 SELECT o.id::text "orderId",o.project_id::text "projectId",p.name project,c.name customer,o.order_number po,o.contract_value "contractValue",
 o.start_date start,o.end_date "end",o.delivery_date delivery,o.final_payment_date final,o.client_po_date "poDate"
 FROM budget_v2.orders o JOIN budget_v2.projects p ON p.id=o.project_id JOIN budget_v2.customers c ON c.id=coalesce(o.customer_id,p.customer_id)
 WHERE o.closed_at IS NULL AND nullif(btrim(o.order_number),'') IS NOT NULL AND lower(btrim(o.order_number)) !~ '^(no[[:space:]_-]*po([[:space:]_-]|$)|preliminar)'
 AND o.cost_category='Industrial Construction & Fabrication' AND o.contract_value>0
 AND workspace_org_private.shared_project_order_company(o.id)=p_company AND coalesce(project_budget_live.annual_validate_project(p_company,p_department,p.id),false)
 AND (o.primary_department_id=p_department OR p_department=ANY(o.secondary_department_ids) OR EXISTS(SELECT FROM budget_v2.order_departments od WHERE od.order_id=o.id AND od.department_id=p_department))
 AND NOT EXISTS(SELECT FROM project_budget_live.budgets b WHERE b.workflow_company_id=p_company AND b.workflow_owner_department_id=p_department AND coalesce(b.reference_order_id,b.source_order_id)=o.id)
 AND (strpos(lower(o.order_number),lower(btrim(coalesce(p_search,''))))>0 OR strpos(lower(p.name),lower(btrim(coalesce(p_search,''))))>0 OR strpos(lower(c.name),lower(btrim(coalesce(p_search,''))))>0)
 ORDER BY o.order_number,o.id LIMIT 50
 ) q;
 RETURN rows;
END $function$
;


CREATE OR REPLACE FUNCTION public.project_budget_department_project_headers(p_company uuid, p_department bigint, p_orders bigint[])
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE rows jsonb;
BEGIN
 PERFORM project_budget_live.annual_identity();
 IF p_company IS NULL OR p_department IS NULL OR NOT coalesce(project_budget_live.annual_edit(p_company,p_department),false)
 OR NOT coalesce(project_budget_live.budget_scoped_role(p_company,p_department,'entry','add'),false) THEN RAISE EXCEPTION 'Initiator permission required in selected department' USING ERRCODE='42501';END IF;
 IF cardinality(p_orders) IS NULL OR cardinality(p_orders) NOT BETWEEN 1 AND 10 OR cardinality(p_orders)<>(SELECT count(DISTINCT x) FROM unnest(p_orders) x) THEN RAISE EXCEPTION 'Select 1–10 distinct existing purchase orders';END IF;
 SELECT coalesce(jsonb_agg(jsonb_build_object('orderId',o.id::text,'projectId',o.project_id::text,'customerId',c.id::text,'companyId',p_company,
 'departmentId',p_department::text,'department',d.name,'project',p.name,'customer',c.name,'type',o.cost_category,'po',o.order_number,
 'contractValue',o.contract_value,'start',o.start_date,'end',o.end_date,'delivery',o.delivery_date,'final',o.final_payment_date,'poDate',o.client_po_date,
 'existingBudget',EXISTS(SELECT FROM project_budget_live.budgets b WHERE b.workflow_company_id=p_company AND b.workflow_owner_department_id=p_department AND coalesce(b.reference_order_id,b.source_order_id)=o.id)) ORDER BY o.id),'[]') INTO rows
 FROM budget_v2.orders o JOIN budget_v2.projects p ON p.id=o.project_id JOIN budget_v2.customers c ON c.id=coalesce(o.customer_id,p.customer_id)
 JOIN budget_v2.departments d ON d.id=p_department
 WHERE o.id=ANY(p_orders) AND o.closed_at IS NULL AND nullif(btrim(o.order_number),'') IS NOT NULL
 AND lower(btrim(o.order_number)) !~ '^(no[[:space:]_-]*po([[:space:]_-]|$)|preliminar)' AND o.cost_category='Industrial Construction & Fabrication'
 AND workspace_org_private.shared_project_order_company(o.id)=p_company AND coalesce(project_budget_live.annual_validate_project(p_company,p_department,p.id),false)
 AND (o.primary_department_id=p_department OR p_department=ANY(o.secondary_department_ids) OR EXISTS(SELECT FROM budget_v2.order_departments od WHERE od.order_id=o.id AND od.department_id=p_department));
 IF jsonb_array_length(rows)<>cardinality(p_orders) THEN RAISE EXCEPTION 'One or more selected POs is unavailable in this department' USING ERRCODE='42501';END IF;
 RETURN rows;
END $function$
;


CREATE OR REPLACE FUNCTION public.project_budget_material_history(p_order bigint, p_department bigint, p_query text, p_unit text DEFAULT NULL::text, p_currency text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
 company uuid; home_department bigint; owner_department bigint; deps bigint[];
 needle text:=lower(btrim(coalesce(p_query,'')));
 unit_filter text:=nullif(regexp_replace(lower(btrim(coalesce(p_unit,''))),'[[:space:]]+',' ','g'),'');
 currency_filter text:=nullif(upper(btrim(coalesce(p_currency,''))),'');
begin
 perform project_budget_live.workflow_actor_session();
 select h.company_id,h.shared_department_id into company,home_department
 from workspace_org_private.employee_home_org h where h.user_id=auth.uid();
 select coalesce(o.primary_department_id,p.department_id) into owner_department
 from budget_v2.orders o join budget_v2.projects p on p.id=o.project_id
 join budget_v2.departments d on d.id=coalesce(o.primary_department_id,p.department_id)
 where o.id=p_order and nullif(btrim(o.order_number),'') is not null;
 deps:=project_budget_live.shared_depts(p_order);
 if company is null or home_department is null or p_department is distinct from home_department
    or owner_department is distinct from home_department or not coalesce(home_department=any(deps),false)
    or not project_budget_live.budget_scoped_role(company,home_department,'entry','add')
    or not project_budget_live.workflow_allowed_for_all(company,deps,'entry','add')
    or exists(select 1 from unnest(deps) x(dept) where
      (select count(*) from workspace_org_private.company_departments l where l.shared_department_id=x.dept)<>1
      or not exists(select 1 from workspace_org_private.company_departments l where l.shared_department_id=x.dept and l.company_id=company))
 then raise exception 'Budget initiation access is required for this purchase request' using errcode='42501'; end if;
 if char_length(needle) not between 2 and 120 or char_length(coalesce(unit_filter,''))>50
      or (currency_filter is not null and currency_filter !~ '^[A-Z]{3}$') then
   raise exception 'Enter a material code or at least two characters, and valid optional unit/currency' using errcode='22023';
 end if;
 if unit_filter in ('pc','pcs','piece','pieces','piece (pc)') then unit_filter:='piece'; end if;
 return (with materials as (
   select m.id,m.item_code,m.description from budget_v2.pricing_item_master m
   where strpos(lower(m.item_code),needle)>0 or strpos(lower(m.description),needle)>0
   order by (lower(m.item_code)=needle) desc,m.item_code,m.id limit 20
 ), normalized as (
   select h.item_id,h.unit_price,h.quantity,upper(btrim(h.currency)) currency,
          nullif(regexp_replace(lower(btrim(h.unit)),'[[:space:]]+',' ','g'),'') u
   from budget_v2.pricing_historical_purchases h join materials m on m.id=h.item_id
   where h.department_id=p_department and h.quantity>0 and h.unit_price>0
     and h.quantity<'Infinity'::numeric and h.unit_price<'Infinity'::numeric
 ), keyed as (
   select item_id,unit_price,quantity,currency,case when u in ('pc','pcs','piece','pieces','piece (pc)') then 'piece' else u end unit
   from normalized where u is not null and currency ~ '^[A-Z]{3}$'
 ), rates as (
   select item_id,unit,currency,round(sum(unit_price*quantity)/sum(quantity),6) weighted_average,
          round(min(unit_price),6) lowest
   from keyed where (unit_filter is null or unit=unit_filter) and (currency_filter is null or currency=currency_filter)
   group by item_id,unit,currency
 )
 select coalesce(jsonb_agg(jsonb_build_object('id',m.id,'code',m.item_code,'description',m.description,
   'rates',coalesce((select jsonb_agg(jsonb_build_object('unit',r.unit,'currency',r.currency,
    'weighted_average',r.weighted_average::text,'lowest',r.lowest::text) order by r.unit,r.currency) from rates r where r.item_id=m.id),'[]'))
   order by (lower(m.item_code)=needle) desc,m.item_code,m.id),'[]') from materials m);
end;
$function$
;


COMMIT;
