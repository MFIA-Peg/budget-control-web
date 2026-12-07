-- Independent Budget Control Gate. Existing budget and pricing data remain untouched.
create schema budget_gate;
revoke all on schema budget_gate from public,anon,authenticated;

create table budget_gate.plans (
 id uuid primary key default gen_random_uuid(),
 request_id bigint not null references budget_v2.orders(id),
 kind text not null check (kind in ('budget','forecast')),
 revision integer not null check (revision > 0),
 contract_type text not null check (contract_type in ('build_operate','industrial','supply','services')),
 status text not null default 'draft' check (status in ('draft','project_review','finance_review','approved')),
 as_of date not null check(as_of between date '2000-01-01' and date '2199-12-31'),
 assumption text not null default '' check(length(assumption)<=2000),
 created_by uuid not null,
 reviewer uuid,
 approver uuid,
 updated_at timestamptz not null default now(),
 lock_version integer not null default 1,
 unique(request_id,kind,revision),
 check(reviewer is null or reviewer<>created_by),
 check(approver is null or (approver<>created_by and approver is distinct from reviewer))
);
create unique index budget_gate_one_open_plan on budget_gate.plans(request_id,kind) where status<>'approved';
create table budget_gate.lines (
 plan_id uuid not null references budget_gate.plans(id),
 position integer not null,
 department_id bigint not null references budget_v2.departments(id),
 month date not null check(month between date '2000-01-01' and date '2199-12-01' and extract(day from month)=1),
 package text not null check(length(btrim(package)) between 1 and 120),
 description text not null check(length(btrim(description)) between 1 and 240),
 cost_class text not null check(cost_class in ('fixed','variable','mixed','capital')),
 bucket text not null check(bucket in ('budget','open_commitment','uncommitted')),
 quantity numeric(16,4) not null check(quantity>0 and quantity<1000000000000),
 unit text not null check(length(btrim(unit)) between 1 and 32),
 rate numeric(16,4) not null check(rate>=0 and rate<1000000000000),
 basis text not null default '' check(length(basis)<=600),
 amount numeric generated always as (round(quantity*rate,2)) stored,
 primary key(plan_id,position)
);
create table budget_gate.events (
 id bigint generated always as identity primary key,
 plan_id uuid not null references budget_gate.plans(id),
 actor uuid not null,
 action text not null,
 note text not null,
 at timestamptz not null default now()
);
-- Gate transactions are a separate ledger. No entries are loaded from the old portal.
create table budget_gate.ledger (
 id bigint generated always as identity primary key,
 request_id bigint not null references budget_v2.orders(id),
 kind text not null check(kind in ('cost','planned_billing','invoice','receipt','payment')),
 department_id bigint references budget_v2.departments(id),
 booked_on date not null check(booked_on between date '2000-01-01' and date '2199-12-31'),
 reference text not null check(length(btrim(reference)) between 1 and 120),
 source_line text not null default '1' check(length(btrim(source_line)) between 1 and 48),
 amount numeric(16,2) not null check(amount>0 and amount<100000000000000),
 cost_class text check(cost_class in ('fixed','variable','mixed','capital')),
 invoice_id bigint references budget_gate.ledger(id),
 expected_on date,
 note text not null default '' check(length(note)<=500),
 posted_by uuid not null,
 posted_at timestamptz not null default now(),
 check((kind='cost')=(cost_class is not null)),
 check((kind='receipt')=(invoice_id is not null)),
 check((kind in ('cost','payment'))=(department_id is not null)),
 check(expected_on is null or (kind='invoice' and expected_on>=booked_on and expected_on<=date '2199-12-31'))
);
create unique index budget_gate_ledger_source on budget_gate.ledger(request_id,kind,lower(reference),lower(source_line));
create unique index budget_gate_invoice_reference on budget_gate.ledger(request_id,lower(reference)) where kind='invoice';
create index budget_gate_receipt_invoice on budget_gate.ledger(invoice_id) where invoice_id is not null;
alter table budget_gate.ledger enable row level security;
alter table budget_gate.plans enable row level security;
alter table budget_gate.lines enable row level security;
alter table budget_gate.events enable row level security;
revoke all on all tables in schema budget_gate from public,anon,authenticated;

create function budget_gate.departments(p_order bigint)
returns table(department_id bigint) language sql stable set search_path='' as $$
 select coalesce(o.primary_department_id,p.department_id) from budget_v2.orders o
 left join budget_v2.projects p on p.id=o.project_id
 where o.id=p_order and coalesce(o.primary_department_id,p.department_id) is not null
 union
 select od.department_id from budget_v2.order_departments od where od.order_id=p_order and od.department_id is not null
