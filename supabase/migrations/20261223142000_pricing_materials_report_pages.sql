-- Bounded rows from the existing Materials by Client Purchase Request report.
-- Existing full report RPCs and their calculation/approval paths are unchanged.
begin;
create index if not exists pricing_materials_comparisons_order_date_idx
 on budget_v2.pricing_comparisons(target_order_id,comparison_date desc,id desc) where not coalesce(is_preliminary,false);
create index if not exists pricing_materials_comparisons_order_reference_idx
 on budget_v2.pricing_comparisons(target_order_id,comparison_no,id) where not coalesce(is_preliminary,false);
create index if not exists pricing_materials_items_comparison_line_idx
 on budget_v2.pricing_items(comparison_id,line_no,id);
create index if not exists pricing_materials_offers_line_idx
 on budget_v2.pricing_offers(comparison_id,item_id,net_unit_price_sar)
 where net_unit_price_sar>=0;
create index if not exists pricing_materials_award_line_idx on budget_v2.pricing_awards(comparison_id,item_id);
create index if not exists pricing_materials_route_line_idx on budget_v2.pricing_line_routes(comparison_id,item_id);

create function workspace_operations_impl.pricing_materials_scope(p_order_id bigint) returns bigint[]
language plpgsql stable set search_path='' as $fn$
declare allowed bigint[];
begin
 perform budget_v2.require_operations_identity();
 if auth.uid() is null or workspace_auth_private.first_login_blocks_session()
  or auth.jwt()->>'aal' is distinct from 'aal2'
  or not exists(select 1 from jsonb_array_elements(
   case when jsonb_typeof(auth.jwt()->'amr')='array' then auth.jwt()->'amr' else '[]'::jsonb end
  ) a where a->>'method' in ('totp','mfa/totp')) then
  raise exception 'Verified sign-in required' using errcode='42501';
 end if;
 if not exists(select 1 from budget_v2.members m join budget_v2.pricing_members p using(user_id)
  where m.user_id=auth.uid() and m.active and p.active and p.can_read) and not workspace_org_private.finance_solo_any() then
  raise exception 'Supplier Pricing read permission required' using errcode='42501';
 end if;
 select coalesce(array_agg(a.id),'{}'::bigint[]) into allowed
 from (select d.id from budget_v2.departments d where budget_v2.can_access_pricing_department(d.id,'read')
  union all select null::bigint where budget_v2.can_access_pricing_department(null,'read')) a;
 if not exists(select 1 from budget_v2.orders o left join budget_v2.projects p on p.id=o.project_id
  where o.id=p_order_id and (
   array_position(allowed,coalesce(o.primary_department_id,p.department_id)) is not null
   or exists(select 1 from budget_v2.order_departments od where od.order_id=o.id and array_position(allowed,od.department_id) is not null)
  )) then raise exception 'Customer purchase order not found or not permitted' using errcode='42501';end if;
 return allowed;
end $fn$;
revoke all on function workspace_operations_impl.pricing_materials_scope(bigint) from public,anon,authenticated;

