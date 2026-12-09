create table pras_private.payment_monthly_limits (
  id uuid primary key default gen_random_uuid(),
  cost_center_id uuid not null references pras_private.cost_centers(id),
  period date not null check (isfinite(period) and extract(day from period)=1),
  limit_sar numeric(14,2) not null check (limit_sar>=0 and limit_sar<1000000000000),
  reserved_sar numeric(14,2) not null default 0 check (reserved_sar>=0 and reserved_sar<=limit_sar),
  source_reference text not null check (length(btrim(source_reference)) between 1 and 150),
  version integer not null default 1,
  unique(cost_center_id,period)
);

create table pras_private.payment_monthly_limit_events (
  id bigint generated always as identity primary key,
  limit_id uuid not null references pras_private.payment_monthly_limits(id),
  previous_limit_sar numeric(14,2),
  limit_sar numeric(14,2) not null,
  source_reference text not null,
  actor_id uuid not null,
  recorded_at timestamptz not null default clock_timestamp()
);

create table pras_private.payment_request_sequences (
  company_id uuid not null references pras_private.companies(id),
  fiscal_year integer not null,
  last_number bigint not null,
  primary key(company_id,fiscal_year)
);

create table pras_private.payment_request_submissions (
  draft_id uuid primary key references pras_private.payment_drafts(id),
  company_id uuid not null references pras_private.companies(id),
  reference text not null unique,
  budget_id uuid not null references pras_private.payment_monthly_limits(id),
  reserved_sar numeric(14,2) not null check (reserved_sar>=0),
  status text not null check (status in ('pending_finance','withdrawn','returned','pending_treasury')),
  submitted_at timestamptz not null,
  review_note text,
  finance_by uuid,
  submitted_from_version integer not null,
  check ((status in ('withdrawn','returned') and reserved_sar=0) or (status in ('pending_finance','pending_treasury') and reserved_sar>0))
);
create index pras_payment_submission_queue_idx on pras_private.payment_request_submissions(company_id,status,submitted_at,draft_id);
create index pras_payment_submission_budget_idx on pras_private.payment_request_submissions(budget_id);

create table pras_private.payment_request_events (
  id bigint generated always as identity primary key,
  draft_id uuid not null references pras_private.payment_drafts(id),
  event text not null,
  actor_id uuid not null,
  budget_id uuid not null references pras_private.payment_monthly_limits(id),
  amount_sar numeric(14,2) not null,
  note text,
  recorded_at timestamptz not null default clock_timestamp()
);
create index pras_payment_events_draft_idx on pras_private.payment_request_events(draft_id,id desc);

alter table pras_private.payment_monthly_limits enable row level security;
alter table pras_private.payment_monthly_limit_events enable row level security;
alter table pras_private.payment_request_sequences enable row level security;
alter table pras_private.payment_request_submissions enable row level security;
alter table pras_private.payment_request_events enable row level security;
revoke all on table pras_private.payment_monthly_limits,pras_private.payment_monthly_limit_events,pras_private.payment_request_sequences,
  pras_private.payment_request_submissions,pras_private.payment_request_events from public, anon, authenticated;

create function pras_private.guard_payment_request_edits()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  request pras_private.payment_request_submissions%rowtype;
begin
  select * into request from pras_private.payment_request_submissions where draft_id=old.id;
  if not found then return new; end if;
  if request.status in ('pending_finance','pending_treasury') then
    raise exception 'This request is already submitted. It can only be edited after withdrawal or return.' using errcode='55000';
  end if;
  if not exists(select 1 from pras_private.cost_centers c where c.id=new.cost_center_id and c.company_id=request.company_id) then
    raise exception 'A numbered payment request must retain its original company.' using errcode='22023';
  end if;
  return new;
end;
$$;
revoke all on function pras_private.guard_payment_request_edits() from public, anon, authenticated;

create trigger pras_payment_request_edit_guard before update of cost_center_id,purpose,currency,amount,due_date,beneficiary_id,payment_method,bank_account_id
on pras_private.payment_drafts for each row execute function pras_private.guard_payment_request_edits();