$$;

create function budget_gate.full_access(p_order bigint,p_action text)
returns boolean language sql stable set search_path='' as $$
 select auth.uid() is not null and budget_v2.can_access_budget_order(p_order,'view')
 and exists(select 1 from budget_gate.departments(p_order))
 and not exists(select 1 from budget_gate.departments(p_order) d
  where not coalesce(budget_v2.can_access_budget_department(d.department_id,p_action),false))
 and (p_action<>'view' or not exists (
  select 1 from budget_gate.plans p join budget_gate.lines l on l.plan_id=p.id
  where p.request_id=p_order and not coalesce(budget_v2.can_access_budget_department(l.department_id,'view'),false)
 ) and not exists(
  select 1 from budget_gate.ledger x where x.request_id=p_order and x.department_id is not null
   and not coalesce(budget_v2.can_access_budget_department(x.department_id,'view'),false)
 ))
$$;

create function budget_gate.can_write_department(p_department bigint)
returns boolean language sql stable set search_path='' as $$
 select coalesce(budget_v2.can_access_budget_department(p_department,'add'),false)
  or coalesce(budget_v2.can_access_budget_department(p_department,'edit'),false)
$$;

create function public.budget_gate_catalog()
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
 perform budget_v2.require_budget_view();
 return coalesce((select jsonb_agg(jsonb_build_object('id',o.id,'reference',coalesce(o.order_number,o.code),
  'project',p.name,'customer',c.name,'closed',o.closed_at is not null,
  'budget',bb.total,'budget_revision',bb.revision,'open_plans',coalesce(work.pending,0)) order by o.closed_at nulls first,o.code)
 from budget_v2.orders o join budget_v2.projects p on p.id=o.project_id
 left join budget_v2.customers c on c.id=coalesce(o.customer_id,p.customer_id)
 left join lateral (
  select v.revision,(select coalesce(sum(l.amount),0) from budget_gate.lines l where l.plan_id=v.id) total
  from budget_gate.plans v where v.request_id=o.id and v.kind='budget' and v.status='approved' order by v.revision desc limit 1
 ) bb on true
 left join lateral (select count(*) pending from budget_gate.plans v where v.request_id=o.id and v.status<>'approved') work on true
 where budget_gate.full_access(o.id,'view')),'[]'::jsonb);
end
$$;

