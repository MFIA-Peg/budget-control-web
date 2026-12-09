-- Audited takeover changes only who may perform the current line step.
-- The regular decision functions still perform validation and record their real actor.
create table budget_v2.pricing_line_takeovers (
 item_id bigint not null,
 comparison_id bigint not null,
 route_version integer not null,
 stage text not null check (stage in ('project','purchasing','finance','issue')),
 original_assignee uuid not null,
 actor_id uuid not null,
 operation text not null default 'takeover' check(operation in ('takeover','restore')),
 -- Used only to tie a subsequent normal decision to this claim in the same review cycle.
 last_event_id bigint not null default 0,
 reason text not null check (length(reason) between 1 and 1000 and reason ~ '[^[:space:]]'),
 recorded_at timestamptz not null default clock_timestamp(),
 primary key (item_id, route_version)
);
alter table budget_v2.pricing_line_takeovers enable row level security;
revoke all on budget_v2.pricing_line_takeovers from public, anon, authenticated;

create function budget_v2.pricing_takeover_scope(p_actor uuid,p_department bigint)
returns boolean language sql stable set search_path='' as $scope$
 select p_actor is not null
 and (p_actor is distinct from auth.uid() or not workspace_auth_private.first_login_blocks_session())
 and exists(
  select 1 from budget_v2.members m where m.user_id=p_actor and m.active and m.removed_at is null and (
   m.system_admin or (m.finance_admin and exists(
    select 1 from budget_v2.pricing_members pm where pm.user_id=p_actor and pm.active and pm.can_read
   ) and exists(
    select 1 from budget_v2.member_department_access d
    where d.user_id=p_actor and d.department_id=p_department and d.can_view
   ))
  )
 );
$scope$;
revoke all on function budget_v2.pricing_takeover_scope(uuid,bigint) from public,anon,authenticated;

-- Keep conflicts from the explicit takeover path even if a separate named
-- normal Finance overlap exception exists for the actor.
create function budget_v2.pricing_takeover_independent(p_actor uuid,p_item bigint,p_stage text,p_creator uuid,p_finance_actor uuid)
returns boolean language sql stable set search_path='' as $independent$
 select p_actor is not null and p_actor is distinct from p_creator
 and (p_stage<>'issue' or p_actor is distinct from p_finance_actor)
 and not exists (
  select 1 from budget_v2.pricing_line_route_events e where e.item_id=p_item and e.actor_id=p_actor
  and e.id > coalesce((
   select max(a.id) from budget_v2.pricing_line_route_events a
   where a.item_id=p_item and a.from_stage='creator' and a.action='resubmit'
  ),0)
  and (e.action in ('sent','resubmit') or e.from_stage is distinct from p_stage)
 );
$independent$;
revoke all on function budget_v2.pricing_takeover_independent(uuid,bigint,text,uuid,uuid) from public,anon,authenticated;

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

create function public.budget_v2_pricing_workflow_takeover_queue()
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
revoke all on function public.budget_v2_pricing_workflow_takeover_queue() from public,anon;
grant execute on function public.budget_v2_pricing_workflow_takeover_queue() to authenticated;

create function public.budget_v2_pricing_take_over_line(p_item_id bigint,p_version integer,p_reason text)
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
revoke all on function public.budget_v2_pricing_take_over_line(bigint,integer,text) from public,anon;
grant execute on function public.budget_v2_pricing_take_over_line(bigint,integer,text) to authenticated;

create function public.budget_v2_pricing_active_takeovers()
returns jsonb language sql stable security definer set search_path='' as $active$
 select coalesce(jsonb_agg(jsonb_build_object(
  'item_id',r.item_id,'version',r.position_version,'comparison',c.comparison_no,
  'stage',r.stage,'line',i.line_no,'mine',r.recipient_id=auth.uid(),
  'assignee',coalesce(nullif(original.display_name,''),original.username,'Original assignee')
 ) order by c.id desc,i.line_no),'[]'::jsonb)
 from budget_v2.pricing_line_routes r
 join budget_v2.pricing_comparisons c on c.id=r.comparison_id
 join budget_v2.pricing_items i on i.id=r.item_id
 join budget_v2.pricing_line_takeovers k on k.item_id=r.item_id and k.route_version=r.position_version
  and k.stage=r.stage and k.operation='takeover' and k.actor_id=r.recipient_id
 left join budget_v2.members original on original.user_id=k.original_assignee
 where c.status='line_workflow' and not workspace_auth_private.first_login_blocks_session() and (
  r.recipient_id=auth.uid() and exists(select 1 from budget_v2.members m where m.user_id=auth.uid() and m.active and m.removed_at is null)
  or exists(select 1 from budget_v2.members m where m.user_id=auth.uid() and m.active and m.removed_at is null and m.system_admin)
 );