create function public.budget_v2_pras_payment_limit(p_cost_center_id uuid,p_period date)
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
begin
  perform pras_private.require_admin();
  return (select jsonb_build_object('version',b.version,'limit_sar',b.limit_sar::text,'reserved_sar',b.reserved_sar::text,
    'available_sar',(b.limit_sar-b.reserved_sar)::text,'source_reference',b.source_reference)
    from pras_private.payment_monthly_limits b where b.cost_center_id=p_cost_center_id and b.period=p_period);
end;
$$;

create function public.budget_v2_pras_set_payment_limit(p_cost_center_id uuid,p_period date,p_limit numeric,p_source text,p_version integer)
returns void
language plpgsql security definer
set search_path = ''
as $$
declare
  old_limit pras_private.payment_monthly_limits%rowtype;
  result uuid;
  source_label text:=btrim(coalesce(p_source,''));
begin
  perform pras_private.require_admin();
  if not pras_private.recent_review_totp() then
    raise exception 'Verify your authenticator before recording a payment budget' using errcode='42501';
  end if;
  if p_period is null or not isfinite(p_period) or extract(day from p_period)<>1 or extract(year from p_period) not between 2000 and 9999
    or p_limit is null or not (p_limit>=0 and p_limit<1000000000000) or p_limit<>round(p_limit,2)
    or length(source_label) not between 1 and 150 then
    raise exception 'Provide a valid month, SAR limit and approved budget reference' using errcode='22023';
  end if;
  if not exists (
    select 1 from pras_private.cost_centers c join budget_v2.departments d on d.id=c.department_id where c.id=p_cost_center_id
  ) then raise exception 'Choose an available cost center' using errcode='22023'; end if;
  select * into old_limit from pras_private.payment_monthly_limits where cost_center_id=p_cost_center_id and period=p_period for update;
  if old_limit.version is distinct from p_version then raise exception 'This budget changed. Reload its latest values.' using errcode='P0001'; end if;
  if not found then
    insert into pras_private.payment_monthly_limits(cost_center_id,period,limit_sar,source_reference)
    values(p_cost_center_id,p_period,p_limit,source_label)
    on conflict(cost_center_id,period) do nothing returning id into result;
    if result is null then raise exception 'This budget changed. Reload its latest values.' using errcode='P0001'; end if;
  else
    if p_limit<old_limit.reserved_sar then raise exception 'The limit cannot be lower than existing reservations' using errcode='22023'; end if;
    if old_limit.limit_sar=p_limit and old_limit.source_reference=source_label then return; end if;
    update pras_private.payment_monthly_limits set limit_sar=p_limit,source_reference=source_label,version=version+1 where id=old_limit.id
    returning id into result;
  end if;
  insert into pras_private.payment_monthly_limit_events(limit_id,previous_limit_sar,limit_sar,source_reference,actor_id)
  values(result,old_limit.limit_sar,p_limit,source_label,auth.uid());
end;
$$;

create function pras_private.verify_payment_submission(p_draft pras_private.payment_drafts,p_company uuid)
returns void
language plpgsql
set search_path = ''
as $$
begin
  if p_draft.currency<>'SAR' then raise exception 'Payment requests currently use SAR for budget reservations' using errcode='22023'; end if;
  if p_draft.payment_method is null then raise exception 'Choose a payment method before submitting' using errcode='22023'; end if;
  perform 1 from pras_private.beneficiaries b where b.id=p_draft.beneficiary_id and b.company_id=p_company
    and b.status='approved' and (b.document_expiry is null or b.document_expiry >= (now() at time zone 'Asia/Riyadh')::date) for share;
  if not found then raise exception 'An approved beneficiary with current documents is required' using errcode='22023'; end if;
  if p_draft.payment_method='bank_transfer' then
    perform 1 from pras_private.beneficiary_bank_accounts a where a.id=p_draft.bank_account_id and a.beneficiary_id=p_draft.beneficiary_id
      and a.currency=p_draft.currency and a.status='approved' for share;
    if not found then raise exception 'An approved bank account for this beneficiary and currency is required' using errcode='22023'; end if;
  end if;