-- Each visible comparison is checked using the exact same central_read.pricing_ok
-- predicate as both former central_read views; item visibility is identical to
-- its parent comparison. Search only permitted current report fields.
create function workspace_operations_impl.pricing_materials_rows(
 p_order_id bigint,p_allowed bigint[],p_approved boolean,p_search text,
 p_date date default null,p_comparison bigint default null,p_line integer default null,p_item bigint default null,
 p_limit integer default null
) returns table(comparison_date date,comparison_id bigint,line_no integer,item_id bigint,row_data jsonb,line_total numeric)
language sql stable set search_path='' as $fn$
 select c.comparison_date,c.id,i.line_no,i.id,
 jsonb_build_object(
   'comparison_id',c.id,'comparison_no',c.comparison_no,'title',c.title,'comparison_date',c.comparison_date,'status',c.status,'department',d.name,
   'issued_at',case when route.stage='completed' then route.updated_at when route.stage is null then rd.issued_at end,
   'item_stage',route.stage,'line_no',i.line_no,
   'item_code',case when picked.alternative_description is null then i.item_code end,
   'description',coalesce(picked.alternative_description,i.description),'alternative_description',picked.alternative_description,
   'original_item_code',i.item_code,'original_description',i.description,'quantity',i.quantity,'unit',i.unit,
   'net_unit_price_sar',picked.net_unit_price_sar,'supplier_names',picked.supplier_names,
   'line_total_sar',round(picked.net_unit_price_sar*i.quantity,2)),
 round(picked.net_unit_price_sar*i.quantity,2)
 from budget_v2.pricing_comparisons c
 left join budget_v2.departments d on d.id=c.department_id
 left join budget_v2.pricing_review_rounds rd on (rd.comparison_id,rd.submitted_at)=(c.id,c.submitted_at)
 join budget_v2.pricing_items i on i.comparison_id=c.id
 left join budget_v2.pricing_line_routes route on (route.comparison_id,route.item_id)=(c.id,i.id)
 cross join lateral(select coalesce(route.stage in ('issue','completed'),c.status='approved') approved) item_state
 join lateral (
   select o.net_unit_price_sar,o.alternative_description,array[s.supplier_name_snapshot] supplier_names
   from budget_v2.pricing_offers o
   join budget_v2.pricing_comparison_suppliers s on s.id=o.comparison_supplier_id and s.comparison_id=c.id
   where item_state.approved and o.comparison_id=c.id and o.item_id=i.id and o.net_unit_price_sar>=0
    and o.id=case when route.stage is not null then route.selected_offer_id else (
     select a.offer_id from budget_v2.pricing_awards a where a.comparison_id=c.id and a.item_id=i.id
    ) end
   union all
   (
    select o.net_unit_price_sar,o.alternative_description,
     array_agg(distinct s.supplier_name_snapshot order by s.supplier_name_snapshot) supplier_names
    from budget_v2.pricing_offers o
    join budget_v2.pricing_comparison_suppliers s on s.id=o.comparison_supplier_id and s.comparison_id=c.id
    where not item_state.approved and o.comparison_id=c.id and o.item_id=i.id and o.net_unit_price_sar>=0
    group by o.net_unit_price_sar,o.alternative_description
    order by (o.alternative_description is not null),o.net_unit_price_sar,o.alternative_description limit 1
   )
 ) picked on true
 where c.target_order_id=p_order_id and not coalesce(c.is_preliminary,false)
  and c.status in ('draft','submitted','pending_approval','returned','approved','line_workflow','rejected')
  and array_position(p_allowed,c.department_id) is not null and central_read.pricing_ok(c.id,false)
  and item_state.approved=p_approved
  and (c.status<>'rejected' or (route.stage='completed' and nullif(btrim(route.po_reference),'') is not null))
  and (route.stage in ('creator','project','purchasing','finance','issue','completed')
    or (route.stage is null and c.status<>'line_workflow'))
  and (route.stage is not null or c.status not in ('approved','pending_approval')
    or rd.purchasing_decisions is null or exists(select 1 from jsonb_array_elements(
      case when jsonb_typeof(rd.purchasing_decisions)='array' then rd.purchasing_decisions else '[]'::jsonb end
    ) decision where decision->>'item_id'=i.id::text and decision->>'decision'='accepted'))
  and (p_date is null or c.comparison_date<p_date or (
   c.comparison_date=p_date and (c.id<p_comparison or (c.id=p_comparison and (i.line_no,i.id)>(p_line,p_item)))))
  and (p_search='' or strpos(lower(concat_ws(' ',c.comparison_no,d.name,i.item_code,i.description,picked.alternative_description,
      array_to_string(picked.supplier_names,', '))),p_search)>0)
 order by c.comparison_date desc,c.id desc,i.line_no,i.id
 limit p_limit
$fn$;
revoke all on function workspace_operations_impl.pricing_materials_rows(bigint,bigint[],boolean,text,date,bigint,integer,bigint,integer) from public,anon,authenticated;

