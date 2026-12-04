create function budget_v2.pricing_catalog_identity(p_value text)
returns text language sql immutable set search_path to '' as $fn$
 select nullif(lower(btrim(regexp_replace(coalesce(p_value,''),'[[:space:]]+',' ','g'))),'');
$fn$;
revoke all on function budget_v2.pricing_catalog_identity(text) from public, anon, authenticated;

create function budget_v2.pricing_reconcile_shared_masters(p_payload jsonb)
returns void language plpgsql security invoker set search_path to '' as $fn$
declare row_data jsonb; actor uuid:=auth.uid(); code_value text; name_value text;
 normalized_code text; normalized_name text; canonical_name text; ordinal integer;
begin
 if actor is null then raise exception 'Authentication required' using errcode='42501'; end if;
 -- Prevent concurrent admin edits/imports from introducing a second normalized identity.
 if exists(select 1 from jsonb_array_elements(p_payload->'items') e where e->'confirm_master_new'='true'::jsonb) then
  lock table budget_v2.pricing_item_master in share row exclusive mode;
 end if;
 if exists(select 1 from jsonb_array_elements(p_payload->'suppliers') e where e->'confirm_master_new'='true'::jsonb) then
  lock table budget_v2.pricing_suppliers in share row exclusive mode;
 end if;
 for row_data,ordinal in select value,ordinality::integer from jsonb_array_elements(p_payload->'items') with ordinality loop
  code_value:=btrim(row_data->>'item_code'); name_value:=btrim(row_data->>'description');
  normalized_code:=budget_v2.pricing_catalog_identity(code_value); normalized_name:=budget_v2.pricing_catalog_identity(name_value);
  if normalized_code is null or normalized_name is null or length(code_value)>150 or length(name_value)>400 then
   raise exception 'Item line % needs a code (up to 150 characters) and name (up to 400 characters).',ordinal;
  end if;
  perform 1 from budget_v2.pricing_item_master m where m.active and budget_v2.pricing_catalog_identity(m.item_code)=normalized_code
   and budget_v2.pricing_catalog_identity(m.description)=normalized_name for share;
  if found then continue; end if;
  if exists(select 1 from budget_v2.pricing_item_master m where budget_v2.pricing_catalog_identity(m.item_code)=normalized_code
   or budget_v2.pricing_catalog_identity(m.description)=normalized_name) then
   raise exception 'Item line % has a code/name conflict with the shared catalog. Reconfirm the pair or select the existing catalog item.',ordinal;
  end if;
  if row_data->'confirm_master_new' is distinct from 'true'::jsonb then
   raise exception 'Confirm item line % as new before saving.',ordinal;
  end if;
  insert into budget_v2.pricing_item_master(item_code,description,unit,created_by)
   values(code_value,name_value,nullif(btrim(row_data->>'unit'),''),actor);
 end loop;
 for row_data,ordinal in select value,ordinality::integer from jsonb_array_elements(p_payload->'suppliers') with ordinality loop
  name_value:=btrim(row_data->>'name'); normalized_name:=budget_v2.pricing_catalog_identity(name_value);
  if normalized_name is null or length(name_value)>300 then raise exception 'Supplier % needs a name (up to 300 characters).',ordinal;end if;
  select s.name into canonical_name from budget_v2.pricing_suppliers s where s.is_active and lower(btrim(s.name))=lower(name_value) for share;
  if found then continue;end if;
  if exists(select 1 from budget_v2.pricing_suppliers s where budget_v2.pricing_catalog_identity(s.name)=normalized_name) then
   raise exception 'Supplier % matches a shared or inactive record. Select the existing supplier or ask the administrator.',ordinal;
  end if;
  if row_data->'confirm_master_new' is distinct from 'true'::jsonb then
   raise exception 'Confirm supplier % as new before saving.',ordinal;
  end if;
  insert into budget_v2.pricing_suppliers(name,created_by) values(name_value,actor);
 end loop;
