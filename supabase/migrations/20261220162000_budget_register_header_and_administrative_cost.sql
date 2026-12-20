-- Retain current shared masters, workflows, scopes and grants. No data deletion.
-- VAT-inclusive total is entered from the document, not inferred from generated 15% legacy column.
CREATE OR REPLACE FUNCTION project_budget_live.amount(category text, r jsonb)
 RETURNS numeric
 LANGUAGE plpgsql
 IMMUTABLE
 SET search_path TO ''
AS $function$
DECLARE a date; b date; nd int; days_count numeric; divisor numeric; factor numeric; k numeric; mode text;
BEGIN
 mode:=r->>'mode';
 IF mode IN ('Monthly','Weekly') THEN
   IF mode='Monthly' THEN a:=project_budget_live.dt((r->>'date')||'-01'); ELSE a:=project_budget_live.dt(r->>'date'); END IF;
   IF a IS NULL THEN RAISE EXCEPTION 'Missing cost period'; END IF;
   RETURN round(project_budget_live.num(r->>'amount'),2);
 END IF;
 IF mode IS DISTINCT FROM 'Detailed' THEN RAISE EXCEPTION 'Invalid cost entry mode'; END IF;
 IF nullif(btrim(coalesce(r->>'item',r->>'job')),'') IS NULL THEN RAISE EXCEPTION 'Detailed cost description required'; END IF;
 IF category='administrative' THEN
   IF project_budget_live.dt(r->>'date') IS NULL THEN RAISE EXCEPTION 'Cost date required'; END IF;
   RETURN round(project_budget_live.num(r->>'amount'),2);
 END IF;
 IF category IN ('materials','services','supplies') THEN
   IF project_budget_live.dt(r->>'date') IS NULL THEN RAISE EXCEPTION 'Cost date required'; END IF;
   RETURN round(project_budget_live.num(r->>'qty')*project_budget_live.num(r->>'rate'),2);
 END IF;
 a:=project_budget_live.dt(r->>'start'); b:=project_budget_live.dt(r->>'end'); nd:=b-a+1;
 IF nd IS NULL OR nd NOT BETWEEN 1 AND 36600 THEN RAISE EXCEPTION 'Invalid cost dates'; END IF;
 IF category='contract' THEN RETURN round(project_budget_live.num(r->>'amount'),2); END IF;
 IF category='equipment' THEN
  k:=project_budget_live.num(r->>'daily');
  IF k=0 THEN k:=project_budget_live.num(r->>'monthly')/nullif(project_budget_live.num(r->>'divisor'),0); END IF;
  RETURN round(nd*k,2);
 END IF;
 IF category='labor' THEN
  divisor:=project_budget_live.num(r->>'divisor');
  IF nullif(r->>'days','') IS NOT NULL THEN days_count:=project_budget_live.num(r->>'days');
  ELSE SELECT count(*) INTO days_count FROM generate_series(0,nd-1) g WHERE CASE coalesce(nullif(r->>'pattern',''),'Sun–Thu')
    WHEN 'Sun–Thu' THEN extract(dow from a+g) NOT IN (5,6) WHEN 'Mon–Fri' THEN extract(dow from a+g) NOT IN (0,6) ELSE true END; END IF;
  IF days_count>nd THEN RAISE EXCEPTION 'Workday override exceeds date range'; END IF;
  RETURN round((project_budget_live.num(r->>'monthly')/nullif(divisor,0))*days_count*(1+project_budget_live.num(r->>'benefits')/100),2);
 END IF;
 IF category='assets' THEN
  divisor:=project_budget_live.num(r->>'life');
  IF divisor=0 OR project_budget_live.num(r->>'residual')>project_budget_live.num(r->>'cost') OR project_budget_live.num(r->>'allocation')>100 THEN RAISE EXCEPTION 'Invalid depreciation inputs'; END IF;
  SELECT sum((least(b,(s+interval '1 month - 1 day')::date)-greatest(a,s::date)+1)::numeric / extract(day from s+interval '1 month - 1 day')) INTO factor
  FROM generate_series(date_trunc('month',a::timestamp),date_trunc('month',b::timestamp),interval '1 month') s;
  RETURN round((project_budget_live.num(r->>'cost')-project_budget_live.num(r->>'residual'))/divisor * least(divisor,factor) * coalesce(nullif(r->>'allocation','')::numeric,100)/100,2);
 END IF;
 RAISE EXCEPTION 'Unsupported cost category';
