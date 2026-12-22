-- The stage register returns bounded header/group summaries. Offers, review
-- history, alternatives and delivery details are loaded only on explicit open.
begin;
create index if not exists pricing_routes_stage_comparison_idx
 on budget_v2.pricing_line_routes(stage,comparison_id desc,item_id);
create index if not exists pricing_routes_recipient_stage_comparison_idx
 on budget_v2.pricing_line_routes(recipient_id,stage,comparison_id desc,item_id);
create function workspace_operations_impl.pricing_queue_visible(
 c budget_v2.pricing_comparisons,i budget_v2.pricing_items,r budget_v2.pricing_line_routes
) returns boolean language sql stable set search_path='' as $queue$
 select (
   central_read.pricing_ok(c.id,false)
   or (workspace_org_private.pricing_uses_scoped_roles() and (
     workspace_org_private.pricing_assigned_review_action(i.id,auth.uid(),c.project_id,c.department_id,c.created_by)
     or workspace_org_private.pricing_assigned_technical_action(i.id,auth.uid(),c.project_id,c.department_id,c.created_by)
     or ((r.recipient_id=auth.uid() or workspace_org_private.finance_solo_pricing_item(i.id,auth.uid())) and r.stage in ('finance','issue')
      and budget_v2.pricing_line_can_act(auth.uid(),i.id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor))
   ))
 ) and (
  budget_v2.pricing_workflow_supervisor(auth.uid())
  or (workspace_org_private.finance_solo_allowed(workspace_org_private.pricing_company_for_record(c.project_id,c.department_id),auth.uid())
      and workspace_org_private.pricing_company_for_record(c.project_id,coalesce(i.target_department_id,c.department_id))=workspace_org_private.pricing_company_for_record(c.project_id,c.department_id))
  or budget_v2.pricing_line_can_act(auth.uid(),i.id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor)
  or (r.stage='completed' and workspace_org_private.finance_solo_allowed(workspace_org_private.pricing_company_for_record(c.project_id,c.department_id),auth.uid()))
 );
$queue$;
revoke all on function workspace_operations_impl.pricing_queue_visible(budget_v2.pricing_comparisons,budget_v2.pricing_items,budget_v2.pricing_line_routes) from public,anon,authenticated;
create function workspace_operations_impl.pricing_queue_vendor_status(p_comparison_id bigint)
returns jsonb language plpgsql stable set search_path='' as $$
begin
 return public.budget_v2_vendor_comparison_status(p_comparison_id);
exception when insufficient_privilege then
 return null;
end $$;
revoke all on function workspace_operations_impl.pricing_queue_vendor_status(bigint) from public,anon,authenticated;
create function public.budget_v2_pricing_stage_queue_page(p_stage text,p_limit integer default 25,p_before_comparison_id bigint default null,p_search text default '',p_comparison_id bigint default null)
returns jsonb language plpgsql stable security definer set search_path='' as $queue$
declare result jsonb;search_pattern text;
begin
 perform budget_v2.require_operations_identity();
 if auth.uid() is null then raise exception 'Sign-in required' using errcode='42501';end if;
 p_search:=btrim(coalesce(p_search,''));
 if p_stage is null or p_stage not in ('project','purchasing','finance','issue','completed') or p_limit is null or p_limit not between 1 and 50
  or length(p_search)>150 or coalesce(p_before_comparison_id,1)<=0 or coalesce(p_comparison_id,1)<=0 then raise exception 'Invalid stage page filter' using errcode='22023';end if;
 search_pattern:=replace(replace(replace(lower(p_search),chr(92),chr(92)||chr(92)),'%',chr(92)||'%'),'_',chr(92)||'_')||'%';
 -- Select distinct comparison headers first; access predicate on every item.
 with candidates as not materialized (
  select c.id,c.comparison_no
  from budget_v2.pricing_comparisons c
  where (p_comparison_id is null or c.id=p_comparison_id)
   and (p_before_comparison_id is null or c.id<p_before_comparison_id)
   and (p_search='' or lower(c.comparison_no) like search_pattern escape chr(92) or lower(c.title) like search_pattern escape chr(92))
   and exists(select 1 from budget_v2.pricing_line_routes r
     join budget_v2.pricing_items i on i.id=r.item_id and i.comparison_id=c.id
     where r.comparison_id=c.id and r.stage=p_stage and workspace_operations_impl.pricing_queue_visible(c,i,r))
 ), bounded as materialized (
  select * from candidates order by id desc limit p_limit+1
 ), displayed as materialized (select * from bounded order by id desc limit p_limit)
 select jsonb_build_object('groups',coalesce((select jsonb_agg(to_jsonb(x) order by comparison_id desc,revision_no,supplier)
  from (
   select c.id comparison_id,c.comparison_no comparison,p_stage stage,r.revision_id,
    rev.revision_no,
    case when p_stage='issue' then s.supplier_name_snapshot end supplier,
    -- Same item and stage authorization as current inbox; no quote data for blind technical review.
    count(*) line_count,count(*) filter(where budget_v2.pricing_line_can_act(auth.uid(),i.id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor)) actionable_count,
    workspace_operations_impl.pricing_workspace_page_context(c.id) project_context,
    case when p_stage='finance' then workspace_operations_impl.pricing_queue_vendor_status(c.id) end vendor_status
   from displayed d join budget_v2.pricing_comparisons c on c.id=d.id
   join budget_v2.pricing_line_routes r on r.comparison_id=c.id and r.stage=p_stage
   join budget_v2.pricing_items i on i.id=r.item_id and i.comparison_id=c.id
   left join budget_v2.pricing_comparison_revisions rev on rev.id=r.revision_id
   left join budget_v2.pricing_offers o on p_stage='issue' and o.net_unit_price_sar is not null and o.id=r.selected_offer_id and o.comparison_id=c.id and o.item_id=i.id
   left join budget_v2.pricing_comparison_suppliers s on s.id=o.comparison_supplier_id and s.comparison_id=c.id
   where workspace_operations_impl.pricing_queue_visible(c,i,r)
   group by c.id,c.comparison_no,r.revision_id,rev.revision_no,case when p_stage='issue' then s.supplier_name_snapshot end
  ) x),'[]'::jsonb),'next_before_comparison_id',case when (select count(*) from bounded)>p_limit then
   (select min(id)::text from displayed) end)
 into result;
 return result;
