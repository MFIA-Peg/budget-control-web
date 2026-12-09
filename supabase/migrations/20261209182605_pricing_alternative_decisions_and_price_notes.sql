-- Technical suitability records are independent of the original item’s routing.
-- The existing append-only line events carry actor and acting-role attribution.
create function budget_v2.pricing_technical_variant_key(p_key uuid,p_description text)
returns text language sql immutable set search_path='' as $fn$
 select case when p_key is not null then 'key:'||p_key::text
             when nullif(btrim(p_description),'') is not null then 'legacy:'||md5(btrim(p_description)) end
$fn$;
revoke all on function budget_v2.pricing_technical_variant_key(uuid,text) from public,anon,authenticated;

create function budget_v2.pricing_last_technical_variant_decision(p_item bigint,p_key text)
returns text language sql stable set search_path='' as $fn$
 select e.event_data->>'decision' from budget_v2.pricing_line_route_events e
 where e.item_id=p_item and e.action in ('technical_alternative_confirmed','technical_alternative_rejected') and e.event_data->>'variant_key'=p_key
  and e.id>coalesce((select max(cycle.id) from budget_v2.pricing_line_route_events cycle
                    where cycle.item_id=p_item and cycle.from_stage='creator' and cycle.action='resubmit'),0)
 order by e.id desc limit 1
$fn$;
revoke all on function budget_v2.pricing_last_technical_variant_decision(bigint,text) from public,anon,authenticated;

create function public.budget_v2_pricing_save_technical_alternative(
 p_item_id bigint,p_version integer,p_variant text,p_decision text,p_comment text default null,
 p_role_owner uuid default null,p_reason text default null
)
returns text language plpgsql security definer set search_path='' as $fn$
declare
 actor uuid:=auth.uid(); r budget_v2.pricing_line_routes%rowtype; c budget_v2.pricing_comparisons%rowtype;
 reason text; note text:=btrim(coalesce(p_comment,'')); variant text; matches integer;
begin
 if actor is null or workspace_auth_private.first_login_blocks_session() then
  raise exception 'An active workflow session is required' using errcode='42501';
 end if;
 if p_decision is null or p_decision not in ('confirmed','rejected') or length(note)>2000
    or p_variant is null or length(p_variant)>4007 then
  raise exception 'Invalid technical alternative decision' using errcode='22023';
 end if;
 select c0.* into c from budget_v2.pricing_comparisons c0 join budget_v2.pricing_line_routes r0
   on r0.comparison_id=c0.id where r0.item_id=p_item_id for update of c0;
 if not found then raise exception 'This work item is unavailable' using errcode='42501';end if;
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
 select min(v.variant_key),count(distinct v.variant_key) into variant,matches
 from budget_v2.pricing_offers o
 cross join lateral (select budget_v2.pricing_technical_variant_key(o.alternative_key,o.alternative_description) as variant_key) v
 where o.comparison_id=c.id and o.item_id=r.item_id
   and nullif(btrim(o.alternative_description),'') is not null
   and ((o.alternative_key is not null and p_variant=v.variant_key)
    or (o.alternative_key is null and p_variant='legacy:'||btrim(budget_v2.pricing_blind_alternative(c.id,o.alternative_description))));
 if matches<>1 then raise exception 'This alternative is unavailable or ambiguous' using errcode='22023';end if;
 insert into budget_v2.pricing_line_route_events(item_id,actor_id,action,from_stage,to_stage,comment,event_data)
 values(r.item_id,actor,'technical_alternative_'||p_decision,'project','project',note,
  jsonb_strip_nulls(jsonb_build_object('variant_key',variant,'decision',p_decision,
  'role_mode',case when p_role_owner is not null then jsonb_build_object(
   'role_owner_id',p_role_owner,'acting_role','project','entry_version',r.position_version,'reason',reason) end)));
 return p_decision;
end
$fn$;
revoke all on function public.budget_v2_pricing_save_technical_alternative(bigint,integer,text,text,text,uuid,text) from public,anon;
grant execute on function public.budget_v2_pricing_save_technical_alternative(bigint,integer,text,text,text,uuid,text) to authenticated;

