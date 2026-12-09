create table pras_private.treasury_accounts (
  id uuid primary key,
  company_id uuid not null references pras_private.companies(id),
  account_type text not null check (account_type in ('bank','cash')),
  label text not null check (length(btrim(label)) between 1 and 120),
  opening_sar numeric(14,2) not null check (opening_sar>=0),
  balance_sar numeric(14,2) not null check (balance_sar>=0),
  minimum_sar numeric(14,2) not null check (minimum_sar>=0),
  reserved_sar numeric(14,2) not null default 0 check (reserved_sar>=0 and reserved_sar<=greatest(balance_sar-minimum_sar,0)),
  evidence_reference text not null check (length(btrim(evidence_reference)) between 1 and 150),
  status text not null default 'pending_finance' check (status in ('pending_finance','active','returned')),
  created_by uuid not null references budget_v2.members(user_id),
  decision_note text,
  finance_by uuid,
  created_at timestamptz not null default clock_timestamp()
);
create index pras_treasury_accounts_company_idx on pras_private.treasury_accounts(company_id,created_at desc,id desc);
create index pras_treasury_accounts_creator_idx on pras_private.treasury_accounts(created_by);
create unique index pras_treasury_account_label_idx on pras_private.treasury_accounts(company_id,lower(label)) where status<>'returned';

create table pras_private.treasury_account_events (
  id bigint generated always as identity primary key,
  account_id uuid not null references pras_private.treasury_accounts(id),
  event text not null,
  actor_id uuid not null,
  note text,
  recorded_at timestamptz not null default clock_timestamp()
);
create index pras_treasury_events_account_idx on pras_private.treasury_account_events(account_id,id desc);
alter table pras_private.treasury_accounts enable row level security;
alter table pras_private.treasury_account_events enable row level security;
revoke all on table pras_private.treasury_accounts,pras_private.treasury_account_events from public,anon,authenticated;

alter table pras_private.payment_request_submissions
  drop constraint payment_request_submissions_status_check,
  drop constraint payment_request_submissions_check,
  add column treasury_account_id uuid references pras_private.treasury_accounts(id),
  add column funding_selected_by uuid,
  add column movement_type text check (movement_type in ('cash','local','international','fast','sadad')),
  add column covered_liquidity_sar numeric(14,2),
  add column treasury_by uuid,
  add check (status in ('pending_finance','withdrawn','returned','pending_treasury','pending_executive')),
  add check ((status in ('withdrawn','returned') and reserved_sar=0)
    or (status in ('pending_finance','pending_treasury','pending_executive') and reserved_sar>0)),
  add check ((status<>'pending_executive' and movement_type is null and covered_liquidity_sar is null and treasury_by is null)
    or (status='pending_executive' and movement_type is not null and covered_liquidity_sar is not null
      and covered_liquidity_sar between 0 and reserved_sar and treasury_account_id is not null and treasury_by is not null));
create index pras_payment_funding_account_idx on pras_private.payment_request_submissions(treasury_account_id)
  where treasury_account_id is not null;

create function pras_private.treasury_require_role(p_company uuid,p_role text,p_fresh boolean)
returns void
language plpgsql
set search_path = ''
as $$
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok()
    or (p_fresh and not pras_private.recent_review_totp()) then
    raise exception 'A verified PRAS session is required. Confirm your authenticator when taking action.' using errcode='42501';
  end if;
  perform 1 from pras_private.beneficiary_review_roles where company_id=p_company and user_id=auth.uid() and role_code=p_role;
  if not found then raise exception 'This action requires the assigned role for this company' using errcode='42501'; end if;
end;
$$;
revoke all on function pras_private.treasury_require_role(uuid,text,boolean) from public,anon,authenticated;

create function pras_private.require_payment_funding()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.status='pending_treasury' and old.status is distinct from new.status and new.treasury_account_id is null then
    raise exception 'Select an approved paying bank or cash box before routing to Treasury' using errcode='22023';
  end if;
  return new;