-- Preserve legacy issued-reference visibility, including the extra active
-- pricing_members read requirement (finance-only permission does not widen it).
create function workspace_operations_impl.pricing_materials_issued_rows(
 p_order_id bigint,p_allowed bigint[],p_search text,
 p_reference text default null,p_line integer default null,p_item bigint default null,
 p_limit integer default null
) returns table(comparison_no text,line_no integer,item_id bigint,row_data jsonb)
language sql stable set search_path='' as $fn$
 with visible as (
  select c.id,c.comparison_no,c.status,rd.issued_at,rd.po_reference
  from budget_v2.pricing_comparisons c
  left join budget_v2.pricing_review_rounds rd on (rd.comparison_id,rd.submitted_at)=(c.id,c.submitted_at)
  where c.target_order_id=p_order_id and not coalesce(c.is_preliminary,false)
   and c.status in ('line_workflow','approved','rejected')
   and array_position(p_allowed,c.department_id) is not null and central_read.pricing_ok(c.id,false)
   and (p_reference is null or c.comparison_no>=p_reference)
   and exists(select 1 from budget_v2.members m join budget_v2.pricing_members p using(user_id)
    where m.user_id=auth.uid() and m.active and p.active and p.can_read)
 ), issued as (
  select c.id as comparison_id,c.comparison_no,r.item_id,r.selected_offer_id as offer_id,r.po_reference
  from visible c join budget_v2.pricing_line_routes r on r.comparison_id=c.id
  where r.stage='completed' and nullif(btrim(r.po_reference),'') is not null
  union all
  select c.id,c.comparison_no,a.item_id,a.offer_id,c.po_reference
  from visible c join budget_v2.pricing_awards a on a.comparison_id=c.id
  where c.status='approved' and c.issued_at is not null and nullif(btrim(c.po_reference),'') is not null
   and not exists(select 1 from budget_v2.pricing_line_routes r where r.comparison_id=c.id and r.item_id=a.item_id)
 )
 select c.comparison_no,i.line_no,i.id,jsonb_build_object('comparison',c.comparison_no,'line',i.line_no,
  'item_code',case when o.alternative_description is null then i.item_code end,
  'description',coalesce(o.alternative_description,i.description),'alternative_description',o.alternative_description,
  'original_item_code',i.item_code,'original_description',i.description,'quantity',i.quantity,'unit',i.unit,
  'supplier',s.supplier_name_snapshot,'po_reference',c.po_reference)
 from issued c
 join budget_v2.pricing_items i on i.id=c.item_id and i.comparison_id=c.comparison_id
 join budget_v2.pricing_offers o on o.id=c.offer_id and o.comparison_id=c.comparison_id and o.item_id=c.item_id
 join budget_v2.pricing_comparison_suppliers s on s.id=o.comparison_supplier_id and s.comparison_id=c.comparison_id
 where (p_reference is null or (c.comparison_no,i.line_no,i.id)>(p_reference,p_line,p_item))
  and (p_search='' or strpos(lower(concat_ws(' ',c.comparison_no,i.item_code,i.description,o.alternative_description,
   s.supplier_name_snapshot,c.po_reference)),p_search)>0)
 order by c.comparison_no,i.line_no,i.id limit p_limit
$fn$;
revoke all on function workspace_operations_impl.pricing_materials_issued_rows(bigint,bigint[],text,text,integer,bigint,integer) from public,anon,authenticated;

create function public.budget_v2_pricing_materials_report_page(
 p_order_id bigint,p_kind text,p_search text default '',p_cursor jsonb default null,p_limit integer default 50
) returns jsonb
language plpgsql stable security definer set search_path='' as $fn$
declare allowed bigint[]; term text:=lower(btrim(coalesce(p_search,''))); result jsonb;
 before_date date; before_comparison bigint; before_line integer; before_item bigint; before_reference text;
