-- Isolated candidate: independent header and explicit detail reads, no workflow writes.
begin;
create index if not exists pricing_legacy_status_id_idx on budget_v2.pricing_comparisons(status,id desc);
create index if not exists pricing_preliminary_recent_idx on budget_v2.pricing_preliminary_reviews(recipient,recipient_role,state,comparison_id desc);
create index if not exists pricing_line_route_comparison_item_idx on budget_v2.pricing_line_routes(comparison_id desc,item_id desc);
create index if not exists pricing_exception_event_lookup_idx on budget_v2.pricing_line_route_events(item_id,id desc) where action in ('not_executed','resume_issue');

create function public.budget_v2_pricing_legacy_queue_page(p_kind text,p_limit integer default 25,p_before_id bigint default null,p_search text default '')
returns jsonb language plpgsql stable security definer set search_path='' as $fn$
declare scoped boolean; result jsonb; actor uuid:=auth.uid();
begin
 perform budget_v2.require_operations_identity();
 if actor is null then raise exception 'Sign-in required' using errcode='42501'; end if;
 if p_kind is null or p_kind not in ('review','finance') or p_limit is null or p_limit not between 1 and 50 or coalesce(p_before_id,1)<=0 or length(coalesce(p_search,''))>150 then raise exception 'Invalid queue page filter' using errcode='22023';end if;
 scoped:=workspace_org_private.pricing_uses_scoped_roles();
 if p_kind='finance' and scoped then
  if not coalesce((public.budget_v2_pricing_access()->>'can_approve')::boolean,false) then raise exception 'Final approval permission required' using errcode='42501';end if;
 else
  if not exists(select 1 from budget_v2.members m join budget_v2.pricing_members p using(user_id)
   where m.user_id=actor and m.active and p.active and
   case when p_kind='review' then p.can_review else p.can_approve end
   and ((m.finance_admin and m.system_admin) or exists(select 1 from budget_v2.member_department_access a where a.user_id=m.user_id and
    case when p_kind='review' then a.can_review else a.can_final_approve end))) then
   raise exception 'Assigned queue permission required' using errcode='42501';
  end if;
 end if;
 with bounded as materialized (
 select c.id,c.title,c.comparison_no,c.department_id,c.status,c.comparison_date,c.notes,c.created_by,c.review_recommendation
 from budget_v2.pricing_comparisons c
 where c.status=case when p_kind='review' then 'submitted' else 'pending_approval' end
 and (p_before_id is null or c.id<p_before_id)
 and (coalesce(p_search,'')='' or strpos(lower(c.comparison_no),lower(btrim(p_search)))>0 or strpos(lower(c.title),lower(btrim(p_search)))>0)
 and (case when p_kind='finance' and scoped then exists(select 1 from budget_v2.pricing_review_rounds r
  where r.comparison_id=c.id and r.submitted_at=c.submitted_at and r.purchasing_outcome='forwarded'
   and r.preliminary_at is not null and r.finance_outcome is null and workspace_org_private.pricing_finance_scope(c.id,r.reviewer_id,false))
 else central_read.pricing_ok(c.id,false) and exists(select 1 from auth.users u where u.id=c.created_by)
   and budget_v2.can_access_pricing_department(c.department_id,case when p_kind='review' then 'review' else 'approve' end)
   and (p_kind<>'review' or c.reviewer_ids is null or exists(select 1 from budget_v2.eligible_pricing_reviewers(c.department_id,c.created_by) e where e.reviewer_id=actor and e.reviewer_id=any(c.reviewer_ids)))
 end)
 order by c.id desc limit p_limit+1
 ), displayed as materialized (select * from bounded order by id desc limit p_limit)
 select jsonb_build_object('rows',coalesce((select jsonb_agg(
 case when p_kind='finance' and scoped then jsonb_build_object('id',x.id,'title',x.title,'comparison_no',x.comparison_no,'department_id',x.department_id)
 else jsonb_build_object('id',x.id,'title',x.title,'comparison_no',x.comparison_no,'department_id',x.department_id,'status',x.status,'comparison_date',x.comparison_date,'notes',x.notes,'created_by',x.created_by,'created_by_name',coalesce(m.display_name,u.email),'review_recommendation',x.review_recommendation) end
 ||jsonb_build_object('project_context',workspace_operations_impl.pricing_workspace_page_context(x.id),
 'vendor_status',case when p_kind='finance' then workspace_operations_impl.pricing_queue_vendor_status(x.id) end)
 order by x.id desc) from displayed x left join budget_v2.members m on m.user_id=x.created_by left join auth.users u on u.id=x.created_by),'[]'::jsonb),
 'next_before_id',case when (select count(*) from bounded)>p_limit then (select min(id)::text from displayed) end)
 into result;
 return result;
