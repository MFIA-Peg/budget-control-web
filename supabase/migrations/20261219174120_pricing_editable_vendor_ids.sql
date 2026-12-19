CREATE OR REPLACE FUNCTION public.budget_v2_pricing_get_editable_unscoped(p_comparison_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$declare j jsonb;begin
 if not exists(select 1 from budget_v2.pricing_members where user_id=auth.uid() and active and can_edit) then raise exception 'Edit permission required';end if;
 select jsonb_build_object('id',c.id,'title',c.title,'comparison_date',c.comparison_date,'notes',c.notes,'status',c.status,
 'suppliers',(select coalesce(jsonb_agg(jsonb_build_object('supplier_id',cs.supplier_id::text,'name',cs.supplier_name_snapshot,'payment_terms',cs.payment_terms,'supply_terms',cs.supply_terms,'delivery_notes',cs.delivery_notes,'quote_attachment_path',cs.quote_attachment_path) order by cs.sort_order),'[]'::jsonb) from budget_v2.pricing_comparison_suppliers cs where cs.comparison_id=c.id),
 'items',(select coalesce(jsonb_agg(jsonb_build_object('item_code',i.item_code,'description',i.description,'quantity',i.quantity,'unit',i.unit,
 'award_supplier_index',(select cs.sort_order-1 from budget_v2.pricing_awards a join budget_v2.pricing_offers o on o.id=a.offer_id join budget_v2.pricing_comparison_suppliers cs on cs.id=o.comparison_supplier_id where a.comparison_id=i.comparison_id and a.item_id=i.id),
 'offers',(select coalesce(jsonb_agg(jsonb_build_object('supplier_index',cs.sort_order-1,'gross_unit_price_sar',o.gross_unit_price_sar,'discount_percent',o.discount_percent,'alternative_key',o.alternative_key,'alternative_description',o.alternative_description,'price_note',o.price_note) order by (o.alternative_key is not null),case when o.alternative_key is null then cs.sort_order end,o.id,cs.sort_order),'[]'::jsonb) from budget_v2.pricing_offers o join budget_v2.pricing_comparison_suppliers cs on cs.id=o.comparison_supplier_id where o.comparison_id=i.comparison_id and o.item_id=i.id)
 ) order by i.line_no),'[]'::jsonb) from central_read.pricing_items() i where i.comparison_id=c.id))
 into j from central_read.pricing_comparisons() c where c.id=p_comparison_id and c.created_by=auth.uid() and c.status in('draft','returned');
 if j is null then raise exception 'Comparison not found or is not editable';end if;return j;
end$function$
;
