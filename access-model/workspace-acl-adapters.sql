-- Staging only. Install after workspace-acl-staging.sql in an isolated workspace.
-- An explicit central assignment (including an empty tree) activates these guards.
create function workspace_acl.managed() returns boolean
language sql stable security definer set search_path = ''
as $$
 select exists(select 1 from workspace_acl.assignment where user_id=auth.uid())
$$;
revoke all on function workspace_acl.managed() from public, anon, authenticated;

create function workspace_acl.require_pricing_write(p_payload jsonb, p_submit boolean) returns void
language plpgsql security definer set search_path = ''
as $$
declare
 comparison_id bigint := nullif(p_payload->>'comparison_id','')::bigint;
 department_id bigint;
begin
 if not workspace_acl.managed() then return; end if;
 if comparison_id is null then
  department_id := nullif(p_payload->>'department_id','')::bigint;
 else
  select c.department_id into department_id from budget_v2.pricing_comparisons c
  where c.id=comparison_id and c.created_by=auth.uid() and c.status in ('draft','returned') for update;
 end if;
 if not workspace_acl.allows(department_id,'pricing',case when comparison_id is null then 'add' else 'edit' end)
    or (p_submit and not workspace_acl.allows(department_id,'pricing','initial_approval')) then
  raise exception 'Central pricing permission required' using errcode='42501';
 end if;
end
$$;
revoke all on function workspace_acl.require_pricing_write(jsonb,boolean) from public, anon, authenticated;
CREATE OR REPLACE FUNCTION budget_v2.can_access_budget_department(p_department bigint, p_action text)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select case when workspace_acl.managed() then workspace_acl.allows(p_department,'budget',case p_action
  when 'review' then 'initial_approval' when 'approve' then 'final_approval' when 'export' then 'excel_export'
  else p_action end) else (
 exists(select 1 from budget_v2.members m where m.user_id=auth.uid() and m.active and (m.finance_admin or m.system_admin))
 or exists(
  select 1 from budget_v2.portal_department_permissions a
  join budget_v2.members m on m.user_id=a.user_id and m.active
  where a.user_id=auth.uid() and a.portal_code='budget' and a.department_id=p_department and
   case p_action when 'view' then a.can_view when 'add' then a.can_add when 'edit' then a.can_edit
    when 'delete' then a.can_delete when 'review' then a.can_review when 'approve' then a.can_final_approve
    when 'export' then a.can_export else false end
 )) end;
$function$;

CREATE OR REPLACE FUNCTION budget_v2.can_access_pricing_department(p_department_id bigint, p_capability text DEFAULT 'read'::text)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select case when workspace_acl.managed() then case p_capability
  when 'enter' then workspace_acl.allows(p_department_id,'pricing','add') or workspace_acl.allows(p_department_id,'pricing','edit')
  when 'submit' then workspace_acl.allows(p_department_id,'pricing','initial_approval')
  else workspace_acl.allows(p_department_id,'pricing',case p_capability
   when 'read' then 'view' when 'review' then 'initial_approval' when 'approve' then 'final_approval'
   when 'export' then 'excel_export' else p_capability end) end else (
 exists(
  select 1 from budget_v2.members m
  where m.user_id=auth.uid() and m.active and m.finance_admin and m.system_admin
 ) or exists(
  select 1 from budget_v2.members m
  join budget_v2.member_department_access a on a.user_id=m.user_id and a.department_id=p_department_id
  where m.user_id=auth.uid() and m.active and case p_capability
   when 'read' then a.can_view
   when 'enter' then a.can_add or a.can_edit
   when 'add' then a.can_add
   when 'edit' then a.can_edit
   when 'delete' then a.can_delete
   when 'review' then a.can_review
   when 'approve' then a.can_final_approve
   when 'export' then a.can_export
   when 'submit' then a.can_add or a.can_edit
   else false
  end
 )) end;
$function$;

