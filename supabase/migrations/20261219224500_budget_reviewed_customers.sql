-- Canonical customer definition and scoping after Department and Finance approvals only.
alter table project_budget_live.master_requests drop constraint master_requests_kind_check;
alter table project_budget_live.master_requests add constraint master_requests_kind_check check(kind in ('customer','project','cpr'));
create function project_budget_live.customer_identity(text) returns text language sql immutable set search_path='' as $$
 select lower(btrim(regexp_replace($1,'[[:space:]]+',' ','g')))
$$;
create unique index budget_customer_normalized_name_unique on budget_v2.customers (project_budget_live.customer_identity(name));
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
  result:=jsonb_build_object('name',btrim(p->>'name'),'customer_id',cid);
 elsif k='cpr' then
  pid:=nullif(p->>'project_id','')::bigint;
  select customer_id into cid from budget_v2.projects where id=pid and department_id=dept;
  if cid is null or not exists(select from budget_v2.department_customers dc where dc.department_id=dept and dc.customer_id=cid) then raise exception 'Choose a canonical project and authorized customer in this department' using errcode='42501';end if;
  if length(btrim(coalesce(p->>'code',''))) not between 1 and 120 or length(btrim(coalesce(p->>'order_number',''))) not between 1 and 120 or coalesce(p->>'billing_type','') not in ('milestones','monthly_rental') then raise exception 'Invalid purchase request details' using errcode='22023';end if;
  amt:=nullif(p->>'contract_value','')::numeric;
  if amt is not null and not (amt>=0 and amt<1000000000000) then raise exception 'Invalid value' using errcode='22023';end if;
  result:=jsonb_build_object('project_id',pid,'customer_id',cid,'code',btrim(p->>'code'),'order_number',btrim(p->>'order_number'),'billing_type',p->>'billing_type','contract_value',amt);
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
    update budget_v2.projects set name=doc->>'name',start_date=(doc->>'start_date')::date,end_date=(doc->>'end_date')::date where id=r.target_id returning id into new_id;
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
   insert into budget_v2.projects(name,customer_id,department_id,status,start_date,end_date) values(doc->>'name',(doc->>'customer_id')::bigint,r.department_id,'planned',(doc->>'start_date')::date,(doc->>'end_date')::date) returning id into new_id;
   insert into budget_v2.project_departments(project_id,department_id) values(new_id,r.department_id) on conflict do nothing;
  else
   insert into budget_v2.orders(project_id,customer_id,primary_department_id,code,order_number,billing_type,start_date,end_date,contract_value)
    values((doc->>'project_id')::bigint,(doc->>'customer_id')::bigint,r.department_id,doc->>'code',doc->>'order_number',doc->>'billing_type',(doc->>'start_date')::date,(doc->>'end_date')::date,(doc->>'contract_value')::numeric) returning id into new_id;
   insert into budget_v2.order_departments(order_id,project_id,department_id) values(new_id,(doc->>'project_id')::bigint,r.department_id) on conflict do nothing;
  end if;
  end if;
  update project_budget_live.master_requests set state='approved',finance_reviewer=actor,canonical_id=new_id,pras_linked=case when r.kind='project' then pras_private.link_approved_shared_project(r.company_id,r.department_id,new_id) else null end,version=version+1 where id=p_id returning * into r;
 else raise exception 'Unexpected action' using errcode='22023';end if;
 return to_jsonb(r)-'expected_snapshot';
end;
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_save_catalog(p_kind text, p_data jsonb)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  key bigint := (p_data->>'id')::bigint;
  dept bigint := (p_data->>'department_id')::bigint;
  customer bigint := (p_data->>'customer_id')::bigint;
  project_customer bigint;
  project_manager uuid;
  project bigint := (p_data->>'project_id')::bigint;
  order_key bigint := (p_data->>'order_id')::bigint;
  entry text := nullif(btrim(p_data->>'name'),'');