end
$fn$;
revoke all on function budget_v2.pricing_reconcile_shared_masters(jsonb) from public, anon, authenticated;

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
  select id into strict v_sid from budget_v2.pricing_suppliers
   where is_active and lower(btrim(name))=lower(btrim(v_supplier->>'name'));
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
$function$;

-- A preliminary comparison is a draft, never an order-linked or submitted transaction.
alter table budget_v2.pricing_comparisons
 add column is_preliminary boolean not null default false,
 add constraint pricing_preliminary_no_purchasing_workflow check(
   not is_preliminary or (status='draft' and target_order_id is null and submitted_at is null)
 );

create function public.budget_v2_pricing_save_preliminary(p_payload jsonb)
returns jsonb language plpgsql security definer set search_path to '' as $fn$
declare d bigint; existing_id bigint; actor uuid:=auth.uid(); result jsonb; target_id bigint;
begin
 d:=nullif(p_payload->>'department_id','')::bigint;
 existing_id:=nullif(p_payload->>'comparison_id','')::bigint;
 if nullif(p_payload->>'order_id','') is not null then
  raise exception 'A preliminary comparison cannot use a customer purchase order until it is linked';
 end if;
 if nullif(p_payload->>'date','') is null then raise exception 'Pricing date is required'; end if;
 if d is null or not budget_v2.can_access_pricing_department(d,case when existing_id is null then 'add' else 'edit' end) or not exists(
  select 1 from budget_v2.members m join budget_v2.pricing_members p using(user_id)
  where m.user_id=actor and m.active and p.active and p.can_enter
   and (m.system_admin or case when existing_id is null then p.can_add else p.can_edit end)
 ) then raise exception 'Department pricing permission required' using errcode='42501'; end if;
 if not exists(select 1 from budget_v2.departments where id=d) then raise exception 'Select an existing department';end if;
 if existing_id is not null then
  perform 1 from budget_v2.pricing_comparisons
   where id=existing_id and created_by=actor and department_id=d and is_preliminary and status='draft' for update;
  if not found then raise exception 'Only your preliminary draft can be edited in its original department';end if;
 end if;
 result:=public.budget_v2_pricing_save_comparison(p_payload);
 target_id:=(result->>'id')::bigint;
 update budget_v2.pricing_comparisons set is_preliminary=true
  where id=target_id and created_by=actor and department_id=d and status='draft' and target_order_id is null;
 if not found then raise exception 'Could not save the preliminary comparison';end if;
 return result||jsonb_build_object('is_preliminary',true);
end
$fn$;

create function public.budget_v2_pricing_link_preliminary(p_payload jsonb)
returns jsonb language plpgsql security definer set search_path to '' as $fn$
declare c budget_v2.pricing_comparisons%rowtype; o budget_v2.orders%rowtype; d budget_v2.departments%rowtype;
 actor uuid:=auth.uid(); result jsonb; new_number text;