create function public.budget_gate_read(p_order bigint)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare result jsonb; quote_data jsonb; quotes_visible boolean:=false; cutoff date; fx uuid;
begin
 perform budget_v2.require_budget_view();
 if not budget_gate.full_access(p_order,'view') then raise exception 'Full department view access is required for this request.' using errcode='42501';end if;
 select p.id,p.as_of into fx,cutoff from budget_gate.plans p
  where p.request_id=p_order and p.kind='forecast' and p.status='approved' order by p.revision desc limit 1;
 -- Existing Supplier Pricing permission checks remain the authority for quote data.
 if not exists(select 1 from budget_gate.departments(p_order) d
  where not coalesce(budget_v2.can_access_pricing_department(d.department_id,'read'),false)) then
  begin
   quote_data:=public.budget_v2_pricing_materials_for_customer_po(p_order);
   quotes_visible:=true;
  exception when insufficient_privilege then quote_data:=null;
  end;
 end if;
 select jsonb_build_object(
  'request',jsonb_build_object('id',o.id,'reference',coalesce(o.order_number,o.code),'value',o.contract_value,'project',p.name,
   'customer',customer.name,'start',o.start_date,'end',o.end_date,'closed',o.closed_at is not null),
  'roles',jsonb_build_object(
   'edit',o.closed_at is null and (budget_gate.full_access(o.id,'add') or budget_gate.full_access(o.id,'edit')),
   'review',o.closed_at is null and o.project_manager_id=auth.uid() and budget_gate.full_access(o.id,'review'),
   'finance',o.closed_at is null and exists(select 1 from budget_v2.members m where m.user_id=auth.uid() and m.active and m.finance_admin)),
  'actor',auth.uid(),
  'reviewer_assigned',o.project_manager_id is not null,
  'departments',(select jsonb_agg(jsonb_build_object('id',d.id,'name',d.name) order by d.name)
   from budget_gate.departments(o.id) x join budget_v2.departments d on d.id=x.department_id),
  'plans',coalesce((select jsonb_agg((to_jsonb(b)-'request_id')||jsonb_build_object(
    'lines',coalesce((select jsonb_agg((to_jsonb(l)-'plan_id') order by l.position) from budget_gate.lines l where l.plan_id=b.id),'[]'::jsonb),
    'events',coalesce((select jsonb_agg(jsonb_build_object('action',e.action,'note',e.note,'at',e.at,
     'name',m.display_name) order by e.id) from budget_gate.events e left join budget_v2.members m on m.user_id=e.actor where e.plan_id=b.id),'[]'::jsonb))
    order by b.kind,b.revision desc) from budget_gate.plans b where b.request_id=o.id),'[]'::jsonb),
  'actual',coalesce((select jsonb_agg(to_jsonb(a) order by a.month,a.department_id)
   from (select date_trunc('month',c.booked_on)::date as month,c.department_id,c.cost_class,sum(c.amount) as amount
    from budget_gate.ledger c where c.request_id=o.id and c.kind='cost' group by 1,2,3) a),'[]'::jsonb),
  'actual_unmapped_count',0,
  'forecast_cutoff',cutoff,
  'actual_at_forecast',case when cutoff is not null then coalesce((select sum(c.amount) from budget_gate.ledger c
    where c.request_id=o.id and c.kind='cost' and c.booked_on<=cutoff),0) end,
  'cash',coalesce((select jsonb_agg(jsonb_build_object('month',m.month,'billed',m.billed,
    'planned',m.planned,'collected',m.collected,'paid',m.paid) order by m.month) from (
    select date_trunc('month',x.booked_on)::date as month,
     coalesce(sum(x.amount) filter(where x.kind='invoice'),0) billed,
     coalesce(sum(x.amount) filter(where x.kind='planned_billing'),0) planned,
     coalesce(sum(x.amount) filter(where x.kind='receipt'),0) collected,
     coalesce(sum(x.amount) filter(where x.kind='payment'),0) paid
    from budget_gate.ledger x where x.request_id=o.id and x.kind<>'cost' group by 1) m),'[]'::jsonb),
  'receivables',coalesce((select jsonb_agg(jsonb_build_object('invoice',i.reference,'issued_date',i.booked_on,
    'expected_date',i.expected_on,'outstanding',i.amount-coalesce(r.paid,0))
    order by i.expected_on nulls last,i.id)
   from budget_gate.ledger i left join lateral (select sum(a.amount) paid from budget_gate.ledger a where a.invoice_id=i.id) r on true
   where i.request_id=o.id and i.kind='invoice' and i.amount>coalesce(r.paid,0)),'[]'::jsonb),
  'ledger',coalesce((select jsonb_agg(to_jsonb(x) order by x.booked_on desc,x.id desc) from (
   select l.id,l.kind,l.department_id,l.booked_on,l.reference,l.source_line,l.amount,l.cost_class,l.expected_on,l.note,i.reference as invoice_reference
   from budget_gate.ledger l left join budget_gate.ledger i on i.id=l.invoice_id where l.request_id=o.id
   order by l.booked_on desc,l.id desc limit 250) x),'[]'::jsonb),
  'ledger_total',(select count(*) from budget_gate.ledger l where l.request_id=o.id),
  'pricing_available',quotes_visible,
  'pricing_approved',coalesce(quote_data->'approved','[]'::jsonb),
  'pricing_in_progress_count',case when quotes_visible then jsonb_array_length(coalesce(quote_data->'in_pricing','[]'::jsonb)) end
 ) into result from budget_v2.orders o join budget_v2.projects p on p.id=o.project_id
 left join budget_v2.customers customer on customer.id=coalesce(o.customer_id,p.customer_id) where o.id=p_order;
 return result;
end
$$;

create function public.budget_gate_write(
 p_order bigint,p_action text,p_kind text default null,p_plan uuid default null,p_version integer default null,p_data jsonb default '{}'
)
returns uuid language plpgsql security definer set search_path='' as $$
declare v budget_gate.plans%rowtype; req budget_v2.orders%rowtype; actor uuid:=auth.uid();
 lines jsonb; line jsonb; dept bigint; idx integer:=0; note text:=btrim(coalesce(p_data->>'note','')); next_rev integer;
