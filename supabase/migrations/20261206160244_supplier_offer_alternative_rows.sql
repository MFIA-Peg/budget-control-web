-- Group quoted alternatives into logical rows within one requested item.
-- Backfill each v33 alternative independently; equal text does not establish
-- that quotes from two suppliers represent the same alternative.
alter table budget_v2.pricing_offers add column alternative_key uuid;
update budget_v2.pricing_offers set alternative_key=gen_random_uuid()
 where alternative_description is not null;
alter table budget_v2.pricing_offers
 add constraint pricing_offers_alternative_key_required check (
  (alternative_description is null) = (alternative_key is null)
 );
create unique index pricing_offers_alternative_row_unique on budget_v2.pricing_offers
 (comparison_id,item_id,comparison_supplier_id,alternative_key) where alternative_key is not null;
drop index budget_v2.pricing_offers_alternative_unique;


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
   insert into budget_v2.pricing_offers(comparison_id,item_id,comparison_supplier_id,gross_unit_price_sar,discount_percent,created_by,alternative_description,price_note,alternative_key)
   values(v_id,v_item_id,v_csid,(v_offer->>'gross_unit_price_sar')::numeric,coalesce(nullif(v_offer->>'discount_percent','')::numeric,0),v_user,v_alternative,v_price_note,v_alternative_key)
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
 insert into budget_v2.pricing_audit_log(actor,entity_type,entity_id,action,details)
 values(v_user,'comparison',v_id,case when p_submit then 'submitted' else 'created' end,
  jsonb_build_object('comparison_no',v_no,'item_count',v_item_no,'supplier_count',v_supplier_count));
 return jsonb_build_object('id',v_id,'comparison_no',v_no,'status',case when p_submit then 'submitted' else 'draft' end);
end;
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_get_report_unscoped(p_comparison_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$declare v jsonb;begin
 if not exists(select 1 from budget_v2.pricing_members where user_id=auth.uid() and active and can_read) then raise exception 'Read permission required';end if;
 select jsonb_build_object('id',c.id,'project_id',c.project_id,'comparison_no',c.comparison_no,'title',c.title,'comparison_date',c.comparison_date,'status',c.status,'notes',c.notes,'created_by_name',coalesce(m.display_name,u.email),'approved_at',c.approved_at,
 'suppliers',(select coalesce(jsonb_agg(jsonb_build_object('id',cs.id,'name',cs.supplier_name_snapshot,'payment_terms',cs.payment_terms) order by cs.sort_order),'[]'::jsonb) from budget_v2.pricing_comparison_suppliers cs where cs.comparison_id=c.id),
 'items',(select coalesce(jsonb_agg(jsonb_build_object('id',i.id,'line_no',i.line_no,'item_code',i.item_code,'description',i.description,'quantity',i.quantity,'unit',i.unit,'selected_offer_id',(select a.offer_id from budget_v2.pricing_awards a where a.comparison_id=i.comparison_id and a.item_id=i.id),'selected_supplier_id',(select o.comparison_supplier_id from budget_v2.pricing_awards a join budget_v2.pricing_offers o on o.id=a.offer_id where a.comparison_id=i.comparison_id and a.item_id=i.id),
 'offers',(select coalesce(jsonb_agg(jsonb_build_object('id',o.id,'alternative_key',o.alternative_key,'alternative_description',o.alternative_description,'price_note',o.price_note,'supplier_id',cs.id,'supplier_name',cs.supplier_name_snapshot,'gross_unit_price_sar',o.gross_unit_price_sar,'discount_percent',o.discount_percent,'net_unit_price_sar',o.net_unit_price_sar,'line_total_sar',case when o.id is null then null else round(o.net_unit_price_sar*i.quantity,2) end) order by (o.alternative_key is not null),case when o.alternative_key is null then cs.sort_order end,o.id,cs.sort_order),'[]'::jsonb) from budget_v2.pricing_comparison_suppliers cs left join budget_v2.pricing_offers o on o.comparison_id=i.comparison_id and o.item_id=i.id and o.comparison_supplier_id=cs.id where cs.comparison_id=i.comparison_id)
 ) order by i.line_no),'[]'::jsonb) from budget_v2.pricing_items i where i.comparison_id=c.id))
 into v from budget_v2.pricing_comparisons c join auth.users u on u.id=c.created_by left join budget_v2.members m on m.user_id=c.created_by where c.id=p_comparison_id;
 if v is null then raise exception 'Comparison not found';end if;return v;
end$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_get_editable_unscoped(p_comparison_id bigint)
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
 'offers',(select coalesce(jsonb_agg(jsonb_build_object('supplier_index',cs.sort_order-1,'gross_unit_price_sar',o.gross_unit_price_sar,'discount_percent',o.discount_percent,'alternative_key',o.alternative_key,'alternative_description',o.alternative_description,'price_note',o.price_note) order by (o.alternative_key is not null),case when o.alternative_key is null then cs.sort_order end,o.id,cs.sort_order),'[]'::jsonb) from budget_v2.pricing_offers o join budget_v2.pricing_comparison_suppliers cs on cs.id=o.comparison_supplier_id where o.comparison_id=i.comparison_id and o.item_id=i.id)
 ) order by i.line_no),'[]'::jsonb) from budget_v2.pricing_items i where i.comparison_id=c.id))
 into j from budget_v2.pricing_comparisons c where c.id=p_comparison_id and c.created_by=auth.uid() and c.status in('draft','returned');
 if j is null then raise exception 'Comparison not found or is not editable';end if;return j;
