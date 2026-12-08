-- An optional additional supplier quote discount, separate from per-item discounts.
alter table budget_v2.pricing_comparison_suppliers
 add column quote_discount_sar numeric(15,2) not null default 0 check (quote_discount_sar>=0),
 add column quote_discount_mode text not null default 'full_quote_only'
  check (quote_discount_mode in ('proportional','full_quote_only'));
alter table budget_v2.pricing_offers add column quote_basis_qty numeric(15,3);

create table budget_v2.pricing_quote_discount_issuance (
 offer_id bigint primary key references budget_v2.pricing_offers(id) on delete cascade,
 po_reference text not null,
 discount_sar numeric not null check(discount_sar>=0),
 net_total_sar numeric not null check(net_total_sar>=0),
 full_quote boolean not null default false,
 recorded_at timestamptz not null default now()
);
alter table budget_v2.pricing_quote_discount_issuance enable row level security;
revoke all on budget_v2.pricing_quote_discount_issuance from public,anon,authenticated;

-- Exact halala allocation using largest remainders, with a stable line/id tiebreak.
-- Quantity decreases take only the applicable part of the originally allocated share.
-- Alternatives are separate quotes, never double-counted in a package discount.
create function budget_v2.pricing_quote_values(p_comparison_id bigint)
returns table(offer_id bigint,supplier_id bigint,item_id bigint,base_total numeric,quote_discount numeric,
              issued_discount numeric,issued_total numeric,full_ready boolean,mode text,has_quote_discount boolean)
language sql stable set search_path='' as $allocation$
 with amounts as (
  select o.id,o.item_id,o.comparison_supplier_id,o.alternative_key,o.alternative_description,
    i.line_no,i.quantity,o.quote_basis_qty,r.recipient_id::text as issuer,cs.quote_discount_mode,cs.quote_discount_sar*100 as requested,
    round(o.net_unit_price_sar*i.quantity,2) as current_total,
    case when o.alternative_key is null and o.alternative_description is null then
      round(o.net_unit_price_sar*coalesce(o.quote_basis_qty,i.quantity),2)*100 else 0 end as basis_cents,
    snap.discount_sar as snap_discount,snap.net_total_sar as snap_total,
    (r.stage='issue' and r.selected_offer_id=o.id and i.quantity=coalesce(o.quote_basis_qty,i.quantity)) as this_ready
  from budget_v2.pricing_offers o
  join budget_v2.pricing_items i on i.comparison_id=o.comparison_id and i.id=o.item_id
  join budget_v2.pricing_comparison_suppliers cs on cs.comparison_id=o.comparison_id and cs.id=o.comparison_supplier_id
  left join budget_v2.pricing_line_routes r on r.comparison_id=o.comparison_id and r.item_id=o.item_id
  left join budget_v2.pricing_quote_discount_issuance snap on snap.offer_id=o.id
  where o.comparison_id=p_comparison_id
 ), grouped as (
  select *,sum(a.basis_cents) over vendor as basis_total,
   bool_and(coalesce(a.this_ready,false)) filter(where a.alternative_key is null and a.alternative_description is null) over vendor as all_ready,
   bool_or(a.snap_total is not null) filter(where a.alternative_key is null and a.alternative_description is null) over vendor as any_issued,
   min(a.issuer) filter(where a.alternative_key is null and a.alternative_description is null) over vendor as min_issuer,
   max(a.issuer) filter(where a.alternative_key is null and a.alternative_description is null) over vendor as max_issuer
  from amounts a window vendor as (partition by a.comparison_supplier_id)
 ), distribution as (
  select *,least(g.requested,g.basis_total) as target,
   case when g.basis_total>0 then floor(g.basis_cents*least(g.requested,g.basis_total)/g.basis_total) else 0 end as initial,
   case when g.basis_total>0 then mod(g.basis_cents*least(g.requested,g.basis_total),g.basis_total) else 0 end as remainder
  from grouped g
 ), rounded as (
  select *,
    d.initial+case when row_number() over(partition by d.comparison_supplier_id order by d.remainder desc,d.line_no,d.id)
     <=d.target-sum(d.initial) over(partition by d.comparison_supplier_id) then 1 else 0 end as allocated_cents
  from distribution d
 ), current_values as (
  select *,least(r.current_total,round(r.allocated_cents/100*least(1,r.quantity/coalesce(nullif(r.quote_basis_qty,0),r.quantity)),2)) as applied,
   r.quote_discount_mode='full_quote_only' and r.requested>0 and r.target=r.requested and coalesce(r.all_ready,false) and not r.any_issued and r.min_issuer=r.max_issuer
    and r.alternative_key is null and r.alternative_description is null as can_apply_full
  from rounded r
 )
 select v.id,v.comparison_supplier_id,v.item_id,v.current_total,v.applied,
   coalesce(v.snap_discount,case when v.quote_discount_mode='proportional' or v.can_apply_full then v.applied else 0 end),
   coalesce(v.snap_total,v.current_total-case when v.quote_discount_mode='proportional' or v.can_apply_full then v.applied else 0 end),
   v.can_apply_full,v.quote_discount_mode,v.requested>0
 from current_values v
