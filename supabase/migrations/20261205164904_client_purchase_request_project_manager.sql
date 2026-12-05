alter table budget_v2.orders add column project_manager_id uuid;
alter table budget_v2.orders add constraint orders_project_manager_assignment_fkey
 foreign key (project_manager_id, project_id)
 references budget_v2.pricing_project_managers(user_id, project_id)
 on delete set null (project_manager_id);
create index orders_project_manager_idx on budget_v2.orders(project_manager_id,project_id)
 where project_manager_id is not null;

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
  perform budget_v2.require_budget_input();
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
          and exists(select 1 from budget_v2.pricing_project_managers m where m.user_id=project_manager and m.project_id=project)
        ) then
          raise exception 'Select an eligible Project Manager assigned to this project';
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

CREATE OR REPLACE FUNCTION public.budget_v2_catalog()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform budget_v2.require_budget_view();
  return jsonb_build_object(
    'departments',(select coalesce(jsonb_agg(d order by d.name),'[]') from budget_v2.departments d where budget_v2.can_access_budget_department(d.id,'view')),
    'customers',(select coalesce(jsonb_agg(c order by c.name),'[]') from budget_v2.customers c where exists(select 1 from budget_v2.department_customers dc where dc.customer_id=c.id and budget_v2.can_access_budget_department(dc.department_id,'view')) or exists(select 1 from budget_v2.projects p where p.customer_id=c.id and budget_v2.can_access_budget_project(p.id,'view'))),
    'department_customers',(select coalesce(jsonb_agg(c),'[]') from budget_v2.department_customers c where budget_v2.can_access_budget_department(c.department_id,'view')),
    'projects',(select coalesce(jsonb_agg(p order by p.name),'[]') from budget_v2.projects p where budget_v2.can_access_budget_project(p.id,'view')),
    'project_departments',(select coalesce(jsonb_agg(d),'[]') from budget_v2.project_departments d where budget_v2.can_access_budget_department(d.department_id,'view')),
    'orders',(select coalesce(jsonb_agg(to_jsonb(o)||jsonb_build_object('project_manager',m.display_name) order by o.code),'[]') from budget_v2.orders o left join budget_v2.members m on m.user_id=o.project_manager_id where budget_v2.can_access_budget_order(o.id,'view')),
    'order_departments',(select coalesce(jsonb_agg(d),'[]') from budget_v2.order_departments d where budget_v2.can_access_budget_department(d.department_id,'view')),
    'categories',(select coalesce(jsonb_agg(c order by c.name),'[]') from budget_v2.categories c)
  );
end $function$;

