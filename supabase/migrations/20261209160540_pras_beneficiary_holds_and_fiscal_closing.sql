alter table pras_private.beneficiaries add column payment_hold boolean not null default false;

create table pras_private.beneficiary_payment_hold_events (
  id bigint generated always as identity primary key,
  beneficiary_id uuid not null references pras_private.beneficiaries(id),
  held boolean not null,
  reason text not null check (length(btrim(reason)) between 1 and 500),
  actor_id uuid not null references budget_v2.members(user_id),
  recorded_at timestamptz not null default clock_timestamp()
);
create index pras_beneficiary_hold_history_idx on pras_private.beneficiary_payment_hold_events(beneficiary_id,id desc);
alter table pras_private.beneficiary_payment_hold_events enable row level security;
revoke all on table pras_private.beneficiary_payment_hold_events from public,anon,authenticated;

create function public.budget_v2_pras_beneficiary_payment_controls(p_company uuid,p_query text,p_page integer)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare term text:=lower(btrim(coalesce(p_query,'')));
begin
  perform pras_private.treasury_require_role(p_company,'finance',false);
  if p_page is null or p_page not between 0 and 100000 or length(term)>150 then
    raise exception 'Choose valid beneficiary search filters' using errcode='22023';
  end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.payment_hold desc,q.name,q.id) from (
    select b.id,b.name,'BEN-'||b.beneficiary_no as reference,b.payment_hold,b.version,
      (select e.reason from pras_private.beneficiary_payment_hold_events e
        where e.beneficiary_id=b.id order by e.id desc limit 1) as last_reason
    from pras_private.beneficiaries b where b.company_id=p_company and b.status='approved'
      and (term='' or strpos(lower(b.name),term)>0 or term in (b.beneficiary_no::text,'ben-'||b.beneficiary_no))
    order by b.payment_hold desc,b.name,b.id limit 26 offset p_page*25
  )q),'[]'::jsonb);
end;
$$;

create function public.budget_v2_pras_set_beneficiary_hold(p_company uuid,p_id uuid,p_version integer,p_hold boolean,p_reason text)
returns void language plpgsql security definer set search_path = '' as $$
declare reason_text text:=btrim(p_reason);
begin
  perform pras_private.treasury_require_role(p_company,'finance',true);
  if p_hold is null or p_version is null or coalesce(length(reason_text),0) not between 1 and 500 then
    raise exception 'Provide a reason for the payment hold or release' using errcode='22023';
  end if;
  update pras_private.beneficiaries set payment_hold=p_hold,version=version+1,updated_at=clock_timestamp()
    where id=p_id and company_id=p_company and status='approved' and version=p_version and payment_hold<>p_hold;
  if not found then raise exception 'The beneficiary changed. Reload the record and try again' using errcode='22023'; end if;
  insert into pras_private.beneficiary_payment_hold_events(beneficiary_id,held,reason,actor_id)
    values(p_id,p_hold,reason_text,auth.uid());
end;
$$;

revoke all on function public.budget_v2_pras_beneficiary_payment_controls(uuid,text,integer),
  public.budget_v2_pras_set_beneficiary_hold(uuid,uuid,integer,boolean,text) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_beneficiary_payment_controls(uuid,text,integer),
  public.budget_v2_pras_set_beneficiary_hold(uuid,uuid,integer,boolean,text) to authenticated;
CREATE OR REPLACE FUNCTION pras_private.verify_payment_submission(p_draft pras_private.payment_drafts, p_company uuid)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
begin
  if p_draft.currency<>'SAR' then raise exception 'Payment requests currently use SAR for budget reservations' using errcode='22023'; end if;
  if p_draft.payment_method is null then raise exception 'Choose a payment method before submitting' using errcode='22023'; end if;
  perform 1 from pras_private.beneficiaries b where b.id=p_draft.beneficiary_id and b.company_id=p_company
    and b.status='approved' and not b.payment_hold and (b.document_expiry is null or b.document_expiry >= (now() at time zone 'Asia/Riyadh')::date) for share;
  if not found then raise exception 'An approved beneficiary with current documents and no payment hold is required' using errcode='22023'; end if;
  if p_draft.payment_method='bank_transfer' then
    perform 1 from pras_private.beneficiary_bank_accounts a where a.id=p_draft.bank_account_id and a.beneficiary_id=p_draft.beneficiary_id
      and a.currency=p_draft.currency and a.status='approved' for share;
    if not found then raise exception 'An approved bank account for this beneficiary and currency is required' using errcode='22023'; end if;
  end if;