$allocation$;
revoke all on function budget_v2.pricing_quote_values(bigint) from public,anon,authenticated;

-- Snapshot the actual applied amount as an order is recorded. A currently
-- eligible full-quote discount is recorded as one atomic order, never linewise.
create function budget_v2.pricing_snapshot_quote_discount() returns trigger
language plpgsql set search_path='' as $snapshot$
declare v record;
begin
 if new.stage<>'completed' or old.stage='completed' then return new; end if;
 select * into v from budget_v2.pricing_quote_values(new.comparison_id) q where q.offer_id=new.selected_offer_id;
 if not found or not v.has_quote_discount then return new; end if;
 if exists(select 1 from budget_v2.pricing_quote_discount_issuance d where d.offer_id=new.selected_offer_id and d.full_quote and d.po_reference=new.po_reference) then
  return new;
 end if;
 if v.full_ready then raise exception 'Record this complete supplier offer as one order to apply its full-quote discount'; end if;
 insert into budget_v2.pricing_quote_discount_issuance(offer_id,po_reference,discount_sar,net_total_sar)
 values(new.selected_offer_id,new.po_reference,v.issued_discount,v.issued_total);
 return new;
end
$snapshot$;
revoke all on function budget_v2.pricing_snapshot_quote_discount() from public,anon,authenticated;
create trigger pricing_snapshot_quote_discount before update of stage on budget_v2.pricing_line_routes
 for each row execute function budget_v2.pricing_snapshot_quote_discount();

create function public.budget_v2_pricing_issue_full_discount_group(p_item_id bigint,p_po_reference text,p_comment text)
returns integer language plpgsql security definer set search_path='' as $issue_group$
declare c budget_v2.pricing_comparisons%rowtype; r budget_v2.pricing_line_routes%rowtype; v record; row_to_issue record;
 reference text:=nullif(btrim(p_po_reference),''); processed integer:=0;
begin
 if auth.uid() is null or reference is null or length(reference)>100 or nullif(btrim(p_comment),'') is null then
  raise exception 'Enter the order reference and an issuance comment'; end if;
 select c0.* into c from budget_v2.pricing_comparisons c0 join budget_v2.pricing_line_routes r0 on r0.comparison_id=c0.id where r0.item_id=p_item_id for update of c0;
 select * into r from budget_v2.pricing_line_routes r0 where r0.item_id=p_item_id for update;
 if c.status is distinct from 'line_workflow' or r.stage is distinct from 'issue'
    or not coalesce(budget_v2.pricing_line_can_act(auth.uid(),r.item_id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor),false)
 then raise exception 'Only the assigned issuer can record this supplier order' using errcode='42501'; end if;
 select * into v from budget_v2.pricing_quote_values(c.id) q where q.offer_id=r.selected_offer_id;
 if not found or not v.full_ready then raise exception 'This full-quote discount is not eligible; refresh the issuance queue'; end if;
 if exists (
  select 1 from budget_v2.pricing_quote_values(c.id) q
  join budget_v2.pricing_offers o on o.id=q.offer_id
  join budget_v2.pricing_line_routes a on a.item_id=q.item_id and a.comparison_id=c.id
  where q.supplier_id=v.supplier_id and o.alternative_key is null and o.alternative_description is null
   and (a.stage<>'issue' or a.selected_offer_id is distinct from q.offer_id
    or not coalesce(budget_v2.pricing_line_can_act(auth.uid(),a.item_id,a.stage,c.project_id,c.department_id,c.created_by,a.finance_actor),false))
 ) then raise exception 'All full-quote items must be assigned to this issuer' using errcode='42501'; end if;
 insert into budget_v2.pricing_quote_discount_issuance(offer_id,po_reference,discount_sar,net_total_sar,full_quote)
 select q.offer_id,reference,q.issued_discount,q.issued_total,true
 from budget_v2.pricing_quote_values(c.id) q join budget_v2.pricing_offers o on o.id=q.offer_id
 where q.supplier_id=v.supplier_id and o.alternative_key is null and o.alternative_description is null;
 for row_to_issue in
  select a.item_id,a.position_version from budget_v2.pricing_line_routes a join budget_v2.pricing_offers o on o.id=a.selected_offer_id
  where a.comparison_id=c.id and a.stage='issue' and o.comparison_supplier_id=v.supplier_id
   and o.alternative_key is null and o.alternative_description is null order by a.item_id
 loop
  perform public.budget_v2_pricing_line_advance_for_review(row_to_issue.item_id,row_to_issue.position_version,'issue',p_comment,null,null,null,reference);
  processed:=processed+1;
 end loop;
 if processed=0 then raise exception 'No supplier lines were issued'; end if;
 return processed;
