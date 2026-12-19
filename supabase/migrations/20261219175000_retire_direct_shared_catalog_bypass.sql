-- After the reviewed Catalog workflows are installed, retire direct creation/edit bypasses.
create or replace function public.budget_v2_shared_save_record(p_register text,p_id bigint,p_data jsonb)
returns bigint language plpgsql security definer set search_path='' as $$
begin
 perform budget_v2.require_workspace_system_admin();
 if p_register in ('suppliers','projects','orders') then raise exception 'Use the assigned operational registration and approval workflow' using errcode='42501';end if;
 if p_register='customers' and p_data ? 'department_ids' then
  if jsonb_typeof(p_data->'department_ids') is distinct from 'array' then raise exception 'Select authorized company departments' using errcode='22023';end if;
  if exists(select 1 from jsonb_array_elements_text(p_data->'department_ids') x where (select count(*) from workspace_org_private.company_departments d where d.shared_department_id=x.value::bigint)<>1) then raise exception 'Select departments with an unambiguous company link' using errcode='42501';end if;
  if p_id is not null and exists(select 1 from budget_v2.department_customers dc where dc.customer_id=p_id
    and not exists(select 1 from jsonb_array_elements_text(p_data->'department_ids') x where x.value::bigint=dc.department_id)
    and exists(select 1 from budget_v2.projects p where p.customer_id=p_id and (p.department_id=dc.department_id or exists(select 1 from budget_v2.project_departments pd where pd.project_id=p.id and pd.department_id=dc.department_id)))) then
    raise exception 'This client department is used by an existing project; no link was removed' using errcode='22023';end if;
 end if;
 return workspace_admin_impl.budget_v2_shared_save_record(p_register,p_id,p_data);
end; $$;
create or replace function public.budget_v2_shared_delete_record(p_register text,p_id bigint)
returns bigint language plpgsql security definer set search_path='' as $$
begin
 perform budget_v2.require_workspace_system_admin();
 if p_register in ('suppliers','projects','orders') then raise exception 'Approved shared records cannot be deleted through general administration' using errcode='42501';end if;
 return workspace_admin_impl.budget_v2_shared_delete_record(p_register,p_id);
end; $$;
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
create or replace function public.budget_v2_shared_admin_records(p_register text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare result jsonb; rows jsonb;
begin
 perform budget_v2.require_workspace_system_admin();
 result:=workspace_admin_impl.budget_v2_shared_admin_records(p_register);
 if p_register<>'customers' then return result;end if;
 select coalesce(jsonb_agg(r.value||jsonb_build_object('department_ids',coalesce((select jsonb_agg(dc.department_id order by dc.department_id) from budget_v2.department_customers dc where dc.customer_id=(r.value->>'id')::bigint),'[]'::jsonb)) order by r.ordinality),'[]'::jsonb)
 into rows from jsonb_array_elements(result->'records') with ordinality r(value,ordinality);
 return result||jsonb_build_object('records',rows,'customer_departments',coalesce((select jsonb_agg(jsonb_build_object('id',d.id,'name',d.name,'company',c.name) order by c.name,d.name) from workspace_org_private.company_departments l join budget_v2.departments d on d.id=l.shared_department_id join pras_private.companies c on c.id=l.company_id where (select count(*) from workspace_org_private.company_departments other where other.shared_department_id=l.shared_department_id)=1),'[]'::jsonb));
end; $$;