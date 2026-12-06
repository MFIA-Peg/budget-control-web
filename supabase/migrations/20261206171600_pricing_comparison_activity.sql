-- Activity metadata only: never serialize raw audit bodies, notes or supplier data.
create function public.budget_v2_pricing_comparison_activity(p_comparison_id bigint,p_offset integer default 0)
returns jsonb language sql stable security definer set search_path='' as $$
 with access as (
  select c.*,auth.uid() as viewer,
   (budget_v2.pricing_workflow_supervisor(auth.uid()) or (c.created_by=auth.uid()
      and budget_v2.can_access_pricing_department(c.department_id,'read')
      and exists(select 1 from budget_v2.pricing_members pm where pm.user_id=auth.uid() and pm.active and pm.can_read))) as owner_or_supervisor,
   exists(select 1 from budget_v2.pricing_preliminary_reviews p where p.comparison_id=c.id
    and p.recipient=auth.uid() and p.state in ('in_review','awaiting_link')
    and budget_v2.pricing_preliminary_recipient(c,c.created_by,auth.uid(),p.recipient_role)) as preliminary_reviewer
  from budget_v2.pricing_comparisons c
  where c.id=p_comparison_id and exists(select 1 from budget_v2.members m where m.user_id=auth.uid() and m.active)
 ), visible_lines as (
  select r.item_id from access a join budget_v2.pricing_line_routes r on r.comparison_id=a.id
  where a.owner_or_supervisor or (r.stage in ('project','purchasing','finance','issue')
   and (r.recipient_id is null or r.recipient_id=a.viewer)
   and budget_v2.pricing_line_can_act(a.viewer,r.item_id,r.stage,a.project_id,a.department_id,a.created_by,r.finance_actor))
 ), events as (
  select e.id,1 as source,e.recorded_at as at,e.actor_id,e.action,e.from_stage,e.to_stage,i.line_no,
   e.action='resubmit' and (e.event_data->>'prior_specification' is distinct from e.event_data->>'specification') as specification_changed,
   case when jsonb_typeof(e.event_data->'revised_prices')='array' then jsonb_array_length(e.event_data->'revised_prices') else 0 end as price_edits,
   nullif(e.event_data->>'recipient_id','') as recipient
  from visible_lines v join budget_v2.pricing_line_route_events e on e.item_id=v.item_id
  join budget_v2.pricing_items i on i.id=e.item_id
  union all
  select b.id,0,b.created_at,b.actor,b.action,null,null,null,false,0,b.details->>'recipient'
  from access a join budget_v2.pricing_audit_log b on b.entity_type='comparison' and b.entity_id=a.id
  where (a.owner_or_supervisor or a.preliminary_reviewer or exists(select 1 from visible_lines)) and (
   b.action in ('preliminary_review_send','preliminary_review_approve','preliminary_review_return','preliminary_review_withdraw',
    'preliminary_review_link','preliminary_review_budget','preliminary_review_archive','preliminary_review_reopen',
    'submitted','approved','returned','rejected','preliminary_linked_to_customer_po','pricing_creator_closed_rejected')
   or b.action='created' and (
    b.created_at>a.submitted_at or exists(select 1 from budget_v2.pricing_audit_log old
     where old.entity_type='comparison' and old.entity_id=a.id and old.action in ('submitted','preliminary_review_send')
      and (old.created_at,old.id)<(b.created_at,b.id))
   )
  )
 ), page as (
  select events.* from events order by at desc,source desc,id desc
  limit 26 offset greatest(coalesce(p_offset,0),0)
 )
 select jsonb_build_object('has_more',(select count(*)>25 from page),'events',coalesce((
  select jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
    'at',p.at,'actor',coalesce(nullif(m.display_name,''),m.username,'Former user'),
    'action',p.action,'from_stage',p.from_stage,'to_stage',p.to_stage,'line',p.line_no,
    'specification_changed',p.specification_changed,'price_edits',p.price_edits,
    'recipient',coalesce(nullif(dest.display_name,''),dest.username)
  )) order by p.at desc,p.source desc,p.id desc)
  from (select * from page order by at desc,source desc,id desc limit 25) p
  left join budget_v2.members m on m.user_id=p.actor_id
  left join budget_v2.members dest on dest.user_id::text=p.recipient
 ),'[]'::jsonb))
$$;
revoke all on function public.budget_v2_pricing_comparison_activity(bigint,integer) from public,anon;
grant execute on function public.budget_v2_pricing_comparison_activity(bigint,integer) to authenticated;
notify pgrst,'reload schema';