begin
 if coalesce(p_order_id,0)<=0 or p_kind is null or p_kind not in ('pricing','approved','issued')
 or length(coalesce(p_search,''))>150 or p_limit is null or p_limit not between 1 and 100 then
  raise exception 'Invalid materials report filter' using errcode='22023';end if;
 allowed:=workspace_operations_impl.pricing_materials_scope(p_order_id);
 if p_cursor is not null then
  if jsonb_typeof(p_cursor)<>'object' or nullif(p_cursor->>'line','') is null or nullif(p_cursor->>'item','') is null then
   raise exception 'Invalid page cursor' using errcode='22023';end if;
  before_line:=(p_cursor->>'line')::integer;before_item:=(p_cursor->>'item')::bigint;
  if before_line<0 or before_item<=0 then raise exception 'Invalid page cursor' using errcode='22023';end if;
  if p_kind='issued' then
   before_reference:=nullif(p_cursor->>'reference','');
   if before_reference is null or length(before_reference)>300 then raise exception 'Invalid page cursor' using errcode='22023';end if;
  else
   before_date:=nullif(p_cursor->>'date','')::date;before_comparison:=nullif(p_cursor->>'comparison','')::bigint;
   if before_date is null or not isfinite(before_date) or coalesce(before_comparison,0)<=0 then raise exception 'Invalid page cursor' using errcode='22023';end if;
  end if;
 end if;
 if p_kind='issued' then
  with bounded as materialized(select * from workspace_operations_impl.pricing_materials_issued_rows(
   p_order_id,allowed,term,before_reference,before_line,before_item,p_limit+1)),
   shown as materialized(select * from bounded order by comparison_no,line_no,item_id limit p_limit)
  select jsonb_build_object('rows',coalesce((select jsonb_agg(row_data order by comparison_no,line_no,item_id) from shown),'[]'::jsonb),
   'next_cursor',case when (select count(*) from bounded)>p_limit then (select jsonb_build_object(
    'reference',comparison_no,'line',line_no,'item',item_id::text) from shown order by comparison_no desc,line_no desc,item_id desc limit 1) end) into result;
 else
  with bounded as materialized(select * from workspace_operations_impl.pricing_materials_rows(
   p_order_id,allowed,p_kind='approved',term,before_date,before_comparison,before_line,before_item,p_limit+1)),
   shown as materialized(select * from bounded order by comparison_date desc,comparison_id desc,line_no,item_id limit p_limit)
  select jsonb_build_object('rows',coalesce((select jsonb_agg(row_data order by comparison_date desc,comparison_id desc,line_no,item_id) from shown),'[]'::jsonb),
   'next_cursor',case when (select count(*) from bounded)>p_limit then (select jsonb_build_object(
    'date',comparison_date,'comparison',comparison_id::text,'line',line_no,'item',item_id::text)
    from shown order by comparison_date,comparison_id,line_no desc,item_id desc limit 1) end) into result;
 end if;
 return result;
end $fn$;
revoke all on function public.budget_v2_pricing_materials_report_page(bigint,text,text,jsonb,integer) from public,anon,authenticated;
grant execute on function public.budget_v2_pricing_materials_report_page(bigint,text,text,jsonb,integer) to authenticated;

-- The total of best quotes is only advisory; approved awards are separate and
-- neither represents cash paid. Count and sum the exact rounded legacy lines.
create function public.budget_v2_pricing_materials_report_totals(p_order_id bigint,p_search text default '') returns jsonb
language plpgsql stable security definer set search_path='' as $fn$
declare allowed bigint[]; term text:=lower(btrim(coalesce(p_search,''))); result jsonb;
begin
 if coalesce(p_order_id,0)<=0 or length(coalesce(p_search,''))>150 then raise exception 'Invalid materials report filter' using errcode='22023';end if;
 allowed:=workspace_operations_impl.pricing_materials_scope(p_order_id);
 select jsonb_build_object(
  'pricing',(select jsonb_build_object('count',count(*),'amount_sar',coalesce(sum(line_total),0)::text)
    from workspace_operations_impl.pricing_materials_rows(p_order_id,allowed,false,term)),
  'approved',(select jsonb_build_object('count',count(*),'amount_sar',coalesce(sum(line_total),0)::text)
    from workspace_operations_impl.pricing_materials_rows(p_order_id,allowed,true,term)),
  'issued_count',(select count(*) from workspace_operations_impl.pricing_materials_issued_rows(p_order_id,allowed,term)))
 into result;
 return result;
end $fn$;
revoke all on function public.budget_v2_pricing_materials_report_totals(bigint,text) from public,anon,authenticated;
grant execute on function public.budget_v2_pricing_materials_report_totals(bigint,text) to authenticated;
commit;
