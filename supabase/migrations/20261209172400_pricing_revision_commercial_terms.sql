-- Commercial terms belong to the returned scope, never to the original supplier row.
create table budget_v2.pricing_revision_commercial_drafts (
 revision_id bigint primary key references budget_v2.pricing_comparison_revisions(id) on delete cascade,
 supplier_terms jsonb not null,
 updated_by uuid not null,
 updated_at timestamptz not null default now()
);
create table budget_v2.pricing_revision_supplier_terms (
 comparison_id bigint not null,
 revision_id bigint not null,
 comparison_supplier_id bigint not null,
 payment_terms text,
 supply_terms text,
 delivery_notes text,
 quote_discount_sar numeric(15,2) not null default 0 check (quote_discount_sar>=0),
 quote_discount_mode text not null check (quote_discount_mode in ('full_quote_only','proportional')),
 recorded_by uuid not null,
 recorded_at timestamptz not null default now(),
 primary key (revision_id,comparison_supplier_id),
 foreign key(comparison_id,revision_id) references budget_v2.pricing_comparison_revisions(comparison_id,id) on delete cascade,
 foreign key(comparison_id,comparison_supplier_id) references budget_v2.pricing_comparison_suppliers(comparison_id,id) on delete cascade
);
-- Former original offer bases still participate in the original allocation math.
-- They do not appear in reports and cannot be awarded or issued. This keeps the
-- non-returned original shares unchanged when a returned quote is replaced.
create table budget_v2.pricing_revision_retired_quote_bases (
 comparison_id bigint not null,
 supplier_id bigint not null,
 commercial_scope bigint not null,
 prior_offer_id bigint not null,
 prior_item_id bigint not null,
 line_no integer not null,
 basis_cents numeric not null check (basis_cents>=0),
 requested numeric not null,
 mode text not null,
 primary key (comparison_id,supplier_id,commercial_scope,prior_offer_id),
 foreign key(comparison_id,supplier_id) references budget_v2.pricing_comparison_suppliers(comparison_id,id) on delete cascade
);
alter table budget_v2.pricing_revision_commercial_drafts enable row level security;
alter table budget_v2.pricing_revision_supplier_terms enable row level security;
alter table budget_v2.pricing_revision_retired_quote_bases enable row level security;
revoke all on budget_v2.pricing_revision_commercial_drafts,budget_v2.pricing_revision_supplier_terms,
 budget_v2.pricing_revision_retired_quote_bases from public,anon,authenticated;

create function budget_v2.pricing_revision_supplier_key(p_name text)
returns text language sql immutable set search_path='' as $key$
 select lower(btrim(p_name));
$key$;
revoke all on function budget_v2.pricing_revision_supplier_key(text) from public,anon,authenticated;

create function budget_v2.pricing_quote_commercial_scope(p_comparison_id bigint,p_item_id bigint,p_supplier_id bigint)
returns bigint language sql stable set search_path='' as $scope$
 select coalesce((select t.revision_id
  from budget_v2.pricing_line_routes r join budget_v2.pricing_revision_supplier_terms t
   on t.comparison_id=r.comparison_id and t.revision_id=r.revision_id and t.comparison_supplier_id=p_supplier_id
  where r.item_id=p_item_id and r.comparison_id=p_comparison_id),0);
$scope$;
revoke all on function budget_v2.pricing_quote_commercial_scope(bigint,bigint,bigint) from public,anon,authenticated;