-- Enrich only rows already authorized by the normal/Finance queue; never return an
-- unblinded legacy description to a technical reviewer.
create function budget_v2.pricing_technical_variant_states(p_item bigint,p_blind boolean)
returns jsonb language sql stable set search_path='' as $fn$
 select coalesce(jsonb_object_agg(v.ui_key,d.decision),'{}'::jsonb)
 from (
  select distinct budget_v2.pricing_technical_variant_key(o.alternative_key,o.alternative_description) as variant_key,
   case when o.alternative_key is not null then 'key:'||o.alternative_key::text
    else 'legacy:'||btrim(case when p_blind then budget_v2.pricing_blind_alternative(o.comparison_id,o.alternative_description)
                              else o.alternative_description end) end as ui_key
  from budget_v2.pricing_offers o where o.item_id=p_item and nullif(btrim(o.alternative_description),'') is not null
 ) v cross join lateral (select budget_v2.pricing_last_technical_variant_decision(p_item,v.variant_key) as decision) d
 where d.decision is not null
$fn$;
revoke all on function budget_v2.pricing_technical_variant_states(bigint,boolean) from public,anon,authenticated;

create function public.budget_v2_pricing_line_inbox_with_technical_alternatives()
returns jsonb language sql stable security definer set search_path='' as $fn$
 select coalesce(jsonb_agg(row.value||jsonb_build_object('technical_alternatives',
   budget_v2.pricing_technical_variant_states((row.value->>'item_id')::bigint,row.value->>'stage'='project'))
  order by row.position),'[]'::jsonb)
 from jsonb_array_elements(public.budget_v2_pricing_line_inbox_with_delivery()) with ordinality row(value,position)
$fn$;
revoke all on function public.budget_v2_pricing_line_inbox_with_technical_alternatives() from public,anon;
grant execute on function public.budget_v2_pricing_line_inbox_with_technical_alternatives() to authenticated;

create function public.budget_v2_pricing_finance_role_inbox_with_technical_alternatives(
 p_stage text,p_before_item_id bigint default null,p_limit integer default 200)
returns jsonb language sql stable security definer set search_path='' as $fn$
 with base as materialized (select public.budget_v2_pricing_finance_role_inbox(p_stage,p_before_item_id,p_limit) as val)
 select base.val||jsonb_build_object('items',coalesce((
  select jsonb_agg(row.value||jsonb_build_object('technical_alternatives',
   budget_v2.pricing_technical_variant_states((row.value->>'item_id')::bigint,p_stage='project')) order by row.position)
  from jsonb_array_elements(base.val->'items') with ordinality row(value,position)
 ),'[]'::jsonb)) from base
$fn$;
revoke all on function public.budget_v2_pricing_finance_role_inbox_with_technical_alternatives(text,bigint,integer) from public,anon;
grant execute on function public.budget_v2_pricing_finance_role_inbox_with_technical_alternatives(text,bigint,integer) to authenticated;

create function budget_v2.pricing_require_allowed_technical_variant(p_item bigint,p_offer bigint)
returns void language plpgsql stable set search_path='' as $fn$
begin
 if exists (
  select 1 from budget_v2.pricing_offers o
  where o.id=p_offer and o.item_id=p_item and budget_v2.pricing_last_technical_variant_decision(
   p_item,budget_v2.pricing_technical_variant_key(o.alternative_key,o.alternative_description))='rejected'
 ) then raise exception 'This alternative was rejected during technical review' using errcode='22023'; end if;
end
$fn$;
revoke all on function budget_v2.pricing_require_allowed_technical_variant(bigint,bigint) from public,anon,authenticated;

-- Guards both the centralized route events and actual awards. A rejected
-- alternative cannot be selected by a stale commercial or finance screen.
create function budget_v2.pricing_guard_technical_variant_event()
returns trigger language plpgsql set search_path='' as $fn$
begin
 if new.action='accept' and new.from_stage in ('purchasing','finance') and new.event_data ? 'offer_id' then
  perform budget_v2.pricing_require_allowed_technical_variant(new.item_id,(new.event_data->>'offer_id')::bigint);
 end if;
 return new;
end
$fn$;
revoke all on function budget_v2.pricing_guard_technical_variant_event() from public,anon,authenticated;
create trigger pricing_guard_technical_variant_event before insert on budget_v2.pricing_line_route_events
 for each row execute function budget_v2.pricing_guard_technical_variant_event();

create function budget_v2.pricing_guard_technical_variant_award()
returns trigger language plpgsql set search_path='' as $fn$
begin
 perform budget_v2.pricing_require_allowed_technical_variant(new.item_id,new.offer_id);
 return new;
end
$fn$;
revoke all on function budget_v2.pricing_guard_technical_variant_award() from public,anon,authenticated;
create trigger pricing_guard_technical_variant_award before insert or update of offer_id on budget_v2.pricing_awards
 for each row execute function budget_v2.pricing_guard_technical_variant_award();
