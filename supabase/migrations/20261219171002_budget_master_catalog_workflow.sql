-- Review only; no existing grants or canonical data are changed by installing this DDL.
create table project_budget_live.master_requests(
 id uuid primary key, company_id uuid not null, department_id bigint not null,
 kind text not null check(kind in ('project','cpr')), payload jsonb not null,
 created_by uuid not null, department_reviewer uuid, finance_reviewer uuid,
 state text not null default 'department' check(state in ('department','finance','approved','returned')),
 return_reason text, version integer not null default 1, target_id bigint, expected_snapshot jsonb, pras_linked boolean, canonical_id bigint, created_at timestamptz not null default clock_timestamp(),
 check((state='approved')=(canonical_id is not null))
);
alter table project_budget_live.master_requests enable row level security;
revoke all on project_budget_live.master_requests from public,anon,authenticated;
create function project_budget_live.master_scope(co uuid, dept bigint) returns boolean
language sql stable set search_path='' as $$
 select (select count(*) from workspace_org_private.company_departments l where l.shared_department_id=dept)=1
 and exists(select from workspace_org_private.company_departments l where l.shared_department_id=dept and l.company_id=co)
$$;
revoke all on function project_budget_live.master_scope(uuid,bigint) from public;

create function project_budget_live.master_payload(co uuid,dept bigint,k text,p jsonb) returns jsonb
language plpgsql stable set search_path='' as $$
declare result jsonb; cid bigint; pid bigint; start_on date; end_on date; amt numeric;
begin
 if not project_budget_live.master_scope(co,dept) then raise exception 'Unsettled company and department mapping' using errcode='42501'; end if;
 if jsonb_typeof(p) is distinct from 'object' or octet_length(p::text)>5000 then raise exception 'Invalid request' using errcode='22023'; end if;
 start_on:=nullif(p->>'start_date','')::date;end_on:=nullif(p->>'end_date','')::date;
 if start_on>end_on then raise exception 'End must not precede start' using errcode='22023';end if;
 if k='project' then
  cid:=nullif(p->>'customer_id','')::bigint;
  if length(btrim(coalesce(p->>'name',''))) not between 1 and 180 then raise exception 'Enter a project name' using errcode='22023';end if;
  if not exists(select from budget_v2.department_customers dc join budget_v2.customers c on c.id=dc.customer_id where dc.department_id=dept and dc.customer_id=cid) then raise exception 'An administrator must authorize the customer for this department' using errcode='42501';end if;
  result:=jsonb_build_object('name',btrim(p->>'name'),'customer_id',cid);
 elsif k='cpr' then
  pid:=nullif(p->>'project_id','')::bigint;
  select customer_id into cid from budget_v2.projects where id=pid and department_id=dept;
  if cid is null or not exists(select from budget_v2.department_customers dc where dc.department_id=dept and dc.customer_id=cid) then raise exception 'Choose a canonical project and authorized customer in this department' using errcode='42501';end if;
  if length(btrim(coalesce(p->>'code',''))) not between 1 and 120 or length(btrim(coalesce(p->>'order_number',''))) not between 1 and 120 or coalesce(p->>'billing_type','') not in ('milestones','monthly_rental') then raise exception 'Invalid purchase request details' using errcode='22023';end if;
  amt:=nullif(p->>'contract_value','')::numeric;
  if amt is not null and not (amt>=0 and amt<1000000000000) then raise exception 'Invalid value' using errcode='22023';end if;
  result:=jsonb_build_object('project_id',pid,'customer_id',cid,'code',btrim(p->>'code'),'order_number',btrim(p->>'order_number'),'billing_type',p->>'billing_type','contract_value',amt);
 else raise exception 'Unknown request type' using errcode='22023';end if;
 return result||jsonb_build_object('start_date',start_on,'end_date',end_on);
end;
$$;
revoke all on function project_budget_live.master_payload(uuid,bigint,text,jsonb) from public;

create function project_budget_live.master_revision_snapshot(k text,target bigint,dept bigint) returns jsonb
language sql stable set search_path='' as $$
 select case k when 'project' then (select to_jsonb(p) from budget_v2.projects p where p.id=target and p.department_id=dept)
 when 'cpr' then (select to_jsonb(o) from budget_v2.orders o join budget_v2.projects p on p.id=o.project_id
   where o.id=target and o.primary_department_id=dept and p.department_id=dept and p.customer_id=o.customer_id) end