end;
$$;
revoke all on function pras_private.require_payment_funding() from public,anon,authenticated;
create trigger pras_require_payment_funding before update of status on pras_private.payment_request_submissions
for each row execute function pras_private.require_payment_funding();

create or replace function pras_private.guard_payment_request_edits()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  request pras_private.payment_request_submissions%rowtype;
begin
  select * into request from pras_private.payment_request_submissions where draft_id=old.id;
  if not found then return new; end if;
  if request.status not in ('withdrawn','returned') then
    raise exception 'This request is already submitted. It can only be edited after withdrawal or return.' using errcode='55000';
  end if;
  if not exists(select 1 from pras_private.cost_centers c where c.id=new.cost_center_id and c.company_id=request.company_id) then
    raise exception 'A numbered payment request must retain its original company.' using errcode='22023';
  end if;
  return new;
end;
$$;
create or replace function public.budget_v2_pras_submit_payment(p_id uuid,p_version integer)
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
  if draft.version is distinct from p_version or request.status not in ('withdrawn','returned') then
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

create or replace function public.budget_v2_pras_payment_finance_queue(p_company_id uuid,p_page integer)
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
      c.code as cost_center,b.name as beneficiary,a.bank_name,a.last_four,d.created_by<>auth.uid() as actionable,
      s.status as finance_status, s.review_note as funding_note
    from pras_private.payment_request_submissions s join pras_private.payment_drafts d on d.id=s.draft_id
    join pras_private.cost_centers c on c.id=d.cost_center_id join pras_private.beneficiaries b on b.id=d.beneficiary_id
    left join pras_private.beneficiary_bank_accounts a on a.id=d.bank_account_id
    where s.company_id=p_company_id and (s.status='pending_finance' or (s.status='pending_treasury' and s.treasury_account_id is null))
    order by s.submitted_at,d.id limit 26 offset 25*p_page
  )q),'[]'::jsonb);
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
      s.review_note as request_note, s.covered_liquidity_sar::text as covered_liquidity_sar, r.created_by = auth.uid() and s.status='pending_finance' as can_withdraw,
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



create function public.budget_v2_pras_treasury_accounts(p_company uuid,p_page integer)
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() or not exists(
    select 1 from pras_private.beneficiary_review_roles where company_id=p_company and user_id=auth.uid()
      and role_code in ('treasury','finance')
  ) then raise exception 'Treasury or Finance access is required for this company' using errcode='42501'; end if;
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.created_at desc,q.id) from (
    select id,account_type,label,opening_sar::text as opening_sar,balance_sar::text as balance_sar,minimum_sar::text as minimum_sar,
      reserved_sar::text as reserved_sar,greatest(balance_sar-minimum_sar-reserved_sar,0)::text as available_sar,
      evidence_reference,status,decision_note,created_at,created_by<>auth.uid() as independent
    from pras_private.treasury_accounts where company_id=p_company order by created_at desc,id limit 26 offset p_page*25
  )q),'[]'::jsonb);
end;
$$;

create function public.budget_v2_pras_submit_treasury_account(p_id uuid,p_company uuid,p_kind text,p_label text,p_opening numeric,p_minimum numeric,p_evidence text)
returns void
language plpgsql security definer
set search_path = ''
as $$
declare
  account_label text:=btrim(coalesce(p_label,''));
  evidence text:=btrim(coalesce(p_evidence,''));
begin
  perform pras_private.treasury_require_role(p_company,'treasury',true);
  if p_id is null or p_kind is null or p_kind not in ('bank','cash') or length(account_label) not between 1 and 120
    or length(evidence) not between 1 and 150 or p_opening is null or not(p_opening>=0 and p_opening<1000000000000)
    or p_opening<>round(p_opening,2) or p_minimum is null or not(p_minimum>=0 and p_minimum<1000000000000)
    or p_minimum<>round(p_minimum,2) then
    raise exception 'Provide a label, type, opening balance, minimum balance and evidence reference' using errcode='22023';
  end if;
  insert into pras_private.treasury_accounts (id,company_id,account_type,label,opening_sar,balance_sar,minimum_sar,evidence_reference,created_by)
  values(p_id,p_company,p_kind,account_label,p_opening,0,p_minimum,evidence,auth.uid())
  on conflict (id) do nothing;
  if found then
    insert into pras_private.treasury_account_events(account_id,event,actor_id) values(p_id,'submitted',auth.uid());
  elsif not exists(select 1 from pras_private.treasury_accounts where id=p_id and company_id=p_company and created_by=auth.uid()
    and(account_type,label,opening_sar,minimum_sar,evidence_reference)=(p_kind,account_label,p_opening,p_minimum,evidence)) then
    raise exception 'This account submission changed. Reopen the account form.' using errcode='P0001';
  end if;
