-- Targeted creator cover for existing, numbered returned comparisons. The
-- original comparison/revision creator never changes, including on reissue.
create table budget_v2.pricing_creator_revision_cover (
 id bigint generated always as identity primary key,
 comparison_id bigint not null,
 original_assignee uuid not null,
 actor_id uuid not null,
 reason text not null check (length(reason) between 1 and 1000 and reason ~ '[^[:space:]]'),
 recorded_at timestamptz not null default clock_timestamp(),
 ended_at timestamptz,
 ended_by uuid
);
create unique index pricing_one_creator_revision_cover
 on budget_v2.pricing_creator_revision_cover(comparison_id) where ended_at is null;
alter table budget_v2.pricing_creator_revision_cover enable row level security;
revoke all on budget_v2.pricing_creator_revision_cover from public,anon,authenticated;
create table budget_v2.pricing_creator_revision_cover_events (
 id bigint generated always as identity primary key,
 cover_id bigint not null references budget_v2.pricing_creator_revision_cover(id) on delete restrict,
 actor_id uuid not null,
 action text not null check(action in ('open','save','reissue','restore')),
 revision_id bigint,
 reason text,
 recorded_at timestamptz not null default clock_timestamp()
);
alter table budget_v2.pricing_creator_revision_cover_events enable row level security;
revoke all on budget_v2.pricing_creator_revision_cover_events from public,anon,authenticated;

create function budget_v2.pricing_can_cover_creator_revision(c budget_v2.pricing_comparisons, actor uuid)
returns boolean language sql stable set search_path='' as $permission$
 select actor is not null and actor is distinct from c.created_by
 and c.status='line_workflow' and not c.is_preliminary and c.target_order_id is not null
 and budget_v2.pricing_takeover_scope(actor,c.department_id)
 and exists(select 1 from budget_v2.pricing_line_routes r where r.comparison_id=c.id and r.stage='creator')
 and not exists(select 1 from budget_v2.pricing_line_routes r where r.comparison_id=c.id and r.stage='creator'
  and not budget_v2.pricing_takeover_independent(actor,r.item_id,r.stage,c.created_by,r.finance_actor));
$permission$;
revoke all on function budget_v2.pricing_can_cover_creator_revision(budget_v2.pricing_comparisons,uuid) from public,anon,authenticated;

create function budget_v2.pricing_current_creator_revision_cover(c budget_v2.pricing_comparisons,actor uuid)
returns bigint language sql stable set search_path='' as $active$
 select k.id from budget_v2.pricing_creator_revision_cover k
 where k.comparison_id=c.id and k.original_assignee=c.created_by and k.actor_id=actor and k.ended_at is null
  and budget_v2.pricing_can_cover_creator_revision(c,actor);
$active$;
revoke all on function budget_v2.pricing_current_creator_revision_cover(budget_v2.pricing_comparisons,uuid)
 from public,anon,authenticated;

create function public.budget_v2_pricing_creator_cover_queue()
returns jsonb language sql stable security definer set search_path='' as $queue$
 select coalesce(jsonb_agg(x.row_data order by x.comparison_id desc),'[]'::jsonb) from (
  select c.id comparison_id, jsonb_build_object(
   'kind','creator_revision','comparison_id',c.id,'comparison',c.comparison_no,'stage','creator',
   'updated_at',c.updated_at,'cover_id',k.id,'mine',k.actor_id=auth.uid(),
   'assignee',coalesce(nullif(m.display_name,''),m.username,'Original creator')
  ) row_data
  from budget_v2.pricing_comparisons c
  left join budget_v2.pricing_creator_revision_cover k on k.comparison_id=c.id and k.ended_at is null
  left join budget_v2.members m on m.user_id=c.created_by
  where c.status='line_workflow' and not workspace_auth_private.first_login_blocks_session()
    and (
     (k.id is null and budget_v2.pricing_can_cover_creator_revision(c,auth.uid()))
     or (k.id is not null and exists(
      select 1 from budget_v2.members a where a.user_id=auth.uid() and a.active and a.removed_at is null
       and (k.actor_id=a.user_id or a.system_admin)
     ))
    )
  order by c.id desc limit 500
 ) x;
