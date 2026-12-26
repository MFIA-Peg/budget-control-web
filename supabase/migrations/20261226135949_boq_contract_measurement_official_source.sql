-- BOQ RELEASE CANDIDATE. No existing data backfill. Requires explicit release approval.
begin;
do $guard$ begin
 if to_regnamespace('budget_boq_private') is not null then raise exception 'Already installed or conflicting schema; stop';end if;
 if to_regnamespace('finance_boq_bridge_private') is null or to_regprocedure('finance_boq_bridge_private.fetch_source(text,bigint,bigint,text)') is null or to_regprocedure('finance_boq_bridge_private.require_mapping(bigint,boolean)') is null then raise exception 'Expected read-only bridge not found';end if;
 if to_regprocedure('public.project_budget_open(uuid)') is null or to_regprocedure('project_budget_live.workflow_actor_session()') is null or to_regprocedure('project_budget_live.validate_commercial_document(jsonb,boolean)') is null or to_regprocedure('project_budget_live.validate_invoice_pricing(jsonb)') is null then raise exception 'Expected baseline migration not found';end if;
end $guard$;

-- boq-core-v5-prototype.sql
-- Isolated relational prototype. NOT a production migration. No public RPCs or grants.
-- Existing application identities, company/order/budget references are reused.
create schema budget_boq_private;
revoke all on schema budget_boq_private from public,anon,authenticated;
create table budget_boq_private.contract (
 id bigint generated always as identity primary key,
 company_id uuid not null references pras_private.companies(id),
 project_id bigint not null references budget_v2.projects(id),
 order_id bigint references budget_v2.orders(id),
 preliminary_budget_id uuid references project_budget_live.budgets(id),
 check (num_nonnulls(order_id,preliminary_budget_id)=1)
);
create unique index contract_order_once on budget_boq_private.contract(order_id) where order_id is not null;
create unique index contract_trial_once on budget_boq_private.contract(preliminary_budget_id) where preliminary_budget_id is not null;
-- Derive the accountable department from the canonical client PO, not from an
-- arbitrary allocation or a duplicate project. Trial contracts use budget owner.
create view budget_boq_private.contract_departments as
select c.id contract_id,c.company_id,d.dep department_id,
 case when d.dep=coalesce(o.primary_department_id,b.workflow_owner_department_id) then 'lead' else 'participant' end responsibility
from budget_boq_private.contract c left join budget_v2.orders o on o.id=c.order_id
left join project_budget_live.budgets b on b.id=c.preliminary_budget_id
cross join lateral (select unnest(case when c.order_id is not null then project_budget_live.shared_depts(c.order_id) else array[b.workflow_owner_department_id] end) dep) d
join workspace_org_private.company_departments cd on cd.company_id=c.company_id and cd.shared_department_id=d.dep;
create table budget_boq_private.revision (
 id bigint generated always as identity primary key,
 contract_id bigint not null references budget_boq_private.contract(id),
 revision_no integer not null check(revision_no>0),
 value_before_vat numeric(18,2) not null check(value_before_vat>0 and value_before_vat<=1000000000000),
 state text not null default 'draft' check(state in ('draft','approved','superseded')),
 advance_mode text not null default 'none' check(advance_mode in ('none','included','recoverable')),
 advance_pct numeric(9,6) not null default 0 check(advance_pct between 0 and 100),
 recovery_pct numeric(9,6) not null default 0 check(recovery_pct between 0 and 100),
 approved_by uuid,approved_at timestamptz,
 unique(contract_id,revision_no),
 check((advance_mode='none' and advance_pct=0 and recovery_pct=0) or (advance_mode='included' and advance_pct>0 and recovery_pct=0) or (advance_mode='recoverable' and advance_pct>0 and recovery_pct>0)),
 check((state='draft' and approved_by is null and approved_at is null) or (state<>'draft' and approved_by is not null and approved_at is not null))
);
create unique index one_approved_revision on budget_boq_private.revision(contract_id) where state='approved';
create table budget_boq_private.line (
 id bigint generated always as identity primary key,
 revision_id bigint not null references budget_boq_private.revision(id),
 po_line_no text not null check(length(btrim(po_line_no)) between 1 and 64),
 item_code text, description text not null check(length(btrim(description)) between 1 and 1000),
 method text not null check(method in ('unit_rate','fixed','rounding')),
 unit text,quantity numeric(20,6),printed_rate numeric(20,8),verified_rate numeric(20,8),
 amount numeric(18,2) not null check(amount>0 and amount<=1000000000000),
 reconciliation_note text,
 unique(revision_id,po_line_no),unique(revision_id,id),
 check((method='unit_rate' and unit is not null and length(btrim(unit))>0 and quantity is not null and quantity>0 and printed_rate is not null and printed_rate>0 and (verified_rate is null or verified_rate>0)) or (method in ('fixed','rounding') and quantity is null and printed_rate is null and verified_rate is null)),
 check(method<>'rounding' or (amount<=0.05 and btrim(coalesce(reconciliation_note,''))<>''))
);
-- Revenue budgets are allocations of one line ceiling, not copies of the PO.
create table budget_boq_private.allocation (
 id bigint generated always as identity primary key,
 revision_id bigint not null,
 line_id bigint not null,
 department_id bigint not null references budget_v2.departments(id),
 amount numeric(18,2) not null check(amount>=0),advance_share numeric(18,2) not null default 0 check(advance_share>=0 and advance_share<=amount),
 unique(line_id,department_id),unique(revision_id,id),unique(revision_id,line_id,id),
 foreign key(revision_id,line_id) references budget_boq_private.line(revision_id,id)
);
-- The same line can be measured in different buckets (fabrication, erection, test).
-- Multiple departments in a single bucket share that bucket's physical ceiling.
create table budget_boq_private.bucket (
 id bigint generated always as identity primary key,revision_id bigint not null,line_id bigint not null,
 stage_key text not null check(length(btrim(stage_key)) between 1 and 100),
 quantity_limit numeric(20,6) not null check(quantity_limit>0),
 unique(line_id,stage_key),unique(revision_id,id),unique(revision_id,line_id,id),
 foreign key(revision_id,line_id) references budget_boq_private.line(revision_id,id)
);
create table budget_boq_private.budget_plan (
 revision_id bigint not null references budget_boq_private.revision(id),budget_id uuid not null references project_budget_live.budgets(id),department_id bigint not null references budget_v2.departments(id),
 state text not null default 'draft' check(state in ('draft','approved')),approved_by uuid,approved_at timestamptz,
 primary key(revision_id,budget_id),unique(revision_id,department_id),check((state='draft' and approved_by is null and approved_at is null) or (state='approved' and approved_by is not null and approved_at is not null))
);
create table budget_boq_private.work_item (
 id bigint generated always as identity primary key,revision_id bigint not null references budget_boq_private.revision(id),
 budget_id uuid not null references project_budget_live.budgets(id),
 phase_code text not null check(phase_code ~ '^P[0-9]{3}$'),line_ref text not null check(length(btrim(line_ref)) between 1 and 100),
 description text not null check(length(btrim(description)) between 1 and 1000),
 work_kind text not null check(work_kind in ('independent','continuation','new','cost_only')),
 line_id bigint,allocation_id bigint,bucket_id bigint,
 unit text not null check(length(btrim(unit)) between 1 and 32),quantity numeric(20,6) not null check(quantity>0),
 -- Multiply the work unit by this factor to obtain the original contract line unit.
 contract_unit_factor numeric(20,8) not null default 1 check(contract_unit_factor>0),conversion_reason text,
 predecessor_id bigint,predecessor_factor numeric(20,8) not null default 1 check(predecessor_factor>0),dependency_rule text,
 unique(budget_id,phase_code,line_ref),unique(revision_id,id),
 foreign key(revision_id,budget_id) references budget_boq_private.budget_plan(revision_id,budget_id),
 foreign key(revision_id,line_id,allocation_id) references budget_boq_private.allocation(revision_id,line_id,id),
 foreign key(revision_id,line_id,bucket_id) references budget_boq_private.bucket(revision_id,line_id,id),
 foreign key(revision_id,predecessor_id) references budget_boq_private.work_item(revision_id,id),
 check((work_kind='cost_only' and line_id is null and allocation_id is null and bucket_id is null) or (work_kind<>'cost_only' and line_id is not null and allocation_id is not null)),
 check((work_kind='continuation' and predecessor_id is not null and dependency_rule is not null and dependency_rule in ('strict','parallel')) or (work_kind<>'continuation' and predecessor_id is null and dependency_rule is null)),
 check(predecessor_id is distinct from id), check((contract_unit_factor=1 and predecessor_factor=1) or length(btrim(coalesce(conversion_reason,'')))>0)
);
create index work_item_alloc_idx on budget_boq_private.work_item(allocation_id);
create index work_item_bucket_idx on budget_boq_private.work_item(bucket_id);
create index work_item_pred_idx on budget_boq_private.work_item(predecessor_id,bucket_id);
create index work_item_budget_idx on budget_boq_private.work_item(budget_id,phase_code);
-- A mixed entitlement is represented by multiple non-overlapping components.
create table budget_boq_private.entitlement (
 id bigint generated always as identity primary key,revision_id bigint not null,work_item_id bigint not null,
 line_id bigint not null,allocation_id bigint not null,component_ref text not null check(length(btrim(component_ref)) between 1 and 100),
 basis text not null check(basis in ('fixed_amount','percentage','unit_rate','weighted_unit_rate')),
 release_rule text not null check(release_rule in ('progress','completion','quantity')),
 basis_pct numeric(9,6),cap numeric(18,2) not null check(cap>0),expected_invoice_date date,
 foreign key(revision_id,work_item_id) references budget_boq_private.work_item(revision_id,id),
 foreign key(revision_id,line_id,allocation_id) references budget_boq_private.allocation(revision_id,line_id,id),
 unique(work_item_id,component_ref),unique(revision_id,id),
 check((basis='fixed_amount' and basis_pct is null and release_rule in ('progress','completion')) or (basis='percentage' and basis_pct is not null and basis_pct>0 and basis_pct<=100 and release_rule in ('progress','completion')) or (basis='unit_rate' and basis_pct is null and release_rule='quantity') or (basis='weighted_unit_rate' and basis_pct is not null and basis_pct>0 and basis_pct<=100 and release_rule='quantity'))
);
create index ent_alloc_idx on budget_boq_private.entitlement(allocation_id);
-- A certificate is actual accepted execution, never the invoice or bank receipt.
create table budget_boq_private.certificate (
 id bigint generated always as identity primary key,revision_id bigint not null,work_item_id bigint not null,
 certificate_ref text not null check(length(btrim(certificate_ref)) between 1 and 120),certificate_date date not null,
 accepted_qty numeric(20,6) not null default 0 check(accepted_qty>=0),progress_pct numeric(9,6) not null default 0 check(progress_pct between 0 and 100),
 entered_by uuid not null,recorded_at timestamptz not null default clock_timestamp(),state text not null default 'pending' check(state in ('pending','approved','returned')),approved_by uuid,decided_at timestamptz,decision_reason text,
 check((state='pending' and approved_by is null and decided_at is null) or (state<>'pending' and approved_by is not null and decided_at is not null)),
 foreign key(revision_id,work_item_id) references budget_boq_private.work_item(revision_id,id),
 unique(work_item_id,certificate_ref),check(accepted_qty>0 or progress_pct>0)
);
create table budget_boq_private.measurement_reviewer (
 revision_id bigint not null,budget_id uuid not null,user_id uuid not null,granted_by uuid not null,granted_at timestamptz not null default clock_timestamp(),
 primary key(revision_id,budget_id,user_id),foreign key(revision_id,budget_id) references budget_boq_private.budget_plan(revision_id,budget_id)
);
create index certificate_item_date_idx on budget_boq_private.certificate(work_item_id,certificate_date,id);
-- References to external invoices, not a new invoicing system. Amounts are pre-VAT.
create table budget_boq_private.invoice_reference (
 id bigint generated always as identity primary key,revision_id bigint not null references budget_boq_private.revision(id),invoice_ref text not null check(length(btrim(invoice_ref)) between 1 and 120),
 invoice_date date not null,amount numeric(18,2) not null check(amount>0),advance_applied numeric(18,2) not null default 0 check(advance_applied between 0 and amount),
 recorded_by uuid not null,unique(revision_id,invoice_ref),unique(revision_id,id)
);
create table budget_boq_private.invoice_application (
 id bigint generated always as identity primary key,revision_id bigint not null,invoice_id bigint not null,entitlement_id bigint not null,amount numeric(18,2) not null check(amount>0),
 foreign key(revision_id,invoice_id) references budget_boq_private.invoice_reference(revision_id,id),foreign key(revision_id,entitlement_id) references budget_boq_private.entitlement(revision_id,id),unique(invoice_id,entitlement_id)
);
create index invoice_application_ent_idx on budget_boq_private.invoice_application(entitlement_id);
create table budget_boq_private.advance_invoice_reference (
 id bigint generated always as identity primary key,revision_id bigint not null references budget_boq_private.revision(id),invoice_ref text not null check(length(btrim(invoice_ref)) between 1 and 120),invoice_date date not null,amount numeric(18,2) not null check(amount>0),recorded_by uuid not null,unique(revision_id,invoice_ref),unique(revision_id,id)
);
create table budget_boq_private.advance_invoice_allocation (
 revision_id bigint not null,advance_invoice_id bigint not null,allocation_id bigint not null,amount numeric(18,2) not null check(amount>0),
 foreign key(revision_id,advance_invoice_id) references budget_boq_private.advance_invoice_reference(revision_id,id),foreign key(revision_id,allocation_id) references budget_boq_private.allocation(revision_id,id),primary key(advance_invoice_id,allocation_id)
);
create index advance_alloc_idx on budget_boq_private.advance_invoice_allocation(allocation_id);
create table budget_boq_private.invoice_recovery (
 revision_id bigint not null,invoice_id bigint not null,allocation_id bigint not null,amount numeric(18,2) not null check(amount>0),
 foreign key(revision_id,invoice_id) references budget_boq_private.invoice_reference(revision_id,id),foreign key(revision_id,allocation_id) references budget_boq_private.allocation(revision_id,id),primary key(invoice_id,allocation_id)
);
create index recovery_alloc_idx on budget_boq_private.invoice_recovery(allocation_id);
create table budget_boq_private.audit_event(id bigint generated always as identity primary key,revision_id bigint not null references budget_boq_private.revision(id),event_type text not null,actor uuid not null,created_at timestamptz not null default clock_timestamp(),detail jsonb not null default '{}');
create index audit_revision_idx on budget_boq_private.audit_event(revision_id,id);
-- Lock parent revision on writes. No direct grants even through RLS. The prototype
-- first exposes only internal, transaction-scoped functions; actual portal RPC
-- authorization and deployed migration are a separately tested step.
create function budget_boq_private.lock_revision(rid bigint) returns budget_boq_private.revision language plpgsql set search_path='' as $$
declare r budget_boq_private.revision;begin select * into r from budget_boq_private.revision where id=rid for update;if not found then raise exception 'Unknown contract revision';end if;return r;end$$;
create function budget_boq_private.plan_only() returns trigger language plpgsql set search_path='' as $$
declare r budget_boq_private.revision;rid bigint;begin rid:=case when tg_op='DELETE' then old.revision_id else new.revision_id end;r:=budget_boq_private.lock_revision(rid);if r.state<>'draft' then raise exception 'Approved contract baseline is locked';end if;if tg_op='UPDATE' and new.revision_id<>old.revision_id then raise exception 'Cannot move data between contract revisions';end if;return case when tg_op='DELETE' then old else new end;end$$;
do $$declare name text;begin foreach name in array array['line','allocation'] loop execute format('create trigger plan_only before insert or update or delete on budget_boq_private.%I for each row execute function budget_boq_private.plan_only()',name);end loop;end$$;
create function budget_boq_private.bucket_guard() returns trigger language plpgsql set search_path='' as $$
declare r budget_boq_private.revision;rid bigint;l budget_boq_private.line;begin rid:=case when tg_op='DELETE' then old.revision_id else new.revision_id end;r:=budget_boq_private.lock_revision(rid);if r.state='superseded' then raise exception 'Superseded baseline';end if;
 if tg_op<>'INSERT' and (r.state='approved' or exists(select 1 from budget_boq_private.work_item w where w.bucket_id=old.id)) then raise exception 'Used or approved measurement bucket is locked';end if;
 if tg_op<>'DELETE' then select * into l from budget_boq_private.line where id=new.line_id and revision_id=rid;if not found or l.method<>'unit_rate' or new.quantity_limit>l.quantity then raise exception 'Measurement bucket exceeds contractual quantity';end if;end if;
 return case when tg_op='DELETE' then old else new end;end$$;
create trigger bucket_guard before insert or update or delete on budget_boq_private.bucket for each row execute function budget_boq_private.bucket_guard();
create function budget_boq_private.department_plan_only() returns trigger language plpgsql set search_path='' as $$
declare r budget_boq_private.revision;rid bigint;bid uuid;wid bigint;b budget_boq_private.budget_plan;stage text;
begin rid:=case when tg_op='DELETE' then old.revision_id else new.revision_id end;r:=budget_boq_private.lock_revision(rid);if r.state='superseded' then raise exception 'Superseded contract baseline';end if;
 if tg_table_name='work_item' then bid:=case when tg_op='DELETE' then old.budget_id else new.budget_id end; if tg_op='UPDATE' and (new.budget_id<>old.budget_id or new.revision_id<>old.revision_id) then raise exception 'Cannot move work item between budgets';end if;
 else wid:=case when tg_op='DELETE' then old.work_item_id else new.work_item_id end;select w.budget_id into bid from budget_boq_private.work_item w where w.id=wid and w.revision_id=rid;if tg_op='UPDATE' and (new.work_item_id<>old.work_item_id or new.revision_id<>old.revision_id) then raise exception 'Cannot move entitlement between work items';end if;end if;
 select * into b from budget_boq_private.budget_plan where revision_id=rid and budget_id=bid for update;select p.stage into stage from project_budget_live.budgets p where id=bid;
 if not found or b.state is distinct from 'draft' or stage is distinct from 'draft' then raise exception 'Department plan is not editable';end if;
 return case when tg_op='DELETE' then old else new end;end$$;
create trigger work_plan_only before insert or update or delete on budget_boq_private.work_item for each row execute function budget_boq_private.department_plan_only();
create trigger entitlement_plan_only before insert or update or delete on budget_boq_private.entitlement for each row execute function budget_boq_private.department_plan_only();
-- Diagnostics: original PO amount is never overwritten by a rounded rate.
create view budget_boq_private.line_reconciliation as select l.*,case when l.method='unit_rate' then round(l.quantity*coalesce(l.verified_rate,l.printed_rate),2) else l.amount end calculated_amount,case when l.method='unit_rate' then l.amount-round(l.quantity*coalesce(l.verified_rate,l.printed_rate),2) else 0 end variance from budget_boq_private.line l;
-- Validate the whole draft once when promoting the financial baseline.
create function budget_boq_private.assert_contract(rid bigint) returns void language plpgsql set search_path='' as $$
declare r budget_boq_private.revision;c budget_boq_private.contract;begin
 r:=budget_boq_private.lock_revision(rid);select * into c from budget_boq_private.contract where id=r.contract_id;
 if c.order_id is not null and not exists(select 1 from budget_v2.orders o where o.id=c.order_id and o.project_id=c.project_id and workspace_org_private.shared_project_order_company(o.id)=c.company_id) then raise exception 'Client PO outside contract company/project';end if;
 if c.preliminary_budget_id is not null and not exists(select 1 from project_budget_live.budgets b where b.id=c.preliminary_budget_id and b.workflow_company_id=c.company_id and b.reference_order_id is null and b.source_order_id is null and b.reference_project_id=c.project_id) then raise exception 'Invalid preliminary budget';end if;
 if (select coalesce(sum(amount),0) from budget_boq_private.line where revision_id=rid)<>r.value_before_vat then raise exception 'PO line totals do not reconcile to contract value';end if;
 if exists(select 1 from budget_boq_private.line_reconciliation where revision_id=rid and variance<>0) then raise exception 'Confirm precise customer unit rates before contract approval';end if;
 if exists(select 1 from budget_boq_private.line l left join lateral(select coalesce(sum(a.amount),0) total from budget_boq_private.allocation a where a.line_id=l.id) a on true where l.revision_id=rid and a.total<>l.amount) then raise exception 'All contract line revenue must be allocated exactly once';end if;
 if (select count(*) from budget_boq_private.contract_departments d where d.contract_id=c.id and d.responsibility='lead')<>1 then raise exception 'Client PO requires exactly one authorized lead department';end if;
 if exists(select 1 from budget_boq_private.allocation a where a.revision_id=rid and not exists(select 1 from budget_boq_private.contract_departments d where d.contract_id=c.id and d.department_id=a.department_id)) then raise exception 'Revenue allocation outside registered contract participants';end if;
 if (select coalesce(sum(advance_share),0) from budget_boq_private.allocation where revision_id=rid)<>round(r.value_before_vat*r.advance_pct/100,2) then raise exception 'Advance allocation does not reconcile';end if;
