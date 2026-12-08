-- Preserve line history while making cancellation distinct from return and issuance.
alter table budget_v2.pricing_line_routes
 drop constraint pricing_line_routes_stage_check,
 add constraint pricing_line_routes_stage_check check
 (stage in ('project','purchasing','finance','issue','creator','completed','cancelled'));

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_line_advance_for_review(p_item_id bigint, p_version integer, p_action text, p_comment text, p_recipient uuid, p_destination text, p_offer_id bigint DEFAULT NULL::bigint, p_po_reference text DEFAULT NULL::text, p_description text DEFAULT NULL::text, p_revised_prices jsonb DEFAULT '[]'::jsonb)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare c budget_v2.pricing_comparisons%rowtype; r budget_v2.pricing_line_routes%rowtype;
 next_stage text; resume text; note text:=nullif(btrim(p_comment),''); item_description text;
 previous_description text; revised jsonb; offer_before numeric; price_changes jsonb:='[]';
begin
 select c0.* into c from budget_v2.pricing_comparisons c0
 join budget_v2.pricing_line_routes r0 on r0.comparison_id=c0.id
 where r0.item_id=p_item_id for update of c0;
 select * into r from budget_v2.pricing_line_routes where item_id=p_item_id for update;
 if c.status is distinct from 'line_workflow' or r.position_version is distinct from p_version
  then raise exception 'This line changed. Refresh your queue'; end if;
 if not coalesce(budget_v2.pricing_line_can_act(auth.uid(),p_item_id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor),false)
  then raise exception 'Your current role or an earlier action prevents this movement' using errcode='42501'; end if;
 if p_action='cancel' and (p_recipient is not null or p_destination is not null or p_offer_id is not null or p_po_reference is not null)
  then raise exception 'A cancellation cannot be routed, awarded, or issued'; end if;
 if p_action='resubmit' and r.stage='creator' then
  raise exception 'Open Edit Returned Item to revise and restart this item from its first review stage.';
 end if;
 if note is null then raise exception 'Enter a recommendation or reason for this movement'; end if;
 if p_action='accept' and r.stage in ('project','purchasing','finance') and not exists (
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
 if next_stage not in ('creator','completed','cancelled') and not exists (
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
  'offer_id',case when p_action='accept' and r.stage in ('project','purchasing','finance') then p_offer_id end,
  'po_reference',case when next_stage='completed' then btrim(p_po_reference) end)));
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

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_line_inbox()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select coalesce(jsonb_agg(jsonb_build_object(
  'item_id',i.id,'line',i.line_no,'code',i.item_code,'description',
  case when r.stage='project' and exists(
   select 1 from budget_v2.pricing_comparison_suppliers s where s.comparison_id=c.id
    and nullif(btrim(s.supplier_name_snapshot),'') is not null
    and strpos(lower(i.description),lower(btrim(s.supplier_name_snapshot)))>0
  ) then 'Description withheld for blind review' else i.description end,
  'quantity',i.quantity,'original_quantity',origin.quantity,'unit',i.unit,'comparison',c.comparison_no,'comparison_id',c.id,
  'revision_id',r.revision_id,'revision_no',revision.revision_no,
  'stage',r.stage,'resume_stage',r.resume_stage,'version',r.position_version,'can_act',permission.can_act,
  'po_reference',case when access.supervisor then r.po_reference end,
  'offers',case when r.stage in ('purchasing','finance','issue','creator','completed') then (
   select coalesce(jsonb_agg(jsonb_build_object('id',o.id,'supplier',s.supplier_name_snapshot,
    'unit_price',o.net_unit_price_sar,'gross_unit_price',o.gross_unit_price_sar,
    'payment_terms',s.payment_terms,'alternative_key',o.alternative_key,'alternative_description',o.alternative_description,'price_note',o.price_note) order by (o.alternative_key is not null),case when o.alternative_key is null then s.sort_order end,o.id,s.sort_order),'[]')
   from budget_v2.pricing_offers o join budget_v2.pricing_comparison_suppliers s
    on s.id=o.comparison_supplier_id and s.comparison_id=c.id
   where o.comparison_id=c.id and o.item_id=i.id
    and (r.stage not in ('issue','completed') or o.id=r.selected_offer_id)
  ) when r.stage='project' then (
   select coalesce(jsonb_agg(jsonb_build_object('id',o.id,'supplier','Supplier '||a.ordinal,
    'unit_price',o.net_unit_price_sar,'alternative_key',o.alternative_key,'alternative_description',budget_v2.pricing_blind_alternative(c.id,o.alternative_description)) order by (o.alternative_key is not null),case when o.alternative_key is null then a.ordinal end,o.id,a.ordinal),'[]')
   from (select s.id,row_number() over(order by md5(c.id::text||':'||auth.uid()::text||':'||s.id::text)) as ordinal
    from budget_v2.pricing_comparison_suppliers s where s.comparison_id=c.id) a
   join budget_v2.pricing_offers o on o.comparison_supplier_id=a.id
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

create or replace function budget_v2.pricing_current_comparison_progress(p_comparison_id bigint,p_include_items boolean)
returns jsonb language sql stable set search_path='' as $progress$
 with context as (
  select c.id,c.status,c.is_preliminary,pre.state as pre_state,rd.finance_outcome,rd.issued_at,
   coalesce((select jsonb_object_agg(d->>'item_id',d->>'decision')
    from jsonb_array_elements(case when jsonb_typeof(rd.purchasing_decisions)='array' then rd.purchasing_decisions else '[]'::jsonb end) d
    where d->>'item_id' is not null),'{}'::jsonb) as purchasing_decisions,
   coalesce((select jsonb_object_agg(d->>'item_id',d->>'decision')
    from jsonb_array_elements(case when jsonb_typeof(rd.finance_decisions)='array' then rd.finance_decisions else '[]'::jsonb end) d
    where d->>'item_id' is not null),'{}'::jsonb) as finance_decisions,
   exists(select 1 from budget_v2.pricing_line_routes route where route.comparison_id=c.id) as has_routes
  from budget_v2.pricing_comparisons c
  left join budget_v2.pricing_preliminary_reviews pre on pre.comparison_id=c.id and c.is_preliminary
  left join budget_v2.pricing_review_rounds rd on rd.comparison_id=c.id and rd.submitted_at=c.submitted_at
  where c.id=p_comparison_id
 ), item_stages as (
  select i.line_no,i.item_code,i.description,
   case
    when c.is_preliminary then case c.pre_state
     when 'in_review' then 'preliminary_review' when 'awaiting_link' then 'awaiting_link'
     when 'returned' then 'returned' when 'archived' then 'archived'
     when 'budget_reference' then 'budget_reference' else 'draft' end
    when r.stage='creator' then 'returned'
    when r.stage is not null then r.stage
    when c.has_routes or c.status='line_workflow' then 'in_progress'
    when c.status='rejected' or decision.kind='rejected' then 'rejected'
    when c.status='returned' or decision.kind='returned' then 'returned'
    when c.status='approved' then case
     when c.finance_outcome='approved' and c.issued_at is null then 'issue' else 'completed' end
    when c.status='pending_approval' then 'finance'
    when c.status='submitted' then 'purchasing'
    when c.status='draft' then 'draft'
    when c.status='cancelled' then 'cancelled'
    else 'in_progress'
   end as stage
  from context c
  join budget_v2.pricing_items i on i.comparison_id=c.id
  left join budget_v2.pricing_line_routes r on r.item_id=i.id and r.comparison_id=c.id
  cross join lateral (
   select coalesce(c.finance_decisions->>i.id::text,c.purchasing_decisions->>i.id::text) as kind
  ) decision
 ), totals as (
  select count(*) as item_count,
   count(*) filter(where stage in ('issue','completed')) as approved_count,
   bool_or(stage in ('returned','rejected','cancelled')) as has_incomplete
  from item_stages
 )
 select jsonb_build_object(
  'approval_progress',case
   when c.is_preliminary then case coalesce(c.pre_state,'draft')
    when 'draft' then 'draft' when 'returned' then 'incomplete' else 'in_progress' end
   when c.status in ('returned','rejected','cancelled') or coalesce(t.has_incomplete,false) then 'incomplete'
   when t.item_count>0 and t.item_count=t.approved_count then 'completed'
   when not c.has_routes and c.status='approved' then 'completed'
   when c.status='draft' and not c.has_routes then 'draft' else 'in_progress' end,
  'item_stage_counts',coalesce((select jsonb_object_agg(g.stage,g.n) from (
   select stage,count(*) n from item_stages group by stage
  ) g),'{}'::jsonb)
 )||case when p_include_items then jsonb_build_object('items',coalesce((
  select jsonb_agg(jsonb_build_object('line_no',i.line_no,'item_code',i.item_code,'description',i.description,'stage',i.stage)
   order by i.line_no) from item_stages i
 ),'[]'::jsonb)) else '{}'::jsonb end
 from context c cross join totals t
$progress$;

notify pgrst,'reload schema';
