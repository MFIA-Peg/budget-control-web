-- True keyset paging for pricing history and creator/supervisor registers.
-- Keep the existing central_read permission boundary; do not serialize its entire
-- result into JSON before applying LIMIT. All fields are from the prior list.
begin;
create index if not exists pricing_comparisons_created_id_idx
 on budget_v2.pricing_comparisons(created_at desc,id desc);
create index if not exists pricing_comparisons_creator_created_id_idx
 on budget_v2.pricing_comparisons(created_by,created_at desc,id desc);
create index if not exists pricing_comparisons_status_created_id_idx
 on budget_v2.pricing_comparisons(status,created_at desc,id desc);
create index if not exists pricing_comparisons_department_created_id_idx
 on budget_v2.pricing_comparisons(department_id,created_at desc,id desc);
create index if not exists pricing_comparisons_reference_prefix_idx
 on budget_v2.pricing_comparisons(lower(comparison_no) text_pattern_ops);
create index if not exists pricing_comparisons_title_prefix_idx
 on budget_v2.pricing_comparisons(lower(title) text_pattern_ops);
create index if not exists pricing_audit_comparison_closed_idx
 on budget_v2.pricing_audit_log(entity_id,id desc)
 where entity_type='comparison' and action='pricing_creator_closed_rejected';

create function workspace_operations_impl.pricing_workspace_page_context(id bigint)
returns jsonb language plpgsql stable set search_path='' as $$
begin
 return public.budget_v2_pricing_comparison_project_context(id);
exception when insufficient_privilege then
 return null;
end $$;
revoke all on function workspace_operations_impl.pricing_workspace_page_context(bigint) from public,anon,authenticated;

create function public.budget_v2_pricing_workspace_page(
 p_scope text,p_limit integer default 50,p_cursor jsonb default null,
 p_search text default '',p_filter text default '',p_include_totals boolean default false
) returns jsonb
language plpgsql stable security definer set search_path='' as $page$
declare
 actor uuid:=auth.uid(); solo boolean; supervisor boolean; reader boolean; entry_add boolean;
 search_pattern text; before_time timestamptz; before_id bigint; result jsonb; totals jsonb;