end $queue$;
revoke all on function public.budget_v2_pricing_stage_queue_page(text,integer,bigint,text,bigint) from public,anon,authenticated;
grant execute on function public.budget_v2_pricing_stage_queue_page(text,integer,bigint,text,bigint) to authenticated;

CREATE FUNCTION workspace_operations_impl.pricing_stage_queue_detail_base(p_comparison_id bigint,p_stage text)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 with visible_routes as materialized (
  select r.* from budget_v2.pricing_line_routes r
  join budget_v2.pricing_items i on i.id=r.item_id and i.comparison_id=r.comparison_id
  join budget_v2.pricing_comparisons c on c.id=r.comparison_id
  where r.comparison_id=p_comparison_id and r.stage=p_stage
   and workspace_operations_impl.pricing_queue_visible(c,i,r)
 ), quote_values as materialized (
  select q.* from budget_v2.pricing_quote_values(p_comparison_id) q where exists(select 1 from visible_routes)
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
 select coalesce(jsonb_agg(jsonb_build_object('id',o.id,'supplier','Supplier '||a.ordinal,
    'unit_price',case when qv.quote_discount>0 then round((qv.base_total-qv.quote_discount)/i.quantity,6) else o.net_unit_price_sar end,
    'line_total',qv.base_total-qv.quote_discount,'line_total_before_quote_discount',qv.base_total,'quote_discount_allocated_sar',qv.quote_discount,'quote_discount_mode',qv.mode,
    'payment_terms',budget_v2.pricing_blind_alternative(c.id,a.payment_terms),
    'alternative_key',o.alternative_key,'alternative_description',budget_v2.pricing_blind_alternative(c.id,o.alternative_description)) order by (o.alternative_key is not null),case when o.alternative_key is null then a.ordinal end,o.id,a.ordinal),'[]')
   from (select s.id,s.payment_terms,row_number() over(order by md5(c.id::text||':'||auth.uid()::text||':'||s.id::text)) as ordinal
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
 from visible_routes r join budget_v2.pricing_items i on i.id=r.item_id and i.comparison_id=r.comparison_id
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
 cross join lateral (select budget_v2.pricing_workflow_supervisor(auth.uid()) or (workspace_org_private.finance_solo_allowed(workspace_org_private.pricing_company_for_record(c.project_id,c.department_id),auth.uid()) and workspace_org_private.pricing_company_for_record(c.project_id,coalesce(i.target_department_id,c.department_id))=workspace_org_private.pricing_company_for_record(c.project_id,c.department_id)) as supervisor) access
 cross join lateral (select budget_v2.pricing_line_can_act(auth.uid(),i.id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor) as can_act) permission
 where r.stage<>'cancelled' and (access.supervisor or permission.can_act or (r.stage='completed' and workspace_org_private.finance_solo_allowed(workspace_org_private.pricing_company_for_record(c.project_id,c.department_id),auth.uid())))
$function$;
revoke all on function workspace_operations_impl.pricing_stage_queue_detail_base(bigint,text) from public,anon,authenticated;
create function public.budget_v2_pricing_stage_queue_detail(p_comparison_id bigint,p_stage text)
returns jsonb language plpgsql stable security definer set search_path='' as $detail$
declare result jsonb;
begin
 perform budget_v2.require_operations_identity();
 if auth.uid() is null then raise exception 'Sign-in required' using errcode='42501';end if;
 if p_comparison_id is null or p_comparison_id<=0 or p_stage is null or p_stage not in ('project','purchasing','finance','issue','completed') then raise exception 'Invalid workflow detail request' using errcode='22023';end if;
 -- Keep prior enrichments strictly inside the authorized opened comparison.
 select coalesce(jsonb_agg(
  (case when d.value->>'stage'='project' then budget_v2.pricing_blind_technical_price_notes(d.value) else budget_v2.pricing_mark_technical_choice(d.value) end)
   ||jsonb_build_object('technical_alternatives',budget_v2.pricing_technical_variant_states((d.value->>'item_id')::bigint,d.value->>'stage'='project'))
   ||case when milestone.action='accept' and milestone.from_stage='project' then
     jsonb_strip_nulls(jsonb_build_object('required_delivery_date',milestone.event_data->>'required_delivery_date')) else '{}'::jsonb end
  order by d.position),'[]'::jsonb)
 into result from jsonb_array_elements(workspace_operations_impl.pricing_stage_queue_detail_base(p_comparison_id,p_stage)) with ordinality d(value,position)
 left join lateral (select e.action,e.from_stage,e.event_data from budget_v2.pricing_line_route_events e where e.item_id=(d.value->>'item_id')::bigint
  and ((e.action='accept' and e.from_stage='project' and e.to_stage='purchasing') or (e.action='resubmit' and e.from_stage='creator'))
  order by e.id desc limit 1) milestone on true;
 return result;
end $detail$;
revoke all on function public.budget_v2_pricing_stage_queue_detail(bigint,text) from public,anon,authenticated;
grant execute on function public.budget_v2_pricing_stage_queue_detail(bigint,text) to authenticated;
commit;
