-- Direct registration of client purchase references only; Budget approval and all financial approvals unchanged.
alter table budget_v2.orders add column client_po_date date;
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
  if not exists(select from budget_v2.department_customers dc join budget_v2.customers c on c.id=dc.customer_id where dc.department_id=dept and dc.customer_id=cid) then raise exception 'Submit a customer request for Department and Finance approval first' using errcode='42501';end if;
  if nullif(p->>'billing_type','') is not null and p->>'billing_type' not in ('milestones','monthly_rental','mixed') then raise exception 'Choose a valid project billing type' using errcode='22023';end if;
  result:=jsonb_build_object('name',btrim(p->>'name'),'customer_id',cid);
  if nullif(p->>'billing_type','') is not null then result:=result||jsonb_build_object('billing_type',p->>'billing_type');end if;
  if nullif(p->>'cost_category','') is not null then
   if p->>'cost_category' not in ('Build & Operate / Monthly Rental','Industrial Construction & Fabrication','Local or Imported Supply','Technical Services') then raise exception 'Choose a valid budget project category' using errcode='22023';end if;
   result:=result||jsonb_build_object('cost_category',p->>'cost_category');
  end if;
  if p ? 'delivery_date' then result:=result||jsonb_build_object('delivery_date',nullif(p->>'delivery_date','')::date);end if;
  if p ? 'final_payment_date' then result:=result||jsonb_build_object('final_payment_date',nullif(p->>'final_payment_date','')::date);end if;
 elsif k='cpr' then
  pid:=nullif(p->>'project_id','')::bigint;
  select customer_id into cid from budget_v2.projects where id=pid and department_id=dept;
  if cid is null or not exists(select from budget_v2.department_customers dc where dc.department_id=dept and dc.customer_id=cid) then raise exception 'Choose a canonical project and authorized customer in this department' using errcode='42501';end if;
  if length(btrim(coalesce(p->>'code',''))) not between 1 and 120 or length(btrim(coalesce(p->>'order_number',''))) not between 1 and 120 or coalesce(p->>'billing_type','') not in ('milestones','monthly_rental','mixed') then raise exception 'Invalid purchase request details' using errcode='22023';end if;
  amt:=nullif(p->>'contract_value','')::numeric;
  if amt is not null and not (amt>=0 and amt<1000000000000) then raise exception 'Invalid value' using errcode='22023';end if;
  result:=jsonb_build_object('project_id',pid,'customer_id',cid,'code',btrim(p->>'code'),'order_number',btrim(p->>'order_number'),'billing_type',p->>'billing_type','contract_value',amt);
  if p ? 'client_po_date' then result:=result||jsonb_build_object('client_po_date',nullif(p->>'client_po_date','')::date);end if;
 else raise exception 'Unknown request type' using errcode='22023';end if;
 return result||jsonb_build_object('start_date',start_on,'end_date',end_on);
end;
$function$;