begin
 perform budget_v2.require_budget_view();
 if not budget_gate.full_access(p_order,'view') then raise exception 'Full department view access is required.' using errcode='42501';end if;
 select * into req from budget_v2.orders o where o.id=p_order for update;
 if not found or req.closed_at is not null then raise exception 'This request is closed or unavailable.';end if;
 if p_action is null or p_action not in ('save','submit','review','return','approve') then raise exception 'Unknown action';end if;
 if p_plan is not null then
  select * into v from budget_gate.plans where id=p_plan and request_id=p_order for update;
  if not found then raise exception 'Plan unavailable.';end if;
  if v.lock_version is distinct from p_version then raise exception 'This plan changed; refresh before continuing.' using errcode='40001';end if;
  if v.status='approved' then raise exception 'Approved versions are immutable.';end if;
 end if;
 if p_action in ('save','submit') then
  if not (budget_gate.full_access(p_order,'add') or budget_gate.full_access(p_order,'edit')) then raise exception 'Department input permission required.' using errcode='42501';end if;
  if p_plan is not null and (v.created_by<>actor or v.status<>'draft') then raise exception 'Only the draft owner may save or submit.' using errcode='42501';end if;
 end if;
 if p_action in ('submit','review','approve') and exists (
  select 1 from budget_gate.lines l where l.plan_id=v.id
   and not exists(select 1 from budget_gate.departments(p_order) d where d.department_id=l.department_id)
 ) then raise exception 'Review the department allocation after the request departments changed.';end if;
 if p_action='save' then
  if p_kind is null or p_kind not in ('budget','forecast') or (p_plan is not null and p_kind<>v.kind) then raise exception 'Invalid plan kind.';end if;
  if p_kind='forecast' and ((p_data->>'as_of')::date>(now() at time zone 'Asia/Riyadh')::date) then raise exception 'Forecast cut-off cannot be in the future.';end if;
  lines:=p_data->'lines';
  if jsonb_typeof(lines) is distinct from 'array' or jsonb_array_length(lines)>1000 then raise exception 'Enter up to 1,000 lines per plan version.';end if;
  if p_plan is null then
   select coalesce(max(revision),0)+1 into next_rev from budget_gate.plans where request_id=p_order and kind=p_kind;
   insert into budget_gate.plans(request_id,kind,revision,contract_type,as_of,assumption,created_by)
    values(p_order,p_kind,next_rev,p_data->>'contract_type',(p_data->>'as_of')::date,coalesce(p_data->>'assumption',''),actor)
    returning * into v;
  else
   update budget_gate.plans set contract_type=p_data->>'contract_type',as_of=(p_data->>'as_of')::date,
    assumption=coalesce(p_data->>'assumption',''),lock_version=lock_version+1,updated_at=now() where id=v.id;
   delete from budget_gate.lines where plan_id=v.id;
  end if;
  for line in select * from jsonb_array_elements(lines) loop
   idx:=idx+1; dept:=(line->>'department_id')::bigint;
   if not exists(select 1 from budget_gate.departments(p_order) d where d.department_id=dept)
    or not (budget_gate.can_write_department(dept)) then raise exception 'Invalid or unauthorized line department.' using errcode='42501';end if;
   if p_kind='forecast' and coalesce(line->>'bucket','') not in ('open_commitment','uncommitted') then raise exception 'Choose the forecast bucket.';end if;
   insert into budget_gate.lines(plan_id,position,department_id,month,package,description,cost_class,bucket,quantity,unit,rate,basis)
   values(v.id,idx,dept,(line->>'month')::date,btrim(line->>'package'),btrim(line->>'description'),line->>'cost_class',
    case when p_kind='budget' then 'budget' else line->>'bucket' end,(line->>'quantity')::numeric,btrim(line->>'unit'),
    (line->>'rate')::numeric,coalesce(line->>'basis',''));
  end loop;
 elsif p_plan is null then raise exception 'Save the draft first.';
 elsif p_action='submit' then
  if req.project_manager_id is null or req.project_manager_id=actor then raise exception 'Assign a different Project Manager before submitting.';end if;
  if not exists(select 1 from budget_gate.lines where plan_id=v.id) then raise exception 'Add at least one line.';end if;
  if v.kind='forecast' and note='' then raise exception 'Confirm the forecast basis and open commitments in the workflow note.';end if;
  update budget_gate.plans set status='project_review',reviewer=null,approver=null,lock_version=lock_version+1,updated_at=now() where id=v.id;
 elsif p_action='review' or (p_action='return' and v.status='project_review') then
  if v.status<>'project_review' or req.project_manager_id is distinct from actor or actor=v.created_by
    or not budget_gate.full_access(p_order,'review') then raise exception 'Only the assigned Project Manager may review.' using errcode='42501';end if;
  if p_action='return' and note='' then raise exception 'Enter a return reason.';end if;
  update budget_gate.plans set status=case when p_action='return' then 'draft' else 'finance_review' end,
    reviewer=case when p_action='review' then actor end,lock_version=lock_version+1,updated_at=now() where id=v.id;
 else
  if v.status<>'finance_review' or actor=v.created_by or actor=v.reviewer
    or not exists(select 1 from budget_v2.members m where m.user_id=actor and m.active and m.finance_admin)
    then raise exception 'Independent Finance approval is required.' using errcode='42501';end if;
  if p_action='return' and note='' then raise exception 'Enter a return reason.';end if;
  update budget_gate.plans set status=case when p_action='approve' then 'approved' else 'draft' end,
    approver=case when p_action='approve' then actor end,reviewer=case when p_action='approve' then reviewer end,
    lock_version=lock_version+1,updated_at=now() where id=v.id;
 end if;
 insert into budget_gate.events(plan_id,actor,action,note) values(v.id,actor,p_action,left(note,2000));
 return v.id;