-- Each term belongs to exactly one offered supplier; a package discount is
-- validated against the original-specification net subtotal in this revision.
create function budget_v2.pricing_validate_revision_terms(p_rows jsonb,p_terms jsonb)
returns jsonb language plpgsql stable set search_path='' as $validate$
declare term jsonb; key text; subtotal numeric; amount numeric; mode text; result jsonb:='[]'::jsonb; names text[]:='{}';
begin
 if jsonb_typeof(p_rows) is distinct from 'array' then raise exception 'Invalid rows for revision terms';end if;
 if jsonb_typeof(p_terms) is distinct from 'array' or jsonb_array_length(p_terms)>300
   or octet_length(p_terms::text)>350000 then raise exception 'Invalid supplier terms for this revision';end if;
 for term in select value from jsonb_array_elements(p_terms) loop
  if jsonb_typeof(term) is distinct from 'object' or not (term ? 'supplier') then
   raise exception 'Each supplier terms entry must identify the supplier';end if;
  if (term-'supplier'-'payment_terms'-'supply_terms'-'delivery_notes'-'quote_discount_sar'-'quote_discount_mode')<>'{}'::jsonb then
   raise exception 'Only revision payment terms, delivery terms, notes and quote discount are editable';end if;
  if exists(select 1 from jsonb_each(term) field where field.key in ('supplier','payment_terms','supply_terms','delivery_notes')
   and jsonb_typeof(field.value) not in ('string','null'))
  then raise exception 'Supplier terms and notes must be text';end if;
  key:=budget_v2.pricing_revision_supplier_key(term->>'supplier');
  if key is null or key='' or length(key)>300 or key=any(names)
   or length(term->>'payment_terms')>1000 or length(term->>'supply_terms')>1000 or length(term->>'delivery_notes')>2000
  then raise exception 'Check supplier terms, length, or duplicate suppliers';end if;
  names:=array_append(names,key);
  if coalesce(nullif(term->>'quote_discount_sar',''),'0') !~ '^[0-9]{1,13}([.][0-9]{1,2})?$'
  then raise exception 'Enter a valid revision quote discount in SAR';end if;
  amount:=coalesce(nullif(term->>'quote_discount_sar',''),'0')::numeric;
  mode:=coalesce(nullif(term->>'quote_discount_mode',''),'full_quote_only');
  if mode not in ('full_quote_only','proportional') then raise exception 'Choose the supplier revision discount condition';end if;
  if not exists(select 1 from jsonb_array_elements(p_rows) row_data
   cross join lateral jsonb_array_elements(row_data->'offers') quote
   where row_data->'included'='true'::jsonb and budget_v2.pricing_revision_supplier_key(quote->>'supplier')=key)
  then raise exception 'Supplier terms must match an offer on an included returned item';end if;
  select coalesce(sum(case when coalesce(row_data->>'quantity','') ~ '^[0-9]{1,12}([.][0-9]{1,3})?$'
    and coalesce(quote->>'gross','') ~ '^[0-9]{1,13}([.][0-9]{1,2})?$'
    and coalesce(quote->>'discount','0') ~ '^[0-9]{1,3}([.][0-9]{1,2})?$'
   then round(round((quote->>'gross')::numeric*(1-least(coalesce((quote->>'discount')::numeric,0),100)/100),2)
       *(row_data->>'quantity')::numeric,2) else 0 end),0) into subtotal
   from jsonb_array_elements(p_rows) row_data cross join lateral jsonb_array_elements(row_data->'offers') quote
   where row_data->'included'='true'::jsonb and budget_v2.pricing_revision_supplier_key(quote->>'supplier')=key
    and nullif(btrim(quote->>'alternative'),'') is null;
  if amount>subtotal then raise exception 'Revision quote discount exceeds the returned original-item subtotal (%)',term->>'supplier';end if;
  result:=result||jsonb_build_array(jsonb_build_object('supplier',btrim(term->>'supplier'),
   'payment_terms',nullif(btrim(term->>'payment_terms'),''),
   'supply_terms',nullif(btrim(term->>'supply_terms'),''),
   'delivery_notes',nullif(btrim(term->>'delivery_notes'),''),
   'quote_discount_sar',amount,'quote_discount_mode',mode));
 end loop;
 return result;
end
$validate$;
revoke all on function budget_v2.pricing_validate_revision_terms(jsonb,jsonb) from public,anon,authenticated;

create function budget_v2.pricing_revision_term_defaults(p_comparison bigint,p_rows jsonb,p_stored jsonb)
returns jsonb language sql stable set search_path='' as $defaults$
 with names as (
  select budget_v2.pricing_revision_supplier_key(o->>'supplier') key,min(btrim(o->>'supplier')) supplier
  from jsonb_array_elements(p_rows) line cross join lateral jsonb_array_elements(line->'offers') o
  where line->'included'='true'::jsonb and nullif(btrim(o->>'supplier'),'') is not null group by 1
 )
 select coalesce(jsonb_agg(coalesce(saved.value,jsonb_build_object(
  'supplier',n.supplier,'payment_terms',s.payment_terms,'supply_terms',s.supply_terms,
  'delivery_notes',s.delivery_notes,'quote_discount_sar',0,'quote_discount_mode','full_quote_only'
 )) order by n.supplier),'[]')
 from names n
 left join lateral (select value from jsonb_array_elements(coalesce(p_stored,'[]')) x
  where budget_v2.pricing_revision_supplier_key(value->>'supplier')=n.key limit 1) saved on true
 left join lateral (select cs.* from budget_v2.pricing_comparison_suppliers cs
  where cs.comparison_id=p_comparison and budget_v2.pricing_revision_supplier_key(cs.supplier_name_snapshot)=n.key
  order by lower(btrim(cs.supplier_name_snapshot))=lower(btrim(n.supplier)) desc,cs.id limit 1) s on true;
