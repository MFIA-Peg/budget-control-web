alter table budget_v2.members add column project_manager boolean not null default false;
update budget_v2.members m set project_manager=true
where exists(select 1 from budget_v2.pricing_project_managers a where a.user_id=m.user_id)
   or exists(select 1 from budget_v2.orders o where o.project_manager_id=m.user_id);

create or replace function budget_v2.project_manager_assigned_order(p_user uuid,p_order bigint,p_project bigint)
returns boolean
language sql stable
set search_path = ''
as $$
 select exists(select 1 from budget_v2.orders o
  where o.id=p_order and o.project_id=p_project and o.project_manager_id=p_user);
$$;
revoke all on function budget_v2.project_manager_assigned_order(uuid,bigint,bigint) from public, anon, authenticated;

CREATE OR REPLACE FUNCTION public.budget_v2_set_project_manager_role(p_user_id uuid, p_enabled boolean)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
 target_email text;
begin
 if not exists (
  select 1 from budget_v2.members where user_id = auth.uid() and active and system_admin
 ) then
  raise exception 'System Administrator access required' using errcode = '42501';
 end if;

 if p_enabled is null then raise exception 'Select a valid workflow role'; end if;
 if not p_enabled then
  update budget_v2.members set project_manager=false where user_id=p_user_id and removed_at is null;
  if not found then raise exception 'User not found'; end if;
  return;
 end if;
 select u.email into target_email
 from budget_v2.members m join auth.users u on u.id = m.user_id
 where m.user_id = p_user_id and m.active and m.removed_at is null
   and not (m.finance_admin or m.system_admin) and u.email_confirmed_at is not null
 for update of m;
 if not found then
  raise exception 'Select an active, verified user without administrator access';
 end if;

 if exists (select 1 from budget_v2.pricing_po_issuers where user_id = p_user_id) then
  raise exception 'Remove Vendor Purchase Order Issuer assignments before assigning Project Manager';
 end if;

 if exists (select 1 from budget_v2.pricing_members where user_id = p_user_id and active) then
  perform public.budget_v2_pricing_manage_permissions(target_email,false,false,false,false,false,false,false,false);
  perform public.budget_v2_save_portal_department_permissions(target_email,'supplier_pricing','[]');
  perform public.budget_v2_save_member_departments(target_email,'[]');
 end if;

 update budget_v2.members set project_manager=true where user_id=p_user_id;
end;
$function$;

