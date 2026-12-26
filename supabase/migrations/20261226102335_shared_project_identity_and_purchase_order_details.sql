begin;
-- Canonical project identity only: new commercial details belong to each PO.
-- Legacy project fields are retained for historical references; uniquely matched
-- existing PO values are copied without changing the original project.
alter table budget_v2.projects add column end_user text check(length(end_user)<=180);
alter table budget_v2.orders add column cost_category text check(cost_category in ('Build & Operate / Monthly Rental','Industrial Construction & Fabrication','Local or Imported Supply','Technical Services')),
 add column delivery_date date, add column final_payment_date date;
update budget_v2.orders o set cost_category=p.cost_category,delivery_date=p.delivery_date,final_payment_date=p.final_payment_date
from budget_v2.projects p where p.id=o.project_id
 and (select count(*) from budget_v2.orders other where other.project_id=p.id)=1
 and (p.cost_category is not null or p.delivery_date is not null or p.final_payment_date is not null);
create table workspace_org_private.shared_project_company_enrollment (
 project_id bigint not null references budget_v2.projects(id),
 company_id uuid not null references pras_private.companies(id),
 created_by uuid not null, created_at timestamptz not null default now(),
 primary key(project_id,company_id)
);
alter table workspace_org_private.shared_project_company_enrollment enable row level security;
revoke all on workspace_org_private.shared_project_company_enrollment from public,anon,authenticated;

-- Responsible person assignment is not an approval grant. Active company
-- membership is checked independently from retired legacy reviewer flags.
create function workspace_org_private.shared_order_manager_eligible(p_company uuid,p_member uuid)
returns boolean language sql stable set search_path='' as $$
 select workspace_org_private.shared_data_member_company(p_company,p_member)
$$;
revoke all on function workspace_org_private.shared_order_manager_eligible(uuid,uuid) from public,anon,authenticated;
-- Native PRAS keeps one owning department. A newly enrolled global project
-- is linked only after its first PO identifies that department.
create function workspace_org_private.link_global_project_first_order(p_company uuid,p_project bigint,p_department bigint)
returns void language plpgsql set search_path='' as $$
declare dep bigint; matches int; native_id bigint; project_name text; customer_name text;
begin
 if not exists(select from workspace_org_private.shared_project_company_enrollment where project_id=p_project and company_id=p_company)
  or exists(select from pras_private.projects where shared_id=p_project) then return;end if;
 select count(*),min(a.department_id) into matches,dep from pras_private.payment_company_departments a join pras_private.departments d on d.id=a.department_id
 where a.company_id=p_company and a.active and d.shared_id=p_department;
 if matches=0 then return;end if;
 if matches<>1 then raise exception 'Ambiguous PRAS department mapping' using errcode='42501';end if;
 select p.name,c.name into project_name,customer_name from budget_v2.projects p join budget_v2.customers c on c.id=p.customer_id where p.id=p_project;
 insert into pras_private.projects(shared_id,name,department_id,customer,status) values(p_project,project_name,dep,customer_name,'planned') returning id into native_id;
 insert into pras_private.project_departments(project_id,department_id) values(native_id,dep) on conflict do nothing;
 insert into pras_private.payment_company_projects(company_id,department_id,project_id) values(p_company,dep,native_id);
 insert into pras_private.native_payment_organization_events(company_id,department_id,project_id,action,actor_id) values(p_company,dep,native_id,'project_added',auth.uid());
end $$;
revoke all on function workspace_org_private.link_global_project_first_order(uuid,bigint,bigint) from public,anon,authenticated;

