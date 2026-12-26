begin;
-- Whole-order phase definitions belong to the primary department budget.
-- A phase's executor is a reference to exactly one authorized PO participant.
create function budget_boq_private.po_phase_owner(p jsonb,primary_dep bigint) returns bigint language sql immutable set search_path='' as $$
 select coalesce(nullif(p->>'executorDepartmentId','')::bigint,primary_dep)
$$;
create function public.project_budget_po_phase_context(p_budget uuid default null,p_order bigint default null) returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare b project_budget_live.budgets; source project_budget_live.budgets; c budget_boq_private.contract;r budget_boq_private.revision;src budget_boq_private.po_phase_source; co uuid; pr bigint; dept bigint; lead bigint;fin boolean;ids bigint[];candidates uuid[]; ph jsonb; ds jsonb; edit boolean;
begin
 perform budget_v2.require_operations_identity();perform project_budget_live.workflow_actor_session();if auth.uid() is null then raise exception 'Authentication required' using errcode='42501';end if;
 if p_budget is not null then
  b:=budget_boq_private.require_budget(p_budget);co:=b.workflow_company_id;dept:=b.workflow_owner_department_id;pr:=b.reference_project_id;
  if p_order is not null and p_order is distinct from coalesce(b.reference_order_id,b.source_order_id) then raise exception 'Mismatched purchase order' using errcode='42501';end if;
  p_order:=coalesce(b.reference_order_id,b.source_order_id);
 else
  if p_order is null then return jsonb_build_object('configured',false);end if;
  co:=workspace_org_private.shared_project_order_company(p_order);
  if co is null or not (workspace_org_private.shared_data_finance(co) or workspace_org_private.shared_data_can(co,'customers','read')) then raise exception 'Purchase order read permission required' using errcode='42501';end if;
 end if;
 fin:=workspace_org_private.shared_data_finance(co);
 if p_order is not null then
  select o.primary_department_id,o.project_id into lead,pr from budget_v2.orders o where o.id=p_order and workspace_org_private.shared_project_order_company(o.id)=co and (b.id is null or o.project_id=b.reference_project_id);
  if lead is null then raise exception 'Purchase order unavailable' using errcode='42501';end if;
  ids:=project_budget_live.shared_depts(p_order);
 else lead:=dept;ids:=array[dept];end if;
 if p_budget is not null and not(dept=any(ids)) then raise exception 'Budget department outside purchase order' using errcode='42501';end if;
 select * into c from budget_boq_private.contract x where x.company_id=co and x.project_id=pr and ((p_order is not null and x.order_id=p_order) or (p_order is null and x.preliminary_budget_id=p_budget));
 select * into r from budget_boq_private.revision x where x.contract_id=c.id and x.state in('draft','approved') order by (x.state='approved') desc,x.revision_no desc limit 1;
 select * into src from budget_boq_private.po_phase_source x where x.revision_id=r.id;
 if src.budget_id is not null then select * into source from project_budget_live.budgets where id=src.budget_id;
 elsif b.id is not null and dept=lead then source:=b;
 elsif p_order is not null then
  select array_agg(x.id) into candidates from project_budget_live.budgets x where x.workflow_company_id=co and x.workflow_owner_department_id=lead and x.reference_project_id=pr and coalesce(x.reference_order_id,x.source_order_id)=p_order and x.stage<>'archived';
  if cardinality(candidates)=1 then select * into source from project_budget_live.budgets where id=candidates[1];end if;
 end if;
 if source.id is not null and (source.workflow_company_id is distinct from co or source.workflow_owner_department_id is distinct from lead or source.reference_project_id is distinct from pr or coalesce(source.reference_order_id,source.source_order_id) is distinct from p_order or source.stage='archived') then raise exception 'Phase definition outside purchase order' using errcode='42501';end if;
 edit:=p_budget is not null and source.id=p_budget and b.stage='draft' and (fin or project_budget_live.workflow_role_allowed(co,dept,'entry','edit') or project_budget_live.workflow_role_allowed(co,dept,'entry','add'));
 select coalesce(jsonb_agg(jsonb_build_object('id',d.id::text,'name',d.name) order by (d.id=lead) desc,d.name),'[]') into ds from budget_v2.departments d join workspace_org_private.company_departments cd on cd.shared_department_id=d.id and cd.company_id=co where d.id=any(ids);
 select coalesce(jsonb_agg(jsonb_build_object('code',p->>'code','name',p->>'name','kind',p->>'kind','start',p->>'start','end',p->>'end','executorDepartmentId',budget_boq_private.po_phase_owner(p,lead)::text) order by ord),'[]') into ph from jsonb_array_elements(coalesce(source.document#>'{projectLifecycle,phases}','[]')) with ordinality t(p,ord) where fin or dept=lead or budget_boq_private.po_phase_owner(p,lead)=dept;
 return jsonb_build_object('configured',true,'is_primary',dept=lead,'can_define',coalesce(edit,false),'lead_department_id',lead::text,'budget_department_id',dept::text,'source_budget_id',case when fin or dept=lead then source.id else null end,'departments',ds,'phases',ph,'matrix_configured',src.revision_id is not null);
end$$;

create function public.project_budget_po_phase_items(p_budget uuid,p_phase text) returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare b project_budget_live.budgets;ctx jsonb; phase jsonb;c budget_boq_private.contract;r budget_boq_private.revision;src budget_boq_private.po_phase_source;owner bigint;po bigint;fin boolean;lead bigint;
begin
 perform budget_v2.require_operations_identity();perform project_budget_live.workflow_actor_session();b:=budget_boq_private.require_budget(p_budget);ctx:=public.project_budget_po_phase_context(p_budget,null);
 select p into phase from jsonb_array_elements(coalesce(ctx->'phases','[]')) p where p->>'code'=p_phase;
 if phase is null then return jsonb_build_object('configured',false,'reason','This execution phase is not assigned to this budget department.');end if;
 owner:=(phase->>'executorDepartmentId')::bigint;lead:=(ctx->>'lead_department_id')::bigint;fin:=workspace_org_private.shared_data_finance(b.workflow_company_id);po:=coalesce(b.reference_order_id,b.source_order_id);
 if b.workflow_owner_department_id<>lead and not exists(select 1 from jsonb_array_elements(coalesce(b.document#>'{projectLifecycle,phases}','[]')) x where x->>'code'=p_phase and x->>'name'=phase->>'name' and budget_boq_private.po_phase_owner(x,lead)=owner) then return jsonb_build_object('configured',false,'reason','Use the assigned PO phases in this budget first.');end if;

 if not(fin or b.workflow_owner_department_id=lead or b.workflow_owner_department_id=owner) then raise exception 'Phase outside your department' using errcode='42501';end if;
 select * into c from budget_boq_private.contract x where x.company_id=b.workflow_company_id and x.project_id=b.reference_project_id and ((po is not null and x.order_id=po) or (po is null and x.preliminary_budget_id=p_budget));
 select * into r from budget_boq_private.revision x where x.contract_id=c.id and x.state in('draft','approved') order by (x.state='approved') desc,x.revision_no desc limit 1;
 select * into src from budget_boq_private.po_phase_source where revision_id=r.id;
 if src.revision_id is null then return jsonb_build_object('configured',false,'reason','Enter and save PO Quantities first.');end if;
 return jsonb_build_object('configured',true,'phase',phase,'executor', (select name from budget_v2.departments where id=owner),'can_work',b.workflow_owner_department_id=owner,'rows',
 coalesce((select jsonb_agg(jsonb_build_object('item_no',l.po_line_no,'item_code',l.item_code,'item_name',l.description,'unit',coalesce(l.unit,'LS'),'quantity',q.quantity) order by l.id) from budget_boq_private.po_phase_quantity q join budget_boq_private.line l on l.id=q.line_id and l.revision_id=q.revision_id where q.revision_id=r.id and q.phase_code=p_phase),'[]'));
end$$;

-- Existing phases without explicit department retain their primary department.
-- Prevent foreign department assignment and changes after dependent phase work exists.
create function budget_boq_private.validate_po_phase_executor() returns trigger language plpgsql set search_path='' as $$
declare po bigint;lead bigint;ids bigint[];p jsonb;prior jsonb;d bigint;old_d bigint;changed boolean;
begin
 if tg_op='UPDATE' and old.document#>'{projectLifecycle,phases}' is not distinct from new.document#>'{projectLifecycle,phases}' then return new;end if;
 po:=coalesce(new.reference_order_id,new.source_order_id);if po is null then lead:=new.workflow_owner_department_id;ids:=array[lead];else
  select primary_department_id into lead from budget_v2.orders where id=po and workspace_org_private.shared_project_order_company(po)=new.workflow_company_id;ids:=project_budget_live.shared_depts(po);
 end if;
 if lead is null then return new;end if;
 for p in select value from jsonb_array_elements(coalesce(new.document#>'{projectLifecycle,phases}','[]')) loop
  if nullif(p->>'executorDepartmentId','') is null then continue;end if;
  d:=budget_boq_private.po_phase_owner(p,lead);
  if not coalesce(d=any(ids),false) or not exists(select 1 from workspace_org_private.company_departments cd where cd.company_id=new.workflow_company_id and cd.shared_department_id=d) then raise exception 'Execution phase department is not a participant on this purchase order';end if;
  if new.workflow_owner_department_id<>lead and d<>new.workflow_owner_department_id then raise exception 'Participant budget cannot assign other departments';end if;
  if tg_op='UPDATE' and new.workflow_owner_department_id=lead then
   select x into prior from jsonb_array_elements(coalesce(old.document#>'{projectLifecycle,phases}','[]')) x where x->>'code'=p->>'code';
   if prior is not null then old_d:=budget_boq_private.po_phase_owner(prior,lead);
   if d<>old_d and (exists(select 1 from budget_boq_private.po_phase_source s join budget_boq_private.work_item w on w.revision_id=s.revision_id where s.budget_id=new.id and w.phase_code=p->>'code') or exists(select 1 from jsonb_each(coalesce(old.document#>'{data,plan}','{}')) x cross join lateral jsonb_array_elements(case when jsonb_typeof(x.value)='array' then x.value else '[]'::jsonb end) z where x.key<>'billing' and z->>'phaseId'=p->>'code') or exists(select 1 from jsonb_each(coalesce(old.document#>'{data,actual}','{}')) x cross join lateral jsonb_array_elements(case when jsonb_typeof(x.value)='array' then x.value else '[]'::jsonb end) z where x.key<>'billing' and z->>'phaseId'=p->>'code')) then raise exception 'This phase has linked work or costs; reconcile them before changing department';end if;end if;
  end if;
 end loop;
 return new;
end$$;
create trigger validate_po_phase_executor before insert or update of document on project_budget_live.budgets for each row execute function budget_boq_private.validate_po_phase_executor();
create function budget_boq_private.guard_po_executor_cost_rows() returns trigger language plpgsql set search_path='' as $$
declare source_b project_budget_live.budgets; p jsonb;phase_code text;lane text;owner bigint;po bigint;
begin
 if tg_op='UPDATE' and old.document#>'{data,plan}' is not distinct from new.document#>'{data,plan}' and old.document#>'{data,actual}' is not distinct from new.document#>'{data,actual}' then return new;end if;
 po:=coalesce(new.reference_order_id,new.source_order_id);
 select b.* into source_b from budget_boq_private.po_phase_source s join budget_boq_private.revision r on r.id=s.revision_id join budget_boq_private.contract c on c.id=r.contract_id join project_budget_live.budgets b on b.id=s.budget_id where c.company_id=new.workflow_company_id and c.project_id=new.reference_project_id and ((po is not null and c.order_id=po) or (po is null and c.preliminary_budget_id=new.id)) and r.state in('draft','approved') order by (r.state='approved') desc,r.revision_no desc limit 1;
 if source_b.id is null then return new;end if;
 if source_b.id=new.id then source_b:=new;end if;
 foreach lane in array array['plan','actual'] loop
  for phase_code in select distinct z->>'phaseId' from jsonb_each(coalesce(new.document->'data'->lane,'{}')) x cross join lateral jsonb_array_elements(case when jsonb_typeof(x.value)='array' then x.value else '[]'::jsonb end) z where x.key<>'billing' and nullif(z->>'phaseId','') is not null loop
   select x into p from jsonb_array_elements(coalesce(source_b.document#>'{projectLifecycle,phases}','[]')) x where x->>'code'=phase_code;
   if p is not null and nullif(p->>'executorDepartmentId','') is not null then owner:=budget_boq_private.po_phase_owner(p,source_b.workflow_owner_department_id);if owner is distinct from new.workflow_owner_department_id then raise exception 'Cost elements belong to the executing department of phase %',phase_code;end if;end if;
  end loop;
 end loop;return new;
end$$;
create trigger guard_po_executor_cost_rows before insert or update of document on project_budget_live.budgets for each row execute function budget_boq_private.guard_po_executor_cost_rows();
revoke all on function budget_boq_private.guard_po_executor_cost_rows() from public,anon,authenticated,service_role;

-- For a defined PO matrix, existing advanced work entry cannot bypass the selected executor or planned phase quantity.
create function budget_boq_private.guard_po_phase_work_item() returns trigger language plpgsql set search_path='' as $$
declare src budget_boq_private.po_phase_source;primary_b project_budget_live.budgets;local_b project_budget_live.budgets;ph jsonb;owner bigint;limit_qty numeric;used_qty numeric;
begin
 select * into src from budget_boq_private.po_phase_source where revision_id=new.revision_id;
 if src.revision_id is null then return new;end if;
 select * into primary_b from project_budget_live.budgets where id=src.budget_id;
 select * into local_b from project_budget_live.budgets where id=new.budget_id;
 select p into ph from jsonb_array_elements(coalesce(primary_b.document#>'{projectLifecycle,phases}','[]')) p where p->>'code'=new.phase_code;
 if ph is null then raise exception 'Work item phase is not defined on the client purchase order';end if;
 owner:=budget_boq_private.po_phase_owner(ph,primary_b.workflow_owner_department_id);
 if local_b.workflow_owner_department_id is distinct from owner then raise exception 'This phase is assigned to a different executing department' using errcode='42501';end if;
 if new.budget_id<>src.budget_id and not exists(select 1 from jsonb_array_elements(coalesce(local_b.document#>'{projectLifecycle,phases}','[]')) p where p->>'code'=new.phase_code and p->>'name'=ph->>'name' and budget_boq_private.po_phase_owner(p,primary_b.workflow_owner_department_id)=owner) then raise exception 'Use the assigned PO phases before entering work items';end if;
 if new.line_id is not null then
  select quantity into limit_qty from budget_boq_private.po_phase_quantity q where q.revision_id=new.revision_id and q.line_id=new.line_id and q.phase_code=new.phase_code;
  select coalesce(sum(w.quantity*w.contract_unit_factor),0) into used_qty from budget_boq_private.work_item w where w.revision_id=new.revision_id and w.line_id=new.line_id and w.phase_code=new.phase_code and w.id is distinct from new.id;
  if limit_qty is null or used_qty+new.quantity*new.contract_unit_factor>limit_qty then raise exception 'Work quantity exceeds the quantity assigned in PO Quantities';end if;
 end if;return new;
end$$;
create trigger guard_po_phase_work_item before insert or update on budget_boq_private.work_item for each row execute function budget_boq_private.guard_po_phase_work_item();
create function budget_boq_private.guard_po_matrix_existing_work() returns trigger language plpgsql set search_path='' as $$
declare rid bigint;lid bigint;ph text;planned numeric;used numeric;
begin
 rid:=case when tg_op='DELETE' then old.revision_id else new.revision_id end;lid:=case when tg_op='DELETE' then old.line_id else new.line_id end;ph:=case when tg_op='DELETE' then old.phase_code else new.phase_code end;
 select coalesce(sum(w.quantity*w.contract_unit_factor),0) into used from budget_boq_private.work_item w where w.revision_id=rid and w.line_id=lid and w.phase_code=ph;
 select q.quantity into planned from budget_boq_private.po_phase_quantity q where q.revision_id=rid and q.line_id=lid and q.phase_code=ph;
 if used>coalesce(planned,0) then raise exception 'Reconcile existing phase work before reducing its planned quantity';end if;return null;
end$$;
create constraint trigger guard_po_matrix_existing_work after insert or update or delete on budget_boq_private.po_phase_quantity deferrable initially deferred for each row execute function budget_boq_private.guard_po_matrix_existing_work();
revoke all on function budget_boq_private.guard_po_phase_work_item(),budget_boq_private.guard_po_matrix_existing_work() from public,anon,authenticated,service_role;

revoke all on function budget_boq_private.po_phase_owner(jsonb,bigint),budget_boq_private.validate_po_phase_executor() from public,anon,authenticated,service_role;
revoke all on function public.project_budget_po_phase_context(uuid,bigint),public.project_budget_po_phase_items(uuid,text) from public,anon,authenticated,service_role;
grant execute on function public.project_budget_po_phase_context(uuid,bigint),public.project_budget_po_phase_items(uuid,text) to authenticated;
commit;