end;
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_draft_payment_options(p_company_id uuid, p_beneficiary_id uuid, p_currency text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  eligible boolean;
begin
  perform pras_private.require_requester();
  if p_company_id is null or not pras_private.requester_scope(p_company_id,null) then raise exception 'Requester access is required for this company' using errcode='42501'; end if;
  select exists (
    select 1 from pras_private.beneficiaries b where b.id=p_beneficiary_id and b.company_id=p_company_id
      and b.status='approved' and not b.payment_hold and (b.document_expiry is null or b.document_expiry >= (now() at time zone 'Asia/Riyadh')::date)
  ) into eligible;
  return jsonb_build_object(
    'eligible',eligible,
    'accounts',case when eligible then coalesce((
      select jsonb_agg(jsonb_build_object('id',a.id,'bank_name',a.bank_name,'last_four',a.last_four) order by a.bank_name,a.last_four,a.id)
      from pras_private.beneficiary_bank_accounts a
      where a.beneficiary_id=p_beneficiary_id and a.status='approved' and a.currency=p_currency
    ),'[]'::jsonb) else '[]'::jsonb end
  );
end;
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_payment_execution_queue(p_company uuid, p_page integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform pras_private.treasury_require_role(p_company,'treasury',false);
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.paid,q.submitted_at,q.id) from (
    select d.id,d.version,d.purpose,d.amount::text as amount_sar,s.reference,s.submitted_at,
      s.status='paid' as paid,e.executed_on,e.payment_reference,
      b.name as beneficiary,a.label as funding_account,s.movement_type,bank.last_four as beneficiary_last_four,
      greatest(d.amount-s.covered_liquidity_sar-greatest(a.balance_sar-a.minimum_sar-a.reserved_sar,0),0)::text as shortfall_sar,
      pras_private.payment_execution_actor(auth.uid(),d.created_by,s) as actionable,
      (b.payment_hold or b.status is distinct from 'approved' or coalesce(b.document_expiry < (now() at time zone 'Asia/Riyadh')::date,false)
       or a.status is distinct from 'active' or (d.payment_method='bank_transfer' and bank.status is distinct from 'approved')) as destination_blocked,b.payment_hold as beneficiary_on_hold
    from pras_private.payment_request_submissions s
    join pras_private.payment_drafts d on d.id=s.draft_id
    join pras_private.beneficiaries b on b.id=d.beneficiary_id
    join pras_private.treasury_accounts a on a.id=s.treasury_account_id
    left join pras_private.beneficiary_bank_accounts bank on bank.id=d.bank_account_id
    left join pras_private.payment_executions e on e.draft_id=d.id
    where s.company_id=p_company and s.status in ('approved','paid')
    order by s.status='paid',s.submitted_at,d.id limit 26 offset 25*p_page
  )q),'[]'::jsonb);
end;
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_draft_workspace(p_page integer DEFAULT 0)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  access_state text := pras_private.admin_state();
  records jsonb;
  administrator boolean := access_state='ready';
begin
  if access_state='landing' and pras_private.requester_scope(null,null) then
    access_state := case when pras_private.review_mfa_ok() then 'ready' else 'mfa_required' end;
  end if;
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
      case when administrator or r.created_by=auth.uid() then s.review_note end as request_note, s.executive_approval_required,
      case when administrator or r.created_by=auth.uid() then e.executed_on end as executed_on,
      case when administrator or r.created_by=auth.uid() then e.payment_reference end as execution_reference,
      s.status='paid' and r.created_by=auth.uid() as can_view_proof, s.covered_liquidity_sar::text as covered_liquidity_sar, r.created_by = auth.uid() and s.status='pending_finance' as can_withdraw,
      c.id as company_id, c.code as company_code, cc.code as cost_center_code,
      r.beneficiary_id, b.name as beneficiary_name, b.beneficiary_no::text as beneficiary_no,
      r.payment_method, r.bank_account_id, a.bank_name as payment_bank_name, case when administrator or r.created_by=auth.uid() then a.last_four end as payment_bank_last_four,
      case
        when s.status='paid' or r.payment_method is null then null
        when b.payment_hold then 'This beneficiary is on payment hold.'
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
    left join pras_private.payment_executions e on e.draft_id=r.id
    where administrator or (pras_private.requester_scope(cc.company_id,cc.department_id)
      and (r.created_by=auth.uid() or s.draft_id is not null))
    order by r.updated_at desc, r.id desc
    limit 26 offset p_page * 25
  ) q;

  return jsonb_build_object(
    'state', access_state,
    'administrator', administrator,
    'drafts', records,
    'companies', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'code', code, 'name', name, 'executive_approval_enabled', executive_approval_enabled) order by name), '[]'::jsonb) from pras_private.companies where administrator or pras_private.requester_scope(id,null)),
    'departments', (select coalesce(jsonb_agg(jsonb_build_object('id', id::text, 'name', name) order by name), '[]'::jsonb) from budget_v2.departments where administrator),
    'cost_centers', (select coalesce(jsonb_agg(jsonb_build_object(
      'id', cc.id, 'company_id', cc.company_id, 'code', cc.code, 'name', cc.name, 'department_id', d.id::text, 'department', coalesce(d.name, cc.department_name), 'available', d.id is not null
    ) order by cc.code), '[]'::jsonb) from pras_private.cost_centers cc left join budget_v2.departments d on d.id = cc.department_id
      where administrator or (d.id is not null and pras_private.requester_scope(cc.company_id,cc.department_id)))
  );