$active$;
revoke all on function public.budget_v2_pricing_active_takeovers() from public,anon;
grant execute on function public.budget_v2_pricing_active_takeovers() to authenticated;

create function public.budget_v2_pricing_restore_taken_line(p_item_id bigint,p_version integer,p_reason text)
returns jsonb language plpgsql security definer set search_path='' as $restore$
declare
 actor uuid:=auth.uid();
 reason text:=nullif(regexp_replace(p_reason,'^[[:space:]]+|[[:space:]]+$','','g'),'');
 c budget_v2.pricing_comparisons%rowtype;
 r budget_v2.pricing_line_routes%rowtype;
 k budget_v2.pricing_line_takeovers%rowtype;
begin
 if actor is null or workspace_auth_private.first_login_blocks_session() or not exists(select 1 from budget_v2.members m where m.user_id=actor and m.active and m.removed_at is null)
 then raise exception 'The claimed assignment is unavailable' using errcode='42501';end if;
 if reason is null or length(reason)>1000 then raise exception 'Enter a restore reason, up to 1000 characters' using errcode='22023';end if;
 select c0.* into c from budget_v2.pricing_comparisons c0
 join budget_v2.pricing_line_routes r0 on r0.comparison_id=c0.id
 where r0.item_id=p_item_id and (r0.recipient_id=actor or exists(
  select 1 from budget_v2.members m where m.user_id=actor and m.active and m.removed_at is null and m.system_admin
 )) for update of c0;
 if not found then raise exception 'The claimed assignment is unavailable' using errcode='42501';end if;
 select * into strict r from budget_v2.pricing_line_routes where item_id=p_item_id for update;
 if r.position_version is distinct from p_version then raise exception 'This assignment changed. Refresh the queue' using errcode='40001';end if;
 select * into k from budget_v2.pricing_line_takeovers x
 where x.item_id=p_item_id and x.route_version=r.position_version and x.operation='takeover'
  and x.stage=r.stage and x.actor_id=r.recipient_id;
 if c.status is distinct from 'line_workflow' or k.item_id is null
 or (actor<>k.actor_id and not exists(
  select 1 from budget_v2.members m where m.user_id=actor and m.active and m.removed_at is null and m.system_admin
 ))
 then raise exception 'The claimed assignment is unavailable' using errcode='42501';end if;
 if not exists(select 1 from budget_v2.members m where m.user_id=k.original_assignee and m.active and m.removed_at is null)
 then raise exception 'The original assignee is no longer active. Contact the administrator to recover this assignment';end if;

 update budget_v2.pricing_line_routes set recipient_id=k.original_assignee,
  position_version=r.position_version+1,updated_at=now() where item_id=r.item_id;
 insert into budget_v2.pricing_line_takeovers(item_id,comparison_id,route_version,stage,original_assignee,actor_id,reason,operation)
 values(r.item_id,c.id,r.position_version+1,r.stage,r.recipient_id,actor,reason,'restore');
 return jsonb_build_object('item_id',r.item_id,'version',r.position_version+1,'stage',r.stage);
end
$restore$;
revoke all on function public.budget_v2_pricing_restore_taken_line(bigint,integer,text) from public,anon;
grant execute on function public.budget_v2_pricing_restore_taken_line(bigint,integer,text) to authenticated;

-- A temporary assignee must not create or remove eligibility for a full-quote
-- discount. The existing issuance action still requires authority on every line.
create or replace function budget_v2.pricing_quote_values(p_comparison_id bigint)
returns table(offer_id bigint,supplier_id bigint,item_id bigint,base_total numeric,quote_discount numeric,
              issued_discount numeric,issued_total numeric,full_ready boolean,mode text,has_quote_discount boolean)