exception when unique_violation then
  raise exception 'This account label is already in use for the company' using errcode='23505';
end;
$$;

create function public.budget_v2_pras_decide_treasury_account(p_company uuid,p_id uuid,p_approve boolean,p_note text)
returns void
language plpgsql security definer
set search_path = ''
as $$
declare
  note text:=btrim(coalesce(p_note,''));
begin
  perform pras_private.treasury_require_role(p_company,'finance',true);
  if p_approve is null or length(note)>1000 or (not p_approve and note='') then
    raise exception 'A return reason is required when returning an opening balance' using errcode='22023';
  end if;
  update pras_private.treasury_accounts set status=case when p_approve then 'active' else 'returned' end,
    balance_sar=case when p_approve then opening_sar else 0 end, finance_by=auth.uid(),decision_note=nullif(note,'')
  where id=p_id and company_id=p_company and status='pending_finance' and created_by<>auth.uid();
  if not found then raise exception 'An independent Finance approver must review a pending account from this company' using errcode='42501'; end if;
  insert into pras_private.treasury_account_events(account_id,event,actor_id,note)
  values(p_id,case when p_approve then 'approved' else 'returned' end,auth.uid(),nullif(note,''));
end;
$$;

create function public.budget_v2_pras_payment_funding_options(p_company uuid,p_method text)
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
begin
  perform pras_private.treasury_require_role(p_company,'finance',false);
  return coalesce((select jsonb_agg(jsonb_build_object('id',id,'label',label) order by label)
    from pras_private.treasury_accounts where company_id=p_company and status='active'
      and account_type=case p_method when 'cash' then 'cash' when 'bank_transfer' then 'bank' end),'[]'::jsonb);
end;
$$;

create function public.budget_v2_pras_approve_funded_payment(p_id uuid,p_version integer,p_account uuid,p_note text)
returns void
language plpgsql security definer
set search_path = ''
as $$
declare
  item pras_private.payment_request_submissions%rowtype;
  draft pras_private.payment_drafts%rowtype;
  note text:=btrim(coalesce(p_note,''));
begin
  select s.* into item from pras_private.payment_request_submissions s where s.draft_id=p_id and exists (
    select 1 from pras_private.beneficiary_review_roles r where r.company_id=s.company_id and r.user_id=auth.uid() and r.role_code='finance'
  );
  if not found then raise exception 'Finance access is required for this request' using errcode='42501'; end if;
  perform pras_private.treasury_require_role(item.company_id,'finance',true);
  if length(note)>1000 then raise exception 'Review note is too long' using errcode='22023'; end if;
  select * into draft from pras_private.payment_drafts where id=p_id and created_by<>auth.uid() for update;
  if not found then raise exception 'An independent Finance approver is required' using errcode='42501'; end if;
  select * into item from pras_private.payment_request_submissions where draft_id=p_id;
  if draft.version is distinct from p_version or (item.status<>'pending_finance'
    and not(item.status='pending_treasury' and item.treasury_account_id is null)) then
    raise exception 'This payment request changed. Refresh the queue.' using errcode='P0001';
  end if;
  perform 1 from pras_private.treasury_accounts where id=p_account and company_id=item.company_id and status='active'
    and account_type=case draft.payment_method when 'cash' then 'cash' when 'bank_transfer' then 'bank' end;
  if not found then raise exception 'Select an approved funding account matching the payment method and company' using errcode='22023'; end if;

  update pras_private.payment_request_submissions set treasury_account_id=p_account,funding_selected_by=auth.uid() where draft_id=p_id;
  if item.status='pending_finance' then
    perform pras_private.finish_payment_finance(p_id,p_version,'pending_treasury',nullif(note,''));
  else
    perform pras_private.verify_payment_submission(draft,item.company_id);
    update pras_private.payment_drafts set version=version+1,updated_at=clock_timestamp() where id=p_id;
    insert into pras_private.payment_request_events(draft_id,event,actor_id,budget_id,amount_sar,note)
    values(p_id,'funding_selected',auth.uid(),item.budget_id,item.reserved_sar,nullif(note,''));
  end if;