end $fn$;
revoke all on function public.budget_v2_pricing_legacy_queue_page(text,integer,bigint,text) from public,anon,authenticated;
grant execute on function public.budget_v2_pricing_legacy_queue_page(text,integer,bigint,text) to authenticated;

create function public.budget_v2_pricing_preliminary_page(p_kind text default 'register',p_limit integer default 50,p_before_id bigint default null,p_search text default '',p_state text default '',p_stage text default '')
returns jsonb language plpgsql stable security definer set search_path='' as $fn$
declare actor uuid:=auth.uid();scoped boolean;result jsonb;
begin
 perform budget_v2.require_operations_identity();
 if actor is null or workspace_auth_private.first_login_blocks_session() or not exists(select 1 from budget_v2.members m where m.user_id=actor and m.active and m.removed_at is null) then raise exception 'An active workflow account is required' using errcode='42501';end if;
 if p_kind is null or p_kind not in ('register','assigned') or p_limit is null or p_limit not between 1 and 50 or coalesce(p_before_id,1)<=0 or length(coalesce(p_search,''))>150 or coalesce(p_stage,'') not in ('','project','purchasing','finance','issue','creator','completed') or length(coalesce(p_state,''))>30 then raise exception 'Invalid preliminary page filter' using errcode='22023';end if;
 scoped:=workspace_org_private.pricing_uses_scoped_roles();
 with bounded as materialized (
 select c.id,c.comparison_no as number,c.comparison_date as date,case when p_kind='register' then coalesce(p.updated_at,c.updated_at) end updated_at,coalesce(p.state,'draft') state,
 p.recipient_role review_stage,coalesce(allowed.reviewer,false) assigned_to_me,case when p_kind='register' then d.name end department,case when p_kind='register' and not access.blind then c.title end title
 from budget_v2.pricing_comparisons c
 left join budget_v2.pricing_preliminary_reviews p on p.comparison_id=c.id
 left join budget_v2.departments d on d.id=c.department_id
 cross join lateral (select
 (budget_v2.pricing_preliminary_cover_assignee(c,p,actor) is null and budget_v2.pricing_line_role(actor,'creator',c.project_id,c.department_id,c.created_by)) manager,
 case when p_kind='assigned' and scoped then workspace_org_private.pricing_preliminary_assigned_reviewer(c.id,p.recipient,p.recipient_role,p.state)
 else (p.recipient=actor and p.state in ('in_review','awaiting_link') and
 (budget_v2.pricing_preliminary_cover_assignee(c,p,actor) is not null or budget_v2.pricing_preliminary_recipient(c,c.created_by,actor,p.recipient_role))) end reviewer) allowed
 cross join lateral (select (not coalesce(allowed.manager,false) or (p_kind='assigned' and scoped)) and p.recipient_role='project' as blind) access
 where c.is_preliminary and coalesce(p.state,'draft')<>'linked'
 and (p_before_id is null or c.id<p_before_id)
 and (case when p_kind='register' then central_read.pricing_ok(c.id,false) and (allowed.manager or allowed.reviewer)
 else c.is_preliminary and allowed.reviewer and (scoped or central_read.pricing_ok(c.id,false)) end)
 and (coalesce(p_state,'')='' or coalesce(p.state,'draft')=p_state)
 and (coalesce(p_stage,'')='' or p.recipient_role=p_stage)
 and (coalesce(p_search,'')='' or strpos(lower(c.comparison_no),lower(btrim(p_search)))>0 or (p_kind='register' and (strpos(lower(d.name),lower(btrim(p_search)))>0 or (not access.blind and strpos(lower(c.title),lower(btrim(p_search)))>0))))
 order by c.id desc limit p_limit+1
 ), displayed as materialized (select * from bounded order by id desc limit p_limit)
 select jsonb_build_object('rows',coalesce((select jsonb_agg(jsonb_strip_nulls(to_jsonb(x)||jsonb_build_object('project_context',workspace_operations_impl.pricing_workspace_page_context(x.id))) order by id desc) from displayed x),'[]'::jsonb),
 'next_before_id',case when (select count(*) from bounded)>p_limit then (select min(id)::text from displayed) end) into result;
 return result;
