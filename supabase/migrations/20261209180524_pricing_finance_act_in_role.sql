-- Finance may execute the current assignment without taking ownership of the
-- queue. Each authorized call uses a private scope for one database transaction.
create table budget_v2.pricing_finance_role_context (
 tx xid8 not null,
 actor_id uuid not null,
 item_id bigint not null,
 comparison_id bigint not null,
 position_version integer not null,
 stage text not null check(stage in ('project','purchasing','finance','issue')),
 role_owner_id uuid not null,
 reason text not null check(length(reason) between 1 and 1000 and reason ~ '[^[:space:]]'),
 primary key(tx,actor_id,item_id)
);
alter table budget_v2.pricing_finance_role_context enable row level security;
revoke all on budget_v2.pricing_finance_role_context from public,anon,authenticated;

create function budget_v2.pricing_finance_may_act_in_role(p_actor uuid)
returns boolean language sql stable set search_path='' as $auth$
 select p_actor=auth.uid() and not workspace_auth_private.first_login_blocks_session()
 and exists(select 1 from budget_v2.members m where m.user_id=p_actor and m.active and m.removed_at is null and m.finance_admin);
$auth$;
revoke all on function budget_v2.pricing_finance_may_act_in_role(uuid) from public,anon,authenticated;

-- Do not substitute an unknown or inactive user for the recorded assignee.
-- Issuance always names an independently eligible real designated issuer.
create function budget_v2.pricing_finance_role_owner_eligible(
 c budget_v2.pricing_comparisons,r budget_v2.pricing_line_routes,p_stage text,p_owner uuid,p_actor uuid
)
returns boolean language sql stable set search_path='' as $owner$
 select p_owner is not null and c.status='line_workflow' and c.target_order_id is not null
  and not c.is_preliminary and exists(select 1 from budget_v2.members m where m.user_id=p_owner and m.active and m.removed_at is null)
  and case p_stage
   when 'project' then p_owner<>c.created_by and budget_v2.pricing_line_role(p_owner,p_stage,c.project_id,c.department_id,c.created_by)
    and budget_v2.project_manager_assigned_order(p_owner,c.target_order_id,c.project_id)
   when 'purchasing' then p_owner<>c.created_by and budget_v2.pricing_line_role(p_owner,p_stage,c.project_id,c.department_id,c.created_by)
   when 'finance' then budget_v2.pricing_line_role(p_owner,p_stage,c.project_id,c.department_id,c.created_by)
    or (p_owner=p_actor and budget_v2.pricing_finance_may_act_in_role(p_actor))
   when 'issue' then p_owner<>c.created_by and p_owner<>p_actor and p_owner is distinct from r.finance_actor
    and exists(select 1 from budget_v2.pricing_po_issuers p where p.user_id=p_owner and p.department_id=c.department_id)
    and budget_v2.pricing_line_role(p_owner,p_stage,c.project_id,c.department_id,c.created_by)
   else false end;
$owner$;
revoke all on function budget_v2.pricing_finance_role_owner_eligible(budget_v2.pricing_comparisons,budget_v2.pricing_line_routes,text,uuid,uuid)
 from public,anon,authenticated;

create function budget_v2.pricing_finance_in_role(p_item bigint,p_stage text,p_actor uuid)
returns boolean language sql stable set search_path='' as $in_role$
 select budget_v2.pricing_finance_may_act_in_role(p_actor) and exists (
  select 1 from budget_v2.pricing_finance_role_context k
  join budget_v2.pricing_line_routes r on r.item_id=k.item_id and r.comparison_id=k.comparison_id
  join budget_v2.pricing_comparisons c on c.id=r.comparison_id
  where k.tx=pg_current_xact_id_if_assigned() and k.actor_id=p_actor and k.item_id=p_item and k.stage=p_stage
   and r.stage=k.stage and r.position_version=k.position_version and r.recipient_id=k.role_owner_id
   and budget_v2.pricing_finance_role_owner_eligible(c,r,r.stage,r.recipient_id,p_actor)
 );
$in_role$;
revoke all on function budget_v2.pricing_finance_in_role(bigint,text,uuid) from public,anon,authenticated;

create function budget_v2.pricing_finance_role_reason(p_reason text)
returns text language plpgsql immutable set search_path='' as $reason$
declare reason text:=nullif(regexp_replace(p_reason,'^[[:space:]]+|[[:space:]]+$','','g'),'');
begin
 if reason is null or length(reason)>1000 then raise exception 'Enter an acting reason, up to 1000 characters' using errcode='22023';end if;
 return reason;
end
$reason$;
revoke all on function budget_v2.pricing_finance_role_reason(text) from public,anon,authenticated;