end$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_line_inbox()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select coalesce(jsonb_agg(jsonb_build_object(
  'item_id',i.id,'line',i.line_no,'code',i.item_code,'description',
  case when r.stage='project' and exists(
   select 1 from budget_v2.pricing_comparison_suppliers s where s.comparison_id=c.id
    and nullif(btrim(s.supplier_name_snapshot),'') is not null
    and strpos(lower(i.description),lower(btrim(s.supplier_name_snapshot)))>0
  ) then 'Description withheld for blind review' else i.description end,
  'quantity',i.quantity,'unit',i.unit,'comparison',c.comparison_no,'comparison_id',c.id,
  'stage',r.stage,'resume_stage',r.resume_stage,'version',r.position_version,'can_act',permission.can_act,
  'po_reference',case when access.supervisor then r.po_reference end,
  'offers',case when r.stage in ('purchasing','finance','issue','creator','completed') then (
   select coalesce(jsonb_agg(jsonb_build_object('id',o.id,'supplier',s.supplier_name_snapshot,
    'unit_price',o.net_unit_price_sar,'gross_unit_price',o.gross_unit_price_sar,
    'payment_terms',s.payment_terms,'alternative_key',o.alternative_key,'alternative_description',o.alternative_description,'price_note',o.price_note) order by (o.alternative_key is not null),case when o.alternative_key is null then s.sort_order end,o.id,s.sort_order),'[]')
   from budget_v2.pricing_offers o join budget_v2.pricing_comparison_suppliers s
    on s.id=o.comparison_supplier_id and s.comparison_id=c.id
   where o.comparison_id=c.id and o.item_id=i.id
    and (r.stage not in ('issue','completed') or o.id=r.selected_offer_id)
  ) when r.stage='project' then (
   select coalesce(jsonb_agg(jsonb_build_object('id',o.id,'supplier','Supplier '||a.ordinal,
    'unit_price',o.net_unit_price_sar,'alternative_key',o.alternative_key,'alternative_description',budget_v2.pricing_blind_alternative(c.id,o.alternative_description)) order by (o.alternative_key is not null),case when o.alternative_key is null then a.ordinal end,o.id,a.ordinal),'[]')
   from (select s.id,row_number() over(order by md5(c.id::text||':'||auth.uid()::text||':'||s.id::text)) as ordinal
    from budget_v2.pricing_comparison_suppliers s where s.comparison_id=c.id) a
   join budget_v2.pricing_offers o on o.comparison_supplier_id=a.id
   where o.comparison_id=c.id and o.item_id=i.id
  ) else '[]'::jsonb end,
  'history',(select coalesce(jsonb_agg(jsonb_build_object('stage',e.from_stage,'next_stage',e.to_stage,
   'action',e.action,'recommended_offer_id',case when r.stage<>'project' then e.event_data->'offer_id' end,'comment',case when not access.supervisor and r.stage='project' and e.from_stage is distinct from 'project'
    then null else e.comment end,'date',e.recorded_at,
   'actor',case when access.supervisor then m.display_name end,
   'reference',case when access.supervisor then e.event_data->>'po_reference' end) order by e.id),'[]')
   from budget_v2.pricing_line_route_events e left join budget_v2.members m on m.user_id=e.actor_id where e.item_id=i.id)
 ) order by c.comparison_no,i.line_no),'[]')
 from budget_v2.pricing_line_routes r join budget_v2.pricing_items i on i.id=r.item_id
 join budget_v2.pricing_comparisons c on c.id=r.comparison_id
 cross join (select budget_v2.pricing_workflow_supervisor(auth.uid()) as supervisor) access
 cross join lateral (select budget_v2.pricing_line_can_act(auth.uid(),i.id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor) as can_act) permission
 where access.supervisor or permission.can_act
$function$;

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
  )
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
        'id',o.id,'supplier',a.ordinal,'unit_price',o.net_unit_price_sar,
        'alternative_key',o.alternative_key,'alternative_description',budget_v2.pricing_blind_alternative(t.id,o.alternative_description),
        'line_total',round(o.net_unit_price_sar*i.quantity,2)
      ) order by (o.alternative_key is not null),case when o.alternative_key is null then a.ordinal end,o.id,a.ordinal),'[]')
      from aliases a join budget_v2.pricing_offers o on o.comparison_supplier_id=a.id
      where o.comparison_id=t.id and o.item_id=i.id)
    ) order by i.line_no),'[]')
    from budget_v2.pricing_items i where i.comparison_id=t.id)
  ) into report from target t;
  if report is null then raise exception 'Comparison is unavailable for this project' using errcode='42501'; end if;
  return report;
end
$function$;

notify pgrst,'reload schema';