create or replace function workspace_org_private.shared_project_company_exists(p_company uuid,p_project bigint)
returns boolean language sql stable set search_path='' as $$
 select exists (
  select from budget_v2.projects p where p.id=p_project and
   (workspace_org_private.shared_department_company(p.department_id)=p_company
    or (p.budget_shared_global and p.department_id is null and (
       exists(select from workspace_org_private.shared_project_company_enrollment e where e.project_id=p.id and e.company_id=p_company)
       or exists(select from workspace_org_private.shared_project_department_definition d
        where d.project_id=p.id and d.company_id=p_company)
       or exists(select from budget_v2.project_departments d where d.project_id=p.id
          and workspace_org_private.shared_department_company(d.department_id)=p_company)
       or exists(select from budget_v2.orders o where o.project_id=p.id
          and workspace_org_private.shared_project_order_company(o.id)=p_company)
       or exists(select from project_budget_live.master_requests r where r.kind='project'
          and r.state='approved' and r.canonical_id=p.id and r.company_id=p_company)
    )))
 )
$$;
create or replace function workspace_org_private.shared_data_project_in_company(p_company uuid,p_project bigint) returns boolean
language sql stable set search_path='' as $$
 select exists(select from budget_v2.projects p where p.id=p_project and (
  exists(select from workspace_org_private.shared_project_company_enrollment e where e.project_id=p.id and e.company_id=p_company)
  or workspace_org_private.shared_data_company_department(p_company,p.department_id)
  or exists(select from budget_v2.project_departments d where d.project_id=p.id and workspace_org_private.shared_data_company_department(p_company,d.department_id))
  or exists(select from budget_v2.orders o where o.project_id=p.id and workspace_org_private.shared_data_company_department(p_company,o.primary_department_id))))
$$;
create or replace function public.budget_v2_shared_customer_workspace(p_company uuid) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare can_read boolean:=workspace_org_private.shared_data_can(p_company,'customers','read'); can_add boolean:=workspace_org_private.shared_data_can(p_company,'customers','add'); can_edit boolean:=workspace_org_private.shared_data_can(p_company,'customers','edit');
begin
 if not(can_read or can_add or can_edit) then raise exception 'Customer master-data access required' using errcode='42501';end if;
 return jsonb_build_object('can_read',can_read,'can_add',can_add,'can_edit',can_edit,
 'managers',case when workspace_org_private.shared_data_finance(p_company) then coalesce((select jsonb_agg(jsonb_build_object('id',m.user_id,'name',m.display_name) order by m.display_name,m.user_id) from budget_v2.members m where workspace_org_private.shared_order_manager_eligible(p_company,m.user_id)),'[]'::jsonb) else '[]'::jsonb end,
 'can_assign_manager',workspace_org_private.shared_data_finance(p_company),
 'departments',coalesce((select jsonb_agg(jsonb_build_object('id',d.id,'name',d.name) order by d.name) from budget_v2.departments d where workspace_org_private.shared_data_company_department(p_company,d.id)),'[]'::jsonb),
 'customer_lookup',coalesce((select jsonb_agg(jsonb_build_object('id',c.id,'name',c.name) order by c.name) from budget_v2.customers c where workspace_org_private.shared_data_customer_in_company(p_company,c.id)),'[]'::jsonb),
 'project_lookup',coalesce((select jsonb_agg(jsonb_build_object('id',p.id,'name',p.name,'customer_id',p.customer_id,'primary_department_id',p.department_id) order by p.name) from budget_v2.projects p where workspace_org_private.shared_data_project_in_company(p_company,p.id)),'[]'::jsonb),
 'customers',case when can_read then coalesce((select jsonb_agg(to_jsonb(c) order by c.name) from budget_v2.customers c where workspace_org_private.shared_data_customer_in_company(p_company,c.id)),'[]'::jsonb) else '[]'::jsonb end,
 'projects',case when can_read then coalesce((select jsonb_agg(jsonb_build_object('id',p.id,'name',p.name,'end_user',p.end_user,'customer_id',p.customer_id,'customer',c.name) order by p.name)
 from budget_v2.projects p join budget_v2.customers c on c.id=p.customer_id where workspace_org_private.shared_data_project_in_company(p_company,p.id)),'[]'::jsonb) else '[]'::jsonb end,
 'orders',case when can_read then coalesce((select jsonb_agg(to_jsonb(o)-'gross_value'-'vat_amount'||jsonb_build_object('project',p.name,'customer',c.name,'project_manager_name',(select display_name from budget_v2.members m where m.user_id=o.project_manager_id),'department_ids',array(select distinct d from (select o.primary_department_id d union select unnest(o.secondary_department_ids) union select od.department_id from budget_v2.order_departments od where od.order_id=o.id) x where d is not null),'cost_category',o.cost_category,'delivery_date',o.delivery_date,'final_payment_date',o.final_payment_date) order by o.order_number,o.id)
 from budget_v2.orders o join budget_v2.projects p on p.id=o.project_id join budget_v2.customers c on c.id=o.customer_id
 where workspace_org_private.shared_data_company_department(p_company,o.primary_department_id)),'[]'::jsonb) else '[]'::jsonb end);
