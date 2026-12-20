-- New Budget project definitions are independent shared masters. Existing operational links remain untouched.
ALTER TABLE budget_v2.projects ADD COLUMN budget_shared_global boolean NOT NULL DEFAULT false,
 ADD CONSTRAINT projects_shared_global_no_owner CHECK (NOT budget_shared_global OR department_id IS NULL);
CREATE UNIQUE INDEX projects_shared_global_customer_name_unique ON budget_v2.projects
 (customer_id,lower(btrim(name))) WHERE budget_shared_global;

CREATE OR REPLACE FUNCTION project_budget_live.master_payload(co uuid, dept bigint, k text, p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
declare result jsonb; cid bigint; pid bigint; start_on date; end_on date; amt numeric;
begin
 if not project_budget_live.master_scope(co,dept) then raise exception 'Unsettled company and department mapping' using errcode='42501'; end if;
 if jsonb_typeof(p) is distinct from 'object' or octet_length(p::text)>5000 then raise exception 'Invalid request' using errcode='22023'; end if;
 start_on:=nullif(p->>'start_date','')::date;end_on:=nullif(p->>'end_date','')::date;
 if start_on>end_on then raise exception 'End must not precede start' using errcode='22023';end if;
 if k='customer' then
  if length(btrim(coalesce(p->>'name',''))) not between 1 and 180 or length(coalesce(p->>'phone',''))>80
   or length(coalesce(p->>'approved_email',''))>254
   or (nullif(btrim(p->>'approved_email'),'') is not null and btrim(p->>'approved_email') !~ '^[^[:space:]@]+@[^[:space:]@]+[.][^[:space:]@]+$')
   or exists(select from jsonb_object_keys(p) q where q not in ('name','phone','approved_email','relationship_started_on'))
  then raise exception 'Enter a customer name and valid contact fields' using errcode='22023';end if;
  return jsonb_build_object('name',regexp_replace(btrim(p->>'name'),'[[:space:]]+',' ','g'),
   'phone',nullif(btrim(p->>'phone'),''),
   'approved_email',nullif(btrim(p->>'approved_email'),''),
   'relationship_started_on',nullif(p->>'relationship_started_on','')::date);
 end if;
 if k='project' then
  cid:=nullif(p->>'customer_id','')::bigint;
  if length(btrim(coalesce(p->>'name',''))) not between 1 and 180 then raise exception 'Enter a project name' using errcode='22023';end if;
  if coalesce(p->>'shared_global','false')='true' then
   if not exists(select from budget_v2.department_customers dc join budget_v2.customers c on c.id=dc.customer_id
     join workspace_org_private.company_departments l on l.shared_department_id=dc.department_id
     where c.id=cid and project_budget_live.master_scope(l.company_id,dc.department_id))
   then raise exception 'Choose an existing shared customer' using errcode='42501';end if;
  elsif not exists(select from budget_v2.department_customers dc join budget_v2.customers c on c.id=dc.customer_id where dc.department_id=dept and dc.customer_id=cid) then
   raise exception 'Choose an authorized customer in this department' using errcode='42501';
  end if;
  if nullif(p->>'billing_type','') is not null and p->>'billing_type' not in ('milestones','monthly_rental','mixed') then raise exception 'Choose a valid project billing type' using errcode='22023';end if;
  result:=jsonb_build_object('name',btrim(p->>'name'),'customer_id',cid);
  if coalesce(p->>'shared_global','false')='true' then result:=result||jsonb_build_object('shared_global',true);end if;
  if nullif(p->>'billing_type','') is not null then result:=result||jsonb_build_object('billing_type',p->>'billing_type');end if;
  if nullif(p->>'cost_category','') is not null then
   if p->>'cost_category' not in ('Build & Operate / Monthly Rental','Industrial Construction & Fabrication','Local or Imported Supply','Technical Services') then raise exception 'Choose a valid budget project category' using errcode='22023';end if;
   result:=result||jsonb_build_object('cost_category',p->>'cost_category');
  end if;
  if p ? 'delivery_date' then result:=result||jsonb_build_object('delivery_date',nullif(p->>'delivery_date','')::date);end if;
  if p ? 'final_payment_date' then result:=result||jsonb_build_object('final_payment_date',nullif(p->>'final_payment_date','')::date);end if;
 elsif k='cpr' then
  pid:=nullif(p->>'project_id','')::bigint;
  select customer_id into cid from budget_v2.projects where id=pid and (department_id=dept OR budget_shared_global);
  if cid is null or (not exists(select from budget_v2.projects pr where pr.id=pid and pr.budget_shared_global)
   and not exists(select from budget_v2.department_customers dc where dc.department_id=dept and dc.customer_id=cid))
  then raise exception 'Choose an accessible shared project and customer' using errcode='42501';end if;
  if length(btrim(coalesce(p->>'code',''))) not between 1 and 120 or length(btrim(coalesce(p->>'order_number',''))) not between 1 and 120 or coalesce(p->>'billing_type','') not in ('milestones','monthly_rental','mixed') then raise exception 'Invalid purchase request details' using errcode='22023';end if;
  amt:=nullif(p->>'contract_value','')::numeric;
  if amt is not null and not (amt>=0 and amt<1000000000000) then raise exception 'Invalid value' using errcode='22023';end if;
  result:=jsonb_build_object('project_id',pid,'customer_id',cid,'code',btrim(p->>'code'),'order_number',btrim(p->>'order_number'),'billing_type',p->>'billing_type','contract_value',amt);
  if p ? 'client_po_date' then result:=result||jsonb_build_object('client_po_date',nullif(p->>'client_po_date','')::date);end if;
 else raise exception 'Unknown request type' using errcode='22023';end if;
 return result||jsonb_build_object('start_date',start_on,'end_date',end_on);
end;
$function$;

CREATE OR REPLACE FUNCTION public.project_budget_master_submit(p_id uuid, p_kind text, p_data jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare co uuid; dept bigint; doc jsonb; r project_budget_live.master_requests; new_id bigint; inserted boolean;
begin
 perform budget_v2.require_operations_identity();perform project_budget_live.workflow_actor_session();
 select h.company_id,h.shared_department_id into co,dept from workspace_org_private.employee_home_org h where h.user_id=auth.uid();
 co:=coalesce(nullif(p_data->>'company_id','')::uuid,co);
 dept:=coalesce(nullif(p_data->>'department_id','')::bigint,dept);
 if not project_budget_live.master_scope(co,dept) or not project_budget_live.workflow_role_allowed(co,dept,'entry','add') or not project_budget_live.workflow_role_allowed(co,dept,'entry','submit') then raise exception 'Assigned initiator add and submit permissions required' using errcode='42501';end if;
 doc:=project_budget_live.master_payload(co,dept,p_kind,p_data-ARRAY['department_id','company_id']);
 insert into project_budget_live.master_requests(id,company_id,department_id,kind,payload,created_by) values(p_id,co,dept,p_kind,doc,auth.uid()) on conflict(id) do nothing;
 inserted:=found;
 select * into r from project_budget_live.master_requests where id=p_id for update;
 if (r.created_by,r.company_id,r.department_id,r.kind,r.payload,r.target_id) is distinct from (auth.uid(),co,dept,p_kind,doc,null::bigint) then raise exception 'Request ID already used' using errcode='23505';end if;
 if inserted and r.kind='cpr' then
  perform pg_advisory_xact_lock(hashtextextended(co::text||':'||(doc->>'project_id')||':cpr',0));
  if exists(select from budget_v2.orders o where o.project_id=(doc->>'project_id')::bigint and (lower(btrim(o.order_number))=lower(btrim(doc->>'order_number')) or upper(o.code)=upper(doc->>'code')))
   or exists(select from project_budget_live.master_requests q where q.id<>p_id and q.company_id=co and q.kind='cpr' and q.state in ('department','finance','returned') and q.target_id is null
     and q.payload->>'project_id'=doc->>'project_id' and (lower(btrim(q.payload->>'order_number'))=lower(btrim(doc->>'order_number')) or upper(q.payload->>'code')=upper(doc->>'code'))) then
   raise exception 'This purchase order or ERP code already exists for this project. Select the existing record or follow its pending request.' using errcode='23505';
  end if;
 end if;
 if inserted and r.state='department' and r.version=1 and r.kind in ('customer','project','cpr')
    and r.department_reviewer is null and r.finance_reviewer is null then
  if r.kind='customer' then
   insert into budget_v2.customers(name,phone,approved_email,relationship_started_on)
    values(doc->>'name',doc->>'phone',doc->>'approved_email',(doc->>'relationship_started_on')::date)
    on conflict (project_budget_live.customer_identity(name)) do nothing returning id into new_id;
   if new_id is null then select c.id into strict new_id from budget_v2.customers c where project_budget_live.customer_identity(c.name)=project_budget_live.customer_identity(doc->>'name');end if;
   insert into budget_v2.department_customers(department_id,customer_id) values(dept,new_id) on conflict do nothing;
  elsif r.kind='project' then
   perform pg_advisory_xact_lock(hashtextextended('project:'||(doc->>'customer_id')||':'||lower(btrim(doc->>'name')),0));
   if exists(select from budget_v2.projects p where p.customer_id=(doc->>'customer_id')::bigint and lower(btrim(p.name))=lower(btrim(doc->>'name'))
     and (coalesce(doc->>'shared_global','false')='true' or p.budget_shared_global or p.department_id=dept))
   then raise exception 'Project already exists for this customer; select it from the shared list' using errcode='23505';end if;
   insert into budget_v2.projects(name,customer_id,department_id,status,start_date,end_date,billing_type,delivery_date,final_payment_date,cost_category,budget_shared_global)
    values(doc->>'name',(doc->>'customer_id')::bigint,case when coalesce(doc->>'shared_global','false')='true' then null else dept end,'planned',(doc->>'start_date')::date,(doc->>'end_date')::date,doc->>'billing_type',(doc->>'delivery_date')::date,(doc->>'final_payment_date')::date,doc->>'cost_category',coalesce(doc->>'shared_global','false')='true') returning id into new_id;
   if coalesce(doc->>'shared_global','false')<>'true' then
    insert into budget_v2.project_departments(project_id,department_id) values(new_id,dept) on conflict do nothing;
   end if;
  else
   insert into budget_v2.orders(project_id,customer_id,primary_department_id,code,order_number,billing_type,start_date,end_date,contract_value,client_po_date)
    values((doc->>'project_id')::bigint,(doc->>'customer_id')::bigint,dept,doc->>'code',doc->>'order_number',doc->>'billing_type',(doc->>'start_date')::date,(doc->>'end_date')::date,(doc->>'contract_value')::numeric,(doc->>'client_po_date')::date) returning id into new_id;
   insert into budget_v2.order_departments(order_id,project_id,department_id) values(new_id,(doc->>'project_id')::bigint,dept) on conflict do nothing;
   -- Participation begins only when an authorized department actually registers its order.
   if exists(select from budget_v2.projects p where p.id=(doc->>'project_id')::bigint and p.budget_shared_global) then
    insert into budget_v2.project_departments(project_id,department_id) values((doc->>'project_id')::bigint,dept) on conflict do nothing;
    insert into budget_v2.department_customers(department_id,customer_id) values(dept,(doc->>'customer_id')::bigint) on conflict do nothing;
   end if;
  end if;
  update project_budget_live.master_requests set state='approved',registered_directly=true,canonical_id=new_id,
   pras_linked=case when r.kind='project' and coalesce(doc->>'shared_global','false')<>'true' then pras_private.link_approved_shared_project(co,dept,new_id) else null end,
   version=version+1 where id=p_id returning * into r;
 end if;
 return to_jsonb(r)-'expected_snapshot';
end;
$function$;

CREATE OR REPLACE FUNCTION project_budget_live.shared_reference_directory()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE out_customers jsonb; out_projects jsonb; out_orders jsonb;
BEGIN
 IF jsonb_array_length(project_budget_live.editor_companies())=0 THEN
  RETURN jsonb_build_object('shared_customers','[]'::jsonb,'shared_projects','[]'::jsonb,'shared_orders','[]'::jsonb);
 END IF;
 SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY x.name,x.id,x.department_id),'[]'::jsonb) INTO out_customers FROM (
  SELECT c.id,c.name,d.id department_id,d.name department_name,l.company_id,co.name company_name
  FROM budget_v2.customers c JOIN budget_v2.department_customers dc ON dc.customer_id=c.id
  JOIN budget_v2.departments d ON d.id=dc.department_id JOIN workspace_org_private.company_departments l ON l.shared_department_id=d.id
  JOIN pras_private.companies co ON co.id=l.company_id
  WHERE project_budget_live.master_scope(l.company_id,d.id)
 ) x;
 SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY x.name,x.id),'[]'::jsonb) INTO out_projects FROM (
  SELECT p.id,p.name,p.customer_id,d.id department_id,d.name department_name,l.company_id,co.name company_name,p.cost_category,p.budget_shared_global shared_global,
   CASE WHEN p.budget_shared_global OR project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','add') OR project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','edit') THEN p.start_date END start_date,
   CASE WHEN p.budget_shared_global OR project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','add') OR project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','edit') THEN p.end_date END end_date,
   CASE WHEN p.budget_shared_global OR project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','add') OR project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','edit') THEN p.delivery_date END delivery_date,
   CASE WHEN p.budget_shared_global OR project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','add') OR project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','edit') THEN p.final_payment_date END final_payment_date
  FROM budget_v2.projects p JOIN budget_v2.customers c ON c.id=p.customer_id
  LEFT JOIN budget_v2.departments d ON d.id=p.department_id LEFT JOIN workspace_org_private.company_departments l ON l.shared_department_id=d.id
  LEFT JOIN pras_private.companies co ON co.id=l.company_id
  WHERE (p.budget_shared_global OR (project_budget_live.master_scope(l.company_id,d.id)
   AND EXISTS(SELECT FROM budget_v2.department_customers dc WHERE dc.customer_id=p.customer_id AND dc.department_id=p.department_id)))
 ) x;
 SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY x.po,x.id),'[]'::jsonb) INTO out_orders FROM (
  SELECT o.id,o.order_number po,o.code erp_code,p.id project_id,p.name project,c.id customer_id,c.name customer,
   d.id department_id,d.name department_name,l.company_id,co.name company_name,p.cost_category project_category,
   CASE WHEN project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','add') OR project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','edit') THEN o.client_po_date END client_po_date
  FROM budget_v2.orders o JOIN budget_v2.projects p ON p.id=o.project_id
  JOIN budget_v2.customers c ON c.id=coalesce(o.customer_id,p.customer_id)
  JOIN budget_v2.departments d ON d.id=coalesce(o.primary_department_id,p.department_id)
  JOIN workspace_org_private.company_departments l ON l.shared_department_id=d.id JOIN pras_private.companies co ON co.id=l.company_id
  WHERE project_budget_live.master_scope(l.company_id,d.id) AND nullif(btrim(o.order_number),'') IS NOT NULL
   AND c.id=p.customer_id AND (p.budget_shared_global OR (EXISTS(SELECT FROM workspace_org_private.company_departments lp WHERE lp.shared_department_id=p.department_id AND project_budget_live.master_scope(lp.company_id,p.department_id))
    AND EXISTS(SELECT FROM budget_v2.department_customers dc WHERE dc.customer_id=p.customer_id AND dc.department_id=p.department_id)))
 ) x;
 RETURN jsonb_build_object('shared_customers',out_customers,'shared_projects',out_projects,'shared_orders',out_orders);
END
$function$;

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
END $function$;