begin
 select * into c from budget_v2.pricing_comparisons where id=nullif(p_payload->>'comparison_id','')::bigint for update;
 if not found or c.created_by is distinct from actor or not c.is_preliminary or c.status is distinct from 'draft' then
  raise exception 'Only your preliminary draft can be linked' using errcode='42501';end if;
 if not budget_v2.can_access_pricing_department(c.department_id,'edit') or not exists(
  select 1 from budget_v2.members m join budget_v2.pricing_members p using(user_id)
  where m.user_id=actor and m.active and p.active and p.can_enter and (m.system_admin or p.can_edit)
 ) then raise exception 'Department pricing edit permission required' using errcode='42501';end if;
 if c.department_id is distinct from nullif(p_payload->>'department_id','')::bigint then
  raise exception 'The order must be assigned to the original pricing department';end if;
 select * into o from budget_v2.orders where id=nullif(p_payload->>'order_id','')::bigint;
 if not found or not (coalesce(o.primary_department_id=c.department_id,false)
  or exists(select 1 from budget_v2.order_departments od where od.order_id=o.id and od.department_id=c.department_id)) then
  raise exception 'Choose a customer purchase order assigned to the original pricing department';end if;
 select * into d from budget_v2.departments where id=c.department_id;
 update budget_v2.pricing_comparisons set is_preliminary=false where id=c.id;
 result:=public.budget_v2_pricing_save_tender(p_payload);
 new_number:=result->>'comparison_no';
 if new_number ~ '^PR-[0-9]{8}-[0-9A-Fa-f]+$' then
  new_number:=upper(left(d.name,3))||'-'||right(o.order_number,6)||'-'||substring(new_number from '[0-9A-Fa-f]+$');
  update budget_v2.pricing_comparisons set comparison_no=new_number where id=c.id;
 end if;
 if not exists(select 1 from budget_v2.pricing_comparisons where id=c.id and target_order_id=o.id and status='draft' and not is_preliminary) then
  raise exception 'Could not link the preliminary comparison';end if;
 insert into budget_v2.pricing_audit_log(actor,entity_type,entity_id,action,details)
 values(actor,'comparison',c.id,'preliminary_linked_to_customer_po',jsonb_build_object('order_id',o.id,'previous_comparison_no',c.comparison_no,'comparison_no',new_number));
 return result||jsonb_build_object('comparison_no',new_number,'is_preliminary',false);
end
$fn$;

create function public.budget_v2_pricing_preliminary_context(p_comparison_id bigint)
returns jsonb language plpgsql stable security definer set search_path to '' as $fn$
declare c budget_v2.pricing_comparisons%rowtype; actor uuid:=auth.uid();
begin
 select * into c from budget_v2.pricing_comparisons where id=p_comparison_id;
 if not found or not budget_v2.can_access_pricing_department(c.department_id,'read') or not exists(
   select 1 from budget_v2.members m join budget_v2.pricing_members p using(user_id)
   where m.user_id=actor and m.active and p.active and p.can_read
 ) then raise exception 'Comparison not found or access is not permitted' using errcode='42501';end if;
 return jsonb_build_object('is_preliminary',c.is_preliminary,'has_order',c.target_order_id is not null,'department_id',c.department_id);
end
$fn$;

