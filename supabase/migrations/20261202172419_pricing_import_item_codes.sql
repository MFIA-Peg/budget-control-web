alter table budget_v2.pricing_items add column if not exists item_code text;
alter table budget_v2.pricing_items drop constraint if exists pricing_items_item_code_check;
alter table budget_v2.pricing_items add constraint pricing_items_item_code_check
 check (item_code is null or (length(btrim(item_code)) between 1 and 100));
;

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
begin
 if v_user is null then raise exception 'Authentication required'; end if;
 select role into v_role from budget_v2.pricing_members where user_id=v_user and active;
 if v_role is null then raise exception 'No active Supplier Pricing permission'; end if;
 if length(btrim(coalesce(p_payload->>'title','')))=0 then raise exception 'Comparison title is required'; end if;
 if jsonb_typeof(p_payload->'items') is distinct from 'array' or jsonb_array_length(p_payload->'items')=0 then raise exception 'At least one item is required'; end if;
 if jsonb_typeof(p_payload->'suppliers') is distinct from 'array' or jsonb_array_length(p_payload->'suppliers')=0 then raise exception 'At least one supplier is required'; end if;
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
  v_id := v_requested_id;
  update budget_v2.pricing_comparisons set title=left(btrim(p_payload->>'title'),300),comparison_date=v_date,
   notes=nullif(p_payload->>'notes',''),status=case when p_submit then 'submitted' else 'draft' end,
   submitted_at=case when p_submit then now() else null end,returned_by=null,returned_at=null,return_reason=null,
   updated_at=now() where id=v_id;
  delete from budget_v2.pricing_awards where comparison_id=v_id;
  delete from budget_v2.pricing_offers where comparison_id=v_id;
  delete from budget_v2.pricing_items where comparison_id=v_id;
  delete from budget_v2.pricing_comparison_suppliers where comparison_id=v_id;
 end if;
 for v_supplier,v_supplier_no in select value,(ordinality-1)::integer from jsonb_array_elements(p_payload->'suppliers') with ordinality loop
  if length(btrim(coalesce(v_supplier->>'name','')))=0 then raise exception 'Supplier name is required'; end if;
  insert into budget_v2.pricing_suppliers(name,created_by) values(btrim(v_supplier->>'name'),v_user)
  on conflict (lower(btrim(name))) do update set updated_at=now() returning id into v_sid;
  insert into budget_v2.pricing_comparison_suppliers(comparison_id,supplier_id,sort_order,supplier_name_snapshot,payment_terms)
  values(v_id,v_sid,v_supplier_no+1,btrim(v_supplier->>'name'),nullif(btrim(v_supplier->>'payment_terms'),'')) returning id into v_csid;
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
   insert into budget_v2.pricing_offers(comparison_id,item_id,comparison_supplier_id,gross_unit_price_sar,discount_percent,created_by)
   values(v_id,v_item_id,v_csid,(v_offer->>'gross_unit_price_sar')::numeric,coalesce(nullif(v_offer->>'discount_percent','')::numeric,0),v_user)
   returning id into v_offer_id;
   v_offer_count := v_offer_count+1;
   if v_award_no=v_supplier_no then
    insert into budget_v2.pricing_awards(comparison_id,item_id,offer_id,selected_by) values(v_id,v_item_id,v_offer_id,v_user);
   end if;
  end loop;
  if p_submit and (v_offer_count=0 or v_award_no is null or not exists(select 1 from budget_v2.pricing_awards a where a.comparison_id=v_id and a.item_id=v_item_id)) then
   raise exception 'Every item needs offers and a selected winning supplier before submission';
  end if;
 end loop;
 insert into budget_v2.pricing_audit_log(actor,entity_type,entity_id,action,details)
 values(v_user,'comparison',v_id,case when p_submit then 'submitted' else 'created' end,
  jsonb_build_object('comparison_no',v_no,'item_count',v_item_no,'supplier_count',v_supplier_count));
 return jsonb_build_object('id',v_id,'comparison_no',v_no,'status',case when p_submit then 'submitted' else 'draft' end);
end;
$function$

