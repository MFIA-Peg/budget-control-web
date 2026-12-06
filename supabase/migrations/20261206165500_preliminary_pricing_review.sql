-- Preliminary review is deliberately separate from purchase authorization.
create table budget_v2.pricing_preliminary_reviews (
 comparison_id bigint primary key references budget_v2.pricing_comparisons(id) on delete cascade,
 recipient uuid references auth.users(id) on delete set null,
 recipient_role text not null check(recipient_role in ('project','purchasing')),
 state text not null check(state in ('in_review','returned','awaiting_link','archived','linked','budget_reference')),
 review_note text,
 budget_project_id bigint,
 budget_revision integer,
 version integer not null default 1,
 updated_at timestamptz not null default now()
);
alter table budget_v2.pricing_preliminary_reviews enable row level security;
revoke all on budget_v2.pricing_preliminary_reviews from public, anon, authenticated;

create function budget_v2.pricing_preliminary_recipient(
 c budget_v2.pricing_comparisons, actor uuid, candidate uuid, stage text
) returns boolean language sql stable set search_path='' as $$
 select candidate is distinct from actor and candidate is distinct from c.created_by
 and case stage when 'project' then budget_v2.pricing_project_manager_eligible(candidate)
 when 'purchasing' then exists(
   select 1 from budget_v2.eligible_pricing_reviewers(c.department_id,c.created_by) x where x.reviewer_id=candidate
 ) and not exists(select 1 from budget_v2.members m where m.user_id=candidate and m.finance_admin)
 else false end
$$;
revoke all on function budget_v2.pricing_preliminary_recipient(budget_v2.pricing_comparisons,uuid,uuid,text) from public,anon,authenticated;

create function budget_v2.pricing_preliminary_lock()
 returns trigger language plpgsql security definer set search_path='' as $$
 declare cid bigint;
 begin
  if tg_table_name='pricing_comparisons' then
   if not old.is_preliminary then if tg_op='DELETE' then return old; else return new; end if; end if;
   cid:=old.id;
  else
   cid:=old.comparison_id;
   perform 1 from budget_v2.pricing_comparisons where id=cid and is_preliminary for update;
   if not found then return new; end if;
  end if;
  if exists(select 1 from budget_v2.pricing_preliminary_reviews r where r.comparison_id=cid
            and r.state in ('in_review','awaiting_link','archived','budget_reference')) then
   raise exception 'This preliminary comparison is locked for review, linking or archive.';
  end if;
  if tg_op='DELETE' then return old; end if;
  return new;
 end
$$;
revoke all on function budget_v2.pricing_preliminary_lock() from public,anon,authenticated;
create trigger pricing_preliminary_lock before update or delete on budget_v2.pricing_comparisons
 for each row execute function budget_v2.pricing_preliminary_lock();
create trigger pricing_preliminary_terms_lock before update on budget_v2.pricing_comparison_suppliers
 for each row execute function budget_v2.pricing_preliminary_lock();

create function public.budget_v2_pricing_preliminary_review(
 p_action text, p_comparison_id bigint default null, p_recipient uuid default null,
 p_role text default null, p_note text default null, p_order_id bigint default null, p_version integer default null,
 p_budget_project_id bigint default null, p_budget_revision integer default null
) returns jsonb language plpgsql security definer set search_path='' as $$
declare
 actor uuid:=auth.uid(); c budget_v2.pricing_comparisons; r budget_v2.pricing_preliminary_reviews;
 o budget_v2.orders; owner_access boolean; reviewer_access boolean; decision_access boolean; target_access boolean; blind boolean;
 next_state text; new_number text; offers jsonb; requests jsonb; budgets jsonb; note text:=nullif(btrim(p_note),'');
begin
 if not exists(select 1 from budget_v2.members m where m.user_id=actor and m.active) then
  raise exception 'An active workflow account is required' using errcode='42501';
 end if;
 if p_action='queue' then
  return coalesce((select jsonb_agg(jsonb_build_object(
    'id',c.id,'number',c.comparison_no,'state',r.state,'date',c.comparison_date,
    'can_manage',budget_v2.pricing_line_role(actor,'creator',c.project_id,c.department_id,c.created_by)
   ) order by r.updated_at desc)
   from budget_v2.pricing_preliminary_reviews r join budget_v2.pricing_comparisons c on c.id=r.comparison_id
   where c.is_preliminary and (budget_v2.pricing_line_role(actor,'creator',c.project_id,c.department_id,c.created_by)
    or (r.recipient=actor and r.state in ('in_review','awaiting_link') and budget_v2.pricing_preliminary_recipient(c,c.created_by,actor,r.recipient_role)))),'[]');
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
 owner_access:=budget_v2.pricing_line_role(actor,'creator',c.project_id,c.department_id,c.created_by);
 reviewer_access:=coalesce(r.recipient=actor and r.state in ('in_review','awaiting_link')
   and budget_v2.pricing_preliminary_recipient(c,c.created_by,actor,r.recipient_role),false);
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
 insert into budget_v2.pricing_audit_log(actor,entity_type,entity_id,action,details)
 values(actor,'comparison',c.id,'preliminary_review_'||p_action,jsonb_strip_nulls(jsonb_build_object(
  'state',next_state,'note',note,'recipient',p_recipient,'role',p_role,'order_id',case when p_action='link' then o.id end,
  'budget_project_id',case when p_action='budget' then p_budget_project_id end,'budget_revision',case when p_action='budget' then p_budget_revision end)));
 return jsonb_build_object('state',next_state,'number',coalesce(new_number,c.comparison_no));