begin
 perform budget_v2.require_operations_identity();
 if actor is null then raise exception 'Sign-in required' using errcode='42501';end if;
 if p_scope is null or p_scope not in ('all','mine_all','archive') or p_limit is null or p_limit not between 1 and 100
    or length(coalesce(p_search,''))>150 or p_include_totals is null then
   raise exception 'Invalid comparison page filter or limit' using errcode='22023';
 end if;
 p_search:=btrim(coalesce(p_search,''));p_filter:=coalesce(p_filter,'');
 if (p_scope='archive' and p_filter not in ('','approved','rejected')) or
    (p_scope<>'archive' and p_filter not in ('','draft','in_progress','incomplete','completed')) then
  raise exception 'Invalid comparison status filter' using errcode='22023';
 end if;
 if p_cursor is not null then
  if jsonb_typeof(p_cursor)<>'object' or nullif(p_cursor->>'time','') is null or nullif(p_cursor->>'id','') is null then
   raise exception 'Invalid page cursor' using errcode='22023';
  end if;
  before_time:=(p_cursor->>'time')::timestamptz;before_id:=(p_cursor->>'id')::bigint;
  if before_id<=0 or not isfinite(before_time) then raise exception 'Invalid page cursor' using errcode='22023';end if;
 end if;
 reader:=exists(select 1 from budget_v2.members m join budget_v2.pricing_members p using(user_id)
   where m.user_id=actor and m.active and p.active and p.can_read);
 entry_add:=public.budget_v2_my_pricing_assignments() @> '[{"portal":"pricing","role_code":"entry","permission_code":"add"}]'::jsonb;
 solo:=workspace_org_private.finance_solo_any();
 supervisor:=budget_v2.pricing_workflow_supervisor(actor);
 if not reader and not coalesce(entry_add,false) then
   raise exception 'Supplier Pricing read permission required' using errcode='42501';
 end if;
 if p_scope='all' and not coalesce(supervisor,false) and not coalesce(solo,false) then
   raise exception 'Workflow supervisor access is required for All Comparisons' using errcode='42501';
 end if;
 -- Indexed case-insensitive literal prefix search (escape wildcard input).
 search_pattern:=replace(replace(replace(lower(p_search),chr(92),chr(92)||chr(92)),'%',chr(92)||'%'),'_',chr(92)||'_')||'%';
 -- Separate common chronological path: indexed order and LIMIT before building
 -- expensive progress, recipient, context and detail metadata. Progress is evaluated
 -- pre-page only when explicitly filtering by progress.
 if p_scope<>'archive' then
  with candidate as not materialized (
   select c.*,pre.state pre_state,pre.recipient pre_recipient,pre.updated_at pre_at,
    c.created_at sort_time
   from budget_v2.pricing_comparisons c
   left join budget_v2.pricing_preliminary_reviews pre on pre.comparison_id=c.id and c.is_preliminary
   where central_read.pricing_ok(c.id,false) and coalesce(pre.state,'') not in ('archived','budget_reference')
    and (p_scope<>'mine_all' or c.created_by=actor)
    and case when solo then workspace_org_private.finance_solo_allowed(workspace_org_private.pricing_company_for_record(c.project_id,c.department_id),actor)
      else (c.created_by=actor or reader) and
       (budget_v2.can_access_pricing_department(c.department_id,'read') or
        (c.created_by=actor and entry_add and workspace_org_private.pricing_independent_visible(c.id,false))) end
    and (p_search='' or lower(c.comparison_no) like search_pattern escape chr(92) or lower(c.title) like search_pattern escape chr(92))
    and (before_time is null or (c.created_at,c.id)<(before_time,before_id))
    and case
      when p_filter='' then true
      -- These branches are identical to pricing_current_comparison_progress
      -- and avoid its line aggregates for terminal or preliminary headers.
      when c.is_preliminary then p_filter=case coalesce(pre.state,'draft') when 'draft' then 'draft' when 'returned' then 'incomplete' else 'in_progress' end
      when c.status in ('returned','rejected','cancelled') then p_filter='incomplete'
      else budget_v2.pricing_current_comparison_progress(c.id,false)->>'approval_progress'=p_filter end
  ), bounded as materialized (
   select * from candidate order by sort_time desc,id desc limit p_limit+1
  ), displayed as materialized (
   select * from bounded order by sort_time desc,id desc limit p_limit
  )
  select jsonb_build_object('records',coalesce((select jsonb_agg(
   jsonb_build_object('id',c.id,'comparison_no',c.comparison_no,'title',c.title,'comparison_date',c.comparison_date,
    'status',c.status,'return_reason',c.return_reason,'submitted_at',c.submitted_at,'approved_at',c.approved_at,
    'review_decision',c.review_decision,'review_recommendation',c.review_recommendation,
    'final_decision',c.final_decision,'final_decision_reason',c.final_decision_reason,'reviewed_at',c.reviewed_at,'final_decided_at',c.final_decided_at,
    'created_by_current_user',c.created_by=actor,'is_preliminary',c.is_preliminary,'preliminary_review_state',c.pre_state,
    'project_context',workspace_operations_impl.pricing_workspace_page_context(c.id),
    'current_recipients',coalesce((select jsonb_agg(jsonb_build_object('name',display,'sent_at',sent_at) order by display,sent_at)
     from (select coalesce(nullif(btrim(m.display_name),''),nullif(btrim(m.username),'')) display,max(t.sent_at) sent_at
      from (select c.pre_recipient id,c.pre_at sent_at where c.pre_state='in_review'
       union all select r.recipient_id,r.updated_at from budget_v2.pricing_line_routes r where not c.is_preliminary
        and c.status='line_workflow' and r.comparison_id=c.id and r.stage in ('project','purchasing','finance','issue')
       union all select unnest(c.reviewer_ids),c.submitted_at where not c.is_preliminary and c.status='submitted') t
      join budget_v2.members m on m.user_id=t.id and m.active
      where c.created_by=actor or supervisor or workspace_org_private.finance_solo_allowed(workspace_org_private.pricing_company_for_record(c.project_id,c.department_id),actor)
      group by m.user_id,m.display_name,m.username) names where display is not null),'[]'::jsonb))
   ||coalesce(budget_v2.pricing_current_comparison_progress(c.id,false),'{}'::jsonb)
   order by c.sort_time desc,c.id desc) from displayed c),'[]'::jsonb),
   'next_cursor',case when (select count(*) from bounded)>p_limit then
      (select jsonb_build_object('time',sort_time,'id',id::text) from displayed order by sort_time,id limit 1) end)
  into result;
 else
  -- Archive is sorted by the actual close/issue timestamp. Only requested
  -- authorized rows are serialized; derived ordering is kept exactly as before.
  with candidates as not materialized (
   select c.*,pre.state pre_state,rd.issued_at,
    closure.note,coalesce(closure.closed_at,modern.closed_at,c.approved_at,c.final_decided_at,c.updated_at,c.created_at) sort_time
   from budget_v2.pricing_comparisons c
   left join budget_v2.pricing_preliminary_reviews pre on c.id=pre.comparison_id and c.is_preliminary
   left join budget_v2.pricing_review_rounds rd on (rd.comparison_id,rd.submitted_at)=(c.id,c.submitted_at)
   left join lateral (select a.details->>'reason' note,a.created_at closed_at from budget_v2.pricing_audit_log a
    where a.entity_type='comparison' and a.entity_id=c.id and a.action='pricing_creator_closed_rejected' order by a.id desc limit 1) closure on true
   left join lateral (select max(r.updated_at) closed_at from budget_v2.pricing_line_routes r
     where r.comparison_id=c.id and r.stage='completed' and r.po_reference is not null) modern on c.status='approved'
   where central_read.pricing_ok(c.id,false) and c.status in ('approved','rejected')
    and (p_filter='' or c.status=p_filter)
    and coalesce(pre.state,'') not in ('archived','budget_reference')
    and (c.status<>'approved' or rd.finance_outcome is distinct from 'approved' or rd.issued_at is not null)
    and case when solo then workspace_org_private.finance_solo_allowed(workspace_org_private.pricing_company_for_record(c.project_id,c.department_id),actor)
      else (c.created_by=actor or reader) and
       (budget_v2.can_access_pricing_department(c.department_id,'read') or
        (c.created_by=actor and entry_add and workspace_org_private.pricing_independent_visible(c.id,false))) end
    and (p_search='' or lower(c.comparison_no) like search_pattern escape chr(92) or lower(c.title) like search_pattern escape chr(92))
  ), bounded as materialized (
   select * from candidates x where before_time is null or (x.sort_time,x.id)<(before_time,before_id)
   order by sort_time desc,id desc limit p_limit+1
  ), displayed as materialized (select * from bounded order by sort_time desc,id desc limit p_limit)
  select jsonb_build_object('records',coalesce((select jsonb_agg(jsonb_build_object(
   'id',c.id,'comparison_no',c.comparison_no,'title',c.title,'comparison_date',c.comparison_date,'status',c.status,
   'return_reason',c.return_reason,'submitted_at',c.submitted_at,'approved_at',c.approved_at,
   'review_decision',c.review_decision,'review_recommendation',c.review_recommendation,'final_decision',c.final_decision,'final_decision_reason',c.final_decision_reason,
   'reviewed_at',c.reviewed_at,'final_decided_at',c.final_decided_at,
   'created_by_current_user',c.created_by=actor,'is_preliminary',c.is_preliminary,'preliminary_review_state',c.pre_state,
   'project_context',workspace_operations_impl.pricing_workspace_page_context(c.id),
   'archived_at',c.sort_time,'po_issued',c.issued_at is not null or exists(select 1 from budget_v2.pricing_line_routes r
    where r.comparison_id=c.id and r.stage='completed' and r.po_reference is not null),'closure_note',c.note
  ) order by c.sort_time desc,c.id desc) from displayed c),'[]'::jsonb),
   'next_cursor',case when (select count(*) from bounded)>p_limit then
     (select jsonb_build_object('time',sort_time,'id',id::text) from displayed order by sort_time,id limit 1) end)
  into result;
 end if;
 -- Totals are exact over the authorized base, not the displayed page. Explicit
 -- request only: do not slow initial navigation or every search/next page.
 if p_include_totals and p_scope<>'archive' then
  with scoped as materialized (
   select c.id,c.status,pre.state pre_state,budget_v2.pricing_current_comparison_progress(c.id,false)->>'approval_progress' progress
   from budget_v2.pricing_comparisons c
   left join budget_v2.pricing_preliminary_reviews pre on pre.comparison_id=c.id and c.is_preliminary
   where central_read.pricing_ok(c.id,false) and coalesce(pre.state,'') not in ('archived','budget_reference')
    and (p_scope<>'mine_all' or c.created_by=actor)
    and case when solo then workspace_org_private.finance_solo_allowed(workspace_org_private.pricing_company_for_record(c.project_id,c.department_id),actor)
      else (c.created_by=actor or reader) and
       (budget_v2.can_access_pricing_department(c.department_id,'read') or
        (c.created_by=actor and entry_add and workspace_org_private.pricing_independent_visible(c.id,false))) end
  )
  select jsonb_build_object(
   'active',count(*) filter(where progress is distinct from 'completed' and coalesce(pre_state,status) not in ('completed','rejected','cancelled','archived','budget_reference')),
   'draft',count(*) filter(where progress='draft'),
   'workflow',count(*) filter(where status in ('submitted','pending_approval','line_workflow') or pre_state in ('in_review','awaiting_link'))) into totals from scoped;
 end if;
 return result||jsonb_build_object('totals',totals);