;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_get_editable(p_comparison_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_user uuid:=auth.uid(); v_result jsonb;
begin
 if not exists(select 1 from budget_v2.pricing_members where user_id=v_user and active) then raise exception 'No active Supplier Pricing permission'; end if;
 select jsonb_build_object(
  'id',c.id,'title',c.title,'comparison_date',c.comparison_date,'notes',c.notes,'status',c.status,
  'suppliers',(select coalesce(jsonb_agg(jsonb_build_object('name',cs.supplier_name_snapshot,'payment_terms',cs.payment_terms) order by cs.sort_order),'[]'::jsonb)
   from budget_v2.pricing_comparison_suppliers cs where cs.comparison_id=c.id),
  'items',(select coalesce(jsonb_agg(jsonb_build_object(
    'item_code',i.item_code,'description',i.description,'model_year',i.model_year,'quantity',i.quantity,'unit',i.unit,
    'award_supplier_index',(select cs.sort_order-1 from budget_v2.pricing_awards a
      join budget_v2.pricing_offers o on o.id=a.offer_id
      join budget_v2.pricing_comparison_suppliers cs on cs.id=o.comparison_supplier_id
      where a.comparison_id=i.comparison_id and a.item_id=i.id),
    'offers',(select coalesce(jsonb_agg(jsonb_build_object('supplier_index',cs.sort_order-1,
      'gross_unit_price_sar',o.gross_unit_price_sar,'discount_percent',o.discount_percent) order by cs.sort_order),'[]'::jsonb)
      from budget_v2.pricing_offers o join budget_v2.pricing_comparison_suppliers cs on cs.id=o.comparison_supplier_id
      where o.comparison_id=i.comparison_id and o.item_id=i.id)
  ) order by i.line_no),'[]'::jsonb) from budget_v2.pricing_items i where i.comparison_id=c.id)
 ) into v_result from budget_v2.pricing_comparisons c
 where c.id=p_comparison_id and c.created_by=v_user and c.status in ('draft','returned');
 if v_result is null then raise exception 'Comparison not found or is not editable'; end if;
 return v_result;
end;
$function$

;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_get_report(p_comparison_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_user uuid:=auth.uid(); v_result jsonb;
begin
 if not exists(select 1 from budget_v2.pricing_members where user_id=v_user and active) then
  raise exception 'No active Supplier Pricing permission';
 end if;
 select jsonb_build_object(
  'id',c.id,'comparison_no',c.comparison_no,'title',c.title,'comparison_date',c.comparison_date,
  'status',c.status,'notes',c.notes,'created_by_name',coalesce(m.display_name,u.email),
  'approved_at',c.approved_at,
  'suppliers',(select coalesce(jsonb_agg(jsonb_build_object(
    'id',cs.id,'name',cs.supplier_name_snapshot,'payment_terms',cs.payment_terms
  ) order by cs.sort_order),'[]'::jsonb) from budget_v2.pricing_comparison_suppliers cs where cs.comparison_id=c.id),
  'items',(select coalesce(jsonb_agg(jsonb_build_object(
    'id',i.id,'line_no',i.line_no,'item_code',i.item_code,'description',i.description,'quantity',i.quantity,'unit',i.unit,
    'selected_supplier_id',(select o.comparison_supplier_id from budget_v2.pricing_awards a
      join budget_v2.pricing_offers o on o.id=a.offer_id
      where a.comparison_id=i.comparison_id and a.item_id=i.id),
    'offers',(select coalesce(jsonb_agg(jsonb_build_object(
      'supplier_id',cs.id,'supplier_name',cs.supplier_name_snapshot,
      'gross_unit_price_sar',o.gross_unit_price_sar,'discount_percent',o.discount_percent,
      'net_unit_price_sar',o.net_unit_price_sar,
      'line_total_sar',case when o.id is null then null else round(o.net_unit_price_sar*i.quantity,2) end
    ) order by cs.sort_order),'[]'::jsonb)
    from budget_v2.pricing_comparison_suppliers cs
    left join budget_v2.pricing_offers o on o.comparison_id=i.comparison_id
      and o.item_id=i.id and o.comparison_supplier_id=cs.id
    where cs.comparison_id=i.comparison_id)
  ) order by i.line_no),'[]'::jsonb) from budget_v2.pricing_items i where i.comparison_id=c.id)
 ) into v_result
 from budget_v2.pricing_comparisons c
 join auth.users u on u.id=c.created_by
 left join budget_v2.members m on m.user_id=c.created_by
 where c.id=p_comparison_id;
 if v_result is null then raise exception 'Comparison not found'; end if;
 return v_result;
end;
$function$

;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_pending()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_user uuid:=auth.uid(); v_rows jsonb;
begin
 if not exists(
   select 1 from budget_v2.pricing_members pm
   join budget_v2.members m on m.user_id=pm.user_id
   where pm.user_id=v_user and pm.active and pm.role='pricing_admin'
     and m.active and m.finance_admin and m.system_admin
 ) then raise exception 'Finance and System Administrator permission required'; end if;
 select coalesce(jsonb_agg(jsonb_build_object(
  'id',c.id,'comparison_no',c.comparison_no,'title',c.title,'comparison_date',c.comparison_date,
  'created_by',c.created_by,'created_by_name',coalesce(m.display_name,u.email),'notes',c.notes,
  'items',(select coalesce(jsonb_agg(jsonb_build_object(
    'item_code',i.item_code,'description',i.description,'quantity',i.quantity,'unit',i.unit,
    'award_supplier',s.supplier_name_snapshot,'gross_unit_price_sar',o.gross_unit_price_sar,
    'discount_percent',o.discount_percent,'net_unit_price_sar',o.net_unit_price_sar,
    'line_total_sar',round(o.net_unit_price_sar*i.quantity,2),'payment_terms',s.payment_terms
  ) order by i.line_no),'[]'::jsonb)
  from budget_v2.pricing_items i
  left join budget_v2.pricing_awards a on a.comparison_id=i.comparison_id and a.item_id=i.id
  left join budget_v2.pricing_offers o on o.id=a.offer_id
  left join budget_v2.pricing_comparison_suppliers s on s.id=o.comparison_supplier_id
  where i.comparison_id=c.id)
 ) order by c.submitted_at),'[]'::jsonb)
 into v_rows
 from budget_v2.pricing_comparisons c
 join auth.users u on u.id=c.created_by
 left join budget_v2.members m on m.user_id=c.created_by
 where c.status='submitted';
 return v_rows;
end;
$function$
;