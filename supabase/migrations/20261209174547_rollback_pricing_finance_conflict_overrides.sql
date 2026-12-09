-- Restore pricing workflow behavior before the Finance conflict-override release.
-- Retain the dormant audit table and route column. No business records are deleted.
set local lock_timeout = '5s';
lock table budget_v2.pricing_line_routes in share row exclusive mode;
lock table budget_v2.pricing_finance_line_overrides in share row exclusive mode;
do $safety$
begin
 if exists(select 1 from budget_v2.pricing_line_routes where finance_override_required)
 or exists(select 1 from budget_v2.pricing_finance_line_overrides t
  join budget_v2.pricing_line_routes r on r.item_id=t.item_id and r.position_version=t.route_version
  where t.operation='takeover' and t.stage=r.stage)
 then raise exception 'A live Finance takeover needs restoration before rollback'; end if;
end
$safety$;

-- Close the released exception even for a session still loading old UI files.
create or replace function budget_v2.pricing_is_finance_override_actor(p_actor uuid)
returns boolean language sql stable set search_path='' as $$select false$$;

create or replace function budget_v2.pricing_line_can_act(p_user uuid, p_item bigint, p_stage text, p_project bigint, p_department bigint, p_creator uuid, p_finance_actor uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 select case when exists (
  select 1 from budget_v2.pricing_line_routes tr
  join budget_v2.pricing_line_takeovers tk on tk.item_id=tr.item_id and tk.route_version=tr.position_version
  where tr.item_id=p_item and tr.stage=p_stage and tk.stage=p_stage
    and tr.recipient_id=p_user and tk.actor_id=p_user and tk.operation='takeover'
 ) then budget_v2.pricing_takeover_scope(p_user,p_department)
  and budget_v2.pricing_takeover_independent(p_user,p_item,p_stage,p_creator,p_finance_actor)
 else (budget_v2.pricing_line_role(p_user,p_stage,p_project,p_department,p_creator)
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
 and not exists (select 1 from budget_v2.pricing_line_route_events e
  where p_stage in ('project','purchasing','finance','issue') and e.id=(
   select max(last_cycle.id) from budget_v2.pricing_line_route_events last_cycle
   where last_cycle.item_id=p_item and last_cycle.from_stage='creator' and last_cycle.action='resubmit'
  ) and e.actor_id=p_user and e.event_data->>'acted_on_behalf_of' is not null)
 and not exists (
  select 1 from budget_v2.pricing_line_takeovers tk
    join budget_v2.pricing_line_route_events e on e.item_id=tk.item_id and e.actor_id=tk.actor_id
      and e.from_stage=tk.stage and e.id>tk.last_event_id
  where tk.item_id=p_item and tk.actor_id=p_user and tk.operation='takeover'
   and p_stage in ('project','purchasing','finance','issue') and p_stage<>tk.stage
   and e.id>coalesce((select max(last_cycle.id) from budget_v2.pricing_line_route_events last_cycle
    where last_cycle.item_id=p_item and last_cycle.from_stage='creator' and last_cycle.action='resubmit'),0)
 )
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
 )) end
 from (select case when p_stage='finance' and budget_v2.pricing_finance_overlap_granted(p_user) then exists (
  select 1 from budget_v2.pricing_items i join budget_v2.pricing_comparisons c on c.id=i.comparison_id
  where i.id=p_item and c.target_order_id is not null and not c.is_preliminary
 ) else false end as allowed) overlap;
$function$;

