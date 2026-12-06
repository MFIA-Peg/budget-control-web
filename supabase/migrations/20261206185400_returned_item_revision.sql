-- Retry a single returned route without resetting the rest of the comparison.
create function budget_v2.pricing_returned_first_stage(c budget_v2.pricing_comparisons)
returns text language sql stable set search_path='' as $first$
 select case
  when exists(select 1 from budget_v2.orders o where o.id=c.target_order_id and o.project_id=c.project_id
    and o.project_manager_id is not null) then 'project'
  else 'purchasing' end
$first$;
revoke all on function budget_v2.pricing_returned_first_stage(budget_v2.pricing_comparisons) from public,anon,authenticated;

create function budget_v2.pricing_returned_offer_snapshot(p_comparison bigint,p_item bigint)
returns jsonb language sql stable set search_path='' as $snapshot$
 select coalesce(jsonb_agg(jsonb_build_object('offer_id',o.id,
  'supplier',s.supplier_name_snapshot,'gross',o.gross_unit_price_sar,'discount',o.discount_percent,
  'note',o.price_note,'alternative',o.alternative_description,'alternative_key',o.alternative_key) order by s.sort_order,o.id),'[]'::jsonb)
 from budget_v2.pricing_offers o join budget_v2.pricing_comparison_suppliers s
  on s.id=o.comparison_supplier_id and s.comparison_id=o.comparison_id
 where o.comparison_id=p_comparison and o.item_id=p_item
$snapshot$;
revoke all on function budget_v2.pricing_returned_offer_snapshot(bigint,bigint) from public,anon,authenticated;

create function public.budget_v2_pricing_returned_item_revision(p_item_id bigint,p_version integer,p_action text,p_payload jsonb default null,p_recipient uuid default null)
returns jsonb language plpgsql security definer set search_path='' as $revise$
<<revision>>
declare actor uuid:=auth.uid(); c budget_v2.pricing_comparisons%rowtype; r budget_v2.pricing_line_routes%rowtype;
 i budget_v2.pricing_items%rowtype; dest text; candidates jsonb; quotes jsonb; prior_quotes jsonb; next_quotes jsonb;
 item_code text; specification text; unit_value text; quantity_value numeric; note text;
 supplier_name text; supplier_master bigint; comparison_supplier bigint; row_data jsonb; ordinal integer; input_key text;
 price_value numeric; discount_value numeric; alternative text; alternative_key uuid; price_note text;
 item_changes jsonb; supplier_changes jsonb; price_changes jsonb; previous_quote_id bigint; used_ids bigint[]:='{}';
