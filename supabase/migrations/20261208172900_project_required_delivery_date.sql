-- A project receipt date belongs to the signed-off line and its current review cycle.
-- Persist it alongside the existing acceptance event, in the very same transaction.
create function public.budget_v2_pricing_project_confirm_with_delivery(
 p_item_id bigint, p_version integer, p_comment text, p_recipient uuid,
 p_destination text, p_required_delivery_date date, p_quantity numeric default null
) returns text language plpgsql security definer set search_path='' as $fn$
declare
 actor uuid := auth.uid();
 current_stage text;
 result text;
 event_id bigint;
begin
 if actor is null then raise exception 'Sign in to confirm this item' using errcode='42501'; end if;
 if p_required_delivery_date is null or p_required_delivery_date not between date '1900-01-01' and date '9999-12-31' then
  raise exception 'Enter a valid required delivery date' using errcode='22023';
 end if;
 select r.stage into current_stage
 from budget_v2.pricing_line_routes r
 join budget_v2.pricing_comparisons c on c.id=r.comparison_id
 where r.item_id=p_item_id and r.stage='project' and r.position_version=p_version
   and budget_v2.pricing_line_can_act(actor,r.item_id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor)
 for update of r;
 if current_stage is distinct from 'project' or p_destination is distinct from 'purchasing' then
  raise exception 'A delivery date must be recorded during Project Manager confirmation' using errcode='42501';
 end if;
 -- Both existing calls revalidate actor, version and destination under the lock.
 if p_quantity is null then
  result:=public.budget_v2_pricing_line_advance_for_review(
   p_item_id,p_version,'accept',p_comment,p_recipient,p_destination,null,null,null,'[]'::jsonb);
 else
  result:=public.budget_v2_pricing_line_approve_with_quantity(
   p_item_id,p_version,p_comment,p_recipient,p_destination,null,p_quantity);
 end if;
 select e.id into event_id
 from budget_v2.pricing_line_route_events e
 where e.item_id=p_item_id and e.actor_id=actor
   and e.from_stage='project' and e.to_stage='purchasing' and e.action='accept'
 order by e.id desc limit 1;
 if event_id is null then raise exception 'The technical confirmation could not be recorded'; end if;
 update budget_v2.pricing_line_route_events
 set event_data=coalesce(event_data,'{}'::jsonb)||jsonb_build_object('required_delivery_date',p_required_delivery_date)
 where id=event_id;
 return result;
end;
$fn$;

-- Enrich only rows already authorized by the existing inbox. Never revive a date
-- from a previous revision or a confirmation that did not specify a date.
create function public.budget_v2_pricing_line_inbox_with_delivery()
returns jsonb language sql stable security definer set search_path='' as $fn$
 select coalesce(jsonb_agg(
  case when milestone.action='accept' and milestone.from_stage='project' then
   row_data.value||jsonb_strip_nulls(jsonb_build_object('required_delivery_date',milestone.event_data->>'required_delivery_date'))
  else row_data.value end order by row_data.position),'[]'::jsonb)
 from jsonb_array_elements(public.budget_v2_pricing_line_inbox())
  with ordinality as row_data(value,position)
 left join lateral (
  select e.action,e.from_stage,e.event_data
  from budget_v2.pricing_line_route_events e
  where e.item_id=(row_data.value->>'item_id')::bigint
   and ((e.action='accept' and e.from_stage='project' and e.to_stage='purchasing')
     or (e.action='resubmit' and e.from_stage='creator'))
  order by e.id desc limit 1
 ) milestone on true;
$fn$;

revoke all on function public.budget_v2_pricing_project_confirm_with_delivery(bigint,integer,text,uuid,text,date,numeric)
 from public,anon;
revoke all on function public.budget_v2_pricing_line_inbox_with_delivery() from public,anon;
grant execute on function public.budget_v2_pricing_project_confirm_with_delivery(bigint,integer,text,uuid,text,date,numeric)
 to authenticated;
grant execute on function public.budget_v2_pricing_line_inbox_with_delivery() to authenticated;
