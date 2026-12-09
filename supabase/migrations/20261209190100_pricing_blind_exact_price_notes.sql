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