begin
  if p_kind='customer' then raise exception 'Use the reviewed Budget customer workflow' using errcode='42501';end if;
  perform budget_v2.require_budget_input();
  if p_kind in ('project','order') and (key is null or exists(select 1 from project_budget_live.master_requests r where r.state='approved' and r.canonical_id=key and r.kind=case p_kind when 'project' then 'project' else 'cpr' end)) then
   raise exception 'Use Project and Client Purchase Request approval workflow for creation and revision' using errcode='42501';
  end if;
  case p_kind
    when 'department' then
      perform budget_v2.require_finance_admin();
      if key is null then insert into budget_v2.departments(name) values(entry) returning id into key;
      else update budget_v2.departments set name=entry where id=key returning id into key; end if;
    when 'customer' then
      if p_data ? 'department_ids' and exists(select 1 from jsonb_array_elements_text(p_data->'department_ids') d where not budget_v2.can_access_budget_department(d.value::bigint,case when key is null then 'add' else 'edit' end)) then raise exception 'Customer access denied for one or more departments'; end if;
      if not (p_data ? 'department_ids') and not exists(select 1 from budget_v2.members where user_id=auth.uid() and active and (finance_admin or system_admin)) then raise exception 'Select the customer departments you manage'; end if;
      if key is null then
        insert into budget_v2.customers(name,phone,approved_email,relationship_started_on)
        values(entry,nullif(btrim(p_data->>'phone'),''),nullif(btrim(p_data->>'approved_email'),''),(p_data->>'relationship_started_on')::date)
        returning id into key;
      else
        update budget_v2.customers set name=entry,
         phone=case when p_data ? 'phone' then nullif(btrim(p_data->>'phone'),'') else phone end,
         approved_email=case when p_data ? 'approved_email' then nullif(btrim(p_data->>'approved_email'),'') else approved_email end,
         relationship_started_on=case when p_data ? 'relationship_started_on' then (p_data->>'relationship_started_on')::date else relationship_started_on end
        where id=key returning id into key;
      end if;
      if key is not null and p_data ? 'department_ids' then
        if exists(select 1 from budget_v2.department_customers old_link
          where old_link.customer_id=key
           and not exists(select 1 from jsonb_array_elements_text(p_data->'department_ids') j where j.value::bigint=old_link.department_id)
           and not budget_v2.can_access_budget_department(old_link.department_id,'delete')) then
          raise exception 'Department customer-link delete permission required';
        end if;
        insert into budget_v2.department_customers(department_id,customer_id)
         select value::bigint,key from jsonb_array_elements_text(p_data->'department_ids') on conflict do nothing;
        begin
         delete from budget_v2.department_customers dc where dc.customer_id=key
         and not exists(select 1 from jsonb_array_elements_text(p_data->'department_ids') j where j.value::bigint=dc.department_id);
        exception when foreign_key_violation then
         raise exception 'A department with an existing project for this customer cannot be unlinked';
        end;
      end if;
    when 'department_customer' then
      if not budget_v2.can_access_budget_department(dept,'add') then raise exception 'Department customer-link permission required'; end if;
      insert into budget_v2.department_customers values(dept,customer) on conflict do nothing;
      key := customer;
    when 'project' then
      if key is not null and not budget_v2.can_access_budget_project(key,'edit') then raise exception 'Project edit access denied'; end if;
      if key is null then
        insert into budget_v2.projects(name,status)
          values(entry,coalesce(p_data->>'status','planned')) returning id into key;
      else
        update budget_v2.projects set name=entry,
          start_date=case when p_data ? 'start_date' then (p_data->>'start_date')::date else start_date end,
          end_date=case when p_data ? 'end_date' then (p_data->>'end_date')::date else end_date end,
          status=coalesce(p_data->>'status',status)
          where id=key returning id into key;
      end if;
      if key is null then raise exception 'Project not found'; end if;
    when 'project_department' then
      if not budget_v2.can_access_budget_department(dept,'add') then raise exception 'Department project-link permission required'; end if;
      insert into budget_v2.project_departments values(project,dept) on conflict do nothing;
      key := project;
    when 'order' then
      if not (budget_v2.can_access_budget_project(project,'add') or budget_v2.can_access_budget_project(project,'edit')) then raise exception 'Project access denied'; end if;
      if not budget_v2.can_access_budget_department(dept,'add') and key is null then raise exception 'Primary department entry permission required'; end if;
      if key is not null and not budget_v2.can_access_budget_department(dept,'edit') and dept is not null then raise exception 'Primary department edit permission required'; end if;
      if p_data ? 'secondary_department_ids' and exists(select 1 from jsonb_array_elements_text(p_data->'secondary_department_ids') d where not budget_v2.can_access_budget_department(d.value::bigint,case when key is null then 'add' else 'edit' end)) then raise exception 'Permission denied for one or more secondary departments'; end if;
      entry := nullif(btrim(p_data->>'code'),'');
      select p.customer_id into project_customer from budget_v2.projects p where p.id=project for update;
      if not found then raise exception 'Select a valid project'; end if;
      customer := coalesce(customer,project_customer);
      if customer is null then raise exception 'Select a customer for this purchase order'; end if;
      if key is null and dept is null then raise exception 'Select the primary execution department'; end if;
      if key is not null and exists(select 1 from budget_v2.order_departments od where od.order_id=key and not budget_v2.can_access_budget_department(od.department_id,'edit')) then raise exception 'Edit permission is required for every department on this order'; end if;
      if exists(select 1 from budget_v2.orders o where o.project_id=project) then
        if customer is distinct from project_customer then
          raise exception 'All purchase orders for this project must use the same customer';
        end if;
      else
        update budget_v2.projects set customer_id=customer, department_id=dept where id=project;
      end if;
      if p_data ? 'project_manager_id' then
        project_manager := nullif(btrim(p_data->>'project_manager_id'),'')::uuid;
        if project_manager is not null and not exists (
          select 1 from budget_v2.orders o where o.id=key and o.project_manager_id=project_manager
        ) and not (
          budget_v2.pricing_project_manager_eligible(project_manager)
        ) then
          raise exception 'Select an active user with the Project Manager workflow role';
        end if;
      end if;
      if key is null then
        insert into budget_v2.orders(project_id,customer_id,code) values(project,customer,entry) returning id into key;
      end if;
      update budget_v2.orders o set code=entry,
        project_manager_id=case when p_data ? 'project_manager_id' then project_manager else o.project_manager_id end,
        billing_type=coalesce(p_data->>'billing_type',o.billing_type),
        order_number=case when p_data ? 'order_number' then nullif(btrim(p_data->>'order_number'),'') else o.order_number end,
        start_date=case when p_data ? 'start_date' then (p_data->>'start_date')::date else o.start_date end,
        end_date=case when p_data ? 'end_date' then (p_data->>'end_date')::date else o.end_date end,
        contract_value=case when p_data ? 'contract_value' then (p_data->>'contract_value')::numeric else o.contract_value end,
        primary_department_id=coalesce(dept,o.primary_department_id),
        secondary_department_ids=case when p_data ? 'secondary_department_ids' then
         array(select distinct value::bigint from jsonb_array_elements_text(p_data->'secondary_department_ids') where value::bigint is distinct from dept)
         else o.secondary_department_ids end
      where o.id=key and o.project_id=project returning o.id into key;
      if key is null then raise exception 'Purchase order not found'; end if;
      insert into budget_v2.project_departments(project_id,department_id)
       select project, linked from budget_v2.orders o
       cross join lateral unnest(array[o.primary_department_id]||o.secondary_department_ids) linked
       where o.id=key and linked is not null on conflict do nothing;
      insert into budget_v2.order_departments(order_id,project_id,department_id)
       select key,project,linked from budget_v2.orders o
       cross join lateral unnest(array[o.primary_department_id]||o.secondary_department_ids) linked
       where o.id=key and linked is not null on conflict do nothing;
      update budget_v2.projects p set start_date=first_order.start_date,end_date=first_order.end_date
      from (select o.start_date,o.end_date from budget_v2.orders o where o.project_id=project
       and o.start_date is not null order by o.start_date,o.id limit 1) first_order
      where p.id=project;
    when 'order_department' then
      if not budget_v2.can_access_budget_department(dept,'add') then raise exception 'Department order-link permission required'; end if;
      if not (budget_v2.can_access_budget_order(order_key,'add') or budget_v2.can_access_budget_order(order_key,'edit')) then raise exception 'Purchase order access denied'; end if;
      insert into budget_v2.order_departments values(order_key,project,dept) on conflict do nothing;
      key := order_key;
    else raise exception 'Unsupported catalog operation';
  end case;
  if key is null then raise exception 'Catalog record not found'; end if;
  return key;