end $fn$;
revoke all on function public.budget_v2_pricing_preliminary_page(text,integer,bigint,text,text,text) from public,anon,authenticated;
grant execute on function public.budget_v2_pricing_preliminary_page(text,integer,bigint,text,text,text) to authenticated;

create function public.budget_v2_pricing_workflow_takeover_queue_page(p_limit integer default 50,p_before_comparison_id bigint default null,p_before_item_id bigint default null,p_search text default '',p_stage text default '',p_active boolean default null)
returns jsonb language plpgsql stable security definer set search_path='' as $fn$
declare result jsonb;
begin
 perform budget_v2.require_operations_identity();
 if auth.uid() is null then raise exception 'Sign-in required' using errcode='42501';end if;
 if p_limit is null or p_limit not between 1 and 50 or (p_before_comparison_id is null)<>(p_before_item_id is null) or coalesce(p_before_comparison_id,1)<=0 or coalesce(p_before_item_id,1)<=0 or length(coalesce(p_search,''))>150 or length(coalesce(p_stage,''))>30 then raise exception 'Invalid queue filter' using errcode='22023';end if;
 with bounded as materialized (
 select r.comparison_id comparison_id,r.item_id item_id,jsonb_build_object('item_id',r.item_id,'version',r.position_version,'comparison_id',r.comparison_id,'comparison',c.comparison_no,'stage',r.stage,'line',i.line_no,'assignee',coalesce(nullif(assigned.display_name,''),assigned.username,'Assigned user')) row_data
 from budget_v2.pricing_line_routes r
  join central_read.pricing_comparisons() c on c.id=r.comparison_id
  join central_read.pricing_items() i on i.id=r.item_id
  left join budget_v2.members assigned on assigned.user_id=r.recipient_id
  where c.status='line_workflow' and c.target_order_id is not null and not c.is_preliminary
   and r.stage in ('project','purchasing','finance','issue')
   and r.recipient_id is not null and r.recipient_id<>auth.uid()
   and budget_v2.pricing_takeover_scope(auth.uid(),c.department_id)
   and budget_v2.pricing_takeover_independent(auth.uid(),r.item_id,r.stage,c.created_by,r.finance_actor)
   and not exists (
    select 1 from budget_v2.pricing_line_takeovers k where k.item_id=r.item_id and k.route_version=r.position_version and k.operation='takeover'
   )
 and (p_before_comparison_id is null or (r.comparison_id,r.item_id)<(p_before_comparison_id,p_before_item_id))
 and (coalesce(p_search,'')='' or strpos(lower(c.comparison_no),lower(btrim(p_search)))>0)
 and (coalesce(p_stage,'')='' or r.stage=p_stage)

 order by r.comparison_id desc,r.item_id desc limit p_limit+1
 ),displayed as materialized(select * from bounded order by comparison_id desc,item_id desc limit p_limit)
 select jsonb_build_object('rows',coalesce((select jsonb_agg(row_data order by comparison_id desc,item_id desc) from displayed),'[]'::jsonb),
 'next_cursor',case when (select count(*) from bounded)>p_limit then (select jsonb_build_object('comparison_id',comparison_id::text,'item_id',item_id::text) from displayed order by comparison_id,item_id limit 1) end) into result;
 return result;