end $page$;
revoke all on function public.budget_v2_pricing_workspace_page(text,integer,jsonb,text,text,boolean) from public,anon,authenticated;
grant execute on function public.budget_v2_pricing_workspace_page(text,integer,jsonb,text,text,boolean) to authenticated;
CREATE FUNCTION public.budget_v2_pricing_open_status_page(p_limit integer default 50,p_cursor jsonb default null,p_search text default '',p_stage text default '',p_include_totals boolean default false)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 declare before_time timestamptz; before_ref text; search_pattern text; result jsonb;
 begin
 perform budget_v2.require_operations_identity();
 if auth.uid() is null then raise exception 'Sign-in required' using errcode='42501';end if;
 p_search:=btrim(coalesce(p_search,''));p_stage:=coalesce(p_stage,'');
 if p_limit is null or p_limit not between 1 and 100 or length(p_search)>150 or p_include_totals is null
  or p_stage not in ('','preliminary','preliminary_review','preliminary_link','draft','creator','project','purchasing','finance','issue','completed','cancelled') then
  raise exception 'Invalid status page filter' using errcode='22023';
 end if;
 if p_cursor is not null then
  if jsonb_typeof(p_cursor)<>'object' or nullif(p_cursor->>'time','') is null or nullif(p_cursor->>'ref','') is null then raise exception 'Invalid cursor' using errcode='22023';end if;
  before_time:=(p_cursor->>'time')::timestamptz;before_ref:=p_cursor->>'ref';
  if not isfinite(before_time) then raise exception 'Invalid cursor' using errcode='22023';end if;
 end if;
 search_pattern:=replace(replace(replace(lower(p_search),chr(92),chr(92)||chr(92)),'%',chr(92)||'%'),'_',chr(92)||'_')||'%';
 with actor as (
  select m.user_id,budget_v2.pricing_workflow_supervisor(m.user_id) as supervisor,
   coalesce(p.active and p.can_read,false) as can_read
  from budget_v2.members m left join budget_v2.pricing_members p using(user_id)
  where m.user_id=auth.uid() and m.active
 ), visible as (
  select c.id,c.comparison_no,c.status,c.updated_at,c.is_preliminary,pre.state as pre_state,
   rd.finance_outcome,rd.issued_at,rd.reviewer_id,rd.purchasing_decisions,
   greatest(c.updated_at,rd.final_at,pre.updated_at) as changed_at
  from actor a
  join budget_v2.pricing_comparisons c on c.status in ('draft','returned','submitted','pending_approval','line_workflow','approved')
  left join budget_v2.pricing_preliminary_reviews pre on c.id=pre.comparison_id and c.is_preliminary
  left join budget_v2.pricing_review_rounds rd on (rd.comparison_id,rd.submitted_at)=(c.id,c.submitted_at)
  where central_read.pricing_ok(c.id,false) and (p_search='' or lower(c.comparison_no) like search_pattern escape chr(92))
   and coalesce(pre.state,'') not in ('archived','budget_reference')
   and (c.status<>'approved' or (rd.finance_outcome='approved' and rd.issued_at is null))
   and (
    a.supervisor
    or (pre.recipient=a.user_id and pre.state in ('in_review','awaiting_link')
        and budget_v2.pricing_preliminary_recipient(c,c.created_by,a.user_id,pre.recipient_role))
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
  select v.comparison_no, coalesce(greatest(v.changed_at,stage.last_route_at),'epoch'::timestamptz) as updated_at,
   case when v.status='line_workflow' then stage.counts else
    jsonb_build_object(case v.status
     when 'draft' then case when not v.is_preliminary then 'draft'
      when v.pre_state='in_review' then 'preliminary_review'
      when v.pre_state='awaiting_link' then 'preliminary_link'
      when v.pre_state='returned' then 'creator' else 'preliminary' end
     when 'returned' then 'creator' when 'submitted' then 'purchasing'
     when 'pending_approval' then 'finance' when 'approved' then 'issue' end,coalesce(stage.item_count,(select count(*) from budget_v2.pricing_items i where i.comparison_id=v.id
      and case
       when v.status='approved' then exists(select 1 from budget_v2.pricing_awards a where (a.comparison_id,a.item_id)=(v.id,i.id))
       when v.status='pending_approval' and jsonb_typeof(v.purchasing_decisions)='array' then exists(
        select 1 from jsonb_array_elements(v.purchasing_decisions) decision
        where decision->>'item_id'=i.id::text and decision->>'decision'='accepted')
       else true end),0))
   end as stages
  from visible v
  left join lateral (
   select jsonb_object_agg(s.stage,s.quantity) as counts,max(s.last_route_at) last_route_at,sum(s.quantity)::bigint as item_count,
    coalesce(bool_or(s.stage in ('creator','project','purchasing','finance','issue')),false) as open_route
   from (select r.stage,count(*) as quantity,max(r.updated_at) last_route_at from budget_v2.pricing_line_routes r
         where r.comparison_id=v.id group by r.stage) s
  ) stage on true
  where v.status<>'line_workflow' or stage.open_route
 ), filtered as materialized (
  select * from status_rows where p_stage='' or stages ? p_stage
 ), bounded as materialized (
  select * from filtered where before_time is null or updated_at<before_time or (updated_at=before_time and comparison_no>before_ref)
  order by updated_at desc,comparison_no limit p_limit+1
 ), displayed as materialized (
  select * from bounded order by updated_at desc,comparison_no limit p_limit
 )
 select jsonb_build_object('records',coalesce((select jsonb_agg(to_jsonb(d) order by updated_at desc,comparison_no) from displayed d),'[]'::jsonb),
 'next_cursor',case when (select count(*) from bounded)>p_limit then
 (select jsonb_build_object('time',updated_at,'ref',comparison_no) from displayed order by updated_at,comparison_no desc limit 1) end,
 'totals',case when p_include_totals then (select jsonb_build_object('matching',count(*),
 'finance',count(*) filter(where (stages->>'finance')::bigint>0),
 'issue',count(*) filter(where (stages->>'issue')::bigint>0)) from filtered) end)
 into result;
 return result;
 end $function$;
 revoke all on function public.budget_v2_pricing_open_status_page(integer,jsonb,text,text,boolean) from public,anon,authenticated;
 grant execute on function public.budget_v2_pricing_open_status_page(integer,jsonb,text,text,boolean) to authenticated;

-- Sent comparisons, including preliminary submissions, are paged together and
-- de-duplicated by comparison id before enriching rows.
create index if not exists pricing_comparisons_creator_submitted_idx
 on budget_v2.pricing_comparisons(created_by,submitted_at desc,id desc) where submitted_at is not null;
create index if not exists pricing_audit_preliminary_sent_idx
 on budget_v2.pricing_audit_log(actor,entity_id,created_at desc,id desc) where entity_type='comparison' and action='preliminary_review_send';
create function public.budget_v2_pricing_sent_page(p_limit integer default 50,p_cursor jsonb default null,p_search text default '')
returns jsonb language plpgsql stable security definer set search_path='' as $sent$
declare v_actor uuid:=auth.uid(); before_time timestamptz;before_id bigint;entry_add boolean;search_pattern text;result jsonb;
begin
 perform budget_v2.require_operations_identity();
 if v_actor is null then raise exception 'Sign-in required' using errcode='42501';end if;
 p_search:=btrim(coalesce(p_search,''));
 if p_limit is null or p_limit not between 1 and 100 or length(p_search)>150 then raise exception 'Invalid sent page filter' using errcode='22023';end if;
 if p_cursor is not null then
  if jsonb_typeof(p_cursor)<>'object' or nullif(p_cursor->>'time','') is null or nullif(p_cursor->>'id','') is null then raise exception 'Invalid cursor' using errcode='22023';end if;
  before_time:=(p_cursor->>'time')::timestamptz;before_id:=(p_cursor->>'id')::bigint;
  if before_id<=0 or not isfinite(before_time) then raise exception 'Invalid cursor' using errcode='22023';end if;
 end if;
 entry_add:=public.budget_v2_my_pricing_assignments() @> '[{"portal":"pricing","role_code":"entry","permission_code":"add"}]'::jsonb;
 if not exists(select 1 from budget_v2.pricing_members p join budget_v2.members m using(user_id)
  where p.user_id=v_actor and p.active and m.active and p.can_read and (p.can_add or p.can_edit or m.system_admin))
  and not coalesce(entry_add,false) then raise exception 'Supplier Pricing data entry permission required' using errcode='42501';end if;
 search_pattern:=replace(replace(replace(lower(p_search),chr(92),chr(92)||chr(92)),'%',chr(92)||'%'),'_',chr(92)||'_')||'%';
 with standard as not materialized (
  select c.id,c.submitted_at sort_time,false preliminary,null::jsonb sent_details
  from budget_v2.pricing_comparisons c
  where c.created_by=v_actor and c.submitted_at is not null and central_read.pricing_ok(c.id,false)
   and (budget_v2.can_access_pricing_department(c.department_id,'read') or (entry_add and workspace_org_private.pricing_independent_visible(c.id,false)))
   and (p_search='' or lower(c.comparison_no) like search_pattern escape chr(92) or lower(c.title) like search_pattern escape chr(92))
 ), pre_sent as (
  select distinct on(a.entity_id) a.entity_id,a.created_at,a.details
  from budget_v2.pricing_audit_log a where a.actor=v_actor and a.entity_type='comparison' and a.action='preliminary_review_send'
  order by a.entity_id,a.created_at desc,a.id desc
 ), candidates as (
  select * from standard
  union all
  select c.id,s.created_at,true,s.details from pre_sent s
  join budget_v2.pricing_comparisons c on c.id=s.entity_id and central_read.pricing_ok(c.id,false)
  join budget_v2.pricing_preliminary_reviews r on r.comparison_id=c.id
  where budget_v2.pricing_line_role(v_actor,'creator',c.project_id,c.department_id,c.created_by)
   and not exists(select 1 from standard x where x.id=c.id)
   and (p_search='' or lower(c.comparison_no) like search_pattern escape chr(92) or lower(c.title) like search_pattern escape chr(92))
 ), bounded as materialized (
  select * from candidates where before_time is null or (sort_time,id)<(before_time,before_id)
  order by sort_time desc,id desc limit p_limit+1
 ), displayed as materialized (
  select * from bounded order by sort_time desc,id desc limit p_limit
 )
 select jsonb_build_object('records',coalesce((select jsonb_agg(
  (case when d.preliminary then jsonb_build_object(
   'id',c.id,'comparison_no',c.comparison_no,'title',c.title,'submitted_at',d.sort_time,'status',pre.state,'kind','preliminary',
   'sent_to',coalesce(nullif(btrim(m.display_name),''),m.username),'decision_note',pre.review_note)
  else jsonb_build_object('id',c.id,'comparison_no',c.comparison_no,'title',c.title,'submitted_at',c.submitted_at,
   'status',c.status,'review_decision',c.review_decision,'po_reference',rd.po_reference,'finance_outcome',rd.finance_outcome,'preliminary_at',rd.preliminary_at,
   'line_workflow_summary',coalesce(rd.finance_note,rd.purchasing_note),'line_progress',coalesce(progress.by_stage,'{}'::jsonb),'line_progress_at',progress.latest_at,
   'line_recipients',coalesce(targets.names,'[]'::jsonb),'latest_revision',history.latest,
   'decision_note',case c.status when 'returned' then coalesce(c.return_reason,c.final_decision_reason,c.review_recommendation)
    when 'rejected' then c.final_decision_reason when 'pending_approval' then c.review_recommendation end) end)
  ||jsonb_build_object('project_context',workspace_operations_impl.pricing_workspace_page_context(c.id))
  order by d.sort_time desc,d.id desc)
  from displayed d join budget_v2.pricing_comparisons c on c.id=d.id
  left join budget_v2.pricing_preliminary_reviews pre on pre.comparison_id=c.id and d.preliminary
  left join budget_v2.members m on m.user_id::text=d.sent_details->>'recipient'
  left join budget_v2.pricing_review_rounds rd on (rd.comparison_id,rd.submitted_at)=(c.id,c.submitted_at) and not d.preliminary
  left join lateral (
   select jsonb_object_agg(grouped.stage,grouped.item_count) by_stage,max(grouped.updated_at) latest_at
   from (select r.stage,count(*) item_count,max(r.updated_at) updated_at from budget_v2.pricing_line_routes r where r.comparison_id=c.id group by r.stage) grouped
  ) progress on not d.preliminary
  left join lateral (select jsonb_agg(person.name order by person.name) names from (
   select distinct coalesce(nullif(btrim(m.display_name),''),nullif(btrim(m.username),'')) name
   from budget_v2.pricing_line_routes r join budget_v2.members m on m.user_id=r.recipient_id and m.active
   where r.comparison_id=c.id and r.stage in ('project','purchasing','finance','issue')
  ) person where name is not null) targets on not d.preliminary
  left join lateral (select jsonb_build_object('id',r.id,'number',r.revision_no,'status',r.status) latest
   from budget_v2.pricing_comparison_revisions r where r.comparison_id=c.id and r.creator_id=v_actor
   order by r.revision_no desc limit 1) history on not d.preliminary
 ),'[]'::jsonb),'next_cursor',case when (select count(*) from bounded)>p_limit then
 (select jsonb_build_object('time',sort_time,'id',id::text) from displayed order by sort_time,id limit 1) end)
 into result;
 return result;
end $sent$;
revoke all on function public.budget_v2_pricing_sent_page(integer,jsonb,text) from public,anon,authenticated;
grant execute on function public.budget_v2_pricing_sent_page(integer,jsonb,text) to authenticated;

commit;