begin
 if p_action is distinct from 'load' and p_action is distinct from 'resubmit' then raise exception 'Invalid returned item action';end if;
 select c0.* into c from budget_v2.pricing_comparisons c0 join budget_v2.pricing_line_routes r0 on r0.comparison_id=c0.id
  where r0.item_id=p_item_id for update of c0;
 select * into r from budget_v2.pricing_line_routes where item_id=p_item_id for update;
 if actor is null or c.created_by is distinct from actor or c.status is distinct from 'line_workflow'
  or c.target_order_id is null or c.is_preliminary or r.stage is distinct from 'creator'
  or not coalesce(budget_v2.pricing_line_can_act(actor,r.item_id,'creator',c.project_id,c.department_id,c.created_by,r.finance_actor),false)
 then raise exception 'Only the comparison creator can edit a returned item' using errcode='42501';end if;
 if r.position_version is distinct from p_version then raise exception 'This item changed. Refresh your queue.';end if;
 select * into strict i from budget_v2.pricing_items where id=p_item_id and comparison_id=c.id;
 dest:=budget_v2.pricing_returned_first_stage(c);
 select coalesce(jsonb_agg(jsonb_build_object('id',m.user_id,'name',m.display_name) order by m.display_name,m.user_id),'[]'::jsonb)
  into candidates from budget_v2.members m
  where budget_v2.pricing_initial_recipient(c,dest,m.user_id,actor)
   and (dest<>'project' or budget_v2.project_manager_assigned_order(m.user_id,c.target_order_id,c.project_id));
 prior_quotes:=budget_v2.pricing_returned_offer_snapshot(c.id,i.id);
 if p_action='load' then
  return jsonb_build_object('stage',dest,'recipients',candidates,'offers',prior_quotes);
 end if;
 if p_recipient is null or not exists (select 1 from jsonb_array_elements(candidates) x where x->>'id'=p_recipient::text)
 then raise exception 'Select an eligible reviewer for the first stage' using errcode='42501';end if;
 if jsonb_typeof(p_payload) is distinct from 'object' or octet_length(p_payload::text)>500000 then raise exception 'Invalid item revision';end if;
 item_code:=nullif(btrim(p_payload->>'code'),'');specification:=nullif(btrim(p_payload->>'description'),'');
 unit_value:=nullif(btrim(p_payload->>'unit'),'');note:=nullif(btrim(p_payload->>'comment'),'');
 if specification is null or length(specification)>1000 or length(item_code)>150
  or unit_value is null or length(unit_value)>50 or note is null or length(note)>2000
 then raise exception 'Enter valid item details and a comment before resending';end if;
 if coalesce(p_payload->>'quantity','') !~ '^[0-9]{1,12}([.][0-9]{1,3})?$' or (p_payload->>'quantity')::numeric<=0
 then raise exception 'Enter a positive quantity, up to three decimals';end if;
 quantity_value:=(p_payload->>'quantity')::numeric;
 quotes:=p_payload->'offers';
 if jsonb_typeof(quotes) is distinct from 'array' then raise exception 'Enter at least one supplier quote';end if;
 if jsonb_array_length(quotes) not between 1 and 100 then raise exception 'Enter between one and 100 supplier quotes';end if;

 -- Confirm genuinely new catalog records without ever changing another line's identity.
 item_changes:=case when (item_code,specification) is distinct from (i.item_code,i.description)
  then jsonb_build_array(jsonb_build_object('item_code',item_code,'description',specification,'unit',unit_value,
   'confirm_master_new',p_payload->'confirm_item_new')) else '[]'::jsonb end;
 select coalesce(jsonb_agg(jsonb_build_object('name',x->>'supplier','confirm_master_new',x->'confirm_supplier_new')),'[]'::jsonb)
  into supplier_changes from jsonb_array_elements(quotes) x;
 perform budget_v2.pricing_reconcile_shared_masters(jsonb_build_object('items',item_changes,'suppliers',supplier_changes));

 -- This lock and every write below are limited to the returned item (apart from adding new supplier participants).
 if r.selected_offer_id is not null or exists(select 1 from budget_v2.pricing_awards a where a.comparison_id=c.id and a.item_id=i.id) then
  raise exception 'This returned line still has an active award. Refresh and contact the administrator.';
 end if;
 update budget_v2.pricing_items set item_code=revision.item_code,description=specification,unit=unit_value,
  quantity=quantity_value,updated_at=now() where id=i.id and comparison_id=c.id;
 for row_data,ordinal in select value,ordinality::int from jsonb_array_elements(quotes) with ordinality loop
  supplier_name:=nullif(btrim(row_data->>'supplier'),'');
  select s.id,s.name into strict supplier_master,supplier_name from budget_v2.pricing_suppliers s
   where s.is_active and lower(btrim(s.name))=lower(supplier_name);
  select s.id into comparison_supplier from budget_v2.pricing_comparison_suppliers s where s.comparison_id=c.id and s.supplier_id=supplier_master;
  if comparison_supplier is null then
   insert into budget_v2.pricing_comparison_suppliers(comparison_id,supplier_id,sort_order,supplier_name_snapshot)
   select c.id,supplier_master,coalesce(max(s.sort_order),0)+1,supplier_name from budget_v2.pricing_comparison_suppliers s where s.comparison_id=c.id
   returning id into comparison_supplier;
  end if;
  if coalesce(row_data->>'gross','') !~ '^[0-9]{1,13}([.][0-9]{1,2})?$'
    or coalesce(row_data->>'discount','0') !~ '^[0-9]{1,3}([.][0-9]{1,2})?$'
  then raise exception 'Enter a valid price and discount for supplier quote %',ordinal;end if;
  price_value:=(row_data->>'gross')::numeric;discount_value:=coalesce((row_data->>'discount')::numeric,0);
  alternative:=nullif(btrim(row_data->>'alternative'),'');price_note:=nullif(btrim(row_data->>'note'),'');
  if discount_value>100 or length(alternative)>400 or length(price_note)>600 then raise exception 'Check the discount or text length for supplier quote %',ordinal;end if;
  input_key:=nullif(btrim(row_data->>'alternative_key'),'');
  alternative_key:=null;
  if alternative is not null then
   if input_key is null then
    select o.alternative_key into alternative_key from budget_v2.pricing_offers o where o.comparison_id=c.id and o.item_id=i.id
     and o.alternative_description=alternative and o.id=any(used_ids) order by o.id limit 1;
    alternative_key:=coalesce(alternative_key,gen_random_uuid());
   else
    if input_key !~* '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$' then raise exception 'Invalid alternative key';end if;
    alternative_key:=input_key::uuid;
   end if;
   if exists(select 1 from budget_v2.pricing_offers o where o.comparison_id=c.id and o.item_id=i.id
    and o.alternative_key=revision.alternative_key and o.alternative_description is distinct from alternative and o.id=any(used_ids))
   then raise exception 'Quotes on the same alternative must use the same specifications';end if;
  end if;
  select o.id into previous_quote_id from budget_v2.pricing_offers o where o.comparison_id=c.id and o.item_id=i.id
   and o.comparison_supplier_id=comparison_supplier and o.alternative_key is not distinct from revision.alternative_key;
  if previous_quote_id=any(used_ids) then raise exception 'A supplier can quote each item or alternative only once';end if;
  if previous_quote_id is null then
   insert into budget_v2.pricing_offers(comparison_id,item_id,comparison_supplier_id,gross_unit_price_sar,discount_percent,created_by,alternative_description,price_note,alternative_key)
    values(c.id,i.id,comparison_supplier,price_value,discount_value,actor,alternative,price_note,alternative_key) returning id into previous_quote_id;
  else
   update budget_v2.pricing_offers set gross_unit_price_sar=price_value,discount_percent=discount_value,alternative_description=alternative,
    price_note=revision.price_note,updated_at=now() where id=previous_quote_id and item_id=i.id;
  end if;
  used_ids:=array_append(used_ids,previous_quote_id);
 end loop;
 delete from budget_v2.pricing_offers o where o.comparison_id=c.id and o.item_id=i.id and not (o.id=any(used_ids));
 next_quotes:=budget_v2.pricing_returned_offer_snapshot(c.id,i.id);
 select coalesce(jsonb_agg(jsonb_build_object('offer_id',coalesce(old->'offer_id',fresh->'offer_id'),'from',old->'gross','to',fresh->'gross')),'[]'::jsonb)
  into price_changes from jsonb_array_elements(prior_quotes) old full join jsonb_array_elements(next_quotes) fresh
   on old->'offer_id'=fresh->'offer_id' where (old->'gross',old->'discount') is distinct from (fresh->'gross',fresh->'discount');
 update budget_v2.pricing_line_routes set stage=dest,recipient_id=p_recipient,resume_stage=null,finance_actor=null,
  selected_offer_id=null,po_reference=null,position_version=position_version+1,updated_at=now() where item_id=i.id;
 insert into budget_v2.pricing_line_route_events(item_id,actor_id,action,from_stage,to_stage,comment,event_data)
 values(i.id,actor,'resubmit','creator',dest,note,jsonb_build_object('recipient_id',p_recipient,
  'prior_specification',i.description,'specification',specification,'prior_code',i.item_code,'code',item_code,
  'prior_quantity',i.quantity,'quantity',quantity_value,'prior_unit',i.unit,'unit',unit_value,
  'prior_offers',prior_quotes,'offers',next_quotes,'revised_prices',price_changes));
 update budget_v2.pricing_comparisons set updated_at=now() where id=c.id;
 return jsonb_build_object('stage',dest);