$$;
revoke all on function project_budget_live.master_revision_snapshot(text,bigint,bigint) from public;
create function project_budget_live.master_revision_payload(k text,p jsonb) returns jsonb language plpgsql immutable set search_path='' as $$
declare a date;b date;
begin
 if jsonb_typeof(p) is distinct from 'object' or octet_length(p::text)>1000 or exists(select from jsonb_object_keys(p) q where q not in ('start_date','end_date') and (k<>'project' or q<>'name'))
 or not (p ?& array['start_date','end_date']) then raise exception 'Only project name and permitted dates may be revised' using errcode='22023';end if;
 a:=nullif(p->>'start_date','')::date;b:=nullif(p->>'end_date','')::date;
 if a>b then raise exception 'End must not precede start' using errcode='22023';end if;
 if k='project' and length(btrim(coalesce(p->>'name',''))) not between 1 and 180 then raise exception 'Project name required' using errcode='22023';end if;
 return jsonb_build_object('start_date',a,'end_date',b)||case when k='project' then jsonb_build_object('name',btrim(p->>'name')) else '{}'::jsonb end;
end;
$$;
revoke all on function project_budget_live.master_revision_payload(text,jsonb) from public;
create function public.project_budget_master_revise(p_id uuid,p_kind text,p_target bigint,p_data jsonb) returns jsonb
language plpgsql security definer set search_path='' as $$
declare co uuid;dept bigint;doc jsonb;snapshot jsonb;r project_budget_live.master_requests;
begin
 perform budget_v2.require_operations_identity();perform project_budget_live.workflow_actor_session();
 select h.company_id,h.shared_department_id into co,dept from workspace_org_private.employee_home_org h where h.user_id=auth.uid();
 if not project_budget_live.master_scope(co,dept) or not project_budget_live.workflow_role_allowed(co,dept,'entry','edit') or not project_budget_live.workflow_role_allowed(co,dept,'entry','submit') then raise exception 'Assigned edit and submit permissions required' using errcode='42501';end if;
 doc:=project_budget_live.master_revision_payload(p_kind,p_data);
 snapshot:=project_budget_live.master_revision_snapshot(p_kind,p_target,dept);
 if snapshot is null then raise exception 'Scoped canonical record not found' using errcode='42501';end if;
 if not exists(select from budget_v2.department_customers c where c.department_id=dept and c.customer_id=(snapshot->>'customer_id')::bigint) then raise exception 'Customer is not assigned to this department' using errcode='42501';end if;
 insert into project_budget_live.master_requests(id,company_id,department_id,kind,payload,created_by,target_id,expected_snapshot)
  values(p_id,co,dept,p_kind,doc,auth.uid(),p_target,snapshot) on conflict(id) do nothing;
 select * into r from project_budget_live.master_requests where id=p_id;
 if (r.created_by,r.company_id,r.department_id,r.kind,r.payload,r.target_id) is distinct from (auth.uid(),co,dept,p_kind,doc,p_target) then raise exception 'Request ID already used' using errcode='23505';end if;
 return to_jsonb(r)-'expected_snapshot';
end;
$$;
revoke all on function public.project_budget_master_revise(uuid,text,bigint,jsonb) from public,anon;
grant execute on function public.project_budget_master_revise(uuid,text,bigint,jsonb) to authenticated;
create function public.project_budget_master_submit(p_id uuid,p_kind text,p_data jsonb) returns jsonb
language plpgsql security definer set search_path='' as $$
declare co uuid; dept bigint; doc jsonb; r project_budget_live.master_requests;
begin
 perform budget_v2.require_operations_identity();perform project_budget_live.workflow_actor_session();
 select h.company_id,h.shared_department_id into co,dept from workspace_org_private.employee_home_org h where h.user_id=auth.uid();
 if not project_budget_live.workflow_role_allowed(co,dept,'entry','add') or not project_budget_live.workflow_role_allowed(co,dept,'entry','submit') then raise exception 'Assigned initiator add and submit permissions required' using errcode='42501';end if;
 doc:=project_budget_live.master_payload(co,dept,p_kind,p_data);
 insert into project_budget_live.master_requests(id,company_id,department_id,kind,payload,created_by) values(p_id,co,dept,p_kind,doc,auth.uid()) on conflict(id) do nothing;
 select * into r from project_budget_live.master_requests where id=p_id;
 if (r.created_by,r.company_id,r.department_id,r.kind,r.payload,r.target_id) is distinct from (auth.uid(),co,dept,p_kind,doc,null::bigint) then raise exception 'Request ID already used' using errcode='23505';end if;
 return to_jsonb(r)-'expected_snapshot';