end $$;
create or replace function public.budget_v2_shared_customer_save(p_company uuid,p_kind text,p_id bigint,p_data jsonb) returns bigint
language plpgsql security definer set search_path='' as $$
declare target bigint:=p_id; cid bigint; pid bigint; primary_dept bigint; more bigint[]; project_depts bigint[];
 nm text; contact_phone text; email text; start_on date; end_on date; delivery_on date; final_on date; category text; billing text; po text; erp text; amount numeric; po_date date; status_text text; old_manager uuid; new_manager uuid; why text; member_model jsonb; end_user_name text; existing_order budget_v2.orders%rowtype; existing_depts bigint[];
begin
 if not workspace_org_private.shared_data_can(p_company,'customers',case when p_id is null then 'add' else 'edit' end) then raise exception 'Customer master-data permission required' using errcode='42501';end if;
 if jsonb_typeof(p_data) is distinct from 'object' or octet_length(p_data::text)>10000 then raise exception 'Invalid record' using errcode='22023';end if;
 if p_id is not null and not workspace_org_private.shared_data_can(p_company,'customers','read') then raise exception 'Read permission required to edit an existing record' using errcode='42501';end if;
 if p_kind='customer' then
  nm:=regexp_replace(btrim(coalesce(p_data->>'name','')),'[[:space:]]+',' ','g');
  contact_phone:=nullif(btrim(p_data->>'phone'),''); email:=nullif(btrim(p_data->>'approved_email'),'');
  if length(nm) not between 1 and 180 or length(coalesce(contact_phone,''))>80 or length(coalesce(email,''))>254 or (email is not null and email !~ '^[^[:space:]@]+@[^[:space:]@]+[.][^[:space:]@]+$') then raise exception 'Enter a valid customer name and contact details' using errcode='22023';end if;
  perform pg_advisory_xact_lock(hashtextextended('shared-customer:'||project_budget_live.customer_identity(nm),0));
  if p_id is null then
   if exists(select from budget_v2.customers c where project_budget_live.customer_identity(c.name)=project_budget_live.customer_identity(nm)) then raise exception 'This customer already exists. Use the existing shared record or ask Finance.' using errcode='23505';end if;
   insert into budget_v2.customers(name,phone,approved_email,relationship_started_on) values(nm,contact_phone,email,nullif(p_data->>'relationship_started_on','')::date) returning id into target;
   insert into budget_v2.department_customers(department_id,customer_id)
    select d.shared_department_id,target from workspace_org_private.company_departments d where d.company_id=p_company and workspace_org_private.shared_data_company_department(p_company,d.shared_department_id) on conflict do nothing;
  else
   if not workspace_org_private.shared_data_customer_in_company(p_company,p_id) or exists(select from budget_v2.department_customers dc join workspace_org_private.company_departments d on d.shared_department_id=dc.department_id where dc.customer_id=p_id and d.company_id<>p_company and not workspace_org_private.shared_data_can(d.company_id,'customers','edit')) then raise exception 'Customer is outside the editable company scope' using errcode='42501';end if;
   if exists(select from budget_v2.customers c where c.id<>p_id and project_budget_live.customer_identity(c.name)=project_budget_live.customer_identity(nm)) then raise exception 'Customer name already exists' using errcode='23505';end if;
   update budget_v2.customers set name=nm,phone=contact_phone,approved_email=email,relationship_started_on=nullif(p_data->>'relationship_started_on','')::date where id=p_id;
   update pras_private.projects pp set customer=nm where exists(select from budget_v2.projects p where p.id=pp.shared_id and p.customer_id=p_id)
    and exists(select from pras_private.payment_company_projects l where l.project_id=pp.id and l.company_id=p_company);
  end if;
 elsif p_kind='project' then
  nm:=regexp_replace(btrim(coalesce(p_data->>'name','')),'[[:space:]]+',' ','g');
  cid:=nullif(p_data->>'customer_id','')::bigint; end_user_name:=nullif(btrim(p_data->>'end_user'),'');
  if length(nm) not between 1 and 180 or length(coalesce(end_user_name,''))>180 or not workspace_org_private.shared_data_customer_in_company(p_company,cid) then raise exception 'Select an existing customer and enter a valid project name and end user' using errcode='22023';end if;
  if not (p_data ? 'end_user') then raise exception 'Refresh Shared Data before saving the simplified project' using errcode='22023';end if;
  perform pg_advisory_xact_lock(hashtextextended('shared-project:'||cid||':'||lower(nm),0));
  if exists(select from budget_v2.projects p where p.id is distinct from p_id and p.customer_id=cid and lower(btrim(p.name))=lower(nm)) then raise exception 'This project already exists for this customer' using errcode='23505';end if;
  if p_id is null then
   insert into budget_v2.projects(name,customer_id,department_id,status,budget_shared_global,end_user)
   values(nm,cid,null,'planned',true,end_user_name) returning id into target;
   insert into workspace_org_private.shared_project_company_enrollment(project_id,company_id,created_by) values(target,p_company,auth.uid());
  else
   if not workspace_org_private.shared_data_project_in_company(p_company,p_id) or not exists(select from budget_v2.projects p where p.id=p_id and p.customer_id=cid)
    or exists(select from workspace_org_private.shared_project_company_enrollment e where e.project_id=p_id and e.company_id<>p_company and not workspace_org_private.shared_data_can(e.company_id,'customers','edit'))
    or exists(select from budget_v2.projects p join workspace_org_private.company_departments d on d.shared_department_id=p.department_id where p.id=p_id and d.company_id<>p_company and not workspace_org_private.shared_data_can(d.company_id,'customers','edit'))
    or exists(select from budget_v2.project_departments pd join workspace_org_private.company_departments d on d.shared_department_id=pd.department_id where pd.project_id=p_id and d.company_id<>p_company and not workspace_org_private.shared_data_can(d.company_id,'customers','edit'))
    or exists(select from budget_v2.orders o where o.project_id=p_id and workspace_org_private.shared_project_order_company(o.id) is distinct from p_company and not workspace_org_private.shared_data_can(workspace_org_private.shared_project_order_company(o.id),'customers','edit'))
   then raise exception 'Cannot change project customer or company scope' using errcode='42501';end if;
   update budget_v2.projects set name=nm,end_user=end_user_name where id=p_id;
   update pras_private.projects pp set name=nm where pp.shared_id=p_id and exists(select from pras_private.payment_company_projects l where l.project_id=pp.id and l.company_id=p_company);
  end if;
 elsif p_kind='order' then
  pid:=nullif(p_data->>'project_id','')::bigint;
  if not workspace_org_private.shared_data_project_in_company(p_company,pid) then raise exception 'Choose a project in this company' using errcode='42501';end if;
  select p.customer_id into cid from budget_v2.projects p where p.id=pid for update;
  primary_dept:=nullif(p_data->>'primary_department_id','')::bigint;
  if not workspace_org_private.shared_data_company_department(p_company,primary_dept) then raise exception 'Choose the purchase order primary department in this company' using errcode='42501';end if;
  if jsonb_typeof(coalesce(p_data->'additional_department_ids','[]'::jsonb))<>'array' or jsonb_array_length(coalesce(p_data->'additional_department_ids','[]'::jsonb))>500 then raise exception 'Invalid purchase order departments' using errcode='22023';end if;
  more:=array(select distinct value::bigint from jsonb_array_elements_text(coalesce(p_data->'additional_department_ids','[]'::jsonb)) where value::bigint<>primary_dept order by value::bigint);
  if exists(select from unnest(more) d where not workspace_org_private.shared_data_company_department(p_company,d)) then raise exception 'Additional department outside company' using errcode='42501';end if;
  project_depts:=array[primary_dept]||more;
  po:=btrim(coalesce(p_data->>'order_number',''));erp:=btrim(coalesce(p_data->>'code',''));billing:=coalesce(nullif(p_data->>'billing_type',''),'milestones');
  category:=nullif(p_data->>'cost_category','');
  start_on:=nullif(p_data->>'start_date','')::date;end_on:=nullif(p_data->>'end_date','')::date;delivery_on:=nullif(p_data->>'delivery_date','')::date;final_on:=nullif(p_data->>'final_payment_date','')::date;po_date:=nullif(p_data->>'client_po_date','')::date;amount:=nullif(p_data->>'contract_value','')::numeric;
  if length(po) not between 1 and 120 or length(erp) not between 1 and 120 or billing not in ('milestones','monthly_rental','mixed') or category is not null and category not in ('Build & Operate / Monthly Rental','Industrial Construction & Fabrication','Local or Imported Supply','Technical Services') or start_on>end_on or (amount is not null and not(amount>=0 and amount<1000000000000)) then raise exception 'Check purchase order fields' using errcode='22023';end if;
  perform pg_advisory_xact_lock(hashtextextended('shared-cpr:'||pid,0));
  if exists(select from budget_v2.orders o where o.project_id=pid and o.id is distinct from p_id and (lower(btrim(o.order_number))=lower(po) or upper(btrim(o.code))=upper(erp))) then raise exception 'This PO or ERP code already exists for this project' using errcode='23505';end if;
  if p_id is null then
   insert into budget_v2.orders(project_id,customer_id,primary_department_id,secondary_department_ids,order_number,code,billing_type,start_date,end_date,client_po_date,contract_value,cost_category,delivery_date,final_payment_date)
   values(pid,cid,primary_dept,more,po,erp,billing,start_on,end_on,po_date,amount,category,delivery_on,final_on) returning id into target;
  else
   select * into existing_order from budget_v2.orders o where o.id=p_id and o.project_id=pid and o.closed_at is null and workspace_org_private.shared_project_order_company(o.id)=p_company for update;
   if not found then raise exception 'Order is closed or outside company scope' using errcode='42501';end if;
   if existing_order.primary_department_id is distinct from primary_dept then raise exception 'The existing purchase order primary department cannot be changed' using errcode='22023';end if;
   existing_depts:=array(select distinct d from (select unnest(existing_order.secondary_department_ids) d union select department_id from budget_v2.order_departments where order_id=p_id) x where d is not null);
   if not existing_depts<@project_depts then raise exception 'Existing purchase order departments cannot be removed here' using errcode='22023';end if;
   update budget_v2.orders set order_number=po,code=erp,billing_type=billing,start_date=start_on,end_date=end_on,client_po_date=po_date,contract_value=amount,cost_category=category,delivery_date=delivery_on,final_payment_date=final_on,secondary_department_ids=more where id=p_id;
  end if;
  -- Project-level department links are derived lookup indexes, never copied into other POs.
  insert into budget_v2.project_departments(project_id,department_id) select pid,d from unnest(project_depts) d on conflict do nothing;
  insert into budget_v2.department_customers(department_id,customer_id) select d,cid from unnest(project_depts) d on conflict do nothing;
  insert into budget_v2.order_departments(order_id,project_id,department_id) select target,pid,d from unnest(project_depts) d on conflict do nothing;
  perform workspace_org_private.link_global_project_first_order(p_company,pid,primary_dept);
  if p_data ? 'project_manager_id' then
   if not workspace_org_private.shared_data_finance(p_company) then raise exception 'Finance Manager assignment required' using errcode='42501';end if;
   select o.project_manager_id,o.primary_department_id into old_manager,primary_dept from budget_v2.orders o where o.id=target for update;
   if old_manager is distinct from nullif(p_data->>'expected_project_manager_id','')::uuid then raise exception 'Manager changed; reopen the order' using errcode='40001';end if;
   new_manager:=nullif(p_data->>'project_manager_id','')::uuid;why:=btrim(coalesce(p_data->>'manager_reason',''));
   if old_manager is distinct from new_manager then
    if length(why) not between 1 and 500 or (new_manager is not null and not workspace_org_private.shared_order_manager_eligible(p_company,new_manager)) then raise exception 'Select an eligible manager and give a reason' using errcode='22023';end if;
    update budget_v2.orders set project_manager_id=new_manager where id=target;
    insert into project_budget_live.master_manager_events(cpr_id,company_id,department_id,actor,prior_manager,assigned_manager,reason) values(target,p_company,primary_dept,auth.uid(),old_manager,new_manager,why);
   end if;
  end if;
 else raise exception 'Unknown customer record type' using errcode='22023';end if;
 insert into workspace_org_private.shared_data_events(company_id,actor,action,register_group,record_id,context)
 values(p_company,auth.uid(),case when p_id is null then 'add' else 'edit' end,'customers',target::text,jsonb_build_object('kind',p_kind));
 return target;
