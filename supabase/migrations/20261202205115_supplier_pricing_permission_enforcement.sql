CREATE OR REPLACE FUNCTION public.budget_v2_pricing_get_editable(p_comparison_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$declare j jsonb;begin
 if not exists(select 1 from budget_v2.pricing_members where user_id=auth.uid() and active and can_edit) then raise exception 'Edit permission required';end if;
 select jsonb_build_object('id',c.id,'title',c.title,'comparison_date',c.comparison_date,'notes',c.notes,'status',c.status,
 'suppliers',(select coalesce(jsonb_agg(jsonb_build_object('name',cs.supplier_name_snapshot,'payment_terms',cs.payment_terms,'supply_terms',cs.supply_terms,'delivery_notes',cs.delivery_notes,'quote_attachment_path',cs.quote_attachment_path) order by cs.sort_order),'[]'::jsonb) from budget_v2.pricing_comparison_suppliers cs where cs.comparison_id=c.id),
 'items',(select coalesce(jsonb_agg(jsonb_build_object('item_code',i.item_code,'description',i.description,'quantity',i.quantity,'unit',i.unit,
 'award_supplier_index',(select cs.sort_order-1 from budget_v2.pricing_awards a join budget_v2.pricing_offers o on o.id=a.offer_id join budget_v2.pricing_comparison_suppliers cs on cs.id=o.comparison_supplier_id where a.comparison_id=i.comparison_id and a.item_id=i.id),
 'offers',(select coalesce(jsonb_agg(jsonb_build_object('supplier_index',cs.sort_order-1,'gross_unit_price_sar',o.gross_unit_price_sar,'discount_percent',o.discount_percent) order by cs.sort_order),'[]'::jsonb) from budget_v2.pricing_offers o join budget_v2.pricing_comparison_suppliers cs on cs.id=o.comparison_supplier_id where o.comparison_id=i.comparison_id and o.item_id=i.id)
 ) order by i.line_no),'[]'::jsonb) from budget_v2.pricing_items i where i.comparison_id=c.id))
 into j from budget_v2.pricing_comparisons c where c.id=p_comparison_id and c.created_by=auth.uid() and c.status in('draft','returned');
 if j is null then raise exception 'Comparison not found or is not editable';end if;return j;
end$function$

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_my_comparisons()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$declare j jsonb;begin
 if not exists(select 1 from budget_v2.pricing_members where user_id=auth.uid() and active and can_read) then raise exception 'Read permission required';end if;
 select coalesce(jsonb_agg(jsonb_build_object('id',id,'comparison_no',comparison_no,'title',title,'comparison_date',comparison_date,'status',status,'return_reason',return_reason,'submitted_at',submitted_at,'approved_at',approved_at) order by created_at desc),'[]'::jsonb) into j from budget_v2.pricing_comparisons;return j;
end$function$

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_get_report(p_comparison_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$declare v jsonb;begin
 if not exists(select 1 from budget_v2.pricing_members where user_id=auth.uid() and active and can_read) then raise exception 'Read permission required';end if;
 select jsonb_build_object('id',c.id,'project_id',c.project_id,'comparison_no',c.comparison_no,'title',c.title,'comparison_date',c.comparison_date,'status',c.status,'notes',c.notes,'created_by_name',coalesce(m.display_name,u.email),'approved_at',c.approved_at,
 'suppliers',(select coalesce(jsonb_agg(jsonb_build_object('id',cs.id,'name',cs.supplier_name_snapshot,'payment_terms',cs.payment_terms) order by cs.sort_order),'[]'::jsonb) from budget_v2.pricing_comparison_suppliers cs where cs.comparison_id=c.id),
 'items',(select coalesce(jsonb_agg(jsonb_build_object('id',i.id,'line_no',i.line_no,'item_code',i.item_code,'description',i.description,'quantity',i.quantity,'unit',i.unit,'selected_supplier_id',(select o.comparison_supplier_id from budget_v2.pricing_awards a join budget_v2.pricing_offers o on o.id=a.offer_id where a.comparison_id=i.comparison_id and a.item_id=i.id),
 'offers',(select coalesce(jsonb_agg(jsonb_build_object('supplier_id',cs.id,'supplier_name',cs.supplier_name_snapshot,'gross_unit_price_sar',o.gross_unit_price_sar,'discount_percent',o.discount_percent,'net_unit_price_sar',o.net_unit_price_sar,'line_total_sar',case when o.id is null then null else round(o.net_unit_price_sar*i.quantity,2) end) order by cs.sort_order),'[]'::jsonb) from budget_v2.pricing_comparison_suppliers cs left join budget_v2.pricing_offers o on o.comparison_id=i.comparison_id and o.item_id=i.id and o.comparison_supplier_id=cs.id where cs.comparison_id=i.comparison_id)
 ) order by i.line_no),'[]'::jsonb) from budget_v2.pricing_items i where i.comparison_id=c.id))
 into v from budget_v2.pricing_comparisons c join auth.users u on u.id=c.created_by left join budget_v2.members m on m.user_id=c.created_by where c.id=p_comparison_id;
 if v is null then raise exception 'Comparison not found';end if;return v;
end$function$

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_delete_comparison(p_comparison_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$declare u uuid:=auth.uid();st text;begin
 if not exists(select 1 from budget_v2.pricing_members where user_id=u and active and can_delete) then raise exception 'Delete permission required';end if;
 select status into st from budget_v2.pricing_comparisons where id=p_comparison_id and created_by=u for update;
 if st not in('draft','returned') then raise exception 'Only your draft or returned comparisons can be deleted';end if;
 insert into budget_v2.pricing_audit_log(actor,entity_type,entity_id,action,details) values(u,'comparison',p_comparison_id,'deleted',jsonb_build_object('status',st));
 delete from budget_v2.pricing_comparisons where id=p_comparison_id;return jsonb_build_object('deleted',true,'id',p_comparison_id);
end$function$