end;
$$;
create function public.project_budget_master_resubmit(p_id uuid,p_version integer,p_data jsonb) returns jsonb
language plpgsql security definer set search_path='' as $$
declare r project_budget_live.master_requests;doc jsonb;
begin
 perform budget_v2.require_operations_identity();perform project_budget_live.workflow_actor_session();
 select * into r from project_budget_live.master_requests where id=p_id for update;
 if not found or r.state<>'returned' or r.created_by<>auth.uid()
 or not exists(select from workspace_org_private.employee_home_org where user_id=auth.uid() and company_id=r.company_id and shared_department_id=r.department_id)
 or not project_budget_live.master_scope(r.company_id,r.department_id)
 or not project_budget_live.workflow_role_allowed(r.company_id,r.department_id,'entry',case when r.target_id is null then 'add' else 'edit' end)
 or not project_budget_live.workflow_role_allowed(r.company_id,r.department_id,'entry','submit') then raise exception 'Returned request unavailable' using errcode='42501';end if;
 if p_version is distinct from r.version then raise exception 'Stale request version' using errcode='40001';end if;
 if r.target_id is null then doc:=project_budget_live.master_payload(r.company_id,r.department_id,r.kind,p_data);
 else
  if project_budget_live.master_revision_snapshot(r.kind,r.target_id,r.department_id) is distinct from r.expected_snapshot then raise exception 'Canonical record changed; submit a new revision' using errcode='40001';end if;
  doc:=project_budget_live.master_revision_payload(r.kind,p_data);
 end if;
 update project_budget_live.master_requests set payload=doc, state='department',return_reason=null,department_reviewer=null,finance_reviewer=null,version=version+1 where id=p_id returning * into r;
 return to_jsonb(r)-'expected_snapshot';
end;
$$;
revoke all on function public.project_budget_master_resubmit(uuid,integer,jsonb) from public,anon;
grant execute on function public.project_budget_master_resubmit(uuid,integer,jsonb) to authenticated;