CREATE OR REPLACE FUNCTION public.project_budget_master_action(p_id uuid, p_version integer, p_action text, p_reason text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r project_budget_live.master_requests; doc jsonb; new_id bigint; fin bigint; actor uuid:=auth.uid(); allowed boolean;
begin
 perform budget_v2.require_operations_identity();perform project_budget_live.workflow_actor_session();
 select * into r from project_budget_live.master_requests where id=p_id for update;
 if not found or not project_budget_live.master_scope(r.company_id,r.department_id) or actor=r.created_by then raise exception 'Request unavailable' using errcode='42501'; end if;
 fin:=project_budget_live.workflow_company_department(r.company_id,'finance');
 allowed:=case r.state when 'department' then project_budget_live.workflow_role_allowed(r.company_id,r.department_id,'reviewer',case when p_action='return' then 'return' else 'review' end)
 when 'finance' then actor is distinct from r.department_reviewer and project_budget_live.workflow_role_allowed(r.company_id,fin,'approver',case when p_action='return' then 'return' else 'approve' end) else false end;
 if not allowed then raise exception 'Action is not available in this scope and stage' using errcode='42501';end if;
 if r.version is distinct from p_version then raise exception 'Stale request version' using errcode='40001';end if;
 if p_action='return' then
  if length(btrim(coalesce(p_reason,''))) not between 1 and 500 then raise exception 'Enter a return reason' using errcode='22023';end if;
  update project_budget_live.master_requests set state='returned',return_reason=btrim(p_reason),version=version+1,
   department_reviewer=case when state='department' then actor else department_reviewer end,
   finance_reviewer=case when state='finance' then actor end where id=p_id returning * into r;
 elsif r.state='department' and p_action='review' then
  update project_budget_live.master_requests set state='finance',department_reviewer=actor,version=version+1 where id=p_id returning * into r;
 elsif r.state='finance' and p_action='approve' then
  if r.target_id is not null then
   doc:=project_budget_live.master_revision_payload(r.kind,r.payload);
   if r.kind='project' then perform 1 from budget_v2.projects where id=r.target_id for update;
   else perform 1 from budget_v2.orders where id=r.target_id for update;end if;
   if project_budget_live.master_revision_snapshot(r.kind,r.target_id,r.department_id) is distinct from r.expected_snapshot then raise exception 'Canonical record changed; submit a new revision' using errcode='40001';end if;
   if not exists(select from budget_v2.department_customers c where c.department_id=r.department_id and c.customer_id=(r.expected_snapshot->>'customer_id')::bigint) then raise exception 'Customer authorization changed' using errcode='42501';end if;
   if r.kind='project' then
    if exists(select from budget_v2.orders where project_id=r.target_id) then raise exception 'Project has dependent CPRs; revise using a historical replacement' using errcode='42501';end if;
    update budget_v2.projects set name=doc->>'name',start_date=(doc->>'start_date')::date,end_date=(doc->>'end_date')::date,delivery_date=case when doc ? 'delivery_date' then (doc->>'delivery_date')::date else delivery_date end,final_payment_date=case when doc ? 'final_payment_date' then (doc->>'final_payment_date')::date else final_payment_date end where id=r.target_id returning id into new_id;
   else
    if exists(select from project_budget_live.budgets where source_order_id=r.target_id) then raise exception 'CPR has dependent budgets; revise using a historical replacement' using errcode='42501';end if;
    update budget_v2.orders set start_date=(doc->>'start_date')::date,end_date=(doc->>'end_date')::date where id=r.target_id returning id into new_id;
   end if;
  else
  doc:=project_budget_live.master_payload(r.company_id,r.department_id,r.kind,r.payload);
  if r.kind='customer' then
   insert into budget_v2.customers(name,phone,approved_email,relationship_started_on)
   values(doc->>'name',doc->>'phone',doc->>'approved_email',(doc->>'relationship_started_on')::date)
   on conflict (project_budget_live.customer_identity(name)) do nothing returning id into new_id;
   if new_id is null then select c.id into strict new_id from budget_v2.customers c where project_budget_live.customer_identity(c.name)=project_budget_live.customer_identity(doc->>'name');end if;
   insert into budget_v2.department_customers(department_id,customer_id) values(r.department_id,new_id) on conflict do nothing;
  elsif r.kind='project' then
   insert into budget_v2.projects(name,customer_id,department_id,status,start_date,end_date,billing_type,delivery_date,final_payment_date,cost_category) values(doc->>'name',(doc->>'customer_id')::bigint,r.department_id,'planned',(doc->>'start_date')::date,(doc->>'end_date')::date,doc->>'billing_type',(doc->>'delivery_date')::date,(doc->>'final_payment_date')::date,doc->>'cost_category') returning id into new_id;
   insert into budget_v2.project_departments(project_id,department_id) values(new_id,r.department_id) on conflict do nothing;
  else
   insert into budget_v2.orders(project_id,customer_id,primary_department_id,code,order_number,billing_type,start_date,end_date,contract_value,client_po_date)
    values((doc->>'project_id')::bigint,(doc->>'customer_id')::bigint,r.department_id,doc->>'code',doc->>'order_number',doc->>'billing_type',(doc->>'start_date')::date,(doc->>'end_date')::date,(doc->>'contract_value')::numeric,(doc->>'client_po_date')::date) returning id into new_id;
   insert into budget_v2.order_departments(order_id,project_id,department_id) values(new_id,(doc->>'project_id')::bigint,r.department_id) on conflict do nothing;
  end if;
  end if;
  update project_budget_live.master_requests set state='approved',finance_reviewer=actor,canonical_id=new_id,pras_linked=case when r.kind='project' then pras_private.link_approved_shared_project(r.company_id,r.department_id,new_id) else null end,version=version+1 where id=p_id returning * into r;
 else raise exception 'Unexpected action' using errcode='22023';end if;
 return to_jsonb(r)-'expected_snapshot';
end;
$function$;


-- Display authoritative company and department on the existing scoped master requests.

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
 dept:=coalesce(nullif(p_data->>'department_id','')::bigint,dept);
 if not project_budget_live.master_scope(co,dept) or not project_budget_live.workflow_role_allowed(co,dept,'entry','add') or not project_budget_live.workflow_role_allowed(co,dept,'entry','submit') then raise exception 'Assigned initiator add and submit permissions required' using errcode='42501';end if;
 doc:=project_budget_live.master_payload(co,dept,p_kind,p_data-'department_id');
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
   perform pg_advisory_xact_lock(hashtextextended(co::text||':'||dept::text||':'||(doc->>'customer_id')||':'||lower(btrim(doc->>'name')),0));
   if exists(select from budget_v2.projects p where p.department_id=dept and p.customer_id=(doc->>'customer_id')::bigint and lower(btrim(p.name))=lower(btrim(doc->>'name'))) then raise exception 'Project already exists; select it from the list' using errcode='23505';end if;
   insert into budget_v2.projects(name,customer_id,department_id,status,start_date,end_date,billing_type,delivery_date,final_payment_date,cost_category)
    values(doc->>'name',(doc->>'customer_id')::bigint,dept,'planned',(doc->>'start_date')::date,(doc->>'end_date')::date,doc->>'billing_type',(doc->>'delivery_date')::date,(doc->>'final_payment_date')::date,doc->>'cost_category') returning id into new_id;
   insert into budget_v2.project_departments(project_id,department_id) values(new_id,dept) on conflict do nothing;
  else
   insert into budget_v2.orders(project_id,customer_id,primary_department_id,code,order_number,billing_type,start_date,end_date,contract_value,client_po_date)
    values((doc->>'project_id')::bigint,(doc->>'customer_id')::bigint,dept,doc->>'code',doc->>'order_number',doc->>'billing_type',(doc->>'start_date')::date,(doc->>'end_date')::date,(doc->>'contract_value')::numeric,(doc->>'client_po_date')::date) returning id into new_id;
   insert into budget_v2.order_departments(order_id,project_id,department_id) values(new_id,(doc->>'project_id')::bigint,dept) on conflict do nothing;
  end if;
  update project_budget_live.master_requests set state='approved',registered_directly=true,canonical_id=new_id,
   pras_linked=case when r.kind='project' then pras_private.link_approved_shared_project(co,dept,new_id) else null end,
   version=version+1 where id=p_id returning * into r;
 end if;
 return to_jsonb(r)-'expected_snapshot';
end;
$function$;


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
  p.id project_id,c.id customer_id,o.code erp_code,o.client_po_date,p.billing_type project_billing_type,p.cost_category project_category,o.billing_type billing_type, p.start_date project_definition_start,p.end_date project_definition_end,p.delivery_date,p.final_payment_date,
  to_char(o.start_date,'YYYY-MM-DD') project_start,to_char(o.end_date,'YYYY-MM-DD') project_end
  from budget_v2.orders o join budget_v2.projects p on p.id=o.project_id
  join budget_v2.departments d on d.id=coalesce(o.primary_department_id,p.department_id)
  left join budget_v2.customers c on c.id=coalesce(o.customer_id,p.customer_id)
  where project_budget_live.master_scope(co_id,d.id) and nullif(btrim(o.order_number),'') is not null
   and (select count(*) from workspace_org_private.company_departments l where l.shared_department_id=d.id)=1
   and project_budget_live.workflow_allowed_for_all(co_id,project_budget_live.shared_depts(o.id),'entry','add')
 ) x;
 return jsonb_build_object('access',caps,'departments',depts,'orders',orders);
end
$function$;