revoke all on function public.budget_v2_pricing_save_preliminary(jsonb) from public, anon;
revoke all on function public.budget_v2_pricing_link_preliminary(jsonb) from public, anon;
revoke all on function public.budget_v2_pricing_preliminary_context(bigint) from public, anon;
grant execute on function public.budget_v2_pricing_save_preliminary(jsonb) to authenticated;
grant execute on function public.budget_v2_pricing_link_preliminary(jsonb) to authenticated;
grant execute on function public.budget_v2_pricing_preliminary_context(bigint) to authenticated;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_review_options(p_comparison_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare actor uuid:=auth.uid(); department bigint; reviewers jsonb;
begin
 select c.department_id into department
 from budget_v2.pricing_comparisons c
 where c.id=p_comparison_id and c.created_by=actor and c.status in ('draft','returned') and not c.is_preliminary;
 if department is null or not budget_v2.can_access_pricing_department(department,'submit') or not exists(
  select 1 from budget_v2.members m join budget_v2.pricing_members p using(user_id)
  where m.user_id=actor and m.active and p.active and p.can_enter and (p.can_add or p.can_edit or m.system_admin)
 ) then return jsonb_build_object('can_send',false); end if;
 select coalesce(jsonb_agg(jsonb_build_object('id',e.reviewer_id,'name',e.display_name) order by e.display_name,e.reviewer_id),'[]'::jsonb)
 into reviewers from budget_v2.eligible_pricing_reviewers(department,actor) e;
 return jsonb_build_object('can_send',true,'reviewers',reviewers);
end $function$;

create or replace function public.budget_v2_pricing_workspace_list(p_scope text)
returns jsonb language plpgsql stable security definer set search_path to '' as $fn$
declare visible jsonb; result jsonb;
begin
 if p_scope is null or p_scope not in ('active','submitted','archive') then
  raise exception 'Choose Active, Submitted or Archive';
 end if;
 if not exists(select 1 from budget_v2.members m join budget_v2.pricing_members p using(user_id)
   where m.user_id=auth.uid() and m.active and p.active and p.can_read) then
  raise exception 'Supplier Pricing read permission required' using errcode='42501';
 end if;
 visible:=case when p_scope='submitted' then public.budget_v2_pricing_my_submissions() else public.budget_v2_pricing_my_comparisons() end;
 select coalesce(jsonb_agg(x.value||case when p_scope='archive' then jsonb_build_object('archived_at',coalesce(closure.closed_at,c.approved_at,c.final_decided_at,c.updated_at),'po_issued',rd.issued_at is not null,'closure_note',closure.note) else '{}'::jsonb end order by
   case when p_scope='archive' then coalesce(closure.closed_at,c.approved_at,c.final_decided_at,c.updated_at) end desc nulls last,
   x.ordinality),'[]'::jsonb)
 into result
 from jsonb_array_elements(visible) with ordinality x(value,ordinality)
 join budget_v2.pricing_comparisons c on c.id=(x.value->>'id')::bigint
 left join budget_v2.pricing_review_rounds rd on (rd.comparison_id,rd.submitted_at)=(c.id,c.submitted_at)
 left join lateral (
   select a.details->>'reason' as note,a.created_at as closed_at from budget_v2.pricing_audit_log a
   where p_scope='archive' and a.entity_type='comparison' and a.entity_id=c.id and a.action='pricing_creator_closed_rejected'
   order by a.id desc limit 1
 ) closure on true
 where (p_scope='archive')=(c.status in ('approved','rejected'));
 return result;
end
$fn$;
revoke all on function public.budget_v2_pricing_workspace_list(text) from public, anon;
grant execute on function public.budget_v2_pricing_workspace_list(text) to authenticated;

create or replace function public.budget_v2_pricing_materials_for_customer_po(p_order_id bigint)
returns jsonb language plpgsql stable security definer set search_path to '' as $fn$
declare result jsonb;
begin
 if not exists(select 1 from budget_v2.members m join budget_v2.pricing_members p using(user_id)
  where m.user_id=auth.uid() and m.active and p.active and p.can_read) then
  raise exception 'Supplier Pricing read permission required' using errcode='42501';
 end if;
 if not exists(select 1 from budget_v2.orders o left join budget_v2.projects p on p.id=o.project_id
  where o.id=p_order_id and (
   budget_v2.can_access_pricing_department(coalesce(o.primary_department_id,p.department_id),'read') or
   exists(select 1 from budget_v2.order_departments od where od.order_id=o.id and budget_v2.can_access_pricing_department(od.department_id,'read'))
  )) then raise exception 'Customer purchase order not found or not permitted' using errcode='42501';end if;
 with visible as (
   select c.id,c.comparison_no,c.title,c.comparison_date,c.status,d.name department,rd.purchasing_decisions,rd.issued_at
   from budget_v2.pricing_comparisons c
   left join budget_v2.departments d on d.id=c.department_id
   left join budget_v2.pricing_review_rounds rd on (rd.comparison_id,rd.submitted_at)=(c.id,c.submitted_at)
   where c.target_order_id=p_order_id and c.status in ('draft','submitted','pending_approval','returned','approved')
     and budget_v2.can_access_pricing_department(c.department_id,'read')
 ), materials as (
   select c.id comparison_id,c.comparison_no,c.title,c.comparison_date,c.status,c.department,c.issued_at,
     i.line_no,i.item_code,i.description,i.quantity,i.unit,
     case when c.status='approved' then award.net_unit_price_sar else best.net_unit_price_sar end net_unit_price_sar,
     case when c.status='approved' then array[award.supplier_name] else best.supplier_names end supplier_names
   from visible c
   join budget_v2.pricing_items i on i.comparison_id=c.id
   left join lateral (
     select o.net_unit_price_sar, array_agg(distinct s.supplier_name_snapshot order by s.supplier_name_snapshot) supplier_names
     from budget_v2.pricing_offers o
     join budget_v2.pricing_comparison_suppliers s on s.id=o.comparison_supplier_id and s.comparison_id=c.id
     where c.status<>'approved' and o.comparison_id=c.id and o.item_id=i.id
       and o.net_unit_price_sar>=0
     group by o.net_unit_price_sar
     order by o.net_unit_price_sar
     limit 1
   ) best on true
   left join lateral (
     select o.net_unit_price_sar, s.supplier_name_snapshot supplier_name
     from budget_v2.pricing_awards a
     join budget_v2.pricing_offers o on o.id=a.offer_id and o.comparison_id=c.id and o.item_id=i.id
     join budget_v2.pricing_comparison_suppliers s on s.id=o.comparison_supplier_id and s.comparison_id=c.id
     where c.status='approved' and a.comparison_id=c.id and a.item_id=i.id and o.net_unit_price_sar>=0
   ) award on true
   where (case when c.status='approved' then award.net_unit_price_sar else best.net_unit_price_sar end) is not null
     and (c.status not in ('approved','pending_approval') or c.purchasing_decisions is null or exists(
       select 1 from jsonb_array_elements(c.purchasing_decisions) decision
       where decision->>'item_id'=i.id::text and decision->>'decision'='accepted'
     ))
 )
 select jsonb_build_object(
  'in_pricing',coalesce(jsonb_agg(to_jsonb(m)||jsonb_build_object('line_total_sar',round(m.net_unit_price_sar*m.quantity,2))
   order by m.comparison_date desc,m.comparison_id desc,m.line_no) filter(where m.status<>'approved'),'[]'::jsonb),
  'approved',coalesce(jsonb_agg(to_jsonb(m)||jsonb_build_object('line_total_sar',round(m.net_unit_price_sar*m.quantity,2))
   order by m.comparison_date desc,m.comparison_id desc,m.line_no) filter(where m.status='approved'),'[]'::jsonb))
 into result from materials m;
 return result;
end
$fn$;
revoke all on function public.budget_v2_pricing_materials_for_customer_po(bigint) from public, anon;
grant execute on function public.budget_v2_pricing_materials_for_customer_po(bigint) to authenticated;

create or replace function public.budget_v2_pricing_close_as_rejected(p_comparison_id bigint,p_submitted_at timestamptz,p_reason text)
returns jsonb language plpgsql security definer set search_path to '' as $fn$
declare c budget_v2.pricing_comparisons%rowtype; why text:=btrim(coalesce(p_reason,''));
begin
 if why='' or length(why)>1000 then raise exception 'Enter a close reason (1 to 1000 characters)';end if;
 select * into c from budget_v2.pricing_comparisons where id=p_comparison_id for update;
 if c.id is null or auth.uid() is distinct from c.created_by or not exists(
   select 1 from budget_v2.members m join budget_v2.pricing_members p using(user_id)
   where m.user_id=auth.uid() and m.active and p.active and (p.can_edit or m.system_admin)
 ) or not budget_v2.can_access_pricing_department(c.department_id,'edit') then
   raise exception 'Only the comparison creator with edit access can close it' using errcode='42501';
 end if;
 if c.status is distinct from 'returned' or c.submitted_at is distinct from p_submitted_at then
   raise exception 'This comparison is no longer returned. Refresh before closing it';
 end if;
 update budget_v2.pricing_comparisons set status='rejected',updated_at=now() where id=c.id;
 insert into budget_v2.pricing_audit_log(actor,entity_type,entity_id,action,details)
 values(auth.uid(),'comparison',c.id,'pricing_creator_closed_rejected',jsonb_build_object('reason',why,'submitted_at',c.submitted_at));
 return jsonb_build_object('id',c.id,'status','rejected');
end
$fn$;
revoke all on function public.budget_v2_pricing_close_as_rejected(bigint,timestamptz,text) from public, anon;
grant execute on function public.budget_v2_pricing_close_as_rejected(bigint,timestamptz,text) to authenticated;