end $fn$;
revoke all on function public.budget_v2_pricing_workflow_takeover_queue_page(integer,bigint,bigint,text,text,boolean) from public,anon,authenticated;
grant execute on function public.budget_v2_pricing_workflow_takeover_queue_page(integer,bigint,bigint,text,text,boolean) to authenticated;

create function public.budget_v2_pricing_active_takeovers_page(p_limit integer default 50,p_before_comparison_id bigint default null,p_before_item_id bigint default null,p_search text default '',p_stage text default '',p_active boolean default null)
returns jsonb language plpgsql stable security definer set search_path='' as $fn$
declare result jsonb;
begin
 perform budget_v2.require_operations_identity();
 if auth.uid() is null then raise exception 'Sign-in required' using errcode='42501';end if;
 if p_limit is null or p_limit not between 1 and 50 or (p_before_comparison_id is null)<>(p_before_item_id is null) or coalesce(p_before_comparison_id,1)<=0 or coalesce(p_before_item_id,1)<=0 or length(coalesce(p_search,''))>150 or length(coalesce(p_stage,''))>30 then raise exception 'Invalid queue filter' using errcode='22023';end if;
 with bounded as materialized (
 select r.comparison_id comparison_id,r.item_id item_id,jsonb_build_object('item_id',r.item_id,'version',r.position_version,'comparison',c.comparison_no,'stage',r.stage,'line',i.line_no,'mine',r.recipient_id=auth.uid(),'assignee',coalesce(nullif(original.display_name,''),original.username,'Original assignee')) row_data
 from budget_v2.pricing_line_routes r
 join central_read.pricing_comparisons() c on c.id=r.comparison_id
 join central_read.pricing_items() i on i.id=r.item_id
 join budget_v2.pricing_line_takeovers k on k.item_id=r.item_id and k.route_version=r.position_version
  and k.stage=r.stage and k.operation='takeover' and k.actor_id=r.recipient_id
 left join budget_v2.members original on original.user_id=k.original_assignee
 where c.status='line_workflow' and not workspace_auth_private.first_login_blocks_session() and (
  r.recipient_id=auth.uid() and exists(select 1 from budget_v2.members m where m.user_id=auth.uid() and m.active and m.removed_at is null)
  or exists(select 1 from budget_v2.members m where m.user_id=auth.uid() and m.active and m.removed_at is null and m.system_admin)
 )
 and (p_before_comparison_id is null or (r.comparison_id,r.item_id)<(p_before_comparison_id,p_before_item_id))
 and (coalesce(p_search,'')='' or strpos(lower(c.comparison_no),lower(btrim(p_search)))>0)
 and (coalesce(p_stage,'')='' or r.stage=p_stage)

 order by r.comparison_id desc,r.item_id desc limit p_limit+1
 ),displayed as materialized(select * from bounded order by comparison_id desc,item_id desc limit p_limit)
 select jsonb_build_object('rows',coalesce((select jsonb_agg(row_data order by comparison_id desc,item_id desc) from displayed),'[]'::jsonb),
 'next_cursor',case when (select count(*) from bounded)>p_limit then (select jsonb_build_object('comparison_id',comparison_id::text,'item_id',item_id::text) from displayed order by comparison_id,item_id limit 1) end) into result;
 return result;
end $fn$;
revoke all on function public.budget_v2_pricing_active_takeovers_page(integer,bigint,bigint,text,text,boolean) from public,anon,authenticated;
grant execute on function public.budget_v2_pricing_active_takeovers_page(integer,bigint,bigint,text,text,boolean) to authenticated;

