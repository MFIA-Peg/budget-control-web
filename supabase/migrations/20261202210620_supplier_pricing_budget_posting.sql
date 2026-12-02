alter table budget_v2.pricing_budget_links add column if not exists linked_cost_id bigint references budget_v2.costs(id);

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_finance_decide(p_comparison_id bigint, p_approve boolean, p_reason text DEFAULT NULL::text, p_mapping_mode text DEFAULT 'none'::text, p_awards jsonb DEFAULT '[]'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$declare u uuid:=auth.uid();creator uuid;st text;x jsonb;it bigint;si integer;ofid bigint;r record;v_revision integer;v_amount numeric;v_cost_id bigint;v_comparison_no text;begin if not exists(select 1 from budget_v2.members where user_id=u and active and finance_admin and system_admin) then raise exception 'Finance Manager and System Administrator approval permission required';end if;if not p_approve and length(btrim(coalesce(p_reason,'')))=0 then raise exception 'A return reason is required';end if;if p_mapping_mode not in('estimated','actual','none') then raise exception 'Select budget link';end if;select status,created_by,comparison_no into st,creator,v_comparison_no from budget_v2.pricing_comparisons where id=p_comparison_id for update;if st is distinct from 'submitted' then raise exception 'Only submitted comparisons can be decided';end if;if creator=u then raise exception 'A different Finance Manager must decide';end if;if p_approve then for x in select value from jsonb_array_elements(coalesce(p_awards,'[]'::jsonb)) loop it:=(x->>'item_id')::bigint;si:=(x->>'supplier_index')::integer;ofid:=null;select o.id into ofid from budget_v2.pricing_offers o join budget_v2.pricing_comparison_suppliers cs on cs.id=o.comparison_supplier_id where o.comparison_id=p_comparison_id and o.item_id=it and cs.sort_order=si+1;if ofid is null then raise exception 'Select an offered supplier for every item';end if;delete from budget_v2.pricing_awards where comparison_id=p_comparison_id and item_id=it;insert into budget_v2.pricing_awards(comparison_id,item_id,offer_id,selected_by,reason) values(p_comparison_id,it,ofid,u,nullif(x->>'reason',''));end loop;if exists(select 1 from budget_v2.pricing_items i where i.comparison_id=p_comparison_id and not exists(select 1 from budget_v2.pricing_awards a where a.comparison_id=i.comparison_id and a.item_id=i.id)) then raise exception 'Select an offered supplier for every item';end if;update budget_v2.pricing_comparisons set status='approved',approved_by=u,approved_at=now(),budget_mapping_mode=p_mapping_mode,budget_linked_at=case when p_mapping_mode='none' then null else now() end,updated_at=now() where id=p_comparison_id;delete from budget_v2.pricing_budget_links where comparison_id=p_comparison_id;
 if p_mapping_mode in('estimated','actual') then
  if not exists(select 1 from budget_v2.pricing_comparisons c where c.id=p_comparison_id and c.project_id is not null and c.target_order_id is not null and coalesce(c.department_id,(select p.department_id from budget_v2.projects p where p.id=c.project_id)) is not null) then
   raise exception 'Choose a project, department and customer purchase order before linking to Budget Control';
  end if;
  if exists(select 1 from budget_v2.pricing_comparisons c join budget_v2.pricing_items i on i.comparison_id=c.id
   where c.id=p_comparison_id and not exists(select 1 from budget_v2.order_departments od where od.order_id=c.target_order_id and od.project_id=c.project_id and od.department_id=coalesce(i.target_department_id,c.department_id,(select p.department_id from budget_v2.projects p where p.id=c.project_id)))) then
   raise exception 'The selected purchase order, project and department are not linked in Budget Control';
  end if;
  insert into budget_v2.pricing_budget_links(comparison_id,item_id,project_id,customer_id,department_id,order_id,link_type,supplier_name,quantity,unit_price_sar,line_total_sar,category_code,budget_date,approved_by)
   select c.id,i.id,c.project_id,c.customer_id,coalesce(i.target_department_id,c.department_id,(select p.department_id from budget_v2.projects p where p.id=c.project_id)),c.target_order_id,p_mapping_mode,cs.supplier_name_snapshot,i.quantity,o.net_unit_price_sar,round(o.net_unit_price_sar*i.quantity,2),coalesce(i.category_code,'MAT'),coalesce(i.budget_date,c.comparison_date),u
   from budget_v2.pricing_comparisons c join budget_v2.pricing_items i on i.comparison_id=c.id join budget_v2.pricing_awards a on a.comparison_id=c.id and a.item_id=i.id join budget_v2.pricing_offers o on o.id=a.offer_id join budget_v2.pricing_comparison_suppliers cs on cs.id=o.comparison_supplier_id where c.id=p_comparison_id;
  if p_mapping_mode='actual' then
   for r in select l.id link_id,l.project_id,l.order_id,l.department_id,l.category_code,l.budget_date,l.item_id,l.quantity,l.unit_price_sar,l.line_total_sar,l.supplier_name,i.item_code,i.description
    from budget_v2.pricing_budget_links l join budget_v2.pricing_items i on i.id=l.item_id where l.comparison_id=p_comparison_id order by i.line_no loop
    insert into budget_v2.costs(project_id,order_id,department_id,category_code,transaction_date,subcategory,transaction_type,reference,description,amount)
    values(r.project_id,r.order_id,r.department_id,r.category_code,r.budget_date,coalesce(r.item_code,'Supplier Pricing Item'),'Supplier Pricing Award',v_comparison_no,
      r.description||' | Supplier: '||r.supplier_name,r.line_total_sar) returning id into v_cost_id;
    update budget_v2.pricing_budget_links set linked_cost_id=v_cost_id where id=r.link_id;
   end loop;
  else
   for r in select l.project_id,l.order_id,l.department_id,l.category_code,l.budget_date,sum(l.line_total_sar) line_total
    from budget_v2.pricing_budget_links l where l.comparison_id=p_comparison_id
    group by l.project_id,l.order_id,l.department_id,l.category_code,l.budget_date loop
    select coalesce(max(revision)+1,0) into v_revision from budget_v2.budget_versions where project_id=r.project_id and approved_at is not null;
    select coalesce((select change_amount from budget_v2.budget_changes where project_id=r.project_id and revision=v_revision and order_id=r.order_id and department_id=r.department_id and category_code=r.category_code and budget_date=r.budget_date),0) into v_amount;
    perform public.budget_v2_save_budget_line(r.project_id,v_revision,r.order_id,r.department_id,r.category_code,r.budget_date,v_amount+r.line_total);
   end loop;
  end if;
 end if;else update budget_v2.pricing_comparisons set status='returned',returned_by=u,returned_at=now(),return_reason=btrim(p_reason),updated_at=now() where id=p_comparison_id;end if;insert into budget_v2.pricing_audit_log(actor,entity_type,entity_id,action,details) values(u,'comparison',p_comparison_id,case when p_approve then 'approved' else 'returned' end,jsonb_build_object('reason',nullif(btrim(coalesce(p_reason,'')),''),'budget_mapping_mode',case when p_approve then p_mapping_mode end));return jsonb_build_object('id',p_comparison_id,'status',case when p_approve then 'approved' else 'returned' end);end$function$