end
$$;
revoke all on function public.budget_v2_pricing_preliminary_review(text,bigint,uuid,text,text,bigint,integer,bigint,integer) from public,anon;
grant execute on function public.budget_v2_pricing_preliminary_review(text,bigint,uuid,text,text,bigint,integer,bigint,integer) to authenticated;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_workspace_list(p_scope text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare visible jsonb; result jsonb;
begin
 if p_scope is null or p_scope not in ('active','mine','submitted','archive') then
  raise exception 'Choose Active, Mine, Submitted or Archive';
 end if;
 if not exists(select 1 from budget_v2.members m join budget_v2.pricing_members p using(user_id)
   where m.user_id=auth.uid() and m.active and p.active and p.can_read) then
  raise exception 'Supplier Pricing read permission required' using errcode='42501';
 end if;
 visible:=case when p_scope='submitted' then public.budget_v2_pricing_my_submissions() else public.budget_v2_pricing_my_comparisons() end;
 select coalesce(jsonb_agg(x.value||jsonb_build_object('created_by_current_user',c.created_by=auth.uid(),'is_preliminary',c.is_preliminary,'preliminary_review_state',pre.state)||case when p_scope='archive' then jsonb_build_object('archived_at',coalesce(closure.closed_at,c.approved_at,c.final_decided_at,c.updated_at),'po_issued',rd.issued_at is not null,'closure_note',closure.note) else '{}'::jsonb end order by
   case when p_scope='archive' then coalesce(closure.closed_at,c.approved_at,c.final_decided_at,c.updated_at) end desc nulls last,
   x.ordinality),'[]'::jsonb)
 into result
 from jsonb_array_elements(visible) with ordinality x(value,ordinality)
 join budget_v2.pricing_comparisons c on c.id=(x.value->>'id')::bigint
 left join budget_v2.pricing_preliminary_reviews pre on c.id=pre.comparison_id and c.is_preliminary
 left join budget_v2.pricing_review_rounds rd on (rd.comparison_id,rd.submitted_at)=(c.id,c.submitted_at)
 left join lateral (
   select a.details->>'reason' as note,a.created_at as closed_at from budget_v2.pricing_audit_log a
   where p_scope='archive' and a.entity_type='comparison' and a.entity_id=c.id and a.action='pricing_creator_closed_rejected'
   order by a.id desc limit 1
 ) closure on true
 where coalesce(pre.state,'') not in ('archived','budget_reference')
   and (p_scope<>'mine' or c.created_by=auth.uid())
   and (p_scope='archive')=(c.status in ('approved','rejected'));
 return result;
end
$function$;

create or replace function public.budget_v2_pricing_open_comparison_status()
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
  select c.id,c.comparison_no,c.status,c.updated_at,c.is_preliminary,pre.state as pre_state,
   rd.finance_outcome,rd.issued_at,rd.reviewer_id,
   greatest(c.updated_at,rd.final_at,pre.updated_at) as changed_at
  from actor a
  join budget_v2.pricing_comparisons c on c.status in ('draft','returned','submitted','pending_approval','line_workflow','approved')
  left join budget_v2.pricing_preliminary_reviews pre on c.id=pre.comparison_id and c.is_preliminary
  left join budget_v2.pricing_review_rounds rd on (rd.comparison_id,rd.submitted_at)=(c.id,c.submitted_at)
  where coalesce(pre.state,'') not in ('archived','budget_reference')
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
  select v.comparison_no, greatest(v.changed_at,stage.last_route_at) as updated_at,
   case when v.status='line_workflow' then stage.counts else
    jsonb_build_object(case v.status
     when 'draft' then case when not v.is_preliminary then 'draft'
      when v.pre_state='in_review' then 'preliminary_review'
      when v.pre_state='awaiting_link' then 'preliminary_link'
      when v.pre_state='returned' then 'creator' else 'preliminary' end
     when 'returned' then 'creator' when 'submitted' then 'purchasing'
     when 'pending_approval' then 'finance' when 'approved' then 'issue' end,coalesce(stage.item_count,case when v.is_preliminary then (select count(*) from budget_v2.pricing_items where comparison_id=v.id) end,0))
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

notify pgrst,'reload schema';