create or replace function budget_v2.pricing_next_recipient(c budget_v2.pricing_comparisons, r budget_v2.pricing_line_routes, p_stage text, p_recipient uuid, p_actor uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 select (p_recipient<>p_actor or (p_stage='finance' and c.target_order_id is not null
   and not c.is_preliminary and budget_v2.pricing_finance_overlap_granted(p_recipient))) and budget_v2.pricing_line_can_act(p_recipient,r.item_id,p_stage,c.project_id,c.department_id,c.created_by,
    case when p_stage='issue' then p_actor else r.finance_actor end)
$function$;

create or replace function public.budget_v2_pricing_workflow_takeover_queue()
returns jsonb language sql stable security definer set search_path='' as $queue$
 select coalesce(jsonb_agg(jsonb_build_object(
  'item_id',q.item_id,'version',q.position_version,'comparison_id',q.comparison_id,
  'comparison',q.comparison_no,'stage',q.stage,'line',q.line_no,'assignee',q.assignee
 ) order by q.comparison_id desc,q.line_no),'[]'::jsonb)
 from (
  select r.item_id,r.position_version,r.comparison_id,c.comparison_no,r.stage,i.line_no,
   coalesce(nullif(assigned.display_name,''),assigned.username,'Assigned user') as assignee
  from budget_v2.pricing_line_routes r
  join budget_v2.pricing_comparisons c on c.id=r.comparison_id
  join budget_v2.pricing_items i on i.id=r.item_id
  left join budget_v2.members assigned on assigned.user_id=r.recipient_id
  where c.status='line_workflow' and c.target_order_id is not null and not c.is_preliminary
   and r.stage in ('project','purchasing','finance','issue')
   and r.recipient_id is not null and r.recipient_id<>auth.uid()
   and budget_v2.pricing_takeover_scope(auth.uid(),c.department_id)
   and budget_v2.pricing_takeover_independent(auth.uid(),r.item_id,r.stage,c.created_by,r.finance_actor)
   and not exists (
    select 1 from budget_v2.pricing_line_takeovers k where k.item_id=r.item_id and k.route_version=r.position_version and k.operation='takeover'
   )
  order by r.comparison_id desc,i.line_no limit 500
 ) q;
$queue$;

create or replace function public.budget_v2_pricing_take_over_line(p_item_id bigint,p_version integer,p_reason text)
returns jsonb language plpgsql security definer set search_path='' as $takeover$
declare
 actor uuid:=auth.uid();
 reason text:=nullif(regexp_replace(p_reason,'^[[:space:]]+|[[:space:]]+$','','g'),'');
 c budget_v2.pricing_comparisons%rowtype;
 r budget_v2.pricing_line_routes%rowtype;
begin
 if actor is null or workspace_auth_private.first_login_blocks_session() or not exists (
  select 1 from budget_v2.members m where m.user_id=actor and m.active and m.removed_at is null and (m.system_admin or m.finance_admin)
 ) then raise exception 'Only an authorized manager or administrator may act on behalf' using errcode='42501';end if;
 if reason is null or length(reason)>1000 then
  raise exception 'Enter a takeover reason, up to 1000 characters' using errcode='22023';
 end if;
 -- Match the lock order used by the normal movement RPC.
 select c0.* into c from budget_v2.pricing_comparisons c0
 join budget_v2.pricing_line_routes r0 on r0.comparison_id=c0.id
 where r0.item_id=p_item_id and budget_v2.pricing_takeover_scope(actor,c0.department_id) for update of c0;
 if not found then raise exception 'The line is unavailable for takeover' using errcode='42501';end if;
 select * into strict r from budget_v2.pricing_line_routes where item_id=p_item_id for update;
 if r.position_version is distinct from p_version then
  raise exception 'This assignment changed. Refresh the queue' using errcode='40001';
 end if;
 if c.status is distinct from 'line_workflow' or c.target_order_id is null or c.is_preliminary
  or r.stage not in ('project','purchasing','finance','issue')
  or r.recipient_id is null or r.recipient_id=actor
  or not budget_v2.pricing_takeover_independent(actor,r.item_id,r.stage,c.created_by,r.finance_actor)
  or exists (
   select 1 from budget_v2.pricing_line_takeovers k where k.item_id=r.item_id and k.route_version=r.position_version and k.operation='takeover'
  )
 then raise exception 'This assignment cannot be taken over or requires a different approver' using errcode='42501';end if;

 update budget_v2.pricing_line_routes set recipient_id=actor,position_version=r.position_version+1,updated_at=now()
 where item_id=r.item_id;
 insert into budget_v2.pricing_line_takeovers(item_id,comparison_id,route_version,stage,original_assignee,actor_id,reason,last_event_id)
 values (r.item_id,c.id,r.position_version+1,r.stage,r.recipient_id,actor,reason,coalesce((
  select max(e.id) from budget_v2.pricing_line_route_events e where e.item_id=r.item_id
 ),0));
 return jsonb_build_object('item_id',r.item_id,'version',r.position_version+1,'stage',r.stage);
end
$takeover$;

create or replace function public.budget_v2_pricing_line_advance_for_review(p_item_id bigint, p_version integer, p_action text, p_comment text, p_recipient uuid, p_destination text, p_offer_id bigint DEFAULT NULL::bigint, p_po_reference text DEFAULT NULL::text, p_description text DEFAULT NULL::text, p_revised_prices jsonb DEFAULT '[]'::jsonb)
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
 if not coalesce(budget_v2.pricing_line_can_act(auth.uid(),p_item_id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor),false)
  then raise exception 'Your current role or an earlier action prevents this movement' using errcode='42501'; end if;
 if p_action='cancel' and (p_recipient is not null or p_destination is not null or p_offer_id is not null or p_po_reference is not null)
  then raise exception 'A cancellation cannot be routed, awarded, or issued'; end if;
 if p_action='resubmit' and r.stage='creator' then
  raise exception 'Open Edit Returned Item to revise and restart this item from its first review stage.';
 end if;
 if note is null then raise exception 'Enter a recommendation or reason for this movement'; end if;
 if r.stage='project' and p_offer_id is not null then
  raise exception 'Technical confirmation does not select a supplier offer' using errcode='22023';
 end if;
 if p_action='accept' and r.stage in ('purchasing','finance') and not exists (
  select 1 from budget_v2.pricing_offers o
  where o.id=p_offer_id and o.comparison_id=c.id and o.item_id=p_item_id and o.net_unit_price_sar is not null
 ) then raise exception 'Select a quoted offer for this line'; end if;
 resume:=case when r.stage='issue' then 'finance' else r.stage end;
 case
  when p_action='cancel' and r.stage in ('project','purchasing','finance') then next_stage:='cancelled';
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
 if next_stage not in ('creator','completed','cancelled') and not exists (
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
 if next_stage in ('issue','creator','cancelled') then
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
   when next_stage in ('creator','cancelled') then null else selected_offer_id end,
  finance_actor=case when r.stage='finance' and next_stage='issue' then auth.uid()
   when next_stage in ('creator','cancelled') then null else finance_actor end,
  po_reference=case when next_stage='completed' then btrim(p_po_reference) else po_reference end
 where item_id=p_item_id;
 insert into budget_v2.pricing_line_route_events(item_id,actor_id,action,from_stage,to_stage,comment,event_data)
 values(p_item_id,auth.uid(),p_action,r.stage,next_stage,note,jsonb_strip_nulls(jsonb_build_object(
  'recipient_id',p_recipient,'prior_specification',previous_description,'specification',item_description,
  'revised_prices',case when price_changes<>'[]'::jsonb then price_changes end,
  'offer_id',case when p_action='accept' and r.stage in ('purchasing','finance') then p_offer_id end,
  'po_reference',case when next_stage='completed' then btrim(p_po_reference) end)));
 -- Cancelled lines are terminal, never issued, and never included in awards.
 if not exists(select 1 from budget_v2.pricing_line_routes where comparison_id=c.id and stage not in ('completed','cancelled')) then
  if exists(select 1 from budget_v2.pricing_line_routes where comparison_id=c.id and stage='completed') then
   update budget_v2.pricing_comparisons set status='approved',
    approved_by=(select finance_actor from budget_v2.pricing_line_routes
                 where comparison_id=c.id and stage='completed' order by updated_at desc,item_id limit 1),
    approved_at=now(),final_decision='approved',updated_at=now() where id=c.id;
  else
   update budget_v2.pricing_comparisons set status='rejected',final_decision='rejected',
    final_decision_reason='All lines were cancelled during item review',updated_at=now() where id=c.id;
  end if;
 end if;
 return next_stage;
end
$function$;

create or replace function public.budget_v2_pricing_line_review_recipients(p_item_id bigint, p_version integer, p_destination text)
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

revoke all on function public.budget_v2_pricing_finance_takeover_queue(),
 public.budget_v2_pricing_finance_active_overrides(),
 public.budget_v2_pricing_finance_take_over_line(bigint,integer,text,boolean),
 public.budget_v2_pricing_finance_override_access(),
 public.budget_v2_pricing_finance_override_movement_log(bigint,bigint,bigint,integer,integer)
 from public,anon,authenticated;
notify pgrst,'reload schema';
