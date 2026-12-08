-- Standard comparisons: technical review is optional; commercial review is mandatory.
-- No existing submissions or decisions are moved by this migration.
CREATE OR REPLACE FUNCTION budget_v2.pricing_returned_first_stage(c budget_v2.pricing_comparisons)
 RETURNS text
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 select coalesce((
  select e.to_stage from budget_v2.pricing_line_route_events e
  join budget_v2.pricing_items i on i.id=e.item_id
  where i.comparison_id=c.id and e.action='sent' and e.from_stage is null
    and e.to_stage in ('project','purchasing')
  order by e.id limit 1
 ),case
  when exists(select 1 from budget_v2.orders o where o.id=c.target_order_id and o.project_id=c.project_id
    and o.project_manager_id is not null) then 'project'
  else 'purchasing' end)
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_line_dispatch_options(p_comparison_id bigint)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select coalesce(jsonb_agg(route.stage order by route.position),'[]')
 from budget_v2.pricing_comparisons c
 cross join (values ('project',1),('purchasing',2)) route(stage,position)
 where c.id=p_comparison_id and c.status in ('draft','returned') and c.target_order_id is not null
   and budget_v2.pricing_line_role(auth.uid(),'creator',c.project_id,c.department_id,c.created_by)
   and exists(select 1 from budget_v2.members m
    where budget_v2.pricing_initial_recipient(c,route.stage,m.user_id,auth.uid())
      and (route.stage<>'project' or budget_v2.project_manager_assigned_order(m.user_id,c.target_order_id,c.project_id)))
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_line_dispatch_to(p_comparison_id bigint, p_destination text, p_comment text, p_recipient uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare c budget_v2.pricing_comparisons%rowtype;
begin
 select * into c from budget_v2.pricing_comparisons where id=p_comparison_id for update;
 if not found or c.status not in ('draft','returned') or c.target_order_id is null
  or not budget_v2.pricing_line_role(auth.uid(),'creator',c.project_id,c.department_id,c.created_by)
  then raise exception 'Only an authorized user can send an editable Client Purchase Request comparison' using errcode='42501'; end if;
 if p_destination is null or not (public.budget_v2_pricing_line_dispatch_options(c.id) ? p_destination)
  then raise exception 'Select an available review destination'; end if;
 if p_recipient is null or not budget_v2.pricing_initial_recipient(c,p_destination,p_recipient,auth.uid())
  or (p_destination='project' and not budget_v2.project_manager_assigned_order(p_recipient,c.target_order_id,c.project_id))
  then raise exception 'Select an eligible recipient for this comparison' using errcode='42501'; end if;
 if not exists(select 1 from budget_v2.pricing_items i where i.comparison_id=c.id)
  or exists(select 1 from budget_v2.pricing_items i where i.comparison_id=c.id
   and not exists(select 1 from budget_v2.pricing_offers o where o.comparison_id=c.id and o.item_id=i.id))
  then raise exception 'Every item must have at least one offer'; end if;
 insert into budget_v2.pricing_line_routes(item_id,comparison_id,stage,recipient_id)
 select id,c.id,p_destination,p_recipient from budget_v2.pricing_items where comparison_id=c.id;
 delete from budget_v2.pricing_awards where comparison_id=c.id;
 insert into budget_v2.pricing_line_route_events(item_id,actor_id,action,to_stage,comment,event_data)
 select item_id,auth.uid(),'sent',stage,coalesce(nullif(btrim(p_comment),''),'Sent for review'),jsonb_strip_nulls(jsonb_build_object('recipient_id',p_recipient))
 from budget_v2.pricing_line_routes where comparison_id=c.id;
 update budget_v2.pricing_comparisons set status='line_workflow',submitted_at=now(),updated_at=now() where id=c.id;
end
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_line_review_recipients(p_item_id bigint, p_version integer, p_destination text)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select coalesce(jsonb_agg(jsonb_build_object('id',m.user_id,'name',m.display_name) order by m.display_name,m.user_id),'[]')
 from budget_v2.pricing_line_routes r
 join budget_v2.pricing_comparisons c on c.id=r.comparison_id
 cross join lateral (select case r.stage when 'creator' then budget_v2.pricing_returned_first_stage(c) when 'project' then 'purchasing'
   when 'purchasing' then 'finance' when 'finance' then 'issue' end stage) destination
 join budget_v2.members m on budget_v2.pricing_next_recipient(c,r,destination.stage,m.user_id,auth.uid())
 where r.item_id=p_item_id and r.position_version=p_version and c.status='line_workflow'
  and (p_destination is null or p_destination=destination.stage)
  and destination.stage in ('project','purchasing','finance','issue')
  and (destination.stage<>'project' or budget_v2.project_manager_assigned_order(m.user_id,c.target_order_id,c.project_id))
  and budget_v2.pricing_line_can_act(auth.uid(),r.item_id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor)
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
  raise exception 'This destination is unavailable for the current review stage';
 end if;
 if p_action='accept' and p_recipient is null then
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
-- Add a second comparison for technical review. The original demo keeps its decisions and direct-Purchasing route.
CREATE FUNCTION training_demo.add_technical_scenario(b training_demo.batch)
RETURNS void LANGUAGE plpgsql SET search_path='' AS $demo$
DECLARE source budget_v2.pricing_comparisons; demo_order budget_v2.orders; cmp bigint;
 manager uuid; scenario_title text;
BEGIN
 SELECT * INTO source FROM budget_v2.pricing_comparisons WHERE id=b.seed_comparison
  AND target_order_id=b.order_id AND project_id=b.project_id AND customer_id=b.customer_id AND department_id=b.department_id;
 IF NOT FOUND THEN RETURN; END IF;
 SELECT * INTO demo_order FROM budget_v2.orders WHERE id=b.order_id AND project_id=b.project_id
  AND customer_id=b.customer_id AND primary_department_id=b.department_id AND order_number LIKE 'DEMO-%' FOR UPDATE;
 IF NOT FOUND THEN RETURN; END IF;
 scenario_title:=demo_order.code||' · Technical review exercise';
 IF EXISTS(SELECT 1 FROM budget_v2.pricing_comparisons WHERE target_order_id=b.order_id AND title=scenario_title) THEN RETURN; END IF;
 IF NOT EXISTS(SELECT 1 FROM budget_v2.pricing_items WHERE comparison_id=source.id) THEN RETURN; END IF;
 IF demo_order.project_manager_id IS NULL THEN
  SELECT m.user_id INTO manager FROM budget_v2.members m
   WHERE m.display_name='M.Rafiq' AND m.user_id<>source.created_by AND budget_v2.pricing_project_manager_eligible(m.user_id)
   ORDER BY m.user_id LIMIT 1;
  IF manager IS NOT NULL THEN
   UPDATE budget_v2.orders SET project_manager_id=manager WHERE id=b.order_id;
  END IF;
 END IF;
 INSERT INTO budget_v2.pricing_comparisons(comparison_no,title,comparison_date,notes,target_order_id,created_by,project_id,customer_id,department_id,is_preliminary)
 VALUES(demo_order.code||'-TECH',scenario_title,current_date,'DEMO: start with Project Manager, then Purchasing, then Finance. Do not place a real order.',b.order_id,source.created_by,b.project_id,b.customer_id,b.department_id,false)
 RETURNING id INTO cmp;
 INSERT INTO budget_v2.pricing_items(comparison_id,line_no,description,quantity,unit,item_code,target_department_id)
 SELECT cmp,i.line_no,i.description,i.quantity,i.unit,i.item_code,b.department_id
 FROM budget_v2.pricing_items i WHERE i.comparison_id=source.id;
 INSERT INTO budget_v2.pricing_comparison_suppliers(comparison_id,supplier_id,sort_order,supplier_name_snapshot,payment_terms,offer_valid_until,delivery_notes,supply_terms)
 SELECT cmp,s.supplier_id,s.sort_order,s.supplier_name_snapshot,s.payment_terms,current_date+30,s.delivery_notes,s.supply_terms
 FROM budget_v2.pricing_comparison_suppliers s WHERE s.comparison_id=source.id AND s.supplier_id=ANY(b.supplier_ids);
 INSERT INTO budget_v2.pricing_offers(comparison_id,item_id,comparison_supplier_id,gross_unit_price_sar,discount_percent,created_by,price_note)
 SELECT cmp,i.id,s.id,o.gross_unit_price_sar,o.discount_percent,source.created_by,'Training quote'
 FROM budget_v2.pricing_offers o
 JOIN budget_v2.pricing_items old_i ON old_i.id=o.item_id AND old_i.comparison_id=source.id
 JOIN budget_v2.pricing_items i ON i.comparison_id=cmp AND i.line_no=old_i.line_no
 JOIN budget_v2.pricing_comparison_suppliers old_s ON old_s.id=o.comparison_supplier_id AND old_s.comparison_id=source.id
 JOIN budget_v2.pricing_comparison_suppliers s ON s.comparison_id=cmp AND s.supplier_id=old_s.supplier_id
 WHERE o.comparison_id=source.id AND o.alternative_key IS NULL;
 IF EXISTS(SELECT 1 FROM budget_v2.pricing_items i WHERE i.comparison_id=cmp
  AND NOT EXISTS(SELECT 1 FROM budget_v2.pricing_offers o WHERE o.comparison_id=cmp AND o.item_id=i.id))
 THEN RAISE EXCEPTION 'A demo item has no original supplier offer; the technical exercise was not copied.'; END IF;
END $demo$;
REVOKE ALL ON FUNCTION training_demo.add_technical_scenario(training_demo.batch) FROM PUBLIC, anon, authenticated;
CREATE FUNCTION training_demo.add_technical_after_create() RETURNS trigger LANGUAGE plpgsql SET search_path='' AS $demo$
BEGIN
 PERFORM training_demo.add_technical_scenario(NEW);
 RETURN NEW;
END $demo$;
REVOKE ALL ON FUNCTION training_demo.add_technical_after_create() FROM PUBLIC, anon, authenticated;
CREATE TRIGGER create_demo_technical_scenario AFTER INSERT ON training_demo.batch FOR EACH ROW EXECUTE FUNCTION training_demo.add_technical_after_create();
DO $demo$
DECLARE b training_demo.batch;
BEGIN
 PERFORM pg_advisory_xact_lock(67096208);
 SELECT * INTO b FROM training_demo.batch;
 IF FOUND THEN PERFORM training_demo.add_technical_scenario(b); END IF;
END $demo$;
