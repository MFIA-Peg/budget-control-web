CREATE OR REPLACE FUNCTION public.budget_v2_pricing_submit_saved(p_comparison_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$ declare u uuid:=auth.uid();n integer;begin
 if not exists(select 1 from budget_v2.pricing_members where user_id=u and active and can_review) then raise exception 'Review and submission permission required';end if;
 if not exists(select 1 from budget_v2.pricing_comparisons where id=p_comparison_id and created_by=u and status in('draft','returned')) then raise exception 'Only your draft or returned comparison can be submitted';end if;
 select count(*) into n from budget_v2.pricing_comparison_suppliers where comparison_id=p_comparison_id;
 if n<>4 then raise exception 'Exactly four suppliers are required';end if;
 if exists(select 1 from budget_v2.pricing_items i where i.comparison_id=p_comparison_id and not exists(select 1 from budget_v2.pricing_awards a join budget_v2.pricing_offers o on o.id=a.offer_id where a.comparison_id=i.comparison_id and a.item_id=i.id)) then raise exception 'Select a quoted supplier for every item before submission';end if;
 update budget_v2.pricing_comparisons set status='submitted',submitted_at=now(),updated_at=now() where id=p_comparison_id;
 insert into budget_v2.pricing_audit_log(actor,entity_type,entity_id,action,details) values(u,'comparison',p_comparison_id,'submitted_saved_comparison',jsonb_build_object('supplier_count',n));
 return jsonb_build_object('id',p_comparison_id,'status','submitted');
end $function$

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_get_context(p_comparison_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$ declare j jsonb;begin
 if not exists(select 1 from budget_v2.pricing_members where user_id=auth.uid() and active and can_read) then raise exception 'Read permission required';end if;
 select jsonb_build_object('project_id',c.project_id,'customer_id',c.customer_id,'department_id',c.department_id,'order_id',c.target_order_id,
 'category_code',(select i.category_code from budget_v2.pricing_items i where i.comparison_id=c.id limit 1),
 'budget_date',(select i.budget_date from budget_v2.pricing_items i where i.comparison_id=c.id limit 1),
 'suppliers',(select coalesce(jsonb_agg(jsonb_build_object('supply_terms',cs.supply_terms,'delivery_notes',cs.delivery_notes,'quote_attachment_path',cs.quote_attachment_path) order by cs.sort_order),'[]'::jsonb) from budget_v2.pricing_comparison_suppliers cs where cs.comparison_id=c.id))
 into j from budget_v2.pricing_comparisons c where c.id=p_comparison_id and (c.created_by=auth.uid() or exists(select 1 from budget_v2.members m where m.user_id=auth.uid() and m.active and m.finance_admin and m.system_admin));
 if j is null then raise exception 'Comparison not found';end if;return j;
end $function$