end $function$;

CREATE OR REPLACE FUNCTION public.budget_v2_shared_save_record(p_register text, p_id bigint, p_data jsonb)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 perform budget_v2.require_workspace_system_admin();
 if p_register in ('suppliers','projects','orders','customers') then raise exception 'Use the assigned operational registration and approval workflow' using errcode='42501';end if;
 if p_register='customers' and p_data ? 'department_ids' then
  if jsonb_typeof(p_data->'department_ids') is distinct from 'array' then raise exception 'Select authorized company departments' using errcode='22023';end if;
  if exists(select 1 from jsonb_array_elements_text(p_data->'department_ids') x where (select count(*) from workspace_org_private.company_departments d where d.shared_department_id=x.value::bigint)<>1) then raise exception 'Select departments with an unambiguous company link' using errcode='42501';end if;
  if p_id is not null and exists(select 1 from budget_v2.department_customers dc where dc.customer_id=p_id
    and not exists(select 1 from jsonb_array_elements_text(p_data->'department_ids') x where x.value::bigint=dc.department_id)
    and exists(select 1 from budget_v2.projects p where p.customer_id=p_id and (p.department_id=dc.department_id or exists(select 1 from budget_v2.project_departments pd where pd.project_id=p.id and pd.department_id=dc.department_id)))) then
    raise exception 'This client department is used by an existing project; no link was removed' using errcode='22023';end if;
 end if;
 return workspace_admin_impl.budget_v2_shared_save_record(p_register,p_id,p_data);
end; $function$;