CREATE OR REPLACE FUNCTION budget_v2.pricing_project_manager_eligible(p_user_id uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  select exists (
    select 1 from budget_v2.members m
    where m.user_id = p_user_id and m.active and m.project_manager and m.removed_at is null and not (m.system_admin or m.finance_admin)
  ) and not exists (
    select 1 from budget_v2.pricing_members p where p.user_id = p_user_id and p.active
  )
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_members()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare out_json jsonb;
begin
 if not exists(select 1 from budget_v2.members where user_id=auth.uid() and active and (finance_admin or system_admin)) then
  raise exception 'Finance manager or system administrator permission required' using errcode='42501';
 end if;
 select coalesce(jsonb_agg(
  jsonb_build_object(
   'user_id',m.user_id,'username',coalesce(m.username,m.display_name),'display_name',m.display_name,'email',u.email,
   'project_manager',m.project_manager,'active',m.active,'finance_admin',m.finance_admin,'system_admin',m.system_admin,'role_code',m.role_code,'self',m.user_id=auth.uid(),
   'budget_portal',m.active and (m.finance_admin or m.role_code<>'restricted'),
   'pricing_portal',m.active and coalesce(p.active and p.can_read and exists(select 1 from budget_v2.member_department_access a where a.user_id=m.user_id and a.can_view),false),
   'pricing_permissions',jsonb_build_object(
    'can_enter',coalesce(p.can_enter,false),'can_read',coalesce(p.can_read,false),'can_add',coalesce(p.can_add,false),
    'can_edit',coalesce(p.can_edit,false),'can_delete',coalesce(p.can_delete,false),'can_review',coalesce(p.can_review,false),'can_approve',coalesce(p.can_approve,false)
   ),
   'departments',(select coalesce(jsonb_agg(jsonb_build_object(
      'department_id',d.id,'department_name',d.name,'role_code',a.role_code,'can_view',a.can_view,
      'can_add',a.can_add,'can_edit',a.can_edit,'can_delete',a.can_delete,'can_review',a.can_review,
      'can_final_approve',a.can_final_approve,'can_export',a.can_export
   ) order by d.name),'[]'::jsonb) from budget_v2.member_department_access a join budget_v2.departments d on d.id=a.department_id where a.user_id=m.user_id)
  ) order by coalesce(m.username,m.display_name),u.email),'[]'::jsonb)
 into out_json
 from budget_v2.members m join auth.users u on u.id=m.user_id
 left join budget_v2.pricing_members p on p.user_id=m.user_id
 where m.removed_at is null;
 return out_json;
end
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

CREATE OR REPLACE FUNCTION public.budget_v2_order_project_manager_options(p_project_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 if auth.uid() is null or not budget_v2.can_access_budget_project(p_project_id,'view') then
  raise exception 'Project access is required' using errcode='42501';
 end if;
 return coalesce((
  select jsonb_agg(jsonb_build_object('id',m.user_id,'name',m.display_name) order by m.display_name,m.user_id)
  from budget_v2.members m where budget_v2.pricing_project_manager_eligible(m.user_id)
 ),'[]'::jsonb);
end;
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_project_manager_access()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select budget_v2.pricing_project_manager_eligible(auth.uid())
$function$;

CREATE OR REPLACE FUNCTION budget_v2.pricing_line_role(p_user uuid, p_stage text, p_project bigint, p_department bigint, p_creator uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 select exists(select 1 from budget_v2.members m where m.user_id=p_user and m.active)
 and case
  when budget_v2.pricing_workflow_supervisor(p_user) then
    p_stage='creator' or (p_user<>p_creator and p_stage in ('project','purchasing','finance','issue'))
  else case p_stage
  when 'creator' then p_user=p_creator and exists(
   select 1 from budget_v2.pricing_members pm join budget_v2.members m using(user_id)
   where pm.user_id=p_user and pm.active and pm.can_read and (pm.can_add or pm.can_edit or m.system_admin)
   and (m.system_admin or exists(select 1 from budget_v2.member_department_access a
    where a.user_id=p_user and a.department_id=p_department and (a.can_add or a.can_edit))))
  when 'project' then p_user<>p_creator and budget_v2.pricing_project_manager_eligible(p_user)
  when 'purchasing' then p_user<>p_creator and exists(
   select 1 from budget_v2.eligible_pricing_reviewers(p_department,p_creator) r where r.reviewer_id=p_user)
  when 'finance' then p_user<>p_creator and exists(
   select 1 from budget_v2.members m join budget_v2.pricing_members pm using(user_id)
   where m.user_id=p_user and m.active and pm.active and pm.can_approve
   and ((m.finance_admin and m.system_admin) or exists(select 1 from budget_v2.member_department_access a
    where a.user_id=p_user and a.department_id=p_department and a.can_final_approve
      and (m.finance_admin or a.role_code='final_approver'))))
  when 'issue' then p_user<>p_creator and exists(
   select 1 from budget_v2.pricing_po_issuers a where a.user_id=p_user and a.department_id=p_department)
   and not exists(select 1 from budget_v2.members pm where pm.user_id=p_user and pm.project_manager)
  else false
 end end
$function$;

CREATE OR REPLACE FUNCTION budget_v2.pricing_line_can_act(p_user uuid, p_item bigint, p_stage text, p_project bigint, p_department bigint, p_creator uuid, p_finance_actor uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 select budget_v2.pricing_line_role(p_user,p_stage,p_project,p_department,p_creator)
 and (p_stage<>'project' or budget_v2.pricing_workflow_supervisor(p_user) or exists(
  select 1 from budget_v2.pricing_items i join budget_v2.pricing_comparisons c on c.id=i.comparison_id
  where i.id=p_item and budget_v2.project_manager_assigned_order(p_user,c.target_order_id,c.project_id)
 ))
 and (p_stage<>'issue' or p_finance_actor is distinct from p_user)
 and not exists (
  select 1 from budget_v2.pricing_line_route_events e
  where e.item_id=p_item and e.actor_id=p_user and (
   (p_stage='finance' and e.from_stage in ('project','purchasing'))
   or (budget_v2.pricing_workflow_supervisor(p_user) and case p_stage
    when 'creator' then e.from_stage in ('project','purchasing','finance','issue')
    when 'project' then e.action='sent' or e.from_stage in ('creator','finance','issue')
    when 'purchasing' then e.action='sent' or e.from_stage in ('creator','finance','issue')
    when 'finance' then e.action='sent' or e.from_stage in ('creator','issue')
    when 'issue' then e.action='sent' or e.from_stage in ('creator','project','purchasing','finance')
    else false end)
  )
 );
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_line_dispatch_options(p_comparison_id bigint)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select coalesce(jsonb_agg(route.stage order by route.position),'[]')
 from budget_v2.pricing_comparisons c
 cross join (values ('purchasing',1),('project',2),('finance',3)) route(stage,position)
 where c.id=p_comparison_id and c.status in ('draft','returned') and c.target_order_id is not null
   and budget_v2.pricing_line_role(auth.uid(),'creator',c.project_id,c.department_id,c.created_by)
   and exists(select 1 from budget_v2.members m
    where m.user_id<>auth.uid() and budget_v2.pricing_line_role(m.user_id,route.stage,c.project_id,c.department_id,c.created_by)
      and (route.stage<>'project' or budget_v2.pricing_workflow_supervisor(m.user_id)
           or budget_v2.project_manager_assigned_order(m.user_id,c.target_order_id,c.project_id)))
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_line_dispatch_details(p_comparison_id bigint)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select jsonb_build_object(
  'destinations', options.destinations,
  'project_managers', case when options.destinations ? 'project' then (
   select coalesce(jsonb_agg(coalesce(nullif(btrim(m.display_name), ''), 'Project Manager') order by m.display_name, m.user_id), '[]'::jsonb)
   from budget_v2.members m
   where budget_v2.project_manager_assigned_order(m.user_id,c.target_order_id,c.project_id)
    and budget_v2.pricing_line_role(m.user_id, 'project', c.project_id, c.department_id, c.created_by)
  ) else '[]'::jsonb end
 )
 from budget_v2.pricing_comparisons c
 cross join lateral (select public.budget_v2_pricing_line_dispatch_options(c.id) destinations) options
 where c.id = p_comparison_id
  and c.status in ('draft', 'returned')
  and c.target_order_id is not null
  and budget_v2.pricing_line_role(auth.uid(), 'creator', c.project_id, c.department_id, c.created_by);
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_project_manager_comparisons()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select coalesce(jsonb_agg(jsonb_build_object(
    'id',c.id,'number',c.comparison_no,'date',c.comparison_date,'project',p.name
  ) order by c.comparison_date desc,c.id desc),'[]')
  from budget_v2.pricing_comparisons c
  join budget_v2.projects p on p.id=c.project_id
  where budget_v2.pricing_project_manager_eligible(auth.uid())
    and budget_v2.project_manager_assigned_order(auth.uid(),c.target_order_id,c.project_id)
    and c.status in ('submitted','pending_approval')
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_project_manager_report(p_comparison_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare report jsonb;
begin
  with target as (
    select c.id,c.comparison_no,c.comparison_date
    from budget_v2.pricing_comparisons c
    where c.id=p_comparison_id and (
      (c.status in ('submitted','pending_approval') and budget_v2.pricing_project_manager_eligible(auth.uid())
       and budget_v2.project_manager_assigned_order(auth.uid(),c.target_order_id,c.project_id))
      or (c.status='line_workflow' and exists (
       select 1 from budget_v2.pricing_line_routes r where r.comparison_id=c.id and r.stage='project'
        and budget_v2.pricing_line_can_act(auth.uid(),r.item_id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor)
      )))

  ), aliases as (
    select s.id,s.supplier_name_snapshot,
           row_number() over (order by md5(t.id::text || ':' || auth.uid()::text || ':' || s.id::text)) as ordinal
    from target t join budget_v2.pricing_comparison_suppliers s on s.comparison_id=t.id
  )
  select jsonb_build_object(
    'number',t.comparison_no,'date',t.comparison_date,
    'suppliers',(select coalesce(jsonb_agg('Supplier ' || a.ordinal order by a.ordinal),'[]') from aliases a),
    'items',(select coalesce(jsonb_agg(jsonb_build_object(
      'id',i.id,'line',i.line_no,'item_code',i.item_code,
      'description',case when exists (
        select 1 from aliases a
        where nullif(btrim(a.supplier_name_snapshot),'') is not null
          and strpos(lower(i.description),lower(btrim(a.supplier_name_snapshot))) > 0
      ) then 'Description withheld for blind review' else i.description end,
      'quantity',i.quantity,'unit',i.unit,
      'offers',(select coalesce(jsonb_agg(jsonb_build_object(
        'supplier',a.ordinal,'unit_price',o.net_unit_price_sar,
        'line_total',round(o.net_unit_price_sar*i.quantity,2)
      ) order by a.ordinal),'[]')
      from aliases a join budget_v2.pricing_offers o on o.comparison_supplier_id=a.id
      where o.comparison_id=t.id and o.item_id=i.id)
    ) order by i.line_no),'[]')
    from budget_v2.pricing_items i where i.comparison_id=t.id)
  ) into report from target t;
  if report is null then raise exception 'Comparison is unavailable for this project' using errcode='42501'; end if;
  return report;
end
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_issuer_permissions(p_user uuid DEFAULT NULL::uuid, p_department bigint DEFAULT NULL::bigint, p_grant boolean DEFAULT NULL::boolean)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 if not exists(select 1 from budget_v2.members where user_id=auth.uid() and active and system_admin)
  then raise exception 'System Administrator access required' using errcode='42501'; end if;
 if p_grant is true then
  if not exists(select 1 from budget_v2.members where user_id=p_user and active)
   or exists(select 1 from budget_v2.members where user_id=p_user and project_manager)
   then raise exception 'Select an active account without the Project Manager workflow role'; end if;
  insert into budget_v2.pricing_po_issuers(user_id,department_id) values(p_user,p_department) on conflict do nothing;
 elsif p_grant is false then
  delete from budget_v2.pricing_po_issuers where user_id=p_user and department_id=p_department;
 end if;
 return jsonb_build_object(
  'members',(select coalesce(jsonb_agg(jsonb_build_object('id',user_id,'name',display_name) order by display_name),'[]')
   from budget_v2.members m where m.active
    and not m.project_manager),
  'departments',(select coalesce(jsonb_agg(jsonb_build_object('id',id,'name',name) order by name),'[]')
   from budget_v2.departments),
  'assignments',(select coalesce(jsonb_agg(jsonb_build_object('user_id',a.user_id,'department_id',a.department_id,
   'member',m.display_name,'department',d.name) order by m.display_name,d.name),'[]')
   from budget_v2.pricing_po_issuers a join budget_v2.members m on m.user_id=a.user_id
   join budget_v2.departments d on d.id=a.department_id));
end
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_line_inbox_access()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select exists(
  select 1 from budget_v2.pricing_po_issuers a join budget_v2.members m using(user_id)
  where a.user_id=auth.uid() and m.active
   and not m.project_manager)
$function$;

revoke execute on function public.budget_v2_assign_project_manager_role(uuid,bigint) from public, anon, authenticated;
revoke execute on function public.budget_v2_pricing_project_manager_permissions(uuid,bigint,boolean) from public, anon, authenticated;
revoke execute on function public.budget_v2_create_project_with_manager(text,jsonb) from public, anon, authenticated;
revoke execute on function public.budget_v2_new_project_manager_options() from public, anon, authenticated;
revoke all on function public.budget_v2_set_project_manager_role(uuid,boolean) from public, anon;
grant execute on function public.budget_v2_set_project_manager_role(uuid,boolean) to authenticated;