end;
$$;
revoke all on function pras_private.verify_payment_submission(pras_private.payment_drafts,uuid) from public, anon, authenticated;

create function public.budget_v2_pras_submit_payment(p_id uuid,p_version integer)
returns text
language plpgsql security definer
set search_path = ''
as $$
declare
  draft pras_private.payment_drafts%rowtype;
  request pras_private.payment_request_submissions%rowtype;
  company uuid;
  company_code text;
  request_year integer:=extract(year from (now() at time zone 'Asia/Riyadh'));
  budget_month date;
  budget uuid;
  next_number bigint;
begin
  perform pras_private.require_admin();
  select * into draft from pras_private.payment_drafts where id=p_id and created_by=auth.uid() for update;
  if not found then raise exception 'This draft is unavailable for submission' using errcode='42501'; end if;
  select * into request from pras_private.payment_request_submissions where draft_id=p_id;
  if request.status='pending_finance' and request.submitted_from_version=p_version and draft.version=p_version+1 then
    return request.reference;
  end if;
  if draft.version is distinct from p_version or request.status in ('pending_finance','pending_treasury') then
    raise exception 'This payment request changed. Refresh your drafts.' using errcode='P0001';
  end if;
  select co.id,co.code into company,company_code from pras_private.cost_centers cc
    join pras_private.companies co on co.id=cc.company_id join budget_v2.departments d on d.id=cc.department_id
    where cc.id=draft.cost_center_id;
  if company is null then raise exception 'Choose an available cost center' using errcode='22023'; end if;
  perform pras_private.verify_payment_submission(draft,company);
  budget_month:=date_trunc('month',draft.due_date::timestamp)::date;
  update pras_private.payment_monthly_limits
  set reserved_sar=reserved_sar+draft.amount
  where cost_center_id=draft.cost_center_id and period=budget_month and draft.amount<=limit_sar-reserved_sar
  returning id into budget;
  if budget is null then
    if exists(select 1 from pras_private.payment_monthly_limits where cost_center_id=draft.cost_center_id and period=budget_month) then
      raise exception 'Insufficient available payment budget for this cost center and due month' using errcode='22023';
    end if;
    raise exception 'Record an approved payment budget for this cost center and due month first' using errcode='22023';
  end if;

  if request.reference is null then
    insert into pras_private.payment_request_sequences as s(company_id,fiscal_year,last_number) values(company,request_year,1)
    on conflict(company_id,fiscal_year) do update set last_number=s.last_number+1 returning last_number into next_number;
    request.reference:=company_code || '-PAY-' || request_year || '-' || lpad(next_number::text,greatest(6,length(next_number::text)),'0');
  end if;
  insert into pras_private.payment_request_submissions(draft_id,company_id,reference,budget_id,reserved_sar,status,submitted_at,submitted_from_version)
  values(p_id,company,request.reference,budget,draft.amount,'pending_finance',clock_timestamp(),p_version)
  on conflict(draft_id) do update set budget_id=excluded.budget_id,reserved_sar=excluded.reserved_sar,status='pending_finance',
    submitted_at=excluded.submitted_at,submitted_from_version=excluded.submitted_from_version,review_note=null,finance_by=null;
  update pras_private.payment_drafts set version=version+1,updated_at=clock_timestamp() where id=p_id;
  insert into pras_private.payment_request_events(draft_id,event,actor_id,budget_id,amount_sar)
  values(p_id,'submitted',auth.uid(),budget,draft.amount);
  return request.reference;
end;
$$;

create function pras_private.finish_payment_finance(p_id uuid,p_version integer,p_action text,p_note text)
returns void
language plpgsql
set search_path = ''
as $$
declare
  draft pras_private.payment_drafts%rowtype;
  request pras_private.payment_request_submissions%rowtype;
  next_status text;