create function public.budget_v2_pricing_creator_cover_queue_page(p_limit integer default 50,p_before_comparison_id bigint default null,p_before_item_id bigint default null,p_search text default '',p_stage text default '',p_active boolean default null)
returns jsonb language plpgsql stable security definer set search_path='' as $fn$
declare result jsonb;
begin
 perform budget_v2.require_operations_identity();
 if auth.uid() is null then raise exception 'Sign-in required' using errcode='42501';end if;
 if p_limit is null or p_limit not between 1 and 50 or (p_before_comparison_id is null)<>(p_before_item_id is null) or coalesce(p_before_comparison_id,1)<=0 or coalesce(p_before_item_id,1)<=0 or length(coalesce(p_search,''))>150 or length(coalesce(p_stage,''))>30 then raise exception 'Invalid queue filter' using errcode='22023';end if;
 with bounded as materialized (
 select c.id comparison_id,c.id item_id,jsonb_build_object('kind','creator_revision','comparison_id',c.id,'comparison',c.comparison_no,'stage','creator','updated_at',c.updated_at,'cover_id',k.id,'mine',k.actor_id=auth.uid(),'assignee',coalesce(nullif(m.display_name,''),m.username,'Original creator')) row_data
 from central_read.pricing_comparisons() c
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
 and (p_before_comparison_id is null or (c.id,c.id)<(p_before_comparison_id,p_before_item_id))
 and (coalesce(p_search,'')='' or strpos(lower(c.comparison_no),lower(btrim(p_search)))>0)
 and (coalesce(p_stage,'')='' or 'creator'::text=p_stage)
 and (p_active is null or (k.id is not null)=p_active)
 order by c.id desc,c.id desc limit p_limit+1
 ),displayed as materialized(select * from bounded order by comparison_id desc,item_id desc limit p_limit)
 select jsonb_build_object('rows',coalesce((select jsonb_agg(row_data order by comparison_id desc,item_id desc) from displayed),'[]'::jsonb),
 'next_cursor',case when (select count(*) from bounded)>p_limit then (select jsonb_build_object('comparison_id',comparison_id::text,'item_id',item_id::text) from displayed order by comparison_id,item_id limit 1) end) into result;
 return result;
end $fn$;
revoke all on function public.budget_v2_pricing_creator_cover_queue_page(integer,bigint,bigint,text,text,boolean) from public,anon,authenticated;
grant execute on function public.budget_v2_pricing_creator_cover_queue_page(integer,bigint,bigint,text,text,boolean) to authenticated;

create function public.budget_v2_pricing_preliminary_cover_queue_page(p_limit integer default 50,p_before_comparison_id bigint default null,p_before_item_id bigint default null,p_search text default '',p_stage text default '',p_active boolean default null)
returns jsonb language plpgsql stable security definer set search_path='' as $fn$
declare result jsonb;
begin
 perform budget_v2.require_operations_identity();
 if auth.uid() is null then raise exception 'Sign-in required' using errcode='42501';end if;
 if p_limit is null or p_limit not between 1 and 50 or (p_before_comparison_id is null)<>(p_before_item_id is null) or coalesce(p_before_comparison_id,1)<=0 or coalesce(p_before_item_id,1)<=0 or length(coalesce(p_search,''))>150 or length(coalesce(p_stage,''))>30 then raise exception 'Invalid queue filter' using errcode='22023';end if;
 with bounded as materialized (
 select c.id comparison_id,c.id item_id,jsonb_build_object('kind','preliminary','comparison_id',c.id,'comparison',c.comparison_no,'stage',r.recipient_role,'version',r.version,'state',r.state,'taken',k.actor_id is not null,'mine',r.recipient=auth.uid(),'assignee',coalesce(nullif(m.display_name,''),m.username,'Assigned reviewer')) row_data
 from budget_v2.pricing_preliminary_reviews r join central_read.pricing_comparisons() c on c.id=r.comparison_id
  left join budget_v2.pricing_preliminary_review_takeovers k on k.comparison_id=c.id
   and k.review_version=r.version and k.operation='takeover' and k.actor_id=r.recipient
  left join budget_v2.members m on m.user_id=coalesce(k.previous_assignee,r.recipient)
  where c.is_preliminary and c.target_order_id is null and c.status='draft'
   and r.state in ('in_review','awaiting_link') and r.recipient is not null
   and not workspace_auth_private.first_login_blocks_session()
   and (
    (k.actor_id is null and auth.uid()<>r.recipient and auth.uid()<>c.created_by
     and budget_v2.pricing_takeover_scope(auth.uid(),c.department_id))
    or (k.actor_id is not null and exists(
     select 1 from budget_v2.members b where b.user_id=auth.uid() and b.active and b.removed_at is null
      and (b.system_admin or k.actor_id=b.user_id)
    ))
   )
 and (p_before_comparison_id is null or (c.id,c.id)<(p_before_comparison_id,p_before_item_id))
 and (coalesce(p_search,'')='' or strpos(lower(c.comparison_no),lower(btrim(p_search)))>0)
 and (coalesce(p_stage,'')='' or r.recipient_role=p_stage)
 and (p_active is null or (k.actor_id is not null)=p_active)
 order by c.id desc,c.id desc limit p_limit+1
 ),displayed as materialized(select * from bounded order by comparison_id desc,item_id desc limit p_limit)
 select jsonb_build_object('rows',coalesce((select jsonb_agg(row_data order by comparison_id desc,item_id desc) from displayed),'[]'::jsonb),
 'next_cursor',case when (select count(*) from bounded)>p_limit then (select jsonb_build_object('comparison_id',comparison_id::text,'item_id',item_id::text) from displayed order by comparison_id,item_id limit 1) end) into result;
 return result;