language sql stable set search_path='' as $allocation$
 with amounts as (
  select o.id,o.item_id,o.comparison_supplier_id,o.alternative_key,o.alternative_description,
    i.line_no,i.quantity,o.quote_basis_qty,coalesce(takeover.original_assignee,r.recipient_id)::text as issuer,cs.quote_discount_mode,cs.quote_discount_sar*100 as requested,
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
  left join budget_v2.pricing_quote_discount_issuance snap on snap.offer_id=o.id
  where o.comparison_id=p_comparison_id
 ), grouped as (
  select *,sum(a.basis_cents) over vendor as basis_total,
   bool_and(coalesce(a.this_ready,false)) filter(where a.alternative_key is null and a.alternative_description is null) over vendor as all_ready,
   bool_or(a.snap_total is not null) filter(where a.alternative_key is null and a.alternative_description is null) over vendor as any_issued,
   min(a.issuer) filter(where a.alternative_key is null and a.alternative_description is null) over vendor as min_issuer,
   max(a.issuer) filter(where a.alternative_key is null and a.alternative_description is null) over vendor as max_issuer
  from amounts a window vendor as (partition by a.comparison_supplier_id)
 ), distribution as (
  select *,least(g.requested,g.basis_total) as target,
   case when g.basis_total>0 then floor(g.basis_cents*least(g.requested,g.basis_total)/g.basis_total) else 0 end as initial,
   case when g.basis_total>0 then mod(g.basis_cents*least(g.requested,g.basis_total),g.basis_total) else 0 end as remainder
  from grouped g
 ), rounded as (
  select *,
    d.initial+case when row_number() over(partition by d.comparison_supplier_id order by d.remainder desc,d.line_no,d.id)
     <=d.target-sum(d.initial) over(partition by d.comparison_supplier_id) then 1 else 0 end as allocated_cents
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
 from current_values v
$allocation$;

-- Do not expand item visibility just because one assigned technical line is covered.
CREATE OR REPLACE FUNCTION public.budget_v2_pricing_project_manager_report(p_comparison_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare report jsonb;
begin
  with target as (
    select c.id,c.comparison_no,c.comparison_date,c.status,c.project_id,c.department_id,c.created_by
    from budget_v2.pricing_comparisons c
    where c.id=p_comparison_id and (
      (c.status in ('submitted','pending_approval') and budget_v2.pricing_project_manager_eligible(auth.uid())
       and budget_v2.project_manager_assigned_order(auth.uid(),c.target_order_id,c.project_id))
      or (c.status='line_workflow' and exists (
       select 1 from budget_v2.pricing_line_routes r where r.comparison_id=c.id and r.stage='project'
        and budget_v2.pricing_line_can_act(auth.uid(),r.item_id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor)
      )))

  ), aliases as (
    select s.id,s.supplier_name_snapshot,
           row_number() over (order by md5(t.id::text || ':' || auth.uid()::text || ':' || s.id::text)) as ordinal
    from target t join budget_v2.pricing_comparison_suppliers s on s.comparison_id=t.id
  ), quote_values as materialized (select q.* from target ctx cross join lateral budget_v2.pricing_quote_values(ctx.id) q)
  select jsonb_build_object(
    'number',t.comparison_no,'date',t.comparison_date,
    'suppliers',(select coalesce(jsonb_agg('Supplier ' || a.ordinal order by a.ordinal),'[]') from aliases a),
    'items',(select coalesce(jsonb_agg(jsonb_build_object(
      'id',i.id,'line',i.line_no,'item_code',i.item_code,
      'description',case when exists (
        select 1 from aliases a
        where nullif(btrim(a.supplier_name_snapshot),'') is not null
          and strpos(lower(i.description),lower(btrim(a.supplier_name_snapshot))) > 0
      ) then 'Description withheld for blind review' else i.description end,
      'quantity',i.quantity,'unit',i.unit,
      'offers',(select coalesce(jsonb_agg(jsonb_build_object(
        'id',o.id,'supplier',a.ordinal,'unit_price',case when qv.quote_discount>0 then round((qv.base_total-qv.quote_discount)/i.quantity,6) else o.net_unit_price_sar end,
        'line_total_before_quote_discount',qv.base_total,'quote_discount_allocated_sar',qv.quote_discount,'quote_discount_mode',qv.mode,
        'alternative_key',o.alternative_key,'alternative_description',budget_v2.pricing_blind_alternative(t.id,o.alternative_description),
        'line_total',qv.base_total-qv.quote_discount
      ) order by (o.alternative_key is not null),case when o.alternative_key is null then a.ordinal end,o.id,a.ordinal),'[]')
      from aliases a join budget_v2.pricing_offers o on o.comparison_supplier_id=a.id left join quote_values qv on qv.offer_id=o.id
      where o.comparison_id=t.id and o.item_id=i.id)
    ) order by i.line_no),'[]')
    from budget_v2.pricing_items i where i.comparison_id=t.id
     and (t.status<>'line_workflow' or exists(
      select 1 from budget_v2.pricing_line_routes r
      where r.item_id=i.id and r.stage='project'
       and budget_v2.pricing_line_can_act(auth.uid(),r.item_id,r.stage,t.project_id,t.department_id,t.created_by,r.finance_actor)
     )))
  ) into report from target t;
  if report is null then raise exception 'Comparison is unavailable for this project' using errcode='42501'; end if;
  return report;
end
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_comparison_history(p_comparison_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
 c budget_v2.pricing_comparisons%rowtype;
 actor uuid := auth.uid();
 takeover_only boolean;
begin
 select * into c from budget_v2.pricing_comparisons where id=p_comparison_id;
 if not found or actor is null or not (
  (budget_v2.can_access_pricing_department(c.department_id,'read') and exists (
   select 1 from budget_v2.members m join budget_v2.pricing_members pm using(user_id)
   where m.user_id=actor and m.active and pm.active and pm.can_read
  ))
  or (c.status='line_workflow' and exists (
   select 1 from budget_v2.pricing_line_routes r
   where r.comparison_id=c.id and r.stage in ('project','purchasing','finance')
     and budget_v2.pricing_line_can_act(actor,r.item_id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor)
  ))
 ) then
  raise exception 'This comparison is unavailable' using errcode='42501';
 end if;


 -- Direct report permissions are unchanged. A claimant relying on workflow
 -- authority alone must not receive historical records for other items.
 takeover_only:=not (budget_v2.can_access_pricing_department(c.department_id,'read') and exists (
  select 1 from budget_v2.members m join budget_v2.pricing_members pm using(user_id)
  where m.user_id=actor and m.active and pm.active and pm.can_read
 ));
 -- Simulation only: do not insert into formal purchase history. The existing
 -- authorization above also applies to this path; the live demo batch gates it.
 if exists(select 1 from training_demo.batch b
   where b.order_id=c.target_order_id and b.project_id=c.project_id and b.customer_id=c.customer_id
     and b.department_id=c.department_id and not c.is_preliminary) then
  return coalesce((
   select jsonb_agg(jsonb_build_object(
    'item_code',sample.item_code,'unit_key','piece','purchase_count',2,
    'lowest_unit_price',sample.lowest,'average_unit_price',sample.average,'is_demo',true
   ) order by sample.item_code)
   from (
    select distinct lower(btrim(i.item_code)) item_code,training_demo.low_at(plan.pos::int) lowest,training_demo.low_at(plan.pos::int)+5 average
    from training_demo.batch b
    cross join lateral unnest(b.item_codes) with ordinality as plan(code,pos)
    join budget_v2.pricing_items i on i.comparison_id=c.id and lower(btrim(i.item_code))=lower(btrim(plan.code))
    where b.order_id=c.target_order_id
     and (not takeover_only or exists (
      select 1 from budget_v2.pricing_line_routes r where r.item_id=i.id and r.stage in ('project','purchasing','finance')
       and budget_v2.pricing_line_can_act(actor,r.item_id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor)
     ))
     and regexp_replace(lower(btrim(i.unit)),'[[:space:]]+',' ','g') in ('pc','pcs','piece','pieces','piece (pc)')
   ) sample
  ),'[]'::jsonb);
 end if;
 return coalesce((
  select jsonb_agg(to_jsonb(result)) from (
   select codes.item_code,keys.unit_key,count(*) purchase_count,
    min(h.unit_price) lowest_unit_price,
    sum(h.unit_price*h.quantity)/nullif(sum(h.quantity),0) average_unit_price
   from (select distinct lower(btrim(i.item_code)) item_code
         from budget_v2.pricing_items i where i.comparison_id=c.id and nullif(btrim(i.item_code),'') is not null
     and (not takeover_only or exists (
      select 1 from budget_v2.pricing_line_routes r where r.item_id=i.id and r.stage in ('project','purchasing','finance')
       and budget_v2.pricing_line_can_act(actor,r.item_id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor)
     ))) codes
   join budget_v2.pricing_item_master m on lower(btrim(m.item_code))=codes.item_code
   join budget_v2.pricing_historical_purchases h on h.item_id=m.id
   cross join lateral (select regexp_replace(lower(btrim(coalesce(nullif(btrim(h.unit),''),m.unit,''))),'[[:space:]]+',' ','g') unit_text) normalized
   cross join lateral (select case when normalized.unit_text in ('pc','pcs','piece','pieces','piece (pc)')
                      then 'piece' else normalized.unit_text end as unit_key) keys
   where upper(btrim(h.currency))='SAR'
   group by codes.item_code,keys.unit_key
  ) result
 ),'[]'::jsonb);
end;
$function$;
