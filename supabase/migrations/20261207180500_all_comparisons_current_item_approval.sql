-- Approval progress for All Comparisons, based on current item routes rather than a
-- header status or an earlier round. Keep the underlying helper private.
create function budget_v2.pricing_current_comparison_progress(p_comparison_id bigint,p_include_items boolean)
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
   bool_or(stage in ('returned','rejected')) as has_incomplete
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
revoke all on function budget_v2.pricing_current_comparison_progress(bigint,boolean) from public,anon,authenticated;

create function public.budget_v2_pricing_comparison_item_progress(p_comparison_id bigint)
returns jsonb language plpgsql stable security definer set search_path='' as $items$
begin
 if not exists (
  select 1 from budget_v2.pricing_comparisons c
  join budget_v2.members m on m.user_id=auth.uid() and m.active
  join budget_v2.pricing_members p on p.user_id=m.user_id and p.active and p.can_read
  where c.id=p_comparison_id and budget_v2.can_access_pricing_department(c.department_id,'read')
   and (c.created_by=m.user_id or budget_v2.pricing_workflow_supervisor(m.user_id))
 ) then
  raise exception 'Comparison not found or access is not permitted' using errcode='42501';
 end if;
 return budget_v2.pricing_current_comparison_progress(p_comparison_id,true);
end
$items$;
revoke all on function public.budget_v2_pricing_comparison_item_progress(bigint) from public,anon;
grant execute on function public.budget_v2_pricing_comparison_item_progress(bigint) to authenticated;

-- Show names only to a comparison owner or workflow supervisor.
CREATE OR REPLACE FUNCTION public.budget_v2_pricing_workspace_list(p_scope text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare visible jsonb; result jsonb;
begin
 if p_scope is null or p_scope not in ('active','mine','submitted','archive','all','mine_all') then
  raise exception 'Choose Active, Mine, Submitted, Archive, All or Mine All';
 end if;
 if not exists(select 1 from budget_v2.members m join budget_v2.pricing_members p using(user_id)
   where m.user_id=auth.uid() and m.active and p.active and p.can_read) then
  raise exception 'Supplier Pricing read permission required' using errcode='42501';
 end if;
 if p_scope='all' and not budget_v2.pricing_workflow_supervisor(auth.uid()) then
  raise exception 'Workflow supervisor access is required for All Comparisons' using errcode='42501';
 end if;
 visible:=case when p_scope='submitted' then public.budget_v2_pricing_my_submissions() else public.budget_v2_pricing_my_comparisons() end;
 select coalesce(jsonb_agg(x.value||jsonb_build_object('created_by_current_user',c.created_by=auth.uid(),'is_preliminary',c.is_preliminary,'preliminary_review_state',pre.state,'current_recipients',coalesce(targets.names,'[]'::jsonb))||case when p_scope in ('all','mine_all')
   then budget_v2.pricing_current_comparison_progress(c.id,false) else '{}'::jsonb end
   ||case when p_scope='archive' then jsonb_build_object('archived_at',coalesce(closure.closed_at,c.approved_at,c.final_decided_at,c.updated_at),'po_issued',rd.issued_at is not null,'closure_note',closure.note) else '{}'::jsonb end order by
   case when p_scope='archive' then coalesce(closure.closed_at,c.approved_at,c.final_decided_at,c.updated_at) end desc nulls last,
   x.ordinality),'[]'::jsonb)
 into result
 from jsonb_array_elements(visible) with ordinality x(value,ordinality)
 join budget_v2.pricing_comparisons c on c.id=(x.value->>'id')::bigint
 left join budget_v2.pricing_preliminary_reviews pre on c.id=pre.comparison_id and c.is_preliminary
 left join budget_v2.pricing_review_rounds rd on (rd.comparison_id,rd.submitted_at)=(c.id,c.submitted_at)
 left join lateral (
   select jsonb_agg(jsonb_build_object('name',names.display,'sent_at',names.sent_at) order by names.display,names.sent_at) as names
   from (
    select coalesce(nullif(btrim(m.display_name),''),nullif(btrim(m.username),'')) as display,max(people.sent_at) as sent_at
    from (
     select pre.recipient as id,pre.updated_at as sent_at where pre.state='in_review'
     union all
     select r.recipient_id,r.updated_at from budget_v2.pricing_line_routes r
     where not c.is_preliminary and c.status='line_workflow' and r.comparison_id=c.id
       and r.stage in ('project','purchasing','finance','issue')
     union all
     select unnest(c.reviewer_ids),c.submitted_at where not c.is_preliminary and c.status='submitted'
    ) people
    join budget_v2.members m on m.user_id=people.id and m.active
    where c.created_by=auth.uid() or budget_v2.pricing_workflow_supervisor(auth.uid())
    group by m.user_id,m.display_name,m.username
   ) names
   where names.display is not null
 ) targets on p_scope in ('active','mine','all','mine_all')
 left join lateral (
   select a.details->>'reason' as note,a.created_at as closed_at from budget_v2.pricing_audit_log a
   where p_scope='archive' and a.entity_type='comparison' and a.entity_id=c.id and a.action='pricing_creator_closed_rejected'
   order by a.id desc limit 1
 ) closure on true
 where coalesce(pre.state,'') not in ('archived','budget_reference')
   and (p_scope not in ('mine','mine_all') or c.created_by=auth.uid())
   and (p_scope in ('all','mine_all') or (p_scope='archive')=(c.status in ('approved','rejected')));
 return result;
end
$function$;
notify pgrst,'reload schema';