end
$$;

create function public.budget_gate_post(p_order bigint,p_rows jsonb)
returns integer language plpgsql security definer set search_path='' as $$
declare req budget_v2.orders%rowtype; j jsonb; actor uuid:=auth.uid(); k text; d bigint;
 when_booked date; amount_value numeric(16,2); ref text; line_key text; invoice budget_gate.ledger%rowtype;
 has_finance boolean; count_posted integer:=0; invoice_link bigint;
begin
 perform budget_v2.require_budget_view();
 if not budget_gate.full_access(p_order,'view') then raise exception 'Full department view access is required.' using errcode='42501';end if;
 select * into req from budget_v2.orders o where o.id=p_order for update;
 if not found or req.closed_at is not null then raise exception 'This request is closed or unavailable.';end if;
 if jsonb_typeof(p_rows) is distinct from 'array' or jsonb_array_length(p_rows) not between 1 and 300 then
  raise exception 'Post between 1 and 300 transactions per batch.';
 end if;
 has_finance:=exists(select 1 from budget_v2.members m where m.user_id=actor and m.active and m.finance_admin);
 for j in select * from jsonb_array_elements(p_rows) loop
  k:=j->>'kind';d:=null;invoice_link:=null;
  when_booked:=(j->>'booked_on')::date;
  amount_value:=(j->>'amount')::numeric;
  ref:=btrim(j->>'reference');line_key:=coalesce(nullif(btrim(j->>'source_line'),''),'1');
  if when_booked>(now() at time zone 'Asia/Riyadh')::date and k<>'planned_billing' then raise exception 'An actual transaction cannot be in the future.';end if;
  if k='cost' then
   d:=(j->>'department_id')::bigint;
   if not exists(select 1 from budget_gate.departments(p_order) a where a.department_id=d)
     or not budget_gate.can_write_department(d) then raise exception 'Unauthorized cost department.' using errcode='42501';end if;
  elsif not has_finance then raise exception 'Only Finance can post billing, receipts and payments.' using errcode='42501';
  elsif k='payment' then
   d:=(j->>'department_id')::bigint;
   if not exists(select 1 from budget_gate.departments(p_order) a where a.department_id=d) then raise exception 'Select a request department.';end if;
  elsif k='receipt' then
   select * into invoice from budget_gate.ledger where request_id=p_order and kind='invoice'
    and lower(reference)=lower(btrim(j->>'invoice_reference')) for update;
   if not found then raise exception 'Receipt must reference an issued invoice for this request.';end if;
   if when_booked<invoice.booked_on then raise exception 'Receipt date precedes invoice date; record advances outside this ledger.';end if;
   if amount_value>invoice.amount-coalesce((select sum(l.amount) from budget_gate.ledger l where l.invoice_id=invoice.id),0)
    then raise exception 'Receipt exceeds the invoice outstanding balance.';end if;
   invoice_link:=invoice.id;
  end if;
  insert into budget_gate.ledger(request_id,kind,department_id,booked_on,reference,source_line,amount,cost_class,invoice_id,expected_on,note,posted_by)
  values(p_order,k,d,when_booked,ref,line_key,amount_value,case when k='cost' then j->>'cost_class' end,invoice_link,
   case when k='invoice' then nullif(j->>'expected_on','')::date end,coalesce(j->>'note',''),actor);
  count_posted:=count_posted+1;
 end loop;
 return count_posted;
exception when unique_violation then raise exception 'Duplicate source reference or invoice. No transactions in this batch were posted.';
end
$$;

revoke all on all functions in schema budget_gate from public,anon,authenticated;
revoke all on function public.budget_gate_catalog(),public.budget_gate_read(bigint),public.budget_gate_write(bigint,text,text,uuid,integer,jsonb),public.budget_gate_post(bigint,jsonb) from public,anon;
grant execute on function public.budget_gate_catalog(),public.budget_gate_read(bigint),public.budget_gate_write(bigint,text,text,uuid,integer,jsonb),public.budget_gate_post(bigint,jsonb) to authenticated;
notify pgrst,'reload schema';
