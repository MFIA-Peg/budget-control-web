alter table budget_v2.pricing_line_routes add column recipient_id uuid references budget_v2.members(user_id) on delete set null;

create or replace function budget_v2.pricing_initial_recipient(c budget_v2.pricing_comparisons,p_stage text,p_recipient uuid,p_actor uuid)
returns boolean language sql stable set search_path=''
as $$
 select p_recipient<>p_actor
  and budget_v2.pricing_line_role(p_recipient,p_stage,c.project_id,c.department_id,c.created_by)
  and (p_stage<>'project' or budget_v2.pricing_workflow_supervisor(p_recipient)
       or budget_v2.project_manager_assigned_order(p_recipient,c.target_order_id,c.project_id))
$$;

create or replace function budget_v2.pricing_next_recipient(c budget_v2.pricing_comparisons,r budget_v2.pricing_line_routes,p_stage text,p_recipient uuid,p_actor uuid)
returns boolean language sql stable set search_path=''
as $$
 select p_recipient<>p_actor and budget_v2.pricing_line_can_act(p_recipient,r.item_id,p_stage,c.project_id,c.department_id,c.created_by,
    case when p_stage='issue' then p_actor else r.finance_actor end)
$$;

revoke all on function budget_v2.pricing_initial_recipient(budget_v2.pricing_comparisons,text,uuid,uuid) from public, anon, authenticated;
revoke all on function budget_v2.pricing_next_recipient(budget_v2.pricing_comparisons,budget_v2.pricing_line_routes,text,uuid,uuid) from public, anon, authenticated;

CREATE OR REPLACE FUNCTION budget_v2.pricing_line_can_act(p_user uuid, p_item bigint, p_stage text, p_project bigint, p_department bigint, p_creator uuid, p_finance_actor uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 select budget_v2.pricing_line_role(p_user,p_stage,p_project,p_department,p_creator)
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
  where e.item_id=p_item and e.actor_id=p_user and (
   (p_stage='finance' and e.from_stage in ('project','purchasing'))
   or (budget_v2.pricing_workflow_supervisor(p_user) and case p_stage
    when 'creator' then e.from_stage in ('project','purchasing','finance','issue')
    when 'project' then e.action='sent' or e.from_stage in ('creator','finance','issue')
    when 'purchasing' then e.action='sent' or e.from_stage in ('creator','finance','issue')
    when 'finance' then e.action='sent' or e.from_stage in ('creator','issue')
    when 'issue' then e.action='sent' or e.from_stage in ('creator','project','purchasing','finance')
    else false end)
  )
 );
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
 if p_recipient is not null and not budget_v2.pricing_initial_recipient(c,p_destination,p_recipient,auth.uid())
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

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_line_advance_to(p_item_id bigint, p_version integer, p_action text, p_comment text, p_recipient uuid, p_offer_id bigint DEFAULT NULL::bigint, p_po_reference text DEFAULT NULL::text, p_description text DEFAULT NULL::text, p_revised_prices jsonb DEFAULT '[]'::jsonb)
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
 if p_recipient is not null and (
  next_stage not in ('project','purchasing','finance','issue')
  or not budget_v2.pricing_next_recipient(c,r,next_stage,p_recipient,auth.uid())
 ) then raise exception 'Select an eligible recipient for the next stage' using errcode='42501'; end if;
 if next_stage not in ('creator','completed') and not exists (
  select 1 from budget_v2.members m where m.active
  and budget_v2.pricing_line_can_act(m.user_id,p_item_id,next_stage,c.project_id,c.department_id,c.created_by,
    case when next_stage='issue' then auth.uid() else r.finance_actor end)
  and (next_stage<>'finance' or m.user_id<>auth.uid())
  and (r.stage<>'creator' or m.user_id<>auth.uid())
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

create or replace function public.budget_v2_pricing_line_dispatch(p_comparison_id bigint,p_destination text,p_comment text)
returns void language sql security invoker set search_path=''
as $$ select public.budget_v2_pricing_line_dispatch_to(p_comparison_id,p_destination,p_comment,null) $$;

create or replace function public.budget_v2_pricing_line_advance(p_item_id bigint,p_version integer,p_action text,p_comment text,p_offer_id bigint default null,p_po_reference text default null,p_description text default null,p_revised_prices jsonb default '[]'::jsonb)
returns text language sql security invoker set search_path=''
as $$ select public.budget_v2_pricing_line_advance_to(p_item_id,p_version,p_action,p_comment,null,p_offer_id,p_po_reference,p_description,p_revised_prices) $$;

create or replace function public.budget_v2_pricing_line_dispatch_details(p_comparison_id bigint)
returns jsonb language sql stable security definer set search_path=''
as $$
 select jsonb_build_object('destinations',options.destinations,'recipients',coalesce((
  select jsonb_agg(jsonb_build_object('role',stage.value,'id',m.user_id,'name',m.display_name)
                   order by stage.value,m.display_name,m.user_id)
  from jsonb_array_elements_text(options.destinations) stage(value)
  join budget_v2.members m on budget_v2.pricing_initial_recipient(c,stage.value,m.user_id,auth.uid())
 ),'[]'::jsonb))
 from budget_v2.pricing_comparisons c
 cross join lateral (select public.budget_v2_pricing_line_dispatch_options(c.id) destinations) options
 where c.id=p_comparison_id and c.status in ('draft','returned') and c.target_order_id is not null
  and budget_v2.pricing_line_role(auth.uid(),'creator',c.project_id,c.department_id,c.created_by)
$$;

create or replace function public.budget_v2_pricing_line_next_recipients(p_item_id bigint,p_version integer)
returns jsonb language sql stable security definer set search_path=''
as $$
 select coalesce(jsonb_agg(jsonb_build_object('id',m.user_id,'name',m.display_name) order by m.display_name,m.user_id),'[]')
 from budget_v2.pricing_line_routes r
 join budget_v2.pricing_comparisons c on c.id=r.comparison_id
 cross join lateral (select case r.stage when 'creator' then r.resume_stage when 'project' then 'purchasing'
   when 'purchasing' then 'finance' when 'finance' then 'issue' end stage) destination
 join budget_v2.members m on budget_v2.pricing_next_recipient(c,r,destination.stage,m.user_id,auth.uid())
 where r.item_id=p_item_id and r.position_version=p_version and c.status='line_workflow'
  and destination.stage in ('project','purchasing','finance','issue')
  and budget_v2.pricing_line_can_act(auth.uid(),r.item_id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor)
$$;

revoke all on function public.budget_v2_pricing_line_dispatch_to(bigint,text,text,uuid) from public, anon;
revoke all on function public.budget_v2_pricing_line_advance_to(bigint,integer,text,text,uuid,bigint,text,text,jsonb) from public, anon;
revoke all on function public.budget_v2_pricing_line_next_recipients(bigint,integer) from public, anon;
grant execute on function public.budget_v2_pricing_line_dispatch_to(bigint,text,text,uuid) to authenticated;
grant execute on function public.budget_v2_pricing_line_advance_to(bigint,integer,text,text,uuid,bigint,text,text,jsonb) to authenticated;
grant execute on function public.budget_v2_pricing_line_next_recipients(bigint,integer) to authenticated;