create function public.project_budget_master_action(p_id uuid,p_version integer,p_action text,p_reason text default null) returns jsonb
language plpgsql security definer set search_path='' as $$
declare r project_budget_live.master_requests; doc jsonb; new_id bigint; fin bigint; actor uuid:=auth.uid(); allowed boolean;
begin
 perform budget_v2.require_operations_identity();perform project_budget_live.workflow_actor_session();
 select * into r from project_budget_live.master_requests where id=p_id for update;
 if not found or not project_budget_live.master_scope(r.company_id,r.department_id) or actor=r.created_by then raise exception 'Request unavailable' using errcode='42501'; end if;
 fin:=project_budget_live.workflow_company_department(r.company_id,'finance');
 allowed:=case r.state when 'department' then project_budget_live.workflow_role_allowed(r.company_id,r.department_id,'reviewer',case when p_action='return' then 'return' else 'review' end)
 when 'finance' then actor is distinct from r.department_reviewer and project_budget_live.workflow_role_allowed(r.company_id,fin,'approver',case when p_action='return' then 'return' else 'approve' end) else false end;
 if not allowed then raise exception 'Action is not available in this scope and stage' using errcode='42501';end if;
 if r.version is distinct from p_version then raise exception 'Stale request version' using errcode='40001';end if;
 if p_action='return' then
  if length(btrim(coalesce(p_reason,''))) not between 1 and 500 then raise exception 'Enter a return reason' using errcode='22023';end if;
  update project_budget_live.master_requests set state='returned',return_reason=btrim(p_reason),version=version+1,
   department_reviewer=case when state='department' then actor else department_reviewer end,
   finance_reviewer=case when state='finance' then actor end where id=p_id returning * into r;
 elsif r.state='department' and p_action='review' then
  update project_budget_live.master_requests set state='finance',department_reviewer=actor,version=version+1 where id=p_id returning * into r;
 elsif r.state='finance' and p_action='approve' then
  if r.target_id is not null then
   doc:=project_budget_live.master_revision_payload(r.kind,r.payload);
   if r.kind='project' then perform 1 from budget_v2.projects where id=r.target_id for update;
   else perform 1 from budget_v2.orders where id=r.target_id for update;end if;
   if project_budget_live.master_revision_snapshot(r.kind,r.target_id,r.department_id) is distinct from r.expected_snapshot then raise exception 'Canonical record changed; submit a new revision' using errcode='40001';end if;
   if not exists(select from budget_v2.department_customers c where c.department_id=r.department_id and c.customer_id=(r.expected_snapshot->>'customer_id')::bigint) then raise exception 'Customer authorization changed' using errcode='42501';end if;
   if r.kind='project' then
    if exists(select from budget_v2.orders where project_id=r.target_id) then raise exception 'Project has dependent CPRs; revise using a historical replacement' using errcode='42501';end if;
    update budget_v2.projects set name=doc->>'name',start_date=(doc->>'start_date')::date,end_date=(doc->>'end_date')::date where id=r.target_id returning id into new_id;
   else
    if exists(select from project_budget_live.budgets where source_order_id=r.target_id) then raise exception 'CPR has dependent budgets; revise using a historical replacement' using errcode='42501';end if;
    update budget_v2.orders set start_date=(doc->>'start_date')::date,end_date=(doc->>'end_date')::date where id=r.target_id returning id into new_id;
   end if;
  else
  doc:=project_budget_live.master_payload(r.company_id,r.department_id,r.kind,r.payload);
  if r.kind='project' then
   insert into budget_v2.projects(name,customer_id,department_id,status,start_date,end_date) values(doc->>'name',(doc->>'customer_id')::bigint,r.department_id,'planned',(doc->>'start_date')::date,(doc->>'end_date')::date) returning id into new_id;
   insert into budget_v2.project_departments(project_id,department_id) values(new_id,r.department_id) on conflict do nothing;
  else
   insert into budget_v2.orders(project_id,customer_id,primary_department_id,code,order_number,billing_type,start_date,end_date,contract_value)
    values((doc->>'project_id')::bigint,(doc->>'customer_id')::bigint,r.department_id,doc->>'code',doc->>'order_number',doc->>'billing_type',(doc->>'start_date')::date,(doc->>'end_date')::date,(doc->>'contract_value')::numeric) returning id into new_id;
   insert into budget_v2.order_departments(order_id,project_id,department_id) values(new_id,(doc->>'project_id')::bigint,r.department_id) on conflict do nothing;
  end if;
  end if;
  update project_budget_live.master_requests set state='approved',finance_reviewer=actor,canonical_id=new_id,pras_linked=case when r.kind='project' then pras_private.link_approved_shared_project(r.company_id,r.department_id,new_id) else null end,version=version+1 where id=p_id returning * into r;
 else raise exception 'Unexpected action' using errcode='22023';end if;
 return to_jsonb(r)-'expected_snapshot';
end;
$$;