$queue$;
revoke all on function public.budget_v2_pricing_creator_cover_queue() from public,anon;
grant execute on function public.budget_v2_pricing_creator_cover_queue() to authenticated;

create function public.budget_v2_pricing_cover_returned_revision(p_comparison_id bigint,p_updated_at timestamptz,p_reason text)
returns bigint language plpgsql security definer set search_path='' as $claim$
declare
 actor uuid:=auth.uid(); c budget_v2.pricing_comparisons%rowtype;
 reason text:=nullif(regexp_replace(p_reason,'^[[:space:]]+|[[:space:]]+$','','g'),''); cover_id bigint;
begin
 if reason is null or length(reason)>1000 then raise exception 'Enter a reason, up to 1000 characters' using errcode='22023';end if;
 select * into c from budget_v2.pricing_comparisons x where x.id=p_comparison_id
  and budget_v2.pricing_takeover_scope(actor,x.department_id) for update;
 if not found or not coalesce(budget_v2.pricing_can_cover_creator_revision(c,actor),false)
 then raise exception 'This revision is not available for you to cover' using errcode='42501';end if;
 if c.updated_at is distinct from p_updated_at
  or exists(select 1 from budget_v2.pricing_creator_revision_cover k where k.comparison_id=c.id and k.ended_at is null)
 then raise exception 'This revision changed. Refresh the queue' using errcode='40001';end if;
 insert into budget_v2.pricing_creator_revision_cover(comparison_id,original_assignee,actor_id,reason)
 values(c.id,c.created_by,actor,reason) returning id into cover_id;
 return cover_id;
end
$claim$;
revoke all on function public.budget_v2_pricing_cover_returned_revision(bigint,timestamptz,text) from public,anon;
grant execute on function public.budget_v2_pricing_cover_returned_revision(bigint,timestamptz,text) to authenticated;

create function public.budget_v2_pricing_restore_returned_revision(p_comparison_id bigint,p_cover_id bigint,p_reason text)
returns void language plpgsql security definer set search_path='' as $restore$
declare
 actor uuid:=auth.uid(); k budget_v2.pricing_creator_revision_cover%rowtype;
 reason text:=nullif(regexp_replace(p_reason,'^[[:space:]]+|[[:space:]]+$','','g'),'');
begin
 if reason is null or length(reason)>1000 then raise exception 'Enter a reason, up to 1000 characters' using errcode='22023';end if;
 if actor is null or workspace_auth_private.first_login_blocks_session() then
  raise exception 'This revision assignment is unavailable' using errcode='42501';
 end if;
 perform 1 from budget_v2.pricing_comparisons c where c.id=p_comparison_id and c.status='line_workflow' for update;
 if not found then raise exception 'This revision assignment is unavailable' using errcode='42501';end if;
 select * into k from budget_v2.pricing_creator_revision_cover x
 where x.id=p_cover_id and x.comparison_id=p_comparison_id and x.ended_at is null for update;
 if not found or not exists(select 1 from budget_v2.members m where m.user_id=actor and m.active and m.removed_at is null
  and (m.system_admin or actor=k.actor_id))
 then raise exception 'This revision assignment is unavailable' using errcode='42501';end if;
 update budget_v2.pricing_creator_revision_cover set ended_at=clock_timestamp(),ended_by=actor where id=k.id;
 insert into budget_v2.pricing_creator_revision_cover_events(cover_id,actor_id,action,reason)
 values (k.id,actor,'restore',reason);
end
$restore$;
revoke all on function public.budget_v2_pricing_restore_returned_revision(bigint,bigint,text) from public,anon;
grant execute on function public.budget_v2_pricing_restore_returned_revision(bigint,bigint,text) to authenticated;

create or replace function budget_v2.pricing_takeover_independent(p_actor uuid,p_item bigint,p_stage text,p_creator uuid,p_finance_actor uuid)
returns boolean language sql stable set search_path='' as $independent$
 select p_actor is not null and p_actor is distinct from p_creator
 and (p_stage<>'issue' or p_actor is distinct from p_finance_actor)
 and not exists (
  select 1 from budget_v2.pricing_line_route_events e where e.item_id=p_item and e.actor_id=p_actor
  and (e.id > coalesce((
   select max(a.id) from budget_v2.pricing_line_route_events a
   where a.item_id=p_item and a.from_stage='creator' and a.action='resubmit'
  ),0) or (e.action='resubmit' and e.event_data->>'acted_on_behalf_of' is not null and e.id=(
   select max(b.id) from budget_v2.pricing_line_route_events b
   where b.item_id=p_item and b.from_stage='creator' and b.action='resubmit'
  )))
  and (e.action in ('sent','resubmit') or e.from_stage is distinct from p_stage)
 );