$defaults$;
revoke all on function budget_v2.pricing_revision_term_defaults(bigint,jsonb,jsonb) from public,anon,authenticated;

-- Keep the old API operational, but send it through the same persistence guard
-- so a legacy editor cannot reissue a newer revision and drop its saved terms.
alter function public.budget_v2_pricing_numbered_revision(bigint,text,bigint,integer,jsonb,uuid,text) set schema budget_v2;
revoke all on function budget_v2.budget_v2_pricing_numbered_revision(bigint,text,bigint,integer,jsonb,uuid,text) from public,anon,authenticated;

create function public.budget_v2_pricing_numbered_revision_with_terms(
 p_comparison_id bigint,p_action text,p_revision_id bigint default null,p_version integer default null,
 p_rows jsonb default null,p_recipient uuid default null,p_comment text default null,
 p_supplier_terms jsonb default null
)
returns jsonb language plpgsql security definer set search_path='' as $terms$
declare
 result jsonb; view_record jsonb; stored jsonb; supplied jsonb; prior_terms jsonb; normalized jsonb;
 actor uuid:=auth.uid(); revision bigint; explicit_terms boolean;
begin
 if p_action in ('save','reissue') then
  -- Advance only the latest authorized draft; acquire the existing comparison
  -- lock before copying old offers or saving terms, in normal workflow order.
  view_record:=budget_v2.budget_v2_pricing_numbered_revision(p_comparison_id,'read',p_revision_id);
  if view_record->>'status'<>'draft' or (view_record->>'version')::integer is distinct from p_version
    or coalesce((view_record->>'can_edit')::boolean,false)=false
   then raise exception 'This revision changed or is no longer editable. Reload it before continuing.';end if;
  perform 1 from budget_v2.pricing_comparisons c where c.id=p_comparison_id for update;
  select supplier_terms into stored from budget_v2.pricing_revision_commercial_drafts where revision_id=p_revision_id;
  explicit_terms:=p_supplier_terms is not null or stored is not null;
  if explicit_terms then
   supplied:=budget_v2.pricing_validate_revision_terms(p_rows,coalesce(p_supplier_terms,'[]'));
   select coalesce(jsonb_agg(old.value),'[]') into prior_terms from jsonb_array_elements(coalesce(stored,'[]')) old
   where not exists(select 1 from jsonb_array_elements(supplied) changed
    where budget_v2.pricing_revision_supplier_key(changed->>'supplier')=budget_v2.pricing_revision_supplier_key(old.value->>'supplier'));
   normalized:=budget_v2.pricing_validate_revision_terms(p_rows,
    budget_v2.pricing_revision_term_defaults(p_comparison_id,p_rows,supplied||prior_terms));
  end if;
  if explicit_terms and p_action='reissue' then
   -- Capture the old bundle under its old quote terms before changing any line.
   insert into budget_v2.pricing_revision_retired_quote_bases
    (comparison_id,supplier_id,commercial_scope,prior_offer_id,prior_item_id,line_no,basis_cents,requested,mode)
   select i.comparison_id,o.comparison_supplier_id,coalesce(old_terms.revision_id,0),o.id,i.id,i.line_no,
    round(o.net_unit_price_sar*coalesce(o.quote_basis_qty,i.quantity),2)*100,
    coalesce(old_terms.quote_discount_sar,cs.quote_discount_sar)*100,
    coalesce(old_terms.quote_discount_mode,cs.quote_discount_mode)
   from budget_v2.pricing_items i join budget_v2.pricing_offers o on o.comparison_id=i.comparison_id and o.item_id=i.id
   join budget_v2.pricing_line_routes r on r.item_id=i.id and r.comparison_id=i.comparison_id and r.stage='creator'
   join budget_v2.pricing_comparison_suppliers cs on cs.comparison_id=i.comparison_id and cs.id=o.comparison_supplier_id
   left join budget_v2.pricing_revision_supplier_terms old_terms on old_terms.comparison_id=i.comparison_id
    and old_terms.revision_id=r.revision_id and old_terms.comparison_supplier_id=o.comparison_supplier_id
   where i.comparison_id=p_comparison_id and o.alternative_key is null and o.alternative_description is null
    and exists(select 1 from jsonb_array_elements(view_record->'original_rows') allowed where allowed->>'item_id'=i.id::text)
    and exists(select 1 from jsonb_array_elements(p_rows) x where x->>'item_id'=i.id::text and x->'included'='true'::jsonb)
   on conflict do nothing;
  end if;
 end if;
 result:=budget_v2.budget_v2_pricing_numbered_revision(p_comparison_id,p_action,p_revision_id,p_version,p_rows,p_recipient,p_comment);
 revision:=(result->>'id')::bigint;
 if explicit_terms then
  insert into budget_v2.pricing_revision_commercial_drafts(revision_id,supplier_terms,updated_by)
   values(revision,normalized,actor)
   on conflict(revision_id) do update set supplier_terms=excluded.supplier_terms,updated_by=actor,updated_at=now();
  if p_action='reissue' then
   insert into budget_v2.pricing_revision_supplier_terms
    (comparison_id,revision_id,comparison_supplier_id,payment_terms,supply_terms,delivery_notes,
     quote_discount_sar,quote_discount_mode,recorded_by)
   select p_comparison_id,revision,cs.id,s->>'payment_terms',s->>'supply_terms',s->>'delivery_notes',
    (s->>'quote_discount_sar')::numeric,s->>'quote_discount_mode',actor
   from budget_v2.pricing_comparison_suppliers cs cross join lateral jsonb_array_elements(normalized) s
   where cs.comparison_id=p_comparison_id and budget_v2.pricing_revision_supplier_key(cs.supplier_name_snapshot)
    =budget_v2.pricing_revision_supplier_key(s->>'supplier')
    and exists (select 1 from budget_v2.pricing_offers o join budget_v2.pricing_line_routes r on r.item_id=o.item_id
     where o.comparison_id=cs.comparison_id and o.comparison_supplier_id=cs.id and r.revision_id=revision);
   update budget_v2.pricing_offers o set quote_basis_qty=i.quantity
    from budget_v2.pricing_items i join budget_v2.pricing_line_routes r on r.item_id=i.id and r.revision_id=revision
    where o.comparison_id=p_comparison_id and o.item_id=i.id;
   insert into budget_v2.pricing_audit_log(actor,entity_type,entity_id,action,details)
    values(actor,'comparison',p_comparison_id,'revision_supplier_terms_reissued',jsonb_build_object('revision_id',revision));
  end if;
  stored:=normalized;
 elsif p_action in ('open','read') then
  select supplier_terms into stored from budget_v2.pricing_revision_commercial_drafts where revision_id=revision;
 end if;
 return result||jsonb_build_object('supplier_terms',budget_v2.pricing_revision_term_defaults(p_comparison_id,result->'rows',stored));