end $fn$;
revoke all on function public.budget_v2_pricing_preliminary_cover_queue_page(integer,bigint,bigint,text,text,boolean) from public,anon,authenticated;
grant execute on function public.budget_v2_pricing_preliminary_cover_queue_page(integer,bigint,bigint,text,text,boolean) to authenticated;

create function public.budget_v2_pricing_po_nonexecution_queue_page(p_limit integer default 50,p_before_comparison_id bigint default null,p_before_item_id bigint default null,p_search text default '',p_stage text default '',p_active boolean default null)
returns jsonb language plpgsql stable security definer set search_path='' as $fn$
declare result jsonb;
begin
 perform budget_v2.require_operations_identity();
 if auth.uid() is null then raise exception 'Sign-in required' using errcode='42501';end if;
 if p_limit is null or p_limit not between 1 and 50 or (p_before_comparison_id is null)<>(p_before_item_id is null) or coalesce(p_before_comparison_id,1)<=0 or coalesce(p_before_item_id,1)<=0 or length(coalesce(p_search,''))>150 or length(coalesce(p_stage,''))>30 then raise exception 'Invalid queue filter' using errcode='22023';end if;
 with bounded as materialized (
 select r.comparison_id comparison_id,r.item_id item_id,jsonb_build_object('item_id',r.item_id,'comparison',c.comparison_no,'status','not_executed','reason',e.comment,'date',e.recorded_at) row_data
 from budget_v2.pricing_line_routes r join budget_v2.pricing_comparisons c on c.id=r.comparison_id
 join lateral (select x.id,x.action,x.comment,x.recorded_at,x.event_data
  from budget_v2.pricing_line_route_events x where x.item_id=r.item_id and x.action in('not_executed','resume_issue')
  order by x.id desc limit 1) e on e.action='not_executed'
 where r.stage='issue' and e.event_data->>'purchasing_recipient_id'=auth.uid()::text
 and public.budget_v2_my_pricing_assignments() @> '[{"portal":"pricing","role_code":"reviewer","permission_code":"review"}]'::jsonb
 and workspace_org_private.pricing_po_exception_owner(r.item_id)=auth.uid()
 and (p_before_comparison_id is null or (r.comparison_id,r.item_id)<(p_before_comparison_id,p_before_item_id))
 and (coalesce(p_search,'')='' or strpos(lower(c.comparison_no),lower(btrim(p_search)))>0)
 and (coalesce(p_stage,'')='' or 'purchasing'::text=p_stage)

 order by r.comparison_id desc,r.item_id desc limit p_limit+1
 ),displayed as materialized(select * from bounded order by comparison_id desc,item_id desc limit p_limit)
 select jsonb_build_object('rows',coalesce((select jsonb_agg(row_data order by comparison_id desc,item_id desc) from displayed),'[]'::jsonb),
 'next_cursor',case when (select count(*) from bounded)>p_limit then (select jsonb_build_object('comparison_id',comparison_id::text,'item_id',item_id::text) from displayed order by comparison_id,item_id limit 1) end) into result;
 return result;