CREATE OR REPLACE FUNCTION pras_private.requester_scope(p_company uuid, p_department bigint)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select exists (
    select 1 from budget_v2.members m where m.user_id=auth.uid() and m.active and m.removed_at is null
      and (m.system_admin
        or (pras_private.functional_managed() and public.budget_v2_pras_access()
          and pras_private.functional_allowed(p_company,p_department,null,'create',null,true))
        or (not pras_private.functional_managed() and exists (
        select 1 from pras_private.requester_departments r join budget_v2.pras_portal_access p on p.user_id=r.user_id
        where r.user_id=m.user_id and (p_company is null or r.company_id=p_company)
          and (p_department is null or r.department_id=p_department)
      )))
  ) and (not workspace_acl.managed() or (case when p_department is null then exists (
    select 1 from budget_v2.departments d where workspace_acl.allows(d.id,'pras','add')
  ) else workspace_acl.allows(p_department,'pras','add') end));
$function$;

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
 perform workspace_acl.require_pricing_write(p_payload,p_submit);
 if v_variant_schema is not null and v_variant_schema not in ('1','2') then
   raise exception 'Reload the comparison editor; unsupported offer variant schema';
 end if;
 select role into v_role from budget_v2.pricing_members where user_id=v_user and active;
 if v_role is null and (not workspace_acl.managed() or p_submit) then raise exception 'No active Supplier Pricing permission'; end if;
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

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_save_comparison_unscoped(p_payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$ declare v_user uuid:=auth.uid();v_existing bigint;begin
 if workspace_acl.managed() then raise exception 'Use the department-scoped save' using errcode='42501'; end if;
 v_existing:=nullif(p_payload->>'comparison_id','')::bigint;
 if v_existing is null then
  if not exists(select 1 from budget_v2.pricing_members where user_id=v_user and active and can_add) then raise exception 'Add permission required';end if;
 else
  if not exists(select 1 from budget_v2.pricing_members where user_id=v_user and active and can_edit) then raise exception 'Edit permission required';end if;
 end if;
 return budget_v2.pricing_write_comparison(p_payload,false);
end $function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_submit_comparison_unscoped(p_payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$ declare v_user uuid:=auth.uid();begin
 perform workspace_acl.require_pricing_write(p_payload,true);
 if not exists(select 1 from budget_v2.pricing_members where user_id=v_user and active and can_review) then raise exception 'Review and submission permission required';end if;
 if jsonb_array_length(coalesce(p_payload->'suppliers','[]'::jsonb))<>4 then raise exception 'Exactly four suppliers are required to submit';end if;
 return budget_v2.pricing_write_comparison(p_payload,true);
end $function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_save_comparison(p_payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$ declare v_department bigint;v_id bigint;v_result jsonb;v_old_department bigint;v_existing boolean:=false;v_capability text;begin
 if p_payload ? 'comparison_id' and nullif(p_payload->>'comparison_id','') is not null then
  select department_id into v_old_department from budget_v2.pricing_comparisons where id=(p_payload->>'comparison_id')::bigint and created_by=auth.uid() and status in('draft','returned') for update;
  v_existing:=found;
 end if;
 if v_existing then v_department:=v_old_department;v_capability:='edit';
 else v_department:=nullif(p_payload->>'department_id','')::bigint;v_capability:='add';end if;
 if not budget_v2.can_access_pricing_department(v_department,v_capability) then raise exception 'Department-specific % permission required',v_capability;end if;
 if workspace_acl.managed() then
  v_result:=budget_v2.pricing_write_comparison(jsonb_set(p_payload,'{department_id}',to_jsonb(v_department)),false);
 else
  v_result:=public.budget_v2_pricing_save_comparison_unscoped(p_payload);
 end if;
 v_id:=nullif(v_result->>'id','')::bigint;
 if v_id is not null and v_department is not null then update budget_v2.pricing_comparisons set department_id=v_department where id=v_id and created_by=auth.uid() and status in('draft','returned');end if;
 return v_result;
end $function$;
