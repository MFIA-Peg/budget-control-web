-- Explicit Finance-only exception for the current Project, Purchasing or Finance
-- review step. Does not grant another identity or eligibility to issue a PO.
alter table budget_v2.pricing_line_routes
 add column finance_override_required boolean not null default false;

create table budget_v2.pricing_finance_line_overrides (
 item_id bigint not null,
 comparison_id bigint not null,
 route_version integer not null,
 stage text not null check(stage in ('project','purchasing','finance')),
 prior_assignee uuid,
 actor_id uuid not null,
 operation text not null check(operation in ('takeover','restore')),
 reason text not null check(length(reason) between 1 and 1000 and reason ~ '[^[:space:]]'),
 recorded_at timestamptz not null default clock_timestamp(),
 primary key(item_id,route_version)
);
alter table budget_v2.pricing_finance_line_overrides enable row level security;
revoke all on budget_v2.pricing_finance_line_overrides from public,anon,authenticated;

create function budget_v2.pricing_is_finance_override_actor(p_actor uuid)
returns boolean language sql stable set search_path='' as $finance$
 select p_actor is not null
  and (p_actor is distinct from auth.uid() or not workspace_auth_private.first_login_blocks_session())
  and exists(select 1 from budget_v2.members m where m.user_id=p_actor and m.active and m.removed_at is null and m.finance_admin);
$finance$;
revoke all on function budget_v2.pricing_is_finance_override_actor(uuid) from public,anon,authenticated;

create function budget_v2.pricing_finance_has_active_override(r budget_v2.pricing_line_routes,p_actor uuid)
returns boolean language sql stable set search_path='' as $active$
 select r.recipient_id=p_actor and budget_v2.pricing_is_finance_override_actor(p_actor) and exists (
  select 1 from budget_v2.pricing_finance_line_overrides k
  where k.item_id=r.item_id and k.comparison_id=r.comparison_id and k.route_version=r.position_version
   and k.stage=r.stage and k.actor_id=p_actor and k.operation='takeover'
 );
$active$;
revoke all on function budget_v2.pricing_finance_has_active_override(budget_v2.pricing_line_routes,uuid)
 from public,anon,authenticated;

