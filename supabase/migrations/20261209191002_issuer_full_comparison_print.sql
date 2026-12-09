-- Full internal PO-file comparison. Access follows an individual award line,
-- not the general report permission or a comparison number from the client.
create function public.budget_v2_pricing_issuer_full_print(
 p_item_id bigint,p_version integer,p_role_owner uuid default null
)
returns jsonb language plpgsql stable security definer set search_path='' as $fn$
declare
 actor uuid:=auth.uid();
 c budget_v2.pricing_comparisons%rowtype;
 r budget_v2.pricing_line_routes%rowtype;
 owner_id uuid;
 result jsonb;
begin
 if actor is null or workspace_auth_private.first_login_blocks_session() or not exists (
  select 1 from budget_v2.members m where m.user_id=actor and m.active and m.removed_at is null
 ) then raise exception 'This supplier order printout is unavailable.' using errcode='42501'; end if;
 select r0.* into r from budget_v2.pricing_line_routes r0 where r0.item_id=p_item_id;
 if not found or r.stage not in ('issue','completed') or r.position_version is distinct from p_version
   or r.selected_offer_id is null then
  raise exception 'This supplier order printout is unavailable.' using errcode='42501';
 end if;
 select c0.* into c from budget_v2.pricing_comparisons c0 where c0.id=r.comparison_id;
 if not found or c.is_preliminary or c.target_order_id is null
   or not exists(select 1 from budget_v2.pricing_awards w where w.comparison_id=c.id
     and w.item_id=r.item_id and w.offer_id=r.selected_offer_id) then
  raise exception 'This supplier order printout is unavailable.' using errcode='42501';
 end if;
 if r.stage='issue' then
  owner_id:=r.recipient_id;
  if p_role_owner is null then
   if actor is distinct from owner_id or not coalesce(budget_v2.pricing_line_can_act(
    actor,r.item_id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor),false) then
    raise exception 'This supplier order printout is unavailable.' using errcode='42501';
   end if;
  elsif p_role_owner is distinct from owner_id
    or not coalesce(budget_v2.pricing_finance_may_act_in_role(actor),false)
    or not coalesce(budget_v2.pricing_finance_role_owner_eligible(c,r,'issue',owner_id,actor),false) then
   raise exception 'This supplier order printout is unavailable.' using errcode='42501';
  end if;
 else
  -- Issuance clears recipient_id. The last recorded issue event preserves the
  -- true executor and any explicit delegated owner. No historical reassignment.
  select coalesce((e.event_data#>>'{role_mode,role_owner_id}')::uuid,e.actor_id)
  into owner_id from budget_v2.pricing_line_route_events e where e.item_id=r.item_id
    and e.action='issue' and e.from_stage='issue' and e.to_stage='completed'
    and e.event_data->>'po_reference'=r.po_reference order by e.id desc limit 1;
  if p_role_owner is null and actor is distinct from owner_id
   or p_role_owner is not null and (p_role_owner is distinct from owner_id or actor=p_role_owner
    or not coalesce(budget_v2.pricing_finance_may_act_in_role(actor),false)) then
   raise exception 'This supplier order printout is unavailable.' using errcode='42501';
  end if;
 end if;
 if owner_id is null or owner_id=c.created_by or owner_id=r.finance_actor
  or not exists(select 1 from budget_v2.members m where m.user_id=owner_id and m.active and m.removed_at is null)
  or not exists(select 1 from budget_v2.pricing_po_issuers m where m.user_id=owner_id and m.department_id=c.department_id)
  or not coalesce(budget_v2.pricing_line_role(owner_id,'issue',c.project_id,c.department_id,c.created_by),false) then
  raise exception 'This supplier order printout is unavailable.' using errcode='42501';
 end if;

 with vals as materialized(select * from budget_v2.pricing_quote_values(c.id)),
 report_items as materialized (
   select i.*, r0.stage as route_stage, r0.po_reference as route_po
   from budget_v2.pricing_items i left join budget_v2.pricing_line_routes r0 on r0.item_id=i.id and r0.comparison_id=c.id
   where i.comparison_id=c.id
 ),
 summary as materialized (
  select i.line_no,i.item_code,i.description,i.quantity,i.unit,i.route_stage as stage,
    i.route_po as po_reference,s.supplier_name_snapshot as supplier,o.alternative_description,
    case when v.issued_total is not null and i.quantity>0 then round(v.issued_total/i.quantity,6) end as unit_price_sar,
    v.issued_discount as discount_sar,v.issued_total as total_sar
  from report_items i join budget_v2.pricing_awards a on a.comparison_id=c.id and a.item_id=i.id
  join budget_v2.pricing_offers o on o.id=a.offer_id and o.comparison_id=c.id and o.item_id=i.id
  join budget_v2.pricing_comparison_suppliers s on s.id=o.comparison_supplier_id and s.comparison_id=c.id
  left join vals v on v.offer_id=o.id
  where i.route_stage in ('issue','completed')
 )
 select jsonb_build_object(
  'report',jsonb_build_object('id',c.id,'comparison_no',c.comparison_no,'title',c.title,'status',c.status,
   'comparison_date',c.comparison_date,'notes',c.notes,
   'project_context',jsonb_strip_nulls(jsonb_build_object('project',p.name,'customer',cu.name,'department',d.name,
    'client_request',coalesce(nullif(btrim(po.order_number),''),po.code))),
   'suppliers',(select coalesce(jsonb_agg(jsonb_build_object(
     'id',s.id,'name',s.supplier_name_snapshot,'payment_terms',s.payment_terms,'supply_terms',s.supply_terms,
     'delivery_notes',s.delivery_notes,'quote_discount_sar',s.quote_discount_sar,'quote_discount_mode',s.quote_discount_mode
    ) order by s.sort_order,s.id),'[]'::jsonb) from budget_v2.pricing_comparison_suppliers s where s.comparison_id=c.id),
   'items',(select coalesce(jsonb_agg(jsonb_build_object('id',i.id,'line_no',i.line_no,'item_code',i.item_code,
    'description',i.description,'quantity',i.quantity,'unit',i.unit,'stage',i.route_stage,
    'offers',(select coalesce(jsonb_agg(jsonb_build_object('id',o.id,'supplier_id',o.comparison_supplier_id,
      'alternative_key',o.alternative_key,'alternative_description',o.alternative_description,'price_note',o.price_note,
      'net_unit_price_sar',case when v.quote_discount>0 and i.quantity>0 then round((v.base_total-v.quote_discount)/i.quantity,6) else o.net_unit_price_sar end,
      'line_total_sar',v.base_total-v.quote_discount,
      'quote_discount_allocated_sar',v.quote_discount,'quote_discount_mode',v.mode
     ) order by o.id),'[]'::jsonb)
     from budget_v2.pricing_offers o left join vals v on v.offer_id=o.id where o.comparison_id=c.id and o.item_id=i.id)
   ) order by i.line_no,i.id),'[]'::jsonb) from report_items i)),
  'summary',(select coalesce(jsonb_agg(to_jsonb(s) order by s.line_no),'[]'::jsonb) from summary s))
 into result
 from budget_v2.pricing_comparisons c0
 left join budget_v2.projects p on p.id=c.project_id
 left join budget_v2.customers cu on cu.id=c.customer_id
 left join budget_v2.departments d on d.id=c.department_id
 left join budget_v2.orders po on po.id=c.target_order_id
 where c0.id=c.id;
 return result;
end
$fn$;
revoke all on function public.budget_v2_pricing_issuer_full_print(bigint,integer,uuid) from public,anon,authenticated;
grant execute on function public.budget_v2_pricing_issuer_full_print(bigint,integer,uuid) to authenticated;
notify pgrst,'reload schema';