end
$revise$;
revoke all on function public.budget_v2_pricing_returned_item_revision(bigint,integer,text,jsonb,uuid) from public,anon;
grant execute on function public.budget_v2_pricing_returned_item_revision(bigint,integer,text,jsonb,uuid) to authenticated;

-- History remains available; only events in the current review cycle affect separation.
CREATE OR REPLACE FUNCTION budget_v2.pricing_line_can_act(p_user uuid, p_item bigint, p_stage text, p_project bigint, p_department bigint, p_creator uuid, p_finance_actor uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 select budget_v2.pricing_line_role(p_user,p_stage,p_project,p_department,p_creator)
 and (p_stage<>'finance' or p_user<>p_creator or overlap.allowed)
 and (p_stage<>'project' or budget_v2.pricing_workflow_supervisor(p_user) or exists(
  select 1 from budget_v2.pricing_items i join budget_v2.pricing_comparisons c on c.id=i.comparison_id
  where i.id=p_item and budget_v2.project_manager_assigned_order(p_user,c.target_order_id,c.project_id)
 ))
 and not exists (
  select 1 from budget_v2.pricing_line_routes route
  where route.item_id=p_item and route.stage=p_stage and route.recipient_id is not null
    and route.recipient_id is distinct from p_user
 )
 and (p_stage<>'issue' or p_finance_actor is distinct from p_user)
 and not exists (
  select 1 from budget_v2.pricing_line_route_events e
  where e.item_id=p_item and e.actor_id=p_user
   and (p_stage='creator' or e.id>coalesce((select max(restart.id) from budget_v2.pricing_line_route_events restart
    where restart.item_id=p_item and restart.from_stage='creator' and restart.action='resubmit'),0))
   and (
   (p_stage='finance' and not overlap.allowed and e.from_stage in ('project','purchasing'))
   or (budget_v2.pricing_workflow_supervisor(p_user) and case p_stage
    when 'creator' then p_user<>p_creator and e.from_stage in ('project','purchasing','finance','issue')
    when 'project' then e.action='sent' or e.from_stage in ('creator','finance','issue')
    when 'purchasing' then e.action='sent' or e.from_stage in ('creator','finance','issue')
    when 'finance' then e.from_stage='issue' or (not overlap.allowed and (e.action='sent' or e.from_stage='creator'))
    when 'issue' then e.action='sent' or e.from_stage in ('creator','project','purchasing','finance')
    else false end)
  )
 )
 from (select case when p_stage='finance' and budget_v2.pricing_finance_overlap_granted(p_user) then exists (
  select 1 from budget_v2.pricing_items i join budget_v2.pricing_comparisons c on c.id=i.comparison_id
  where i.id=p_item and c.target_order_id is not null and not c.is_preliminary
 ) else false end as allowed) overlap;
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_line_advance_for_review(p_item_id bigint, p_version integer, p_action text, p_comment text, p_recipient uuid, p_destination text, p_offer_id bigint DEFAULT NULL::bigint, p_po_reference text DEFAULT NULL::text, p_description text DEFAULT NULL::text, p_revised_prices jsonb DEFAULT '[]'::jsonb)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare c budget_v2.pricing_comparisons%rowtype; r budget_v2.pricing_line_routes%rowtype;
 next_stage text; resume text; note text:=nullif(btrim(p_comment),''); item_description text;
 previous_description text; revised jsonb; offer_before numeric; price_changes jsonb:='[]';
begin
 select c0.* into c from budget_v2.pricing_comparisons c0
 join budget_v2.pricing_line_routes r0 on r0.comparison_id=c0.id
 where r0.item_id=p_item_id for update of c0;
 select * into r from budget_v2.pricing_line_routes where item_id=p_item_id for update;
 if c.status is distinct from 'line_workflow' or r.position_version is distinct from p_version
  then raise exception 'This line changed. Refresh your queue'; end if;
 if not budget_v2.pricing_line_can_act(auth.uid(),p_item_id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor)
  then raise exception 'Your current role or an earlier action prevents this movement' using errcode='42501'; end if;
 if p_action='resubmit' and r.stage='creator' then
  raise exception 'Open Edit Returned Item to revise and restart this item from its first review stage.';
 end if;
 if note is null then raise exception 'Enter a recommendation or reason for this movement'; end if;
 if p_action='accept' and r.stage in ('project','purchasing','finance') and not exists (
  select 1 from budget_v2.pricing_offers o
  where o.id=p_offer_id and o.comparison_id=c.id and o.item_id=p_item_id and o.net_unit_price_sar is not null
 ) then raise exception 'Select a quoted offer for this line'; end if;
 resume:=case when r.stage='issue' then 'finance' else r.stage end;
 case
  when p_action='return' and r.stage in ('project','purchasing','finance','issue') then next_stage:='creator';
  when p_action='accept' and r.stage='project' then next_stage:='purchasing';
  when p_action='accept' and r.stage='purchasing' then next_stage:='finance';
  when p_action='accept' and r.stage='finance' then
   next_stage:='issue';
  when p_action='issue' and r.stage='issue' then
   if length(btrim(coalesce(p_po_reference,''))) not between 1 and 100
    then raise exception 'Enter the issued supplier PO reference'; end if;
   next_stage:='completed';
  when p_action='resubmit' and r.stage='creator' then
   item_description:=nullif(btrim(p_description),'');
   if item_description is null then raise exception 'Enter the revised specification'; end if;
   next_stage:=r.resume_stage;
  else raise exception 'This action is unavailable for the current stage';
 end case;
 if p_destination is not null and p_destination is distinct from next_stage then
  if p_action='accept' and r.stage='project' and p_destination='finance' then
   next_stage:='finance';
  else
   raise exception 'This destination is unavailable for the current review stage';
  end if;
 end if;
 if p_destination is not null and p_recipient is null then
  raise exception 'Select an eligible recipient for the next stage';
 end if;
 if p_recipient is not null and (
  next_stage not in ('project','purchasing','finance','issue')
  or not budget_v2.pricing_next_recipient(c,r,next_stage,p_recipient,auth.uid())
 ) then raise exception 'Select an eligible recipient for the next stage' using errcode='42501'; end if;
 if next_stage not in ('creator','completed') and not exists (
  select 1 from budget_v2.members m where m.active
  and budget_v2.pricing_line_can_act(m.user_id,p_item_id,next_stage,c.project_id,c.department_id,c.created_by,
    case when next_stage='issue' then auth.uid() else r.finance_actor end)
  and (m.user_id<>auth.uid() or (next_stage<>'finance' and r.stage<>'creator')
    or (next_stage='finance' and c.target_order_id is not null and not c.is_preliminary
      and budget_v2.pricing_finance_overlap_granted(m.user_id)))
 ) then raise exception 'Assign an eligible user to the next stage before proceeding'; end if;
 if p_action='resubmit' then
  select description into previous_description from budget_v2.pricing_items where id=p_item_id;
  update budget_v2.pricing_items set description=item_description,updated_at=now() where id=p_item_id;
  for revised in select value from jsonb_array_elements(coalesce(p_revised_prices,'[]')) loop
   select gross_unit_price_sar into offer_before from budget_v2.pricing_offers
   where id=(revised->>'id')::bigint and comparison_id=c.id and item_id=p_item_id for update;
   if not found or nullif(revised->>'price','') is null or revised->>'price' !~ '^[0-9]+([.][0-9]{1,2})?$'
    then raise exception 'Enter a valid gross unit price for an offer on this line'; end if;
   if offer_before is distinct from (revised->>'price')::numeric then
    update budget_v2.pricing_offers set gross_unit_price_sar=(revised->>'price')::numeric
    where id=(revised->>'id')::bigint and comparison_id=c.id and item_id=p_item_id;
    price_changes:=price_changes||jsonb_build_array(jsonb_build_object(
     'offer_id',(revised->>'id')::bigint,'from',offer_before,'to',(revised->>'price')::numeric));
   end if;
  end loop;
 end if;
 if next_stage in ('issue','creator') then
  delete from budget_v2.pricing_awards where comparison_id=c.id and item_id=p_item_id;
 end if;
 if next_stage='issue' then
  insert into budget_v2.pricing_awards(comparison_id,item_id,offer_id,selected_by,reason)
  values(c.id,p_item_id,p_offer_id,auth.uid(),note);
 end if;
 update budget_v2.pricing_line_routes set stage=next_stage,recipient_id=p_recipient,
  resume_stage=case when next_stage='creator' then resume end,
  position_version=position_version+1,updated_at=now(),
  selected_offer_id=case when r.stage='finance' and next_stage='issue' then p_offer_id
   when next_stage='creator' then null else selected_offer_id end,
  finance_actor=case when r.stage='finance' and next_stage='issue' then auth.uid()
   when next_stage='creator' then null else finance_actor end,
  po_reference=case when next_stage='completed' then btrim(p_po_reference) else po_reference end
 where item_id=p_item_id;
 insert into budget_v2.pricing_line_route_events(item_id,actor_id,action,from_stage,to_stage,comment,event_data)
 values(p_item_id,auth.uid(),p_action,r.stage,next_stage,note,jsonb_strip_nulls(jsonb_build_object(
  'recipient_id',p_recipient,'prior_specification',previous_description,'specification',item_description,
  'revised_prices',case when price_changes<>'[]'::jsonb then price_changes end,
  'offer_id',case when p_action='accept' and r.stage in ('project','purchasing','finance') then p_offer_id end,
  'po_reference',case when next_stage='completed' then btrim(p_po_reference) end)));
 if not exists(select 1 from budget_v2.pricing_line_routes where comparison_id=c.id and stage<>'completed') then
  update budget_v2.pricing_comparisons set status='approved',approved_by=r.finance_actor,
   approved_at=now(),final_decision='approved',updated_at=now() where id=c.id;
 end if;
 return next_stage;
end
$function$;

notify pgrst,'reload schema';