-- Let a covered reviewer hand the item to the next reviewer role under a
-- pending Finance assignment when no separate person has that role. A pending
-- assignment is NOT authority to perform it; a new reasoned claim is required.
create function budget_v2.pricing_finance_deferred_recipient(
 c budget_v2.pricing_comparisons,r budget_v2.pricing_line_routes,p_stage text,p_recipient uuid,p_actor uuid
)
returns boolean language sql stable set search_path='' as $defer$
 select c.status='line_workflow' and not c.is_preliminary and c.target_order_id is not null
  and budget_v2.pricing_is_finance_override_actor(p_recipient)
  and (
   (p_recipient=p_actor and budget_v2.pricing_finance_has_active_override(r,p_actor)
    and ((r.stage='project' and p_stage='purchasing') or (r.stage='purchasing' and p_stage='finance')))
   or (r.stage='purchasing' and p_stage='finance' and p_recipient<>p_actor and (
     p_recipient=c.created_by or exists (
      select 1 from budget_v2.pricing_line_route_events e
      join budget_v2.pricing_finance_line_overrides k on k.item_id=e.item_id and k.actor_id=e.actor_id
        and k.route_version=(e.event_data#>>'{finance_override,route_version}')::integer and k.operation='takeover'
      where e.item_id=r.item_id and e.actor_id=p_recipient and e.from_stage in ('project','purchasing') and e.action='accept'
       and e.id>coalesce((select max(restart.id) from budget_v2.pricing_line_route_events restart
        where restart.item_id=r.item_id and restart.from_stage='creator' and restart.action='resubmit'),0)
     ))
    and not budget_v2.pricing_line_can_act(p_recipient,r.item_id,p_stage,c.project_id,c.department_id,c.created_by,r.finance_actor))
  );
$defer$;
revoke all on function budget_v2.pricing_finance_deferred_recipient(budget_v2.pricing_comparisons,budget_v2.pricing_line_routes,text,uuid,uuid)
 from public,anon,authenticated;

create function public.budget_v2_pricing_finance_takeover_queue()
returns jsonb language sql stable security definer set search_path='' as $queue$
 select jsonb_build_object('authorized',budget_v2.pricing_is_finance_override_actor(auth.uid()),
  'items',coalesce(jsonb_agg(x.row_data order by x.comparison_id desc,x.line_no),'[]')) from (
  select r.comparison_id,i.line_no,jsonb_build_object('kind','finance_override','item_id',r.item_id,
   'version',r.position_version,'comparison_id',r.comparison_id,'comparison',c.comparison_no,'stage',r.stage,
   'line',i.line_no,'assignee',case when r.finance_override_required and r.recipient_id=auth.uid() then
    coalesce(nullif(trim(p.display_name),''),p.username,'Finance Manager')||' · pending role assignment'
    else coalesce(nullif(trim(p.display_name),''),p.username,case r.stage when 'project' then 'Project Manager role'
     when 'purchasing' then 'Purchasing Reviewer role' else 'Finance Reviewer role' end) end,
   'requires_override',r.finance_override_required,'assigned_to_me',r.recipient_id=auth.uid()
  ) row_data
  from budget_v2.pricing_line_routes r join budget_v2.pricing_comparisons c on c.id=r.comparison_id
  join budget_v2.pricing_items i on i.id=r.item_id left join budget_v2.members p on p.user_id=r.recipient_id
  where budget_v2.pricing_is_finance_override_actor(auth.uid()) and c.status='line_workflow'
   and not c.is_preliminary and c.target_order_id is not null and r.stage in ('project','purchasing','finance')
   and (r.recipient_id is distinct from auth.uid() or c.created_by=auth.uid() or r.finance_override_required
    or not budget_v2.pricing_line_can_act(auth.uid(),r.item_id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor))
   and not exists(select 1 from budget_v2.pricing_finance_line_overrides q where q.item_id=r.item_id
    and q.route_version=r.position_version and q.operation='takeover')
   and not exists(select 1 from budget_v2.pricing_line_takeovers q where q.item_id=r.item_id
    and q.route_version=r.position_version and q.operation='takeover')
  order by r.comparison_id desc,i.line_no limit 500
 ) x;
$queue$;
revoke all on function public.budget_v2_pricing_finance_takeover_queue() from public,anon;
grant execute on function public.budget_v2_pricing_finance_takeover_queue() to authenticated;

create function public.budget_v2_pricing_finance_active_overrides()
returns jsonb language sql stable security definer set search_path='' as $queue$
 select coalesce(jsonb_agg(jsonb_build_object('kind','finance_override','item_id',r.item_id,'version',r.position_version,
  'comparison_id',r.comparison_id,'comparison',c.comparison_no,'stage',r.stage,'line',i.line_no,'mine',r.recipient_id=auth.uid(),
  'assignee',coalesce(nullif(trim(p.display_name),''),p.username,case r.stage when 'project' then 'Project Manager role'
   when 'purchasing' then 'Purchasing Reviewer role' else 'Finance Reviewer role' end)
 ) order by r.comparison_id desc,i.line_no),'[]')
 from budget_v2.pricing_line_routes r join budget_v2.pricing_comparisons c on c.id=r.comparison_id
 join budget_v2.pricing_items i on i.id=r.item_id
 join budget_v2.pricing_finance_line_overrides k on k.item_id=r.item_id and k.route_version=r.position_version
  and k.actor_id=r.recipient_id and k.operation='takeover'
 left join budget_v2.members p on p.user_id=k.prior_assignee
 where c.status='line_workflow' and budget_v2.pricing_is_finance_override_actor(auth.uid());
$queue$;
revoke all on function public.budget_v2_pricing_finance_active_overrides() from public,anon;
grant execute on function public.budget_v2_pricing_finance_active_overrides() to authenticated;

create function public.budget_v2_pricing_finance_take_over_line(p_item_id bigint,p_version integer,p_reason text,p_restore boolean default false)
returns jsonb language plpgsql security definer set search_path='' as $cover$
declare
 actor uuid:=auth.uid(); reason text:=nullif(regexp_replace(p_reason,'^[[:space:]]+|[[:space:]]+$','','g'),'');
 c budget_v2.pricing_comparisons%rowtype; r budget_v2.pricing_line_routes%rowtype;
 active_claim budget_v2.pricing_finance_line_overrides%rowtype; next_owner uuid;
begin
 if not budget_v2.pricing_is_finance_override_actor(actor) then raise exception 'Finance Manager permission required' using errcode='42501';end if;
 if reason is null or length(reason)>1000 then raise exception 'Enter a reason, up to 1000 characters' using errcode='22023';end if;
 select c0.* into c from budget_v2.pricing_comparisons c0 join budget_v2.pricing_line_routes r0
  on r0.comparison_id=c0.id where r0.item_id=p_item_id for update of c0;
 if not found or c.status is distinct from 'line_workflow' or c.is_preliminary or c.target_order_id is null
  then raise exception 'This review line is unavailable' using errcode='42501';end if;
 select * into strict r from budget_v2.pricing_line_routes where item_id=p_item_id for update;
 if r.position_version is distinct from p_version then raise exception 'This assignment changed. Refresh the queue.' using errcode='40001';end if;
 if r.stage not in ('project','purchasing','finance') then raise exception 'This phase cannot use Finance override' using errcode='42501';end if;
 select * into active_claim from budget_v2.pricing_finance_line_overrides k where k.item_id=r.item_id
  and k.route_version=r.position_version and k.stage=r.stage and k.actor_id=r.recipient_id and k.operation='takeover';
 if p_restore is true then
  if active_claim.item_id is null then raise exception 'This Finance override is no longer active' using errcode='42501';end if;
  next_owner:=active_claim.prior_assignee;
 else
  if active_claim.item_id is not null or exists(select 1 from budget_v2.pricing_line_takeovers k
     where k.item_id=r.item_id and k.route_version=r.position_version and k.operation='takeover')
   or (r.recipient_id=actor and actor<>c.created_by and not r.finance_override_required
     and budget_v2.pricing_line_can_act(actor,r.item_id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor))
  then raise exception 'This step already has an acting owner or does not need Finance override' using errcode='42501';end if;
  next_owner:=actor;
 end if;
 update budget_v2.pricing_line_routes set recipient_id=next_owner,position_version=r.position_version+1,updated_at=now()
  where item_id=r.item_id;
 insert into budget_v2.pricing_finance_line_overrides(item_id,comparison_id,route_version,stage,prior_assignee,actor_id,operation,reason)
 values(r.item_id,c.id,r.position_version+1,r.stage,r.recipient_id,actor,case when p_restore is true then 'restore' else 'takeover' end,reason);
  insert into budget_v2.pricing_line_route_events(item_id,actor_id,action,from_stage,to_stage,comment,event_data)
 values(r.item_id,actor,case when p_restore is true then 'finance_override_restored' else 'finance_override_claimed' end,
  null,r.stage,case when p_restore is true then 'Finance override assignment restored' else 'Finance override assignment claimed' end,
  jsonb_build_object('recipient_id',next_owner,'finance_override_assignment',jsonb_build_object(
   'route_version',r.position_version+1,'acting_role',r.stage,'prior_assignee',r.recipient_id
  )));
 return jsonb_build_object('item_id',r.item_id,'version',r.position_version+1,'stage',r.stage);
end
$cover$;
revoke all on function public.budget_v2_pricing_finance_take_over_line(bigint,integer,text,boolean) from public,anon;
grant execute on function public.budget_v2_pricing_finance_take_over_line(bigint,integer,text,boolean) to authenticated;

CREATE OR REPLACE FUNCTION budget_v2.pricing_line_can_act(p_user uuid, p_item bigint, p_stage text, p_project bigint, p_department bigint, p_creator uuid, p_finance_actor uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 select case when exists (
  select 1 from budget_v2.pricing_line_routes fr join budget_v2.pricing_finance_line_overrides fk
   on fk.item_id=fr.item_id and fk.route_version=fr.position_version and fk.operation='takeover'
  where fr.item_id=p_item and fr.stage=p_stage and p_stage in ('project','purchasing','finance')
 ) then exists (
  select 1 from budget_v2.pricing_line_routes fr join budget_v2.pricing_comparisons fc on fc.id=fr.comparison_id
  where fr.item_id=p_item and fr.stage=p_stage and fc.status='line_workflow'
   and not fc.is_preliminary and fc.target_order_id is not null
   and budget_v2.pricing_finance_has_active_override(fr,p_user)
 )
 when exists (
  select 1 from budget_v2.pricing_line_routes fr where fr.item_id=p_item and fr.stage=p_stage
   and fr.finance_override_required
 ) and p_stage in ('project','purchasing','finance') then false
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
 and not exists (select 1 from budget_v2.pricing_line_route_events fe
  where p_stage in ('purchasing','finance','issue') and fe.item_id=p_item and fe.actor_id=p_user
    and fe.from_stage is distinct from p_stage and fe.event_data ? 'finance_override'
    and fe.id>coalesce((select max(cycle.id) from budget_v2.pricing_line_route_events cycle
     where cycle.item_id=p_item and cycle.from_stage='creator' and cycle.action='resubmit'),0)
 )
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
 select coalesce(budget_v2.pricing_finance_deferred_recipient(c,r,p_stage,p_recipient,p_actor),false)
 or ((p_recipient<>p_actor or (p_stage='finance' and c.target_order_id is not null
   and not c.is_preliminary and budget_v2.pricing_finance_overlap_granted(p_recipient))) and budget_v2.pricing_line_can_act(p_recipient,r.item_id,p_stage,c.project_id,c.department_id,c.created_by,
    case when p_stage='issue' then p_actor else r.finance_actor end))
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
   and r.stage in ('project','purchasing','finance','issue') and not r.finance_override_required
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
  or r.stage not in ('project','purchasing','finance','issue') or r.finance_override_required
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

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_line_advance_for_review(p_item_id bigint, p_version integer, p_action text, p_comment text, p_recipient uuid, p_destination text, p_offer_id bigint DEFAULT NULL::bigint, p_po_reference text DEFAULT NULL::text, p_description text DEFAULT NULL::text, p_revised_prices jsonb DEFAULT '[]'::jsonb)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare c budget_v2.pricing_comparisons%rowtype; r budget_v2.pricing_line_routes%rowtype;
 next_stage text; resume text; note text:=nullif(btrim(p_comment),''); item_description text;
 previous_description text; revised jsonb; offer_before numeric; price_changes jsonb:='[]';
 deferred boolean:=false; finance_claim budget_v2.pricing_finance_line_overrides%rowtype;
begin
 select c0.* into c from budget_v2.pricing_comparisons c0
 join budget_v2.pricing_line_routes r0 on r0.comparison_id=c0.id
 where r0.item_id=p_item_id for update of c0;
 select * into r from budget_v2.pricing_line_routes where item_id=p_item_id for update;
 if c.status is distinct from 'line_workflow' or r.position_version is distinct from p_version
  then raise exception 'This line changed. Refresh your queue'; end if;
 if not coalesce(budget_v2.pricing_line_can_act(auth.uid(),p_item_id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor),false)
  then raise exception 'Your current role or an earlier action prevents this movement' using errcode='42501'; end if;
 if budget_v2.pricing_finance_has_active_override(r,auth.uid()) then
  select * into finance_claim from budget_v2.pricing_finance_line_overrides f
  where f.item_id=r.item_id and f.route_version=r.position_version and f.operation='takeover';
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
 deferred:=coalesce(budget_v2.pricing_finance_deferred_recipient(c,r,next_stage,p_recipient,auth.uid()),false);
 if not deferred and next_stage not in ('creator','completed','cancelled') and not exists (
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
 update budget_v2.pricing_line_routes set stage=next_stage,recipient_id=p_recipient,finance_override_required=deferred,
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
  'finance_override_required_next',case when deferred then true end,
  'finance_override',case when finance_claim.item_id is not null then jsonb_build_object(
    'route_version',finance_claim.route_version,'acting_role',finance_claim.stage,'prior_assignee',finance_claim.prior_assignee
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

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_line_review_recipients(p_item_id bigint, p_version integer, p_destination text)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select coalesce(jsonb_agg(jsonb_build_object('id',m.user_id,'name',m.display_name,'requires_finance_override',coalesce(
  budget_v2.pricing_finance_deferred_recipient(c,r,destination.stage,m.user_id,auth.uid()),false),
  'requires_override',coalesce(budget_v2.pricing_finance_deferred_recipient(c,r,destination.stage,m.user_id,auth.uid()),false)
 ) order by m.display_name,m.user_id),'[]')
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

create function public.budget_v2_pricing_finance_override_access()
returns boolean language sql stable security definer set search_path='' as $access$
 select budget_v2.pricing_is_finance_override_actor(auth.uid());
$access$;
revoke all on function public.budget_v2_pricing_finance_override_access() from public,anon;
grant execute on function public.budget_v2_pricing_finance_override_access() to authenticated;

-- Finance oversight is read-only and contains no supplier identity, unit price,
-- free text from ordinary review decisions; current position rows include item titles.
create function public.budget_v2_pricing_finance_override_movement_log(
 p_comparison_id bigint default null,p_before_event_id bigint default null,p_before_item_id bigint default null,
 p_limit integer default 100,p_offset integer default null
)
returns jsonb language plpgsql stable security definer set search_path='' as $log$
declare
 max_rows integer:=least(greatest(coalesce(p_limit,100),1),250);
 skip_rows integer:=greatest(0,coalesce(p_offset,0));
begin
 if not budget_v2.pricing_is_finance_override_actor(auth.uid()) then
  raise exception 'Finance Manager permission required' using errcode='42501';
 end if;
 return (
  with event_rows as materialized (
   select e.id,jsonb_build_object('event_id',e.id,'item_id',i.id,'line',i.line_no,'comparison_id',c.id,
    'comparison',c.comparison_no,'action',e.action,'from_stage',e.from_stage,'to_stage',e.to_stage,
    'actor',coalesce(nullif(trim(a.display_name),''),a.username,'Unknown user'),'actor_id',e.actor_id,
    'recipient',coalesce(nullif(trim(d.display_name),''),d.username),'recorded_at',e.recorded_at,
    'finance_override',(k.item_id is not null),
    'prior_assignee',coalesce(nullif(trim(o.display_name),''),o.username,case when k.item_id is not null then
     case k.stage when 'project' then 'Project Manager role' when 'purchasing' then 'Purchasing Reviewer role' else 'Finance Reviewer role' end
    end),
    'override_reason',k.reason,'requires_override_next',coalesce(e.event_data->>'finance_override_required_next'='true',false)
   ) row_data
   from budget_v2.pricing_line_route_events e join budget_v2.pricing_items i on i.id=e.item_id
   join budget_v2.pricing_comparisons c on c.id=i.comparison_id
   left join budget_v2.members a on a.user_id=e.actor_id
   left join budget_v2.members d on d.user_id::text=(e.event_data->>'recipient_id')
   left join budget_v2.pricing_finance_line_overrides k on k.item_id=e.item_id and k.actor_id=e.actor_id
    and k.route_version=nullif(coalesce(e.event_data#>>'{finance_override,route_version}',
      e.event_data#>>'{finance_override_assignment,route_version}'),'')::integer
   left join budget_v2.members o on o.user_id=k.prior_assignee
   where (p_comparison_id is null or c.id=p_comparison_id)
    and (p_before_event_id is null or e.id<p_before_event_id)
   order by e.id desc limit max_rows+1 offset (case when p_before_event_id is null then skip_rows else 0 end)
  ), line_rows as materialized (
   select i.id item_id,jsonb_build_object('item_id',i.id,'line',i.line_no,'comparison_id',c.id,
     'comparison',c.comparison_no,'title',i.description,'comparison_title',c.title,'stage',coalesce(r.stage,c.status),
     'assignee',coalesce(nullif(trim(a.display_name),''),a.username),
     'updated_at',coalesce(r.updated_at,c.updated_at),'requires_override',coalesce(r.finance_override_required,false)) row_data
   from budget_v2.pricing_items i join budget_v2.pricing_comparisons c on c.id=i.comparison_id
   left join budget_v2.pricing_line_routes r on r.item_id=i.id
   left join budget_v2.members a on a.user_id=coalesce(r.recipient_id,case when r.item_id is null then c.created_by end)
   where (p_comparison_id is null or c.id=p_comparison_id)
    and (p_before_item_id is null or i.id<p_before_item_id)
   order by i.id desc limit max_rows+1
  )
  select jsonb_build_object('events',coalesce((select jsonb_agg(x.row_data order by x.id desc)
    from (select * from event_rows order by id desc limit max_rows) x),'[]'),
   'next_before_event_id',case when (select count(*) from event_rows)>max_rows
    then (select id from event_rows order by id desc offset max_rows-1 limit 1) end,
   'next_offset',case when (select count(*) from event_rows)>max_rows then skip_rows+max_rows end,
   'lines',coalesce((select jsonb_agg(x.row_data order by x.item_id desc)
    from (select * from line_rows order by item_id desc limit max_rows) x),'[]'),
   'next_before_item_id',case when (select count(*) from line_rows)>max_rows
    then (select item_id from line_rows order by item_id desc offset max_rows-1 limit 1) end)
 );
end
$log$;
revoke all on function public.budget_v2_pricing_finance_override_movement_log(bigint,bigint,bigint,integer,integer)
 from public,anon;
grant execute on function public.budget_v2_pricing_finance_override_movement_log(bigint,bigint,bigint,integer,integer)
 to authenticated;
notify pgrst,'reload schema';
