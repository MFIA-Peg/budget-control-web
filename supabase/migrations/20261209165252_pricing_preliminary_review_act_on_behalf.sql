-- The preliminary market-pricing role does not authorize a Vendor PO.
-- A takeover is exact to one preliminary comparison, recipient, state and version.
create table budget_v2.pricing_preliminary_review_takeovers (
 comparison_id bigint not null,
 review_version integer not null,
 review_role text not null check (review_role in ('project','purchasing')),
 review_state text not null check (review_state in ('in_review','awaiting_link')),
 previous_assignee uuid not null,
 actor_id uuid not null,
 operation text not null default 'takeover' check(operation in ('takeover','restore')),
 reason text not null check(length(reason) between 1 and 1000 and reason ~ '[^[:space:]]'),
 recorded_at timestamptz not null default clock_timestamp(),
 primary key(comparison_id,review_version)
);
alter table budget_v2.pricing_preliminary_review_takeovers enable row level security;
revoke all on budget_v2.pricing_preliminary_review_takeovers from public,anon,authenticated;

create function budget_v2.pricing_preliminary_cover_assignee(
 c budget_v2.pricing_comparisons,r budget_v2.pricing_preliminary_reviews,p_actor uuid
) returns uuid language sql stable set search_path='' as $scope$
 select k.previous_assignee from budget_v2.pricing_preliminary_review_takeovers k
 where k.comparison_id=c.id and k.review_version=r.version and k.operation='takeover'
   and k.review_role=r.recipient_role and k.review_state=r.state and k.actor_id=p_actor
   and r.recipient=p_actor and c.is_preliminary and c.target_order_id is null
   and c.created_by is distinct from p_actor and budget_v2.pricing_takeover_scope(p_actor,c.department_id);
$scope$;
revoke all on function budget_v2.pricing_preliminary_cover_assignee(budget_v2.pricing_comparisons,budget_v2.pricing_preliminary_reviews,uuid)
 from public,anon,authenticated;

create function public.budget_v2_pricing_preliminary_cover_queue()
returns jsonb language sql stable security definer set search_path='' as $queue$
 select coalesce(jsonb_agg(x.row_data order by x.comparison_id desc),'[]') from (
  select c.id comparison_id,jsonb_build_object(
   'kind','preliminary','comparison_id',c.id,'comparison',c.comparison_no,'stage',r.recipient_role,
   'version',r.version,'state',r.state,'taken',k.actor_id is not null,'mine',r.recipient=auth.uid(),
   'assignee',coalesce(nullif(m.display_name,''),m.username,'Assigned reviewer')
  ) row_data
  from budget_v2.pricing_preliminary_reviews r join budget_v2.pricing_comparisons c on c.id=r.comparison_id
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
  order by c.id desc limit 500
 ) x;
$queue$;
revoke all on function public.budget_v2_pricing_preliminary_cover_queue() from public,anon;
grant execute on function public.budget_v2_pricing_preliminary_cover_queue() to authenticated;

create function public.budget_v2_pricing_cover_preliminary(p_comparison_id bigint,p_version integer,p_reason text,p_restore boolean default false)
returns jsonb language plpgsql security definer set search_path='' as $takeover$
declare
 actor uuid:=auth.uid(); c budget_v2.pricing_comparisons%rowtype;
 r budget_v2.pricing_preliminary_reviews%rowtype; k budget_v2.pricing_preliminary_review_takeovers%rowtype;
 reason text:=nullif(regexp_replace(p_reason,'^[[:space:]]+|[[:space:]]+$','','g'),''); target uuid;
