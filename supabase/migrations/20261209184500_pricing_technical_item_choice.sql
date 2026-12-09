-- The PM confirms one specification, not a supplier. Other offers remain
-- historical evidence; the shared route and award guards exclude them.
create function budget_v2.pricing_confirmed_variant(p_item bigint)
returns text language sql stable set search_path='' as $fn$
 select e.event_data->>'variant_key' from budget_v2.pricing_line_route_events e
 where e.item_id=p_item and e.action='technical_specification_selected'
 and e.id>coalesce((select max(reset.id) from budget_v2.pricing_line_route_events reset
  where reset.item_id=p_item and reset.from_stage='creator' and reset.action='resubmit'),0)
 order by e.id desc limit 1
$fn$;
revoke all on function budget_v2.pricing_confirmed_variant(bigint) from public,anon,authenticated;

create function public.budget_v2_pricing_project_confirm_choice(
 p_item_id bigint,p_version integer,p_variant text,p_comment text,p_recipient uuid,
 p_destination text,p_quantity numeric default null,p_required_delivery_date date default null,
 p_role_owner uuid default null,p_reason text default null
)
returns text language plpgsql security definer set search_path='' as $fn$
declare
 actor uuid:=auth.uid(); c budget_v2.pricing_comparisons%rowtype; r budget_v2.pricing_line_routes%rowtype;
 choice text; matches integer; reason text; result text;
begin
 if actor is null or workspace_auth_private.first_login_blocks_session() then
  raise exception 'An active workflow session is required' using errcode='42501';
 end if;
 select c0.* into c from budget_v2.pricing_comparisons c0 join budget_v2.pricing_line_routes r0
  on r0.comparison_id=c0.id where r0.item_id=p_item_id for update of c0;
 if not found then raise exception 'This work item is unavailable' using errcode='42501'; end if;
 select * into strict r from budget_v2.pricing_line_routes where item_id=p_item_id for update;
 if c.status<>'line_workflow' or c.is_preliminary or r.stage<>'project'
   or r.position_version is distinct from p_version then
  raise exception 'This technical review changed. Refresh the queue.' using errcode='40001';
 end if;
 if p_role_owner is null then
  if p_reason is not null or r.recipient_id is distinct from actor
   or not coalesce(budget_v2.pricing_line_can_act(actor,p_item_id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor),false) then
   raise exception 'Only the assigned Project Manager may record this decision' using errcode='42501';
  end if;
 else
  if not coalesce(budget_v2.pricing_finance_may_act_in_role(actor),false)
   or r.recipient_id is distinct from p_role_owner
   or not coalesce(budget_v2.pricing_finance_role_owner_eligible(c,r,'project',p_role_owner,actor),false) then
   raise exception 'Finance Manager permission and the actual role owner are required' using errcode='42501';
  end if;
  reason:=budget_v2.pricing_finance_role_reason(p_reason);
 end if;
 if p_variant='original' and exists(select 1 from budget_v2.pricing_offers o
  where o.comparison_id=c.id and o.item_id=r.item_id and o.net_unit_price_sar is not null
   and nullif(btrim(o.alternative_description),'') is null) then
  choice:='original';
 else
  select min(v.key),count(distinct v.key) into choice,matches
  from budget_v2.pricing_offers o
  cross join lateral (select budget_v2.pricing_technical_variant_key(o.alternative_key,o.alternative_description) as key) v
  where o.comparison_id=c.id and o.item_id=r.item_id and o.net_unit_price_sar is not null
   and nullif(btrim(o.alternative_description),'') is not null
   and ((o.alternative_key is not null and p_variant=v.key)
      or (o.alternative_key is null and p_variant='legacy:'||btrim(budget_v2.pricing_blind_alternative(c.id,o.alternative_description))));
  if matches<>1 then raise exception 'Choose one available original or alternative specification' using errcode='22023'; end if;
 end if;
 insert into budget_v2.pricing_line_route_events(item_id,actor_id,action,from_stage,to_stage,comment,event_data)
 values(r.item_id,actor,'technical_specification_selected','project','project',p_comment,
  jsonb_strip_nulls(jsonb_build_object('variant_key',choice,'ui_variant',p_variant,'entry_version',r.position_version,
  'role_mode',case when p_role_owner is not null then jsonb_build_object(
   'role_owner_id',p_role_owner,'acting_role','project','entry_version',r.position_version,'reason',reason) end)));
 if p_role_owner is not null then
  result:=public.budget_v2_pricing_finance_act_as_role(p_item_id,p_version,'project',p_role_owner,'accept',reason,
   p_comment,p_recipient,p_destination,null,null,p_quantity,p_required_delivery_date);
 elsif p_required_delivery_date is not null then
  result:=public.budget_v2_pricing_project_confirm_with_delivery(p_item_id,p_version,p_comment,p_recipient,p_destination,
   p_required_delivery_date,p_quantity);
 elsif p_quantity is not null then
  result:=public.budget_v2_pricing_line_approve_with_quantity(p_item_id,p_version,p_comment,p_recipient,p_destination,null,p_quantity);
 else
  result:=public.budget_v2_pricing_line_advance_for_review(p_item_id,p_version,'accept',p_comment,p_recipient,p_destination,null,null);
 end if;
 if result is distinct from 'purchasing' then
  raise exception 'The technical choice was not forwarded to Purchasing.';
 end if;
 return result;