create function public.project_budget_master_workspace() returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare co uuid; dept bigint; can_start boolean; can_edit boolean; actor uuid:=auth.uid();
begin
 perform budget_v2.require_operations_identity();perform project_budget_live.workflow_actor_session();
 select company_id,shared_department_id into co,dept from workspace_org_private.employee_home_org where user_id=actor;
 can_start:=project_budget_live.master_scope(co,dept) and project_budget_live.workflow_role_allowed(co,dept,'entry','add') and project_budget_live.workflow_role_allowed(co,dept,'entry','submit');
 can_edit:=project_budget_live.master_scope(co,dept) and project_budget_live.workflow_role_allowed(co,dept,'entry','edit') and project_budget_live.workflow_role_allowed(co,dept,'entry','submit');
 return jsonb_build_object('can_start',can_start,'can_edit',can_edit,
 'revisable_projects',case when can_edit then (select coalesce(jsonb_agg(jsonb_build_object('id',p.id,'name',p.name,'start_date',p.start_date,'end_date',p.end_date) order by p.name),'[]') from budget_v2.projects p where p.department_id=dept and exists(select from budget_v2.department_customers m where m.customer_id=p.customer_id and m.department_id=dept) and not exists(select from budget_v2.orders o where o.project_id=p.id)) else '[]'::jsonb end,
 'revisable_cprs',case when can_edit then (select coalesce(jsonb_agg(jsonb_build_object('id',o.id,'name',o.order_number,'start_date',o.start_date,'end_date',o.end_date) order by o.order_number),'[]') from budget_v2.orders o where o.primary_department_id=dept and exists(select from budget_v2.department_customers m where m.customer_id=o.customer_id and m.department_id=dept) and not exists(select from project_budget_live.budgets q where q.source_order_id=o.id)) else '[]'::jsonb end,
 'customers',case when can_start then (select coalesce(jsonb_agg(jsonb_build_object('id',c.id,'name',c.name) order by c.name),'[]') from budget_v2.customers c where exists(select from budget_v2.department_customers m where m.customer_id=c.id and m.department_id=dept)) else '[]'::jsonb end,
 'projects',case when can_start then (select coalesce(jsonb_agg(jsonb_build_object('id',p.id,'name',p.name) order by p.name),'[]') from budget_v2.projects p where p.department_id=dept and exists(select from budget_v2.department_customers m where m.customer_id=p.customer_id and m.department_id=dept)) else '[]'::jsonb end,
 'requests',(select coalesce(jsonb_agg(to_jsonb(x)-'expected_snapshot' order by x.created_at desc),'[]') from (
 select r.*, (r.state='returned' and r.created_by=actor and co=r.company_id and dept=r.department_id) as can_resubmit,
  (actor<>r.created_by and r.state='department' and project_budget_live.workflow_role_allowed(r.company_id,r.department_id,'reviewer','review')) as can_review,
  (actor<>r.created_by and actor is distinct from r.department_reviewer and r.state='finance' and project_budget_live.workflow_role_allowed(r.company_id,project_budget_live.workflow_company_department(r.company_id,'finance'),'approver','approve')) as can_approve,
  (actor<>r.created_by and case r.state when 'department' then project_budget_live.workflow_role_allowed(r.company_id,r.department_id,'reviewer','return')
     when 'finance' then actor is distinct from r.department_reviewer and project_budget_live.workflow_role_allowed(r.company_id,project_budget_live.workflow_company_department(r.company_id,'finance'),'approver','return') else false end) as can_return
 from project_budget_live.master_requests r where project_budget_live.master_scope(r.company_id,r.department_id) and
 ((r.created_by=actor and co=r.company_id and dept=r.department_id and project_budget_live.workflow_role_allowed(r.company_id,r.department_id,'entry','submit'))
  or (r.state='department' and (project_budget_live.workflow_role_allowed(r.company_id,r.department_id,'reviewer','review') or project_budget_live.workflow_role_allowed(r.company_id,r.department_id,'reviewer','return')))
  or (r.state='finance' and (project_budget_live.workflow_role_allowed(r.company_id,project_budget_live.workflow_company_department(r.company_id,'finance'),'approver','approve') or project_budget_live.workflow_role_allowed(r.company_id,project_budget_live.workflow_company_department(r.company_id,'finance'),'approver','return'))))
 order by r.created_at desc limit 100) x));
end;
$$;
revoke all on function public.project_budget_master_submit(uuid,text,jsonb),public.project_budget_master_action(uuid,integer,text,text),public.project_budget_master_workspace() from public,anon;
grant execute on function public.project_budget_master_submit(uuid,text,jsonb),public.project_budget_master_action(uuid,integer,text,text),public.project_budget_master_workspace() to authenticated;
-- PM assignment is a separate audited finance action, not a commercial edit.
create table project_budget_live.master_manager_events(
 id bigint generated always as identity primary key, cpr_id bigint not null,
 company_id uuid not null, department_id bigint not null, actor uuid not null,
 prior_manager uuid, assigned_manager uuid, reason text not null,
 occurred_at timestamptz not null default clock_timestamp()
);
alter table project_budget_live.master_manager_events enable row level security;
revoke all on project_budget_live.master_manager_events from public,anon,authenticated;

create function project_budget_live.master_pm_finance(co uuid,dept bigint) returns boolean
language sql stable set search_path='' as $$
 select project_budget_live.master_scope(co,dept)
 and project_budget_live.workflow_role_allowed(co,project_budget_live.workflow_company_department(co,'finance'),'approver','approve')