begin
 if reason is null or length(reason)>1000 then raise exception 'Enter a reason, up to 1000 characters' using errcode='22023';end if;
 if actor is null or workspace_auth_private.first_login_blocks_session() then raise exception 'Preliminary assignment unavailable' using errcode='42501';end if;
 select * into c from budget_v2.pricing_comparisons x where x.id=p_comparison_id and x.is_preliminary
  and x.target_order_id is null and x.status='draft' for update;
 if not found then raise exception 'Preliminary assignment unavailable' using errcode='42501';end if;
 select * into r from budget_v2.pricing_preliminary_reviews x where x.comparison_id=c.id for update;
 if not found or r.state not in ('in_review','awaiting_link') or r.recipient is null then
  raise exception 'Preliminary assignment unavailable' using errcode='42501';end if;
 if r.version is distinct from p_version then raise exception 'This preliminary assignment changed. Refresh the queue' using errcode='40001';end if;
 select * into k from budget_v2.pricing_preliminary_review_takeovers x where x.comparison_id=c.id
  and x.review_version=r.version and x.operation='takeover' and x.actor_id=r.recipient;
 if p_restore is true then
  if k.comparison_id is null or not exists(
   select 1 from budget_v2.members m where m.user_id=actor and m.active and m.removed_at is null
    and (actor=r.recipient or m.system_admin)
  ) or not exists (select 1 from budget_v2.members m where m.user_id=k.previous_assignee and m.active and m.removed_at is null)
  then raise exception 'This preliminary assignment cannot be restored' using errcode='42501';end if;
  target:=k.previous_assignee;
 else
  if k.comparison_id is not null or r.recipient=actor or c.created_by=actor
   or not budget_v2.pricing_takeover_scope(actor,c.department_id)
  then raise exception 'This preliminary assignment cannot be taken over by your account' using errcode='42501';end if;
  target:=actor;
 end if;
 update budget_v2.pricing_preliminary_reviews set recipient=target,version=r.version+1 where comparison_id=c.id;
 insert into budget_v2.pricing_preliminary_review_takeovers
 (comparison_id,review_version,review_role,review_state,previous_assignee,actor_id,operation,reason)
 values(c.id,r.version+1,r.recipient_role,r.state,r.recipient,actor,case when p_restore is true then 'restore' else 'takeover' end,reason);
 return jsonb_build_object('version',r.version+1,'state',r.state);