END $function$;

CREATE OR REPLACE FUNCTION project_budget_live.patch_actuals_only(original jsonb, patch jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 IMMUTABLE
 SET search_path TO ''
AS $function$
declare output jsonb:=original; field record;
begin
 if jsonb_typeof(original->'data'->'actual') is distinct from 'object'
   or jsonb_typeof(patch) is distinct from 'object' or patch='{}'::jsonb
 then raise exception 'Send actual cost groups only' using errcode='22023';end if;
 if exists(select from jsonb_each(patch) x
   where x.key not in ('materials','labor','equipment','services','contract','assets','supplies','administrative')
     or jsonb_typeof(x.value) is distinct from 'array')
 then raise exception 'Send actual cost groups only' using errcode='22023';end if;
 for field in select * from jsonb_each(patch) loop
  output:=jsonb_set(output,array['data','actual',field.key],field.value,true);
 end loop;
 return output;
end
$function$;

CREATE OR REPLACE FUNCTION project_budget_live.validate_document(doc jsonb, base_ids bigint[])
 RETURNS bigint[]
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE l text; cat text; rows jsonb; r jsonb; existing bigint[]:=base_ids; d bigint; amt numeric; tx jsonb; line_count int:=0; net_value text; gross_value text;
BEGIN
 net_value:=nullif(btrim(doc->>'projectValueBeforeVat'),'');
 gross_value:=nullif(btrim(doc->>'projectValueAfterVat'),'');
 IF (net_value IS NOT NULL AND net_value !~ '^[0-9]{1,15}(\.[0-9]{1,2})?$')
 OR (gross_value IS NOT NULL AND gross_value !~ '^[0-9]{1,15}(\.[0-9]{1,2})?$') THEN
  RAISE EXCEPTION 'Project values must be non-negative amounts with at most two decimal places' USING ERRCODE='22023';
 END IF;
 IF net_value IS NOT NULL AND gross_value IS NOT NULL AND gross_value::numeric<net_value::numeric THEN
  RAISE EXCEPTION 'Value including VAT cannot be below value excluding VAT' USING ERRCODE='22023';
 END IF;
 existing:=existing||project_budget_live.dept(doc->>'department');
 IF EXISTS(SELECT 1 FROM jsonb_each(coalesce(doc->'rates','{}'::jsonb)) a CROSS JOIN LATERAL jsonb_each(a.value) v WHERE project_budget_live.num(v.value#>>'{}')>100) THEN RAISE EXCEPTION 'Project overhead rates cannot exceed 100%%'; END IF;
 IF EXISTS(SELECT 1 FROM jsonb_each(coalesce(doc->'departmentAllocation','{}'::jsonb)) v WHERE project_budget_live.num(v.value#>>'{}')>100) THEN RAISE EXCEPTION 'Department allocations cannot exceed 100%%'; END IF;
 IF (doc ? 'rates' AND jsonb_typeof(doc->'rates') IS DISTINCT FROM 'object') OR (doc ? 'departmentAllocation' AND jsonb_typeof(doc->'departmentAllocation') IS DISTINCT FROM 'object') THEN RAISE EXCEPTION 'Invalid budget percentages'; END IF;
 IF jsonb_typeof(doc->'data') IS DISTINCT FROM 'object' THEN RAISE EXCEPTION 'Invalid budget data'; END IF;
 FOR l IN SELECT unnest(ARRAY['plan','actual']) LOOP
  IF jsonb_typeof(doc->'data'->l) IS DISTINCT FROM 'object' THEN RAISE EXCEPTION 'Invalid budget entry set'; END IF;
  FOR cat,rows IN SELECT key,value FROM jsonb_each(doc->'data'->l) LOOP
   IF cat NOT IN ('materials','labor','equipment','services','contract','assets','supplies','administrative','billing') OR jsonb_typeof(rows)<>'array' THEN RAISE EXCEPTION 'Invalid cost category or row set'; END IF;
   IF cat='administrative' AND jsonb_array_length(rows)>0 AND project_budget_live.num(doc->'rates'->l->>'admin')<>0 THEN
     RAISE EXCEPTION 'Choose direct administrative costs or the legacy administrative allocation, not both';
   END IF;
   line_count:=line_count+jsonb_array_length(rows);
   IF line_count>2000 THEN RAISE EXCEPTION 'This budget is above the current 2,000 row limit'; END IF;
   IF cat='billing' THEN
     PERFORM project_budget_live.validate_billing(l,rows);
   ELSE
     IF (SELECT count(DISTINCT ((x->>'mode')='Detailed')) FROM jsonb_array_elements(rows) x)>1 THEN RAISE EXCEPTION 'A cost category cannot mix summary and detailed entries'; END IF;
     FOR r IN SELECT value FROM jsonb_array_elements(rows) LOOP
       d:=project_budget_live.dept(r->>'department');existing:=array_append(existing,d);
       amt:=project_budget_live.amount(cat,r);
       IF amt IS NULL OR amt<=0 OR coalesce(r->>'class','') NOT IN ('Fixed OPEX','Variable OPEX','CAPEX / investment') THEN RAISE EXCEPTION 'Each cost requires a valid class and positive amount'; END IF;
       IF l='actual' AND project_budget_live.norm(r->>'source')='' THEN RAISE EXCEPTION 'An actual cost must have a posting reference'; END IF;
     END LOOP;
   END IF;
  END LOOP;
 END LOOP;
 FOR r IN SELECT value FROM jsonb_array_elements(coalesce(doc->'allocationDepartments','[]'::jsonb)) LOOP
  existing:=array_append(existing,project_budget_live.dept(r#>>'{}'));
 END LOOP;
 RETURN ARRAY(SELECT DISTINCT x FROM unnest(existing) x ORDER BY x);
END $function$;

CREATE OR REPLACE FUNCTION workspace_operations_impl.project_budget_catalog()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare depts jsonb; orders jsonb; caps jsonb; co_id uuid; home_department bigint;
begin
 perform project_budget_live.workflow_actor_session();
 select h.company_id,h.shared_department_id into co_id,home_department
 from workspace_org_private.employee_home_org h where h.user_id=auth.uid();
 caps:=coalesce(public.budget_v2_access(),'{}'::jsonb)||jsonb_build_object('can_view',true,'can_input',
   exists(select from workspace_org_private.company_departments d where d.company_id=co_id and project_budget_live.master_scope(co_id,d.shared_department_id) and project_budget_live.workflow_role_allowed(co_id,d.shared_department_id,'entry','add')));
 select coalesce(jsonb_agg(jsonb_build_object('name',d.name,'id',d.id) order by d.name),'[]'::jsonb) into depts
 from budget_v2.departments d
 where project_budget_live.master_scope(co_id,d.id) and (project_budget_live.workflow_role_allowed(co_id,d.id,'entry','add') or project_budget_live.workflow_role_allowed(co_id,d.id,'entry','edit'));
 select coalesce(jsonb_agg(to_jsonb(x) order by x.po),'[]'::jsonb) into orders from (
  select o.id,o.order_number po,coalesce(c.name,'') customer,p.name project,d.name department,d.id department_id,
  p.id project_id,c.id customer_id,o.code erp_code,o.client_po_date,o.contract_value,NULL::numeric gross_value,p.billing_type project_billing_type,p.cost_category project_category,o.billing_type billing_type, p.start_date project_definition_start,p.end_date project_definition_end,p.delivery_date,p.final_payment_date,
  to_char(o.start_date,'YYYY-MM-DD') project_start,to_char(o.end_date,'YYYY-MM-DD') project_end
  from budget_v2.orders o join budget_v2.projects p on p.id=o.project_id
  join budget_v2.departments d on d.id=coalesce(o.primary_department_id,p.department_id)
  left join budget_v2.customers c on c.id=coalesce(o.customer_id,p.customer_id)
  where project_budget_live.master_scope(co_id,d.id) and nullif(btrim(o.order_number),'') is not null
   and (select count(*) from workspace_org_private.company_departments l where l.shared_department_id=d.id)=1
   and project_budget_live.workflow_allowed_for_all(co_id,project_budget_live.shared_depts(o.id),'entry','add')
 ) x;
 return jsonb_build_object('access',caps,'departments',depts,'orders',orders,'company',(select c.name from pras_private.companies c where c.id=co_id));
end
$function$;

CREATE OR REPLACE FUNCTION workspace_operations_impl.project_budget_action(p_id uuid, p_version integer, p_action text, p_payload jsonb DEFAULT NULL::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE old project_budget_live.budgets; saved project_budget_live.budgets; doc jsonb; o record; ids bigint[]; current_ids bigint[]; source_id bigint; po_key text; ref text;
 has_record boolean; rights jsonb; co_id uuid; owner_id bigint;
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
 IF p_action='save_actual_costs' THEN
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
   owner_id:=project_budget_live.dept(p_payload->>'department');
   IF NOT project_budget_live.master_scope(co_id,owner_id) OR NOT project_budget_live.workflow_role_allowed(co_id,owner_id,'entry','add') THEN
    RAISE EXCEPTION 'Initiator permission required in the primary department' USING ERRCODE='42501';
   END IF;
  END IF;
  IF p_id IS NULL OR jsonb_typeof(p_payload) IS DISTINCT FROM 'object' OR octet_length(p_payload::text)>1500000 THEN RAISE EXCEPTION 'Invalid budget payload'; END IF;
  ref:=CASE WHEN has_record THEN old.temporary_ref ELSE upper(p_payload->>'ref') END;
  doc:=p_payload - ARRAY['id','ref','sharedOrderId','version','workflow','updatedAt','mayEdit','maySubmit','mayView','mayReview','mayReviewSecond','mayApprove','mayReturn','mayEnterActualCosts','mayEditOtherActuals','mayViewReports','mayExportReports','mayReopen','mayArchive','createdBy','sample','approvedBudget','projectValueHeaderVersion','companyName','company'];
  doc:=doc||jsonb_build_object('companyName',(select c.name from pras_private.companies c where c.id=co_id));
  IF NOT has_record OR old.document->>'projectValueHeaderVersion'='1' THEN
   doc:=doc||jsonb_build_object('projectValueHeaderVersion',1);
  END IF;
  IF coalesce(doc->>'type','') NOT IN ('Build & Operate / Monthly Rental','Industrial Construction & Fabrication','Local or Imported Supply','Technical Services') THEN RAISE EXCEPTION 'Choose a project type'; END IF;
  IF length(coalesce(doc->>'customer',''))>300 OR length(coalesce(doc->>'project',''))>300 THEN RAISE EXCEPTION 'Project and customer names are too long'; END IF;
  IF doc->>'orderStatus'='Purchase order received' THEN
   source_id:=nullif(p_payload->>'sharedOrderId','')::bigint;
   SELECT a.order_number,p.name project,coalesce(c.name,'') customer,d.name department,d.id shared_department,a.contract_value INTO o
   FROM budget_v2.orders a JOIN budget_v2.projects p ON p.id=a.project_id JOIN budget_v2.departments d ON d.id=coalesce(a.primary_department_id,p.department_id)
   LEFT JOIN budget_v2.customers c ON c.id=coalesce(a.customer_id,p.customer_id) WHERE a.id=source_id;
   IF NOT FOUND OR project_budget_live.norm(o.order_number)='' OR o.shared_department IS DISTINCT FROM owner_id
     OR EXISTS(select 1 from unnest(project_budget_live.shared_depts(source_id)) q(id)
       where (select count(*) from workspace_org_private.company_departments d where d.shared_department_id=q.id)<>1
          or not exists(select 1 from workspace_org_private.company_departments d where d.shared_department_id=q.id and d.company_id=co_id)) THEN RAISE EXCEPTION 'Choose an accessible client purchase order from Shared Data' USING ERRCODE='42501'; END IF;
   IF project_budget_live.dt(doc->>'poDate') IS NULL THEN RAISE EXCEPTION 'Client purchase order date is required'; END IF;
   IF o.contract_value IS NOT NULL AND o.contract_value>0 AND nullif(btrim(doc->>'projectValueBeforeVat'),'') IS NOT NULL THEN
    IF (doc->>'projectValueBeforeVat') !~ '^[0-9]{1,15}(\.[0-9]{1,2})?$' THEN
      RAISE EXCEPTION 'Invalid project value excluding VAT' USING ERRCODE='22023';
    ELSIF (doc->>'projectValueBeforeVat')::numeric<>o.contract_value THEN
      RAISE EXCEPTION 'Value excluding VAT must match the registered client purchase order';
    END IF;
   END IF;
   po_key:=project_budget_live.norm(o.order_number);
   doc:=doc||jsonb_build_object('po',o.order_number,'customer',o.customer,'project',o.project,'department',o.department);
  ELSIF doc->>'orderStatus'='Preliminary — awaiting purchase order' THEN
   IF has_record AND old.source_order_id IS NOT NULL THEN RAISE EXCEPTION 'A linked client purchase order cannot be removed from this budget'; END IF;
   doc:=doc||jsonb_build_object('po','','poDate','');
  ELSE RAISE EXCEPTION 'Choose a valid purchase order status'; END IF;
  IF btrim(coalesce(doc->>'customer',''))='' OR btrim(coalesce(doc->>'project',''))='' THEN RAISE EXCEPTION 'Customer and project are required'; END IF;
  IF project_budget_live.dt(doc->>'projectEnd')<project_budget_live.dt(doc->>'projectStart') OR project_budget_live.num(doc->>'advancePct')+project_budget_live.num(doc->>'retentionPct')>100 THEN RAISE EXCEPTION 'Project dates or budget rates are invalid'; END IF;
  ids:=project_budget_live.validate_document(doc,project_budget_live.shared_depts(source_id));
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
   UPDATE project_budget_live.budgets SET document=doc,source_order_id=source_id,order_key=po_key,department_ids=ids,version=version+1,updated_at=clock_timestamp() WHERE id=p_id RETURNING * INTO saved;
  ELSE
   IF EXISTS(select from jsonb_each(coalesce(doc->'data'->'actual','{}'::jsonb)) e
     where jsonb_typeof(e.value)<>'array' or case when jsonb_typeof(e.value)='array' then jsonb_array_length(e.value) else 0 end>0)
    OR EXISTS(select from jsonb_each_text(coalesce(doc->'rates'->'actual','{}'::jsonb)) e where coalesce(e.value,'') not in ('','0','0.0','0.00'))
    OR (doc ? 'rentalActual' AND doc->'rentalActual' NOT IN ('{}'::jsonb,'null'::jsonb)) THEN
    RAISE EXCEPTION 'Create the plan without actual costs or billing' USING ERRCODE='42501';
   END IF;
   INSERT INTO project_budget_live.budgets(id,temporary_ref,source_order_id,order_key,department_ids,document,workflow_company_id,workflow_owner_department_id)
    VALUES(p_id,ref,source_id,po_key,ids,doc,co_id,owner_id) RETURNING * INTO saved;
  END IF;
  PERFORM project_budget_live.replace_keys(p_id,doc);
 ELSE
  IF p_action='submit' AND rights->'maySubmit'='true'::jsonb THEN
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
END $function$;