end
$terms$;
revoke all on function public.budget_v2_pricing_numbered_revision_with_terms(bigint,text,bigint,integer,jsonb,uuid,text,jsonb)
 from public,anon;
grant execute on function public.budget_v2_pricing_numbered_revision_with_terms(bigint,text,bigint,integer,jsonb,uuid,text,jsonb)
 to authenticated;

create function public.budget_v2_pricing_numbered_revision(
 p_comparison_id bigint,p_action text,p_revision_id bigint default null,p_version integer default null,
 p_rows jsonb default null,p_recipient uuid default null,p_comment text default null
) returns jsonb language sql security definer set search_path='' as $api$
 select public.budget_v2_pricing_numbered_revision_with_terms(p_comparison_id,p_action,p_revision_id,p_version,p_rows,p_recipient,p_comment,null);
$api$;
revoke all on function public.budget_v2_pricing_numbered_revision(bigint,text,bigint,integer,jsonb,uuid,text) from public,anon;
grant execute on function public.budget_v2_pricing_numbered_revision(bigint,text,bigint,integer,jsonb,uuid,text) to authenticated;

-- Group quote amounts by original or returned commercial scope.
create or replace function budget_v2.pricing_quote_values(p_comparison_id bigint)
returns table(offer_id bigint,supplier_id bigint,item_id bigint,base_total numeric,quote_discount numeric,
              issued_discount numeric,issued_total numeric,full_ready boolean,mode text,has_quote_discount boolean)