end;
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_beneficiaries(p_company_id uuid, p_query text, p_page integer, p_for_draft boolean)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  term text := lower(btrim(coalesce(p_query, '')));
begin
  perform pras_private.require_requester();
  if p_company_id is null or not pras_private.requester_scope(p_company_id,null) then raise exception 'Requester access is required for this company' using errcode='42501'; end if;
  if p_page is null or p_page not between 0 and 100000 or length(term) > 150 or p_for_draft is null then
    raise exception 'Invalid registry search' using errcode = '22023';
  end if;

  return coalesce((
    select jsonb_agg(to_jsonb(q) order by q.number desc) from (
      select b.id, b.beneficiary_no as number, 'BEN-' || b.beneficiary_no as reference,
        b.name, b.beneficiary_type, b.status, b.payment_hold, b.document_expiry, b.version,
        b.created_by = auth.uid() and b.status in ('draft', 'returned') as editable,
        case when b.created_by=auth.uid() or pras_private.admin_state()='ready' then b.review_note end as review_note,
        b.document_expiry < (now() at time zone 'Asia/Riyadh')::date as expired
      from pras_private.beneficiaries b
      where b.company_id = p_company_id
        and (pras_private.admin_state()='ready' or b.created_by=auth.uid() or b.status in ('pending_treasury','pending_finance','approved'))
        and (not p_for_draft or (not b.payment_hold and b.status in ('pending_treasury', 'pending_finance', 'approved')
          and (b.document_expiry is null or b.document_expiry >= (now() at time zone 'Asia/Riyadh')::date)))
        and (term = '' or strpos(lower(b.name), term) > 0 or term in (b.beneficiary_no::text, 'ben-' || b.beneficiary_no))
      order by b.beneficiary_no desc
      limit 26 offset 25 * p_page
    ) q
  ), '[]'::jsonb);
end;
$function$;

create table pras_private.fiscal_closures (
  company_id uuid not null references pras_private.companies(id),
  fiscal_year integer not null check (fiscal_year between 1900 and 9998),
  fiscal_month integer not null check (fiscal_month between 0 and 12),
  closed boolean not null,
  primary key(company_id,fiscal_year,fiscal_month)
);
create table pras_private.fiscal_closure_events (
  id bigint generated always as identity primary key,
  company_id uuid not null,
  fiscal_year integer not null,
  fiscal_month integer not null,
  closed boolean not null,
  reason text not null,
  actor_id uuid not null references budget_v2.members(user_id),
  recorded_at timestamptz not null default clock_timestamp(),
  foreign key(company_id,fiscal_year,fiscal_month) references pras_private.fiscal_closures(company_id,fiscal_year,fiscal_month)
);
alter table pras_private.fiscal_closures enable row level security;
alter table pras_private.fiscal_closure_events enable row level security;
revoke all on table pras_private.fiscal_closures,pras_private.fiscal_closure_events from public,anon,authenticated;

create function pras_private.lock_fiscal_company(p_company uuid)
returns void language sql set search_path = '' as $$
  select pg_advisory_xact_lock(hashtextextended('pras_fiscal:'||p_company::text,0));
$$;

create function pras_private.require_open_fiscal_date(p_company uuid,p_day date)
returns void language plpgsql set search_path = '' as $$
begin
  perform pras_private.lock_fiscal_company(p_company);
  if exists(select 1 from pras_private.fiscal_closures
    where company_id=p_company and closed and fiscal_year=extract(year from p_day)
      and fiscal_month in (0,extract(month from p_day))) then
    raise exception 'This company fiscal period is closed' using errcode='22023';
  end if;
end;
$$;

create function pras_private.guard_fiscal_posting()
returns trigger language plpgsql set search_path = '' as $$
declare co uuid; posted_on date;
begin
  case tg_table_name
    when 'payment_monthly_limits' then
      select company_id into co from pras_private.cost_centers where id=new.cost_center_id;
      posted_on:=new.period;
    when 'payment_executions' then
      select company_id into co from pras_private.treasury_accounts where id=new.account_id;
      posted_on:=new.executed_on;
    when 'treasury_receipts' then
      if new.status in ('pending_finance','approved') then
        select company_id into co from pras_private.treasury_accounts where id=new.account_id;
        posted_on:=new.received_on;
      end if;
    when 'treasury_transfers' then
      if new.status='executed' then
        co:=new.company_id; posted_on:=new.executed_on;
      end if;
  end case;
  if co is not null and posted_on is not null then perform pras_private.require_open_fiscal_date(co,posted_on); end if;
  return new;
