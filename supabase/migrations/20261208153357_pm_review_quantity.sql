-- The revised quantity takes effect only when the assigned technical reviewer
-- forwards an accepted offer. Preserve the ordinary review, recipient and
-- optimistic-lock checks, and commit the quantity and decision together.
create function public.budget_v2_pricing_line_approve_with_quantity(
 p_item_id bigint,p_version integer,p_comment text,p_recipient uuid,
 p_destination text,p_offer_id bigint,p_quantity numeric
)
returns text language plpgsql security definer set search_path='' as $quantity_review$
declare
 v_actor uuid:=auth.uid();
 v_comparison budget_v2.pricing_comparisons%rowtype;
 v_route budget_v2.pricing_line_routes%rowtype;
 v_prior_quantity numeric;
 v_next_stage text;
begin
 if v_actor is null then
  raise exception 'Sign in to review a pricing item' using errcode='42501';
 end if;
 if p_destination is distinct from 'purchasing' then
  raise exception 'Technical review can only forward to Purchasing';
 end if;
 if p_quantity is null or p_quantity<=0 or p_quantity>=1000000000000 or trunc(p_quantity,3)<>p_quantity then
  raise exception 'Enter a positive revised quantity with at most three decimal places';
 end if;

 -- Acquire the same comparison and route locks (in the same order) as the
 -- standard transition, so checking the technical stage cannot race a send.
 select c.* into v_comparison from budget_v2.pricing_comparisons c
  join budget_v2.pricing_line_routes r on r.comparison_id=c.id
  where r.item_id=p_item_id for update of c;
 select r.* into v_route from budget_v2.pricing_line_routes r
  where r.item_id=p_item_id for update;
 if v_comparison.status is distinct from 'line_workflow' or coalesce(v_comparison.is_preliminary,true)
    or v_comparison.target_order_id is null or v_route.stage is distinct from 'project'
    or v_route.position_version is distinct from p_version then
  raise exception 'This line is not in your current technical review. Refresh your queue';
 end if;
 if not coalesce(budget_v2.pricing_line_can_act(v_actor,p_item_id,v_route.stage,v_comparison.project_id,
      v_comparison.department_id,v_comparison.created_by,v_route.finance_actor),false) then
  raise exception 'Only the authorized technical reviewer can revise this quantity' using errcode='42501';
 end if;
 select i.quantity into strict v_prior_quantity from budget_v2.pricing_items i
  where i.id=p_item_id and i.comparison_id=v_comparison.id for update;

 -- This also verifies the selected offer and named Purchasing recipient.
 v_next_stage:=public.budget_v2_pricing_line_advance_for_review(
  p_item_id,p_version,'accept',p_comment,p_recipient,p_destination,p_offer_id);
 if v_next_stage is distinct from 'purchasing' then
  raise exception 'Technical review could not be forwarded to Purchasing';
 end if;

 if p_quantity is distinct from v_prior_quantity then
  update budget_v2.pricing_items set quantity=p_quantity,updated_at=now()
   where id=p_item_id and comparison_id=v_comparison.id;
  -- The line remains locked and the standard transition just wrote this event.
  update budget_v2.pricing_line_route_events e
   set event_data=e.event_data||jsonb_build_object('prior_quantity',v_prior_quantity,'quantity',p_quantity)
   where e.id=(select latest.id from budget_v2.pricing_line_route_events latest
    where latest.item_id=p_item_id order by latest.id desc limit 1)
    and e.actor_id=v_actor and e.from_stage='project' and e.action='accept' and e.to_stage='purchasing';
  if not found then raise exception 'This recommendation could not be recorded';end if;
 end if;
 return v_next_stage;
end
$quantity_review$;
revoke all on function public.budget_v2_pricing_line_approve_with_quantity(bigint,integer,text,uuid,text,bigint,numeric)
 from public,anon;
grant execute on function public.budget_v2_pricing_line_approve_with_quantity(bigint,integer,text,uuid,text,bigint,numeric)
 to authenticated;