language sql stable set search_path='' as $allocation$
 with amounts as (
  select o.id,o.item_id,o.comparison_supplier_id,o.alternative_key,o.alternative_description,
    coalesce(terms.revision_id,0) commercial_scope,true live_offer,
    i.line_no,i.quantity,o.quote_basis_qty,coalesce(takeover.original_assignee,r.recipient_id)::text as issuer,coalesce(terms.quote_discount_mode,cs.quote_discount_mode) quote_discount_mode,
    coalesce(terms.quote_discount_sar,cs.quote_discount_sar)*100 as requested,
    round(o.net_unit_price_sar*i.quantity,2) as current_total,
    case when o.alternative_key is null and o.alternative_description is null then
      round(o.net_unit_price_sar*coalesce(o.quote_basis_qty,i.quantity),2)*100 else 0 end as basis_cents,
    snap.discount_sar as snap_discount,snap.net_total_sar as snap_total,
    (r.stage='issue' and r.selected_offer_id=o.id and i.quantity=coalesce(o.quote_basis_qty,i.quantity)) as this_ready
  from budget_v2.pricing_offers o
  join budget_v2.pricing_items i on i.comparison_id=o.comparison_id and i.id=o.item_id
  join budget_v2.pricing_comparison_suppliers cs on cs.comparison_id=o.comparison_id and cs.id=o.comparison_supplier_id
  left join budget_v2.pricing_line_routes r on r.comparison_id=o.comparison_id and r.item_id=o.item_id
  left join budget_v2.pricing_line_takeovers takeover
   on takeover.item_id=r.item_id and takeover.route_version=r.position_version
    and takeover.stage=r.stage and takeover.actor_id=r.recipient_id and takeover.operation='takeover'
  left join budget_v2.pricing_revision_supplier_terms terms on terms.comparison_id=o.comparison_id
   and terms.revision_id=r.revision_id and terms.comparison_supplier_id=o.comparison_supplier_id
  left join budget_v2.pricing_quote_discount_issuance snap on snap.offer_id=o.id
  where o.comparison_id=p_comparison_id
  union all
  select shadow.prior_offer_id,shadow.prior_item_id,shadow.supplier_id,null,null,
   shadow.commercial_scope,false,shadow.line_no,1,1,null,shadow.mode,shadow.requested,0,
   shadow.basis_cents,null,null,false
  from budget_v2.pricing_revision_retired_quote_bases shadow where shadow.comparison_id=p_comparison_id
 ), grouped as (
  select *,sum(a.basis_cents) over vendor as basis_total,
   bool_and(coalesce(a.this_ready,false)) filter(where a.alternative_key is null and a.alternative_description is null) over vendor as all_ready,
   bool_or(a.snap_total is not null) filter(where a.alternative_key is null and a.alternative_description is null) over vendor as any_issued,
   min(a.issuer) filter(where a.alternative_key is null and a.alternative_description is null) over vendor as min_issuer,
   max(a.issuer) filter(where a.alternative_key is null and a.alternative_description is null) over vendor as max_issuer
  from amounts a window vendor as (partition by a.comparison_supplier_id,a.commercial_scope)
 ), distribution as (
  select *,least(g.requested,g.basis_total) as target,
   case when g.basis_total>0 then floor(g.basis_cents*least(g.requested,g.basis_total)/g.basis_total) else 0 end as initial,
   case when g.basis_total>0 then mod(g.basis_cents*least(g.requested,g.basis_total),g.basis_total) else 0 end as remainder
  from grouped g
 ), rounded as (
  select *,
    d.initial+case when row_number() over(partition by d.comparison_supplier_id,d.commercial_scope order by d.remainder desc,d.line_no,d.id)
     <=d.target-sum(d.initial) over(partition by d.comparison_supplier_id,d.commercial_scope) then 1 else 0 end as allocated_cents
  from distribution d
 ), current_values as (
  select *,least(r.current_total,round(r.allocated_cents/100*least(1,r.quantity/coalesce(nullif(r.quote_basis_qty,0),r.quantity)),2)) as applied,
   r.quote_discount_mode='full_quote_only' and r.requested>0 and r.target=r.requested and coalesce(r.all_ready,false) and not r.any_issued and r.min_issuer=r.max_issuer
    and r.alternative_key is null and r.alternative_description is null as can_apply_full
  from rounded r
 )
 select v.id,v.comparison_supplier_id,v.item_id,v.current_total,v.applied,
   coalesce(v.snap_discount,case when v.quote_discount_mode='proportional' or v.can_apply_full then v.applied else 0 end),
   coalesce(v.snap_total,v.current_total-case when v.quote_discount_mode='proportional' or v.can_apply_full then v.applied else 0 end),
   v.can_apply_full,v.quote_discount_mode,v.requested>0
 from current_values v where v.live_offer
