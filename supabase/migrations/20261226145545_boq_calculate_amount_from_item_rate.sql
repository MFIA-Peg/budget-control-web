begin;
create or replace function public.project_budget_boq_action(p_action text,p_order bigint,p_budget uuid,p_revision bigint,p_expected_version integer,p_payload jsonb) returns jsonb language plpgsql security definer set search_path='' as $$
declare c budget_boq_private.contract;r budget_boq_private.revision;b project_budget_live.budgets;bp budget_boq_private.budget_plan;co uuid;proj bigint;q jsonb;l budget_boq_private.line;al budget_boq_private.allocation;k budget_boq_private.bucket;w budget_boq_private.work_item;i bigint;v_line_ref text;phase text;department bigint;method text;qty numeric;pr numeric;vr numeric;amt numeric;share numeric;pct numeric;cap numeric;pred bigint;key text;seen text[]:='{}';rid bigint;result jsonb;v integer;todo jsonb;remaining jsonb;prior_count int;prior_dep bigint;processed int;
begin perform budget_v2.require_operations_identity();perform project_budget_live.workflow_actor_session();if auth.uid() is null or jsonb_typeof(p_payload) is distinct from 'object' or octet_length(p_payload::text)>1048576 then raise exception 'Invalid request';end if;
 if p_action='create_contract' then
  if p_budget is null then raise exception 'Save Budget Information first, then create Contract BOQ from the saved budget';end if;
  p_payload:=budget_boq_private.contract_terms_from_budget(p_budget,p_order);
  if p_budget is not null then b:=budget_boq_private.require_budget(p_budget);co:=b.workflow_company_id;proj:=b.reference_project_id;if p_order is distinct from coalesce(b.reference_order_id,b.source_order_id) then raise exception 'Mismatched budget and order';end if;
  else co:=workspace_org_private.shared_project_order_company(p_order);select o.project_id into proj from budget_v2.orders o where o.id=p_order;end if;
  if co is null or proj is null or not (workspace_org_private.shared_data_finance(co) or workspace_org_private.shared_data_can(co,'customers','edit') or (p_order is null and b.stage='draft' and project_budget_live.workflow_role_allowed(co,b.workflow_owner_department_id,'entry','add'))) then raise exception 'Contract creation permission required' using errcode='42501';end if;
  if p_order is null and p_budget is null then raise exception 'Select an existing order or trial budget';end if;
  amt:=(p_payload->>'value_before_vat')::numeric;if p_order is not null and exists(select 1 from budget_v2.orders o where o.id=p_order and o.contract_value is not null and round(o.contract_value,2)<>amt) then raise exception 'Contract value differs from Shared Data client PO';end if;
  insert into budget_boq_private.contract(company_id,project_id,order_id,preliminary_budget_id) values(co,proj,p_order,case when p_order is null then p_budget end) returning * into c;
  insert into budget_boq_private.revision(contract_id,revision_no,value_before_vat,advance_mode,advance_pct,recovery_pct,commercial_terms_budget_id,commercial_terms_budget_version) values(c.id,1,amt,coalesce(p_payload->>'advance_mode','none'),coalesce((p_payload->>'advance_pct')::numeric,0),coalesce((p_payload->>'recovery_pct')::numeric,0),p_budget,b.version) returning id into rid;
  return jsonb_build_object('revision_id',rid,'version',1);
 end if;
 r:=budget_boq_private.lock_revision(p_revision);select * into c from budget_boq_private.contract where id=r.contract_id;co:=c.company_id;
 if p_order is distinct from c.order_id then raise exception 'Mismatched contract reference' using errcode='42501';end if;
 if p_budget is not null then b:=budget_boq_private.require_budget(p_budget);if b.workflow_company_id is distinct from co or b.reference_project_id is distinct from c.project_id or coalesce(b.reference_order_id,b.source_order_id) is distinct from c.order_id or (c.order_id is null and c.preliminary_budget_id is distinct from p_budget) then raise exception 'Budget outside contract' using errcode='42501';end if;end if;
 -- Authoritative mapped orders cannot use the legacy manual cash entry path.
 if p_action in ('confirm_invoice_cash','confirm_advance_cash','record_receipt','record_advance_receipt') and to_regclass('finance_boq_bridge_private.order_mapping') is not null then
   execute 'select (exists(select 1 from finance_boq_bridge_private.order_mapping where target_order_id=$1))::int' into v using c.order_id;
   if v=1 then raise exception 'Use the official read-only invoice source for mapped orders';end if;
 end if;
 if p_action='import_contract' then
  -- One transaction: all validated source rows and any authorized allocations save together or none do.
  result:=public.project_budget_boq_action('save_lines',p_order,p_budget,p_revision,p_expected_version,jsonb_build_object('rows',p_payload->'lines','replace',true));
  if jsonb_array_length(coalesce(p_payload->'allocations','[]'))>0 then result:=public.project_budget_boq_action('save_allocations',p_order,p_budget,p_revision,(result->>'version')::integer,jsonb_build_object('rows',p_payload->'allocations','replace',true));end if;return result;
 end if;
 if p_action='import_plan' then
  if p_budget is null or jsonb_typeof(p_payload->'work_items') is distinct from 'array' or jsonb_array_length(p_payload->'work_items') not between 1 and 500 or jsonb_typeof(p_payload->'entitlements') is distinct from 'array' or jsonb_array_length(p_payload->'entitlements')>1000 then raise exception 'Invalid plan import';end if;
  -- Dependency resolution is topological: unresolved forward references are retried once per pass, cycles fail atomically.
  todo:=p_payload->'work_items';v:=p_expected_version;
  while jsonb_array_length(todo)>0 loop remaining:='[]';processed:=0;
   for q in select value from jsonb_array_elements(todo) loop
    pred:=null;if q->>'work_kind'='continuation' then
     prior_dep:=coalesce(nullif(q->>'prior_department_id','')::bigint,b.workflow_owner_department_id);
     select x.id into pred from budget_boq_private.work_item x join budget_boq_private.budget_plan pp on pp.revision_id=x.revision_id and pp.budget_id=x.budget_id where x.revision_id=r.id and pp.department_id=prior_dep and x.phase_code=q->>'prior_phase' and x.line_ref=q->>'prior_ref';
     if pred is null then remaining:=remaining||jsonb_build_array(q);continue;end if;
    end if;
    result:=public.project_budget_boq_action('save_work_item',p_order,p_budget,p_revision,v,q||jsonb_build_object('predecessor_id',pred));v:=(result->>'version')::integer;processed:=processed+1;
   end loop;
   if processed=0 then raise exception 'Unresolved or circular predecessor references in Excel';end if;todo:=remaining;
  end loop;
  for q in select value from jsonb_array_elements(p_payload->'entitlements') loop
   select w0.id into i from budget_boq_private.work_item w0 where w0.revision_id=r.id and w0.budget_id=p_budget and w0.phase_code=q->>'phase_code' and w0.line_ref=q->>'work_ref';if not found then raise exception 'Unknown work item in billing sheet';end if;
   result:=public.project_budget_boq_action('save_entitlement',p_order,p_budget,p_revision,v,q||jsonb_build_object('work_item_id',i));v:=(result->>'version')::integer;
  end loop;return jsonb_build_object('version',v,'ok',true);
 end if;
 if p_action='import_certificates' then
  if p_budget is null or jsonb_typeof(p_payload->'rows') is distinct from 'array' or jsonb_array_length(p_payload->'rows') not between 1 and 500 then raise exception 'Invalid certificate import';end if;
  for q in select value from jsonb_array_elements(p_payload->'rows') loop
   select w0.id into i from budget_boq_private.work_item w0 where w0.revision_id=r.id and w0.budget_id=p_budget and w0.phase_code=q->>'phase_code' and w0.line_ref=q->>'work_ref';if not found then raise exception 'Unknown work item in certificate sheet';end if;
   perform public.project_budget_boq_action('submit_certificate',p_order,p_budget,p_revision,null,q||jsonb_build_object('work_item_id',i));
  end loop;return jsonb_build_object('ok',true);
 end if;
 if p_action in ('save_lines','save_allocations','approve_contract') then
  if r.state<>'draft' or r.edit_version is distinct from p_expected_version then raise exception 'Contract revision changed or locked';end if;
  if p_action='save_lines' then
   if not (workspace_org_private.shared_data_finance(co) or workspace_org_private.shared_data_can(co,'customers','edit') or (c.preliminary_budget_id=p_budget and b.stage='draft' and project_budget_live.workflow_role_allowed(co,b.workflow_owner_department_id,'entry','edit'))) then raise exception 'BOQ edit permission required' using errcode='42501';end if;
   if jsonb_typeof(p_payload->'rows') is distinct from 'array' or jsonb_array_length(p_payload->'rows') not between 1 and 1000 then raise exception 'Invalid BOQ rows';end if;
   for q in select value from jsonb_array_elements(p_payload->'rows') loop
    v_line_ref:=btrim(q->>'line_ref');if v_line_ref is null or v_line_ref=any(seen) then raise exception 'Duplicate line reference';end if;seen:=array_append(seen,v_line_ref);method:=q->>'method';
    qty:=nullif(q->>'quantity','')::numeric;pr:=coalesce(nullif(q->>'item_rate','')::numeric,nullif(q->>'printed_rate','')::numeric);vr:=null;
    if nullif(q->>'verified_rate','') is not null then raise exception 'Use Item Unit Rate in the updated BOQ template';end if;
    if method in ('fixed','rounding') then qty:=coalesce(qty,1);pr:=coalesce(pr,nullif(q->>'amount','')::numeric);if qty<>1 then raise exception 'Use quantity 1 for fixed or rounding amount';end if;
    elsif method='unit_rate' then if nullif(btrim(q->>'unit'),'') is null then raise exception 'Unit required for Unit Rate';end if;
    else raise exception 'Invalid pricing method';end if;
    if qty is null or pr is null or qty<=0 or qty>1e12 or pr<=0 or pr>1e12 or round(qty,6)<>qty or round(pr,8)<>pr or (method='unit_rate' and pr>=1e12) then raise exception 'Invalid quantity or item unit rate';end if;
    amt:=round(qty*pr,2);
    if amt<=0 or amt>1e12 then raise exception 'Calculated BOQ amount outside supported range';end if;
    if nullif(q->>'amount','') is not null and (q->>'amount')::numeric is distinct from amt then raise exception 'The BOQ amount must equal quantity × item unit rate; use the updated template';end if;
    if method='rounding' and amt>0.05 then raise exception 'Rounding adjustment exceeds the permitted 0.05 SAR';end if;
    if method in ('fixed','rounding') then qty:=null;pr:=null;end if;
    insert into budget_boq_private.line(revision_id,po_line_no,item_code,description,method,unit,quantity,printed_rate,verified_rate,amount,reconciliation_note) values(r.id,v_line_ref,q->>'item_code',q->>'description',method,case when method='unit_rate' then nullif(q->>'unit','') else null end,qty,pr,vr,amt,case when method='rounding' then 'Explicit rounding adjustment' else null end) on conflict(revision_id,po_line_no) do update set item_code=excluded.item_code,description=excluded.description,method=excluded.method,unit=excluded.unit,quantity=excluded.quantity,printed_rate=excluded.printed_rate,verified_rate=excluded.verified_rate,amount=excluded.amount,reconciliation_note=coalesce(excluded.reconciliation_note,budget_boq_private.line.reconciliation_note);
   end loop;
   if coalesce((p_payload->>'replace')::boolean,false) then delete from budget_boq_private.line x where x.revision_id=r.id and not (x.po_line_no=any(seen));end if;
  else
   if not workspace_org_private.shared_data_finance(co) then raise exception 'Finance Manager required' using errcode='42501';end if;
   if p_action='approve_contract' then
    if r.commercial_terms_budget_id is null then raise exception 'Refresh contract commercial terms from the saved Budget Information before approval';end if;
    q:=budget_boq_private.contract_terms_from_budget(r.commercial_terms_budget_id,c.order_id);
    if (r.value_before_vat,r.advance_mode,r.advance_pct,r.recovery_pct) is distinct from ((q->>'value_before_vat')::numeric,q->>'advance_mode',(q->>'advance_pct')::numeric,(q->>'recovery_pct')::numeric) then raise exception 'Budget Information terms changed; refresh and review contract allocations before approval';end if;
    perform budget_boq_private.approve_contract(r.id);return jsonb_build_object('revision_id',r.id,'approved',true);end if;
   if jsonb_typeof(p_payload->'rows') is distinct from 'array' or jsonb_array_length(p_payload->'rows') not between 1 and 1000 then raise exception 'Invalid allocation rows';end if;
   for q in select value from jsonb_array_elements(p_payload->'rows') loop
    department:=(q->>'department_id')::bigint;select * into l from budget_boq_private.line x where x.revision_id=r.id and x.po_line_no=q->>'line_ref';if not found then raise exception 'Unknown BOQ line';end if;key:=l.id::text||':'||department::text;if key=any(seen) then raise exception 'Duplicate revenue allocation';end if;seen:=array_append(seen,key);
    if not exists(select 1 from budget_boq_private.contract_departments d where d.contract_id=c.id and d.department_id=department) then raise exception 'Department is not a contract participant';end if;
    amt:=(q->>'amount')::numeric;share:=coalesce(nullif(q->>'advance_share','')::numeric,0);
    insert into budget_boq_private.allocation(revision_id,line_id,department_id,amount,advance_share) values(r.id,l.id,department,amt,share) on conflict(line_id,department_id) do update set amount=excluded.amount,advance_share=excluded.advance_share;
   end loop;
   if coalesce((p_payload->>'replace')::boolean,false) then delete from budget_boq_private.allocation a where a.revision_id=r.id and not ((a.line_id::text||':'||a.department_id::text)=any(seen));end if;
   if exists(select 1 from budget_boq_private.line x join lateral(select coalesce(sum(a.amount),0) total from budget_boq_private.allocation a where a.line_id=x.id) t on true where x.revision_id=r.id and t.total>x.amount) then raise exception 'Revenue share exceeds BOQ line value';end if;
  end if;
  update budget_boq_private.revision set edit_version=edit_version+1 where id=r.id returning edit_version into i;return jsonb_build_object('revision_id',r.id,'version',i);
 end if;
 if p_action='save_bucket' then
  if not workspace_org_private.shared_data_finance(co) then raise exception 'Finance Manager required' using errcode='42501';end if;select * into l from budget_boq_private.line x where x.revision_id=r.id and x.po_line_no=p_payload->>'line_ref';if not found then raise exception 'Unknown BOQ line';end if;
  insert into budget_boq_private.bucket(revision_id,line_id,stage_key,quantity_limit) values(r.id,l.id,upper(btrim(p_payload->>'stage_key')),(p_payload->>'quantity_limit')::numeric) returning id into i;return jsonb_build_object('id',i);
 end if;
 if p_action in ('save_work_item','save_entitlement','remove_work_item','remove_entitlement') then
  bp:=budget_boq_private.require_plan_edit(r.id,p_budget,p_expected_version);
  if p_action='save_work_item' then
   phase:=p_payload->>'phase_code';if not exists(select 1 from jsonb_array_elements(coalesce(b.document#>'{projectLifecycle,phases}','[]')) p where p->>'code'=phase) then raise exception 'Unknown execution phase';end if;
   v_line_ref:=nullif(p_payload->>'line_ref','');if v_line_ref is not null then select * into l from budget_boq_private.line x where x.revision_id=r.id and x.po_line_no=v_line_ref;if not found then raise exception 'Unknown contract line';end if;select * into al from budget_boq_private.allocation x where x.line_id=l.id and x.department_id=bp.department_id;if not found then raise exception 'No approved revenue allocation for department';end if;if l.method='unit_rate' then select * into k from budget_boq_private.bucket x where x.line_id=l.id and x.stage_key=upper(btrim(p_payload->>'stage_key'));if not found then raise exception 'Select a registered measurement stage';end if;end if;end if;
   pred:=nullif(p_payload->>'predecessor_id','')::bigint;if pred is not null and not exists(select 1 from budget_boq_private.work_item x where x.id=pred and x.revision_id=r.id and x.line_id=l.id) then raise exception 'Invalid predecessor';end if;
   insert into budget_boq_private.work_item(revision_id,budget_id,phase_code,line_ref,description,work_kind,line_id,allocation_id,bucket_id,unit,quantity,contract_unit_factor,conversion_reason,predecessor_id,predecessor_factor,dependency_rule) values(r.id,p_budget,phase,p_payload->>'work_ref',p_payload->>'description',p_payload->>'work_kind',l.id,al.id,k.id,p_payload->>'unit',(p_payload->>'quantity')::numeric,coalesce(nullif(p_payload->>'contract_unit_factor','')::numeric,1),p_payload->>'conversion_reason',pred,coalesce(nullif(p_payload->>'predecessor_factor','')::numeric,1),nullif(p_payload->>'dependency_rule','')) on conflict(budget_id,phase_code,line_ref) do update set description=excluded.description,work_kind=excluded.work_kind,line_id=excluded.line_id,allocation_id=excluded.allocation_id,bucket_id=excluded.bucket_id,unit=excluded.unit,quantity=excluded.quantity,contract_unit_factor=excluded.contract_unit_factor,conversion_reason=excluded.conversion_reason,predecessor_id=excluded.predecessor_id,predecessor_factor=excluded.predecessor_factor,dependency_rule=excluded.dependency_rule returning id into i;
  elsif p_action='save_entitlement' then
   select * into w from budget_boq_private.work_item x where x.revision_id=r.id and x.budget_id=p_budget and x.id=(p_payload->>'work_item_id')::bigint;if not found or w.allocation_id is null then raise exception 'Item does not have a revenue allocation';end if;select * into al from budget_boq_private.allocation where id=w.allocation_id;select * into l from budget_boq_private.line where id=w.line_id;method:=p_payload->>'basis';pct:=nullif(p_payload->>'basis_pct','')::numeric;
   cap:=case method when 'fixed_amount' then (p_payload->>'amount')::numeric when 'percentage' then round(al.amount*pct/100,2) when 'unit_rate' then round(w.quantity*w.contract_unit_factor*coalesce(l.verified_rate,l.printed_rate),2) when 'weighted_unit_rate' then round(w.quantity*w.contract_unit_factor*coalesce(l.verified_rate,l.printed_rate)*pct/100,2) else null end;
   insert into budget_boq_private.entitlement(revision_id,work_item_id,line_id,allocation_id,component_ref,basis,release_rule,basis_pct,cap,expected_invoice_date) values(r.id,w.id,l.id,al.id,p_payload->>'component_ref',method,p_payload->>'release_rule',pct,cap,nullif(p_payload->>'expected_invoice_date','')::date) on conflict(work_item_id,component_ref) do update set basis=excluded.basis,release_rule=excluded.release_rule,basis_pct=excluded.basis_pct,cap=excluded.cap,expected_invoice_date=excluded.expected_invoice_date returning id into i;
   if (select coalesce(sum(e.cap),0) from budget_boq_private.entitlement e where e.allocation_id=al.id)>al.amount-(case when r.advance_mode='included' then al.advance_share else 0 end) then raise exception 'Billing components exceed the allocated revenue';end if;
  elsif p_action='remove_work_item' then delete from budget_boq_private.work_item x where x.id=(p_payload->>'id')::bigint and x.revision_id=r.id and x.budget_id=p_budget; if not found then raise exception 'Unknown work item';end if;
  else delete from budget_boq_private.entitlement e using budget_boq_private.work_item x where e.work_item_id=x.id and e.id=(p_payload->>'id')::bigint and x.revision_id=r.id and x.budget_id=p_budget;if not found then raise exception 'Unknown billing component';end if;end if;
  update budget_boq_private.budget_plan set edit_version=edit_version+1 where revision_id=r.id and budget_id=p_budget returning edit_version into rid;return jsonb_build_object('id',i,'version',rid);
 end if;
 if p_action='submit_certificate' then i:=budget_boq_private.submit_certificate(r.id,(p_payload->>'work_item_id')::bigint,p_payload->>'certificate_ref',(p_payload->>'certificate_date')::date,coalesce((p_payload->>'qty')::numeric,0),coalesce((p_payload->>'progress_pct')::numeric,0));
 elsif p_action='approve_certificate' then perform budget_boq_private.approve_certificate(r.id,(p_payload->>'certificate_id')::bigint);
 elsif p_action='return_certificate' then perform budget_boq_private.return_certificate(r.id,(p_payload->>'certificate_id')::bigint,p_payload->>'reason');
 elsif p_action='grant_reviewer' then perform budget_boq_private.grant_measurement_reviewer(r.id,p_budget,(p_payload->>'user_id')::uuid);
 elsif p_action='record_invoice_reference' then i:=budget_boq_private.record_invoice_link(r.id,p_payload->>'ref',(p_payload->>'date')::date,p_payload->'lines');
 elsif p_action='record_advance_reference' then i:=budget_boq_private.record_advance_lines(r.id,p_payload->>'ref',(p_payload->>'date')::date,p_payload->'lines');
 elsif p_action='preview_invoice_cash' then return budget_boq_private.invoice_cash_preview(r.id,(p_payload->>'invoice_id')::bigint);
 elsif p_action='confirm_invoice_cash' then perform budget_boq_private.confirm_invoice_cash_basis(r.id,(p_payload->>'invoice_id')::bigint,p_payload->>'source_key',(p_payload->>'gross')::numeric,(p_payload->>'net')::numeric,coalesce(p_payload->'lines',budget_boq_private.invoice_cash_preview(r.id,(p_payload->>'invoice_id')::bigint)->'lines'));
 elsif p_action='confirm_advance_cash' then perform budget_boq_private.confirm_advance_cash_basis(r.id,(p_payload->>'invoice_id')::bigint,p_payload->>'source_key',(p_payload->>'gross')::numeric);
 elsif p_action='record_receipt' then i:=budget_boq_private.record_receipt(r.id,(p_payload->>'invoice_id')::bigint,p_payload->>'ref',(p_payload->>'date')::date,p_payload->>'kind',(p_payload->>'amount')::numeric,p_payload->>'mode',p_payload->>'reason',coalesce(p_payload->'allocations','[]'));
 elsif p_action='record_advance_receipt' then i:=budget_boq_private.record_advance_receipt(r.id,(p_payload->>'invoice_id')::bigint,p_payload->>'ref',(p_payload->>'date')::date,(p_payload->>'amount')::numeric);
 else raise exception 'Unknown BOQ action';end if;
 return jsonb_build_object('ok',true,'id',i);
end$$;
commit;