begin
  select d.* into draft from pras_private.payment_drafts d where d.id=p_id and (
    (p_action='withdrawn' and d.created_by=auth.uid()) or (p_action in ('returned','pending_treasury') and d.created_by<>auth.uid()
      and exists (select 1 from pras_private.payment_request_submissions s join pras_private.beneficiary_review_roles r
        on r.company_id=s.company_id and r.user_id=auth.uid() and r.role_code='finance' where s.draft_id=d.id))
  ) for update;
  if not found then raise exception 'This action requires the requester or an independent Finance approver assigned to the company' using errcode='42501'; end if;
  select * into request from pras_private.payment_request_submissions where draft_id=p_id;
  if draft.version is distinct from p_version or request.status is distinct from 'pending_finance' then
    raise exception 'This payment request changed. Refresh the queue.' using errcode='P0001';
  end if;
  if p_action<>'withdrawn' then
    perform 1 from pras_private.beneficiary_review_roles where company_id=request.company_id and user_id=auth.uid() and role_code='finance' for share;
    if not found then raise exception 'Finance approval access is required' using errcode='42501'; end if;
  end if;
  if p_action='pending_treasury' then
    perform pras_private.verify_payment_submission(draft,request.company_id);
  else
    update pras_private.payment_monthly_limits set reserved_sar=reserved_sar-request.reserved_sar where id=request.budget_id;
  end if;
  next_status:=p_action;
  update pras_private.payment_request_submissions set status=next_status,review_note=p_note,
    finance_by=case when p_action='pending_treasury' then auth.uid() end,
    reserved_sar=case when p_action='pending_treasury' then request.reserved_sar else 0 end
  where draft_id=p_id;
  update pras_private.payment_drafts set version=version+1,updated_at=clock_timestamp() where id=p_id;
  insert into pras_private.payment_request_events(draft_id,event,actor_id,budget_id,amount_sar,note)
  values(p_id,next_status,auth.uid(),request.budget_id,request.reserved_sar,p_note);
end;
$$;
revoke all on function pras_private.finish_payment_finance(uuid,integer,text,text) from public, anon, authenticated;

create function public.budget_v2_pras_withdraw_payment(p_id uuid,p_version integer)
returns void
language plpgsql security definer
set search_path = ''
as $$
begin
  perform pras_private.require_admin();
  perform pras_private.finish_payment_finance(p_id,p_version,'withdrawn',null);
end;
$$;

create function public.budget_v2_pras_payment_finance_queue(p_company_id uuid,p_page integer)
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() or not exists (
    select 1 from pras_private.beneficiary_review_roles where company_id=p_company_id and user_id=auth.uid() and role_code='finance'
  ) then raise exception 'Finance approval access is required for this company' using errcode='42501'; end if;
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.submitted_at,q.id) from (
    select d.id,d.version,s.reference,s.submitted_at,d.purpose,d.due_date,d.payment_method,d.amount::text as amount_sar,
      c.code as cost_center,b.name as beneficiary,a.bank_name,a.last_four,d.created_by<>auth.uid() as actionable
    from pras_private.payment_request_submissions s join pras_private.payment_drafts d on d.id=s.draft_id
    join pras_private.cost_centers c on c.id=d.cost_center_id join pras_private.beneficiaries b on b.id=d.beneficiary_id
    left join pras_private.beneficiary_bank_accounts a on a.id=d.bank_account_id
    where s.company_id=p_company_id and s.status='pending_finance'
    order by s.submitted_at,d.id limit 26 offset 25*p_page
  )q),'[]'::jsonb);
end;
$$;

create function public.budget_v2_pras_decide_payment_finance(p_id uuid,p_version integer,p_decision text,p_note text)
returns void
language plpgsql security definer
set search_path = ''
as $$
declare
  note text:=btrim(coalesce(p_note,''));
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() or not pras_private.recent_review_totp() then
    raise exception 'Verify your authenticator before recording a Finance decision' using errcode='42501';
  end if;
  if p_decision is null or p_decision not in ('approve','return') or length(note)>1000 or (p_decision='return' and note='') then
    raise exception 'Select a valid decision and include a reason for return' using errcode='22023';
  end if;
  perform pras_private.finish_payment_finance(p_id,p_version,case when p_decision='approve' then 'pending_treasury' else 'returned' end,nullif(note,''));
