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
 v_scoped boolean:=workspace_org_private.pricing_uses_scoped_roles(); v_target_dept bigint; v_target_project bigint; v_company uuid; v_previous jsonb:='{}'::jsonb;
begin
 if v_user is null then raise exception 'Authentication required'; end if;
 if v_variant_schema is not null and v_variant_schema not in ('1','2') then
   raise exception 'Reload the comparison editor; unsupported offer variant schema';
 end if;
 if v_scoped then
  v_target_dept:=nullif(p_payload->>'department_id','')::bigint;
  if p_submit then raise exception 'Submit through the verified workflow' using errcode='42501'; end if;
  if nullif(p_payload->>'order_id','') is not null then
   select project_id into v_target_project from budget_v2.orders o where o.id=(p_payload->>'order_id')::bigint
   and (o.primary_department_id=v_target_dept or exists(select from budget_v2.order_departments od where od.order_id=o.id and od.department_id=v_target_dept));
   if not found or v_target_project is null then raise exception 'No accessible purchase request' using errcode='42501'; end if;
  end if;
  if nullif(p_payload->>'comparison_id','') is not null then
   select c.created_by,c.status,c.project_id into v_creator,v_old_status,v_target_project
   from budget_v2.pricing_comparisons c where c.id=(p_payload->>'comparison_id')::bigint
   and c.department_id=v_target_dept and c.created_by=v_user
   and c.target_order_id is not distinct from nullif(p_payload->>'order_id','')::bigint for update;
   if not found then raise exception 'No accessible comparison' using errcode='42501';end if;
  else v_creator:=v_user;v_old_status:='new';end if;
  if not coalesce(workspace_org_private.pricing_scope_matches(v_target_project,v_target_dept,
   case when v_old_status='new' then 'add' else 'edit' end,v_old_status,v_creator,null,false),false)
  then raise exception 'This comparison is outside the assigned scope' using errcode='42501';end if;
  v_role:='scoped_entry';
 else
  select role into v_role from budget_v2.pricing_members where user_id=v_user and active;
 end if;
 if v_role is null then raise exception 'No active Supplier Pricing permission' using errcode='42501'; end if;
 if v_scoped then
  v_company:=workspace_org_private.pricing_company_for_record(v_target_project,v_target_dept);
  if v_company is null then raise exception 'Comparison company is ambiguous' using errcode='42501';end if;
 end if;
 if length(btrim(coalesce(p_payload->>'title','')))=0 then raise exception 'Comparison title is required'; end if;
 if jsonb_typeof(p_payload->'items') is distinct from 'array' or jsonb_array_length(p_payload->'items')=0 then raise exception 'At least one item is required'; end if;
 if jsonb_typeof(p_payload->'suppliers') is distinct from 'array' or jsonb_array_length(p_payload->'suppliers')=0 then raise exception 'At least one supplier is required'; end if;
 perform budget_v2.pricing_reconcile_shared_masters(p_payload);
 v_supplier_count := jsonb_array_length(p_payload->'suppliers');
 if exists(select value->>'supplier_id' from jsonb_array_elements(p_payload->'suppliers') group by 1 having count(*)>1) then raise exception 'Supplier names must be unique within a comparison'; end if;
 v_date := coalesce(nullif(p_payload->>'date','')::date,current_date);
 v_requested_id := nullif(p_payload->>'comparison_id','')::bigint;
 if v_requested_id is null then
  v_no := 'PR-'||to_char(v_date,'YYYYMMDD')||'-'||upper(substr(gen_random_uuid()::text,1,8));
  insert into budget_v2.pricing_comparisons(comparison_no,title,comparison_date,notes,status,created_by,submitted_at)
  values(v_no,left(btrim(p_payload->>'title'),300),v_date,nullif(p_payload->>'notes',''),case when p_submit then 'submitted' else 'draft' end,v_user,case when p_submit then now() else null end) returning id into v_id;
  if v_scoped then update budget_v2.pricing_comparisons set department_id=v_target_dept where id=v_id; end if;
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
  select coalesce(jsonb_object_agg(cs.supplier_id::text,cs.supplier_name_snapshot),'{}'::jsonb) into v_previous
  from budget_v2.pricing_comparison_suppliers cs where cs.comparison_id=v_id and cs.supplier_id is not null;
  delete from budget_v2.pricing_comparison_suppliers where comparison_id=v_id;
 end if;
 for v_supplier,v_supplier_no in select value,(ordinality-1)::integer from jsonb_array_elements(p_payload->'suppliers') with ordinality loop
  if length(btrim(coalesce(v_supplier->>'name','')))=0 then raise exception 'Supplier name is required'; end if;
  if coalesce(v_supplier->>'supplier_id','') !~ '^[1-9][0-9]{0,18}$'
   or coalesce(v_supplier->>'confirm_master_new','false')<>'false' or v_supplier?'master_details'
  then raise exception 'Choose an approved canonical vendor ID' using errcode='22023';end if;
  v_sid:=(v_supplier->>'supplier_id')::bigint;
  if not exists(select from budget_v2.pricing_suppliers x join workspace_org_private.vendor_company_enrollment e on e.supplier_id=x.id
   where x.id=v_sid and x.is_active and e.company_id=v_company
   and (x.name=btrim(v_supplier->>'name') or (v_previous->>(v_sid::text))=btrim(v_supplier->>'name')))
  then raise exception 'Vendor is not approved for this comparison company' using errcode='42501';end if;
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
    where value->>'supplier_id'=v_offer->>'supplier_id';
   if v_supplier_no is null then raise exception 'Offer supplier does not match a participant'; end if;
   select cs.id,s.id into v_csid,v_sid from budget_v2.pricing_comparison_suppliers cs
    join budget_v2.pricing_suppliers s on s.id=cs.supplier_id
    where cs.comparison_id=v_id and cs.supplier_id::text=v_offer->>'supplier_id';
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
$function$
;
