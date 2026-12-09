-- Direct, narrowly scoped action for a fully prepared saved draft. It does not
-- edit quotations, write attachments, alter the original author or bypass a stage.
create function budget_v2.pricing_saved_draft_dispatchable(c budget_v2.pricing_comparisons,p_actor uuid)
returns boolean language sql stable set search_path='' as $eligible$
 select c.id is not null and c.status in ('draft','returned') and not c.is_preliminary and c.target_order_id is not null
 and p_actor is distinct from c.created_by and budget_v2.pricing_takeover_scope(p_actor,c.department_id)
 and not exists(select 1 from budget_v2.pricing_line_routes r where r.comparison_id=c.id)
 and exists(select 1 from budget_v2.pricing_items i where i.comparison_id=c.id)
 and not exists(select 1 from budget_v2.pricing_items i where i.comparison_id=c.id and not exists (
  select 1 from budget_v2.pricing_offers o where o.comparison_id=c.id and o.item_id=i.id
 ));
$eligible$;
revoke all on function budget_v2.pricing_saved_draft_dispatchable(budget_v2.pricing_comparisons,uuid)
 from public,anon,authenticated;

create function public.budget_v2_pricing_saved_draft_cover_queue()
returns jsonb language sql stable security definer set search_path='' as $queue$
 select coalesce(jsonb_agg(x.row_data order by x.comparison_id desc),'[]') from (
  select c.id comparison_id,jsonb_build_object('kind','draft_dispatch','comparison_id',c.id,
   'comparison',c.comparison_no,'stage','creator','updated_at',c.updated_at,
   'assignee',coalesce(nullif(m.display_name,''),m.username,'Original creator')
  ) row_data
  from budget_v2.pricing_comparisons c left join budget_v2.members m on m.user_id=c.created_by
  where budget_v2.pricing_saved_draft_dispatchable(c,auth.uid())
  order by c.id desc limit 500
 ) x;
$queue$;
revoke all on function public.budget_v2_pricing_saved_draft_cover_queue() from public,anon;
grant execute on function public.budget_v2_pricing_saved_draft_cover_queue() to authenticated;

create function public.budget_v2_pricing_draft_cover_dispatch_options(p_comparison_id bigint,p_updated_at timestamptz)
returns jsonb language sql stable security definer set search_path='' as $options$
 select coalesce(jsonb_agg(jsonb_build_object('stage',s.stage,'id',m.user_id,
  'name',coalesce(nullif(m.display_name,''),m.username,'Reviewer')) order by s.priority,m.display_name,m.user_id),'[]')
 from budget_v2.pricing_comparisons c
 cross join (values ('project',1),('purchasing',2)) s(stage,priority)
 join budget_v2.members m on m.active and m.removed_at is null
  and budget_v2.pricing_initial_recipient(c,s.stage,m.user_id,auth.uid())
  and (s.stage<>'project' or budget_v2.project_manager_assigned_order(m.user_id,c.target_order_id,c.project_id))
 where c.id=p_comparison_id and c.updated_at=p_updated_at and budget_v2.pricing_saved_draft_dispatchable(c,auth.uid());
$options$;
revoke all on function public.budget_v2_pricing_draft_cover_dispatch_options(bigint,timestamptz) from public,anon;
grant execute on function public.budget_v2_pricing_draft_cover_dispatch_options(bigint,timestamptz) to authenticated;

create function public.budget_v2_pricing_send_draft_on_behalf(
 p_comparison_id bigint,p_updated_at timestamptz,p_destination text,p_recipient uuid,p_reason text
) returns jsonb language plpgsql security definer set search_path='' as $dispatch$
declare
 c budget_v2.pricing_comparisons%rowtype; actor uuid:=auth.uid();
 reason text:=nullif(regexp_replace(p_reason,'^[[:space:]]+|[[:space:]]+$','','g'),'');
begin
 if reason is null or length(reason)>1000 then raise exception 'Enter a reason, up to 1000 characters' using errcode='22023';end if;
 select * into c from budget_v2.pricing_comparisons x where x.id=p_comparison_id
  and budget_v2.pricing_takeover_scope(actor,x.department_id) for update;
 if not found or not coalesce(budget_v2.pricing_saved_draft_dispatchable(c,actor),false)
 then raise exception 'This saved draft is not available or is not ready for review' using errcode='42501';end if;
 if c.updated_at is distinct from p_updated_at then raise exception 'The draft changed. Refresh the queue' using errcode='40001';end if;
 if not exists (
  select 1 from jsonb_array_elements(public.budget_v2_pricing_draft_cover_dispatch_options(c.id,c.updated_at)) x
  where x->>'stage'=p_destination and x->>'id'=p_recipient::text
 ) then raise exception 'Select an eligible first reviewer' using errcode='42501';end if;
 -- Do not rely on a selected award in a creator draft; awards are always reset on send, as in normal dispatch.
 insert into budget_v2.pricing_line_routes(item_id,comparison_id,stage,recipient_id)
 select i.id,c.id,p_destination,p_recipient from budget_v2.pricing_items i where i.comparison_id=c.id;
 delete from budget_v2.pricing_awards where comparison_id=c.id;
 insert into budget_v2.pricing_line_route_events(item_id,actor_id,action,to_stage,comment,event_data)
 select r.item_id,actor,'sent',r.stage,'Draft sent on behalf of the creator',
  jsonb_build_object('recipient_id',p_recipient,'acted_on_behalf_of',c.created_by)
 from budget_v2.pricing_line_routes r where r.comparison_id=c.id;
 insert into budget_v2.pricing_audit_log(actor,entity_type,entity_id,action,details)
 values(actor,'comparison',c.id,'draft_sent_on_behalf',
  jsonb_build_object('acted_on_behalf_of',c.created_by,'recipient',p_recipient,'stage',p_destination,'reason',reason));
 update budget_v2.pricing_comparisons set status='line_workflow',submitted_at=now(),updated_at=now() where id=c.id;
 return jsonb_build_object('comparison_id',c.id,'stage',p_destination);
end
$dispatch$;
revoke all on function public.budget_v2_pricing_send_draft_on_behalf(bigint,timestamptz,text,uuid,text) from public,anon;
grant execute on function public.budget_v2_pricing_send_draft_on_behalf(bigint,timestamptz,text,uuid,text) to authenticated;

CREATE OR REPLACE FUNCTION budget_v2.pricing_line_can_act(p_user uuid, p_item bigint, p_stage text, p_project bigint, p_department bigint, p_creator uuid, p_finance_actor uuid)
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
  where p_stage in ('project','purchasing','finance','issue') and e.item_id=p_item
  and e.action in ('sent','resubmit') and e.actor_id=p_user and e.event_data->>'acted_on_behalf_of' is not null
  and e.id>=coalesce((
   select max(last_cycle.id) from budget_v2.pricing_line_route_events last_cycle
   where last_cycle.item_id=p_item and last_cycle.from_stage='creator' and last_cycle.action='resubmit'
  ),0))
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

notify pgrst,'reload schema';
