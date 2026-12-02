CREATE OR REPLACE FUNCTION public.budget_v2_pricing_categories()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$ begin
 if not exists(select 1 from budget_v2.pricing_members where user_id=auth.uid() and active and can_read) then raise exception 'Read permission required'; end if;
 return (select coalesce(jsonb_agg(jsonb_build_object('code',code,'name',name) order by name),'[]'::jsonb) from budget_v2.categories);
end $function$

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_pending_detail(p_comparison_no text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$ declare j jsonb; begin
 if not exists(select 1 from budget_v2.members where user_id=auth.uid() and active and finance_admin and system_admin) then raise exception 'Finance Manager permission required'; end if;
 select jsonb_build_object('id',c.id,'comparison_no',c.comparison_no,'project_id',c.project_id,'customer_id',c.customer_id,'department_id',c.department_id,'order_id',c.target_order_id,
 'items',(select coalesce(jsonb_agg(jsonb_build_object('item_id',i.id,'item_code',i.item_code,'description',i.description,'quantity',i.quantity,'unit',i.unit,
 'offers',(select coalesce(jsonb_agg(jsonb_build_object('offer_id',o.id,'supplier_index',cs.sort_order-1,'supplier_name',cs.supplier_name_snapshot,'net_unit_price_sar',o.net_unit_price_sar,'selected',a.offer_id=o.id) order by cs.sort_order),'[]'::jsonb)
 from budget_v2.pricing_comparison_suppliers cs left join budget_v2.pricing_offers o on o.item_id=i.id and o.comparison_id=i.comparison_id and o.comparison_supplier_id=cs.id
 left join budget_v2.pricing_awards a on a.offer_id=o.id where cs.comparison_id=i.comparison_id)
 ) order by i.line_no),'[]'::jsonb) from budget_v2.pricing_items i where i.comparison_id=c.id)
 ) into j from budget_v2.pricing_comparisons c where c.comparison_no=p_comparison_no and c.status='submitted';
 if j is null then raise exception 'Pending comparison not found'; end if; return j;
end $function$

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_report_details(p_comparison_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$ declare j jsonb;begin
 if not exists(select 1 from budget_v2.pricing_members where user_id=auth.uid() and active and can_read) then raise exception 'Read permission required';end if;
 select jsonb_build_object('project_id',c.project_id,'customer_id',c.customer_id,'department_id',c.department_id,'order_id',c.target_order_id,'budget_mapping_mode',c.budget_mapping_mode,
 'suppliers',(select coalesce(jsonb_agg(jsonb_build_object('id',cs.id,'name',cs.supplier_name_snapshot,'supply_terms',cs.supply_terms,'payment_terms',cs.payment_terms,'delivery_notes',cs.delivery_notes,'quote_attachment_path',cs.quote_attachment_path) order by cs.sort_order),'[]'::jsonb) from budget_v2.pricing_comparison_suppliers cs where cs.comparison_id=c.id))
 into j from budget_v2.pricing_comparisons c where c.id=p_comparison_id;
 if j is null then raise exception 'Comparison not found';end if;return j;
end $function$

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_save_comparison(p_payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$ declare v_user uuid:=auth.uid();v_existing bigint;begin
 v_existing:=nullif(p_payload->>'comparison_id','')::bigint;
 if v_existing is null then
  if not exists(select 1 from budget_v2.pricing_members where user_id=v_user and active and can_add) then raise exception 'Add permission required';end if;
 else
  if not exists(select 1 from budget_v2.pricing_members where user_id=v_user and active and can_edit) then raise exception 'Edit permission required';end if;
 end if;
 return budget_v2.pricing_write_comparison(p_payload,false);
end $function$

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_submit_comparison(p_payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$ declare v_user uuid:=auth.uid();begin
 if not exists(select 1 from budget_v2.pricing_members where user_id=v_user and active and can_review) then raise exception 'Review and submission permission required';end if;
 if jsonb_array_length(coalesce(p_payload->'suppliers','[]'::jsonb))<>4 then raise exception 'Exactly four suppliers are required to submit';end if;
 return budget_v2.pricing_write_comparison(p_payload,true);
end $function$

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