$$;
create function project_budget_live.master_pm_eligible(co uuid,actor uuid) returns boolean
language sql stable set search_path='' as $$
 select budget_v2.pricing_project_manager_eligible(actor) and (
  exists(select from workspace_org_private.employee_home_org h where h.company_id=co and h.user_id=actor)
  or exists(select from pras_private.central_effective e where e.company_id=co and e.member=actor)
 )
$$;
revoke all on function project_budget_live.master_pm_finance(uuid,bigint),project_budget_live.master_pm_eligible(uuid,uuid) from public;

create function public.project_budget_master_pm_workspace() returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare co uuid;dept bigint;
begin
 perform budget_v2.require_operations_identity();perform project_budget_live.workflow_actor_session();
 select h.company_id,h.shared_department_id into co,dept from workspace_org_private.employee_home_org h where h.user_id=auth.uid();
 if dept is distinct from project_budget_live.workflow_company_department(co,'finance') or not project_budget_live.master_pm_finance(co,dept) then
  return jsonb_build_object('orders','[]'::jsonb,'managers','[]'::jsonb);
 end if;
 return jsonb_build_object(
  'orders',(select coalesce(jsonb_agg(to_jsonb(r) order by r.order_number,r.id),'[]') from (
   select o.id,o.order_number,o.project_manager_id,
   (select display_name from budget_v2.members where user_id=o.project_manager_id) current_manager
   from budget_v2.orders o join budget_v2.projects p on p.id=o.project_id and p.department_id=o.primary_department_id and p.customer_id=o.customer_id
   where project_budget_live.master_scope(co,o.primary_department_id) and nullif(btrim(o.order_number),'') is not null
   order by o.order_number,o.id limit 100) r),
  'managers',(select coalesce(jsonb_agg(jsonb_build_object('id',m.user_id,'name',m.display_name) order by m.display_name,m.user_id),'[]') from budget_v2.members m where project_budget_live.master_pm_eligible(co,m.user_id)));
end;
$$;

create function public.project_budget_master_pm_assign(p_order bigint,p_expected uuid,p_manager uuid,p_reason text) returns jsonb
language plpgsql security definer set search_path='' as $$
declare co uuid;dept bigint; o budget_v2.orders; reason text:=btrim(coalesce(p_reason,'')); actor uuid:=auth.uid();
begin
 perform budget_v2.require_operations_identity();perform project_budget_live.workflow_actor_session();
 select h.company_id,h.shared_department_id into co,dept from workspace_org_private.employee_home_org h where h.user_id=actor;
 if dept is distinct from project_budget_live.workflow_company_department(co,'finance') or not project_budget_live.master_pm_finance(co,dept) then raise exception 'Finance assignment not available' using errcode='42501';end if;
 if length(reason) not between 1 and 500 then raise exception 'Assignment reason required' using errcode='22023';end if;
 select o1.* into o from budget_v2.orders o1 join budget_v2.projects p on p.id=o1.project_id and p.department_id=o1.primary_department_id and p.customer_id=o1.customer_id
 where o1.id=p_order and nullif(btrim(o1.order_number),'') is not null and project_budget_live.master_scope(co,o1.primary_department_id) for update of o1;
 if not found then raise exception 'CPR unavailable' using errcode='42501';end if;
 if o.project_manager_id is distinct from p_expected then raise exception 'Manager changed; reload CPR before assigning' using errcode='40001';end if;
 if p_manager is not null and p_manager is distinct from o.project_manager_id and not project_budget_live.master_pm_eligible(co,p_manager) then raise exception 'Manager must be eligible and in this company' using errcode='42501';end if;
 if o.project_manager_id is distinct from p_manager then
  update budget_v2.orders set project_manager_id=p_manager where id=p_order;
  insert into project_budget_live.master_manager_events(cpr_id,company_id,department_id,actor,prior_manager,assigned_manager,reason)
  values(p_order,co,o.primary_department_id,actor,o.project_manager_id,p_manager,reason);
 end if;
 return jsonb_build_object('id',p_order,'project_manager_id',p_manager);
end;
$$;
revoke all on function public.project_budget_master_pm_workspace(),public.project_budget_master_pm_assign(bigint,uuid,uuid,text) from public,anon;
grant execute on function public.project_budget_master_pm_workspace(),public.project_budget_master_pm_assign(bigint,uuid,uuid,text) to authenticated;
