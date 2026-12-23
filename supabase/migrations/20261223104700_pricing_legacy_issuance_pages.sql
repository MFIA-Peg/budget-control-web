-- Legacy issuance is a separate, narrower queue. Details stay in explicit authorized opens.
begin;
create function public.budget_v2_pricing_po_issuance_page(p_limit integer default 25,p_before_id bigint default null,p_search text default '')
returns jsonb language plpgsql stable security definer set search_path='' as $fn$
declare result jsonb;
begin
 perform budget_v2.require_operations_identity();
 if auth.uid() is null then raise exception 'Sign-in required' using errcode='42501';end if;
 if p_limit is null or p_limit not between 1 and 50 or coalesce(p_before_id,1)<=0 or length(coalesce(p_search,''))>150 then raise exception 'Invalid issuance page filter' using errcode='22023';end if;
 with bounded as materialized (
 select c.id,c.title,c.comparison_no,rd.final_at,rd.submitted_at
 from central_read.pricing_comparisons() c join budget_v2.pricing_review_rounds rd on (rd.comparison_id,rd.submitted_at)=(c.id,c.submitted_at)
 where c.status='approved' and rd.finance_outcome='approved' and rd.issued_at is null and rd.reviewer_id=auth.uid()
 and budget_v2.pricing_can_review_round(c.department_id,c.created_by,c.reviewer_ids)
 and (p_before_id is null or c.id<p_before_id)
 and (coalesce(p_search,'')='' or strpos(lower(c.comparison_no),lower(btrim(p_search)))>0 or strpos(lower(c.title),lower(btrim(p_search)))>0)
 order by c.id desc limit p_limit+1
 ),displayed as materialized(select * from bounded order by id desc limit p_limit)
 select jsonb_build_object('rows',coalesce((select jsonb_agg(to_jsonb(x)||jsonb_build_object('project_context',workspace_operations_impl.pricing_workspace_page_context(x.id)) order by id desc) from displayed x),'[]'::jsonb),
 'next_before_id',case when (select count(*) from bounded)>p_limit then (select min(id)::text from displayed) end) into result;
 return result;
end $fn$;
revoke all on function public.budget_v2_pricing_po_issuance_page(integer,bigint,text) from public,anon,authenticated;
grant execute on function public.budget_v2_pricing_po_issuance_page(integer,bigint,text) to authenticated;
create function public.budget_v2_pricing_po_issuance_detail(p_comparison_id bigint)
returns jsonb language plpgsql stable security definer set search_path='' as $fn$
declare result jsonb;
begin
 perform budget_v2.require_operations_identity();
 if auth.uid() is null then raise exception 'Sign-in required' using errcode='42501';end if;
 if p_comparison_id is null or p_comparison_id<=0 then raise exception 'Invalid comparison request' using errcode='22023';end if;
 select jsonb_build_object('id',c.id,'title',c.title,'comparison_no',c.comparison_no,'final_at',rd.final_at,'submitted_at',rd.submitted_at,'items',(select coalesce(jsonb_agg(jsonb_build_object('line_no',i.line_no,'item_code',i.item_code,'description',i.description,
    'supplier',s.supplier_name_snapshot,'quantity',i.quantity,'unit',i.unit,'unit_price',o.net_unit_price_sar,
    'line_total',round(o.net_unit_price_sar*i.quantity,2)) order by i.line_no),'[]'::jsonb)
   from budget_v2.pricing_awards a join central_read.pricing_items() i on (i.comparison_id,i.id)=(a.comparison_id,a.item_id)
   join budget_v2.pricing_offers o on o.id=a.offer_id join budget_v2.pricing_comparison_suppliers s on s.id=o.comparison_supplier_id
   where a.comparison_id=c.id and exists(select 1 from jsonb_array_elements(rd.purchasing_decisions) x
      where x->>'decision'='accepted' and (x->>'item_id')::bigint=i.id)))
 into result
 from central_read.pricing_comparisons() c join budget_v2.pricing_review_rounds rd on (rd.comparison_id,rd.submitted_at)=(c.id,c.submitted_at)
 where c.status='approved' and rd.finance_outcome='approved' and rd.issued_at is null and rd.reviewer_id=auth.uid()
 and budget_v2.pricing_can_review_round(c.department_id,c.created_by,c.reviewer_ids)
 and c.id=p_comparison_id;
 if result is null then raise exception 'This comparison is not available for your issuance queue' using errcode='42501';end if;
 return result;
end $fn$;
revoke all on function public.budget_v2_pricing_po_issuance_detail(bigint) from public,anon,authenticated;
grant execute on function public.budget_v2_pricing_po_issuance_detail(bigint) to authenticated;
commit;
