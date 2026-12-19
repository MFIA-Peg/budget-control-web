begin;
create or replace function public.budget_v2_scoped_shared_data(p_register text)
returns jsonb language plpgsql stable security definer set search_path to ''
as $function$
declare scope_ids bigint[]; company_ids uuid[]; result jsonb;
begin
 perform budget_v2.require_operations_identity();
 select array_agg(distinct s.shared_department_id),array_agg(distinct e.company_id)
 into scope_ids,company_ids
 from pras_private.central_effective e
 join pras_private.departments d on d.id::text=e.department_id
 join workspace_org_private.company_departments s on s.company_id=e.company_id and s.shared_department_id=d.shared_id
 where e.member=auth.uid() and e.portal='budget'
 and split_part(e.path,'/',4)='approver' and split_part(e.path,'/',5)='approve'
 and (select count(*) from workspace_org_private.company_departments x where x.shared_department_id=s.shared_department_id)=1;
 if p_register='access' then return to_jsonb(coalesce(cardinality(scope_ids)>0,false)); end if;
 if coalesce(cardinality(scope_ids),0)=0 then
  raise exception 'Scoped Shared Data access is required' using errcode='42501';
 end if;
 case p_register
 when 'customers' then
  select jsonb_agg(jsonb_build_array(c.name) order by c.name,c.id) into result
  from budget_v2.customers c where exists(select 1 from budget_v2.department_customers dc where dc.customer_id=c.id and dc.department_id=any(scope_ids));
 when 'suppliers' then
  select jsonb_agg(jsonb_build_array(v.name,case when flags.approved then 'Approved' else 'Historical · not approved' end) order by v.name,v.id) into result
  from budget_v2.pricing_suppliers v
  cross join lateral (
   select exists(select 1 from workspace_org_private.vendor_company_enrollment en where en.supplier_id=v.id and en.company_id=any(company_ids)) as approved
  ) flags
  where v.is_active and (flags.approved or exists(
    select 1 from budget_v2.pricing_historical_purchases h
    join workspace_org_private.company_departments d on d.shared_department_id=h.department_id and d.company_id=any(company_ids)
    where h.supplier_id=v.id and (select count(*) from workspace_org_private.company_departments x where x.shared_department_id=h.department_id)=1
  ));
 when 'projects' then
  select jsonb_agg(jsonb_build_array(p.name,c.name,p.status) order by p.name,p.id) into result
  from budget_v2.projects p join budget_v2.customers c on c.id=p.customer_id where p.department_id=any(scope_ids);
 when 'orders' then
  select jsonb_agg(jsonb_build_array(o.order_number,o.code,p.name,c.name,null) order by o.order_number,o.id) into result
  from budget_v2.orders o join budget_v2.projects p on p.id=o.project_id join budget_v2.customers c on c.id=coalesce(o.customer_id,p.customer_id)
  where p.department_id=any(scope_ids) and coalesce(o.primary_department_id,p.department_id)=any(scope_ids);
 when 'item-costs' then
  select jsonb_agg(jsonb_build_array(i.item_code,i.description,h.purchase_date,h.unit,h.unit_price,h.currency) order by h.purchase_date desc,h.id) into result
  from budget_v2.pricing_historical_purchases h join budget_v2.pricing_item_master i on i.id=h.item_id where h.department_id=any(scope_ids);
 else raise exception 'Unknown scoped Shared Data register' using errcode='22023';
 end case;
 return coalesce(result,'[]'::jsonb);
end;
$function$;
revoke all on function public.budget_v2_scoped_shared_data(text) from public,anon,authenticated;
grant execute on function public.budget_v2_scoped_shared_data(text) to authenticated;
commit;
