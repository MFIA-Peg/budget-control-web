begin;
-- Contract-level phase quantity distribution. This is NOT a department work plan,
-- invoice entitlement, or second contract price list.
create table budget_boq_private.po_phase_source(
 revision_id bigint primary key references budget_boq_private.revision(id),
 budget_id uuid not null references project_budget_live.budgets(id),
 edit_version integer not null default 1 check(edit_version>0)
);
create table budget_boq_private.po_phase_quantity(
 revision_id bigint not null references budget_boq_private.po_phase_source(revision_id),
 line_id bigint not null,
 phase_code text not null check(phase_code ~ '^P[0-9]{3}$'),
 quantity numeric(20,6) not null check(quantity>0),
 primary key(revision_id,line_id,phase_code),
 foreign key(revision_id,line_id) references budget_boq_private.line(revision_id,id)
);
alter table budget_boq_private.po_phase_source enable row level security;
alter table budget_boq_private.po_phase_quantity enable row level security;
revoke all on budget_boq_private.po_phase_source,budget_boq_private.po_phase_quantity from public,anon,authenticated,service_role;
create function public.project_budget_po_quantity_matrix(p_budget uuid) returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare b project_budget_live.budgets; lead_budget project_budget_live.budgets;c budget_boq_private.contract;r budget_boq_private.revision;src budget_boq_private.po_phase_source;lead_dep bigint;fin boolean;co uuid;po bigint;phase_rows jsonb;vat numeric;can_edit boolean;
begin
 perform budget_v2.require_operations_identity();perform project_budget_live.workflow_actor_session();
 if auth.uid() is null then raise exception 'Authentication required' using errcode='42501';end if;
 b:=budget_boq_private.require_budget(p_budget);co:=b.workflow_company_id;po:=coalesce(b.reference_order_id,b.source_order_id);
 fin:=workspace_org_private.shared_data_finance(co);
 if not(fin or workspace_org_private.shared_data_can(co,'customers','read')) then raise exception 'Client PO quantities require purchase order read permission' using errcode='42501';end if;
 if po is not null then select o.primary_department_id into lead_dep from budget_v2.orders o where o.id=po and o.project_id=b.reference_project_id and workspace_org_private.shared_project_order_company(o.id)=co;else lead_dep:=b.workflow_owner_department_id;end if;
 if lead_dep is null then raise exception 'Client PO primary department not found';end if;
 select * into c from budget_boq_private.contract x where x.company_id=co and x.project_id=b.reference_project_id and ((po is not null and x.order_id=po) or (po is null and x.preliminary_budget_id=p_budget));
 select * into r from budget_boq_private.revision x where x.contract_id=c.id and x.state in('draft','approved') order by (x.state='approved') desc,x.revision_no desc limit 1;
 select * into src from budget_boq_private.po_phase_source x where x.revision_id=r.id;
 if src.budget_id is not null then select * into lead_budget from project_budget_live.budgets x where x.id=src.budget_id;
 elsif b.workflow_owner_department_id=lead_dep then lead_budget:=b;
 else return jsonb_build_object('configured',false,'reason','Define the purchase order phases in the primary department budget first.');end if;
 if lead_budget.workflow_company_id is distinct from co or lead_budget.reference_project_id is distinct from b.reference_project_id or coalesce(lead_budget.reference_order_id,lead_budget.source_order_id) is distinct from po or lead_budget.workflow_owner_department_id is distinct from lead_dep or lead_budget.stage='archived' then raise exception 'PO phase definition is outside this purchase order' using errcode='42501';end if;
 phase_rows:=coalesce(lead_budget.document#>'{projectLifecycle,phases}','[]');
 if jsonb_array_length(phase_rows)=0 then return jsonb_build_object('configured',false,'reason','Define and save the execution phases first.');end if;
 vat:=nullif(lead_budget.document->>'projectVatRate','')::numeric;
 if vat is null or vat<0 or vat>100 then return jsonb_build_object('configured',false,'reason','Save the VAT rate in Budget Information first.');end if;
 can_edit:=lead_budget.id=p_budget and lead_budget.stage='draft' and (r.id is null or r.state='draft') and (fin or workspace_org_private.shared_data_can(co,'customers','edit'));
 return jsonb_build_object('configured',true,'can_edit',can_edit,'budget_version',lead_budget.version,'revision_id',r.id,'revision_version',r.edit_version,'matrix_version',coalesce(src.edit_version,0),'vat_rate',vat,'contract_value',r.value_before_vat,
 'phases',(select jsonb_agg(jsonb_build_object('code',p->>'code','name',p->>'name') order by ord) from jsonb_array_elements(phase_rows) with ordinality as t(p,ord)),
 'rows',coalesce((select jsonb_agg(jsonb_build_object('id',l.id,'line_ref',l.po_line_no,'item_code',l.item_code,'description',l.description,'unit',coalesce(l.unit,'LS'),'method',l.method,'quantity',coalesce(l.quantity,1),'item_rate',case when l.method='unit_rate' then coalesce(l.verified_rate,l.printed_rate) else l.amount end,'amount',l.amount,'phases',coalesce((select jsonb_object_agg(q.phase_code,q.quantity) from budget_boq_private.po_phase_quantity q where q.revision_id=r.id and q.line_id=l.id),'{}'::jsonb),'linked',exists(select 1 from budget_boq_private.allocation a where a.line_id=l.id) or exists(select 1 from budget_boq_private.work_item w where w.line_id=l.id) or exists(select 1 from budget_boq_private.bucket k where k.line_id=l.id)) order by l.id) from budget_boq_private.line l where l.revision_id=r.id),'[]'));
end$$;
create function public.project_budget_po_quantity_matrix_save(p_budget uuid,p_budget_version int,p_revision bigint,p_revision_version int,p_matrix_version int,p_rows jsonb) returns jsonb
language plpgsql security definer set search_path='' as $$
declare b project_budget_live.budgets;m jsonb;c budget_boq_private.contract;r budget_boq_private.revision;s budget_boq_private.po_phase_source;l budget_boq_private.line;po bigint;revv int;rid bigint;row jsonb;code text;v numeric;qty numeric;rate numeric;amt numeric;nr text;ic text;nm text;un text;line_key bigint;seen text[]:='{}';save_lines jsonb:='[]';entry jsonb;total numeric;phase_keys text[];result jsonb;oldrow jsonb;
begin
 perform budget_v2.require_operations_identity();perform project_budget_live.workflow_actor_session();
 if auth.uid() is null or jsonb_typeof(p_rows) is distinct from 'array' or jsonb_array_length(p_rows) not between 1 and 1000 or octet_length(p_rows::text)>2097152 then raise exception 'Invalid quantity matrix';end if;
 b:=budget_boq_private.require_budget(p_budget);perform 1 from project_budget_live.budgets where id=p_budget for update;
 m:=public.project_budget_po_quantity_matrix(p_budget);if not coalesce((m->>'can_edit')::boolean,false) or (m->>'budget_version')::int is distinct from p_budget_version then raise exception 'Save the primary budget phases or refresh the changed budget' using errcode='42501';end if;
 if (m->>'revision_id')::bigint is distinct from p_revision or (m->>'revision_version')::int is distinct from p_revision_version or (m->>'matrix_version')::int is distinct from p_matrix_version then raise exception 'Quantity matrix changed; refresh before saving';end if;
 po:=coalesce(b.reference_order_id,b.source_order_id);phase_keys:=array(select x->>'code' from jsonb_array_elements(m->'phases') x);
 if p_revision is null then result:=public.project_budget_boq_action('create_contract',po,p_budget,null,null,'{}');rid:=(result->>'revision_id')::bigint;revv:=(result->>'version')::int;
 else rid:=p_revision;revv:=p_revision_version;end if;
 r:=budget_boq_private.lock_revision(rid);if r.state<>'draft' or r.edit_version<>revv then raise exception 'Contract changed or approved';end if;
 select * into c from budget_boq_private.contract where id=r.contract_id;
 insert into budget_boq_private.po_phase_source(revision_id,budget_id) values(rid,p_budget) on conflict(revision_id) do nothing;
 select * into s from budget_boq_private.po_phase_source where revision_id=rid for update;
 if s.budget_id<>p_budget or (p_matrix_version<>0 and s.edit_version<>p_matrix_version) then raise exception 'PO phase source changed';end if;
 -- Validate the entire batch before writing; existing PO lines are never deleted by omission.
 for row in select value from jsonb_array_elements(p_rows) loop
  nr:=btrim(row->>'line_ref');ic:=btrim(coalesce(row->>'item_code',''));nm:=btrim(row->>'description');un:=btrim(row->>'unit');qty:=nullif(row->>'quantity','')::numeric;rate:=nullif(row->>'item_rate','')::numeric;
  if nr is null or length(nr) not between 1 and 64 or lower(nr)=any(seen) or nm is null or length(nm) not between 1 and 1000 or un is null or length(un) not between 1 and 32 or length(ic)>1000 or qty is null or rate is null or qty<=0 or qty>1e12 or rate<=0 or rate>=1e12 or round(qty,6)<>qty or round(rate,8)<>rate then raise exception 'Invalid or duplicate item number, quantity, unit or price';end if;
  seen:=array_append(seen,lower(nr));amt:=round(qty*rate,2);if amt<=0 or amt>1e12 then raise exception 'Invalid calculated line amount';end if;
  if jsonb_typeof(row->'phases') is distinct from 'object' then raise exception 'Invalid phase quantity object';end if;
  for code,entry in select key,value from jsonb_each(row->'phases') loop
   if not(code=any(phase_keys)) then raise exception 'Unknown execution phase: %',code;end if;
   v:=nullif(entry#>>'{}','')::numeric;
   if v is not null and (v<0 or v>qty or round(v,6)<>v) then raise exception 'Phase quantity exceeds ordered quantity or precision for item %',nr;end if;
  end loop;
  select * into l from budget_boq_private.line x where x.revision_id=rid and lower(x.po_line_no)=lower(nr);
  if l.id is not null then
   if l.po_line_no<>nr then raise exception 'Preserve the original item number';end if;
   if l.method<>'unit_rate' then
    if (l.description,coalesce(l.item_code,''),coalesce(l.unit,'LS'),1::numeric,l.amount) is distinct from (nm,ic,un,qty,rate) then raise exception 'Fixed amount item % must retain its existing contract values',nr;end if;
   elsif (l.description,coalesce(l.item_code,''),l.unit,l.quantity,coalesce(l.verified_rate,l.printed_rate)) is distinct from (nm,ic,un,qty,rate) then
    if exists(select 1 from budget_boq_private.allocation a where a.line_id=l.id) or exists(select 1 from budget_boq_private.bucket k where k.line_id=l.id) then raise exception 'Item % has an existing allocation or work plan; revise through contract controls',nr;end if;
    save_lines:=save_lines||jsonb_build_array(row||jsonb_build_object('method','unit_rate','line_ref',nr,'item_code',ic,'description',nm,'unit',un,'quantity',qty,'item_rate',rate));
   end if;
  else save_lines:=save_lines||jsonb_build_array(row||jsonb_build_object('method','unit_rate','line_ref',nr,'item_code',ic,'description',nm,'unit',un,'quantity',qty,'item_rate',rate));end if;
 end loop;
 delete from budget_boq_private.po_phase_quantity q using budget_boq_private.line l0 where q.line_id=l0.id and q.revision_id=rid and l0.po_line_no in(select btrim(value->>'line_ref') from jsonb_array_elements(p_rows)) and q.phase_code=any(phase_keys);
 if jsonb_array_length(save_lines)>0 then result:=public.project_budget_boq_action('save_lines',po,p_budget,rid,revv,jsonb_build_object('rows',save_lines));revv:=(result->>'version')::int;end if;
 for row in select value from jsonb_array_elements(p_rows) loop
  select l0.id into line_key from budget_boq_private.line l0 where l0.revision_id=rid and l0.po_line_no=btrim(row->>'line_ref');
  delete from budget_boq_private.po_phase_quantity q where q.revision_id=rid and q.line_id=line_key and q.phase_code=any(phase_keys);
  for code,entry in select key,value from jsonb_each(row->'phases') loop
   v:=nullif(entry#>>'{}','')::numeric;if v>0 then insert into budget_boq_private.po_phase_quantity(revision_id,line_id,phase_code,quantity) values(rid,line_key,code,v);end if;
  end loop;
 end loop;
 update budget_boq_private.po_phase_source set edit_version=edit_version+1 where revision_id=rid;
 insert into budget_boq_private.audit_event(revision_id,event_type,actor,detail) values(rid,'po_quantity_matrix_saved',auth.uid(),jsonb_build_object('source_budget',p_budget,'item_count',jsonb_array_length(p_rows)));
 return public.project_budget_po_quantity_matrix(p_budget);
end$$;
-- Prevent disappearance of a phase with stored ordered-quantity planning data.
create function budget_boq_private.protect_po_matrix_phases() returns trigger language plpgsql set search_path='' as $$
begin
 if old.document#>'{projectLifecycle,phases}' is not distinct from new.document#>'{projectLifecycle,phases}' and old.document->>'type' is not distinct from new.document->>'type' then return new;end if;
 if old.document->>'type' is distinct from new.document->>'type' and exists(select 1 from budget_boq_private.po_phase_source s join budget_boq_private.po_phase_quantity q on q.revision_id=s.revision_id where s.budget_id=new.id) then raise exception 'Clear planned PO quantities before changing the project type';end if;
 if exists(select 1 from budget_boq_private.po_phase_source s join budget_boq_private.po_phase_quantity q on q.revision_id=s.revision_id where s.budget_id=new.id and not exists(select 1 from jsonb_array_elements(coalesce(new.document#>'{projectLifecycle,phases}','[]')) p where p->>'code'=q.phase_code)) then raise exception 'Remove the planned PO quantity from this phase before deleting it';end if;
 return new;
end$$;
create trigger protect_po_matrix_phases before update of document on project_budget_live.budgets for each row execute function budget_boq_private.protect_po_matrix_phases();
create function budget_boq_private.protect_po_matrix_line() returns trigger language plpgsql set search_path='' as $$
begin
 if exists(select 1 from budget_boq_private.po_phase_quantity q where q.line_id=old.id and q.quantity>coalesce(new.quantity,1)) then raise exception 'Reduce the planned phase quantities before reducing ordered quantity';end if;
 return new;
end$$;
create trigger protect_po_matrix_line before update of quantity,method on budget_boq_private.line for each row execute function budget_boq_private.protect_po_matrix_line();
revoke all on function budget_boq_private.protect_po_matrix_line() from public,anon,authenticated,service_role;

revoke all on function budget_boq_private.protect_po_matrix_phases() from public,anon,authenticated,service_role;
revoke all on function public.project_budget_po_quantity_matrix(uuid),public.project_budget_po_quantity_matrix_save(uuid,int,bigint,int,int,jsonb) from public,anon,authenticated,service_role;
grant execute on function public.project_budget_po_quantity_matrix(uuid),public.project_budget_po_quantity_matrix_save(uuid,int,bigint,int,int,jsonb) to authenticated;
commit;