end $fn$;
revoke all on function public.budget_v2_pricing_po_nonexecution_queue_page(integer,bigint,bigint,text,text,boolean) from public,anon,authenticated;
grant execute on function public.budget_v2_pricing_po_nonexecution_queue_page(integer,bigint,bigint,text,text,boolean) to authenticated;
-- One small stage-discovery call includes only stage names. It never loads queues.
create function public.budget_v2_pricing_workflow_access_stages()
returns jsonb language plpgsql stable security definer set search_path='' as $fn$
declare actor uuid:=auth.uid(); base jsonb; scoped boolean;
begin
 perform budget_v2.require_operations_identity();
 if actor is null then raise exception 'Sign-in required' using errcode='42501';end if;
 base:=public.budget_v2_pricing_line_inbox_stages();
 scoped:=workspace_org_private.pricing_uses_scoped_roles();
 return (select coalesce(jsonb_agg(s.stage order by s.pos),'[]'::jsonb)
 from (values ('creator',1),('project',2),('purchasing',3),('finance',4),('issue',5),('completed',6)) s(stage,pos)
 where base ? s.stage or
 exists(select 1 from budget_v2.pricing_line_routes r join central_read.pricing_comparisons() c on c.id=r.comparison_id
 join central_read.pricing_items() i on i.id=r.item_id
 join budget_v2.pricing_line_takeovers k on k.item_id=r.item_id and k.route_version=r.position_version and k.stage=r.stage and k.operation='takeover' and k.actor_id=r.recipient_id
 where r.recipient_id=actor and r.stage=s.stage and c.status='line_workflow' and not workspace_auth_private.first_login_blocks_session()
 and exists(select 1 from budget_v2.members m where m.user_id=actor and m.active and m.removed_at is null))
 or exists(select 1 from budget_v2.pricing_preliminary_reviews p join budget_v2.pricing_comparisons c on c.id=p.comparison_id
 where c.is_preliminary and p.recipient_role=s.stage and (case when scoped then workspace_org_private.pricing_preliminary_assigned_reviewer(c.id,p.recipient,p.recipient_role,p.state)
 else central_read.pricing_ok(c.id,false) and p.recipient=actor and p.state in ('in_review','awaiting_link') and
 (budget_v2.pricing_preliminary_cover_assignee(c,p,actor) is not null or budget_v2.pricing_preliminary_recipient(c,c.created_by,actor,p.recipient_role)) end))
 );
end $fn$;
revoke all on function public.budget_v2_pricing_workflow_access_stages() from public,anon,authenticated;
grant execute on function public.budget_v2_pricing_workflow_access_stages() to authenticated;
create function public.budget_v2_pricing_active_cover_for_comparison(p_comparison_id bigint,p_stage text)
returns boolean language plpgsql stable security definer set search_path='' as $fn$
begin
 perform budget_v2.require_operations_identity();
 if auth.uid() is null then raise exception 'Sign-in required' using errcode='42501';end if;
 return exists(select 1 from budget_v2.pricing_line_routes r join central_read.pricing_comparisons() c on c.id=r.comparison_id
 join central_read.pricing_items() i on i.id=r.item_id join budget_v2.pricing_line_takeovers k on k.item_id=r.item_id and k.route_version=r.position_version and k.stage=r.stage and k.operation='takeover' and k.actor_id=r.recipient_id
 where r.comparison_id=p_comparison_id and r.stage=p_stage and r.recipient_id=auth.uid()
 and c.status='line_workflow' and not workspace_auth_private.first_login_blocks_session()
 and exists(select 1 from budget_v2.members m where m.user_id=auth.uid() and m.active and m.removed_at is null));
end $fn$;
revoke all on function public.budget_v2_pricing_active_cover_for_comparison(bigint,text) from public,anon,authenticated;
grant execute on function public.budget_v2_pricing_active_cover_for_comparison(bigint,text) to authenticated;
commit;