end
$takeover$;
revoke all on function public.budget_v2_pricing_cover_preliminary(bigint,integer,text,boolean) from public,anon;
grant execute on function public.budget_v2_pricing_cover_preliminary(bigint,integer,text,boolean) to authenticated;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_preliminary_review(p_action text, p_comparison_id bigint DEFAULT NULL::bigint, p_recipient uuid DEFAULT NULL::uuid, p_role text DEFAULT NULL::text, p_note text DEFAULT NULL::text, p_order_id bigint DEFAULT NULL::bigint, p_version integer DEFAULT NULL::integer, p_budget_project_id bigint DEFAULT NULL::bigint, p_budget_revision integer DEFAULT NULL::integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
 actor uuid:=auth.uid(); c budget_v2.pricing_comparisons; r budget_v2.pricing_preliminary_reviews;
 o budget_v2.orders; owner_access boolean; reviewer_access boolean; decision_access boolean; target_access boolean; blind boolean;
 original_reviewer uuid; next_state text; new_number text; offers jsonb; requests jsonb; budgets jsonb; note text:=nullif(btrim(p_note),'');
begin
 if actor is null or workspace_auth_private.first_login_blocks_session()
  or not exists(select 1 from budget_v2.members m where m.user_id=actor and m.active and m.removed_at is null) then
  raise exception 'An active workflow account is required' using errcode='42501';
 end if;
 if p_action='queue' then
  return coalesce((select jsonb_agg(jsonb_build_object(
    'id',cmp.id,'number',cmp.comparison_no,'state',pr.state,'date',cmp.comparison_date,
    'can_manage',budget_v2.pricing_line_role(actor,'creator',cmp.project_id,cmp.department_id,cmp.created_by)
   ) order by pr.updated_at desc)
   from budget_v2.pricing_preliminary_reviews pr join budget_v2.pricing_comparisons cmp on cmp.id=pr.comparison_id
   where cmp.is_preliminary and (budget_v2.pricing_line_role(actor,'creator',cmp.project_id,cmp.department_id,cmp.created_by)
    or (pr.recipient=actor and pr.state in ('in_review','awaiting_link') and (budget_v2.pricing_preliminary_recipient(cmp,cmp.created_by,actor,pr.recipient_role)
      or budget_v2.pricing_preliminary_cover_assignee(cmp,pr,actor) is not null)))),'[]');
 end if;
 if p_action in ('options','detail') then
  select * into c from budget_v2.pricing_comparisons where id=p_comparison_id;
 else
  select * into c from budget_v2.pricing_comparisons where id=p_comparison_id for update;
 end if;
 if not found or not c.is_preliminary or c.status<>'draft' or c.target_order_id is not null then
  raise exception 'This preliminary comparison is unavailable' using errcode='42501';
 end if;
 select * into r from budget_v2.pricing_preliminary_reviews where comparison_id=c.id;
 original_reviewer:=budget_v2.pricing_preliminary_cover_assignee(c,r,actor);
 owner_access:=original_reviewer is null and budget_v2.pricing_line_role(actor,'creator',c.project_id,c.department_id,c.created_by);
 reviewer_access:=coalesce(r.recipient=actor and r.state in ('in_review','awaiting_link')
   and (original_reviewer is not null or budget_v2.pricing_preliminary_recipient(c,c.created_by,actor,r.recipient_role)),false);
 decision_access:=reviewer_access and r.state='in_review';
 target_access:=owner_access and budget_v2.can_access_pricing_department(c.department_id,'edit');
 if p_action='options' and owner_access then
  if r.state is not null and r.state not in ('returned') then raise exception 'Refresh the list. This comparison is already in review or closed.';end if;
  return jsonb_build_object('preliminary',true,'recipients',coalesce((
   select jsonb_agg(jsonb_build_object('id',m.user_id,'name',m.display_name,'role',s.role) order by s.role,m.display_name,m.user_id)
   from budget_v2.members m cross join (values ('project'),('purchasing')) s(role)
   where m.active and budget_v2.pricing_preliminary_recipient(c,actor,m.user_id,s.role)),'[]'));
 end if;
 if p_action='detail' and (owner_access or reviewer_access) and r.comparison_id is not null then
  blind:=not owner_access and r.recipient_role='project';
  with aliases as (
   select s.*,row_number() over(order by md5(s.id::text||':'||actor::text)) n
   from budget_v2.pricing_comparison_suppliers s where s.comparison_id=c.id
  )
  select coalesce(jsonb_agg(jsonb_build_object('line',i.line_no,
   'item',case when blind then budget_v2.pricing_blind_alternative(c.id,i.description) else i.description end,
   'qty',i.quantity,'unit',i.unit,'offers',coalesce((
    select jsonb_agg(jsonb_build_object(
     'supplier',case when blind then 'Supplier '||a.n else a.supplier_name_snapshot end,
     'price',po.net_unit_price_sar,
     'alternative',case when blind then budget_v2.pricing_blind_alternative(c.id,po.alternative_description) else po.alternative_description end,
     'note',case when not blind then po.price_note end) order by a.n,po.id)
    from aliases a join budget_v2.pricing_offers po on po.comparison_supplier_id=a.id where po.item_id=i.id),'[]')) order by i.line_no),'[]')
  into offers from budget_v2.pricing_items i where i.comparison_id=c.id;
  if (owner_access or reviewer_access) and r.state='awaiting_link' then
   select coalesce(jsonb_agg(jsonb_build_object('id',o1.id,'number',coalesce(o1.order_number,o1.code)) order by o1.order_number),'[]') into requests
   from budget_v2.orders o1 where o1.closed_at is null
    and (target_access or budget_v2.can_access_budget_order(o1.id,'view')) and (o1.primary_department_id=c.department_id or exists(
    select 1 from budget_v2.order_departments od where od.order_id=o1.id and od.department_id=c.department_id));
   select coalesce(jsonb_agg(jsonb_build_object('project_id',b.project_id,'revision',b.revision,'name',b.name) order by b.name,b.revision desc),'[]')
    into budgets from (
     select distinct x.project_id,x.revision,p.name from budget_v2.budget_changes x
     join budget_v2.projects p on p.id=x.project_id
     where x.department_id=c.department_id and budget_v2.can_access_budget_department(c.department_id,'view')
      and budget_v2.can_access_budget_project(x.project_id,'view')
    ) b;
  end if;
  return jsonb_build_object('number',c.comparison_no,'title',case when not blind then c.title end,
   'state',r.state,'version',r.version,'can_decide',decision_access,'can_manage',owner_access,
   'note',r.review_note,'items',offers,'requests',coalesce(requests,'[]'),'budgets',coalesce(budgets,'[]'),
   'can_reopen',r.state='archived' and target_access,
   'can_dispose',r.state='awaiting_link' and (owner_access or reviewer_access),
   'budget_reference',case when budget_v2.can_access_budget_project(r.budget_project_id,'view')
      then jsonb_build_object('project_id',r.budget_project_id,'revision',r.budget_revision,'name',(select name from budget_v2.projects where id=r.budget_project_id)) end);
 end if;
 if p_action='send' and owner_access and (r.state is null or r.state='returned')
   and budget_v2.pricing_preliminary_recipient(c,actor,p_recipient,p_role) then
  if not exists(select 1 from budget_v2.pricing_offers x where x.comparison_id=c.id) then
   raise exception 'Enter at least one supplier offer before sending for preliminary review';
  end if;
  insert into budget_v2.pricing_preliminary_reviews as cur(comparison_id,recipient,recipient_role,state)
  values(c.id,p_recipient,p_role,'in_review') on conflict(comparison_id) do update
  set recipient=excluded.recipient,recipient_role=excluded.recipient_role,state='in_review',review_note=null,
   version=cur.version+1,updated_at=now();
  next_state:='in_review';
 elsif p_action='withdraw' and owner_access and r.state='in_review' and r.version=p_version then
  next_state:='returned';
  update budget_v2.pricing_preliminary_reviews set state=next_state,review_note='Withdrawn by the creator',
   version=version+1,updated_at=now() where comparison_id=c.id;
 elsif p_action in ('approve','return') and decision_access and r.version=p_version then
  if p_action='return' and note is null then raise exception 'Enter a reason for returning this pricing';end if;
  next_state:=case when p_action='approve' then 'awaiting_link' else 'returned' end;
  update budget_v2.pricing_preliminary_reviews set state=next_state,review_note=note,version=version+1,updated_at=now() where comparison_id=c.id;
 elsif p_action='reopen' and owner_access and r.state='archived' and r.version=p_version
   and budget_v2.can_access_pricing_department(c.department_id,'edit') then
  next_state:='awaiting_link';
  update budget_v2.pricing_preliminary_reviews set state=next_state,version=version+1,updated_at=now() where comparison_id=c.id;
 elsif p_action in ('link','archive','budget') and (owner_access or reviewer_access) and r.state='awaiting_link' and r.version=p_version then
  next_state:=case p_action when 'link' then 'linked' when 'budget' then 'budget_reference' else 'archived' end;
  if p_action='budget' and not exists (
   select 1 from budget_v2.budget_changes x where x.project_id=p_budget_project_id and x.revision=p_budget_revision
    and x.department_id=c.department_id and budget_v2.can_access_budget_department(c.department_id,'view')
    and budget_v2.can_access_budget_project(x.project_id,'view')
  ) then raise exception 'Choose an available budget revision in the original department';end if;
  if p_action='link' then
   select * into o from budget_v2.orders where id=p_order_id and closed_at is null for share;
   if not found or not (target_access or budget_v2.can_access_budget_order(o.id,'view'))
    or not (coalesce(o.primary_department_id=c.department_id,false) or exists(
    select 1 from budget_v2.order_departments od where od.order_id=o.id and od.department_id=c.department_id)) then
    raise exception 'Select an open Client Purchase Request in the original department';
   end if;
  end if;
  update budget_v2.pricing_preliminary_reviews set state=next_state,version=version+1,updated_at=now(),
   budget_project_id=case when p_action='budget' then p_budget_project_id end,
   budget_revision=case when p_action='budget' then p_budget_revision end where comparison_id=c.id;
  if p_action='link' then
   select upper(left(d.name,3))||'-'||right(coalesce(nullif(o.order_number,''),o.code),6)||'-'||lpad(c.id::text,greatest(length(c.id::text),5),'0')
    into new_number from budget_v2.departments d where d.id=c.department_id;
   if exists(select 1 from budget_v2.pricing_comparisons cc where cc.comparison_no=new_number and cc.id<>c.id) then new_number:=c.comparison_no;end if;
   update budget_v2.pricing_comparisons set is_preliminary=false,target_order_id=o.id,project_id=o.project_id,
    customer_id=o.customer_id,comparison_no=coalesce(new_number,c.comparison_no),updated_at=now() where id=c.id;
   update budget_v2.pricing_items set category_code=coalesce(category_code,'MAT'),budget_date=coalesce(budget_date,c.comparison_date)
    where comparison_id=c.id;
  end if;
 else
  raise exception 'Action unavailable. Refresh the comparison and check the assigned role.' using errcode='42501';
 end if;
 -- This covers exactly the current step. The original reviewer gets the following
 -- step (for example, awaiting link after a backup review) with a new version.
 if original_reviewer is not null then
  update budget_v2.pricing_preliminary_reviews set recipient=original_reviewer
   where comparison_id=c.id and version=r.version+1;
 end if;
 insert into budget_v2.pricing_audit_log(actor,entity_type,entity_id,action,details)
 values(actor,'comparison',c.id,'preliminary_review_'||p_action,jsonb_strip_nulls(jsonb_build_object(
  'state',next_state,'note',note,'acted_on_behalf_of',original_reviewer,'covered_version',case when original_reviewer is not null then r.version end,'recipient',p_recipient,'role',p_role,'order_id',case when p_action='link' then o.id end,
  'budget_project_id',case when p_action='budget' then p_budget_project_id end,'budget_revision',case when p_action='budget' then p_budget_revision end)));
 return jsonb_build_object('state',next_state,'number',coalesce(new_number,c.comparison_no),'covered',original_reviewer is not null);
end
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_preliminary_report(p_comparison_id bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
 v_actor uuid:=auth.uid();
 v_comparison budget_v2.pricing_comparisons;
 v_review budget_v2.pricing_preliminary_reviews;
 v_manage boolean;
 v_blind boolean;
 v_state text;
 v_report jsonb;
 v_original_reviewer uuid;
 v_controls jsonb:='{}';
 v_history jsonb:='[]';
begin
 if v_actor is null or workspace_auth_private.first_login_blocks_session()
  or not exists(select 1 from budget_v2.members m where m.user_id=v_actor and m.active and m.removed_at is null) then
  raise exception 'An active workflow account is required' using errcode='42501';
 end if;
 if p_comparison_id is null then
  return coalesce((
   select jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
    'id',c.id,'number',c.comparison_no,'date',c.comparison_date,'updated_at',coalesce(p.updated_at,c.updated_at),
    'state',coalesce(p.state,'draft'),'review_stage',p.recipient_role,'assigned_to_me',coalesce(allowed.reviewer,false),
    'department',d.name,'title',case when not access.blind then c.title end
   )) order by coalesce(p.updated_at,c.updated_at) desc,c.id desc)
   from budget_v2.pricing_comparisons c
   left join budget_v2.pricing_preliminary_reviews p on p.comparison_id=c.id
   left join budget_v2.departments d on d.id=c.department_id
   cross join lateral (
    select (budget_v2.pricing_preliminary_cover_assignee(c,p,v_actor) is null
     and budget_v2.pricing_line_role(v_actor,'creator',c.project_id,c.department_id,c.created_by)) as manager,
     (p.recipient=v_actor and p.state in ('in_review','awaiting_link')
      and (budget_v2.pricing_preliminary_cover_assignee(c,p,v_actor) is not null
       or budget_v2.pricing_preliminary_recipient(c,c.created_by,v_actor,p.recipient_role))) as reviewer
   ) allowed
   cross join lateral (select not allowed.manager and p.recipient_role='project' as blind) access
   where (c.is_preliminary or p.state='linked') and (allowed.manager or (c.is_preliminary and allowed.reviewer))
  ),'[]'::jsonb);
 end if;
 select * into v_comparison from budget_v2.pricing_comparisons c where c.id=p_comparison_id;
 if not found then raise exception 'This preliminary comparison is unavailable' using errcode='42501';end if;
 select * into v_review from budget_v2.pricing_preliminary_reviews p where p.comparison_id=v_comparison.id;
 v_state:=coalesce(v_review.state,'draft');
 v_original_reviewer:=budget_v2.pricing_preliminary_cover_assignee(v_comparison,v_review,v_actor);
 v_manage:=v_original_reviewer is null and budget_v2.pricing_line_role(v_actor,'creator',v_comparison.project_id,v_comparison.department_id,v_comparison.created_by);
 if not ((v_comparison.is_preliminary or v_state='linked') and (v_manage or coalesce(
  v_comparison.is_preliminary and v_review.recipient=v_actor and v_state in ('in_review','awaiting_link')
    and (v_original_reviewer is not null or budget_v2.pricing_preliminary_recipient(v_comparison,v_comparison.created_by,v_actor,v_review.recipient_role)),false))) then
   raise exception 'This preliminary comparison is unavailable' using errcode='42501';
 end if;
 v_blind:=not v_manage and v_review.recipient_role='project';
 if v_comparison.is_preliminary and v_state<>'draft' then
  -- Existing decision controls, including version checks, remain authoritative.
  v_controls:=public.budget_v2_pricing_preliminary_review('detail',p_comparison_id) - 'items';
 end if;
 begin
  v_history:=public.budget_v2_pricing_comparison_history(p_comparison_id);
 exception when insufficient_privilege then v_history:=null;
 end;
 with supplier_aliases as (
  select s.*,row_number() over (order by case when v_blind then md5(s.id::text||':'||v_actor::text) end,s.sort_order,s.id) seq
  from budget_v2.pricing_comparison_suppliers s where s.comparison_id=v_comparison.id
 ), suppliers as (
  select s.*,case when v_blind then s.seq else s.id end as display_id,
   case when v_blind then 'Supplier '||s.seq else s.supplier_name_snapshot end as display_name
  from supplier_aliases s
 )
 select jsonb_build_object(
  'comparison_no',v_comparison.comparison_no,'comparison_date',v_comparison.comparison_date,
  'is_preliminary',v_comparison.is_preliminary,'title',case when not v_blind then v_comparison.title end,
  'notes',case when not v_blind then v_comparison.notes end,'status',v_state,
  'created_by_name',case when not v_blind then (select m.display_name from budget_v2.members m where m.user_id=v_comparison.created_by) end,
  'suppliers',coalesce((select jsonb_agg(jsonb_build_object(
   'id',s.display_id,'name',s.display_name,'payment_terms',case when not v_blind then s.payment_terms end) order by s.seq)
   from suppliers s),'[]'),
  'items',coalesce((select jsonb_agg(jsonb_build_object(
    'id',i.id,'line_no',i.line_no,'item_code',i.item_code,
    'description',case when v_blind then budget_v2.pricing_blind_alternative(v_comparison.id,i.description) else i.description end,
    'quantity',i.quantity,'unit',i.unit,'offers',coalesce((
     select jsonb_agg(jsonb_build_object(
      'supplier_id',s.display_id,'supplier_name',s.display_name,'alternative_key',o.alternative_key,
      'alternative_description',case when v_blind then budget_v2.pricing_blind_alternative(v_comparison.id,o.alternative_description) else o.alternative_description end,
      'price_note',case when not v_blind then o.price_note end,
      'gross_unit_price_sar',case when not v_blind then o.gross_unit_price_sar end,
      'discount_percent',case when not v_blind then o.discount_percent end,
      'net_unit_price_sar',o.net_unit_price_sar,'line_total_sar',round(o.net_unit_price_sar*i.quantity,2)
     ) order by s.seq,o.id)
     from budget_v2.pricing_offers o join suppliers s on s.id=o.comparison_supplier_id where o.item_id=i.id
    ),'[]')) order by i.line_no)
    from budget_v2.pricing_items i where i.comparison_id=v_comparison.id),'[]')
 ) into v_report;
 return v_controls||jsonb_build_object('number',v_comparison.comparison_no,'title',v_report->>'title',
  'state',v_state,'blind',v_blind,'report',v_report,'history',v_history,
  'covering_for',case when v_original_reviewer is not null then coalesce(
   (select coalesce(m.display_name,m.username) from budget_v2.members m where m.user_id=v_original_reviewer),'Assigned reviewer') end);
end
$function$;

notify pgrst,'reload schema';