end
$fn$;
revoke all on function public.budget_v2_pricing_project_confirm_choice(bigint,integer,text,text,uuid,text,numeric,date,uuid,text) from public,anon,authenticated;
grant execute on function public.budget_v2_pricing_project_confirm_choice(bigint,integer,text,text,uuid,text,numeric,date,uuid,text) to authenticated;

create or replace function budget_v2.pricing_require_allowed_technical_variant(p_item bigint,p_offer bigint)
returns void language plpgsql stable set search_path='' as $fn$
declare selected text:=budget_v2.pricing_confirmed_variant(p_item); candidate text;
begin
 select coalesce(case when nullif(btrim(o.alternative_description),'') is not null
  then budget_v2.pricing_technical_variant_key(o.alternative_key,o.alternative_description) end,'original')
 into candidate from budget_v2.pricing_offers o where o.id=p_offer and o.item_id=p_item;
 if selected is not null and candidate is distinct from selected then
  raise exception 'This specification was not selected during technical review' using errcode='22023';
 end if;
 if selected is null and budget_v2.pricing_last_technical_variant_decision(p_item,candidate)='rejected' then
  raise exception 'This alternative was rejected during technical review' using errcode='22023';
 end if;
end
$fn$;

create or replace function budget_v2.pricing_guard_technical_variant_event()
returns trigger language plpgsql set search_path='' as $fn$
begin
 if new.action='accept' and new.from_stage='project' and new.to_stage='purchasing'
  and exists(select 1 from budget_v2.pricing_offers o where o.item_id=new.item_id
   and nullif(btrim(o.alternative_description),'') is not null and o.net_unit_price_sar is not null)
  and not exists(select 1 from budget_v2.pricing_line_route_events e where e.item_id=new.item_id
   and e.action='technical_specification_selected' and e.actor_id=new.actor_id and e.xmin::text=pg_current_xact_id()::xid::text)
 then
  raise exception 'Refresh and explicitly confirm one specification before sending to Purchasing' using errcode='22023';
 end if;
 if new.action='accept' and new.from_stage in ('purchasing','finance') and new.event_data ? 'offer_id' then
  perform budget_v2.pricing_require_allowed_technical_variant(new.item_id,(new.event_data->>'offer_id')::bigint);
 end if;
 return new;
end
$fn$;

-- Mark offer eligibility on already-authorized queue data without copying any
-- unblinded attributes into the Project Manager's view.
create function budget_v2.pricing_mark_technical_choice(p_row jsonb)
returns jsonb language sql stable set search_path='' as $fn$
 with chosen as (select budget_v2.pricing_confirmed_variant((p_row->>'item_id')::bigint) as variant)
 select case when chosen.variant is null then p_row else p_row||jsonb_build_object(
  'technical_choice',true,
  'offers',coalesce((
   select jsonb_agg(o.val||jsonb_build_object('technical_selected',
    coalesce(case when nullif(btrim(p.alternative_description),'') is not null
     then budget_v2.pricing_technical_variant_key(p.alternative_key,p.alternative_description) end,'original')=chosen.variant)
     order by o.pos)
   from jsonb_array_elements(p_row->'offers') with ordinality o(val,pos)
   left join budget_v2.pricing_offers p on p.id=(o.val->>'id')::bigint and p.item_id=(p_row->>'item_id')::bigint
  ),'[]'::jsonb))
 end from chosen
$fn$;
revoke all on function budget_v2.pricing_mark_technical_choice(jsonb) from public,anon,authenticated;

create or replace function public.budget_v2_pricing_line_inbox_with_technical_alternatives()
returns jsonb language sql stable security definer set search_path='' as $fn$
 select coalesce(jsonb_agg(
  (case when row.value->>'stage'='project' then budget_v2.pricing_blind_technical_price_notes(row.value) else budget_v2.pricing_mark_technical_choice(row.value) end)
  ||jsonb_build_object('technical_alternatives',
   budget_v2.pricing_technical_variant_states((row.value->>'item_id')::bigint,row.value->>'stage'='project'))
  order by row.position),'[]'::jsonb)
 from jsonb_array_elements(public.budget_v2_pricing_line_inbox_with_delivery()) with ordinality row(value,position)
$fn$;

create or replace function public.budget_v2_pricing_finance_role_inbox_with_technical_alternatives(
 p_stage text,p_before_item_id bigint default null,p_limit integer default 200)
returns jsonb language sql stable security definer set search_path='' as $fn$
 with base as materialized (select public.budget_v2_pricing_finance_role_inbox(p_stage,p_before_item_id,p_limit) as val)
 select base.val||jsonb_build_object('items',coalesce((
  select jsonb_agg((case when p_stage='project' then budget_v2.pricing_blind_technical_price_notes(row.value) else budget_v2.pricing_mark_technical_choice(row.value) end)
   ||jsonb_build_object('technical_alternatives',
   budget_v2.pricing_technical_variant_states((row.value->>'item_id')::bigint,p_stage='project')) order by row.position)
  from jsonb_array_elements(base.val->'items') with ordinality row(value,position)
 ),'[]'::jsonb)) from base
$fn$;

notify pgrst,'reload schema';