CREATE OR REPLACE FUNCTION public.budget_v2_shared_admin_records(p_register text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare records jsonb;
begin
 if not exists(select 1 from budget_v2.members where user_id=auth.uid() and active and system_admin) then raise exception 'System Administrator permission required' using errcode='42501';end if;
 case p_register
 when 'suppliers' then select jsonb_agg(jsonb_build_object('id',id,'name',name,'phone',phone,'email',email) order by name) into records from budget_v2.pricing_suppliers where is_active;
 when 'items' then select jsonb_agg(jsonb_build_object('id',i.id,'item_code',i.item_code,'description',i.description,'unit',i.unit,'main_group_id',i.main_group_id,'sub_group_id',i.sub_group_id,'main_group',g.name,'sub_group',s.name) order by i.description,i.id) into records from budget_v2.pricing_item_master i left join budget_v2.pricing_item_groups g on g.id=i.main_group_id left join budget_v2.pricing_item_groups s on s.id=i.sub_group_id where i.active;
 when 'departments' then
  select jsonb_agg(jsonb_build_object('id',d.id,'name',d.name,'code',d.code,
   'purchase_value',t.purchase_value,'purchase_percent',t.purchase_percent) order by d.name)
  into records from budget_v2.departments d
  left join budget_v2.approved_department_purchase_totals() t on t.department_id=d.id;
 when 'customers' then select jsonb_agg(to_jsonb(c) order by c.name) into records from budget_v2.customers c;
 when 'projects' then select jsonb_agg(to_jsonb(p)||jsonb_build_object('customer',c.name) order by p.name) into records from budget_v2.projects p left join budget_v2.customers c on c.id=p.customer_id;
 when 'orders' then select jsonb_agg(to_jsonb(o)||jsonb_build_object('project',p.name,'customer',c.name,'project_manager',m.display_name) order by o.order_number,o.code) into records from budget_v2.orders o join budget_v2.projects p on p.id=o.project_id join budget_v2.customers c on c.id=o.customer_id left join budget_v2.members m on m.user_id=o.project_manager_id;
 else raise exception 'Unknown shared register';end case;
 return jsonb_build_object('records',coalesce(records,'[]'::jsonb),
 'departments',(select coalesce(jsonb_agg(jsonb_build_object('id',id,'name',name) order by name),'[]'::jsonb) from budget_v2.departments),
 'customers',(select coalesce(jsonb_agg(jsonb_build_object('id',id,'name',name) order by name),'[]'::jsonb) from budget_v2.customers),
 'projects',(select coalesce(jsonb_agg(jsonb_build_object('id',id,'name',name,'customer_id',customer_id) order by name),'[]'::jsonb) from budget_v2.projects),
 'groups',(select coalesce(jsonb_agg(jsonb_build_object('id',id,'name',name,'parent_group_id',parent_group_id) order by name),'[]'::jsonb) from budget_v2.pricing_item_groups where active));
end $function$;

create function public.budget_v2_shared_orders_with_manager()
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $function$
begin
 if auth.uid() is null or not public.budget_v2_shared_history_access() then
  raise exception 'Shared Data access is required' using errcode='42501';
 end if;
 return coalesce((
  select jsonb_agg(jsonb_build_array(o.order_number,o.code,p.name,c.name,m.display_name) order by o.order_number,o.code)
  from budget_v2.orders o
  join budget_v2.projects p on p.id=o.project_id
  join budget_v2.customers c on c.id=o.customer_id
  left join budget_v2.members m on m.user_id=o.project_manager_id
  where budget_v2.can_access_budget_order(o.id,'view')
   or budget_v2.can_access_pricing_department(coalesce(o.primary_department_id,p.department_id),'read')
   or exists(select 1 from budget_v2.order_departments od where od.order_id=o.id and budget_v2.can_access_pricing_department(od.department_id,'read'))
 ),'[]'::jsonb);
end;
$function$;
revoke all on function public.budget_v2_shared_orders_with_manager() from public,anon;
grant execute on function public.budget_v2_shared_orders_with_manager() to authenticated;

create function public.budget_v2_order_project_manager_options(p_project_id bigint)
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $function$
begin
 if auth.uid() is null or not budget_v2.can_access_budget_project(p_project_id,'view') then
  raise exception 'Project access is required' using errcode='42501';
 end if;
 return coalesce((
  select jsonb_agg(jsonb_build_object('id',a.user_id,'name',m.display_name) order by m.display_name,a.user_id)
  from budget_v2.pricing_project_managers a
  join budget_v2.members m on m.user_id=a.user_id
  where a.project_id=p_project_id and budget_v2.pricing_project_manager_eligible(a.user_id)
 ),'[]'::jsonb);
end;
$function$;

create function public.budget_v2_pricing_project_manager_purchase_orders()
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $function$
begin
 if not public.budget_v2_pricing_project_manager_access() then
  raise exception 'Project Manager access is required' using errcode='42501';
 end if;
 return coalesce((
  select jsonb_agg(jsonb_build_object(
   'order_number',o.order_number,'code',o.code,'project',p.name,'customer',c.name,
   'start_date',o.start_date,'end_date',o.end_date,'closed',o.closed_at is not null
  ) order by o.closed_at nulls first,o.order_number,o.code)
  from budget_v2.orders o
  join budget_v2.projects p on p.id=o.project_id
  join budget_v2.customers c on c.id=o.customer_id
  where o.project_manager_id=auth.uid()
 ),'[]'::jsonb);
end;
$function$;
revoke all on function public.budget_v2_order_project_manager_options(bigint) from public,anon;
revoke all on function public.budget_v2_pricing_project_manager_purchase_orders() from public,anon;
grant execute on function public.budget_v2_order_project_manager_options(bigint) to authenticated;
grant execute on function public.budget_v2_pricing_project_manager_purchase_orders() to authenticated;