end;
$$;

create function public.budget_v2_pras_treasury_payment_queue(p_company uuid,p_page integer)
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
begin
  perform pras_private.treasury_require_role(p_company,'treasury',false);
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.submitted_at,q.id) from (
    select d.id,d.version,d.purpose,d.payment_method,d.amount::text as amount_sar,s.reference,s.submitted_at,a.label as account_label,
      greatest(a.balance_sar-a.minimum_sar-a.reserved_sar,0)::text as available_sar,
      a.status='active' and d.created_by<>auth.uid() and s.finance_by is distinct from auth.uid()
        and s.funding_selected_by is distinct from auth.uid() as actionable
    from pras_private.payment_request_submissions s join pras_private.payment_drafts d on d.id=s.draft_id
    join pras_private.treasury_accounts a on a.id=s.treasury_account_id
    where s.company_id=p_company and s.status='pending_treasury'
    order by s.submitted_at,d.id limit 26 offset 25*p_page
  )q),'[]'::jsonb);
end;
$$;

create function public.budget_v2_pras_allocate_payment(p_company uuid,p_id uuid,p_version integer,p_movement text)
returns numeric
language plpgsql security definer
set search_path = ''
as $$
declare
  draft pras_private.payment_drafts%rowtype;
  item pras_private.payment_request_submissions%rowtype;
  account pras_private.treasury_accounts%rowtype;
  coverage numeric(14,2);
begin
  perform pras_private.treasury_require_role(p_company,'treasury',true);
  select d.* into draft from pras_private.payment_drafts d join pras_private.payment_request_submissions s
    on s.draft_id=d.id and s.company_id=p_company where d.id=p_id for update of d;
  if not found then raise exception 'This request is unavailable in the company' using errcode='42501'; end if;
  select * into item from pras_private.payment_request_submissions where draft_id=p_id;
  if item.status='pending_executive' and item.treasury_by=auth.uid() and draft.version=p_version+1 and item.movement_type=p_movement then
    return item.covered_liquidity_sar;
  end if;
  if item.status is distinct from 'pending_treasury' or draft.version is distinct from p_version then
    raise exception 'This request changed. Refresh the Treasury queue.' using errcode='P0001';
  end if;
  if auth.uid() in (draft.created_by,item.finance_by,item.funding_selected_by) then
    raise exception 'An independent Treasury reviewer is required' using errcode='42501';
  end if;
  if p_movement is null or not(
    (draft.payment_method='cash' and p_movement='cash')
    or (draft.payment_method='bank_transfer' and p_movement in ('local','international','fast','sadad'))
  ) then raise exception 'Select a movement type matching the payment method' using errcode='22023'; end if;
  perform pras_private.verify_payment_submission(draft,p_company);

  select * into account from pras_private.treasury_accounts where id=item.treasury_account_id and company_id=p_company and status='active'
    and account_type=case draft.payment_method when 'cash' then 'cash' when 'bank_transfer' then 'bank' end for update;
  if not found then raise exception 'An approved funding account is required' using errcode='22023'; end if;
  coverage:=least(item.reserved_sar,greatest(account.balance_sar-account.minimum_sar-account.reserved_sar,0));
  update pras_private.treasury_accounts set reserved_sar=reserved_sar+coverage where id=account.id;
  update pras_private.payment_request_submissions set status='pending_executive',movement_type=p_movement,
    covered_liquidity_sar=coverage,treasury_by=auth.uid() where draft_id=p_id;
  update pras_private.payment_drafts set version=version+1,updated_at=clock_timestamp() where id=p_id;
  insert into pras_private.payment_request_events(draft_id,event,actor_id,budget_id,amount_sar,note)
  values(p_id,'treasury_allocated',auth.uid(),item.budget_id,coverage,'Movement: '||p_movement);
  return coverage;