$allocation$;

-- Record a full quote in a single PO without sweeping another scope.
create or replace function public.budget_v2_pricing_issue_full_discount_group(p_item_id bigint,p_po_reference text,p_comment text)
returns integer language plpgsql security definer set search_path='' as $issue_group$
declare c budget_v2.pricing_comparisons%rowtype; r budget_v2.pricing_line_routes%rowtype; v record; row_to_issue record; v_scope bigint;
 reference text:=nullif(btrim(p_po_reference),''); processed integer:=0;
begin
 if auth.uid() is null or reference is null or length(reference)>100 or nullif(btrim(p_comment),'') is null then
  raise exception 'Enter the order reference and an issuance comment'; end if;
 select c0.* into c from budget_v2.pricing_comparisons c0 join budget_v2.pricing_line_routes r0 on r0.comparison_id=c0.id where r0.item_id=p_item_id for update of c0;
 select * into r from budget_v2.pricing_line_routes r0 where r0.item_id=p_item_id for update;
 if c.status is distinct from 'line_workflow' or r.stage is distinct from 'issue'
    or not coalesce(budget_v2.pricing_line_can_act(auth.uid(),r.item_id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor),false)
 then raise exception 'Only the assigned issuer can record this supplier order' using errcode='42501'; end if;
 select * into v from budget_v2.pricing_quote_values(c.id) q where q.offer_id=r.selected_offer_id;
 if not found or not v.full_ready then raise exception 'This full-quote discount is not eligible; refresh the issuance queue'; end if;
 v_scope:=budget_v2.pricing_quote_commercial_scope(c.id,r.item_id,v.supplier_id);
 if exists (
  select 1 from budget_v2.pricing_quote_values(c.id) q
  join budget_v2.pricing_offers o on o.id=q.offer_id
  join budget_v2.pricing_line_routes a on a.item_id=q.item_id and a.comparison_id=c.id
  where q.supplier_id=v.supplier_id and budget_v2.pricing_quote_commercial_scope(c.id,q.item_id,v.supplier_id)=v_scope
   and o.alternative_key is null and o.alternative_description is null
   and (a.stage<>'issue' or a.selected_offer_id is distinct from q.offer_id
    or not coalesce(budget_v2.pricing_line_can_act(auth.uid(),a.item_id,a.stage,c.project_id,c.department_id,c.created_by,a.finance_actor),false))
 ) then raise exception 'All full-quote items must be assigned to this issuer' using errcode='42501'; end if;
 insert into budget_v2.pricing_quote_discount_issuance(offer_id,po_reference,discount_sar,net_total_sar,full_quote)
 select q.offer_id,reference,q.issued_discount,q.issued_total,true
 from budget_v2.pricing_quote_values(c.id) q join budget_v2.pricing_offers o on o.id=q.offer_id
 where q.supplier_id=v.supplier_id and budget_v2.pricing_quote_commercial_scope(c.id,q.item_id,v.supplier_id)=v_scope
   and o.alternative_key is null and o.alternative_description is null;
 for row_to_issue in
  select a.item_id,a.position_version from budget_v2.pricing_line_routes a join budget_v2.pricing_offers o on o.id=a.selected_offer_id
  where a.comparison_id=c.id and a.stage='issue' and o.comparison_supplier_id=v.supplier_id
   and budget_v2.pricing_quote_commercial_scope(c.id,a.item_id,v.supplier_id)=v_scope
   and o.alternative_key is null and o.alternative_description is null order by a.item_id
 loop
  perform public.budget_v2_pricing_line_advance_for_review(row_to_issue.item_id,row_to_issue.position_version,'issue',p_comment,null,null,null,reference);
  processed:=processed+1;
 end loop;
 if processed=0 then raise exception 'No supplier lines were issued'; end if;
 return processed;