end
$issue_group$;
revoke all on function public.budget_v2_pricing_issue_full_discount_group(bigint,text,text) from public,anon;
grant execute on function public.budget_v2_pricing_issue_full_discount_group(bigint,text,text) to authenticated;

CREATE OR REPLACE FUNCTION budget_v2.pricing_write_comparison(p_payload jsonb, p_submit boolean)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
 v_user uuid := auth.uid(); v_role text; v_id bigint; v_no text; v_date date; v_requested_id bigint; v_old_status text; v_creator uuid;
 v_supplier jsonb; v_item jsonb; v_offer jsonb; v_sid bigint; v_csid bigint;
 v_item_id bigint; v_offer_id bigint; v_item_no integer; v_supplier_no integer;
 v_award_no integer; v_offer_count integer; v_supplier_count integer;
 v_alternative text; v_price_note text; v_alternative_key uuid;
 v_variant_schema text:=p_payload->>'offer_variant_schema';
begin
 if v_user is null then raise exception 'Authentication required'; end if;
 if v_variant_schema is not null and v_variant_schema not in ('1','2') then
   raise exception 'Reload the comparison editor; unsupported offer variant schema';
 end if;
 select role into v_role from budget_v2.pricing_members where user_id=v_user and active;
 if v_role is null then raise exception 'No active Supplier Pricing permission'; end if;
 if length(btrim(coalesce(p_payload->>'title','')))=0 then raise exception 'Comparison title is required'; end if;
 if jsonb_typeof(p_payload->'items') is distinct from 'array' or jsonb_array_length(p_payload->'items')=0 then raise exception 'At least one item is required'; end if;
 if jsonb_typeof(p_payload->'suppliers') is distinct from 'array' or jsonb_array_length(p_payload->'suppliers')=0 then raise exception 'At least one supplier is required'; end if;
 perform budget_v2.pricing_reconcile_shared_masters(p_payload);
 v_supplier_count := jsonb_array_length(p_payload->'suppliers');
 if exists(select lower(btrim(value->>'name')) from jsonb_array_elements(p_payload->'suppliers') group by 1 having count(*)>1) then raise exception 'Supplier names must be unique within a comparison'; end if;
 v_date := coalesce(nullif(p_payload->>'date','')::date,current_date);
 v_requested_id := nullif(p_payload->>'comparison_id','')::bigint;
 if v_requested_id is null then
  v_no := 'PR-'||to_char(v_date,'YYYYMMDD')||'-'||upper(substr(gen_random_uuid()::text,1,8));
  insert into budget_v2.pricing_comparisons(comparison_no,title,comparison_date,notes,status,created_by,submitted_at)
  values(v_no,left(btrim(p_payload->>'title'),300),v_date,nullif(p_payload->>'notes',''),case when p_submit then 'submitted' else 'draft' end,v_user,case when p_submit then now() else null end) returning id into v_id;
 else
  select status,created_by,comparison_no into v_old_status,v_creator,v_no
  from budget_v2.pricing_comparisons where id=v_requested_id for update;
  if v_creator is distinct from v_user or v_old_status not in ('draft','returned') then
   raise exception 'Only your own draft or returned comparison can be edited';
  end if;
  if v_variant_schema is distinct from '2' and exists (
    select 1 from budget_v2.pricing_offers o where o.comparison_id=v_requested_id and
    (o.alternative_key is not null or (v_variant_schema is distinct from '1' and o.price_note is not null))
  ) then raise exception 'Reload the updated comparison editor before changing alternatives or price notes';end if;
  v_id := v_requested_id;
  update budget_v2.pricing_comparisons set title=left(btrim(p_payload->>'title'),300),comparison_date=v_date,
   notes=nullif(p_payload->>'notes',''),status=case when p_submit then 'submitted' else 'draft' end,
   submitted_at=case when p_submit then now() else null end,returned_by=null,returned_at=null,return_reason=null,
   updated_at=now() where id=v_id;
  if exists(select 1
    from budget_v2.pricing_comparison_suppliers cs
    join jsonb_array_elements(p_payload->'suppliers') proposed(supplier)
      on lower(btrim(proposed.supplier->>'name'))=lower(btrim(cs.supplier_name_snapshot))
    where cs.comparison_id=v_id and cs.quote_discount_sar>0
     and not (proposed.supplier ? 'quote_discount_sar' and proposed.supplier ? 'quote_discount_mode')) then
    raise exception 'Reload this comparison before changing suppliers with a saved quote discount';
  end if;
  delete from budget_v2.pricing_awards where comparison_id=v_id;
  delete from budget_v2.pricing_offers where comparison_id=v_id;
  delete from budget_v2.pricing_items where comparison_id=v_id;
  delete from budget_v2.pricing_comparison_suppliers where comparison_id=v_id;
 end if;
 for v_supplier,v_supplier_no in select value,(ordinality-1)::integer from jsonb_array_elements(p_payload->'suppliers') with ordinality loop
  if length(btrim(coalesce(v_supplier->>'name','')))=0 then raise exception 'Supplier name is required'; end if;
  select id into strict v_sid from budget_v2.pricing_suppliers
   where is_active and lower(btrim(name))=lower(btrim(v_supplier->>'name'));
  if v_supplier->>'quote_discount_sar' is not null and
   ((v_supplier->>'quote_discount_sar') !~ '^[0-9]{1,13}([.][0-9]{1,2})?$'
    or ((v_supplier->>'quote_discount_sar')::numeric>0 and coalesce(v_supplier->>'quote_discount_mode','') not in ('proportional','full_quote_only'))) then
   raise exception 'Enter a valid SAR quote discount and its supplier condition';
  end if;
  insert into budget_v2.pricing_comparison_suppliers(comparison_id,supplier_id,sort_order,supplier_name_snapshot,payment_terms,quote_discount_sar,quote_discount_mode)
  values(v_id,v_sid,v_supplier_no+1,btrim(v_supplier->>'name'),nullif(btrim(v_supplier->>'payment_terms'),''),
    coalesce((v_supplier->>'quote_discount_sar')::numeric,0),coalesce(nullif(v_supplier->>'quote_discount_mode',''),'full_quote_only')) returning id into v_csid;
 end loop;
 for v_item,v_item_no in select value,ordinality::integer from jsonb_array_elements(p_payload->'items') with ordinality loop
  if length(btrim(coalesce(v_item->>'description','')))=0 or coalesce((v_item->>'quantity')::numeric,0)<=0 or length(btrim(coalesce(v_item->>'unit','')))=0 then
   raise exception 'Every item needs a description, positive quantity, and unit';
  end if;
  insert into budget_v2.pricing_items(comparison_id,line_no,item_code,description,model_year,quantity,unit)
  values(v_id,v_item_no,nullif(btrim(v_item->>'item_code'),''),btrim(v_item->>'description'),nullif(v_item->>'model_year','')::integer,(v_item->>'quantity')::numeric,btrim(v_item->>'unit')) returning id into v_item_id;
  v_award_no := nullif(v_item->>'award_supplier_index','')::integer; v_offer_count := 0;
  for v_offer in select value from jsonb_array_elements(coalesce(v_item->'offers','[]'::jsonb)) loop
   select (ordinality-1)::integer into v_supplier_no from jsonb_array_elements(p_payload->'suppliers') with ordinality
    where lower(btrim(value->>'name'))=lower(btrim(v_offer->>'supplier_name'));
   if v_supplier_no is null then raise exception 'Offer supplier does not match a participant'; end if;
   select cs.id,s.id into v_csid,v_sid from budget_v2.pricing_comparison_suppliers cs
    join budget_v2.pricing_suppliers s on s.id=cs.supplier_id
    where cs.comparison_id=v_id and lower(btrim(s.name))=lower(btrim(v_offer->>'supplier_name'));
   if coalesce(jsonb_typeof(v_offer->'alternative_description'),'null') not in ('null','string')
      or coalesce(jsonb_typeof(v_offer->'price_note'),'null') not in ('null','string') then
     raise exception 'Alternative specifications and price notes must be text';end if;
   v_alternative:=nullif(btrim(v_offer->>'alternative_description'),'');
   v_price_note:=nullif(btrim(v_offer->>'price_note'),'');
   if v_offer ? 'alternative_description' and v_offer->'alternative_description'<>'null'::jsonb and v_alternative is null
     then raise exception 'Enter the alternative specifications';end if;
   if char_length(v_alternative)>400 or char_length(v_price_note)>600 then
     raise exception 'Maximum 400 characters for alternative specifications and 600 for a price note';end if;
   v_alternative_key:=null;
   if v_alternative is null then
     if v_offer->>'alternative_key' is not null then
       raise exception 'An original offer cannot have an alternative row key';end if;
   else
     if p_submit then
       raise exception 'Save this comparison as a draft and send it through the item-by-item workflow';end if;
     if v_variant_schema='2' then
       if coalesce(jsonb_typeof(v_offer->'alternative_key'),'null')<>'string' or
          coalesce(v_offer->>'alternative_key','') !~* '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$' then
         raise exception 'Each alternative offer needs a valid alternative row key';end if;
       v_alternative_key:=(v_offer->>'alternative_key')::uuid;
       if exists(select 1 from budget_v2.pricing_offers o where o.comparison_id=v_id and o.item_id=v_item_id
         and o.alternative_key=v_alternative_key and o.alternative_description is distinct from v_alternative) then
         raise exception 'Quotes on the same alternative row must use the same specifications';end if;
     elsif v_variant_schema='1' and v_offer->>'alternative_key' is null then
       if exists(select 1 from budget_v2.pricing_offers o where o.comparison_id=v_id and o.item_id=v_item_id
         and o.comparison_supplier_id=v_csid and o.alternative_key is not null) then
         raise exception 'Reload the editor to add multiple alternatives for one supplier';end if;
       v_alternative_key:=gen_random_uuid();
     else
       raise exception 'Reload the updated comparison editor before saving an alternative offer';
     end if;
   end if;
   if exists(select 1 from budget_v2.pricing_offers o where o.comparison_id=v_id and o.item_id=v_item_id
      and o.comparison_supplier_id=v_csid and o.alternative_key is not distinct from v_alternative_key)
     then raise exception 'A supplier can quote each item or alternative row only once';end if;
   insert into budget_v2.pricing_offers(comparison_id,item_id,comparison_supplier_id,gross_unit_price_sar,discount_percent,created_by,alternative_description,price_note,alternative_key,quote_basis_qty)
   values(v_id,v_item_id,v_csid,(v_offer->>'gross_unit_price_sar')::numeric,coalesce(nullif(v_offer->>'discount_percent','')::numeric,0),v_user,v_alternative,v_price_note,v_alternative_key,(v_item->>'quantity')::numeric)
   returning id into v_offer_id;
   v_offer_count := v_offer_count+1;
   if v_award_no=v_supplier_no and v_alternative is null then
    insert into budget_v2.pricing_awards(comparison_id,item_id,offer_id,selected_by) values(v_id,v_item_id,v_offer_id,v_user);
   end if;
  end loop;
  if p_submit and (v_offer_count=0 or v_award_no is null or not exists(select 1 from budget_v2.pricing_awards a where a.comparison_id=v_id and a.item_id=v_item_id)) then
   raise exception 'Every item needs offers and a selected winning supplier before submission';
  end if;
 end loop;
 if exists(
  select 1 from budget_v2.pricing_comparison_suppliers cs where cs.comparison_id=v_id
    and cs.quote_discount_sar>coalesce((select sum(round(o.net_unit_price_sar*i.quantity,2))
     from budget_v2.pricing_offers o join budget_v2.pricing_items i on i.id=o.item_id
     where o.comparison_supplier_id=cs.id and o.alternative_key is null and o.alternative_description is null),0)
 ) then raise exception 'Quote discount exceeds the supplier subtotal of original items';end if;
 insert into budget_v2.pricing_audit_log(actor,entity_type,entity_id,action,details)
 values(v_user,'comparison',v_id,case when p_submit then 'submitted' else 'created' end,
  jsonb_build_object('comparison_no',v_no,'item_count',v_item_no,'supplier_count',v_supplier_count));
 return jsonb_build_object('id',v_id,'comparison_no',v_no,'status',case when p_submit then 'submitted' else 'draft' end);