end;
$$;

create trigger pras_fiscal_payment_budget before insert or update on pras_private.payment_monthly_limits
  for each row execute function pras_private.guard_fiscal_posting();
create trigger pras_fiscal_payment_execution before insert on pras_private.payment_executions
  for each row execute function pras_private.guard_fiscal_posting();
create trigger pras_fiscal_treasury_receipt before insert or update on pras_private.treasury_receipts
  for each row execute function pras_private.guard_fiscal_posting();
create trigger pras_fiscal_treasury_transfer before update of status on pras_private.treasury_transfers
  for each row execute function pras_private.guard_fiscal_posting();

create function public.budget_v2_pras_fiscal_closures(p_company uuid,p_year integer)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  perform pras_private.require_admin();
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.fiscal_month) from (
    select c.fiscal_month,c.closed,
      (select e.reason from pras_private.fiscal_closure_events e where (e.company_id,e.fiscal_year,e.fiscal_month)
        =(c.company_id,c.fiscal_year,c.fiscal_month) order by e.id desc limit 1) as reason
    from pras_private.fiscal_closures c where c.company_id=p_company and c.fiscal_year=p_year
  )q),'[]'::jsonb);
end;
$$;

create function public.budget_v2_pras_set_fiscal_closure(p_company uuid,p_year integer,p_month integer,p_closed boolean,p_reason text)
returns void language plpgsql security definer set search_path = '' as $$
declare start_on date; end_on date; current_state boolean; reason_text text:=btrim(p_reason);
begin
  perform pras_private.require_admin();
  if not pras_private.recent_review_totp() then raise exception 'Confirm your authenticator before changing fiscal closure' using errcode='42501'; end if;
  if p_year is null or p_year not between 1900 and 9998 or p_month is null or p_month not between 0 and 12
    or p_closed is null or coalesce(length(reason_text),0) not between 1 and 500
    or not exists(select 1 from pras_private.companies where id=p_company) then
    raise exception 'Choose a company and fiscal period, and enter a reason' using errcode='22023';
  end if;
  start_on:=make_date(p_year,greatest(p_month,1),1);
  end_on:=case when p_month=0 then make_date(p_year+1,1,1) else (start_on+interval '1 month')::date end;
  perform pras_private.lock_fiscal_company(p_company);
  select closed into current_state from pras_private.fiscal_closures
    where company_id=p_company and fiscal_year=p_year and fiscal_month=p_month;
  if coalesce(current_state,false)=p_closed then return; end if;
  if not p_closed and p_month>0 and exists(select 1 from pras_private.fiscal_closures
    where company_id=p_company and fiscal_year=p_year and fiscal_month=0 and closed) then
    raise exception 'Reopen the fiscal year before reopening an individual month' using errcode='22023';
  end if;
  if p_closed and (
    exists(select 1 from pras_private.payment_request_submissions s
      join pras_private.payment_monthly_limits b on b.id=s.budget_id
      where s.company_id=p_company and b.period>=start_on and b.period<end_on and s.reserved_sar>0)
    or exists(select 1 from pras_private.treasury_receipts r join pras_private.treasury_accounts a on a.id=r.account_id
      where a.company_id=p_company and r.status='pending_finance' and r.received_on>=start_on and r.received_on<end_on)
  ) then
    raise exception 'Complete or return the pending payments and receipts in this period before closing it' using errcode='22023';
  end if;
  insert into pras_private.fiscal_closures(company_id,fiscal_year,fiscal_month,closed) values(p_company,p_year,p_month,p_closed)
    on conflict(company_id,fiscal_year,fiscal_month) do update set closed=excluded.closed;
  insert into pras_private.fiscal_closure_events(company_id,fiscal_year,fiscal_month,closed,reason,actor_id)
    values(p_company,p_year,p_month,p_closed,reason_text,auth.uid());
end;
$$;

revoke all on function pras_private.lock_fiscal_company(uuid),pras_private.require_open_fiscal_date(uuid,date),
  pras_private.guard_fiscal_posting(),public.budget_v2_pras_fiscal_closures(uuid,integer),
  public.budget_v2_pras_set_fiscal_closure(uuid,integer,integer,boolean,text) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_fiscal_closures(uuid,integer),
  public.budget_v2_pras_set_fiscal_closure(uuid,integer,integer,boolean,text) to authenticated;