end$$;
create function budget_boq_private.assert_department_plan(rid bigint,bid uuid) returns void language plpgsql set search_path='' as $$
declare r budget_boq_private.revision;c budget_boq_private.contract;plan budget_boq_private.budget_plan;begin
 r:=budget_boq_private.lock_revision(rid);select * into c from budget_boq_private.contract where id=r.contract_id;
 select * into plan from budget_boq_private.budget_plan where revision_id=rid and budget_id=bid;if not found then raise exception 'Unknown department plan';end if;
 if not exists(select 1 from budget_boq_private.contract_departments d where d.contract_id=c.id and d.department_id=plan.department_id) or not exists(select 1 from project_budget_live.budgets b where b.id=bid and b.workflow_company_id=c.company_id and b.workflow_owner_department_id=plan.department_id and b.reference_project_id=c.project_id and coalesce(b.reference_order_id,b.source_order_id) is not distinct from c.order_id and (c.order_id is not null or c.preliminary_budget_id=bid)) then raise exception 'Department plan outside contract scope';end if;
 if exists(select 1 from budget_boq_private.bucket k join budget_boq_private.line l on l.id=k.line_id where k.revision_id=rid and (l.method<>'unit_rate' or k.quantity_limit>l.quantity)) then raise exception 'Measurement bucket exceeds contractual quantity';end if;
 if exists(select 1 from budget_boq_private.work_item w join project_budget_live.budgets b on b.id=w.budget_id left join budget_boq_private.allocation a on a.id=w.allocation_id left join budget_boq_private.line l on l.id=w.line_id where w.revision_id=rid and w.budget_id=bid and (b.workflow_company_id is distinct from c.company_id or b.reference_project_id is distinct from c.project_id or coalesce(b.reference_order_id,b.source_order_id) is distinct from c.order_id or (c.order_id is null and c.preliminary_budget_id is distinct from bid) or not exists(select 1 from jsonb_array_elements(coalesce(b.document#>'{projectLifecycle,phases}','[]')) p where p->>'code'=w.phase_code) or (w.allocation_id is not null and a.department_id is distinct from b.workflow_owner_department_id) or (l.method='unit_rate' and w.bucket_id is null) or (l.method='unit_rate' and w.unit<>l.unit and btrim(coalesce(w.conversion_reason,''))=''))) then raise exception 'Invalid phase, PO, company, allocation or measurement unit';end if;
 if exists(select 1 from budget_boq_private.bucket k join lateral (select coalesce(sum(w.quantity*w.contract_unit_factor),0) planned from budget_boq_private.work_item w join budget_boq_private.budget_plan bp on bp.revision_id=w.revision_id and bp.budget_id=w.budget_id where w.bucket_id=k.id and (w.budget_id=bid or bp.state='approved')) x on true where k.revision_id=rid and x.planned>k.quantity_limit) then raise exception 'Planned stage quantities exceed contractual quantity';end if;
 if exists(select 1 from budget_boq_private.work_item w join budget_boq_private.work_item p on p.id=w.predecessor_id where w.revision_id=rid and w.budget_id=bid and (w.revision_id<>p.revision_id or w.line_id is distinct from p.line_id or (w.bucket_id is not null and w.bucket_id=p.bucket_id) or w.quantity>p.quantity*w.predecessor_factor)) then raise exception 'Invalid continuation relationship';end if;
 if exists(select 1 from budget_boq_private.work_item w join budget_boq_private.work_item p on p.id=w.predecessor_id join budget_boq_private.budget_plan prior on prior.revision_id=p.revision_id and prior.budget_id=p.budget_id where w.revision_id=rid and w.budget_id=bid and p.budget_id<>bid and w.dependency_rule='strict' and prior.state<>'approved') then raise exception 'Approve the linked predecessor department plan before its continuation';end if;
 if exists(with recursive path(id,next_id,seen,cycle) as (select w.id,w.predecessor_id,array[w.id],false from budget_boq_private.work_item w where revision_id=rid and budget_id=bid union all select p.id,p.predecessor_id,path.seen||p.id,p.id=any(path.seen) from path join budget_boq_private.work_item p on p.id=path.next_id where not path.cycle) select 1 from path where cycle) then raise exception 'Circular execution dependency';end if;
 if exists(select 1 from budget_boq_private.entitlement e join budget_boq_private.work_item w on w.id=e.work_item_id join budget_boq_private.allocation a on a.id=e.allocation_id join budget_boq_private.line l on l.id=e.line_id where e.revision_id=rid and w.budget_id=bid and (w.allocation_id is distinct from e.allocation_id or w.line_id is distinct from e.line_id or (e.basis='percentage' and e.cap<>round(a.amount*e.basis_pct/100,2)) or (e.release_rule='quantity' and (l.method<>'unit_rate' or e.cap<>round(w.quantity*w.contract_unit_factor*coalesce(l.verified_rate,l.printed_rate)*coalesce(e.basis_pct/100,1),2))))) then raise exception 'Entitlement basis or amount does not match the contract';end if;
 if exists(select 1 from budget_boq_private.allocation a left join lateral(select coalesce(sum(e.cap),0) total from budget_boq_private.entitlement e join budget_boq_private.work_item w on w.id=e.work_item_id where e.allocation_id=a.id and w.budget_id=bid) e on true where a.revision_id=rid and a.department_id=plan.department_id and e.total<>a.amount-(case when r.advance_mode='included' then a.advance_share else 0 end)) then raise exception 'Billing entitlements do not reconcile to the department revenue allocation';end if;
end$$;
create function budget_boq_private.approve_contract(rid bigint) returns void language plpgsql set search_path='' as $$
declare r budget_boq_private.revision;c budget_boq_private.contract;begin r:=budget_boq_private.lock_revision(rid);select * into c from budget_boq_private.contract where id=r.contract_id;
 if not workspace_org_private.shared_data_finance(c.company_id) or auth.uid() is null then raise exception 'Finance Manager required' using errcode='42501';end if;
 if r.state<>'draft' then raise exception 'Revision is not draft';end if;
 perform budget_boq_private.assert_contract(rid);
 update budget_boq_private.revision set state='approved',approved_by=auth.uid(),approved_at=clock_timestamp() where id=rid;
 insert into budget_boq_private.audit_event(revision_id,event_type,actor) values(rid,'baseline_approved',auth.uid());end$$;
create function budget_boq_private.approve_department_plan(rid bigint,bid uuid) returns void language plpgsql set search_path='' as $$
declare r budget_boq_private.revision;c budget_boq_private.contract;b budget_boq_private.budget_plan;begin r:=budget_boq_private.lock_revision(rid);select * into c from budget_boq_private.contract where id=r.contract_id;
 if r.state<>'approved' or not workspace_org_private.shared_data_finance(c.company_id) or auth.uid() is null then raise exception 'Finance approval and approved contract required' using errcode='42501';end if;
 select * into b from budget_boq_private.budget_plan where revision_id=rid and budget_id=bid for update;if not found or b.state<>'draft' then raise exception 'Department plan is not draft';end if;
 -- The complete existing budget must independently pass its normal workflow. This prototype checks, never changes the budget stage.
 if not exists(select 1 from project_budget_live.budgets p where p.id=bid and p.stage='approved') then raise exception 'Approve the department budget through its existing workflow';end if;
 perform budget_boq_private.assert_department_plan(rid,bid);
 update budget_boq_private.budget_plan set state='approved',approved_by=auth.uid(),approved_at=clock_timestamp() where revision_id=rid and budget_id=bid;
 insert into budget_boq_private.audit_event(revision_id,event_type,actor,detail) values(rid,'department_plan_approved',auth.uid(),jsonb_build_object('budget_id',bid));
end$$;
create function budget_boq_private.gate_budget_workflow() returns trigger language plpgsql set search_path='' as $$
declare p budget_boq_private.budget_plan;begin
 if old.stage is not distinct from new.stage then return new;end if;
 if new.stage not in ('submitted','approved') then return new;end if;
 if exists(select 1 from budget_boq_private.budget_plan bp0 join budget_boq_private.revision r on r.id=bp0.revision_id where bp0.budget_id=new.id and r.state='draft') then raise exception 'Approve the contract BOQ before submitting this budget';end if;
 for p in select bp.* from budget_boq_private.budget_plan bp join budget_boq_private.revision r on r.id=bp.revision_id where bp.budget_id=new.id and r.state='approved' loop
  if new.stage='submitted' then perform budget_boq_private.assert_department_plan(p.revision_id,new.id);
  elsif new.stage='approved' and p.state='draft' then perform budget_boq_private.approve_department_plan(p.revision_id,new.id);end if;
 end loop;return new;
end$$;
create index budget_plan_budget_idx on budget_boq_private.budget_plan(budget_id,revision_id);
create trigger boq_gate_budget_workflow after update of stage on project_budget_live.budgets for each row execute function budget_boq_private.gate_budget_workflow();
create function budget_boq_private.grant_measurement_reviewer(rid bigint,bid uuid,person uuid) returns void language plpgsql set search_path='' as $$
declare r budget_boq_private.revision;c budget_boq_private.contract;begin r:=budget_boq_private.lock_revision(rid);select * into c from budget_boq_private.contract where id=r.contract_id;
 if auth.uid() is null or not workspace_org_private.shared_data_finance(c.company_id) then raise exception 'Finance Manager required' using errcode='42501';end if;
 if not workspace_org_private.shared_data_member_company(c.company_id,person) or not exists(select 1 from budget_boq_private.budget_plan p where p.revision_id=rid and p.budget_id=bid) then raise exception 'Reviewer must be an active company user for this budget' using errcode='42501';end if;
 insert into budget_boq_private.measurement_reviewer values(rid,bid,person,auth.uid(),clock_timestamp()) on conflict do nothing;
 insert into budget_boq_private.audit_event(revision_id,event_type,actor,detail) values(rid,'measurement_reviewer_granted',auth.uid(),jsonb_build_object('budget_id',bid,'reviewer',person));end$$;
-- Earned amount follows cumulative certified quantity/progress. Round once on
-- cumulative value rather than each certificate to avoid penny drift.
create view budget_boq_private.earned as
 select e.id entitlement_id,e.revision_id,e.cap,case e.release_rule when 'quantity' then least(e.cap,round(coalesce(x.qty,0)*w.contract_unit_factor*coalesce(l.verified_rate,l.printed_rate)*coalesce(e.basis_pct/100,1),2)) when 'completion' then case when coalesce(x.progress,0)>=100 then e.cap else 0 end else round(e.cap*coalesce(x.progress,0)/100,2) end earned
 from budget_boq_private.entitlement e join budget_boq_private.work_item w on w.id=e.work_item_id join budget_boq_private.line l on l.id=e.line_id left join lateral(select sum(s.accepted_qty) qty,sum(s.progress_pct) progress from budget_boq_private.certificate s where s.work_item_id=w.id and s.state='approved') x on true;
-- Submitter records the customer evidence; a technical reviewer approves it.
create function budget_boq_private.submit_certificate(rid bigint,wid bigint,ref text,dt date,qty numeric,pct numeric) returns bigint language plpgsql set search_path='' as $$
declare r budget_boq_private.revision;c budget_boq_private.contract;w budget_boq_private.work_item;b budget_boq_private.budget_plan;newid bigint;begin
 r:=budget_boq_private.lock_revision(rid);select * into c from budget_boq_private.contract where id=r.contract_id;select * into w from budget_boq_private.work_item where id=wid and revision_id=rid;if not found then raise exception 'Unknown work item';end if;select * into b from budget_boq_private.budget_plan where revision_id=rid and budget_id=w.budget_id;
 if r.state<>'approved' or b.state is distinct from 'approved' then raise exception 'Approve this department budget and contract first';end if;
 if auth.uid() is null or not (workspace_org_private.shared_data_finance(c.company_id) or project_budget_live.workflow_role_allowed(c.company_id,b.department_id,'entry','add') or project_budget_live.workflow_role_allowed(c.company_id,b.department_id,'entry','edit')) then raise exception 'Measurement entry permission required' using errcode='42501';end if;
 if qty is null or pct is null or qty<>round(qty,6) or pct<>round(pct,6) or qty<0 or qty>w.quantity or pct<0 or pct>100 or (qty=0 and pct=0) then raise exception 'Invalid certification';end if;
 insert into budget_boq_private.certificate(revision_id,work_item_id,certificate_ref,certificate_date,accepted_qty,progress_pct,entered_by) values(rid,wid,lower(btrim(ref)),dt,qty,pct,auth.uid()) returning id into newid;
 insert into budget_boq_private.audit_event(revision_id,event_type,actor,detail) values(rid,'certificate_submitted',auth.uid(),jsonb_build_object('certificate_id',newid));return newid;end$$;
create function budget_boq_private.approve_certificate(rid bigint,certificate_id bigint) returns void language plpgsql set search_path='' as $$
declare r budget_boq_private.revision;c budget_boq_private.contract;w budget_boq_private.work_item;b budget_boq_private.budget_plan;s budget_boq_private.certificate;k budget_boq_private.bucket;total numeric;progress numeric;available numeric;used numeric;qty numeric;pct numeric;wid bigint;dt date;solo boolean;begin
 r:=budget_boq_private.lock_revision(rid);select * into c from budget_boq_private.contract where id=r.contract_id;select * into s from budget_boq_private.certificate where id=certificate_id and revision_id=rid for update;if not found then raise exception 'Unknown certificate';end if;wid:=s.work_item_id;dt:=s.certificate_date;qty:=s.accepted_qty;pct:=s.progress_pct;
 select * into w from budget_boq_private.work_item where id=wid and revision_id=rid;select * into b from budget_boq_private.budget_plan where revision_id=rid and budget_id=w.budget_id;
 solo:=workspace_org_private.finance_solo_allowed(c.company_id,auth.uid());
 if r.state<>'approved' or b.state is distinct from 'approved' or s.state<>'pending' then raise exception 'Measurement is not awaiting approval';end if;
 if auth.uid() is null or not (solo or project_budget_live.workflow_role_allowed(c.company_id,b.department_id,'reviewer','review') or exists(select 1 from budget_boq_private.measurement_reviewer m where m.revision_id=rid and m.budget_id=b.budget_id and m.user_id=auth.uid() and workspace_org_private.shared_data_member_company(c.company_id,auth.uid()))) or (s.entered_by=auth.uid() and not solo) then raise exception 'Independent technical reviewer required' using errcode='42501';end if;
 if qty is null or pct is null or qty<>round(qty,6) or pct<>round(pct,6) or qty<0 or pct<0 or pct>100 or (qty=0 and pct=0) then raise exception 'Invalid certification';end if;
 select coalesce(sum(accepted_qty),0),coalesce(sum(progress_pct),0) into total,progress from budget_boq_private.certificate where work_item_id=wid and state='approved';
 if total+qty>w.quantity or progress+pct>100 then raise exception 'Certified quantity or progress exceeds work item';end if;
 if w.bucket_id is not null then select * into k from budget_boq_private.bucket where id=w.bucket_id;
 select coalesce(sum(s1.accepted_qty*i.contract_unit_factor),0) into used from budget_boq_private.certificate s1 join budget_boq_private.work_item i on i.id=s1.work_item_id where i.bucket_id=k.id and s1.state='approved';
 if used+qty*w.contract_unit_factor>k.quantity_limit then raise exception 'Measurement bucket exceeds contractual quantity';end if;end if;
 if w.dependency_rule='strict' then select coalesce(sum(accepted_qty),0)*w.predecessor_factor into available from budget_boq_private.certificate where work_item_id=w.predecessor_id and certificate_date<=dt and state='approved';
 -- Same downstream bucket shares a predecessor, distinct downstream stages do not consume it twice.
 select coalesce(sum(s1.accepted_qty/i.predecessor_factor),0) into used from budget_boq_private.certificate s1 join budget_boq_private.work_item i on i.id=s1.work_item_id where i.predecessor_id=w.predecessor_id and ((w.bucket_id is not null and i.bucket_id=w.bucket_id) or (w.bucket_id is null and i.bucket_id is null and i.budget_id=w.budget_id and i.phase_code=w.phase_code)) and i.dependency_rule='strict' and s1.state='approved';
 if (used+qty/w.predecessor_factor)>available/w.predecessor_factor then raise exception 'Continuation exceeds certified predecessor quantity';end if;
 if pct>0 and qty=0 and progress+pct>(select greatest(coalesce(sum(pc.progress_pct),0),100*coalesce(sum(pc.accepted_qty),0)/p.quantity) from budget_boq_private.work_item p left join budget_boq_private.certificate pc on pc.work_item_id=p.id and pc.state='approved' and pc.certificate_date<=dt where p.id=w.predecessor_id group by p.quantity) then raise exception 'Continuation progress exceeds certified predecessor progress';end if;end if;
 update budget_boq_private.certificate set state='approved',approved_by=auth.uid(),decided_at=clock_timestamp() where id=s.id;
 insert into budget_boq_private.audit_event(revision_id,event_type,actor,detail) values(rid,'certificate_approved',auth.uid(),jsonb_build_object('certificate_id',s.id));end$$;
create function budget_boq_private.return_certificate(rid bigint,certificate_id bigint,reason text) returns void language plpgsql set search_path='' as $$
declare r budget_boq_private.revision;c budget_boq_private.contract;w budget_boq_private.work_item;b budget_boq_private.budget_plan;s budget_boq_private.certificate;solo boolean;begin
 r:=budget_boq_private.lock_revision(rid);select * into c from budget_boq_private.contract where id=r.contract_id;select * into s from budget_boq_private.certificate where id=certificate_id and revision_id=rid for update;if not found or s.state<>'pending' then raise exception 'Measurement is not awaiting review';end if;
 select * into w from budget_boq_private.work_item where id=s.work_item_id;select * into b from budget_boq_private.budget_plan where revision_id=rid and budget_id=w.budget_id;solo:=workspace_org_private.finance_solo_allowed(c.company_id,auth.uid());
 if auth.uid() is null or length(btrim(coalesce(reason,''))) not between 1 and 500 or not (solo or project_budget_live.workflow_role_allowed(c.company_id,b.department_id,'reviewer','review') or exists(select 1 from budget_boq_private.measurement_reviewer m where m.revision_id=rid and m.budget_id=b.budget_id and m.user_id=auth.uid() and workspace_org_private.shared_data_member_company(c.company_id,auth.uid()))) or (s.entered_by=auth.uid() and not solo) then raise exception 'Independent technical reviewer and reason required' using errcode='42501';end if;
 update budget_boq_private.certificate set state='returned',approved_by=auth.uid(),decided_at=clock_timestamp(),decision_reason=btrim(reason) where id=s.id;
 insert into budget_boq_private.audit_event(revision_id,event_type,actor,detail) values(rid,'certificate_returned',auth.uid(),jsonb_build_object('certificate_id',s.id,'reason',btrim(reason)));end$$;
-- Advance invoices may be split, but each amount is explicitly allocated to
-- the CFO's approved line/department share. No department recovers another's advance.
create function budget_boq_private.record_advance_lines(rid bigint,ref text,dt date,lines jsonb) returns bigint language plpgsql set search_path='' as $$
declare r budget_boq_private.revision;c budget_boq_private.contract;used numeric;newid bigint;x jsonb;aid bigint;v numeric;total numeric:=0;ceiling numeric;seen bigint[]:='{}';begin
 r:=budget_boq_private.lock_revision(rid);select * into c from budget_boq_private.contract where id=r.contract_id;
 if not workspace_org_private.shared_data_finance(c.company_id) or auth.uid() is null then raise exception 'Finance Manager required' using errcode='42501';end if;
 if r.state<>'approved' or r.advance_mode='none' or jsonb_typeof(lines) is distinct from 'array' or jsonb_array_length(lines) not between 1 and 500 then raise exception 'Advance is not permitted';end if;
 if exists(select 1 from budget_boq_private.invoice_reference i where i.revision_id=rid and lower(i.invoice_ref)=lower(btrim(ref))) then raise exception 'Duplicate invoice reference';end if;
 for x in select value from jsonb_array_elements(lines) loop aid:=(x->>'allocation_id')::bigint;v:=(x->>'amount')::numeric;if aid is null or v is null or v<=0 or v<>round(v,2) or aid=any(seen) then raise exception 'Invalid or duplicate advance allocation';end if;seen:=array_append(seen,aid);
 select a.advance_share into ceiling from budget_boq_private.allocation a where a.id=aid and a.revision_id=rid;if not found then raise exception 'Unknown advance allocation';end if;
 select coalesce(sum(a.amount),0) into used from budget_boq_private.advance_invoice_allocation a where a.allocation_id=aid;if used+v>ceiling then raise exception 'Advance exceeds approved department share';end if;total:=total+v;end loop;
 insert into budget_boq_private.advance_invoice_reference(revision_id,invoice_ref,invoice_date,amount,recorded_by) values(rid,lower(btrim(ref)),dt,total,auth.uid()) returning id into newid;
 for x in select value from jsonb_array_elements(lines) loop insert into budget_boq_private.advance_invoice_allocation values(rid,newid,(x->>'allocation_id')::bigint,(x->>'amount')::numeric);end loop;
 insert into budget_boq_private.audit_event(revision_id,event_type,actor,detail) values(rid,'advance_invoice_linked',auth.uid(),jsonb_build_object('invoice_id',newid));return newid;end$$;
-- Convenience for a single full remaining advance; partial advances use the explicit line method.
create function budget_boq_private.record_advance(rid bigint,ref text,dt date,amount numeric) returns bigint language plpgsql set search_path='' as $$
declare r budget_boq_private.revision;lines jsonb;remaining numeric;begin r:=budget_boq_private.lock_revision(rid);
 select coalesce(sum(x.remain),0),jsonb_agg(jsonb_build_object('allocation_id',x.id,'amount',x.remain) order by x.id) filter(where x.remain>0) into remaining,lines from (select a.id,a.advance_share-coalesce((select sum(v.amount) from budget_boq_private.advance_invoice_allocation v where v.allocation_id=a.id),0) remain from budget_boq_private.allocation a where a.revision_id=rid) x;
 if amount is null or amount<=0 or amount<>remaining then raise exception 'Amount exceeds or does not equal the full remaining advance; use explicit allocations for partial advance';end if;
 return budget_boq_private.record_advance_lines(rid,ref,dt,lines);end$$;
-- One atomic invoice link applies one or more distinct entitlement amounts.
-- No official invoice issued, no collection/ERP entry, no bank action.
create function budget_boq_private.record_invoice_link(rid bigint,ref text,dt date,lines jsonb) returns bigint language plpgsql set search_path='' as $$
declare r budget_boq_private.revision;c budget_boq_private.contract;newid bigint;x jsonb;e bigint;v numeric;total numeric:=0;earned_to_date numeric;already numeric;advance_total numeric;recovered numeric;rec numeric:=0;part numeric;groups record;recoveries jsonb:='[]';seen bigint[]:='{}';begin
 r:=budget_boq_private.lock_revision(rid);select * into c from budget_boq_private.contract where id=r.contract_id;
 if not workspace_org_private.shared_data_finance(c.company_id) or auth.uid() is null then raise exception 'Finance Manager required' using errcode='42501';end if;
 if r.state<>'approved' or jsonb_typeof(lines) is distinct from 'array' or jsonb_array_length(lines) not between 1 and 500 then raise exception 'Invalid invoice allocation';end if;
 if exists(select 1 from budget_boq_private.advance_invoice_reference a where a.revision_id=rid and lower(a.invoice_ref)=lower(btrim(ref))) then raise exception 'Duplicate invoice reference';end if;
 for x in select value from jsonb_array_elements(lines) loop
 e:=(x->>'entitlement_id')::bigint;v:=(x->>'amount')::numeric;if e is null or v is null or v<=0 or v<>round(v,2) or e=any(seen) then raise exception 'Invalid or duplicate invoice entitlement';end if;seen:=array_append(seen,e);
 select case ent.release_rule when 'quantity' then least(ent.cap,round(coalesce(z.qty,0)*w.contract_unit_factor*coalesce(l.verified_rate,l.printed_rate)*coalesce(ent.basis_pct/100,1),2)) when 'completion' then case when coalesce(z.progress,0)>=100 then ent.cap else 0 end else round(ent.cap*coalesce(z.progress,0)/100,2) end into earned_to_date from budget_boq_private.entitlement ent join budget_boq_private.work_item w on w.id=ent.work_item_id join budget_boq_private.line l on l.id=ent.line_id left join lateral(select sum(s.accepted_qty) qty,sum(s.progress_pct) progress from budget_boq_private.certificate s where s.work_item_id=w.id and s.certificate_date<=dt and s.state='approved') z on true where ent.id=e and ent.revision_id=rid;if not found then raise exception 'Unknown entitlement for this contract';end if;
 select coalesce(sum(a.amount),0) into already from budget_boq_private.invoice_application a where a.entitlement_id=e;
 if already+v>earned_to_date then raise exception 'Invoice exceeds certified earned value';end if;total:=total+v;
 end loop;
 if r.advance_mode='recoverable' then
  for groups in select e.allocation_id,sum((j.value->>'amount')::numeric) group_amount from jsonb_array_elements(lines) j join budget_boq_private.entitlement e on e.id=(j.value->>'entitlement_id')::bigint group by e.allocation_id loop
   select coalesce(sum(a.amount),0) into advance_total from budget_boq_private.advance_invoice_allocation a join budget_boq_private.advance_invoice_reference ai on ai.id=a.advance_invoice_id where a.allocation_id=groups.allocation_id and ai.invoice_date<=dt;
   select coalesce(sum(i.amount),0) into recovered from budget_boq_private.invoice_recovery i where i.allocation_id=groups.allocation_id;
   part:=least(greatest(advance_total-recovered,0),round(groups.group_amount*r.recovery_pct/100,2));rec:=rec+part;
   if part>0 then recoveries:=recoveries||jsonb_build_array(jsonb_build_object('allocation_id',groups.allocation_id,'amount',part));end if;
  end loop;
 end if;
 insert into budget_boq_private.invoice_reference(revision_id,invoice_ref,invoice_date,amount,advance_applied,recorded_by) values(rid,lower(btrim(ref)),dt,total,rec,auth.uid()) returning id into newid;
 for x in select value from jsonb_array_elements(lines) loop insert into budget_boq_private.invoice_application(revision_id,invoice_id,entitlement_id,amount) values(rid,newid,(x->>'entitlement_id')::bigint,(x->>'amount')::numeric);end loop;
 for x in select value from jsonb_array_elements(recoveries) loop insert into budget_boq_private.invoice_recovery values(rid,newid,(x->>'allocation_id')::bigint,(x->>'amount')::numeric);end loop;
 insert into budget_boq_private.audit_event(revision_id,event_type,actor,detail) values(rid,'invoice_linked',auth.uid(),jsonb_build_object('invoice_id',newid));return newid;end$$;
-- No exposure to the browser or service API yet.
do $$declare t text;begin foreach t in array array['contract','revision','line','allocation','bucket','budget_plan','work_item','entitlement','certificate','measurement_reviewer','invoice_reference','invoice_application','advance_invoice_reference','advance_invoice_allocation','invoice_recovery','audit_event'] loop execute format('alter table budget_boq_private.%I enable row level security',t);end loop;end$$;
revoke all on all tables in schema budget_boq_private from public,anon,authenticated;
revoke all on all sequences in schema budget_boq_private from public,anon,authenticated;
revoke all on all functions in schema budget_boq_private from public,anon,authenticated;

-- boq-receipts-prototype.sql
-- Receipt source references and exact proportional/manual allocations. Candidate only.
-- Retain authoritative invoice numbers; the portal never creates an official invoice here.
create table budget_boq_private.invoice_cash_basis (
 invoice_id bigint primary key references budget_boq_private.invoice_reference(id),revision_id bigint not null,source_invoice_key text not null,source_gross_incl_vat numeric(18,2) not null check(source_gross_incl_vat>0),source_regular_net numeric(18,2) not null check(source_regular_net>=0),confirmed_by uuid not null,confirmed_at timestamptz not null default clock_timestamp(),
 unique(revision_id,source_invoice_key),foreign key(revision_id,invoice_id) references budget_boq_private.invoice_reference(revision_id,id)
);
create table budget_boq_private.invoice_cash_line (
 application_id bigint primary key references budget_boq_private.invoice_application(id),invoice_id bigint not null references budget_boq_private.invoice_cash_basis(invoice_id),department_id bigint not null references budget_v2.departments(id),
 gross_before_vat numeric(18,2) not null check(gross_before_vat>0),vat numeric(18,2) not null check(vat>=0),retention numeric(18,2) not null check(retention>=0),retention_vat numeric(18,2) not null default 0 check(retention_vat>=0),advance_before_vat numeric(18,2) not null check(advance_before_vat>=0),advance_vat numeric(18,2) not null check(advance_vat>=0),
 net_regular numeric(18,2) generated always as (gross_before_vat+vat-retention-retention_vat-advance_before_vat-advance_vat) stored,
 check(retention+advance_before_vat<=gross_before_vat),check(retention_vat+advance_vat<=vat)
);
create index cash_line_invoice_idx on budget_boq_private.invoice_cash_line(invoice_id,application_id);
create table budget_boq_private.receipt (
 id bigint generated always as identity primary key,revision_id bigint not null references budget_boq_private.revision(id),invoice_id bigint not null references budget_boq_private.invoice_cash_basis(invoice_id),source_receipt_key text not null check(length(btrim(source_receipt_key)) between 1 and 120),receipt_date date not null,kind text not null check(kind in ('regular','retention')),amount_incl_vat numeric(18,2) not null check(amount_incl_vat>0),allocation_mode text not null check(allocation_mode in ('proportional','manual')),reason text,recorded_by uuid not null,recorded_at timestamptz not null default clock_timestamp(),unique(revision_id,source_receipt_key),check(allocation_mode<>'manual' or length(btrim(coalesce(reason,''))) between 1 and 500)
);
create table budget_boq_private.receipt_allocation (
 receipt_id bigint not null references budget_boq_private.receipt(id),application_id bigint not null references budget_boq_private.invoice_cash_line(application_id),amount_incl_vat numeric(18,2) not null check(amount_incl_vat>0),primary key(receipt_id,application_id)
);
create index receipt_alloc_application_idx on budget_boq_private.receipt_allocation(application_id);
-- Finance explicitly reconciles the recorded source invoice totals/line details.
-- Input line values are supplied from the official invoice, never used to replace the contract cap.
create function budget_boq_private.confirm_invoice_cash_basis(rid bigint,iid bigint,source_key text,source_gross numeric,source_net numeric,lines jsonb) returns void language plpgsql set search_path='' as $$
declare r budget_boq_private.revision;c budget_boq_private.contract;i budget_boq_private.invoice_reference;a budget_boq_private.invoice_application;w budget_boq_private.work_item;bp budget_boq_private.budget_plan;x jsonb;aid bigint;seen bigint[]:='{}';v numeric;h numeric;hv numeric;adv numeric;av numeric;g_total numeric:=0;n_total numeric:=0;adv_total numeric:=0;
begin r:=budget_boq_private.lock_revision(rid);select * into c from budget_boq_private.contract where id=r.contract_id;
 if auth.uid() is null or not workspace_org_private.shared_data_finance(c.company_id) then raise exception 'Finance Manager required' using errcode='42501';end if;
 select * into i from budget_boq_private.invoice_reference where id=iid and revision_id=rid;if not found then raise exception 'Unknown invoice reference';end if;
 if r.state<>'approved' or jsonb_typeof(lines) is distinct from 'array' or jsonb_array_length(lines) not between 1 and 500 or source_gross is null or source_net is null or source_gross<>round(source_gross,2) or source_net<>round(source_net,2) then raise exception 'Invalid source invoice totals';end if;
 if length(btrim(coalesce(source_key,''))) not between 1 and 120 or exists(select 1 from budget_boq_private.advance_cash_basis ac where ac.revision_id=rid and ac.source_invoice_key=lower(btrim(source_key))) then raise exception 'Duplicate or invalid source invoice reference';end if;
 insert into budget_boq_private.invoice_cash_basis(invoice_id,revision_id,source_invoice_key,source_gross_incl_vat,source_regular_net,confirmed_by) values(iid,rid,lower(btrim(source_key)),source_gross,source_net,auth.uid());
 for x in select value from jsonb_array_elements(lines) loop
  aid:=(x->>'application_id')::bigint;v:=(x->>'vat')::numeric;h:=(x->>'retention')::numeric;hv:=coalesce((x->>'retention_vat')::numeric,0);adv:=(x->>'advance_before_vat')::numeric;av:=(x->>'advance_vat')::numeric;
  if aid is null or aid=any(seen) or v is null or h is null or adv is null or av is null or v<0 or h<0 or hv<0 or adv<0 or av<0 or v<>round(v,2) or h<>round(h,2) or hv<>round(hv,2) or adv<>round(adv,2) or av<>round(av,2) then raise exception 'Invalid invoice line cash amounts';end if;seen:=array_append(seen,aid);
  select * into a from budget_boq_private.invoice_application where id=aid and invoice_id=iid and revision_id=rid;if not found then raise exception 'Application is outside the invoice';end if;
  select w0.* into w from budget_boq_private.entitlement e join budget_boq_private.work_item w0 on w0.id=e.work_item_id where e.id=a.entitlement_id;select * into bp from budget_boq_private.budget_plan p where p.revision_id=rid and p.budget_id=w.budget_id;
  insert into budget_boq_private.invoice_cash_line(application_id,invoice_id,department_id,gross_before_vat,vat,retention,retention_vat,advance_before_vat,advance_vat) values(aid,iid,bp.department_id,a.amount,v,h,hv,adv,av);
  g_total:=g_total+a.amount+v;n_total:=n_total+a.amount+v-h-hv-adv-av;adv_total:=adv_total+adv;
 end loop;
 if exists(select 1 from budget_boq_private.invoice_application x0 where x0.invoice_id=iid and not x0.id=any(seen)) or g_total<>source_gross or n_total<>source_net or adv_total<>i.advance_applied then raise exception 'Invoice cash details do not reconcile to the linked source invoice and advance';end if;
 if exists(select 1 from budget_boq_private.invoice_application ia join budget_boq_private.entitlement e on e.id=ia.entitlement_id join budget_boq_private.invoice_cash_line l on l.application_id=ia.id where ia.invoice_id=iid group by e.allocation_id having sum(l.advance_before_vat) is distinct from coalesce((select rec.amount from budget_boq_private.invoice_recovery rec where rec.invoice_id=iid and rec.allocation_id=e.allocation_id),0)) then raise exception 'Advance recovery does not match the department allocation';end if;
 insert into budget_boq_private.audit_event(revision_id,event_type,actor,detail) values(rid,'invoice_cash_basis_confirmed',auth.uid(),jsonb_build_object('invoice_id',iid,'source',source_key));end$$;
-- Use the approved departmental budget commercial terms for the invoice cash preview.
-- Source gross/net must still match exactly; unresolved rounding remains visible rather than invented.
create function budget_boq_private.invoice_cash_preview(rid bigint,iid bigint) returns jsonb language plpgsql stable set search_path='' as $$
declare r budget_boq_private.revision;c budget_boq_private.contract;i budget_boq_private.invoice_reference;result jsonb;begin
 select * into r from budget_boq_private.revision where id=rid;select * into c from budget_boq_private.contract where id=r.contract_id;select * into i from budget_boq_private.invoice_reference where id=iid and revision_id=rid;
 if not found or not workspace_org_private.shared_data_finance(c.company_id) then raise exception 'Finance Manager required' using errcode='42501';end if;
 if exists(select 1 from budget_boq_private.invoice_application a join budget_boq_private.entitlement e on e.id=a.entitlement_id join budget_boq_private.work_item w on w.id=e.work_item_id join project_budget_live.budgets b on b.id=w.budget_id where a.invoice_id=iid and (nullif(b.document->>'projectVatRate','') is null or nullif(b.document->>'retentionPct','') is null)) then raise exception 'Complete approved commercial VAT and retention terms';end if;
 with base as (select a.id application_id,a.amount,e.allocation_id,coalesce((select rec.amount from budget_boq_private.invoice_recovery rec where rec.invoice_id=iid and rec.allocation_id=e.allocation_id),0) recovery, (b.document->>'projectVatRate')::numeric vat_rate,(b.document->>'retentionPct')::numeric retention_rate from budget_boq_private.invoice_application a join budget_boq_private.entitlement e on e.id=a.entitlement_id join budget_boq_private.work_item w on w.id=e.work_item_id join project_budget_live.budgets b on b.id=w.budget_id where a.invoice_id=iid), split as (select *,recovery*amount/sum(amount) over(partition by allocation_id) exact,floor(recovery*amount/sum(amount) over(partition by allocation_id)*100)/100 base_recovery from base), rank as (select *,row_number() over(partition by allocation_id order by exact-base_recovery desc,application_id) rn,round((recovery-sum(base_recovery) over(partition by allocation_id))*100)::int cents from split), calc as (select application_id,amount,round(amount*vat_rate/100,2) vat,round(amount*retention_rate/100,2) retention,base_recovery+case when rn<=cents then 0.01 else 0 end advance_before_vat,vat_rate from rank), final as (select *,round(advance_before_vat*vat_rate/100,2) advance_vat from calc)
 select jsonb_build_object('gross',coalesce(sum(amount+vat),0),'net',coalesce(sum(amount+vat-retention-advance_before_vat-advance_vat),0),'lines',coalesce(jsonb_agg(jsonb_build_object('application_id',application_id,'vat',vat,'retention',retention,'advance_before_vat',advance_before_vat,'advance_vat',advance_vat) order by application_id),'[]')) into result from final;
 return result;end$$;
-- Cent-exact proportional split across remaining invoice line balances. Manual split requires documented reason, exact reconciliation, and remaining-balance checks.
create function budget_boq_private.record_receipt(rid bigint,iid bigint,ref text,dt date,p_kind text,amt numeric,mode text,reason text,manual jsonb default '[]') returns bigint language plpgsql set search_path='' as $$
declare r budget_boq_private.revision;c budget_boq_private.contract;i budget_boq_private.invoice_reference;newid bigint;x jsonb;aid bigint;v numeric;left_amount numeric;total numeric:=0;seen bigint[]:='{}';computed jsonb;begin
 r:=budget_boq_private.lock_revision(rid);select * into c from budget_boq_private.contract where id=r.contract_id;
 if auth.uid() is null or not workspace_org_private.shared_data_finance(c.company_id) then raise exception 'Finance Manager required' using errcode='42501';end if;
 select * into i from budget_boq_private.invoice_reference where id=iid and revision_id=rid;if not found or not exists(select 1 from budget_boq_private.invoice_cash_basis b where b.invoice_id=iid) or dt<i.invoice_date then raise exception 'Confirm the source invoice and enter its actual receipt date';end if;
 if r.state<>'approved' or amt is null or amt<=0 or amt<>round(amt,2) or p_kind not in ('regular','retention') or mode not in ('proportional','manual') then raise exception 'Invalid receipt';end if;
 if exists(select 1 from budget_boq_private.advance_receipt ar where ar.revision_id=rid and ar.source_receipt_key=lower(btrim(ref))) then raise exception 'Duplicate source receipt reference';end if;
 if mode='proportional' then
  with remaining as (select l.application_id,case when p_kind='regular' then l.net_regular else l.retention+l.retention_vat end-coalesce((select sum(a.amount_incl_vat) from budget_boq_private.receipt_allocation a join budget_boq_private.receipt rr on rr.id=a.receipt_id where a.application_id=l.application_id and rr.kind=p_kind),0) avail from budget_boq_private.invoice_cash_line l where l.invoice_id=iid), pool as (select sum(avail) avail from remaining), split as (select remaining.application_id,remaining.avail,amt*remaining.avail/nullif(pool.avail,0) exact,floor(amt*remaining.avail/nullif(pool.avail,0)*100)/100 base from remaining cross join pool where remaining.avail>0), ranked as (select *,row_number() over(order by exact-base desc,application_id) rn,round((amt-sum(base) over())*100)::int cents from split)
  select coalesce(jsonb_agg(jsonb_build_object('application_id',application_id,'amount',base+case when rn<=cents then 0.01 else 0 end) order by application_id) filter(where base+case when rn<=cents then 0.01 else 0 end>0),'[]') into computed from ranked;
 else if length(btrim(coalesce(reason,''))) not between 1 and 500 or jsonb_typeof(manual) is distinct from 'array' then raise exception 'Manual allocation requires a reason and item amounts';end if;computed:=manual;end if;
 for x in select value from jsonb_array_elements(computed) loop aid:=(x->>'application_id')::bigint;v:=(x->>'amount')::numeric;if aid is null or v is null or v<=0 or v<>round(v,2) or aid=any(seen) then raise exception 'Invalid receipt allocation';end if;seen:=array_append(seen,aid);
  select (case when p_kind='regular' then l.net_regular else l.retention+l.retention_vat end)-coalesce((select sum(a.amount_incl_vat) from budget_boq_private.receipt_allocation a join budget_boq_private.receipt rr on rr.id=a.receipt_id where a.application_id=l.application_id and rr.kind=p_kind),0) into left_amount from budget_boq_private.invoice_cash_line l where l.invoice_id=iid and l.application_id=aid;
  if not found or v>left_amount then raise exception 'Receipt exceeds remaining invoice line';end if;total:=total+v;
 end loop;if total<>amt then raise exception 'Receipt does not reconcile to invoice allocations';end if;
 insert into budget_boq_private.receipt(revision_id,invoice_id,source_receipt_key,receipt_date,kind,amount_incl_vat,allocation_mode,reason,recorded_by) values(rid,iid,lower(btrim(ref)),dt,p_kind,amt,mode,reason,auth.uid()) returning id into newid;
 for x in select value from jsonb_array_elements(computed) loop insert into budget_boq_private.receipt_allocation values(newid,(x->>'application_id')::bigint,(x->>'amount')::numeric);end loop;
 insert into budget_boq_private.audit_event(revision_id,event_type,actor,detail) values(rid,'receipt_reference_allocated',auth.uid(),jsonb_build_object('receipt_id',newid,'mode',mode));return newid;end$$;
create view budget_boq_private.department_receipts as select r.revision_id,r.id receipt_id,r.source_receipt_key,r.receipt_date,r.kind,l.department_id,sum(a.amount_incl_vat) actual_cash_incl_vat from budget_boq_private.receipt r join budget_boq_private.receipt_allocation a on a.receipt_id=r.id join budget_boq_private.invoice_cash_line l on l.application_id=a.application_id group by r.revision_id,r.id,r.source_receipt_key,r.receipt_date,r.kind,l.department_id;
-- Advance invoice source confirmation and actual cash receipts. Advance receipt
-- cash is not counted as regular invoice collection or new earned revenue.
create table budget_boq_private.advance_cash_basis (
 advance_invoice_id bigint primary key references budget_boq_private.advance_invoice_reference(id),revision_id bigint not null,source_invoice_key text not null,source_gross_incl_vat numeric(18,2) not null check(source_gross_incl_vat>0),confirmed_by uuid not null,unique(revision_id,source_invoice_key),foreign key(revision_id,advance_invoice_id) references budget_boq_private.advance_invoice_reference(revision_id,id)
);
create table budget_boq_private.advance_cash_line (
 advance_invoice_id bigint not null references budget_boq_private.advance_cash_basis(advance_invoice_id),allocation_id bigint not null references budget_boq_private.allocation(id),before_vat numeric(18,2) not null check(before_vat>0),vat numeric(18,2) not null check(vat>=0),gross numeric(18,2) generated always as (before_vat+vat) stored,primary key(advance_invoice_id,allocation_id)
);
create table budget_boq_private.advance_receipt (
 id bigint generated always as identity primary key,revision_id bigint not null references budget_boq_private.revision(id),advance_invoice_id bigint not null references budget_boq_private.advance_cash_basis(advance_invoice_id),source_receipt_key text not null,receipt_date date not null,amount_incl_vat numeric(18,2) not null check(amount_incl_vat>0),recorded_by uuid not null,unique(revision_id,source_receipt_key)
);
create table budget_boq_private.advance_receipt_allocation (receipt_id bigint not null references budget_boq_private.advance_receipt(id),allocation_id bigint not null references budget_boq_private.allocation(id),amount_incl_vat numeric(18,2) not null check(amount_incl_vat>0),primary key(receipt_id,allocation_id));
create function budget_boq_private.confirm_advance_cash_basis(rid bigint,iid bigint,source_key text,source_gross numeric) returns void language plpgsql set search_path='' as $$
declare r budget_boq_private.revision;c budget_boq_private.contract;i budget_boq_private.advance_invoice_reference;vat_total numeric;begin
 r:=budget_boq_private.lock_revision(rid);select * into c from budget_boq_private.contract where id=r.contract_id;if auth.uid() is null or not workspace_org_private.shared_data_finance(c.company_id) then raise exception 'Finance Manager required' using errcode='42501';end if;
 select * into i from budget_boq_private.advance_invoice_reference where id=iid and revision_id=rid;if not found or source_gross is null or source_gross<i.amount or source_gross<>round(source_gross,2) or length(btrim(coalesce(source_key,''))) not between 1 and 120 then raise exception 'Invalid advance source invoice';end if;
 if exists(select 1 from budget_boq_private.invoice_cash_basis x where x.revision_id=rid and x.source_invoice_key=lower(btrim(source_key))) then raise exception 'Source invoice already linked';end if;
 vat_total:=source_gross-i.amount;insert into budget_boq_private.advance_cash_basis values(iid,rid,lower(btrim(source_key)),source_gross,auth.uid());
 insert into budget_boq_private.advance_cash_line(advance_invoice_id,allocation_id,before_vat,vat)
 select iid,allocation_id,amount,base+case when rn<=cents then 0.01 else 0 end from (select a.allocation_id,a.amount,floor(vat_total*a.amount/i.amount*100)/100 base,row_number() over(order by vat_total*a.amount/i.amount-floor(vat_total*a.amount/i.amount*100)/100 desc,a.allocation_id) rn,round((vat_total-sum(floor(vat_total*a.amount/i.amount*100)/100) over())*100)::int cents from budget_boq_private.advance_invoice_allocation a where a.advance_invoice_id=iid) x;
 insert into budget_boq_private.audit_event(revision_id,event_type,actor,detail) values(rid,'advance_cash_basis_confirmed',auth.uid(),jsonb_build_object('advance_invoice_id',iid));end$$;
create function budget_boq_private.record_advance_receipt(rid bigint,iid bigint,ref text,dt date,amt numeric) returns bigint language plpgsql set search_path='' as $$
declare r budget_boq_private.revision;c budget_boq_private.contract;i budget_boq_private.advance_invoice_reference;newid bigint;available numeric;begin r:=budget_boq_private.lock_revision(rid);select * into c from budget_boq_private.contract where id=r.contract_id;if auth.uid() is null or not workspace_org_private.shared_data_finance(c.company_id) then raise exception 'Finance Manager required' using errcode='42501';end if;
 select * into i from budget_boq_private.advance_invoice_reference where id=iid and revision_id=rid;if not found or not exists(select 1 from budget_boq_private.advance_cash_basis b where b.advance_invoice_id=iid) or dt<i.invoice_date or amt is null or amt<=0 or amt<>round(amt,2) then raise exception 'Invalid advance receipt';end if;
 if exists(select 1 from budget_boq_private.receipt r0 where r0.revision_id=rid and r0.source_receipt_key=lower(btrim(ref))) then raise exception 'Duplicate source receipt reference';end if;
 select sum(l.gross-coalesce((select sum(a.amount_incl_vat) from budget_boq_private.advance_receipt_allocation a join budget_boq_private.advance_receipt ar on ar.id=a.receipt_id where a.allocation_id=l.allocation_id and ar.advance_invoice_id=iid),0)) into available from budget_boq_private.advance_cash_line l where l.advance_invoice_id=iid;
 if amt>available then raise exception 'Advance receipt exceeds source invoice balance';end if;
 insert into budget_boq_private.advance_receipt(revision_id,advance_invoice_id,source_receipt_key,receipt_date,amount_incl_vat,recorded_by) values(rid,iid,lower(btrim(ref)),dt,amt,auth.uid()) returning id into newid;
 insert into budget_boq_private.advance_receipt_allocation select newid,allocation_id,base+case when rn<=cents then 0.01 else 0 end from (select allocation_id,base,row_number() over(order by exact-base desc,allocation_id) rn,round((amt-sum(base) over())*100)::int cents from (select allocation_id,amt*remain/available exact,floor(amt*remain/available*100)/100 base from (select l.allocation_id,l.gross-coalesce((select sum(a.amount_incl_vat) from budget_boq_private.advance_receipt_allocation a join budget_boq_private.advance_receipt ar on ar.id=a.receipt_id where a.allocation_id=l.allocation_id and ar.advance_invoice_id=iid and ar.id<>newid),0) remain from budget_boq_private.advance_cash_line l where l.advance_invoice_id=iid) rr where remain>0) sp) ranked where base+case when rn<=cents then 0.01 else 0 end>0;
 insert into budget_boq_private.audit_event(revision_id,event_type,actor,detail) values(rid,'advance_receipt_allocated',auth.uid(),jsonb_build_object('receipt_id',newid));return newid;end$$;
create view budget_boq_private.department_advance_receipts as select r.revision_id,r.id receipt_id,r.source_receipt_key,r.receipt_date,'advance'::text kind,a.department_id,sum(x.amount_incl_vat) actual_cash_incl_vat from budget_boq_private.advance_receipt r join budget_boq_private.advance_receipt_allocation x on x.receipt_id=r.id join budget_boq_private.allocation a on a.id=x.allocation_id group by r.revision_id,r.id,r.source_receipt_key,r.receipt_date,a.department_id;
-- One canonical official source ID may never be attached to two budget
-- contracts, revisions or both advance and regular applications, even concurrently.
create table budget_boq_private.official_invoice_identity(
 source_invoice_key text primary key,source_kind text not null check(source_kind in ('regular','advance')),
 linked_id bigint not null,revision_id bigint not null references budget_boq_private.revision(id),
 unique(source_kind,linked_id)
);
create function budget_boq_private.claim_official_invoice_identity() returns trigger language plpgsql set search_path='' as $$
begin
 if new.source_invoice_key<>lower(btrim(new.source_invoice_key)) or length(new.source_invoice_key) not between 1 and 120 then raise exception 'Canonical source invoice identifier required';end if;
 if tg_op='UPDATE' then if new.source_invoice_key<>old.source_invoice_key or new.revision_id<>old.revision_id then raise exception 'Official invoice identity is immutable';end if;return new;end if;
 if tg_table_name='invoice_cash_basis' then insert into budget_boq_private.official_invoice_identity values(new.source_invoice_key,'regular',new.invoice_id,new.revision_id);
 else insert into budget_boq_private.official_invoice_identity values(new.source_invoice_key,'advance',new.advance_invoice_id,new.revision_id);end if;
 return new;
end$$;
create trigger claim_invoice_identity before insert or update on budget_boq_private.invoice_cash_basis for each row execute function budget_boq_private.claim_official_invoice_identity();
create trigger claim_advance_identity before insert or update on budget_boq_private.advance_cash_basis for each row execute function budget_boq_private.claim_official_invoice_identity();
alter table budget_boq_private.official_invoice_identity enable row level security;

alter table budget_boq_private.advance_cash_basis enable row level security;alter table budget_boq_private.advance_cash_line enable row level security;alter table budget_boq_private.advance_receipt enable row level security;alter table budget_boq_private.advance_receipt_allocation enable row level security;
alter table budget_boq_private.invoice_cash_basis enable row level security;alter table budget_boq_private.invoice_cash_line enable row level security;alter table budget_boq_private.receipt enable row level security;alter table budget_boq_private.receipt_allocation enable row level security;
revoke all on all functions in schema budget_boq_private from public,anon,authenticated;revoke all on all tables in schema budget_boq_private from public,anon,authenticated;revoke all on all sequences in schema budget_boq_private from public,anon,authenticated;

-- boq-portal-rpc-prototype.sql
-- Candidate portal integration. Load after boq-core-v5-prototype.sql in isolated DB only.
alter table budget_boq_private.revision add column edit_version integer not null default 1 check(edit_version>0);
alter table budget_boq_private.budget_plan add column edit_version integer not null default 1 check(edit_version>0);
create function budget_boq_private.require_budget(p_budget uuid) returns project_budget_live.budgets language plpgsql set search_path='' as $$
declare b project_budget_live.budgets;begin perform public.project_budget_open(p_budget);select * into b from project_budget_live.budgets where id=p_budget;if not found or b.stage='archived' then raise exception 'Budget is not available' using errcode='42501';end if;return b;end$$;
create function budget_boq_private.require_plan_edit(p_revision bigint,p_budget uuid,p_version integer) returns budget_boq_private.budget_plan language plpgsql set search_path='' as $$
declare b project_budget_live.budgets; r budget_boq_private.revision;c budget_boq_private.contract; bp budget_boq_private.budget_plan;begin
 b:=budget_boq_private.require_budget(p_budget);r:=budget_boq_private.lock_revision(p_revision);select * into c from budget_boq_private.contract where id=r.contract_id;
 if r.state='superseded' or b.stage<>'draft' or b.workflow_company_id is distinct from c.company_id or b.reference_project_id is distinct from c.project_id or coalesce(b.reference_order_id,b.source_order_id) is distinct from c.order_id or (c.order_id is null and c.preliminary_budget_id is distinct from p_budget) or not exists(select 1 from budget_boq_private.contract_departments d where d.contract_id=c.id and d.department_id=b.workflow_owner_department_id) or not (workspace_org_private.shared_data_finance(c.company_id) or project_budget_live.workflow_role_allowed(c.company_id,b.workflow_owner_department_id,'entry','add') or project_budget_live.workflow_role_allowed(c.company_id,b.workflow_owner_department_id,'entry','edit')) then raise exception 'Budget plan edit permission required' using errcode='42501';end if;
 select * into bp from budget_boq_private.budget_plan p where p.revision_id=p_revision and p.budget_id=p_budget for update;
 if not found then if p_version is distinct from 0 then raise exception 'Budget plan version conflict';end if;insert into budget_boq_private.budget_plan(revision_id,budget_id,department_id) values(p_revision,p_budget,b.workflow_owner_department_id) returning * into bp;
 elsif bp.state<>'draft' or bp.edit_version is distinct from p_version then raise exception 'Budget plan version conflict or locked';end if;return bp;end$$;
-- Single read, no eager load in general portal/catalog. Filter child budgets by exact authorized budget.
create function public.project_budget_boq_workspace(p_order bigint default null,p_budget uuid default null) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare c budget_boq_private.contract;r budget_boq_private.revision;b project_budget_live.budgets;co uuid;finance boolean:=false;shared_read boolean:=false;bid_limited uuid;dep bigint;
begin perform budget_v2.require_operations_identity();perform project_budget_live.workflow_actor_session();
 if p_budget is not null then b:=budget_boq_private.require_budget(p_budget);co:=b.workflow_company_id;dep:=b.workflow_owner_department_id;if p_order is not null and p_order is distinct from coalesce(b.reference_order_id,b.source_order_id) then raise exception 'Mismatched budget and client PO' using errcode='42501';end if;p_order:=coalesce(b.reference_order_id,b.source_order_id);
 else if p_order is null then raise exception 'Select client PO or budget';end if;co:=workspace_org_private.shared_project_order_company(p_order);end if;
 finance:=workspace_org_private.shared_data_finance(co);shared_read:=workspace_org_private.shared_data_can(co,'customers','read');
 if p_budget is null and not (finance or shared_read) then raise exception 'Contract BOQ read permission required' using errcode='42501';end if;
 if not finance and p_budget is not null then bid_limited:=p_budget;end if;
 select * into c from budget_boq_private.contract where company_id=co and ((p_order is not null and order_id=p_order) or (p_order is null and preliminary_budget_id=p_budget));
 if not found then return jsonb_build_object('configured',false,'can_manage_contract',finance or workspace_org_private.shared_data_can(co,'customers',case when p_order is null then 'add' else 'edit' end),'can_allocate',finance,'is_finance',finance,'order_id',p_order);end if;
 select * into r from budget_boq_private.revision where contract_id=c.id and state in ('draft','approved') order by (state='approved') desc,revision_no desc limit 1;
 if not found then raise exception 'No contract revision';end if;
 return jsonb_build_object('configured',true,'company_id',co,'can_manage_contract',finance or workspace_org_private.shared_data_can(co,'customers','edit'),'can_allocate',finance,'is_finance',finance,'can_edit_plan',p_budget is not null and b.stage='draft' and (finance or project_budget_live.workflow_role_allowed(co,dep,'entry','add') or project_budget_live.workflow_role_allowed(co,dep,'entry','edit')),'can_measure_entry',p_budget is not null and b.stage='approved' and (finance or project_budget_live.workflow_role_allowed(co,dep,'entry','add') or project_budget_live.workflow_role_allowed(co,dep,'entry','edit')),'can_measure_review',finance or (p_budget is not null and (project_budget_live.workflow_role_allowed(co,dep,'reviewer','review') or exists(select 1 from budget_boq_private.measurement_reviewer m where m.revision_id=r.id and m.budget_id=p_budget and m.user_id=auth.uid()))),'order_id',p_order,'contract_id',c.id,'revision',case when finance or shared_read then to_jsonb(r) else jsonb_build_object('id',r.id,'state',r.state,'revision_no',r.revision_no) end,
 'plans',coalesce((select jsonb_agg(to_jsonb(p) order by p.department_id) from budget_boq_private.budget_plan p where p.revision_id=r.id and (finance or p.budget_id=bid_limited)),'[]'),
 'departments',coalesce((select jsonb_agg(jsonb_build_object('department_id',d.department_id,'name',b2.name,'responsibility',d.responsibility) order by d.responsibility,b2.name) from budget_boq_private.contract_departments d join budget_v2.departments b2 on b2.id=d.department_id where d.contract_id=c.id),'[]'),
 'lines',coalesce((select jsonb_agg(case when finance or shared_read then to_jsonb(l) else jsonb_build_object('id',l.id,'po_line_no',l.po_line_no,'item_code',l.item_code,'description',l.description,'unit',l.unit,'method',l.method) end order by l.id) from budget_boq_private.line_reconciliation l where l.revision_id=r.id and (finance or shared_read or exists(select 1 from budget_boq_private.allocation a where a.line_id=l.id and a.department_id=dep))),'[]'),
 'allocations',coalesce((select jsonb_agg(to_jsonb(a) order by a.line_id,a.department_id) from budget_boq_private.allocation a where a.revision_id=r.id and (finance or a.department_id=dep)),'[]'),
 'buckets',coalesce((select jsonb_agg(to_jsonb(k) order by k.line_id,k.stage_key) from budget_boq_private.bucket k where k.revision_id=r.id and (finance or exists(select 1 from budget_boq_private.allocation a where a.line_id=k.line_id and a.department_id=dep))),'[]'),
 'work_items',coalesce((select jsonb_agg(to_jsonb(w)||jsonb_build_object('certified_qty',coalesce((select sum(s.accepted_qty) from budget_boq_private.certificate s where s.work_item_id=w.id and s.state='approved'),0),'pending_qty',coalesce((select sum(s.accepted_qty) from budget_boq_private.certificate s where s.work_item_id=w.id and s.state='pending'),0)) order by w.phase_code,w.id) from budget_boq_private.work_item w where w.revision_id=r.id and (finance or w.budget_id=bid_limited)),'[]'),
 'entitlements',coalesce((select jsonb_agg(to_jsonb(e)||jsonb_build_object('earned',z.earned,'invoiced',coalesce((select sum(i.amount) from budget_boq_private.invoice_application i where i.entitlement_id=e.id),0)) order by e.id) from budget_boq_private.entitlement e join budget_boq_private.earned z on z.entitlement_id=e.id join budget_boq_private.work_item w on w.id=e.work_item_id where e.revision_id=r.id and (finance or w.budget_id=bid_limited)),'[]'),
 'certificates','[]'::jsonb,'invoice_links','[]'::jsonb,'advance_links','[]'::jsonb);
end$$;
-- Hardened action dispatcher: all writes go through existing company and budget roles,
-- never trust company/actor supplied by the caller, and lock the revision before edits.
create function public.project_budget_boq_action(p_action text,p_order bigint,p_budget uuid,p_revision bigint,p_expected_version integer,p_payload jsonb) returns jsonb language plpgsql security definer set search_path='' as $$
declare c budget_boq_private.contract;r budget_boq_private.revision;b project_budget_live.budgets;bp budget_boq_private.budget_plan;co uuid;proj bigint;q jsonb;l budget_boq_private.line;al budget_boq_private.allocation;k budget_boq_private.bucket;w budget_boq_private.work_item;i bigint;v_line_ref text;phase text;department bigint;method text;qty numeric;pr numeric;vr numeric;amt numeric;share numeric;pct numeric;cap numeric;pred bigint;key text;seen text[]:='{}';rid bigint;result jsonb;v integer;todo jsonb;remaining jsonb;prior_count int;prior_dep bigint;processed int;
begin perform budget_v2.require_operations_identity();perform project_budget_live.workflow_actor_session();if auth.uid() is null or jsonb_typeof(p_payload) is distinct from 'object' or octet_length(p_payload::text)>1048576 then raise exception 'Invalid request';end if;
 if p_action='create_contract' then
  if p_budget is not null then b:=budget_boq_private.require_budget(p_budget);co:=b.workflow_company_id;proj:=b.reference_project_id;if p_order is distinct from coalesce(b.reference_order_id,b.source_order_id) then raise exception 'Mismatched budget and order';end if;
  else co:=workspace_org_private.shared_project_order_company(p_order);select o.project_id into proj from budget_v2.orders o where o.id=p_order;end if;
  if co is null or proj is null or not (workspace_org_private.shared_data_finance(co) or workspace_org_private.shared_data_can(co,'customers','edit') or (p_order is null and b.stage='draft' and project_budget_live.workflow_role_allowed(co,b.workflow_owner_department_id,'entry','add'))) then raise exception 'Contract creation permission required' using errcode='42501';end if;
  if p_order is null and p_budget is null then raise exception 'Select an existing order or trial budget';end if;
  amt:=(p_payload->>'value_before_vat')::numeric;if p_order is not null and exists(select 1 from budget_v2.orders o where o.id=p_order and o.contract_value is not null and round(o.contract_value,2)<>amt) then raise exception 'Contract value differs from Shared Data client PO';end if;
  insert into budget_boq_private.contract(company_id,project_id,order_id,preliminary_budget_id) values(co,proj,p_order,case when p_order is null then p_budget end) returning * into c;
  insert into budget_boq_private.revision(contract_id,revision_no,value_before_vat,advance_mode,advance_pct,recovery_pct) values(c.id,1,amt,coalesce(p_payload->>'advance_mode','none'),coalesce((p_payload->>'advance_pct')::numeric,0),coalesce((p_payload->>'recovery_pct')::numeric,0)) returning id into rid;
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
    v_line_ref:=btrim(q->>'line_ref');if v_line_ref is null or v_line_ref=any(seen) then raise exception 'Duplicate line reference';end if;seen:=array_append(seen,v_line_ref);method:=q->>'method';qty:=nullif(q->>'quantity','')::numeric;pr:=nullif(q->>'printed_rate','')::numeric;vr:=nullif(q->>'verified_rate','')::numeric;amt:=coalesce(nullif(q->>'amount','')::numeric,round(qty*coalesce(vr,pr),2));
    insert into budget_boq_private.line(revision_id,po_line_no,item_code,description,method,unit,quantity,printed_rate,verified_rate,amount,reconciliation_note) values(r.id,v_line_ref,q->>'item_code',q->>'description',method,nullif(q->>'unit',''),qty,pr,vr,amt,q->>'note') on conflict(revision_id,po_line_no) do update set item_code=excluded.item_code,description=excluded.description,method=excluded.method,unit=excluded.unit,quantity=excluded.quantity,printed_rate=excluded.printed_rate,verified_rate=excluded.verified_rate,amount=excluded.amount,reconciliation_note=excluded.reconciliation_note;
   end loop;
   if coalesce((p_payload->>'replace')::boolean,false) then delete from budget_boq_private.line x where x.revision_id=r.id and not (x.po_line_no=any(seen));end if;
  else
   if not workspace_org_private.shared_data_finance(co) then raise exception 'Finance Manager required' using errcode='42501';end if;
   if p_action='approve_contract' then perform budget_boq_private.approve_contract(r.id);return jsonb_build_object('revision_id',r.id,'approved',true);end if;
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
-- Projection is generated server-side from the normalized entitlement caps.
-- Commercial VAT/due/retention calculation stays with the existing Budget engine.
create function public.project_budget_boq_forecast(p_revision bigint,p_budget uuid) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare bp budget_boq_private.budget_plan;r budget_boq_private.revision;c budget_boq_private.contract;b project_budget_live.budgets;net numeric;adv numeric;rows jsonb;begin
 perform budget_v2.require_operations_identity();perform project_budget_live.workflow_actor_session();b:=budget_boq_private.require_budget(p_budget);
 select * into r from budget_boq_private.revision where id=p_revision; if not found or r.state<>'approved' then raise exception 'Approved contract required';end if;select * into c from budget_boq_private.contract where id=r.contract_id;
 select * into bp from budget_boq_private.budget_plan where revision_id=r.id and budget_id=p_budget;if not found or b.workflow_company_id is distinct from c.company_id or b.workflow_owner_department_id<>bp.department_id or b.reference_project_id is distinct from c.project_id or coalesce(b.reference_order_id,b.source_order_id) is distinct from c.order_id or (c.order_id is null and c.preliminary_budget_id is distinct from p_budget) then raise exception 'Budget BOQ scope does not match' using errcode='42501';end if;
 select coalesce(sum(a.amount),0),coalesce(sum(a.advance_share),0) into net,adv from budget_boq_private.allocation a where a.revision_id=r.id and a.department_id=bp.department_id;
 if exists(select 1 from budget_boq_private.entitlement e join budget_boq_private.work_item w on w.id=e.work_item_id where e.revision_id=r.id and w.budget_id=p_budget and e.expected_invoice_date is null) then raise exception 'Complete the expected invoice dates on all billing components';end if;
 select coalesce(jsonb_agg(jsonb_build_object('mode','Detailed','kind','Invoice','invoice','BOQ-'||e.id,'date',e.expected_invoice_date,'milestone',p.value->>'end','phaseId',w.phase_code,'invoiceInputMode','BOQ','boqEntitlementId',e.id,'gross',e.cap) order by e.expected_invoice_date,e.id),'[]') into rows from budget_boq_private.entitlement e join budget_boq_private.work_item w on w.id=e.work_item_id left join lateral(select value from jsonb_array_elements(coalesce(b.document#>'{projectLifecycle,phases}','[]')) where value->>'code'=w.phase_code limit 1) p on true where e.revision_id=r.id and w.budget_id=p_budget;
 return jsonb_build_object('boqPlan',jsonb_build_object('revisionId',r.id,'version',bp.edit_version,'revenueValue',net,'advanceAmount',adv,'advanceMode',r.advance_mode,'recoveryPct',r.recovery_pct),'rows',rows);end$$;
revoke all on function public.project_budget_boq_forecast(bigint,uuid) from public,anon,authenticated;
grant execute on function public.project_budget_boq_forecast(bigint,uuid) to authenticated;
create function public.project_budget_boq_cash_report(p_revision bigint,p_budget uuid default null,p_from date default null,p_to date default null,p_offset integer default 0,p_limit integer default 50) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare r budget_boq_private.revision;c budget_boq_private.contract;b project_budget_live.budgets;dep bigint;finance boolean;res jsonb;begin
 perform budget_v2.require_operations_identity();perform project_budget_live.workflow_actor_session();select * into r from budget_boq_private.revision where id=p_revision;if not found then raise exception 'Unknown contract revision';end if;select * into c from budget_boq_private.contract where id=r.contract_id;finance:=workspace_org_private.shared_data_finance(c.company_id);
 if p_budget is not null then b:=budget_boq_private.require_budget(p_budget);if b.workflow_company_id is distinct from c.company_id or b.reference_project_id is distinct from c.project_id or coalesce(b.reference_order_id,b.source_order_id) is distinct from c.order_id or (c.order_id is null and c.preliminary_budget_id is distinct from p_budget) then raise exception 'Budget outside contract' using errcode='42501';end if;dep:=b.workflow_owner_department_id;elsif not finance then raise exception 'Finance permission required' using errcode='42501';end if;
 if p_from>p_to or p_offset<0 or p_limit not between 1 and 100 then raise exception 'Invalid date range or page';end if;
 with base as materialized (select * from budget_boq_private.department_receipts where revision_id=r.id union all select * from budget_boq_private.department_advance_receipts where revision_id=r.id), scoped as materialized(select * from base where (dep is null or department_id=dep) and (p_from is null or receipt_date>=p_from) and (p_to is null or receipt_date<=p_to))
 select jsonb_build_object('total_cash',coalesce(sum(actual_cash_incl_vat),0),'regular_cash',coalesce(sum(actual_cash_incl_vat) filter(where kind='regular'),0),'retention_cash',coalesce(sum(actual_cash_incl_vat) filter(where kind='retention'),0),'advance_cash',coalesce(sum(actual_cash_incl_vat) filter(where kind='advance'),0),'count',count(*),'rows',coalesce((select jsonb_agg(to_jsonb(s) order by receipt_date desc,kind,receipt_id desc,department_id) from (select * from scoped order by receipt_date desc,kind,receipt_id desc,department_id offset p_offset limit p_limit) s),'[]')) into res from scoped;return res;
end$$;
revoke all on function public.project_budget_boq_cash_report(bigint,uuid,date,date,integer,integer) from public,anon,authenticated;grant execute on function public.project_budget_boq_cash_report(bigint,uuid,date,date,integer,integer) to authenticated;
-- Transaction registers are lazy and bounded to the exact revision and budget.
create index certificate_active_qty_idx on budget_boq_private.certificate(work_item_id,state) where state in ('approved','pending');
create index certificate_revision_page_idx on budget_boq_private.certificate(revision_id,id desc);
create index invoice_reference_revision_page_idx on budget_boq_private.invoice_reference(revision_id,id desc);
create index advance_reference_revision_page_idx on budget_boq_private.advance_invoice_reference(revision_id,id desc);
create function public.project_budget_boq_register(p_revision bigint,p_budget uuid,p_kind text,p_before bigint default null,p_limit int default 50) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare r budget_boq_private.revision;c budget_boq_private.contract;b project_budget_live.budgets;finance boolean;rows jsonb;last_id bigint;begin
 perform budget_v2.require_operations_identity();perform project_budget_live.workflow_actor_session();
 if p_kind not in ('certificates','invoice_links','advance_links') or p_limit not between 1 and 100 then raise exception 'Invalid register or page';end if;
 select * into r from budget_boq_private.revision where id=p_revision;if not found then raise exception 'Unknown contract revision';end if;
 select * into c from budget_boq_private.contract where id=r.contract_id;finance:=workspace_org_private.shared_data_finance(c.company_id);
 if p_budget is not null then b:=budget_boq_private.require_budget(p_budget);if b.workflow_company_id is distinct from c.company_id or b.reference_project_id is distinct from c.project_id or coalesce(b.reference_order_id,b.source_order_id) is distinct from c.order_id or (c.order_id is null and c.preliminary_budget_id is distinct from p_budget) then raise exception 'Budget outside contract' using errcode='42501';end if;
 elsif not finance then raise exception 'Finance permission required' using errcode='42501';end if;
 if p_kind='certificates' then
  select coalesce(jsonb_agg(to_jsonb(s) order by s.id desc),'[]') into rows from (select s.* from budget_boq_private.certificate s join budget_boq_private.work_item w on w.id=s.work_item_id where s.revision_id=r.id and (finance or w.budget_id=p_budget) and (p_before is null or s.id<p_before) order by s.id desc limit p_limit+1) s;
 elsif p_kind='invoice_links' then
  if not finance then raise exception 'Finance permission required' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(i)||jsonb_build_object('cash_verified',cb.invoice_id is not null,'source_key',cb.source_invoice_key,'net_due',cb.source_regular_net,'applications',(select jsonb_agg(to_jsonb(a) order by a.id) from budget_boq_private.invoice_application a where a.invoice_id=i.id)) order by i.id desc),'[]') into rows from (select * from budget_boq_private.invoice_reference i0 where i0.revision_id=r.id and (p_before is null or i0.id<p_before) order by i0.id desc limit p_limit+1) i left join budget_boq_private.invoice_cash_basis cb on cb.invoice_id=i.id;
 else
  if not finance then raise exception 'Finance permission required' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(i)||jsonb_build_object('cash_verified',cb.advance_invoice_id is not null,'source_key',cb.source_invoice_key,'gross',cb.source_gross_incl_vat) order by i.id desc),'[]') into rows from (select * from budget_boq_private.advance_invoice_reference i0 where i0.revision_id=r.id and (p_before is null or i0.id<p_before) order by i0.id desc limit p_limit+1) i left join budget_boq_private.advance_cash_basis cb on cb.advance_invoice_id=i.id;
 end if;
 if jsonb_array_length(rows)>p_limit then rows:=rows-p_limit;last_id:=(rows->(p_limit-1)->>'id')::bigint;end if;
 return jsonb_build_object('rows',rows,'next_before',last_id);
end$$;
revoke all on function public.project_budget_boq_register(bigint,uuid,text,bigint,int) from public,anon,authenticated;
grant execute on function public.project_budget_boq_register(bigint,uuid,text,bigint,int) to authenticated;

revoke all on all functions in schema budget_boq_private from public,anon,authenticated;
revoke all on function public.project_budget_boq_workspace(bigint,uuid),public.project_budget_boq_action(text,bigint,uuid,bigint,integer,jsonb) from public,anon,authenticated;
-- These grants are for the isolated RPC candidate test only. Production rollout needs full integration/permission regression approval.
grant execute on function public.project_budget_boq_workspace(bigint,uuid),public.project_budget_boq_action(text,bigint,uuid,bigint,integer,jsonb) to authenticated;

-- boq-budget-projection-prototype.sql
CREATE OR REPLACE FUNCTION project_budget_live.validate_commercial_document(doc jsonb, submitted boolean DEFAULT false)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE net numeric; rate numeric; vat numeric; adv_rate numeric; rec_rate numeric; ret_rate numeric;
 target numeric; boq jsonb:=doc->'boqPlan'; advance_dt date; advance_due date; rs jsonb; r jsonb; amt numeric; h numeric; a numeric;
 vat_line numeric; regular_total numeric:=0; recovered numeric:=0; tax_rec numeric:=0; next_tax numeric; adv_vat numeric; total numeric;
 due date; ret_due date; payment_basis text; payment_days int; count_advance int:=0; basis_values text[]:=ARRAY['Invoice date','Milestone date','Customer delivery','Project closure','Fixed date'];
BEGIN
 IF doc->>'commercialTermsVersion' IS DISTINCT FROM '1' THEN RETURN; END IF;
 net:=nullif(doc->>'projectValueBeforeVat','')::numeric;
 rate:=project_budget_live.commercial_percent(doc->>'projectVatRate','VAT rate',true);
 IF net<0 OR (net IS NOT NULL AND round(net,2)<>net) THEN RAISE EXCEPTION 'Invalid project net value'; END IF;
 IF net IS NULL OR rate IS NULL THEN
  IF submitted OR coalesce(jsonb_array_length(doc#>'{data,plan,billing}'),0)>0 THEN RAISE EXCEPTION 'Enter project value and VAT rate before billing or submission'; END IF;
  IF nullif(doc->>'projectVatAmount','') IS NOT NULL OR nullif(doc->>'projectValueAfterVat','') IS NOT NULL THEN RAISE EXCEPTION 'Project tax requires net value and rate'; END IF;
 ELSE
  vat:=round(net*rate/100,2);
  IF nullif(doc->>'projectVatAmount','')::numeric IS DISTINCT FROM vat OR nullif(doc->>'projectValueAfterVat','')::numeric IS DISTINCT FROM net+vat THEN RAISE EXCEPTION 'Project VAT or gross value does not match the rate'; END IF;
 END IF;
 IF coalesce(doc->>'advanceEnabled','') NOT IN ('Yes','No') THEN RAISE EXCEPTION 'Choose whether advance applies'; END IF;
 adv_rate:=project_budget_live.commercial_percent(coalesce(doc->>'advancePct','0'),'Advance percentage');
 rec_rate:=project_budget_live.commercial_percent(coalesce(doc->>'advanceRecoveryPct','0'),'Advance recovery percentage');
 ret_rate:=project_budget_live.commercial_percent(coalesce(doc->>'retentionPct','0'),'Retention percentage');
 IF boq IS NULL THEN
  IF doc->>'advanceEnabled'='No' AND (adv_rate<>0 OR rec_rate<>0) OR doc->>'advanceEnabled'='Yes' AND (adv_rate<=0 OR rec_rate<=0) THEN RAISE EXCEPTION 'Invalid advance payment settings'; END IF;
 ELSE
  target:=nullif(boq->>'advanceAmount','')::numeric;
  IF target IS NULL OR target<0 OR round(target,2)<>target OR (target>0) IS DISTINCT FROM (doc->>'advanceEnabled'='Yes') OR target>net THEN RAISE EXCEPTION 'Invalid allocated advance';END IF;
  IF boq->>'advanceMode'='included' OR boq->>'advanceMode'='none' THEN IF rec_rate<>0 THEN RAISE EXCEPTION 'Included advance cannot be recovered again';END IF;ELSIF boq->>'advanceMode'='recoverable' THEN IF rec_rate IS DISTINCT FROM (CASE WHEN target>0 THEN nullif(boq->>'recoveryPct','')::numeric ELSE 0 END) THEN RAISE EXCEPTION 'Use approved recovery rate';END IF;ELSE RAISE EXCEPTION 'Invalid BOQ advance mode';END IF;
 END IF;
 IF NOT coalesce((doc->>'paymentBasis')=ANY(basis_values),false) OR NOT coalesce((doc->>'retentionBasis')=ANY(basis_values),false) THEN RAISE EXCEPTION 'Invalid payment or retention basis'; END IF;
 PERFORM project_budget_live.commercial_days(doc->>'paymentDays'),project_budget_live.commercial_days(doc->>'retentionDays'),project_budget_live.commercial_days(doc->>'advancePaymentDays');
 IF net IS NULL OR rate IS NULL THEN RETURN; END IF;
 IF boq IS NULL THEN target:=round(net*adv_rate/100,2);END IF;
 advance_dt:=nullif(doc->>'advanceInvoiceDate','')::date;
 advance_due:=advance_dt+project_budget_live.commercial_days(doc->>'advancePaymentDays');
 rs:=coalesce(doc#>'{data,plan,billing}','[]'::jsonb);
 IF target>0 AND advance_dt IS NULL AND (submitted OR jsonb_array_length(rs)>0) THEN RAISE EXCEPTION 'Enter the advance invoice date'; END IF;
 FOR r IN SELECT x.value FROM jsonb_array_elements(rs) WITH ORDINALITY x(value,ord) ORDER BY CASE WHEN x.value->>'kind'='Invoice' THEN 0 ELSE 1 END,x.value->>'date',x.ord LOOP
  amt:=nullif(r->>'gross','')::numeric;
  IF amt IS NULL OR amt<=0 OR round(amt,2)<>amt THEN RAISE EXCEPTION 'Invalid planned invoice amount'; END IF;
  IF r->>'kind'='Invoice' THEN
   regular_total:=regular_total+amt;
   IF r->>'invoiceInputMode'='Percentage' THEN
    IF amt<>round(net*project_budget_live.commercial_percent(r->>'billingPercent','Invoice percentage')/100,2) THEN RAISE EXCEPTION 'Invoice percentage and amount disagree'; END IF;
   END IF;
   IF r ?| ARRAY['paymentBasis','paymentDays','collectionOverride','retentionOverride'] THEN RAISE EXCEPTION 'Invoice payment and retention conditions come only from Budget Information'; END IF;
   payment_basis:=doc->>'paymentBasis';
   payment_days:=project_budget_live.commercial_days(doc->>'paymentDays');
   due:=project_budget_live.commercial_due(doc,r,payment_basis,payment_days,'paymentFixedDate');
   ret_due:=CASE WHEN ret_rate>0 THEN project_budget_live.commercial_due(doc,r,doc->>'retentionBasis',project_budget_live.commercial_days(doc->>'retentionDays'),'retentionFixedDate') ELSE NULL END;
   IF due IS NULL OR due<nullif(r->>'date','')::date OR (ret_rate>0 AND (ret_due IS NULL OR ret_due<nullif(r->>'date','')::date)) OR due IS DISTINCT FROM nullif(r->>'due','')::date OR ret_due IS DISTINCT FROM nullif(r->>'retentionDue','')::date THEN RAISE EXCEPTION 'Invoice due dates do not match payment/retention conditions'; END IF;
   h:=round(amt*ret_rate/100,2);
   a:=least(target-recovered,round(amt*rec_rate/100,2),amt-h);
   IF nullif(r->>'hold','')::numeric IS DISTINCT FROM ret_rate OR nullif(r->>'advance','')::numeric IS DISTINCT FROM a OR r ? 'retentionAmount' THEN RAISE EXCEPTION 'Invoice retention or advance recovery does not match contract'; END IF;
   IF a>0 AND (advance_due IS NULL OR advance_due>due) THEN RAISE EXCEPTION 'Advance receipt must precede its recovery'; END IF;
   recovered:=recovered+a;next_tax:=round(recovered*rate/100,2);adv_vat:=next_tax-tax_rec;tax_rec:=next_tax;
  ELSIF r->>'kind'='Advance expected' THEN
   count_advance:=count_advance+1;h:=0;a:=0;adv_vat:=0;
   IF target<=0 OR amt<>target OR nullif(r->>'date','')::date IS DISTINCT FROM advance_dt OR nullif(r->>'due','')::date IS DISTINCT FROM advance_due THEN RAISE EXCEPTION 'Advance invoice does not match contract terms'; END IF;
  ELSE RAISE EXCEPTION 'Use regular or advance invoice only in commercial schedule'; END IF;
  vat_line:=round(amt*rate/100,2);total:=amt+vat_line;
  IF nullif(r->>'vatRate','')::numeric IS DISTINCT FROM rate OR nullif(r->>'vatAmount','')::numeric IS DISTINCT FROM vat_line
   OR nullif(r->>'totalWithVat','')::numeric IS DISTINCT FROM total OR nullif(r->>'advanceVatApplied','')::numeric IS DISTINCT FROM adv_vat
   OR nullif(r->>'netCollectibleWithVat','')::numeric IS DISTINCT FROM total-h-a-adv_vat THEN RAISE EXCEPTION 'Invoice VAT and net collectible must match the calculated values'; END IF;
 END LOOP;
 IF count_advance<>(CASE WHEN target>0 AND advance_dt IS NOT NULL THEN 1 ELSE 0 END) THEN RAISE EXCEPTION 'The schedule requires exactly one calculated advance invoice when applicable'; END IF;
 -- Actual invoices retain their recorded amount and issue date. Contract terms and rates cannot be overridden.
 FOR r IN SELECT value FROM jsonb_array_elements(coalesce(doc#>'{data,actual,billing}','[]'::jsonb)) WHERE value->>'kind' IN ('Issued invoice','Issued advance invoice') LOOP
  IF r ?| ARRAY['paymentBasis','paymentDays','collectionOverride','retentionOverride','retentionAmount'] THEN RAISE EXCEPTION 'Invoice payment and retention conditions come only from Budget Information'; END IF;
  IF nullif(r->>'vatRate','')::numeric IS DISTINCT FROM rate THEN RAISE EXCEPTION 'Invoice VAT rate must match Budget Information'; END IF;
  IF r->>'kind'='Issued advance invoice' THEN
   due:=nullif(r->>'date','')::date+project_budget_live.commercial_days(doc->>'advancePaymentDays');
   ret_due:=NULL;
  ELSE
   due:=project_budget_live.commercial_due(doc,r,doc->>'paymentBasis',project_budget_live.commercial_days(doc->>'paymentDays'),'paymentFixedDate');
   ret_due:=CASE WHEN ret_rate>0 THEN project_budget_live.commercial_due(doc,r,doc->>'retentionBasis',project_budget_live.commercial_days(doc->>'retentionDays'),'retentionFixedDate') ELSE NULL END;
   IF nullif(r->>'hold','')::numeric IS DISTINCT FROM ret_rate OR nullif(r->>'recoveryPct','')::numeric IS DISTINCT FROM rec_rate THEN RAISE EXCEPTION 'Invoice retention and recovery percentages must match Budget Information'; END IF;
   IF r->>'invoiceInputMode'='Percentage' THEN IF nullif(r->>'gross','')::numeric IS DISTINCT FROM round(net*project_budget_live.commercial_percent(r->>'billingPercent','Invoice progress percentage')/100,2) THEN RAISE EXCEPTION 'Actual invoice amount and progress percentage disagree'; END IF; END IF;
  END IF;
  IF due IS NULL OR due<nullif(r->>'date','')::date OR (r->>'kind'='Issued invoice' AND ret_rate>0 AND (ret_due IS NULL OR ret_due<nullif(r->>'date','')::date)) OR due IS DISTINCT FROM nullif(r->>'due','')::date OR ret_due IS DISTINCT FROM nullif(r->>'retentionDue','')::date THEN RAISE EXCEPTION 'Actual invoice due dates must follow Budget Information'; END IF;
 END LOOP;
 IF submitted AND regular_total>=net AND recovered<target AND (boq IS NULL OR boq->>'advanceMode'='recoverable') THEN RAISE EXCEPTION 'The full invoice schedule has an unrecovered advance. Adjust the recovery percentage before submitting'; END IF;
END $function$;

CREATE OR REPLACE FUNCTION project_budget_live.validate_invoice_pricing(doc jsonb)
RETURNS void LANGUAGE plpgsql SET search_path='' AS $$
DECLARE l jsonb:=doc->'projectLifecycle'; method text:=l->>'pricingMethod';
  ln text; r jsonb; fixed_base numeric; total numeric; fixed_pct numeric; fixed_total numeric;
  qty numeric; rate numeric; fixed_value numeric; unit_value numeric; value_expected numeric;
  has_unit boolean;
BEGIN
 IF doc ? 'boqPlan' THEN RETURN; END IF;
 IF method IS NULL OR method='' THEN RETURN; END IF;
 IF method NOT IN ('Lump Sum','Unit Rate','Mixed') OR doc->>'type'='Build & Operate / Monthly Rental'
  OR doc->>'commercialTermsVersion' IS DISTINCT FROM '1' THEN RAISE EXCEPTION 'Invalid invoice pricing method'; END IF;
 IF method='Lump Sum' THEN RETURN; END IF;
 total:=nullif(doc->>'projectValueBeforeVat','')::numeric;
 IF method='Mixed' AND nullif(l->>'fixedContractValue','') IS NOT NULL THEN
  fixed_base:=nullif(l->>'fixedContractValue','')::numeric;
  IF total IS NULL OR fixed_base<=0 OR fixed_base>=total OR round(fixed_base,2)<>fixed_base THEN
   RAISE EXCEPTION 'Fixed contract portion must be positive and less than total project value'; END IF;
 END IF;
 FOREACH ln IN ARRAY ARRAY['plan','actual'] LOOP
  fixed_total:=0;
  FOR r IN SELECT value FROM jsonb_array_elements(coalesce(doc->'data'->ln->'billing','[]'::jsonb))
    WHERE value->>'kind' IN ('Invoice','Issued invoice') LOOP
   IF r->>'invoiceInputMode' IS DISTINCT FROM 'Measured' THEN RAISE EXCEPTION 'Measured invoice pricing inputs are required'; END IF;
   fixed_pct:=coalesce(project_budget_live.commercial_percent(nullif(r->>'fixedBillingPct',''),'Fixed component progress',true),0);
   IF method='Unit Rate' AND fixed_pct<>0 THEN RAISE EXCEPTION 'Fixed component only applies to Mixed billing'; END IF;
   IF method='Mixed' AND fixed_base IS NULL THEN RAISE EXCEPTION 'Define fixed contract portion before billing'; END IF;
   fixed_total:=fixed_total+fixed_pct;
   fixed_value:=round(coalesce(fixed_base,0)*fixed_pct/100,2);
   has_unit:=nullif(btrim(r->>'invoiceQty'),'') IS NOT NULL OR nullif(btrim(r->>'invoiceRate'),'') IS NOT NULL OR nullif(btrim(r->>'invoiceUnit'),'') IS NOT NULL;
   unit_value:=0;
   IF has_unit OR method='Unit Rate' THEN
    IF coalesce(r->>'invoiceQty','') !~ '^[0-9]{1,12}(\.[0-9]{1,4})?$' OR coalesce(r->>'invoiceRate','') !~ '^[0-9]{1,12}(\.[0-9]{1,4})?$'
      OR coalesce(length(btrim(r->>'invoiceUnit')),0) NOT BETWEEN 1 AND 60 THEN
     RAISE EXCEPTION 'Enter valid invoice quantity, unit and agreed rate'; END IF;
    qty:=(r->>'invoiceQty')::numeric; rate:=(r->>'invoiceRate')::numeric;
    IF qty<=0 OR rate<=0 THEN RAISE EXCEPTION 'Invoice quantity and agreed rate must be positive'; END IF;
    unit_value:=round(qty*rate,2);
   END IF;
   value_expected:=fixed_value+unit_value;
   IF value_expected<=0 OR value_expected>999999999999.99 OR nullif(r->>'gross','')::numeric IS DISTINCT FROM value_expected THEN
    RAISE EXCEPTION 'Invoice amount does not match pricing inputs'; END IF;
  END LOOP;
  IF fixed_total>100 THEN RAISE EXCEPTION 'Total fixed component billing cannot exceed 100 percent'; END IF;
 END LOOP;
END $$;
CREATE OR REPLACE FUNCTION project_budget_live.guard_invoice_pricing() RETURNS trigger
LANGUAGE plpgsql SET search_path='' AS $$
DECLARE old_method text; new_method text:=NEW.document#>>'{projectLifecycle,pricingMethod}';
BEGIN
 IF TG_OP='UPDATE' THEN
  old_method:=OLD.document#>>'{projectLifecycle,pricingMethod}';
  IF coalesce(old_method,'')<>'' AND coalesce(new_method,'')='' AND NEW.document->>'type'<>'Build & Operate / Monthly Rental' THEN
   RAISE EXCEPTION 'Invoice pricing method cannot be removed'; END IF;
  IF old_method IS DISTINCT FROM new_method AND EXISTS (
   SELECT 1 FROM jsonb_array_elements(coalesce(OLD.document#>'{data,plan,billing}','[]'::jsonb)||coalesce(OLD.document#>'{data,actual,billing}','[]'::jsonb)) x
     WHERE x->>'kind' IN ('Invoice','Issued invoice')
  ) THEN RAISE EXCEPTION 'Reconcile existing invoices before changing invoice pricing method'; END IF;
 END IF;
 IF NOT (NEW.document ? 'boqPlan') AND new_method='Mixed' AND NEW.stage IN ('submitted','reviewed','procurement_reviewed','approved')
   AND nullif(NEW.document#>>'{projectLifecycle,fixedContractValue}','') IS NULL THEN RAISE EXCEPTION 'Define fixed contract portion before submission'; END IF;
 PERFORM project_budget_live.validate_invoice_pricing(NEW.document);
 RETURN NEW;
END $$;

-- Independent authoritative BOQ amount protection; client-side markers do not confer authority.
create function budget_boq_private.validate_budget_projection(bid uuid,doc jsonb,strict boolean) returns void language plpgsql set search_path='' as $$
declare m jsonb:=doc->'boqPlan';r budget_boq_private.revision;c budget_boq_private.contract;bp budget_boq_private.budget_plan;net numeric;adv numeric;x jsonb;e budget_boq_private.entitlement;w budget_boq_private.work_item;seen bigint[]:='{}';seen_actual bigint[]:='{}';i bigint;expected numeric;inv budget_boq_private.invoice_reference;app budget_boq_private.invoice_application;
begin
 if m is null then
  if strict and exists(select 1 from budget_boq_private.budget_plan z join budget_boq_private.revision z1 on z1.id=z.revision_id where z.budget_id=bid and z1.state in ('draft','approved')) then raise exception 'Apply the BOQ forecast before submitting this budget';end if;return;end if;
 select * into r from budget_boq_private.revision where id=(m->>'revisionId')::bigint;if not found or r.state<>'approved' then raise exception 'Unknown or unapproved BOQ baseline';end if;
 select * into c from budget_boq_private.contract where id=r.contract_id;select * into bp from budget_boq_private.budget_plan where revision_id=r.id and budget_id=bid;if not found or bp.edit_version is distinct from (m->>'version')::integer then raise exception 'BOQ plan changed; refresh the forecast';end if;
 select coalesce(sum(a.amount),0),coalesce(sum(a.advance_share),0) into net,adv from budget_boq_private.allocation a where a.revision_id=r.id and a.department_id=bp.department_id;
 if (m->>'revenueValue')::numeric is distinct from net or (doc->>'projectValueBeforeVat')::numeric is distinct from net or (m->>'advanceAmount')::numeric is distinct from adv or m->>'advanceMode' is distinct from r.advance_mode or (m->>'recoveryPct')::numeric is distinct from r.recovery_pct then raise exception 'BOQ revenue and advance must match approved allocation';end if;
 for x in select value from jsonb_array_elements(coalesce(doc#>'{data,plan,billing}','[]')) where value->>'kind'='Invoice' loop
  i:=nullif(x->>'boqEntitlementId','')::bigint;if i is null or i=any(seen) or x->>'invoiceInputMode' is distinct from 'BOQ' then raise exception 'Use one server BOQ row per billing component';end if;seen:=array_append(seen,i);
  select * into e from budget_boq_private.entitlement where id=i and revision_id=r.id;if not found then raise exception 'Unknown BOQ component';end if;select * into w from budget_boq_private.work_item where id=e.work_item_id;
  if w.budget_id is distinct from bid or w.phase_code is distinct from x->>'phaseId' or e.cap is distinct from (x->>'gross')::numeric or e.expected_invoice_date is distinct from nullif(x->>'date','')::date then raise exception 'BOQ forecast amount/phase/date differs from approved component';end if;
 end loop;
 if strict and exists(select 1 from budget_boq_private.entitlement g join budget_boq_private.work_item h on h.id=g.work_item_id where g.revision_id=r.id and h.budget_id=bid and not g.id=any(seen)) then raise exception 'Include every billing component in the BOQ forecast';end if;
 -- Normalized invoice and receipt registers are the sole actual source for a BOQ budget.
 -- Importing/mirroring old document rows would cause double counting in later consolidation.
 if jsonb_array_length(coalesce(doc#>'{data,actual,billing}','[]'))>0 then raise exception 'Use the BOQ Invoice Links and Cash Collections registers; direct actual billing is disabled for linked budgets';end if;
end$$;
create function budget_boq_private.guard_budget_projection() returns trigger language plpgsql set search_path='' as $$begin
 if tg_op='UPDATE' and old.document ? 'boqPlan' and not (new.document ? 'boqPlan') then raise exception 'Cannot remove linked BOQ baseline';end if;
 perform budget_boq_private.validate_budget_projection(new.id,new.document,new.stage in ('submitted','reviewed','procurement_reviewed','approved'));return new;end$$;
create trigger boq_projection_guard before insert or update of document,stage on project_budget_live.budgets for each row execute function budget_boq_private.guard_budget_projection();
revoke all on function budget_boq_private.validate_budget_projection(uuid,jsonb,boolean),budget_boq_private.guard_budget_projection() from public,anon,authenticated;


-- boq-source-sync-prototype.sql
-- Source-authoritative receipt projection. No live connector, credentials or changes to Invoice Portal.
-- An audited bridge must deliver complete, stable-version snapshots of the exact bound invoice.
create table budget_boq_private.source_invoice_sync (
 invoice_id bigint primary key references budget_boq_private.invoice_cash_basis(invoice_id),revision_id bigint not null,source_invoice_key text not null,source_order_key text not null,policy text not null check(policy in ('proportional','manual')),
 source_version bigint not null default -1,last_snapshot jsonb,last_synced_at timestamptz,configured_by uuid not null,
 status text not null default 'awaiting_source' check(status in ('awaiting_source','current','needs_allocation')),
 unique(revision_id,source_invoice_key),foreign key(revision_id,invoice_id) references budget_boq_private.invoice_reference(revision_id,id)
);
create table budget_boq_private.source_receipt_raw (
 id bigint generated always as identity primary key,invoice_id bigint not null references budget_boq_private.source_invoice_sync(invoice_id),source_receipt_id text not null check(length(btrim(source_receipt_id)) between 1 and 120),receipt_date date,kind text not null check(kind in ('regular','retention')),amount_incl_vat numeric(18,2) not null check(amount_incl_vat>0),source_version bigint not null,active boolean not null default true,
 unique(invoice_id,source_receipt_id)
);
create index source_receipt_by_invoice on budget_boq_private.source_receipt_raw(invoice_id,receipt_date,id) where active;
create table budget_boq_private.source_receipt_split (
 receipt_id bigint not null references budget_boq_private.source_receipt_raw(id),application_id bigint not null references budget_boq_private.invoice_cash_line(application_id),amount_incl_vat numeric(18,2) not null check(amount_incl_vat>0),primary key(receipt_id,application_id)
);
create index source_split_application_idx on budget_boq_private.source_receipt_split(application_id);
-- Manual decisions are kept separately from derived splits so a corrected receipt preserves history.
create table budget_boq_private.source_manual_split (
 receipt_id bigint not null references budget_boq_private.source_receipt_raw(id),application_id bigint not null references budget_boq_private.invoice_cash_line(application_id),amount_incl_vat numeric(18,2) not null check(amount_incl_vat>0),recorded_by uuid not null,reason text not null check(length(btrim(reason)) between 1 and 500),primary key(receipt_id,application_id)
);
create function budget_boq_private.bind_source_invoice(rid bigint,iid bigint,source_invoice text,source_order text,policy text) returns void language plpgsql set search_path='' as $$
declare r budget_boq_private.revision;c budget_boq_private.contract;b budget_boq_private.invoice_cash_basis;begin
 r:=budget_boq_private.lock_revision(rid);select * into c from budget_boq_private.contract where id=r.contract_id;
 if auth.uid() is null or not workspace_org_private.shared_data_finance(c.company_id) then raise exception 'Finance Manager required' using errcode='42501';end if;select * into b from budget_boq_private.invoice_cash_basis where invoice_id=iid and revision_id=rid;if not found or lower(btrim(source_invoice))<>b.source_invoice_key or length(btrim(coalesce(source_order,''))) not between 1 and 120 or policy not in ('proportional','manual') then raise exception 'Confirm exact official invoice and order identity';end if;
 if exists(select 1 from budget_boq_private.receipt x where x.invoice_id=iid) then raise exception 'Reconcile existing manual receipt references before activating source sync';end if;
 insert into budget_boq_private.source_invoice_sync(invoice_id,revision_id,source_invoice_key,source_order_key,policy,configured_by) values(iid,rid,lower(btrim(source_invoice)),btrim(source_order),policy,auth.uid());
 insert into budget_boq_private.audit_event(revision_id,event_type,actor,detail) values(rid,'authoritative_invoice_bound',auth.uid(),jsonb_build_object('invoice_id',iid,'source_invoice',source_invoice,'source_order',source_order,'policy',policy));end$$;
-- Rebuild exact departmental slices deterministically from current source rows, never
-- cumulative append. One source ID can move across report periods without duplication.
create function budget_boq_private.rebuild_source_splits(iid bigint) returns void language plpgsql set search_path='' as $$
declare sync budget_boq_private.source_invoice_sync;r budget_boq_private.source_receipt_raw;remaining numeric;parts jsonb;decision_total numeric;manual_exists boolean;problem boolean:=false;x jsonb;begin
 select * into sync from budget_boq_private.source_invoice_sync where invoice_id=iid for update;if not found then raise exception 'No source invoice binding';end if;
 delete from budget_boq_private.source_receipt_split s using budget_boq_private.source_receipt_raw z where s.receipt_id=z.id and z.invoice_id=iid;
 for r in select * from budget_boq_private.source_receipt_raw where invoice_id=iid and active and receipt_date is not null order by receipt_date,source_receipt_id loop
  select exists(select 1 from budget_boq_private.source_manual_split m where m.receipt_id=r.id),coalesce((select sum(m.amount_incl_vat) from budget_boq_private.source_manual_split m where m.receipt_id=r.id),0) into manual_exists,decision_total;
  if manual_exists or sync.policy='manual' then
   if not manual_exists or decision_total<>r.amount_incl_vat or exists(select 1 from budget_boq_private.source_manual_split m left join budget_boq_private.invoice_cash_line l on l.application_id=m.application_id and l.invoice_id=iid where m.receipt_id=r.id and (l.application_id is null or m.amount_incl_vat>(case when r.kind='regular' then l.net_regular else l.retention+l.retention_vat end)-coalesce((select sum(s.amount_incl_vat) from budget_boq_private.source_receipt_split s join budget_boq_private.source_receipt_raw pr on pr.id=s.receipt_id where s.application_id=m.application_id and pr.kind=r.kind),0))) then problem:=true;continue;end if;
   insert into budget_boq_private.source_receipt_split select receipt_id,application_id,amount_incl_vat from budget_boq_private.source_manual_split where receipt_id=r.id;continue;
  end if;
  with available as (select l.application_id,(case when r.kind='regular' then l.net_regular else l.retention+l.retention_vat end)-coalesce((select sum(s.amount_incl_vat) from budget_boq_private.source_receipt_split s join budget_boq_private.source_receipt_raw pr on pr.id=s.receipt_id where s.application_id=l.application_id and pr.kind=r.kind),0) balance from budget_boq_private.invoice_cash_line l where l.invoice_id=iid)
  select coalesce(sum(balance),0) into remaining from available;
  if r.amount_incl_vat>remaining then problem:=true;continue;end if;
  insert into budget_boq_private.source_receipt_split
  with available as (select l.application_id,(case when r.kind='regular' then l.net_regular else l.retention+l.retention_vat end)-coalesce((select sum(s.amount_incl_vat) from budget_boq_private.source_receipt_split s join budget_boq_private.source_receipt_raw pr on pr.id=s.receipt_id where s.application_id=l.application_id and pr.kind=r.kind),0) balance from budget_boq_private.invoice_cash_line l where l.invoice_id=iid), calc as (select application_id,r.amount_incl_vat*balance/remaining exact,floor(r.amount_incl_vat*balance/remaining*100)/100 truncated from available where balance>0), ranked as (select *,row_number() over(order by exact-truncated desc,application_id) rn,round((r.amount_incl_vat-sum(truncated) over())*100)::int pennies from calc)
  select r.id,application_id,truncated+case when rn<=pennies then .01 else 0 end from ranked where truncated+case when rn<=pennies then .01 else 0 end>0;
 end loop;
 update budget_boq_private.source_invoice_sync set status=case when problem then 'needs_allocation' else 'current' end where invoice_id=iid;
end$$;
create function budget_boq_private.sync_source_receipts(rid bigint,iid bigint,source_invoice text,source_order text,source_version bigint,rows jsonb) returns void language plpgsql set search_path='' as $$
declare r budget_boq_private.revision;c budget_boq_private.contract;sync budget_boq_private.source_invoice_sync;x jsonb;sid text;dt date;k text;amt numeric;seen text[]:='{}';canon jsonb;
begin r:=budget_boq_private.lock_revision(rid);select * into c from budget_boq_private.contract where id=r.contract_id;
 -- Prototype authorization is Finance. A production bridge service principal must be separately approved and tested; no public grant.
 if auth.uid() is null or not workspace_org_private.shared_data_finance(c.company_id) then raise exception 'Finance Manager required' using errcode='42501';end if;
 select * into sync from budget_boq_private.source_invoice_sync where invoice_id=iid and revision_id=rid for update;if not found or sync.source_invoice_key<>lower(btrim(source_invoice)) or sync.source_order_key<>btrim(source_order) then raise exception 'Source snapshot does not match invoice/order binding';end if;
 if source_version is null or source_version<sync.source_version or jsonb_typeof(rows) is distinct from 'array' or jsonb_array_length(rows)>2000 then raise exception 'Stale or invalid complete invoice receipt snapshot';end if;
 select coalesce(jsonb_agg(j.value order by j.value->>'source_receipt_id'),'[]') into canon from jsonb_array_elements(rows) j;
 if source_version=sync.source_version then if canon is distinct from sync.last_snapshot then raise exception 'Snapshot version conflict';end if;return;end if;
 for x in select value from jsonb_array_elements(canon) loop sid:=btrim(x->>'source_receipt_id');dt:=nullif(x->>'receipt_date','')::date;k:=x->>'kind';amt:=(x->>'amount')::numeric;
  if length(coalesce(sid,'')) not between 1 and 120 or sid=any(seen) or k not in ('regular','retention') or amt is null or amt<=0 or amt<>round(amt,2) then raise exception 'Invalid or duplicate source receipt ID';end if;seen:=array_append(seen,sid);
  insert into budget_boq_private.source_receipt_raw(invoice_id,source_receipt_id,receipt_date,kind,amount_incl_vat,source_version,active) values(iid,sid,dt,k,amt,source_version,true) on conflict(invoice_id,source_receipt_id) do update set receipt_date=excluded.receipt_date,kind=excluded.kind,amount_incl_vat=excluded.amount_incl_vat,source_version=excluded.source_version,active=true;
 end loop;
 update budget_boq_private.source_receipt_raw z set active=false,source_version=sync_source_receipts.source_version where z.invoice_id=iid and not z.source_receipt_id=any(seen) and z.active;
 update budget_boq_private.source_invoice_sync z set source_version=sync_source_receipts.source_version,last_snapshot=canon,last_synced_at=clock_timestamp() where z.invoice_id=iid;
 perform budget_boq_private.rebuild_source_splits(iid);
 insert into budget_boq_private.audit_event(revision_id,event_type,actor,detail) values(rid,'source_snapshot_reconciled',auth.uid(),jsonb_build_object('invoice_id',iid,'source_version',source_version,'count',jsonb_array_length(canon)));end$$;
create function budget_boq_private.set_source_manual_split(rid bigint,receipt_id bigint,lines jsonb,reason text) returns void language plpgsql set search_path='' as $$
declare rv budget_boq_private.revision;c budget_boq_private.contract;r budget_boq_private.source_receipt_raw;x jsonb;total numeric:=0;aid bigint;amt numeric;seen bigint[]:='{}';begin
 rv:=budget_boq_private.lock_revision(rid);select * into c from budget_boq_private.contract where id=rv.contract_id;
 if auth.uid() is null or not workspace_org_private.shared_data_finance(c.company_id) then raise exception 'Finance Manager required' using errcode='42501';end if;
 select z.* into r from budget_boq_private.source_receipt_raw z join budget_boq_private.source_invoice_sync s on s.invoice_id=z.invoice_id where z.id=receipt_id and s.revision_id=rid and z.active and z.receipt_date is not null;if not found or length(btrim(coalesce(reason,''))) not between 1 and 500 or jsonb_typeof(lines) is distinct from 'array' then raise exception 'Valid dated source receipt and reason required';end if;
 delete from budget_boq_private.source_manual_split m where m.receipt_id=set_source_manual_split.receipt_id;
 for x in select value from jsonb_array_elements(lines) loop aid:=(x->>'application_id')::bigint;amt:=(x->>'amount')::numeric;if aid is null or aid=any(seen) or amt is null or amt<=0 or amt<>round(amt,2) or not exists(select 1 from budget_boq_private.invoice_cash_line l where l.application_id=aid and l.invoice_id=r.invoice_id) then raise exception 'Invalid manual receipt allocation';end if;seen:=array_append(seen,aid);total:=total+amt;insert into budget_boq_private.source_manual_split values(r.id,aid,amt,auth.uid(),btrim(reason));end loop;
 if total<>r.amount_incl_vat then raise exception 'Manual allocation must equal current source receipt';end if;perform budget_boq_private.rebuild_source_splits(r.invoice_id);
 if not exists(select 1 from budget_boq_private.source_receipt_split s where s.receipt_id=r.id) then raise exception 'Manual allocation exceeds available invoice balances';end if;
 insert into budget_boq_private.audit_event(revision_id,event_type,actor,detail) values(rid,'manual_source_receipt_allocation',auth.uid(),jsonb_build_object('source_receipt_id',r.source_receipt_id,'reason',reason));end$$;
-- A bound source never uses the older manually linked receipt rows. Pending or
-- undated source amounts are separately visible; never attributed to a department.
create or replace view budget_boq_private.department_receipts as
select r.revision_id,r.id receipt_id,r.source_receipt_key,r.receipt_date,r.kind,l.department_id,sum(a.amount_incl_vat) actual_cash_incl_vat from budget_boq_private.receipt r join budget_boq_private.receipt_allocation a on a.receipt_id=r.id join budget_boq_private.invoice_cash_line l on l.application_id=a.application_id where not exists(select 1 from budget_boq_private.source_invoice_sync s where s.invoice_id=r.invoice_id) group by r.revision_id,r.id,r.source_receipt_key,r.receipt_date,r.kind,l.department_id
union all select s.revision_id,r.id,'source:'||s.source_invoice_key||':'||r.source_receipt_id,r.receipt_date,r.kind,l.department_id,sum(a.amount_incl_vat) from budget_boq_private.source_invoice_sync s join budget_boq_private.source_receipt_raw r on r.invoice_id=s.invoice_id join budget_boq_private.source_receipt_split a on a.receipt_id=r.id join budget_boq_private.invoice_cash_line l on l.application_id=a.application_id where r.active and r.receipt_date is not null group by s.revision_id,r.id,s.source_invoice_key,r.source_receipt_id,r.receipt_date,r.kind,l.department_id;
create view budget_boq_private.source_receipt_reconciliation as select s.revision_id,s.invoice_id,s.status,s.last_synced_at,r.id receipt_id,r.source_receipt_id,r.receipt_date,r.kind,r.amount_incl_vat,coalesce((select sum(a.amount_incl_vat) from budget_boq_private.source_receipt_split a where a.receipt_id=r.id),0) allocated from budget_boq_private.source_invoice_sync s join budget_boq_private.source_receipt_raw r on r.invoice_id=s.invoice_id where r.active;
-- Existing manual receipt path is explicitly blocked after a source is bound.
create function budget_boq_private.no_manual_after_sync() returns trigger language plpgsql set search_path='' as $$begin if exists(select 1 from budget_boq_private.source_invoice_sync s where s.invoice_id=new.invoice_id) then raise exception 'Use authoritative invoice source sync for this receipt';end if;return new;end$$;
create trigger no_manual_after_sync before insert or update on budget_boq_private.receipt for each row execute function budget_boq_private.no_manual_after_sync();
alter table budget_boq_private.source_invoice_sync enable row level security;alter table budget_boq_private.source_receipt_raw enable row level security;alter table budget_boq_private.source_receipt_split enable row level security;alter table budget_boq_private.source_manual_split enable row level security;
revoke all on all functions in schema budget_boq_private from public,anon,authenticated;revoke all on all tables in schema budget_boq_private from public,anon,authenticated;revoke all on all sequences in schema budget_boq_private from public,anon,authenticated;

-- boq-po-advance-sync-prototype.sql
-- Authoritative PO-level advances: Invoice Portal po_advance_payments has
-- po_id, id, payment_date and amount, regardless of whether an invoice exists.
create table budget_boq_private.source_po_advance_sync(
 revision_id bigint primary key references budget_boq_private.revision(id),source_po_key text unique not null,
 policy text not null check(policy in ('proportional','manual')),source_version bigint not null default -1,last_snapshot jsonb,last_synced_at timestamptz,configured_by uuid not null
);
create table budget_boq_private.source_po_advance_raw(
 id bigint generated always as identity primary key,revision_id bigint not null references budget_boq_private.source_po_advance_sync(revision_id),source_receipt_id text not null,receipt_date date,amount_incl_vat numeric(18,2) not null check(amount_incl_vat>0),active boolean not null default true,unique(revision_id,source_receipt_id)
);
create table budget_boq_private.source_po_advance_split(
 receipt_id bigint not null references budget_boq_private.source_po_advance_raw(id),department_id bigint not null references budget_v2.departments(id),amount_incl_vat numeric(18,2) not null check(amount_incl_vat>0),primary key(receipt_id,department_id)
);
create table budget_boq_private.source_po_advance_manual(
 receipt_id bigint not null references budget_boq_private.source_po_advance_raw(id),department_id bigint not null references budget_v2.departments(id),amount_incl_vat numeric(18,2) not null check(amount_incl_vat>0),actor uuid not null,reason text not null,primary key(receipt_id,department_id)
);
create index po_advance_raw_rev_date_idx on budget_boq_private.source_po_advance_raw(revision_id,receipt_date,id) where active;
create function budget_boq_private.bind_po_advance(rid bigint,source_po text,policy text) returns void language plpgsql set search_path='' as $$
declare r budget_boq_private.revision;c budget_boq_private.contract;begin
 r:=budget_boq_private.lock_revision(rid);select * into c from budget_boq_private.contract where id=r.contract_id;
 if auth.uid() is null or not workspace_org_private.shared_data_finance(c.company_id) then raise exception 'Finance Manager required' using errcode='42501';end if;
 if c.order_id is null or source_po !~ '^invoice-system:po:[1-9][0-9]*$' or policy not in ('proportional','manual') then raise exception 'Exact authoritative PO binding required';end if;
 if exists(select 1 from budget_boq_private.advance_receipt where revision_id=rid) then raise exception 'Reconcile pre-existing manually linked advance receipts before binding official PO advances';end if;
 insert into budget_boq_private.source_po_advance_sync(revision_id,source_po_key,policy,configured_by) values(rid,source_po,policy,auth.uid());
 insert into budget_boq_private.audit_event(revision_id,event_type,actor,detail) values(rid,'source_po_advance_bound',auth.uid(),jsonb_build_object('source_po',source_po,'policy',policy));end$$;
create function budget_boq_private.rebuild_po_advance(rid bigint) returns void language plpgsql set search_path='' as $$
declare s budget_boq_private.source_po_advance_sync;z budget_boq_private.source_po_advance_raw;amount numeric;m numeric;begin
 select * into s from budget_boq_private.source_po_advance_sync where revision_id=rid for update;if not found then raise exception 'No source PO binding';end if;
 delete from budget_boq_private.source_po_advance_split a using budget_boq_private.source_po_advance_raw r where a.receipt_id=r.id and r.revision_id=rid;
 for z in select * from budget_boq_private.source_po_advance_raw where revision_id=rid and active and receipt_date is not null order by receipt_date,id loop
  select coalesce(sum(amount_incl_vat),0) into m from budget_boq_private.source_po_advance_manual where receipt_id=z.id;
  if m>0 or s.policy='manual' then
   if m=z.amount_incl_vat then insert into budget_boq_private.source_po_advance_split select receipt_id,department_id,amount_incl_vat from budget_boq_private.source_po_advance_manual where receipt_id=z.id;end if;continue;
  end if;
  select sum(advance_share) into amount from budget_boq_private.allocation where revision_id=rid;
  if coalesce(amount,0)<=0 then continue;end if;
  insert into budget_boq_private.source_po_advance_split
  with weights as (select department_id,sum(advance_share) w from budget_boq_private.allocation where revision_id=rid group by department_id having sum(advance_share)>0), calc as (select department_id,z.amount_incl_vat*w/amount exact,floor(z.amount_incl_vat*w/amount*100)/100 base from weights), ranked as (select *,row_number() over(order by exact-base desc,department_id) rn,round((z.amount_incl_vat-sum(base) over())*100)::int cents from calc)
  select z.id,department_id,base+case when rn<=cents then .01 else 0 end from ranked where base+case when rn<=cents then .01 else 0 end>0;
 end loop;
end$$;
create function budget_boq_private.sync_po_advance(rid bigint,source_po text,version bigint,rows jsonb) returns void language plpgsql set search_path='' as $$
declare r budget_boq_private.revision;c budget_boq_private.contract;s budget_boq_private.source_po_advance_sync;x jsonb;sid text;dt date;amt numeric;seen text[]:='{}';canon jsonb;begin
 r:=budget_boq_private.lock_revision(rid);select * into c from budget_boq_private.contract where id=r.contract_id;
 if auth.uid() is null or not workspace_org_private.shared_data_finance(c.company_id) then raise exception 'Finance Manager required' using errcode='42501';end if;
 select * into s from budget_boq_private.source_po_advance_sync where revision_id=rid for update;
 if not found or s.source_po_key<>source_po or version is null or version<s.source_version or jsonb_typeof(rows) is distinct from 'array' or jsonb_array_length(rows)>2000 then raise exception 'Invalid or stale source PO snapshot';end if;
 select coalesce(jsonb_agg(j.value order by j.value->>'source_receipt_id'),'[]') into canon from jsonb_array_elements(rows) j;
 if version=s.source_version then if canon is distinct from s.last_snapshot then raise exception 'Snapshot version conflict';end if;return;end if;
 for x in select value from jsonb_array_elements(canon) loop
  sid:=btrim(x->>'source_receipt_id');dt:=nullif(x->>'receipt_date','')::date;amt:=(x->>'amount')::numeric;
  if length(coalesce(sid,'')) not between 1 and 120 or sid=any(seen) or amt is null or amt<=0 or amt<>round(amt,2) then raise exception 'Invalid or duplicate PO advance receipt';end if;
  seen:=array_append(seen,sid);insert into budget_boq_private.source_po_advance_raw(revision_id,source_receipt_id,receipt_date,amount_incl_vat,active) values(rid,sid,dt,amt,true) on conflict(revision_id,source_receipt_id) do update set receipt_date=excluded.receipt_date,amount_incl_vat=excluded.amount_incl_vat,active=true;
 end loop;
 update budget_boq_private.source_po_advance_raw set active=false where revision_id=rid and not source_receipt_id=any(seen) and active;
 update budget_boq_private.source_po_advance_sync set source_version=version,last_snapshot=canon,last_synced_at=clock_timestamp() where revision_id=rid;
 perform budget_boq_private.rebuild_po_advance(rid);
 insert into budget_boq_private.audit_event(revision_id,event_type,actor,detail) values(rid,'source_po_advance_reconciled',auth.uid(),jsonb_build_object('source_po',source_po,'version',version,'rows',jsonb_array_length(canon)));end$$;
create function budget_boq_private.set_po_advance_manual(rid bigint,p_receipt bigint,lines jsonb,reason text) returns void language plpgsql set search_path='' as $$
declare r budget_boq_private.revision;c budget_boq_private.contract;z budget_boq_private.source_po_advance_raw;x jsonb;d bigint;amt numeric;total numeric:=0;seen bigint[]:='{}';begin
 r:=budget_boq_private.lock_revision(rid);select * into c from budget_boq_private.contract where id=r.contract_id;
 if auth.uid() is null or not workspace_org_private.shared_data_finance(c.company_id) then raise exception 'Finance Manager required' using errcode='42501';end if;
 select * into z from budget_boq_private.source_po_advance_raw where id=p_receipt and revision_id=rid and active and receipt_date is not null;
 if not found or length(btrim(coalesce(reason,''))) not between 1 and 500 or jsonb_typeof(lines) is distinct from 'array' then raise exception 'Dated source receipt and reason required';end if;
 delete from budget_boq_private.source_po_advance_manual where receipt_id=p_receipt;
 for x in select value from jsonb_array_elements(lines) loop d:=(x->>'department_id')::bigint;amt:=(x->>'amount')::numeric;if d is null or d=any(seen) or not exists(select 1 from budget_boq_private.contract_departments where contract_id=c.id and department_id=d) or amt is null or amt<=0 or amt<>round(amt,2) then raise exception 'Invalid manual PO advance allocation';end if;seen:=array_append(seen,d);total:=total+amt;insert into budget_boq_private.source_po_advance_manual values(p_receipt,d,amt,auth.uid(),btrim(reason));end loop;
 if total<>z.amount_incl_vat then raise exception 'Manual allocation must match official receipt';end if;
 perform budget_boq_private.rebuild_po_advance(rid);
 insert into budget_boq_private.audit_event(revision_id,event_type,actor,detail) values(rid,'source_po_advance_manual',auth.uid(),jsonb_build_object('source_receipt',z.source_receipt_id,'reason',reason));end$$;
create or replace view budget_boq_private.department_advance_receipts as
select r.revision_id,r.id receipt_id,r.source_receipt_key,r.receipt_date,'advance'::text kind,a.department_id,sum(x.amount_incl_vat) actual_cash_incl_vat from budget_boq_private.advance_receipt r join budget_boq_private.advance_receipt_allocation x on x.receipt_id=r.id join budget_boq_private.allocation a on a.id=x.allocation_id where not exists(select 1 from budget_boq_private.source_po_advance_sync s where s.revision_id=r.revision_id) group by r.revision_id,r.id,r.source_receipt_key,r.receipt_date,a.department_id
union all select r.revision_id,r.id,'source:'||s.source_po_key||':advance:'||r.source_receipt_id,r.receipt_date,'advance',x.department_id,x.amount_incl_vat from budget_boq_private.source_po_advance_raw r join budget_boq_private.source_po_advance_sync s on s.revision_id=r.revision_id join budget_boq_private.source_po_advance_split x on x.receipt_id=r.id where r.active and r.receipt_date is not null;
create function budget_boq_private.no_manual_po_advance() returns trigger language plpgsql set search_path='' as $$begin if exists(select 1 from budget_boq_private.source_po_advance_sync s where s.revision_id=new.revision_id) then raise exception 'Use authoritative PO advance receipts';end if;return new;end$$;
create trigger no_manual_po_advance before insert or update on budget_boq_private.advance_receipt for each row execute function budget_boq_private.no_manual_po_advance();
create view budget_boq_private.source_po_advance_reconciliation as select r.revision_id,r.id,r.receipt_date,r.amount_incl_vat,coalesce((select sum(x.amount_incl_vat) from budget_boq_private.source_po_advance_split x where x.receipt_id=r.id),0) allocated from budget_boq_private.source_po_advance_raw r where active;
alter table budget_boq_private.source_po_advance_sync enable row level security;alter table budget_boq_private.source_po_advance_raw enable row level security;alter table budget_boq_private.source_po_advance_split enable row level security;alter table budget_boq_private.source_po_advance_manual enable row level security;
revoke all on all functions in schema budget_boq_private from public,anon,authenticated;revoke all on all tables in schema budget_boq_private from public,anon,authenticated;

-- boq-source-report-prototype.sql
-- Isolated candidate only. Load after the portal RPC and source sync prototypes.
create or replace function public.project_budget_boq_cash_report(p_revision bigint,p_budget uuid default null,p_from date default null,p_to date default null,p_offset integer default 0,p_limit integer default 50) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare r budget_boq_private.revision;c budget_boq_private.contract;b project_budget_live.budgets;dep bigint;finance boolean;res jsonb;pending numeric;undated numeric;awaiting int;oldest timestamptz;unallocated_count int;po_pending numeric;po_undated numeric;po_count int;po_awaiting int;po_sync timestamptz;begin
 perform budget_v2.require_operations_identity();perform project_budget_live.workflow_actor_session();select * into r from budget_boq_private.revision where id=p_revision;if not found then raise exception 'Unknown contract revision';end if;select * into c from budget_boq_private.contract where id=r.contract_id;finance:=workspace_org_private.shared_data_finance(c.company_id);
 if p_budget is not null then b:=budget_boq_private.require_budget(p_budget);if b.workflow_company_id is distinct from c.company_id or b.reference_project_id is distinct from c.project_id or coalesce(b.reference_order_id,b.source_order_id) is distinct from c.order_id or (c.order_id is null and c.preliminary_budget_id is distinct from p_budget) then raise exception 'Budget outside contract' using errcode='42501';end if;dep:=b.workflow_owner_department_id;elsif not finance then raise exception 'Finance permission required' using errcode='42501';end if;
 if p_from>p_to or p_offset<0 or p_limit not between 1 and 100 then raise exception 'Invalid date range or page';end if;
 with base as materialized (select * from budget_boq_private.department_receipts where revision_id=r.id union all select * from budget_boq_private.department_advance_receipts where revision_id=r.id), scoped as materialized(select * from base where (dep is null or department_id=dep) and receipt_date is not null and (p_from is null or receipt_date>=p_from) and (p_to is null or receipt_date<=p_to))
 select jsonb_build_object('total_cash',coalesce(sum(actual_cash_incl_vat),0),'regular_cash',coalesce(sum(actual_cash_incl_vat) filter(where kind='regular'),0),'retention_cash',coalesce(sum(actual_cash_incl_vat) filter(where kind='retention'),0),'advance_cash',coalesce(sum(actual_cash_incl_vat) filter(where kind='advance'),0),'count',count(*),'rows',coalesce((select jsonb_agg(to_jsonb(s) order by receipt_date desc,kind,receipt_id desc,source_receipt_key,department_id) from (select * from scoped order by receipt_date desc,kind,receipt_id desc,source_receipt_key,department_id offset p_offset limit p_limit) s),'[]')) into res from scoped;
 -- Keep authoritative source total separate from departmental allocations. Never
 -- attribute an unresolved amount to a department or omit it from company cash.
 select coalesce(sum(z.amount_incl_vat-z.allocated) filter(where z.receipt_date is not null and (p_from is null or z.receipt_date>=p_from) and (p_to is null or z.receipt_date<=p_to)),0),
 coalesce(sum(z.amount_incl_vat) filter(where z.receipt_date is null),0),
 count(*) filter(where z.receipt_date is not null and z.amount_incl_vat<>z.allocated and (p_from is null or z.receipt_date>=p_from) and (p_to is null or z.receipt_date<=p_to))
 into pending,undated,unallocated_count from budget_boq_private.source_receipt_reconciliation z where z.revision_id=r.id and (dep is null or exists(select 1 from budget_boq_private.invoice_cash_line l where l.invoice_id=z.invoice_id and l.department_id=dep));
 select count(*) filter(where s.status='awaiting_source'),min(s.last_synced_at) into awaiting,oldest from budget_boq_private.source_invoice_sync s where s.revision_id=r.id and (dep is null or exists(select 1 from budget_boq_private.invoice_cash_line l where l.invoice_id=s.invoice_id and l.department_id=dep));
 select coalesce(sum(z.amount_incl_vat-z.allocated) filter(where z.receipt_date is not null and (p_from is null or z.receipt_date>=p_from) and (p_to is null or z.receipt_date<=p_to)),0),coalesce(sum(z.amount_incl_vat) filter(where z.receipt_date is null),0),count(*) filter(where z.receipt_date is not null and z.amount_incl_vat<>z.allocated and (p_from is null or z.receipt_date>=p_from) and (p_to is null or z.receipt_date<=p_to)) into po_pending,po_undated,po_count from budget_boq_private.source_po_advance_reconciliation z where z.revision_id=r.id;
 select count(*) filter(where last_synced_at is null),min(last_synced_at) into po_awaiting,po_sync from budget_boq_private.source_po_advance_sync where revision_id=r.id;
 pending:=pending+po_pending;undated:=undated+po_undated;unallocated_count:=unallocated_count+po_count;awaiting:=awaiting+po_awaiting;oldest:=least(oldest,po_sync);
 return res||jsonb_build_object('allocated_cash',(res->>'total_cash')::numeric,'total_cash',(res->>'total_cash')::numeric+case when dep is null and finance then pending else 0 end,'unallocated_cash',case when dep is null and finance then pending else null end,'undated_cash',case when dep is null and finance then undated else null end,'source_reconciliation_required',unallocated_count>0,'source_awaiting_count',awaiting,'source_oldest_sync',oldest,'source_status',case when awaiting>0 then 'awaiting_source' when unallocated_count>0 then 'needs_allocation' when oldest is null then 'not_connected' else 'snapshot_only' end);
end$$;


-- boq-control-report-prototype.sql
-- BOQ control summary (separate from legacy Master Budget until all sources reconcile).
-- All aggregates stay in PostgreSQL; rows are limited to departments on one contract.
create function public.project_budget_boq_control_summary(p_revision bigint,p_budget uuid default null) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare r budget_boq_private.revision;c budget_boq_private.contract;b project_budget_live.budgets;finance boolean;dep bigint;res jsonb;begin
 perform budget_v2.require_operations_identity();perform project_budget_live.workflow_actor_session();
 select * into r from budget_boq_private.revision where id=p_revision;if not found then raise exception 'Unknown contract revision';end if;
 select * into c from budget_boq_private.contract where id=r.contract_id;finance:=workspace_org_private.shared_data_finance(c.company_id);
 if p_budget is not null then b:=budget_boq_private.require_budget(p_budget);
 if b.workflow_company_id is distinct from c.company_id or b.reference_project_id is distinct from c.project_id or coalesce(b.reference_order_id,b.source_order_id) is distinct from c.order_id or (c.order_id is null and c.preliminary_budget_id is distinct from p_budget) then raise exception 'Budget outside contract' using errcode='42501';end if;
 dep:=b.workflow_owner_department_id;elsif not finance then raise exception 'Finance permission required' using errcode='42501';end if;
 with ds as materialized(select d.department_id,d.responsibility from budget_boq_private.contract_departments d where d.contract_id=c.id and (dep is null or d.department_id=dep)),
 alloc as (select department_id,sum(amount) revenue,sum(advance_share) advance from budget_boq_private.allocation where revision_id=r.id group by department_id),
 work as (select p.department_id,count(*) work_items,count(*) filter(where p.state='approved') approved_work_items from budget_boq_private.work_item w join budget_boq_private.budget_plan p on p.revision_id=w.revision_id and p.budget_id=w.budget_id where w.revision_id=r.id group by p.department_id),
 entitled as (select a.department_id,sum(e.cap) planned,sum(z.earned) certified from budget_boq_private.entitlement e join budget_boq_private.allocation a on a.id=e.allocation_id join budget_boq_private.earned z on z.entitlement_id=e.id where e.revision_id=r.id group by a.department_id),
 billed as (select a.department_id,sum(i.amount) linked,sum(i.amount) filter(where cb.invoice_id is not null) reconciled from budget_boq_private.invoice_application i join budget_boq_private.entitlement e on e.id=i.entitlement_id join budget_boq_private.allocation a on a.id=e.allocation_id left join budget_boq_private.invoice_cash_basis cb on cb.invoice_id=i.invoice_id where i.revision_id=r.id group by a.department_id),
 advance as (select a.department_id,sum(i.amount) linked,sum(i.amount) filter(where cb.advance_invoice_id is not null) reconciled from budget_boq_private.advance_invoice_allocation i join budget_boq_private.allocation a on a.id=i.allocation_id left join budget_boq_private.advance_cash_basis cb on cb.advance_invoice_id=i.advance_invoice_id where i.revision_id=r.id group by a.department_id),
 collected as (select department_id,sum(actual_cash_incl_vat) amount from (select * from budget_boq_private.department_receipts where revision_id=r.id and receipt_date is not null union all select * from budget_boq_private.department_advance_receipts where revision_id=r.id and receipt_date is not null) q group by department_id),
 rows as (select d.*,coalesce(a.revenue,0) allocated_revenue,coalesce(a.advance,0) advance_plan,coalesce(w.work_items,0) work_items,coalesce(w.approved_work_items,0) approved_work_items,coalesce(e.planned,0) planned_regular,coalesce(e.certified,0) certified_earned,coalesce(i.linked,0) linked_regular_invoice,coalesce(i.reconciled,0) reconciled_regular_invoice,coalesce(v.linked,0) linked_advance_invoice,coalesce(v.reconciled,0) reconciled_advance_invoice,coalesce(z.amount,0) allocated_cash_incl_vat from ds d left join alloc a using(department_id) left join work w using(department_id) left join entitled e using(department_id) left join billed i using(department_id) left join advance v using(department_id) left join collected z using(department_id))
 select jsonb_build_object('rows',coalesce(jsonb_agg(to_jsonb(rows) order by responsibility,department_id),'[]'),'totals',jsonb_build_object('allocated_revenue',coalesce(sum(allocated_revenue),0),'planned_regular',coalesce(sum(planned_regular),0),'certified_earned',coalesce(sum(certified_earned),0),'linked_regular_invoice',coalesce(sum(linked_regular_invoice),0),'reconciled_regular_invoice',coalesce(sum(reconciled_regular_invoice),0),'linked_advance_invoice',coalesce(sum(linked_advance_invoice),0),'allocated_cash_incl_vat',coalesce(sum(allocated_cash_incl_vat),0))) into res from rows;
 return res||jsonb_build_object('cash_report',public.project_budget_boq_cash_report(p_revision,p_budget,null,null,0,1)-'rows');
end$$;
revoke all on function public.project_budget_boq_control_summary(bigint,uuid) from public,anon,authenticated;
grant execute on function public.project_budget_boq_control_summary(bigint,uuid) to authenticated;

-- boq-portfolio-report-prototype.sql
-- Normalized BOQ portfolio supplement (not a replacement for legacy Master Budget).
-- Scope is explicit company and Finance-only. All values aggregate on the server.
create function public.project_budget_boq_portfolio(p_company uuid,p_scope text default 'project',p_after text default null,p_limit integer default 50) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare res jsonb;begin
 perform budget_v2.require_operations_identity();perform project_budget_live.workflow_actor_session();
 if p_company is null or not workspace_org_private.shared_data_finance(p_company) then raise exception 'Finance permission required for selected company' using errcode='42501';end if;
 if p_scope not in ('project','department','company') or p_limit not between 1 and 100 then raise exception 'Invalid portfolio scope';end if;
 with revisions as materialized(select r.id,c.project_id,c.company_id from budget_boq_private.revision r join budget_boq_private.contract c on c.id=r.contract_id where c.company_id=p_company and r.state='approved'),
 events as (
  select r.id,r.project_id,a.department_id,'revenue'::text metric,sum(a.amount) amount from revisions r join budget_boq_private.allocation a on a.revision_id=r.id group by r.id,r.project_id,a.department_id
  union all select r.id,r.project_id,a.department_id,'planned',sum(e.cap) from revisions r join budget_boq_private.entitlement e on e.revision_id=r.id join budget_boq_private.allocation a on a.id=e.allocation_id group by r.id,r.project_id,a.department_id
  union all select r.id,r.project_id,a.department_id,'certified',sum(z.earned) from revisions r join budget_boq_private.entitlement e on e.revision_id=r.id join budget_boq_private.earned z on z.entitlement_id=e.id join budget_boq_private.allocation a on a.id=e.allocation_id group by r.id,r.project_id,a.department_id
  union all select r.id,r.project_id,a.department_id,'linked_invoice',sum(i.amount) from revisions r join budget_boq_private.invoice_application i on i.revision_id=r.id join budget_boq_private.entitlement e on e.id=i.entitlement_id join budget_boq_private.allocation a on a.id=e.allocation_id group by r.id,r.project_id,a.department_id
  union all select r.id,r.project_id,a.department_id,'reconciled_invoice',sum(i.amount) from revisions r join budget_boq_private.invoice_application i on i.revision_id=r.id join budget_boq_private.invoice_cash_basis cb on cb.invoice_id=i.invoice_id join budget_boq_private.entitlement e on e.id=i.entitlement_id join budget_boq_private.allocation a on a.id=e.allocation_id group by r.id,r.project_id,a.department_id
  union all select r.id,r.project_id,a.department_id,'advance_invoice',sum(i.amount) from revisions r join budget_boq_private.advance_invoice_allocation i on i.revision_id=r.id join budget_boq_private.allocation a on a.id=i.allocation_id group by r.id,r.project_id,a.department_id
  union all select r.id,r.project_id,x.department_id,'cash',sum(x.actual_cash_incl_vat) from revisions r join budget_boq_private.department_receipts x on x.revision_id=r.id where x.receipt_date is not null group by r.id,r.project_id,x.department_id
  union all select r.id,r.project_id,x.department_id,'cash',sum(x.actual_cash_incl_vat) from revisions r join budget_boq_private.department_advance_receipts x on x.revision_id=r.id where x.receipt_date is not null group by r.id,r.project_id,x.department_id
  union all select r.id,r.project_id,null::bigint,'unallocated_cash',sum(x.amount_incl_vat-x.allocated) from revisions r join budget_boq_private.source_receipt_reconciliation x on x.revision_id=r.id where x.receipt_date is not null and x.amount_incl_vat<>x.allocated group by r.id,r.project_id
  union all select r.id,r.project_id,null::bigint,'unallocated_cash',sum(x.amount_incl_vat-x.allocated) from revisions r join budget_boq_private.source_po_advance_reconciliation x on x.revision_id=r.id where x.receipt_date is not null and x.amount_incl_vat<>x.allocated group by r.id,r.project_id
  union all select r.id,r.project_id,null::bigint,'undated_cash',sum(x.amount_incl_vat) from revisions r join budget_boq_private.source_receipt_reconciliation x on x.revision_id=r.id where x.receipt_date is null group by r.id,r.project_id
  union all select r.id,r.project_id,null::bigint,'undated_cash',sum(x.amount_incl_vat) from revisions r join budget_boq_private.source_po_advance_reconciliation x on x.revision_id=r.id where x.receipt_date is null group by r.id,r.project_id
 ), grouped as materialized(select case p_scope when 'project' then project_id::text when 'department' then coalesce(department_id::text,'UNALLOCATED') else p_company::text end group_key,metric,sum(amount) amount from events group by 1,2),
 rows as materialized(select g.group_key,case when p_scope='department' and g.group_key='UNALLOCATED' then 'Unallocated official cash' when p_scope='project' then coalesce((select p.name from budget_v2.projects p where p.id::text=g.group_key),g.group_key) when p_scope='department' then coalesce((select d.name from budget_v2.departments d where d.id::text=g.group_key),g.group_key) else coalesce((select c.name from pras_private.companies c where c.id=p_company),g.group_key) end label,g.measures from (select group_key,jsonb_object_agg(metric,amount) measures from grouped group by group_key) g),
 page as (select * from rows where p_after is null or group_key>p_after order by group_key limit p_limit+1),
 totals as (select metric,sum(amount) amount from grouped group by metric)
 select jsonb_build_object('rows',coalesce((select jsonb_agg(to_jsonb(p) order by p.group_key) from (select * from page order by group_key limit p_limit) p),'[]'),'next_after',case when (select count(*) from page)>p_limit then (select max(group_key) from (select * from page order by group_key limit p_limit) p) else null end,'totals',coalesce((select jsonb_object_agg(metric,amount) from totals),'{}'),'approved_contracts',(select count(*) from revisions),'scope',p_scope,'warning','BOQ only; actual cash includes VAT. Existing Master Budget, common overheads and intercompany eliminations are separate.') into res;
 return res;end$$;
revoke all on function public.project_budget_boq_portfolio(uuid,text,text,integer) from public,anon,authenticated;
grant execute on function public.project_budget_boq_portfolio(uuid,text,text,integer) to authenticated;

-- boq-live-source-controller.sql
-- Candidate BOQ controller. Uses the deployed private read-only transport.
-- No source writes and no caller-supplied source amounts. Deploy only with tested BOQ release.
create function budget_boq_private.exact_cent_split(p_total numeric,p_weights numeric[]) returns numeric[]
language plpgsql immutable set search_path='' as $$
declare total_weight numeric; result numeric[];begin
 if p_total is null or p_total<0 or p_total<>round(p_total,2) or coalesce(cardinality(p_weights),0)=0 or exists(select 1 from unnest(p_weights) x where x is null or x<0) then raise exception 'Invalid official allocation inputs';end if;
 select sum(w) into total_weight from unnest(p_weights) w;
 if p_total=0 then return array_fill(0::numeric,array[cardinality(p_weights)]);end if;
 if total_weight<=0 then raise exception 'Official amount has no allocation basis';end if;
 with w as (select weight,ord,p_total*weight/total_weight exact,floor(p_total*weight/total_weight*100)/100 base from unnest(p_weights) with ordinality u(weight,ord)),
 rank as (select *,row_number() over(order by exact-base desc,ord) rn,round((p_total-sum(base) over())*100)::bigint cents from w)
 select array_agg(base+case when rn<=cents then .01 else 0 end order by ord) into result from rank;
 return result;end$$;
create function budget_boq_private.official_invoice_cash_payload(rid bigint,iid bigint,p_invoice jsonb) returns jsonb
language plpgsql stable set search_path='' as $$
declare ref budget_boq_private.invoice_reference;preview jsonb;gross numeric;vat_total numeric;adv numeric;adv_vat numeric;held numeric;held_vat numeric;rate numeric;app_ids bigint[];amounts numeric[];adv_amounts numeric[];remaining numeric[];adv_vats numeric[];remaining_vats numeric[];holds numeric[];hold_vats numeric[];lines jsonb;begin
 select * into ref from budget_boq_private.invoice_reference where id=iid and revision_id=rid;
 if not found then raise exception 'Unknown target invoice reference';end if;
 if nullif(btrim(p_invoice->>'invoice_no'),'') is null or lower(btrim(p_invoice->>'invoice_no')) is distinct from lower(btrim(ref.invoice_ref)) then raise exception 'Official invoice reference does not match';end if;
 if nullif(p_invoice->>'invoice_date','')::date is distinct from ref.invoice_date then raise exception 'Official invoice date requires Finance reconciliation';end if;
 gross:=(p_invoice->>'invoice_amount')::numeric;adv:=coalesce((p_invoice->>'advance_amortisation')::numeric,0);
 held:=coalesce((p_invoice->>'retention_amount')::numeric,0);held_vat:=coalesce((p_invoice->>'retention_vat')::numeric,0);
 rate:=case when coalesce((p_invoice->>'vat')::boolean,false) then .15 else 0 end;
 if gross is null or gross<=0 or gross<>round(gross,2) or gross is distinct from ref.amount or adv<0 or adv<>round(adv,2) or adv is distinct from ref.advance_applied or held<0 or held<>round(held,2) or held_vat<0 or held_vat<>round(held_vat,2) or held+adv>gross then raise exception 'Official totals differ from the certified invoice; Finance reconciliation required';end if;
 vat_total:=round(gross*rate,2);adv_vat:=vat_total-round((gross-adv)*rate,2);
 if held_vat+adv_vat>vat_total then raise exception 'Official VAT withholding does not reconcile';end if;
 preview:=budget_boq_private.invoice_cash_preview(rid,iid);
 select array_agg(a.id order by a.id),array_agg(a.amount order by a.id),array_agg((j.x->>'advance_before_vat')::numeric order by a.id)
 into app_ids,amounts,adv_amounts from budget_boq_private.invoice_application a join lateral(select x from jsonb_array_elements(preview->'lines') x where (x->>'application_id')::bigint=a.id) j on true where a.invoice_id=iid;
 if coalesce(cardinality(app_ids),0)=0 or (select sum(z) from unnest(amounts) z) is distinct from gross or (select sum(z) from unnest(adv_amounts) z) is distinct from adv then raise exception 'Official invoice applications do not reconcile';end if;
 select array_agg(amounts[i]-adv_amounts[i] order by i) into remaining from generate_subscripts(amounts,1) i;
 if exists(select 1 from unnest(remaining) w where w<0) then raise exception 'Advance exceeds allocated gross';end if;
 adv_vats:=budget_boq_private.exact_cent_split(adv_vat,adv_amounts);
 remaining_vats:=budget_boq_private.exact_cent_split(vat_total-adv_vat,remaining);
 holds:=budget_boq_private.exact_cent_split(held,remaining);
 hold_vats:=budget_boq_private.exact_cent_split(held_vat,remaining_vats);
 select jsonb_agg(jsonb_build_object('application_id',app_ids[i],'vat',adv_vats[i]+remaining_vats[i],'retention',holds[i],'retention_vat',hold_vats[i],'advance_before_vat',adv_amounts[i],'advance_vat',adv_vats[i]) order by app_ids[i]) into lines from generate_subscripts(app_ids,1) i;
 return jsonb_build_object('gross',gross+vat_total,'net',gross+vat_total-adv-adv_vat-held-held_vat,'lines',lines);
end$$;
-- Status is persisted separately from receipt facts. A changed official invoice
-- is not silently accepted or presented as a new receipt. No prior financial facts are deleted.
create table budget_boq_private.official_source_refresh_state(
 revision_id bigint not null references budget_boq_private.revision(id),
 source_kind text not null check(source_kind in('invoice','advance')),
 target_key bigint not null,
 last_attempt timestamptz not null default clock_timestamp(),
 status text not null check(status in('current','reconciliation_required','source_unavailable')),
 legacy_advance_without_receipt numeric(18,2),
 detail text,primary key(revision_id,source_kind,target_key)
);
alter table budget_boq_private.official_source_refresh_state enable row level security;
revoke all on budget_boq_private.official_source_refresh_state from public,anon,authenticated,service_role;
create function public.project_budget_boq_sync_official_invoice(p_revision bigint,p_invoice bigint,p_source_invoice bigint,p_policy text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare r budget_boq_private.revision;c budget_boq_private.contract;m finance_boq_bridge_private.order_mapping;ref budget_boq_private.invoice_reference;src jsonb;cash jsonb;prior budget_boq_private.source_invoice_sync;b budget_boq_private.invoice_cash_basis;canonical jsonb;state text;err text;begin
 perform budget_v2.require_operations_identity();perform project_budget_live.workflow_actor_session();
 r:=budget_boq_private.lock_revision(p_revision);select * into c from budget_boq_private.contract where id=r.contract_id;
 if auth.uid() is null or not workspace_org_private.shared_data_finance(c.company_id) then raise exception 'Finance Manager required' using errcode='42501';end if;
 if c.order_id is null or p_source_invoice is null or p_source_invoice<=0 or p_policy is null or p_policy not in('proportional','manual') then raise exception 'Exact source and allocation policy are required';end if;
 m:=finance_boq_bridge_private.require_mapping(c.order_id,true);
 if m.target_company_id<>c.company_id then raise exception 'Source mapping outside company' using errcode='42501';end if;
 select * into ref from budget_boq_private.invoice_reference where id=p_invoice and revision_id=p_revision;if not found then raise exception 'Invoice outside revision';end if;
 select * into prior from budget_boq_private.source_invoice_sync where invoice_id=p_invoice and revision_id=p_revision;
 if found and (prior.source_invoice_key<>('invoice-system:'||p_source_invoice) or prior.source_order_key<>('invoice-system:po:'||m.source_po_id) or prior.policy<>p_policy) then raise exception 'Existing source binding or allocation policy cannot be silently changed';end if;
 begin
   src:=finance_boq_bridge_private.fetch_source('invoice',m.source_po_id,p_source_invoice,m.exact_source_erp);
 exception when others then
   insert into budget_boq_private.official_source_refresh_state(revision_id,source_kind,target_key,status,detail) values(p_revision,'invoice',p_invoice,'source_unavailable','Official source read failed; last recognized data is not current') on conflict(revision_id,source_kind,target_key) do update set status=excluded.status,detail=excluded.detail,last_attempt=clock_timestamp();
   return jsonb_build_object('ok',false,'status','source_unavailable');
 end;
 begin
   if src->>'source_order_key' is distinct from ('invoice-system:po:'||m.source_po_id) or src->>'source_invoice_key' is distinct from ('invoice-system:'||p_source_invoice) or src#>>'{invoice,pos_id}' is distinct from m.source_po_id::text or src#>>'{invoice,id}' is distinct from p_source_invoice::text or src#>>'{invoice,erp_code}' is distinct from m.exact_source_erp then raise exception 'Official source identity mismatch';end if;
   cash:=budget_boq_private.official_invoice_cash_payload(p_revision,p_invoice,src->'invoice');
   select * into b from budget_boq_private.invoice_cash_basis where invoice_id=p_invoice;
   if found then
      select jsonb_agg(jsonb_build_object('application_id',l.application_id,'vat',l.vat,'retention',l.retention,'retention_vat',l.retention_vat,'advance_before_vat',l.advance_before_vat,'advance_vat',l.advance_vat) order by l.application_id) into canonical from budget_boq_private.invoice_cash_line l where l.invoice_id=p_invoice;
      if b.source_invoice_key is distinct from src->>'source_invoice_key' or b.source_gross_incl_vat is distinct from (cash->>'gross')::numeric or b.source_regular_net is distinct from (cash->>'net')::numeric or canonical is distinct from cash->'lines' then raise exception 'Official totals changed; Finance reconciliation required';end if;
   else perform budget_boq_private.confirm_invoice_cash_basis(p_revision,p_invoice,src->>'source_invoice_key',(cash->>'gross')::numeric,(cash->>'net')::numeric,cash->'lines');end if;
   if prior.invoice_id is null then perform budget_boq_private.bind_source_invoice(p_revision,p_invoice,src->>'source_invoice_key',src->>'source_order_key',p_policy);end if;
   perform budget_boq_private.sync_source_receipts(p_revision,p_invoice,src->>'source_invoice_key',src->>'source_order_key',coalesce(prior.source_version,-1)+1,src->'rows');
 exception when others then
   insert into budget_boq_private.official_source_refresh_state(revision_id,source_kind,target_key,status,detail) values(p_revision,'invoice',p_invoice,'reconciliation_required','Official identity, totals or receipt allocation requires Finance reconciliation') on conflict(revision_id,source_kind,target_key) do update set status=excluded.status,detail=excluded.detail,last_attempt=clock_timestamp();
   return jsonb_build_object('ok',false,'status','reconciliation_required');
 end;
 insert into budget_boq_private.official_source_refresh_state(revision_id,source_kind,target_key,status) values(p_revision,'invoice',p_invoice,'current') on conflict(revision_id,source_kind,target_key) do update set status='current',detail=null,last_attempt=clock_timestamp();
 select status into state from budget_boq_private.source_invoice_sync where invoice_id=p_invoice;
 return jsonb_build_object('ok',true,'status',state,'receipts',jsonb_array_length(src->'rows'));
end$$;
create function public.project_budget_boq_sync_official_advance(p_revision bigint,p_policy text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare r budget_boq_private.revision;c budget_boq_private.contract;m finance_boq_bridge_private.order_mapping;src jsonb;s budget_boq_private.source_po_advance_sync;legacy numeric;dated_rows numeric;legacy_gap numeric;begin
 perform budget_v2.require_operations_identity();perform project_budget_live.workflow_actor_session();r:=budget_boq_private.lock_revision(p_revision);select * into c from budget_boq_private.contract where id=r.contract_id;
 if auth.uid() is null or not workspace_org_private.shared_data_finance(c.company_id) then raise exception 'Finance Manager required' using errcode='42501';end if;
 if c.order_id is null or p_policy is null or p_policy not in('proportional','manual') then raise exception 'Exact source and allocation policy are required';end if;
 m:=finance_boq_bridge_private.require_mapping(c.order_id,true);
 if m.target_company_id<>c.company_id then raise exception 'Source mapping outside company' using errcode='42501';end if;
 select * into s from budget_boq_private.source_po_advance_sync where revision_id=p_revision;
 if found and (s.source_po_key<>('invoice-system:po:'||m.source_po_id) or s.policy<>p_policy) then raise exception 'Existing source binding or allocation policy cannot be silently changed';end if;
 begin src:=finance_boq_bridge_private.fetch_source('advance',m.source_po_id,null,m.exact_source_erp);
 exception when others then
 insert into budget_boq_private.official_source_refresh_state(revision_id,source_kind,target_key,status,detail) values(p_revision,'advance',0,'source_unavailable','Official source read failed') on conflict(revision_id,source_kind,target_key) do update set status=excluded.status,detail=excluded.detail,last_attempt=clock_timestamp();return jsonb_build_object('ok',false,'status','source_unavailable');end;
 begin
 if src->>'source_order_key' is distinct from ('invoice-system:po:'||m.source_po_id) then raise exception 'Source identity mismatch';end if;
 if s.revision_id is null then perform budget_boq_private.bind_po_advance(p_revision,src->>'source_order_key',p_policy);end if;
 perform budget_boq_private.sync_po_advance(p_revision,src->>'source_order_key',coalesce(s.source_version,-1)+1,src->'rows');
 legacy:=coalesce((src->>'legacy_advance_recorded')::numeric,0);
 select coalesce(sum((x->>'amount')::numeric),0) into dated_rows from jsonb_array_elements(src->'rows') x;
 legacy_gap:=greatest(0,legacy-dated_rows);
 exception when others then
 insert into budget_boq_private.official_source_refresh_state(revision_id,source_kind,target_key,status,detail) values(p_revision,'advance',0,'reconciliation_required','Official PO advance requires Finance reconciliation') on conflict(revision_id,source_kind,target_key) do update set status=excluded.status,detail=excluded.detail,last_attempt=clock_timestamp();return jsonb_build_object('ok',false,'status','reconciliation_required');end;
 insert into budget_boq_private.official_source_refresh_state(revision_id,source_kind,target_key,status,legacy_advance_without_receipt,detail) values(p_revision,'advance',0,case when legacy_gap>0 then 'reconciliation_required' else 'current' end,legacy_gap,case when legacy_gap>0 then 'Legacy PO amount lacks individual receipt transactions and dates; excluded from dated cash' else null end) on conflict(revision_id,source_kind,target_key) do update set status=excluded.status,legacy_advance_without_receipt=excluded.legacy_advance_without_receipt,detail=excluded.detail,last_attempt=clock_timestamp();
 return jsonb_build_object('ok',true,'status',case when legacy_gap>0 then 'reconciliation_required' else 'current' end,'receipts',jsonb_array_length(src->'rows'),'unreconciled_legacy_advance',legacy_gap);
end$$;
create function public.project_budget_boq_official_source_status(p_revision bigint)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare r budget_boq_private.revision;c budget_boq_private.contract;result jsonb;begin
 perform budget_v2.require_operations_identity();perform project_budget_live.workflow_actor_session();select * into r from budget_boq_private.revision where id=p_revision;if not found then raise exception 'Unknown revision';end if;select * into c from budget_boq_private.contract where id=r.contract_id;
 if auth.uid() is null or not workspace_org_private.shared_data_finance(c.company_id) then raise exception 'Finance Manager required' using errcode='42501';end if;
 select coalesce(jsonb_agg(to_jsonb(x) order by source_kind,target_key),'[]') into result from (select source_kind,target_key,last_attempt,status,detail,legacy_advance_without_receipt from budget_boq_private.official_source_refresh_state where revision_id=p_revision) x;return result;
end$$;
-- Pending source allocations are scoped and paged; only Finance can assign.
create function public.project_budget_boq_pending_source_allocations(p_revision bigint,p_kind text,p_after bigint default null,p_limit int default 50)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare r budget_boq_private.revision;c budget_boq_private.contract;rows jsonb;begin
 perform budget_v2.require_operations_identity();perform project_budget_live.workflow_actor_session();
 select * into r from budget_boq_private.revision where id=p_revision;if not found then raise exception 'Unknown revision';end if;select * into c from budget_boq_private.contract where id=r.contract_id;
 if auth.uid() is null or not workspace_org_private.shared_data_finance(c.company_id) then raise exception 'Finance Manager required' using errcode='42501';end if;
 if p_limit is null or p_limit not between 1 and 50 or p_kind is null or p_kind not in ('invoice','advance') then raise exception 'Invalid page';end if;
 if p_kind='invoice' then
 select coalesce(jsonb_agg(to_jsonb(z) order by z.receipt_id),'[]') into rows from
 (select v.receipt_id,v.source_receipt_id,v.receipt_date,v.kind,v.amount_incl_vat,v.allocated,(select jsonb_agg(jsonb_build_object('application_id',l.application_id,'department_id',l.department_id,'capacity',case when v.kind='regular' then l.net_regular else l.retention+l.retention_vat end) order by l.application_id) from budget_boq_private.invoice_cash_line l where l.invoice_id=v.invoice_id) options from budget_boq_private.source_receipt_reconciliation v where v.revision_id=p_revision and v.receipt_date is not null and v.amount_incl_vat<>v.allocated and (p_after is null or v.receipt_id>p_after) order by v.receipt_id limit p_limit+1) z;
 else
 select coalesce(jsonb_agg(to_jsonb(z) order by z.receipt_id),'[]') into rows from
 (select v.id receipt_id,raw.source_receipt_id,v.receipt_date,'advance' kind,v.amount_incl_vat,v.allocated,(select jsonb_agg(jsonb_build_object('department_id',d.department_id,'advance_plan',d.advance_plan) order by d.department_id) from (select department_id,sum(advance_share) advance_plan from budget_boq_private.allocation where revision_id=p_revision group by department_id) d) options from budget_boq_private.source_po_advance_reconciliation v join budget_boq_private.source_po_advance_raw raw on raw.id=v.id where v.revision_id=p_revision and v.receipt_date is not null and v.amount_incl_vat<>v.allocated and (p_after is null or v.id>p_after) order by v.id limit p_limit+1) z;
 end if;
 return jsonb_build_object('rows',case when jsonb_array_length(rows)>p_limit then rows-p_limit else rows end,'next_after',case when jsonb_array_length(rows)>p_limit then rows->(p_limit-1)->>'receipt_id' else null end);
end$$;
create function public.project_budget_boq_assign_source_receipt(p_revision bigint,p_kind text,p_receipt bigint,p_expected_amount numeric,p_lines jsonb,p_reason text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare r budget_boq_private.revision;c budget_boq_private.contract;amount numeric;begin
 perform budget_v2.require_operations_identity();perform project_budget_live.workflow_actor_session();r:=budget_boq_private.lock_revision(p_revision);select * into c from budget_boq_private.contract where id=r.contract_id;
 if auth.uid() is null or not workspace_org_private.shared_data_finance(c.company_id) then raise exception 'Finance Manager required' using errcode='42501';end if;
 if p_kind='invoice' then select amount_incl_vat into amount from budget_boq_private.source_receipt_reconciliation where revision_id=p_revision and receipt_id=p_receipt and receipt_date is not null;
 elsif p_kind='advance' then select amount_incl_vat into amount from budget_boq_private.source_po_advance_reconciliation where revision_id=p_revision and id=p_receipt and receipt_date is not null;
 else raise exception 'Invalid source receipt kind';end if;
 if amount is null or amount is distinct from p_expected_amount then raise exception 'Official receipt changed; reload before allocating';end if;
 if p_kind='invoice' then perform budget_boq_private.set_source_manual_split(p_revision,p_receipt,p_lines,p_reason);
 else perform budget_boq_private.set_po_advance_manual(p_revision,p_receipt,p_lines,p_reason);end if;
 return jsonb_build_object('ok',true);
end$$;
revoke all on function public.project_budget_boq_pending_source_allocations(bigint,text,bigint,int),public.project_budget_boq_assign_source_receipt(bigint,text,bigint,numeric,jsonb,text) from public,anon,authenticated,service_role;
grant execute on function public.project_budget_boq_pending_source_allocations(bigint,text,bigint,int),public.project_budget_boq_assign_source_receipt(bigint,text,bigint,numeric,jsonb,text) to authenticated;
-- Lazy UI check. Never fetch remote data merely to determine whether an order is mapped.
create function public.project_budget_boq_source_mapping_status(p_revision bigint) returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare r budget_boq_private.revision;c budget_boq_private.contract;m finance_boq_bridge_private.order_mapping;begin
 perform budget_v2.require_operations_identity();perform project_budget_live.workflow_actor_session();
 select * into r from budget_boq_private.revision where id=p_revision;if not found then raise exception 'Unknown revision';end if;
 select * into c from budget_boq_private.contract where id=r.contract_id;
 if auth.uid() is null or not workspace_org_private.shared_data_finance(c.company_id) then raise exception 'Finance Manager required' using errcode='42501';end if;
 select * into m from finance_boq_bridge_private.order_mapping where target_order_id=c.order_id;
 if not found then return jsonb_build_object('mapped',false,'review_state','unmapped');end if;
 if m.target_company_id is distinct from c.company_id or m.review_state='suspended' or not exists(select 1 from budget_v2.orders o where o.id=c.order_id and o.code=m.exact_target_erp and o.order_number=m.exact_target_po and workspace_org_private.shared_project_order_company(o.id)=c.company_id) then return jsonb_build_object('mapped',true,'review_state','stale');end if;
 return jsonb_build_object('mapped',true,'review_state',m.review_state);
end$$;
revoke all on function public.project_budget_boq_source_mapping_status(bigint) from public,anon,authenticated,service_role;
grant execute on function public.project_budget_boq_source_mapping_status(bigint) to authenticated;
revoke all on function budget_boq_private.exact_cent_split(numeric,numeric[]),budget_boq_private.official_invoice_cash_payload(bigint,bigint,jsonb) from public,anon,authenticated,service_role;
revoke all on function public.project_budget_boq_sync_official_invoice(bigint,bigint,bigint,text),public.project_budget_boq_sync_official_advance(bigint,text),public.project_budget_boq_official_source_status(bigint) from public,anon,authenticated,service_role;
grant execute on function public.project_budget_boq_sync_official_invoice(bigint,bigint,bigint,text),public.project_budget_boq_sync_official_advance(bigint,text),public.project_budget_boq_official_source_status(bigint) to authenticated;
create or replace function public.project_budget_boq_cash_report(p_revision bigint,p_budget uuid default null,p_from date default null,p_to date default null,p_offset integer default 0,p_limit integer default 50) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare r budget_boq_private.revision;c budget_boq_private.contract;b project_budget_live.budgets;dep bigint;finance boolean;res jsonb;pending numeric;undated numeric;awaiting int;oldest timestamptz;unallocated_count int;po_pending numeric;po_undated numeric;po_count int;po_awaiting int;po_sync timestamptz;refresh_problem boolean;legacy_gap numeric;begin
 perform budget_v2.require_operations_identity();perform project_budget_live.workflow_actor_session();select * into r from budget_boq_private.revision where id=p_revision;if not found then raise exception 'Unknown contract revision';end if;select * into c from budget_boq_private.contract where id=r.contract_id;finance:=workspace_org_private.shared_data_finance(c.company_id);
 if p_budget is not null then b:=budget_boq_private.require_budget(p_budget);if b.workflow_company_id is distinct from c.company_id or b.reference_project_id is distinct from c.project_id or coalesce(b.reference_order_id,b.source_order_id) is distinct from c.order_id or (c.order_id is null and c.preliminary_budget_id is distinct from p_budget) then raise exception 'Budget outside contract' using errcode='42501';end if;dep:=b.workflow_owner_department_id;elsif not finance then raise exception 'Finance permission required' using errcode='42501';end if;
 if p_from>p_to or p_offset<0 or p_limit not between 1 and 100 then raise exception 'Invalid date range or page';end if;
 with base as materialized (select * from budget_boq_private.department_receipts where revision_id=r.id union all select * from budget_boq_private.department_advance_receipts where revision_id=r.id), scoped as materialized(select * from base where (dep is null or department_id=dep) and receipt_date is not null and (p_from is null or receipt_date>=p_from) and (p_to is null or receipt_date<=p_to))
 select jsonb_build_object('total_cash',coalesce(sum(actual_cash_incl_vat),0),'regular_cash',coalesce(sum(actual_cash_incl_vat) filter(where kind='regular'),0),'retention_cash',coalesce(sum(actual_cash_incl_vat) filter(where kind='retention'),0),'advance_cash',coalesce(sum(actual_cash_incl_vat) filter(where kind='advance'),0),'count',count(*),'rows',coalesce((select jsonb_agg(to_jsonb(s) order by receipt_date desc,kind,receipt_id desc,source_receipt_key,department_id) from (select * from scoped order by receipt_date desc,kind,receipt_id desc,source_receipt_key,department_id offset p_offset limit p_limit) s),'[]')) into res from scoped;
 -- Keep authoritative source total separate from departmental allocations. Never
 -- attribute an unresolved amount to a department or omit it from company cash.
 select coalesce(sum(z.amount_incl_vat-z.allocated) filter(where z.receipt_date is not null and (p_from is null or z.receipt_date>=p_from) and (p_to is null or z.receipt_date<=p_to)),0),
 coalesce(sum(z.amount_incl_vat) filter(where z.receipt_date is null),0),
 count(*) filter(where z.receipt_date is not null and z.amount_incl_vat<>z.allocated and (p_from is null or z.receipt_date>=p_from) and (p_to is null or z.receipt_date<=p_to))
 into pending,undated,unallocated_count from budget_boq_private.source_receipt_reconciliation z where z.revision_id=r.id and (dep is null or exists(select 1 from budget_boq_private.invoice_cash_line l where l.invoice_id=z.invoice_id and l.department_id=dep));
 select count(*) filter(where s.status='awaiting_source'),min(s.last_synced_at) into awaiting,oldest from budget_boq_private.source_invoice_sync s where s.revision_id=r.id and (dep is null or exists(select 1 from budget_boq_private.invoice_cash_line l where l.invoice_id=s.invoice_id and l.department_id=dep));
 select coalesce(sum(z.amount_incl_vat-z.allocated) filter(where z.receipt_date is not null and (p_from is null or z.receipt_date>=p_from) and (p_to is null or z.receipt_date<=p_to)),0),coalesce(sum(z.amount_incl_vat) filter(where z.receipt_date is null),0),count(*) filter(where z.receipt_date is not null and z.amount_incl_vat<>z.allocated and (p_from is null or z.receipt_date>=p_from) and (p_to is null or z.receipt_date<=p_to)) into po_pending,po_undated,po_count from budget_boq_private.source_po_advance_reconciliation z where z.revision_id=r.id;
 select count(*) filter(where last_synced_at is null),min(last_synced_at) into po_awaiting,po_sync from budget_boq_private.source_po_advance_sync where revision_id=r.id;
 pending:=pending+po_pending;undated:=undated+po_undated;unallocated_count:=unallocated_count+po_count;awaiting:=awaiting+po_awaiting;oldest:=least(oldest,po_sync);
 select coalesce(bool_or(x.status<>'current'),false),coalesce(sum(x.legacy_advance_without_receipt),0) into refresh_problem,legacy_gap from budget_boq_private.official_source_refresh_state x where x.revision_id=r.id and (dep is null or x.source_kind='advance' or exists(select 1 from budget_boq_private.invoice_cash_line l where l.invoice_id=x.target_key and l.department_id=dep));
 return res||jsonb_build_object('source_refresh_problem',refresh_problem,'unreconciled_legacy_advance',case when dep is null and finance then legacy_gap else null end,'allocated_cash',(res->>'total_cash')::numeric,'total_cash',(res->>'total_cash')::numeric+case when dep is null and finance then pending else 0 end,'unallocated_cash',case when dep is null and finance then pending else null end,'undated_cash',case when dep is null and finance then undated else null end,'source_reconciliation_required',unallocated_count>0 or refresh_problem,'source_awaiting_count',awaiting,'source_oldest_sync',oldest,'source_status',case when refresh_problem then 'reconciliation_required' when awaiting>0 then 'awaiting_source' when unallocated_count>0 then 'needs_allocation' when oldest is null then 'not_connected' else 'snapshot_only' end);
end$$;



commit;