notify pgrst,'reload schema';

-- Suppress supplier names and contact details before attaching a note to a blind price.
create function budget_v2.pricing_safe_blind_note(p_comparison bigint,p_text text)
returns text language sql stable set search_path='' as $fn$
 select case when nullif(btrim(p_text),'') is null
   or p_text ~* '(@|https?://|www\.|[0-9][0-9 ().+\-]{6,}[0-9])'
   or exists (
     select 1 from budget_v2.pricing_comparison_suppliers s
     cross join lateral (select regexp_replace(lower(s.supplier_name_snapshot),'[^[:alnum:]]','','g') as key) norm
     where s.comparison_id=p_comparison and norm.key<>''
       and strpos(regexp_replace(lower(p_text),'[^[:alnum:]]','','g'),norm.key)>0
   ) then null else btrim(p_text) end
$fn$;
revoke all on function budget_v2.pricing_safe_blind_note(bigint,text) from public,anon,authenticated;

-- This helper receives only rows from the already-authorized queue RPCs. For
-- technical review, pseudonym + stable variant (or exact safe legacy description)
-- must resolve to one offer; no real IDs, identities, or unredacted notes are added.
create function budget_v2.pricing_blind_technical_price_notes(p_row jsonb)
returns jsonb language sql stable set search_path='' as $fn$
 with target as (
  select (p_row->>'comparison_id')::bigint as comparison_id,(p_row->>'item_id')::bigint as item_id,
   coalesce((p_row->>'can_act')::boolean,false) or coalesce((p_row->>'role_can_act')::boolean,false) as may_read_notes
 ), aliases as materialized (
  select s.id,'Supplier '||row_number() over (
   order by md5(t.comparison_id::text||':'||auth.uid()::text||':'||s.id::text)) as label
  from target t join budget_v2.pricing_comparison_suppliers s on s.comparison_id=t.comparison_id
 ), item_comment as (
  select budget_v2.pricing_safe_blind_note(t.comparison_id,e.comment) as note
  from target t join budget_v2.pricing_line_route_events e on e.item_id=t.item_id
  where t.may_read_notes and e.from_stage='creator' and e.action='resubmit'
  order by e.id desc limit 1
 )
 select (p_row-'creator_comments')||jsonb_build_object('tech_price_notes',true,
  'comparison_date',(select c.comparison_date from target t join budget_v2.pricing_comparisons c on c.id=t.comparison_id),
  'creator_item_comments',coalesce((select jsonb_build_array(note) from item_comment where note is not null),'[]'::jsonb),
  'offers',coalesce((
   select jsonb_agg((offer.val-'id'-'price_note')||jsonb_strip_nulls(jsonb_build_object('price_note',matched.note)) order by offer.idx)
   from jsonb_array_elements(p_row->'offers') with ordinality offer(val,idx)
   cross join target t
   left join lateral (
    select case when count(*)=1 then budget_v2.pricing_safe_blind_note(t.comparison_id,min(o.price_note)) end as note
    from aliases a join budget_v2.pricing_offers o on o.comparison_supplier_id=a.id
    where t.may_read_notes and a.label=offer.val->>'supplier' and o.item_id=t.item_id and o.comparison_id=t.comparison_id
     and o.alternative_key::text is not distinct from offer.val->>'alternative_key'
     and budget_v2.pricing_blind_alternative(t.comparison_id,o.alternative_description) is not distinct from offer.val->>'alternative_description'
   ) matched on true
  ),'[]'::jsonb))
$fn$;
revoke all on function budget_v2.pricing_blind_technical_price_notes(jsonb) from public,anon,authenticated;

create or replace function public.budget_v2_pricing_line_inbox_with_technical_alternatives()
returns jsonb language sql stable security definer set search_path='' as $fn$
 select coalesce(jsonb_agg(
  (case when row.value->>'stage'='project' then budget_v2.pricing_blind_technical_price_notes(row.value) else row.value end)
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
  select jsonb_agg((case when p_stage='project' then budget_v2.pricing_blind_technical_price_notes(row.value) else row.value end)
   ||jsonb_build_object('technical_alternatives',
   budget_v2.pricing_technical_variant_states((row.value->>'item_id')::bigint,p_stage='project')) order by row.position)
  from jsonb_array_elements(base.val->'items') with ordinality row(value,position)
 ),'[]'::jsonb)) from base
$fn$;

notify pgrst,'reload schema';
