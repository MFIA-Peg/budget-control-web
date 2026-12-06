-- Authenticated members may read only their own workspace display name.
create function public.budget_v2_current_user_name()
returns text
language sql stable security definer
set search_path to ''
as $function$
 select coalesce(nullif(btrim(m.username),''),nullif(btrim(m.display_name),''))
 from budget_v2.members m
 where m.user_id=auth.uid() and m.active
$function$;
revoke all on function public.budget_v2_current_user_name() from public, anon;
grant execute on function public.budget_v2_current_user_name() to authenticated;

-- Status only: no commercial terms, line descriptions, names, comments, or identifiers
-- that can be used to open the underlying full report.
create function public.budget_v2_pricing_open_comparison_status()
returns jsonb
language sql stable security definer
set search_path to ''
as $function$
 with actor as (
  select m.user_id,budget_v2.pricing_workflow_supervisor(m.user_id) as supervisor,
   coalesce(p.active and p.can_read,false) as can_read
  from budget_v2.members m left join budget_v2.pricing_members p using(user_id)
  where m.user_id=auth.uid() and m.active
 ), visible as (
  select c.id,c.comparison_no,c.status,c.updated_at,c.is_preliminary,
   rd.finance_outcome,rd.issued_at,rd.reviewer_id,
   greatest(c.updated_at,rd.final_at) as changed_at
  from actor a
  join budget_v2.pricing_comparisons c on c.status in ('draft','returned','submitted','pending_approval','line_workflow','approved')
  left join budget_v2.pricing_review_rounds rd on (rd.comparison_id,rd.submitted_at)=(c.id,c.submitted_at)
  where (c.status<>'approved' or (rd.finance_outcome='approved' and rd.issued_at is null))
   and (
    a.supervisor
    or (a.can_read and budget_v2.can_access_pricing_department(c.department_id,'read') and
        (c.created_by=a.user_id or (c.status<>'draft' and not coalesce(c.is_preliminary,false))))
    or (not coalesce(c.is_preliminary,false) and c.status in ('submitted','pending_approval','line_workflow') and
        budget_v2.pricing_line_role(a.user_id,'project',c.project_id,c.department_id,c.created_by) and
        budget_v2.project_manager_assigned_order(a.user_id,c.target_order_id,c.project_id))
    or (c.status='line_workflow' and
        budget_v2.pricing_line_role(a.user_id,'issue',c.project_id,c.department_id,c.created_by) and
        (exists(select 1 from budget_v2.pricing_line_routes r where r.comparison_id=c.id and r.stage='issue' and r.recipient_id=a.user_id)
         or exists(select 1 from budget_v2.pricing_line_route_events e join budget_v2.pricing_line_routes r on r.item_id=e.item_id
                  where r.comparison_id=c.id and e.from_stage='issue' and e.actor_id=a.user_id)))
   )
 ), status_rows as (
  select v.comparison_no, greatest(v.changed_at,stage.last_route_at) as updated_at,
   case when v.status='line_workflow' then stage.counts else
    jsonb_build_object(case v.status
     when 'draft' then case when v.is_preliminary then 'preliminary' else 'draft' end
     when 'returned' then 'creator' when 'submitted' then 'purchasing'
     when 'pending_approval' then 'finance' when 'approved' then 'issue' end,coalesce(stage.item_count,0))
   end as stages
  from visible v
  left join lateral (
   select jsonb_object_agg(s.stage,s.quantity) as counts,max(s.last_route_at) last_route_at,sum(s.quantity)::bigint as item_count,
    coalesce(bool_or(s.stage in ('creator','project','purchasing','finance','issue')),false) as open_route
   from (select r.stage,count(*) as quantity,max(r.updated_at) last_route_at from budget_v2.pricing_line_routes r
         where r.comparison_id=v.id group by r.stage) s
  ) stage on true
  where v.status<>'line_workflow' or stage.open_route
 )
 select coalesce(jsonb_agg(jsonb_build_object('comparison_no',comparison_no,'updated_at',updated_at,'stages',stages)
  order by updated_at desc nulls last,comparison_no),'[]'::jsonb) from status_rows
$function$;
revoke all on function public.budget_v2_pricing_open_comparison_status() from public, anon;
grant execute on function public.budget_v2_pricing_open_comparison_status() to authenticated;

-- UI capabilities for the signed-in creator's editable draft records only.
create function public.budget_v2_pricing_draft_actions(p_comparison_ids bigint[])
returns jsonb
language sql stable security definer
set search_path to ''
as $function$
 select coalesce(jsonb_object_agg(c.id::text,jsonb_build_object(
  'can_edit',budget_v2.can_access_pricing_department(c.department_id,'edit'),
  'can_delete',budget_v2.can_access_pricing_department(c.department_id,'delete')
 )),'{}'::jsonb)
 from budget_v2.pricing_comparisons c
 where coalesce(cardinality(p_comparison_ids),0)<=500
 and c.id=any(p_comparison_ids) and c.created_by=auth.uid() and c.status in ('draft','returned')
 and exists(select 1 from budget_v2.members m where m.user_id=auth.uid() and m.active)
$function$;
revoke all on function public.budget_v2_pricing_draft_actions(bigint[]) from public, anon;
grant execute on function public.budget_v2_pricing_draft_actions(bigint[]) to authenticated;