end;
$$;

create or replace function public.budget_v2_pras_draft_workspace(p_page integer default 0)
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
declare
  access_state text := pras_private.admin_state();
  records jsonb;
begin
  if access_state <> 'ready' then
    return jsonb_build_object('state', access_state);
  end if;
  if p_page is null or p_page < 0 or p_page > 100000 then
    raise exception 'Invalid page' using errcode = '22023';
  end if;

  select coalesce(jsonb_agg(to_jsonb(q) order by q.updated_at desc, q.id desc), '[]'::jsonb)
  into records from (
    select r.id, r.cost_center_id, r.purpose, r.amount::text as amount, r.currency, r.due_date,
      r.updated_at, r.version, r.created_by = auth.uid() and (s.status is null or s.status in ('withdrawn','returned')) as editable,
      coalesce(s.status,'draft') as request_status, s.reference as request_reference,
      s.review_note as request_note, r.created_by = auth.uid() and s.status='pending_finance' as can_withdraw,
      c.id as company_id, c.code as company_code, cc.code as cost_center_code,
      r.beneficiary_id, b.name as beneficiary_name, b.beneficiary_no::text as beneficiary_no,
      r.payment_method, r.bank_account_id, a.bank_name as payment_bank_name, a.last_four as payment_bank_last_four,
      case
        when r.payment_method is null then null
        when b.status is distinct from 'approved' or b.document_expiry < (now() at time zone 'Asia/Riyadh')::date
          then 'Beneficiary approval or documents must be renewed.'
        when r.payment_method='bank_transfer' and (a.status is distinct from 'approved' or a.currency is distinct from r.currency)
          then 'Select an approved account for the payment currency.'
      end as payment_warning
    from pras_private.payment_drafts r
    join pras_private.cost_centers cc on cc.id = r.cost_center_id
    join pras_private.companies c on c.id = cc.company_id
    left join pras_private.beneficiaries b on b.id = r.beneficiary_id
    left join pras_private.beneficiary_bank_accounts a on a.id = r.bank_account_id
    left join pras_private.payment_request_submissions s on s.draft_id=r.id
    order by r.updated_at desc, r.id desc
    limit 26 offset p_page * 25
  ) q;

  return jsonb_build_object(
    'state', access_state,
    'drafts', records,
    'companies', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'code', code, 'name', name) order by name), '[]'::jsonb) from pras_private.companies),
    'departments', (select coalesce(jsonb_agg(jsonb_build_object('id', id::text, 'name', name) order by name), '[]'::jsonb) from budget_v2.departments),
    'cost_centers', (select coalesce(jsonb_agg(jsonb_build_object(
      'id', cc.id, 'company_id', cc.company_id, 'code', cc.code, 'name', cc.name, 'department', coalesce(d.name, cc.department_name), 'available', d.id is not null
    ) order by cc.code), '[]'::jsonb) from pras_private.cost_centers cc left join budget_v2.departments d on d.id = cc.department_id)
  );
end;
$$;


revoke all on function public.budget_v2_pras_payment_limit(uuid,date),public.budget_v2_pras_set_payment_limit(uuid,date,numeric,text,integer),
  public.budget_v2_pras_submit_payment(uuid,integer),public.budget_v2_pras_withdraw_payment(uuid,integer),
  public.budget_v2_pras_payment_finance_queue(uuid,integer),public.budget_v2_pras_decide_payment_finance(uuid,integer,text,text) from public, anon;
grant execute on function public.budget_v2_pras_payment_limit(uuid,date),public.budget_v2_pras_set_payment_limit(uuid,date,numeric,text,integer),
  public.budget_v2_pras_submit_payment(uuid,integer),public.budget_v2_pras_withdraw_payment(uuid,integer),
  public.budget_v2_pras_payment_finance_queue(uuid,integer),public.budget_v2_pras_decide_payment_finance(uuid,integer,text,text) to authenticated;