end;
$$;

revoke all on function public.budget_v2_pras_treasury_accounts(uuid,integer) from public,anon;
grant execute on function public.budget_v2_pras_treasury_accounts(uuid,integer) to authenticated;
revoke all on function public.budget_v2_pras_submit_treasury_account(uuid,uuid,text,text,numeric,numeric,text) from public,anon;
grant execute on function public.budget_v2_pras_submit_treasury_account(uuid,uuid,text,text,numeric,numeric,text) to authenticated;
revoke all on function public.budget_v2_pras_decide_treasury_account(uuid,uuid,boolean,text) from public,anon;
grant execute on function public.budget_v2_pras_decide_treasury_account(uuid,uuid,boolean,text) to authenticated;
revoke all on function public.budget_v2_pras_payment_funding_options(uuid,text) from public,anon;
grant execute on function public.budget_v2_pras_payment_funding_options(uuid,text) to authenticated;
revoke all on function public.budget_v2_pras_approve_funded_payment(uuid,integer,uuid,text) from public,anon;
grant execute on function public.budget_v2_pras_approve_funded_payment(uuid,integer,uuid,text) to authenticated;
revoke all on function public.budget_v2_pras_treasury_payment_queue(uuid,integer) from public,anon;
grant execute on function public.budget_v2_pras_treasury_payment_queue(uuid,integer) to authenticated;
revoke all on function public.budget_v2_pras_allocate_payment(uuid,uuid,integer,text) from public,anon;
grant execute on function public.budget_v2_pras_allocate_payment(uuid,uuid,integer,text) to authenticated;

create function public.budget_v2_pras_return_treasury_payment(p_company uuid,p_id uuid,p_version integer,p_reason text)
returns void
language plpgsql security definer
set search_path = ''
as $$
declare
  draft pras_private.payment_drafts%rowtype;
  item pras_private.payment_request_submissions%rowtype;
  reason text:=btrim(coalesce(p_reason,''));
begin
  perform pras_private.treasury_require_role(p_company,'treasury',true);
  if length(reason) not between 1 and 1000 then raise exception 'Explain why this payment is being returned' using errcode='22023'; end if;
  select d.* into draft from pras_private.payment_drafts d join pras_private.payment_request_submissions s
    on s.draft_id=d.id and s.company_id=p_company where d.id=p_id for update of d;
  if not found then raise exception 'This request is unavailable in the company' using errcode='42501'; end if;
  select * into item from pras_private.payment_request_submissions where draft_id=p_id;
  if item.status is distinct from 'pending_treasury' or draft.version is distinct from p_version then
    raise exception 'This request changed. Refresh the Treasury queue.' using errcode='P0001';
  end if;
  if auth.uid() in (draft.created_by,item.finance_by,item.funding_selected_by) then
    raise exception 'An independent Treasury reviewer is required' using errcode='42501';
  end if;
  update pras_private.payment_request_submissions set status='pending_finance',treasury_account_id=null,
    funding_selected_by=null,review_note=reason where draft_id=p_id;
  update pras_private.payment_drafts set version=version+1,updated_at=clock_timestamp() where id=p_id;
  insert into pras_private.payment_request_events(draft_id,event,actor_id,budget_id,amount_sar,note)
  values(p_id,'treasury_returned',auth.uid(),item.budget_id,item.reserved_sar,reason);
end;
$$;
revoke all on function public.budget_v2_pras_return_treasury_payment(uuid,uuid,integer,text) from public,anon;
grant execute on function public.budget_v2_pras_return_treasury_payment(uuid,uuid,integer,text) to authenticated;