-- Prefer the earliest quantity recorded immediately before an edit. This also
-- covers a creator reissue after a Project Manager revised the same line.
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
  'quantity',i.quantity,'original_quantity',coalesce(first_edit.quantity,origin.quantity),'unit',i.unit,'comparison',c.comparison_no,'comparison_id',c.id,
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

-- Show the real demo catalog code, not the training item's internal numeric id.
CREATE OR REPLACE FUNCTION public.budget_v2_training_simulator() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $sim$
DECLARE b training_demo.batch; results jsonb;
BEGIN
 IF auth.uid() IS NULL OR NOT EXISTS(SELECT 1 FROM budget_v2.members m WHERE m.user_id=auth.uid() AND m.active AND m.system_admin)
 OR EXISTS(SELECT 1 FROM auth.users u WHERE u.id=auth.uid() AND u.raw_app_meta_data->>'workspace_first_login_pending'='true')
 THEN RAISE EXCEPTION 'System administrator access is required.' USING ERRCODE='42501'; END IF;
 SELECT * INTO b FROM training_demo.batch;
 IF b.token IS NULL THEN RETURN jsonb_build_object('order',null,'scenarios','[]'::jsonb); END IF;
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',c.id,'number',c.comparison_no,'title',c.title,'items',(
  SELECT coalesce(jsonb_agg(jsonb_build_object(
   'id',m.id,'line',i.pos,'item_code',m.item_code,'description',m.description,'quantity',coalesce(picked.quantity,10+i.pos*3),'unit',m.unit,
   'history_low',training_demo.low_at(i.pos::int),'history_avg',training_demo.low_at(i.pos::int)+5,
   'offers',(SELECT jsonb_agg(jsonb_build_object('id',s.id,'name',s.name,'price',
    coalesce(offer.net_unit_price_sar,CASE i.pos WHEN 1 THEN CASE s.pos WHEN 1 THEN 105 ELSE 111 END WHEN 2 THEN CASE s.pos WHEN 1 THEN 215 ELSE 199 END
       ELSE round(training_demo.low_at(i.pos::int)*(1+(CASE WHEN mod(i.pos+s.pos,2)=0 THEN 0.12 ELSE 0.22 END)),2) END)
    ) ORDER BY s.pos)
    FROM (SELECT ps.id,ps.name,sp.pos FROM unnest(b.supplier_ids) WITH ORDINALITY sp(id,pos) JOIN budget_v2.pricing_suppliers ps ON ps.id=sp.id) s
    LEFT JOIN LATERAL (
     SELECT fo.net_unit_price_sar FROM budget_v2.pricing_offers fo JOIN budget_v2.pricing_comparison_suppliers cs ON cs.id=fo.comparison_supplier_id
      WHERE fo.comparison_id=c.id AND fo.item_id=picked.id AND cs.comparison_id=c.id AND cs.supplier_id=s.id AND fo.alternative_key IS NULL
      ORDER BY fo.id LIMIT 1
    ) offer ON true)
   ) ORDER BY i.pos),'[]'::jsonb)
  FROM unnest(b.item_ids) WITH ORDINALITY i(id,pos)
  JOIN budget_v2.pricing_item_master m ON m.id=i.id
  LEFT JOIN LATERAL (SELECT q.id,q.quantity FROM budget_v2.pricing_items q WHERE q.comparison_id=c.id AND q.item_code=m.item_code ORDER BY q.line_no LIMIT 1) picked ON true
 )) ORDER BY c.id),'[]'::jsonb) INTO results
 FROM budget_v2.pricing_comparisons c JOIN budget_v2.orders o ON o.id=b.order_id AND o.order_number LIKE 'DEMO-%'
 WHERE c.target_order_id=b.order_id AND c.project_id=b.project_id AND c.customer_id=b.customer_id AND c.department_id=b.department_id AND NOT c.is_preliminary
  AND (c.id=b.seed_comparison OR c.title=o.code||' · Technical review exercise');
 RETURN jsonb_build_object('order',(SELECT o.order_number FROM budget_v2.orders o WHERE o.id=b.order_id AND o.order_number LIKE 'DEMO-%'),'scenarios',results);
END $sim$;