end;
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_report_details(p_comparison_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$ declare v_department bigint; v_json jsonb; begin
 select department_id into v_department from budget_v2.pricing_comparisons where id=p_comparison_id;
 if not budget_v2.can_access_pricing_department(v_department,'read') then raise exception 'Comparison not found or department access is not permitted'; end if;
 v_json:=public.budget_v2_pricing_report_details_unscoped(p_comparison_id);
 return jsonb_set(v_json,'{suppliers}',coalesce((
  select jsonb_agg(s.record||jsonb_build_object('quote_discount_sar',cs.quote_discount_sar,'quote_discount_mode',cs.quote_discount_mode) order by s.ordinality)
  from jsonb_array_elements(v_json->'suppliers') with ordinality s(record,ordinality)
  left join budget_v2.pricing_comparison_suppliers cs on cs.comparison_id=p_comparison_id and cs.id=(s.record->>'id')::bigint
 ),'[]'::jsonb));
end $function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_get_report_unscoped(p_comparison_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$declare v jsonb;begin
 if not exists(select 1 from budget_v2.pricing_members where user_id=auth.uid() and active and can_read) then raise exception 'Read permission required';end if;
 with quote_values as materialized (select * from budget_v2.pricing_quote_values(p_comparison_id))
 select jsonb_build_object('id',c.id,'project_id',c.project_id,'comparison_no',c.comparison_no,'title',c.title,'comparison_date',c.comparison_date,'status',c.status,'notes',c.notes,'created_by_name',coalesce(m.display_name,u.email),'approved_at',c.approved_at,
 'suppliers',(select coalesce(jsonb_agg(jsonb_build_object('id',cs.id,'name',cs.supplier_name_snapshot,'payment_terms',cs.payment_terms,'quote_discount_sar',cs.quote_discount_sar,'quote_discount_mode',cs.quote_discount_mode) order by cs.sort_order),'[]'::jsonb) from budget_v2.pricing_comparison_suppliers cs where cs.comparison_id=c.id),
 'items',(select coalesce(jsonb_agg(jsonb_build_object('id',i.id,'line_no',i.line_no,'item_code',i.item_code,'description',i.description,'quantity',i.quantity,'unit',i.unit,'selected_offer_id',(select a.offer_id from budget_v2.pricing_awards a where a.comparison_id=i.comparison_id and a.item_id=i.id),'selected_supplier_id',(select o.comparison_supplier_id from budget_v2.pricing_awards a join budget_v2.pricing_offers o on o.id=a.offer_id where a.comparison_id=i.comparison_id and a.item_id=i.id),
 'offers',(select coalesce(jsonb_agg(jsonb_build_object('id',o.id,'alternative_key',o.alternative_key,'alternative_description',o.alternative_description,'price_note',o.price_note,'supplier_id',cs.id,'supplier_name',cs.supplier_name_snapshot,'gross_unit_price_sar',o.gross_unit_price_sar,'discount_percent',o.discount_percent,'net_unit_price_sar',case when qv.quote_discount>0 then round((qv.base_total-qv.quote_discount)/i.quantity,6) else o.net_unit_price_sar end,
 'unit_price_before_quote_discount',o.net_unit_price_sar,'line_total_before_quote_discount',qv.base_total,
 'quote_discount_allocated_sar',qv.quote_discount,'quote_discount_mode',qv.mode,
 'line_total_sar',qv.base_total-qv.quote_discount) order by (o.alternative_key is not null),case when o.alternative_key is null then cs.sort_order end,o.id,cs.sort_order),'[]'::jsonb) from budget_v2.pricing_comparison_suppliers cs left join budget_v2.pricing_offers o on o.comparison_id=i.comparison_id and o.item_id=i.id and o.comparison_supplier_id=cs.id left join quote_values qv on qv.offer_id=o.id where cs.comparison_id=i.comparison_id)
 ) order by i.line_no),'[]'::jsonb) from budget_v2.pricing_items i where i.comparison_id=c.id))
 into v from budget_v2.pricing_comparisons c join auth.users u on u.id=c.created_by left join budget_v2.members m on m.user_id=c.created_by where c.id=p_comparison_id;
 if v is null then raise exception 'Comparison not found';end if;return v;
end$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_project_manager_report(p_comparison_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare report jsonb;
begin
  with target as (
    select c.id,c.comparison_no,c.comparison_date
    from budget_v2.pricing_comparisons c
    where c.id=p_comparison_id and (
      (c.status in ('submitted','pending_approval') and budget_v2.pricing_project_manager_eligible(auth.uid())
       and budget_v2.project_manager_assigned_order(auth.uid(),c.target_order_id,c.project_id))
      or (c.status='line_workflow' and exists (
       select 1 from budget_v2.pricing_line_routes r where r.comparison_id=c.id and r.stage='project'
        and budget_v2.pricing_line_can_act(auth.uid(),r.item_id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor)
      )))

  ), aliases as (
    select s.id,s.supplier_name_snapshot,
           row_number() over (order by md5(t.id::text || ':' || auth.uid()::text || ':' || s.id::text)) as ordinal
    from target t join budget_v2.pricing_comparison_suppliers s on s.comparison_id=t.id
  ), quote_values as materialized (select q.* from target ctx cross join lateral budget_v2.pricing_quote_values(ctx.id) q)
  select jsonb_build_object(
    'number',t.comparison_no,'date',t.comparison_date,
    'suppliers',(select coalesce(jsonb_agg('Supplier ' || a.ordinal order by a.ordinal),'[]') from aliases a),
    'items',(select coalesce(jsonb_agg(jsonb_build_object(
      'id',i.id,'line',i.line_no,'item_code',i.item_code,
      'description',case when exists (
        select 1 from aliases a
        where nullif(btrim(a.supplier_name_snapshot),'') is not null
          and strpos(lower(i.description),lower(btrim(a.supplier_name_snapshot))) > 0
      ) then 'Description withheld for blind review' else i.description end,
      'quantity',i.quantity,'unit',i.unit,
      'offers',(select coalesce(jsonb_agg(jsonb_build_object(
        'id',o.id,'supplier',a.ordinal,'unit_price',case when qv.quote_discount>0 then round((qv.base_total-qv.quote_discount)/i.quantity,6) else o.net_unit_price_sar end,
        'line_total_before_quote_discount',qv.base_total,'quote_discount_allocated_sar',qv.quote_discount,'quote_discount_mode',qv.mode,
        'alternative_key',o.alternative_key,'alternative_description',budget_v2.pricing_blind_alternative(t.id,o.alternative_description),
        'line_total',qv.base_total-qv.quote_discount
      ) order by (o.alternative_key is not null),case when o.alternative_key is null then a.ordinal end,o.id,a.ordinal),'[]')
      from aliases a join budget_v2.pricing_offers o on o.comparison_supplier_id=a.id left join quote_values qv on qv.offer_id=o.id
      where o.comparison_id=t.id and o.item_id=i.id)
    ) order by i.line_no),'[]')
    from budget_v2.pricing_items i where i.comparison_id=t.id)
  ) into report from target t;
  if report is null then raise exception 'Comparison is unavailable for this project' using errcode='42501'; end if;
  return report;
end
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_line_inbox()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 with allowed_comparisons as materialized (
  select distinct c.id from budget_v2.pricing_line_routes r
  join budget_v2.pricing_comparisons c on c.id=r.comparison_id
  where r.stage<>'cancelled' and (budget_v2.pricing_workflow_supervisor(auth.uid()) or
    budget_v2.pricing_line_can_act(auth.uid(),r.item_id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor))
 ), quote_values as materialized (
  select q.* from allowed_comparisons c cross join lateral budget_v2.pricing_quote_values(c.id) q
 )
 select coalesce(jsonb_agg(jsonb_build_object(
  'item_id',i.id,'line',i.line_no,'code',i.item_code,'description',
  case when r.stage='project' and exists(
   select 1 from budget_v2.pricing_comparison_suppliers s where s.comparison_id=c.id
    and nullif(btrim(s.supplier_name_snapshot),'') is not null
    and strpos(lower(i.description),lower(btrim(s.supplier_name_snapshot)))>0
  ) then 'Description withheld for blind review' else i.description end,
  'quantity',i.quantity,'original_quantity',coalesce(first_edit.quantity,origin.quantity),'unit',i.unit,'comparison',c.comparison_no,'comparison_id',c.id,
  'revision_id',r.revision_id,'revision_no',revision.revision_no,
  'stage',r.stage,'resume_stage',r.resume_stage,'version',r.position_version,'can_act',permission.can_act,
  'po_reference',case when access.supervisor then r.po_reference end,
  'creator_comments',case when r.stage='project' and permission.can_act
   then budget_v2.pricing_blind_creator_comments(c.id,i.id) else '[]'::jsonb end,
  'offers',case when r.stage in ('purchasing','finance','issue','creator','completed') then (
   with allowed_comparisons as materialized (
  select distinct c.id from budget_v2.pricing_line_routes r
  join budget_v2.pricing_comparisons c on c.id=r.comparison_id
  where r.stage<>'cancelled' and (budget_v2.pricing_workflow_supervisor(auth.uid()) or
    budget_v2.pricing_line_can_act(auth.uid(),r.item_id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor))
 ), quote_values as materialized (
  select q.* from allowed_comparisons c cross join lateral budget_v2.pricing_quote_values(c.id) q
 )
 select coalesce(jsonb_agg(jsonb_build_object('id',o.id,'supplier',s.supplier_name_snapshot,
    'unit_price',case when (case when r.stage in ('issue','completed') then qv.issued_discount else qv.quote_discount end)>0
     then round((case when r.stage in ('issue','completed') then qv.issued_total else qv.base_total-qv.quote_discount end)/i.quantity,6) else o.net_unit_price_sar end,
    'line_total',case when r.stage in ('issue','completed') then qv.issued_total else qv.base_total-qv.quote_discount end,
    'line_total_before_quote_discount',qv.base_total,'quote_discount_allocated_sar',case when r.stage in ('issue','completed') then qv.issued_discount else qv.quote_discount end,
    'quote_discount_mode',qv.mode,'quote_discount_available',qv.has_quote_discount,'requires_group_issue',coalesce(qv.full_ready,false),'gross_unit_price',o.gross_unit_price_sar,
    'payment_terms',s.payment_terms,'alternative_key',o.alternative_key,'alternative_description',o.alternative_description,'price_note',o.price_note) order by (o.alternative_key is not null),case when o.alternative_key is null then s.sort_order end,o.id,s.sort_order),'[]')
   from budget_v2.pricing_offers o join budget_v2.pricing_comparison_suppliers s
    on s.id=o.comparison_supplier_id and s.comparison_id=c.id left join quote_values qv on qv.offer_id=o.id
   where o.comparison_id=c.id and o.item_id=i.id
    and (r.stage not in ('issue','completed') or o.id=r.selected_offer_id)
  ) when r.stage='project' then (
   with allowed_comparisons as materialized (
  select distinct c.id from budget_v2.pricing_line_routes r
  join budget_v2.pricing_comparisons c on c.id=r.comparison_id
  where r.stage<>'cancelled' and (budget_v2.pricing_workflow_supervisor(auth.uid()) or
    budget_v2.pricing_line_can_act(auth.uid(),r.item_id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor))
 ), quote_values as materialized (
  select q.* from allowed_comparisons c cross join lateral budget_v2.pricing_quote_values(c.id) q
 )
 select coalesce(jsonb_agg(jsonb_build_object('id',o.id,'supplier','Supplier '||a.ordinal,
    'unit_price',case when qv.quote_discount>0 then round((qv.base_total-qv.quote_discount)/i.quantity,6) else o.net_unit_price_sar end,
    'line_total',qv.base_total-qv.quote_discount,'line_total_before_quote_discount',qv.base_total,'quote_discount_allocated_sar',qv.quote_discount,'quote_discount_mode',qv.mode,
    'alternative_key',o.alternative_key,'alternative_description',budget_v2.pricing_blind_alternative(c.id,o.alternative_description)) order by (o.alternative_key is not null),case when o.alternative_key is null then a.ordinal end,o.id,a.ordinal),'[]')
   from (select s.id,row_number() over(order by md5(c.id::text||':'||auth.uid()::text||':'||s.id::text)) as ordinal
    from budget_v2.pricing_comparison_suppliers s where s.comparison_id=c.id) a
   join budget_v2.pricing_offers o on o.comparison_supplier_id=a.id left join quote_values qv on qv.offer_id=o.id
   where o.comparison_id=c.id and o.item_id=i.id
  ) else '[]'::jsonb end,
  'history',(select coalesce(jsonb_agg(jsonb_build_object('stage',e.from_stage,'next_stage',e.to_stage,
   'action',e.action,'recommended_offer_id',case when r.stage<>'project' then e.event_data->'offer_id' end,'comment',case when r.stage='project' then
     case when e.from_stage='project' then budget_v2.pricing_blind_alternative(c.id,e.comment) end
    else e.comment end,'date',e.recorded_at,
   'actor',case when access.supervisor then m.display_name end,
   'reference',case when access.supervisor then e.event_data->>'po_reference' end) order by e.id),'[]')
   from budget_v2.pricing_line_route_events e left join budget_v2.members m on m.user_id=e.actor_id where e.item_id=i.id)
 ) order by c.comparison_no,i.line_no),'[]')
 from budget_v2.pricing_line_routes r join budget_v2.pricing_items i on i.id=r.item_id
 join budget_v2.pricing_comparisons c on c.id=r.comparison_id
 left join budget_v2.pricing_comparison_revisions revision on revision.id=r.revision_id
 left join lateral (
  select e.event_data->'prior_quantity' as quantity
  from budget_v2.pricing_line_route_events e
  where e.item_id=i.id and jsonb_typeof(e.event_data->'prior_quantity')='number'
  order by e.id limit 1
 ) first_edit on true
 left join lateral (
  select original.entry->'quantity' as quantity
  from budget_v2.pricing_comparison_revisions old_revision
  cross join lateral jsonb_array_elements(old_revision.original_rows) original(entry)
  where r.revision_id is not null and old_revision.comparison_id=c.id and old_revision.status='reissued'
   and original.entry->>'item_id'=i.id::text
  order by old_revision.revision_no
  limit 1
 ) origin on true
 cross join (select budget_v2.pricing_workflow_supervisor(auth.uid()) as supervisor) access
 cross join lateral (select budget_v2.pricing_line_can_act(auth.uid(),i.id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor) as can_act) permission
 where r.stage<>'cancelled' and (access.supervisor or permission.can_act)
$function$;