CREATE OR REPLACE FUNCTION budget_v2.pricing_line_can_act(p_user uuid, p_item bigint, p_stage text, p_project bigint, p_department bigint, p_creator uuid, p_finance_actor uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 select case when budget_v2.pricing_finance_in_role(p_item,p_stage,p_user) then true
 when exists (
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

CREATE OR REPLACE FUNCTION budget_v2.pricing_next_recipient(c budget_v2.pricing_comparisons, r budget_v2.pricing_line_routes, p_stage text, p_recipient uuid, p_actor uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 select (p_stage='finance' and r.stage='purchasing' and p_recipient=p_actor
  and budget_v2.pricing_finance_in_role(r.item_id,r.stage,p_actor))
 or ((p_recipient<>p_actor or (p_stage='finance' and c.target_order_id is not null
   and not c.is_preliminary and budget_v2.pricing_finance_overlap_granted(p_recipient))) and budget_v2.pricing_line_can_act(p_recipient,r.item_id,p_stage,c.project_id,c.department_id,c.created_by,
    case when p_stage='issue' then p_actor else r.finance_actor end))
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
 role_context budget_v2.pricing_finance_role_context%rowtype;
begin
 select c0.* into c from budget_v2.pricing_comparisons c0
 join budget_v2.pricing_line_routes r0 on r0.comparison_id=c0.id
 where r0.item_id=p_item_id for update of c0;
 select * into r from budget_v2.pricing_line_routes where item_id=p_item_id for update;
 if c.status is distinct from 'line_workflow' or r.position_version is distinct from p_version
  then raise exception 'This line changed. Refresh your queue'; end if;
 if not coalesce(budget_v2.pricing_line_can_act(auth.uid(),p_item_id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor),false)
  then raise exception 'Your current role or an earlier action prevents this movement' using errcode='42501'; end if;
 if budget_v2.pricing_finance_in_role(r.item_id,r.stage,auth.uid()) then
  select * into role_context from budget_v2.pricing_finance_role_context f
  where f.tx=pg_current_xact_id_if_assigned() and f.item_id=r.item_id and f.actor_id=auth.uid();
 end if;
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
 if role_context.item_id is not null and next_stage='issue'
   and not budget_v2.pricing_finance_role_owner_eligible(c,r,'issue',p_recipient,auth.uid())
 then raise exception 'Select the designated, independent Vendor PO issuer' using errcode='42501';end if;
 if not (role_context.item_id is not null and next_stage='finance' and p_recipient=auth.uid())
  and next_stage not in ('creator','completed','cancelled') and not exists (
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
  'po_reference',case when next_stage='completed' then btrim(p_po_reference) end,
  'role_mode',case when role_context.item_id is not null then jsonb_build_object(
   'role_owner_id',role_context.role_owner_id,'acting_role',role_context.stage,'entry_version',role_context.position_version,
   'reason',role_context.reason
  ) end)));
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

create function public.budget_v2_pricing_finance_role_next_recipients(
 p_item_id bigint,p_version integer,p_stage text,p_role_owner uuid
)
returns jsonb language plpgsql stable security definer set search_path='' as $candidates$
declare
 actor uuid:=auth.uid(); c budget_v2.pricing_comparisons%rowtype; r budget_v2.pricing_line_routes%rowtype; dest text;
begin
 if not coalesce(budget_v2.pricing_finance_may_act_in_role(actor),false) then
  raise exception 'Finance Manager permission required' using errcode='42501';end if;
 select * into r from budget_v2.pricing_line_routes where item_id=p_item_id;
 if not found or r.position_version is distinct from p_version or r.stage is distinct from p_stage
  or r.recipient_id is distinct from p_role_owner then raise exception 'The assignment changed. Refresh the queue.' using errcode='40001';end if;
 select * into strict c from budget_v2.pricing_comparisons where id=r.comparison_id;
 if not coalesce(budget_v2.pricing_finance_role_owner_eligible(c,r,p_stage,p_role_owner,actor),false) then
  raise exception 'The original assignee is not eligible for this role' using errcode='42501';end if;
 dest:=case p_stage when 'project' then 'purchasing' when 'purchasing' then 'finance' when 'finance' then 'issue' end;
 return coalesce((select jsonb_agg(jsonb_build_object('id',m.user_id,'name',coalesce(m.display_name,m.username))
  order by m.display_name,m.user_id)
  from budget_v2.members m where m.active and m.removed_at is null and (
   (dest='finance' and m.user_id=actor) or
   (budget_v2.pricing_next_recipient(c,r,dest,m.user_id,actor) and
    (dest<>'issue' or budget_v2.pricing_finance_role_owner_eligible(c,r,dest,m.user_id,actor)))
  )),'[]');
end
$candidates$;
revoke all on function public.budget_v2_pricing_finance_role_next_recipients(bigint,integer,text,uuid) from public,anon;
grant execute on function public.budget_v2_pricing_finance_role_next_recipients(bigint,integer,text,uuid) to authenticated;

create function public.budget_v2_pricing_finance_act_as_role(
 p_item_id bigint,p_version integer,p_stage text,p_role_owner uuid,p_action text,
 p_reason text,p_comment text,p_recipient uuid default null,p_destination text default null,
 p_offer_id bigint default null,p_po_reference text default null,p_quantity numeric default null,p_required_delivery_date date default null
)
returns text language plpgsql security definer set search_path='' as $act$
declare
 actor uuid:=auth.uid(); reason text; c budget_v2.pricing_comparisons%rowtype; r budget_v2.pricing_line_routes%rowtype;
 worked_stage text; k_tx xid8;
begin
 if not coalesce(budget_v2.pricing_finance_may_act_in_role(actor),false) then
  raise exception 'Finance Manager permission required' using errcode='42501';end if;
 reason:=budget_v2.pricing_finance_role_reason(p_reason);
 if p_stage is null or p_stage not in ('project','purchasing','finance','issue') or p_action is null or p_action not in ('accept','return','cancel','issue')
  or ((p_quantity is not null or p_required_delivery_date is not null) and (p_stage<>'project' or p_action<>'accept'))
  or ((p_stage<>'issue' or p_action<>'issue') and p_po_reference is not null)
  or (p_action<>'accept' and (p_recipient is not null or p_destination is not null or p_offer_id is not null))
 then raise exception 'Invalid action for the selected workflow role' using errcode='22023';end if;
 select c0.* into c from budget_v2.pricing_comparisons c0 join budget_v2.pricing_line_routes r0
  on r0.comparison_id=c0.id where r0.item_id=p_item_id for update of c0;
 if not found then raise exception 'This work item is unavailable' using errcode='42501';end if;
 select * into strict r from budget_v2.pricing_line_routes where item_id=p_item_id for update;
 if r.position_version is distinct from p_version or r.stage is distinct from p_stage or r.recipient_id is distinct from p_role_owner
 then raise exception 'The assignment changed. Refresh the queue.' using errcode='40001';end if;
 if not coalesce(budget_v2.pricing_finance_role_owner_eligible(c,r,r.stage,p_role_owner,actor),false) then
  raise exception 'The original assignee is not eligible for this role' using errcode='42501';end if;
 k_tx:=pg_current_xact_id();
 insert into budget_v2.pricing_finance_role_context(tx,actor_id,item_id,comparison_id,position_version,stage,role_owner_id,reason)
 values(k_tx,actor,r.item_id,c.id,r.position_version,r.stage,p_role_owner,reason);
 if p_required_delivery_date is not null then
  worked_stage:=public.budget_v2_pricing_project_confirm_with_delivery(p_item_id,p_version,p_comment,p_recipient,p_destination,
   p_required_delivery_date,p_quantity);
 elsif p_quantity is not null then
  worked_stage:=public.budget_v2_pricing_line_approve_with_quantity(p_item_id,p_version,p_comment,p_recipient,p_destination,null,p_quantity);
 else
  worked_stage:=public.budget_v2_pricing_line_advance_for_review(
   p_item_id,p_version,p_action,p_comment,p_recipient,p_destination,p_offer_id,p_po_reference);
 end if;
 delete from budget_v2.pricing_finance_role_context where tx=k_tx and actor_id=actor and item_id=p_item_id;
 return worked_stage;
end
$act$;
revoke all on function public.budget_v2_pricing_finance_act_as_role(bigint,integer,text,uuid,text,text,text,uuid,text,bigint,text,numeric,date) from public,anon;
grant execute on function public.budget_v2_pricing_finance_act_as_role(bigint,integer,text,uuid,text,text,text,uuid,text,bigint,text,numeric,date) to authenticated;

create function public.budget_v2_pricing_finance_role_issue_full_quote(
 p_item_id bigint,p_version integer,p_role_owner uuid,p_po_reference text,p_comment text,p_reason text
)
returns integer language plpgsql security definer set search_path='' as $bundle$
declare
 actor uuid:=auth.uid(); reason text; c budget_v2.pricing_comparisons%rowtype; r budget_v2.pricing_line_routes%rowtype;
 selected_quote record; row_to_issue budget_v2.pricing_line_routes%rowtype; scope bigint; result integer; k_tx xid8;
begin
 if not coalesce(budget_v2.pricing_finance_may_act_in_role(actor),false) then
  raise exception 'Finance Manager permission required' using errcode='42501';end if;
 reason:=budget_v2.pricing_finance_role_reason(p_reason);
 select c0.* into c from budget_v2.pricing_comparisons c0 join budget_v2.pricing_line_routes r0
  on r0.comparison_id=c0.id where r0.item_id=p_item_id for update of c0;
 if not found then raise exception 'This Vendor PO group is unavailable' using errcode='42501';end if;
 select * into strict r from budget_v2.pricing_line_routes where item_id=p_item_id for update;
 if r.position_version is distinct from p_version or r.stage is distinct from 'issue' or r.recipient_id is distinct from p_role_owner
 then raise exception 'The assignment changed. Refresh the queue.' using errcode='40001';end if;
 select * into selected_quote from budget_v2.pricing_quote_values(c.id) q where q.offer_id=r.selected_offer_id;
 if not found or not coalesce(selected_quote.full_ready,false) then raise exception 'This full-quote discount is not ready for issuance';end if;
 scope:=budget_v2.pricing_quote_commercial_scope(c.id,r.item_id,selected_quote.supplier_id);
 k_tx:=pg_current_xact_id();
 for row_to_issue in
  select x.* from budget_v2.pricing_line_routes x join budget_v2.pricing_offers o on o.id=x.selected_offer_id
  where x.comparison_id=c.id and o.comparison_supplier_id=selected_quote.supplier_id
   and o.alternative_key is null and o.alternative_description is null
   and budget_v2.pricing_quote_commercial_scope(c.id,x.item_id,selected_quote.supplier_id)=scope
  order by x.item_id for update of x
 loop
  if row_to_issue.stage is distinct from 'issue' or row_to_issue.recipient_id is distinct from p_role_owner
   or not coalesce(budget_v2.pricing_finance_role_owner_eligible(c,row_to_issue,'issue',p_role_owner,actor),false)
  then raise exception 'Every line must remain assigned to the same independent issuer' using errcode='42501';end if;
  insert into budget_v2.pricing_finance_role_context(tx,actor_id,item_id,comparison_id,position_version,stage,role_owner_id,reason)
  values(k_tx,actor,row_to_issue.item_id,c.id,row_to_issue.position_version,row_to_issue.stage,p_role_owner,reason);
 end loop;
 result:=public.budget_v2_pricing_issue_full_discount_group(p_item_id,p_po_reference,p_comment);
 delete from budget_v2.pricing_finance_role_context where tx=k_tx and actor_id=actor and comparison_id=c.id;
 return result;
end
$bundle$;
revoke all on function public.budget_v2_pricing_finance_role_issue_full_quote(bigint,integer,uuid,text,text,text) from public,anon;
grant execute on function public.budget_v2_pricing_finance_role_issue_full_quote(bigint,integer,uuid,text,text,text) to authenticated;

CREATE FUNCTION public.budget_v2_pricing_finance_role_inbox(
 p_stage text,p_before_item_id bigint default null,p_limit integer default 200
)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 with chosen as materialized (
  select r.item_id,r.comparison_id from budget_v2.pricing_line_routes r
  join budget_v2.pricing_comparisons c on c.id=r.comparison_id
  where budget_v2.pricing_finance_may_act_in_role(auth.uid())
   and c.status='line_workflow' and c.target_order_id is not null and not c.is_preliminary
   and r.stage=p_stage and p_stage in ('project','purchasing','finance','issue')
   and (p_before_item_id is null or r.item_id<p_before_item_id)
  order by r.item_id desc limit least(greatest(coalesce(p_limit,200),1),250)+1
 ), page as (select * from chosen order by item_id desc limit least(greatest(coalesce(p_limit,200),1),250))
 , allowed_comparisons as materialized (
  select distinct comparison_id id from page
 ), quote_values as materialized (
  select q.* from allowed_comparisons c cross join lateral budget_v2.pricing_quote_values(c.id) q
 )
 select jsonb_build_object('items',coalesce(jsonb_agg(jsonb_build_object(
  'item_id',i.id,'line',i.line_no,'code',i.item_code,'description',
  case when r.stage='project' and exists(
   select 1 from budget_v2.pricing_comparison_suppliers s where s.comparison_id=c.id
    and nullif(btrim(s.supplier_name_snapshot),'') is not null
    and strpos(lower(i.description),lower(btrim(s.supplier_name_snapshot)))>0
  ) then 'Description withheld for blind review' else i.description end,
  'quantity',i.quantity,'original_quantity',coalesce(first_edit.quantity,origin.quantity),'unit',i.unit,'comparison',c.comparison_no,'comparison_id',c.id,
  'revision_id',r.revision_id,'revision_no',revision.revision_no,
  'stage',r.stage,'resume_stage',r.resume_stage,'version',r.position_version,'can_act',false,
  'role_mode',true,'role_can_act',permission.can_act,'role_owner_id',r.recipient_id,
  'role_owner',coalesce(nullif(trim(owner.display_name),''),owner.username),
  'role_owner_name',coalesce(nullif(trim(owner.display_name),''),owner.username),
  'required_delivery_date',delivery.event_data->>'required_delivery_date',
  'po_reference',case when access.supervisor then r.po_reference end,
  'creator_comments',case when r.stage='project' and permission.can_act
   then budget_v2.pricing_blind_creator_comments(c.id,i.id) else '[]'::jsonb end,
  'offers',case when r.stage in ('purchasing','finance','issue','creator','completed') then (
 select coalesce(jsonb_agg(jsonb_build_object('id',o.id,'supplier',s.supplier_name_snapshot,
    'unit_price',case when (case when r.stage in ('issue','completed') then qv.issued_discount else qv.quote_discount end)>0
     then round((case when r.stage in ('issue','completed') then qv.issued_total else qv.base_total-qv.quote_discount end)/i.quantity,6) else o.net_unit_price_sar end,
    'line_total',case when r.stage in ('issue','completed') then qv.issued_total else qv.base_total-qv.quote_discount end,
    'line_total_before_quote_discount',qv.base_total,'quote_discount_allocated_sar',case when r.stage in ('issue','completed') then qv.issued_discount else qv.quote_discount end,
    'quote_discount_mode',qv.mode,'quote_discount_available',qv.has_quote_discount,'requires_group_issue',coalesce(qv.full_ready,false),'gross_unit_price',o.gross_unit_price_sar,
    'payment_terms',case when terms.revision_id is not null then terms.payment_terms else s.payment_terms end,
    'supply_terms',case when terms.revision_id is not null then terms.supply_terms else s.supply_terms end,
    'delivery_notes',case when terms.revision_id is not null then terms.delivery_notes else s.delivery_notes end,
    'revision_commercial_scope',terms.revision_id,'alternative_key',o.alternative_key,'alternative_description',o.alternative_description,'price_note',o.price_note) order by (o.alternative_key is not null),case when o.alternative_key is null then s.sort_order end,o.id,s.sort_order),'[]')
   from budget_v2.pricing_offers o join budget_v2.pricing_comparison_suppliers s
    on s.id=o.comparison_supplier_id and s.comparison_id=c.id left join quote_values qv on qv.offer_id=o.id
   left join budget_v2.pricing_revision_supplier_terms terms on terms.comparison_id=o.comparison_id
    and terms.revision_id=r.revision_id and terms.comparison_supplier_id=o.comparison_supplier_id
   where o.comparison_id=c.id and o.item_id=i.id
    and (r.stage not in ('issue','completed') or o.id=r.selected_offer_id)
  ) when r.stage='project' then (
 select coalesce(jsonb_agg(jsonb_build_object('supplier','Supplier '||a.ordinal,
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
   'acting_role_owner',r_owner.display_name,
   'acting_role',e.event_data#>>'{role_mode,acting_role}',
   'reference',case when access.supervisor then e.event_data->>'po_reference' end) order by e.id),'[]')
   from budget_v2.pricing_line_route_events e left join budget_v2.members m on m.user_id=e.actor_id
   left join budget_v2.members r_owner on r_owner.user_id::text=(e.event_data#>>'{role_mode,role_owner_id}')
   where e.item_id=i.id)
 ) order by c.comparison_no,i.line_no),'[]'),
 'next_before_item_id',case when (select count(*) from chosen)>(select count(*) from page)
  then (select min(item_id) from page) end)
 from page pg join budget_v2.pricing_line_routes r on r.item_id=pg.item_id
 join budget_v2.pricing_items i on i.id=r.item_id
 left join budget_v2.members owner on owner.user_id=r.recipient_id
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
 left join lateral (
  select e.event_data from budget_v2.pricing_line_route_events e
  where e.item_id=i.id and (e.from_stage='project' and e.to_stage='purchasing' and e.action='accept'
    or e.from_stage='creator' and e.action='resubmit')
  order by e.id desc limit 1
 ) delivery on true
 cross join (select true as supervisor) access
 cross join lateral (select budget_v2.pricing_finance_role_owner_eligible(c,r,r.stage,r.recipient_id,auth.uid()) as can_act) permission
$function$;
revoke all on function public.budget_v2_pricing_finance_role_inbox(text,bigint,integer) from public,anon;
grant execute on function public.budget_v2_pricing_finance_role_inbox(text,bigint,integer) to authenticated;

create function public.budget_v2_pricing_finance_role_mode_access()
returns boolean language sql stable security definer set search_path='' as $role_access$
 select coalesce(budget_v2.pricing_finance_may_act_in_role(auth.uid()),false);
$role_access$;
revoke all on function public.budget_v2_pricing_finance_role_mode_access() from public,anon;
grant execute on function public.budget_v2_pricing_finance_role_mode_access() to authenticated;

-- Creator's identity owns the new draft; the CFO always remains the real audit actor.
create table budget_v2.pricing_finance_created_comparisons (
 comparison_id bigint primary key references budget_v2.pricing_comparisons(id) on delete restrict,
 creator_id uuid not null,
 actor_id uuid not null,
 reason text not null check(length(reason) between 1 and 1000 and reason ~ '[^[:space:]]'),
 recorded_at timestamptz not null default clock_timestamp()
);
alter table budget_v2.pricing_finance_created_comparisons enable row level security;
revoke all on budget_v2.pricing_finance_created_comparisons from public,anon,authenticated;

create function budget_v2.pricing_finance_creator_eligible(p_creator uuid,p_department bigint)
returns boolean language sql stable set search_path='' as $creator$
 select p_creator is not null and p_department is not null and exists(
  select 1 from budget_v2.members m join budget_v2.pricing_members p using(user_id)
  where m.user_id=p_creator and m.active and m.removed_at is null and p.active and p.can_read and p.can_enter and p.can_add
   and (m.finance_admin and m.system_admin or exists(
    select 1 from budget_v2.member_department_access a where a.user_id=m.user_id and a.department_id=p_department
     and a.can_view and a.can_add
   ))
 );
$creator$;
revoke all on function budget_v2.pricing_finance_creator_eligible(uuid,bigint) from public,anon,authenticated;

create function public.budget_v2_pricing_finance_creator_candidates(p_order_id bigint,p_department_id bigint)
returns jsonb language sql stable security definer set search_path='' as $creators$
 select coalesce(jsonb_agg(jsonb_build_object('id',m.user_id,'name',coalesce(m.display_name,m.username))
  order by m.display_name,m.user_id),'[]')
 from budget_v2.members m where budget_v2.pricing_finance_may_act_in_role(auth.uid()) and m.user_id<>auth.uid()
  and budget_v2.pricing_finance_creator_eligible(m.user_id,p_department_id)
  and exists(select 1 from budget_v2.orders o where o.id=p_order_id and o.closed_at is null
   and (o.primary_department_id=p_department_id or exists(select 1 from budget_v2.order_departments d
    where d.order_id=o.id and d.department_id=p_department_id)));
$creators$;
revoke all on function public.budget_v2_pricing_finance_creator_candidates(bigint,bigint) from public,anon;
grant execute on function public.budget_v2_pricing_finance_creator_candidates(bigint,bigint) to authenticated;

create function public.budget_v2_pricing_finance_create_on_behalf(
 p_creator uuid,p_reason text,p_payload jsonb,p_terms jsonb default null
)
returns jsonb language plpgsql security definer set search_path='' as $create$
declare
 actor uuid:=auth.uid(); reason text; draft jsonb; comparison bigint; target bigint; department bigint;
begin
 if not coalesce(budget_v2.pricing_finance_may_act_in_role(actor),false) then
  raise exception 'Finance Manager permission required' using errcode='42501';end if;
 reason:=budget_v2.pricing_finance_role_reason(p_reason);
 if p_creator is null or p_creator=actor or jsonb_typeof(p_payload) is distinct from 'object'
  or octet_length(p_payload::text)>2500000 or nullif(p_payload->>'comparison_id','') is not null
 then raise exception 'Select a different eligible creator and enter a new comparison' using errcode='22023';end if;
 target:=nullif(p_payload->>'order_id','')::bigint;
 department:=nullif(p_payload->>'department_id','')::bigint;
 if not exists(select 1 from jsonb_array_elements(public.budget_v2_pricing_finance_creator_candidates(target,department)) m
  where m->>'id'=p_creator::text)
 then raise exception 'The selected creator cannot create a comparison for this request and department' using errcode='42501';end if;
 -- Call the normal tender writer as the actual authenticated Finance user.
 -- That function validates the catalog input, prices, department and request;
 -- text terms can be saved before changing draft ownership in this transaction.
 draft:=public.budget_v2_pricing_save_tender(p_payload);
 comparison:=(draft->>'id')::bigint;
 if p_terms is not null then
  if jsonb_typeof(p_terms) is distinct from 'array' or octet_length(p_terms::text)>350000
   or exists(select 1 from jsonb_array_elements(p_terms) x where x->>'quote_attachment_path' is not null)
  then raise exception 'Only supplier text terms can be assigned with this action; upload files through the usual authorized route';end if;
  perform public.budget_v2_pricing_save_supplier_terms(comparison,p_terms);
 end if;
 update budget_v2.pricing_comparisons c set created_by=p_creator
 where c.id=comparison and c.created_by=actor and c.status='draft' and not c.is_preliminary and c.target_order_id=target and c.department_id=department;
 if not found then raise exception 'The new comparison was not saved in the expected request and department';end if;
 insert into budget_v2.pricing_finance_created_comparisons(comparison_id,creator_id,actor_id,reason)
 values(comparison,p_creator,actor,reason);
 insert into budget_v2.pricing_audit_log(actor,entity_type,entity_id,action,details)
 values(actor,'comparison',comparison,'finance_created_on_behalf',jsonb_build_object('role_owner_id',p_creator,'role','creator','reason',reason));
 return draft||jsonb_build_object('role_owner_id',p_creator,'actual_actor_id',actor);
end
$create$;
revoke all on function public.budget_v2_pricing_finance_create_on_behalf(uuid,text,jsonb,jsonb) from public,anon;
grant execute on function public.budget_v2_pricing_finance_create_on_behalf(uuid,text,jsonb,jsonb) to authenticated;

create function public.budget_v2_pricing_finance_creator_send_options(p_comparison_id bigint,p_creator uuid)
returns jsonb language sql stable security definer set search_path='' as $choices$
 select coalesce(jsonb_agg(jsonb_build_object('id',m.user_id,'name',coalesce(m.display_name,m.username),'stage',dest.stage)
  order by dest.priority,m.display_name,m.user_id),'[]')
 from budget_v2.pricing_comparisons c join budget_v2.pricing_finance_created_comparisons draft on draft.comparison_id=c.id
 cross join (values('project',1),('purchasing',2)) dest(stage,priority)
 join budget_v2.members m on m.active and m.removed_at is null
  and budget_v2.pricing_initial_recipient(c,dest.stage,m.user_id,auth.uid())
  and (dest.stage<>'project' or budget_v2.project_manager_assigned_order(m.user_id,c.target_order_id,c.project_id))
 where c.id=p_comparison_id and c.created_by=p_creator and draft.creator_id=p_creator and c.status='draft'
   and not c.is_preliminary and c.target_order_id is not null
   and budget_v2.pricing_finance_may_act_in_role(auth.uid()) and budget_v2.pricing_finance_creator_eligible(p_creator,c.department_id);
$choices$;
revoke all on function public.budget_v2_pricing_finance_creator_send_options(bigint,uuid) from public,anon;
grant execute on function public.budget_v2_pricing_finance_creator_send_options(bigint,uuid) to authenticated;

create function public.budget_v2_pricing_finance_send_created_comparison(
 p_comparison_id bigint,p_creator uuid,p_destination text,p_recipient uuid,p_comment text,p_reason text
)
returns jsonb language plpgsql security definer set search_path='' as $send$
declare actor uuid:=auth.uid(); c budget_v2.pricing_comparisons%rowtype; reason text; note text:=nullif(btrim(p_comment),'');
begin
 if not coalesce(budget_v2.pricing_finance_may_act_in_role(actor),false) then
  raise exception 'Finance Manager permission required' using errcode='42501';end if;
 reason:=budget_v2.pricing_finance_role_reason(p_reason);
 if length(note)>2000 then raise exception 'Review note exceeds 2000 characters';end if;
 select * into c from budget_v2.pricing_comparisons where id=p_comparison_id for update;
 if not found or not exists(select 1
  from jsonb_array_elements(public.budget_v2_pricing_finance_creator_send_options(c.id,p_creator)) offered
  where offered->>'stage'=p_destination and offered->>'id'=p_recipient::text)
 then raise exception 'This draft, acting creator or next reviewer is not available' using errcode='42501';end if;
 if not exists(select 1 from budget_v2.pricing_items i where i.comparison_id=c.id)
  or exists(select 1 from budget_v2.pricing_items i where i.comparison_id=c.id and not exists(
   select 1 from budget_v2.pricing_offers o where o.comparison_id=c.id and o.item_id=i.id))
  or exists(select 1 from budget_v2.pricing_line_routes r where r.comparison_id=c.id)
 then raise exception 'Every item must have at least one offer and the draft must not be already routed';end if;
 insert into budget_v2.pricing_line_routes(item_id,comparison_id,stage,recipient_id)
 select id,c.id,p_destination,p_recipient from budget_v2.pricing_items where comparison_id=c.id;
 delete from budget_v2.pricing_awards where comparison_id=c.id;
 insert into budget_v2.pricing_line_route_events(item_id,actor_id,action,to_stage,comment,event_data)
 select item_id,actor,'sent',stage,coalesce(note,'Sent for review'),
  jsonb_build_object('recipient_id',p_recipient,'role_mode',jsonb_build_object('role_owner_id',p_creator,'acting_role','creator','reason',reason))
 from budget_v2.pricing_line_routes where comparison_id=c.id;
 update budget_v2.pricing_comparisons set status='line_workflow',submitted_at=now(),updated_at=now() where id=c.id;
 return jsonb_build_object('comparison_id',c.id,'stage',p_destination);
end
$send$;
revoke all on function public.budget_v2_pricing_finance_send_created_comparison(bigint,uuid,text,uuid,text,text) from public,anon;
grant execute on function public.budget_v2_pricing_finance_send_created_comparison(bigint,uuid,text,uuid,text,text) to authenticated;

-- Expose verified nominal role owner alongside the actual actor; reasons remain private.
create or replace function public.budget_v2_pricing_comparison_activity(p_comparison_id bigint,p_offset integer default 0)
returns jsonb language sql stable security definer set search_path='' as $$
 with access as (
  select c.*,auth.uid() as viewer,
   (budget_v2.pricing_workflow_supervisor(auth.uid()) or (c.created_by=auth.uid()
      and budget_v2.can_access_pricing_department(c.department_id,'read')
      and exists(select 1 from budget_v2.pricing_members pm where pm.user_id=auth.uid() and pm.active and pm.can_read))) as owner_or_supervisor,
   exists(select 1 from budget_v2.pricing_preliminary_reviews p where p.comparison_id=c.id
    and p.recipient=auth.uid() and p.state in ('in_review','awaiting_link')
    and budget_v2.pricing_preliminary_recipient(c,c.created_by,auth.uid(),p.recipient_role)) as preliminary_reviewer
  from budget_v2.pricing_comparisons c
  where c.id=p_comparison_id and exists(select 1 from budget_v2.members m where m.user_id=auth.uid() and m.active)
 ), visible_lines as (
  select r.item_id from access a join budget_v2.pricing_line_routes r on r.comparison_id=a.id
  where a.owner_or_supervisor or (r.stage in ('project','purchasing','finance','issue')
   and (r.recipient_id is null or r.recipient_id=a.viewer)
   and budget_v2.pricing_line_can_act(a.viewer,r.item_id,r.stage,a.project_id,a.department_id,a.created_by,r.finance_actor))
 ), events as (
  select e.id,1 as source,e.recorded_at as at,e.actor_id,e.action,e.from_stage,e.to_stage,i.line_no,
   e.action='resubmit' and (e.event_data->>'prior_specification' is distinct from e.event_data->>'specification') as specification_changed,
   case when jsonb_typeof(e.event_data->'revised_prices')='array' then jsonb_array_length(e.event_data->'revised_prices') else 0 end as price_edits,
   nullif(e.event_data->>'recipient_id','') as recipient,
   e.event_data#>>'{role_mode,role_owner_id}' as role_owner,e.event_data#>>'{role_mode,acting_role}' as acting_role
  from visible_lines v join budget_v2.pricing_line_route_events e on e.item_id=v.item_id
  join budget_v2.pricing_items i on i.id=e.item_id
  union all
  select b.id,0,b.created_at,b.actor,b.action,null,null,null,false,0,b.details->>'recipient',b.details->>'role_owner_id',b.details->>'role'
  from access a join budget_v2.pricing_audit_log b on b.entity_type='comparison' and b.entity_id=a.id
  where (a.owner_or_supervisor or a.preliminary_reviewer or exists(select 1 from visible_lines)) and (
   b.action in ('preliminary_review_send','preliminary_review_approve','preliminary_review_return','preliminary_review_withdraw',
    'preliminary_review_link','preliminary_review_budget','preliminary_review_archive','preliminary_review_reopen',
    'submitted','approved','returned','rejected','preliminary_linked_to_customer_po','pricing_creator_closed_rejected','finance_created_on_behalf')
   or b.action='created' and (
    b.created_at>a.submitted_at or exists(select 1 from budget_v2.pricing_audit_log old
     where old.entity_type='comparison' and old.entity_id=a.id and old.action in ('submitted','preliminary_review_send')
      and (old.created_at,old.id)<(b.created_at,b.id))
   )
  )
 ), page as (
  select events.* from events order by at desc,source desc,id desc
  limit 26 offset greatest(coalesce(p_offset,0),0)
 )
 select jsonb_build_object('has_more',(select count(*)>25 from page),'events',coalesce((
  select jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
    'at',p.at,'actor',coalesce(nullif(m.display_name,''),m.username,'Former user'),
    'action',p.action,'from_stage',p.from_stage,'to_stage',p.to_stage,'line',p.line_no,
    'specification_changed',p.specification_changed,'price_edits',p.price_edits,
    'recipient',coalesce(nullif(dest.display_name,''),dest.username),
    'role_owner',coalesce(nullif(role_owner.display_name,''),role_owner.username),
    'acting_role',p.acting_role
  )) order by p.at desc,p.source desc,p.id desc)
  from (select * from page order by at desc,source desc,id desc limit 25) p
  left join budget_v2.members m on m.user_id=p.actor_id
  left join budget_v2.members dest on dest.user_id::text=p.recipient
  left join budget_v2.members role_owner on role_owner.user_id::text=p.role_owner
 ),'[]'::jsonb))
$$;

notify pgrst,'reload schema';