$independent$;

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

create or replace function budget_v2.budget_v2_pricing_returned_item_revision(p_item_id bigint,p_version integer,p_action text,p_payload jsonb default null,p_recipient uuid default null)
returns jsonb language plpgsql security definer set search_path='' as $revise$
<<revision>>
declare actor uuid:=auth.uid(); c budget_v2.pricing_comparisons%rowtype; r budget_v2.pricing_line_routes%rowtype;
 i budget_v2.pricing_items%rowtype; dest text; candidates jsonb; quotes jsonb; prior_quotes jsonb; next_quotes jsonb;
 item_code text; specification text; unit_value text; quantity_value numeric; note text;
 supplier_name text; supplier_master bigint; comparison_supplier bigint; row_data jsonb; ordinal integer; input_key text;
 price_value numeric; discount_value numeric; alternative text; alternative_key uuid; price_note text;
 creator_cover bigint; item_changes jsonb; supplier_changes jsonb; price_changes jsonb; previous_quote_id bigint; used_ids bigint[]:='{}';
begin
 if p_action is distinct from 'load' and p_action is distinct from 'resubmit' then raise exception 'Invalid returned item action';end if;
 select c0.* into c from budget_v2.pricing_comparisons c0 join budget_v2.pricing_line_routes r0 on r0.comparison_id=c0.id
  where r0.item_id=p_item_id for update of c0;
 select * into r from budget_v2.pricing_line_routes where item_id=p_item_id for update;
 creator_cover:=budget_v2.pricing_current_creator_revision_cover(c,actor);
 if actor is null or c.status is distinct from 'line_workflow'
  or c.target_order_id is null or c.is_preliminary or r.stage is distinct from 'creator'
  or (creator_cover is null and (
   c.created_by is distinct from actor
   or exists(select 1 from budget_v2.pricing_creator_revision_cover k where k.comparison_id=c.id and k.ended_at is null)
   or not coalesce(budget_v2.pricing_line_can_act(actor,r.item_id,'creator',c.project_id,c.department_id,c.created_by,r.finance_actor),false)
  ))
 then raise exception 'Only the authorized creator or named backup can edit a returned item' using errcode='42501';end if;
 if r.position_version is distinct from p_version then raise exception 'This item changed. Refresh your queue.';end if;
 select * into strict i from budget_v2.pricing_items where id=p_item_id and comparison_id=c.id;
 dest:=budget_v2.pricing_returned_first_stage(c);
 select coalesce(jsonb_agg(jsonb_build_object('id',m.user_id,'name',m.display_name) order by m.display_name,m.user_id),'[]'::jsonb)
  into candidates from budget_v2.members m
  where budget_v2.pricing_initial_recipient(c,dest,m.user_id,actor)
   and (dest<>'project' or budget_v2.project_manager_assigned_order(m.user_id,c.target_order_id,c.project_id));
 prior_quotes:=budget_v2.pricing_returned_offer_snapshot(c.id,i.id);
 if p_action='load' then
  return jsonb_build_object('stage',dest,'recipients',candidates,'offers',prior_quotes);
 end if;
 if p_recipient is null or not exists (select 1 from jsonb_array_elements(candidates) x where x->>'id'=p_recipient::text)
 then raise exception 'Select an eligible reviewer for the first stage' using errcode='42501';end if;
 if jsonb_typeof(p_payload) is distinct from 'object' or octet_length(p_payload::text)>500000 then raise exception 'Invalid item revision';end if;
 item_code:=nullif(btrim(p_payload->>'code'),'');specification:=nullif(btrim(p_payload->>'description'),'');
 unit_value:=nullif(btrim(p_payload->>'unit'),'');note:=nullif(btrim(p_payload->>'comment'),'');
 if specification is null or length(specification)>1000 or length(item_code)>150
  or unit_value is null or length(unit_value)>50 or note is null or length(note)>2000
 then raise exception 'Enter valid item details and a comment before resending';end if;
 if coalesce(p_payload->>'quantity','') !~ '^[0-9]{1,12}([.][0-9]{1,3})?$' or (p_payload->>'quantity')::numeric<=0
 then raise exception 'Enter a positive quantity, up to three decimals';end if;
 quantity_value:=(p_payload->>'quantity')::numeric;
 quotes:=p_payload->'offers';
 if jsonb_typeof(quotes) is distinct from 'array' then raise exception 'Enter at least one supplier quote';end if;
 if jsonb_array_length(quotes) not between 1 and 100 then raise exception 'Enter between one and 100 supplier quotes';end if;

 -- Confirm genuinely new catalog records without ever changing another line's identity.
 item_changes:=case when (item_code,specification) is distinct from (i.item_code,i.description)
  then jsonb_build_array(jsonb_build_object('item_code',item_code,'description',specification,'unit',unit_value,
   'confirm_master_new',p_payload->'confirm_item_new')) else '[]'::jsonb end;
 select coalesce(jsonb_agg(jsonb_build_object('name',x->>'supplier','confirm_master_new',x->'confirm_supplier_new')),'[]'::jsonb)
  into supplier_changes from jsonb_array_elements(quotes) x;
 perform budget_v2.pricing_reconcile_shared_masters(jsonb_build_object('items',item_changes,'suppliers',supplier_changes));

 -- This lock and every write below are limited to the returned item (apart from adding new supplier participants).
 if r.selected_offer_id is not null or exists(select 1 from budget_v2.pricing_awards a where a.comparison_id=c.id and a.item_id=i.id) then
  raise exception 'This returned line still has an active award. Refresh and contact the administrator.';
 end if;
 update budget_v2.pricing_items set item_code=revision.item_code,description=specification,unit=unit_value,
  quantity=quantity_value,updated_at=now() where id=i.id and comparison_id=c.id;
 for row_data,ordinal in select value,ordinality::int from jsonb_array_elements(quotes) with ordinality loop
  supplier_name:=nullif(btrim(row_data->>'supplier'),'');
  select s.id,s.name into strict supplier_master,supplier_name from budget_v2.pricing_suppliers s
   where s.is_active and lower(btrim(s.name))=lower(supplier_name);
  select s.id into comparison_supplier from budget_v2.pricing_comparison_suppliers s where s.comparison_id=c.id and s.supplier_id=supplier_master;
  if comparison_supplier is null then
   insert into budget_v2.pricing_comparison_suppliers(comparison_id,supplier_id,sort_order,supplier_name_snapshot)
   select c.id,supplier_master,coalesce(max(s.sort_order),0)+1,supplier_name from budget_v2.pricing_comparison_suppliers s where s.comparison_id=c.id
   returning id into comparison_supplier;
  end if;
  if coalesce(row_data->>'gross','') !~ '^[0-9]{1,13}([.][0-9]{1,2})?$'
    or coalesce(row_data->>'discount','0') !~ '^[0-9]{1,3}([.][0-9]{1,2})?$'
  then raise exception 'Enter a valid price and discount for supplier quote %',ordinal;end if;
  price_value:=(row_data->>'gross')::numeric;discount_value:=coalesce((row_data->>'discount')::numeric,0);
  alternative:=nullif(btrim(row_data->>'alternative'),'');price_note:=nullif(btrim(row_data->>'note'),'');
  if discount_value>100 or length(alternative)>400 or length(price_note)>600 then raise exception 'Check the discount or text length for supplier quote %',ordinal;end if;
  input_key:=nullif(btrim(row_data->>'alternative_key'),'');
  alternative_key:=null;
  if alternative is not null then
   if input_key is null then
    select o.alternative_key into alternative_key from budget_v2.pricing_offers o where o.comparison_id=c.id and o.item_id=i.id
     and o.alternative_description=alternative and o.id=any(used_ids) order by o.id limit 1;
    alternative_key:=coalesce(alternative_key,gen_random_uuid());
   else
    if input_key !~* '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$' then raise exception 'Invalid alternative key';end if;
    alternative_key:=input_key::uuid;
   end if;
   if exists(select 1 from budget_v2.pricing_offers o where o.comparison_id=c.id and o.item_id=i.id
    and o.alternative_key=revision.alternative_key and o.alternative_description is distinct from alternative and o.id=any(used_ids))
   then raise exception 'Quotes on the same alternative must use the same specifications';end if;
  end if;
  select o.id into previous_quote_id from budget_v2.pricing_offers o where o.comparison_id=c.id and o.item_id=i.id
   and o.comparison_supplier_id=comparison_supplier and o.alternative_key is not distinct from revision.alternative_key;
  if previous_quote_id=any(used_ids) then raise exception 'A supplier can quote each item or alternative only once';end if;
  if previous_quote_id is null then
   insert into budget_v2.pricing_offers(comparison_id,item_id,comparison_supplier_id,gross_unit_price_sar,discount_percent,created_by,alternative_description,price_note,alternative_key)
    values(c.id,i.id,comparison_supplier,price_value,discount_value,actor,alternative,price_note,alternative_key) returning id into previous_quote_id;
  else
   update budget_v2.pricing_offers set gross_unit_price_sar=price_value,discount_percent=discount_value,alternative_description=alternative,
    price_note=revision.price_note,updated_at=now() where id=previous_quote_id and item_id=i.id;
  end if;
  used_ids:=array_append(used_ids,previous_quote_id);
 end loop;
 delete from budget_v2.pricing_offers o where o.comparison_id=c.id and o.item_id=i.id and not (o.id=any(used_ids));
 next_quotes:=budget_v2.pricing_returned_offer_snapshot(c.id,i.id);
 select coalesce(jsonb_agg(jsonb_build_object('offer_id',coalesce(old->'offer_id',fresh->'offer_id'),'from',old->'gross','to',fresh->'gross')),'[]'::jsonb)
  into price_changes from jsonb_array_elements(prior_quotes) old full join jsonb_array_elements(next_quotes) fresh
   on old->'offer_id'=fresh->'offer_id' where (old->'gross',old->'discount') is distinct from (fresh->'gross',fresh->'discount');
 update budget_v2.pricing_line_routes set stage=dest,recipient_id=p_recipient,resume_stage=null,finance_actor=null,
  selected_offer_id=null,po_reference=null,position_version=position_version+1,updated_at=now() where item_id=i.id;
 insert into budget_v2.pricing_line_route_events(item_id,actor_id,action,from_stage,to_stage,comment,event_data)
 values(i.id,actor,'resubmit','creator',dest,note,jsonb_build_object('recipient_id',p_recipient,
  'prior_specification',i.description,'specification',specification,'prior_code',i.item_code,'code',item_code,
  'prior_quantity',i.quantity,'quantity',quantity_value,'prior_unit',i.unit,'unit',unit_value,
  'prior_offers',prior_quotes,'offers',next_quotes,'revised_prices',price_changes)
  ||case when creator_cover is not null then jsonb_build_object('acted_on_behalf_of',c.created_by,'creator_cover_id',creator_cover)
    else '{}'::jsonb end);
 update budget_v2.pricing_comparisons set updated_at=now() where id=c.id;
 return jsonb_build_object('stage',dest);
