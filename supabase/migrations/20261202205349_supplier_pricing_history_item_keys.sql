CREATE OR REPLACE FUNCTION public.budget_v2_pricing_history()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$declare v_items jsonb;v_suppliers jsonb;begin
 if not exists(select 1 from budget_v2.pricing_members where user_id=auth.uid() and active and can_read) then raise exception 'Read permission required';end if;
 select coalesce(jsonb_agg(to_jsonb(x) order by x.comparison_date,x.comparison_no),'[]'::jsonb) into v_items from (
  select i.item_code,i.description,c.comparison_no,c.comparison_date,s.supplier_name_snapshot supplier_name,o.net_unit_price_sar,
   lag(o.net_unit_price_sar) over(partition by lower(coalesce(i.item_code,'')||'|'||i.description) order by c.comparison_date,c.id) previous_price
  from budget_v2.pricing_awards a join budget_v2.pricing_items i on i.id=a.item_id join budget_v2.pricing_comparisons c on c.id=a.comparison_id
  join budget_v2.pricing_offers o on o.id=a.offer_id join budget_v2.pricing_comparison_suppliers s on s.id=o.comparison_supplier_id where c.status='approved'
 )x;
 select coalesce(jsonb_agg(to_jsonb(y)),'[]'::jsonb) into v_suppliers from (
  select s.id,s.name,count(distinct cs.comparison_id) quote_count,count(distinct a.comparison_id) win_count,
   count(a.item_id) item_wins,coalesce(sum(case when a.offer_id=o.id then o.net_unit_price_sar*i.quantity else 0 end),0) awarded_total_sar
  from budget_v2.pricing_suppliers s left join budget_v2.pricing_comparison_suppliers cs on cs.supplier_id=s.id
  left join budget_v2.pricing_comparisons c on c.id=cs.comparison_id and c.status='approved'
  left join budget_v2.pricing_offers o on o.comparison_supplier_id=cs.id and o.comparison_id=c.id
  left join budget_v2.pricing_items i on i.id=o.item_id left join budget_v2.pricing_awards a on a.offer_id=o.id and a.comparison_id=c.id
  group by s.id,s.name
 )y;
 return jsonb_build_object('item_history',v_items,'supplier_history',v_suppliers);
end$function$