end
$issue_group$;

-- Reviewers and issuers see the effective revision terms. The technical branch remains blind.
CREATE OR REPLACE FUNCTION public.budget_v2_pricing_line_inbox()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 with allowed_comparisons as materialized (
  select distinct c.id from budget_v2.pricing_line_routes r
  join budget_v2.pricing_comparisons c on c.id=r.comparison_id
  where r.stage<>'cancelled' and (budget_v2.pricing_workflow_supervisor(auth.uid()) or
    budget_v2.pricing_line_can_act(auth.uid(),r.item_id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor))
 ), quote_values as materialized (
  select q.* from allowed_comparisons c cross join lateral budget_v2.pricing_quote_values(c.id) q
 )
 select coalesce(jsonb_agg(jsonb_build_object(
  'item_id',i.id,'line',i.line_no,'code',i.item_code,'description',
  case when r.stage='project' and exists(
   select 1 from budget_v2.pricing_comparison_suppliers s where s.comparison_id=c.id
    and nullif(btrim(s.supplier_name_snapshot),'') is not null
    and strpos(lower(i.description),lower(btrim(s.supplier_name_snapshot)))>0
  ) then 'Description withheld for blind review' else i.description end,
  'quantity',i.quantity,'original_quantity',coalesce(first_edit.quantity,origin.quantity),'unit',i.unit,'comparison',c.comparison_no,'comparison_id',c.id,
  'revision_id',r.revision_id,'revision_no',revision.revision_no,
  'stage',r.stage,'resume_stage',r.resume_stage,'version',r.position_version,'can_act',permission.can_act,
  'po_reference',case when access.supervisor then r.po_reference end,
  'creator_comments',case when r.stage='project' and permission.can_act
   then budget_v2.pricing_blind_creator_comments(c.id,i.id) else '[]'::jsonb end,
  'offers',case when r.stage in ('purchasing','finance','issue','creator','completed') then (
   with allowed_comparisons as materialized (
  select distinct c.id from budget_v2.pricing_line_routes r
  join budget_v2.pricing_comparisons c on c.id=r.comparison_id
  where r.stage<>'cancelled' and (budget_v2.pricing_workflow_supervisor(auth.uid()) or
    budget_v2.pricing_line_can_act(auth.uid(),r.item_id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor))
 ), quote_values as materialized (
  select q.* from allowed_comparisons c cross join lateral budget_v2.pricing_quote_values(c.id) q
 )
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
   with allowed_comparisons as materialized (
  select distinct c.id from budget_v2.pricing_line_routes r
  join budget_v2.pricing_comparisons c on c.id=r.comparison_id
  where r.stage<>'cancelled' and (budget_v2.pricing_workflow_supervisor(auth.uid()) or
    budget_v2.pricing_line_can_act(auth.uid(),r.item_id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor))
 ), quote_values as materialized (
  select q.* from allowed_comparisons c cross join lateral budget_v2.pricing_quote_values(c.id) q
 )
 select coalesce(jsonb_agg(jsonb_build_object('id',o.id,'supplier','Supplier '||a.ordinal,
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
   'reference',case when access.supervisor then e.event_data->>'po_reference' end) order by e.id),'[]')
   from budget_v2.pricing_line_route_events e left join budget_v2.members m on m.user_id=e.actor_id where e.item_id=i.id)
 ) order by c.comparison_no,i.line_no),'[]')
 from budget_v2.pricing_line_routes r join budget_v2.pricing_items i on i.id=r.item_id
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
 cross join (select budget_v2.pricing_workflow_supervisor(auth.uid()) as supervisor) access
 cross join lateral (select budget_v2.pricing_line_can_act(auth.uid(),i.id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor) as can_act) permission
 where r.stage<>'cancelled' and (access.supervisor or permission.can_act)
$function$;

notify pgrst,'reload schema';