end
$revise$;

create or replace function public.budget_v2_pricing_numbered_revision(
 p_comparison_id bigint,p_action text,p_revision_id bigint default null,p_version integer default null,
 p_rows jsonb default null,p_recipient uuid default null,p_comment text default null)
returns jsonb language plpgsql security definer set search_path='' as $revision$
declare actor uuid:=auth.uid(); c budget_v2.pricing_comparisons%rowtype; rev budget_v2.pricing_comparison_revisions%rowtype;
 captured jsonb; entry jsonb; initial jsonb; pinned jsonb; out_rows jsonb;
 creator_cover bigint; original_creator boolean; coverage jsonb; choices jsonb:='[]'; available_revisions jsonb; dest text; next_no integer; rev_item bigint; note text;
begin
 if p_action is null or p_action not in ('open','read','save','reissue') then raise exception 'Invalid comparison revision action';end if;
 -- Serializes creation and reissue with all normal route movements in this comparison.
 if p_action='read' then
  select * into c from budget_v2.pricing_comparisons c0 where c0.id=p_comparison_id;
 else
  select * into c from budget_v2.pricing_comparisons c0 where c0.id=p_comparison_id for update;
 end if;
 creator_cover:=budget_v2.pricing_current_creator_revision_cover(c,actor);
 original_creator:=c.created_by=actor and coalesce(
  budget_v2.pricing_line_role(actor,'creator',c.project_id,c.department_id,c.created_by),false);
 if actor is null or c.id is null or c.target_order_id is null or c.is_preliminary
  or workspace_auth_private.first_login_blocks_session()
  or (creator_cover is null and not coalesce(original_creator,false))
  or (p_action<>'read' and creator_cover is null and exists(
   select 1 from budget_v2.pricing_creator_revision_cover k where k.comparison_id=c.id and k.ended_at is null
  ))
 then raise exception 'Only the authorized creator or named backup can open this comparison revision' using errcode='42501';end if;
 if creator_cover is not null then
  select jsonb_build_object('assignee',coalesce(m.display_name,m.username,'Original creator'),'title',c.title,'date',c.comparison_date)
   into coverage from budget_v2.pricing_creator_revision_cover k
   left join budget_v2.members m on m.user_id=k.original_assignee where k.id=creator_cover;
 end if;

 if p_action='open' then
  select * into rev from budget_v2.pricing_comparison_revisions x where x.comparison_id=c.id and x.status='draft';
  if rev.id is null then
   if c.status is distinct from 'line_workflow' then raise exception 'This comparison does not have returned items';end if;
   select coalesce(jsonb_agg(jsonb_build_object('item_id',i.id,'line',i.line_no,'position_version',r.position_version,
    'included',true,'code',i.item_code,'description',i.description,'unit',i.unit,'quantity',i.quantity,
    'return_note',reason.comment,'offers',budget_v2.pricing_returned_offer_snapshot(c.id,i.id),
    'confirm_item_new',false) order by i.line_no),'[]'::jsonb)
   into captured from budget_v2.pricing_line_routes r
   join budget_v2.pricing_items i on i.id=r.item_id and i.comparison_id=r.comparison_id
   left join lateral (select e.comment from budget_v2.pricing_line_route_events e
    where e.item_id=i.id and e.action='return' and e.to_stage='creator' order by e.id desc limit 1) reason on true
   where r.comparison_id=c.id and r.stage='creator'
    and (creator_cover is not null or budget_v2.pricing_line_can_act(actor,i.id,'creator',c.project_id,c.department_id,c.created_by,r.finance_actor));
   if jsonb_array_length(captured)<1 then raise exception 'There are no returned items to revise';end if;
   select coalesce(max(x.revision_no),0)+1 into next_no from budget_v2.pricing_comparison_revisions x where x.comparison_id=c.id;
   insert into budget_v2.pricing_comparison_revisions(comparison_id,revision_no,creator_id,original_rows,revised_rows)
    values(c.id,next_no,c.created_by,captured,captured) returning * into rev;
  end if;
 else
  select * into rev from budget_v2.pricing_comparison_revisions x where x.id=p_revision_id and x.comparison_id=c.id and x.creator_id=c.created_by;
 end if;
 if rev.id is null or (creator_cover is not null and p_action='read' and rev.status<>'draft')
 then raise exception 'This revision is unavailable' using errcode='42501';end if;

 if p_action in ('save','reissue') then
  if rev.status<>'draft' or rev.version is distinct from p_version then
   raise exception 'This revision changed. Reload it before continuing.';end if;
  if jsonb_typeof(p_rows) is distinct from 'array' or octet_length(p_rows::text)>2500000
  then raise exception 'The revision rows are invalid or too large';end if;
  if jsonb_array_length(p_rows)<>jsonb_array_length(rev.original_rows)
  then raise exception 'Every returned line must remain represented in the revision';end if;
  if exists(select 1 from jsonb_array_elements(p_rows) x group by x->>'item_id' having count(*)<>1)
  then raise exception 'The revision cannot contain duplicate returned lines';end if;
  out_rows:='[]'::jsonb;
  for entry in select value from jsonb_array_elements(p_rows) loop
   select o.value into initial from jsonb_array_elements(rev.original_rows) o where o.value->>'item_id'=entry->>'item_id';
   if initial is null or jsonb_typeof(entry->'included') is distinct from 'boolean'
    or jsonb_typeof(entry->'offers') is distinct from 'array' then raise exception 'Only the returned items captured in this revision may be edited';end if;
   if jsonb_array_length(entry->'offers')>100 then raise exception 'An item may have up to 100 supplier quotes';end if;
   pinned:=jsonb_build_object('item_id',initial->'item_id','line',initial->'line','position_version',initial->'position_version',
    'return_note',initial->'return_note','included',entry->'included','code',entry->>'code','description',entry->>'description',
    'quantity',entry->>'quantity','unit',entry->>'unit','confirm_item_new',entry->'confirm_item_new','offers',entry->'offers');
   out_rows:=out_rows||jsonb_build_array(pinned);
  end loop;
  if p_action='reissue' then
   note:=nullif(btrim(p_comment),'');
   if p_recipient is null or note is null or length(note)>2000 then raise exception 'Choose the reviewer and enter a revision note.';end if;
   if not exists(select 1 from jsonb_array_elements(out_rows) x where x->'included'='true'::jsonb)
   then raise exception 'Include at least one returned item in this revision';end if;
   for entry in select value from jsonb_array_elements(out_rows) where value->'included'='true'::jsonb order by (value->>'line')::int loop
    rev_item:=(entry->>'item_id')::bigint;
    -- All included rows advance as one transaction, or none do.
    perform budget_v2.budget_v2_pricing_returned_item_revision(rev_item,(entry->>'position_version')::int,
      'resubmit',entry||jsonb_build_object('comment','R#'||lpad(rev.revision_no::text,greatest(3,length(rev.revision_no::text)),'0')||' · '||left(note,1980)),p_recipient);
    update budget_v2.pricing_line_routes set revision_id=rev.id where item_id=rev_item and comparison_id=c.id;
   end loop;
  end if;
  update budget_v2.pricing_comparison_revisions x set revised_rows=out_rows,version=x.version+1,updated_at=now(),
   status=case when p_action='reissue' then 'reissued' else x.status end,
   recipient_id=case when p_action='reissue' then p_recipient else x.recipient_id end,
   reissued_at=case when p_action='reissue' then now() else x.reissued_at end
  where x.id=rev.id returning * into rev;
 end if;
 if creator_cover is not null and p_action in ('open','save','reissue') then
  insert into budget_v2.pricing_creator_revision_cover_events(cover_id,actor_id,action,revision_id)
  values (creator_cover,actor,p_action,rev.id);
  if p_action='reissue' then
   update budget_v2.pricing_creator_revision_cover set ended_at=clock_timestamp(),ended_by=actor where id=creator_cover;
  end if;
 end if;
 if rev.status='draft' then
  dest:=budget_v2.pricing_returned_first_stage(c);
  select coalesce(jsonb_agg(jsonb_build_object('id',m.user_id,'name',m.display_name) order by m.display_name,m.user_id),'[]'::jsonb)
  into choices from budget_v2.members m where budget_v2.pricing_initial_recipient(c,dest,m.user_id,actor)
   and (dest<>'project' or budget_v2.project_manager_assigned_order(m.user_id,c.target_order_id,c.project_id));
 end if;
 select coalesce(jsonb_agg(jsonb_build_object('id',x.id,'number',x.revision_no,'status',x.status)
  order by x.revision_no desc),'[]'::jsonb) into available_revisions
 from budget_v2.pricing_comparison_revisions x where x.comparison_id=c.id and x.creator_id=c.created_by;
 return jsonb_build_object('id',rev.id,'number',rev.revision_no,'comparison',c.comparison_no,'status',rev.status,
  'version',rev.version,'rows',rev.revised_rows,'original_rows',rev.original_rows,'stage',dest,'recipients',choices,'revisions',available_revisions,
  'reissued_at',rev.reissued_at,'coverage',coverage,
  'can_edit',rev.status='draft' and (creator_cover is not null or not exists(
   select 1 from budget_v2.pricing_creator_revision_cover k where k.comparison_id=c.id and k.ended_at is null
  )));
end
$revision$;