end $$;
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
 caps:=coalesce(public.budget_v2_access(),'{}'::jsonb)||jsonb_build_object('can_view',true,'can_input',
   exists(select from workspace_org_private.company_departments d where project_budget_live.master_scope(d.company_id,d.shared_department_id) and project_budget_live.workflow_role_allowed(d.company_id,d.shared_department_id,'entry','add')));
 caps:=caps||jsonb_build_object('report_scopes',to_jsonb(project_budget_live.available_report_kinds()));
 select coalesce(jsonb_agg(jsonb_build_object('name',d.name,'id',d.id,'company_id',l.company_id) order by d.name),'[]'::jsonb) into depts
 from budget_v2.departments d join workspace_org_private.company_departments l on l.shared_department_id=d.id
 where project_budget_live.master_scope(l.company_id,d.id) and (project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','add') or project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','edit'));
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
   and project_budget_live.workflow_allowed_for_all(l.company_id,project_budget_live.shared_depts(o.id),'entry','add')
 ) x;
 companies:=project_budget_live.editor_companies();
 if jsonb_array_length(companies)=0 then shared_orders:='[]'::jsonb;
 else
 SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY x.po,x.id),'[]'::jsonb) INTO shared_orders FROM (
  SELECT o.id,o.order_number po,o.code erp_code,p.id project_id,p.name project,c.id customer_id,c.name customer,
   d.id department_id,d.name department_name,l.company_id,co.name company_name,o.cost_category project_category,
   CASE WHEN project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','add') OR project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','edit') THEN o.start_date END project_definition_start,
   CASE WHEN project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','add') OR project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','edit') THEN o.end_date END project_definition_end,
   CASE WHEN project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','add') OR project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','edit') THEN o.delivery_date END delivery_date,
   CASE WHEN project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','add') OR project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','edit') THEN o.final_payment_date END final_payment_date,o.billing_type,
   CASE WHEN project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','add') OR project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','edit') THEN o.client_po_date END client_po_date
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
$function$;
commit;
