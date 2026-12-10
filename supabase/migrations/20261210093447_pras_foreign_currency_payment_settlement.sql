alter table pras_private.companies
  add column fx_rate_tolerance_pct numeric(7,4) not null default 0 check (fx_rate_tolerance_pct between 0 and 100),
  add column fx_fee_tolerance_sar numeric(14,2) not null default 0 check (fx_fee_tolerance_sar>=0 and fx_fee_tolerance_sar<1000000000000),
  add column fx_policy_version integer not null default 1;
alter table pras_private.payment_request_submissions
  add column fx_quote_id uuid references pras_private.fx_rate_quotes(id),
  add column fx_estimated_fee numeric(14,2),add column fx_total_sar numeric(14,2),
  add column fx_rate_tol numeric(7,4),add column fx_fee_tol numeric(14,2),
  add check ((fx_quote_id is null and fx_estimated_fee is null and fx_total_sar is null and fx_rate_tol is null and fx_fee_tol is null)
    or (fx_quote_id is not null and fx_estimated_fee is not null and fx_estimated_fee>=0 and fx_total_sar is not null
      and fx_total_sar>fx_estimated_fee and fx_rate_tol is not null and fx_rate_tol between 0 and 100
      and fx_fee_tol is not null and fx_fee_tol>=0));
alter table pras_private.payment_executions add column actual_fx_rate numeric(16,8),add column actual_fx_fee numeric(14,2),
  add check ((actual_fx_rate is null and actual_fx_fee is null)
    or (actual_fx_rate is not null and actual_fx_rate>0 and actual_fx_fee is not null and actual_fx_fee>=0));

create function pras_private.latest_payment_quote(p_company uuid,p_currency text)
returns setof pras_private.fx_rate_quotes language sql stable set search_path = '' as $$
  select q.* from pras_private.fx_rate_quotes q where q.company_id=p_company and q.currency=p_currency and q.status='approved'
    and q.quote_date<=(now() at time zone 'Asia/Riyadh')::date order by q.quote_date desc,q.decided_at desc,q.id desc limit 1;
$$;
create function public.budget_v2_pras_payment_fx_quote(p_id uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare draft pras_private.payment_drafts; co uuid;
begin
  perform pras_private.require_requester();
  select * into draft from pras_private.payment_drafts where id=p_id and created_by=auth.uid();
  if not found or not pras_private.requester_center(draft.cost_center_id) then raise exception 'This draft is unavailable' using errcode='42501'; end if;
  select company_id into co from pras_private.cost_centers where id=draft.cost_center_id;
  return (select jsonb_build_object('id',q.id,'rate',q.sar_per_unit::text,'date',q.quote_date,'source',q.source_reference,
    'principal_sar',round(draft.amount*q.sar_per_unit,2)::text) from pras_private.latest_payment_quote(co,draft.currency) q);
end;
$$;
create function public.budget_v2_pras_fx_payment_policy(p_company uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  perform pras_private.require_admin();
  return (select jsonb_build_object('version',fx_policy_version,'rate',fx_rate_tolerance_pct::text,'fee',fx_fee_tolerance_sar::text)
    from pras_private.companies where id=p_company);
end;
$$;
create function public.budget_v2_pras_set_fx_payment_policy(p_company uuid,p_version integer,p_rate numeric,p_fee numeric)
returns void language plpgsql security definer set search_path = '' as $$
begin
  perform pras_private.require_admin();
  if not pras_private.recent_review_totp() then raise exception 'Confirm your authenticator' using errcode='42501'; end if;
  if p_rate is null or not(p_rate between 0 and 100) or round(p_rate,4)<>p_rate
    or p_fee is null or not(p_fee>=0 and p_fee<1000000000000) or round(p_fee,2)<>p_fee then
    raise exception 'Enter a valid rate percentage and SAR fee tolerance' using errcode='22023';
  end if;
  update pras_private.companies set fx_rate_tolerance_pct=p_rate,fx_fee_tolerance_sar=p_fee,fx_policy_version=fx_policy_version+1
    where id=p_company and fx_policy_version=p_version;
  if not found then raise exception 'FX policy changed. Reload the settings' using errcode='22023'; end if;
end;
$$;

CREATE OR REPLACE FUNCTION pras_private.verify_payment_submission(p_draft pras_private.payment_drafts, p_company uuid)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
begin
  if p_draft.currency<>'SAR' and p_draft.payment_method is distinct from 'bank_transfer' then
    raise exception 'Foreign-currency payments require a bank account approved for that currency' using errcode='22023';
  end if;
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
create function pras_private.submit_payment_amount(p_id uuid,p_version integer,p_quote uuid,p_fee numeric)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  draft pras_private.payment_drafts%rowtype;
  request pras_private.payment_request_submissions%rowtype;
  company uuid;
  company_code text;
  request_year integer:=extract(year from (now() at time zone 'Asia/Riyadh'));
  budget_month date;
  budget uuid;
  next_number bigint;
  quote pras_private.fx_rate_quotes;
  approved_sar numeric;
  rate_tol numeric;
  fee_tol numeric;
begin
  if not pras_private.payment_backup_role(null,'requester',p_id) then perform pras_private.require_requester(); end if;
       select * into draft from pras_private.payment_drafts where id=p_id and (created_by=auth.uid() or pras_private.payment_backup_role(null,'requester',p_id)) for update;
  if not found then raise exception 'This draft is unavailable for submission' using errcode='42501'; end if;
  if not pras_private.requester_center(draft.cost_center_id) and not pras_private.payment_backup_role(null,'requester',p_id) then raise exception 'Requester access is required for this cost center' using errcode='42501'; end if;
  select * into request from pras_private.payment_request_submissions where draft_id=p_id;
  if request.status='pending_finance' and request.submitted_from_version=p_version and draft.version=p_version+1 and request.fx_quote_id is not distinct from p_quote
    and request.fx_estimated_fee is not distinct from p_fee then
    return request.reference;
  end if;
  if draft.version is distinct from p_version or request.status not in ('withdrawn','returned') then
    raise exception 'This payment request changed. Refresh your drafts.' using errcode='P0001';
  end if;
  select co.id,co.code into company,company_code from pras_private.cost_centers cc
    join pras_private.companies co on co.id=cc.company_id join budget_v2.departments d on d.id=cc.department_id
    where cc.id=draft.cost_center_id;
  if company is null then raise exception 'Choose an available cost center' using errcode='22023'; end if;
  perform pras_private.payment_project_name(draft.project_id,draft.cost_center_id);
  perform pras_private.verify_payment_submission(draft,company);
  if draft.currency='SAR' then
    if p_quote is not null or p_fee is not null then raise exception 'SAR payments do not use FX fields' using errcode='22023'; end if;
    approved_sar:=draft.amount;
  else
    select * into quote from pras_private.latest_payment_quote(company,draft.currency);
    if quote.id is null or quote.id is distinct from p_quote or p_fee is null or not(p_fee>=0 and p_fee<1000000000000)
      or p_fee<>round(p_fee,2) then
      raise exception 'Review the latest approved quote and enter the estimated fee in SAR' using errcode='22023';
    end if;
    select fx_rate_tolerance_pct,fx_fee_tolerance_sar into rate_tol,fee_tol from pras_private.companies where id=company;
    approved_sar:=round(draft.amount*quote.sar_per_unit,2)+p_fee;
    if approved_sar<=p_fee or approved_sar>=1000000000000 then
      raise exception 'The converted amount is outside the supported range' using errcode='22023';
    end if;
  end if;
  budget_month:=date_trunc('month',draft.due_date::timestamp)::date;
  update pras_private.payment_monthly_limits
  set reserved_sar=reserved_sar+approved_sar
  where cost_center_id=draft.cost_center_id and period=budget_month and approved_sar<=limit_sar-reserved_sar-spent_sar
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
  insert into pras_private.payment_request_submissions(draft_id,company_id,reference,budget_id,reserved_sar,status,submitted_at,submitted_from_version,fx_quote_id,fx_estimated_fee,fx_total_sar,fx_rate_tol,fx_fee_tol)
  values(p_id,company,request.reference,budget,approved_sar,'pending_finance',clock_timestamp(),p_version,p_quote,p_fee,
    case when p_quote is not null then approved_sar end,rate_tol,fee_tol)
  on conflict(draft_id) do update set budget_id=excluded.budget_id,reserved_sar=excluded.reserved_sar,status='pending_finance',
    submitted_at=excluded.submitted_at,submitted_from_version=excluded.submitted_from_version,review_note=null,finance_by=null,
    fx_quote_id=excluded.fx_quote_id,fx_estimated_fee=excluded.fx_estimated_fee,fx_total_sar=excluded.fx_total_sar,
    fx_rate_tol=excluded.fx_rate_tol,fx_fee_tol=excluded.fx_fee_tol;
  update pras_private.payment_drafts set version=version+1,updated_at=clock_timestamp() where id=p_id;
  insert into pras_private.payment_request_events(draft_id,event,actor_id,budget_id,amount_sar)
  values(p_id,'submitted',auth.uid(),budget,approved_sar);
  return request.reference;
end;
$function$;
create function pras_private.record_payment_amount(p_company uuid, p_id uuid, p_version integer, p_executed_on date, p_reference text, p_proof_name text, p_proof_mime text, p_proof_base64 text,p_rate numeric,p_fee numeric,p_check boolean)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  draft pras_private.payment_drafts%rowtype;
  item pras_private.payment_request_submissions%rowtype;
  today date:=(now() at time zone 'Asia/Riyadh')::date;
  proof_name text:=btrim(coalesce(p_proof_name,''));
  pay_ref text:=btrim(coalesce(p_reference,''));
  proof bytea;
  final_on date;
  approved_sar numeric;
  debit_sar numeric;
  approved_rate numeric;
  budget_period date;
begin
  perform pras_private.treasury_require_role(p_company,'treasury',not p_check);
  select d.* into draft from pras_private.payment_drafts d join pras_private.payment_request_submissions s
    on s.draft_id=d.id and s.company_id=p_company where d.id=p_id for update of d;
  if not found then raise exception 'This request is unavailable in the company' using errcode='42501'; end if;
  select * into item from pras_private.payment_request_submissions where draft_id=p_id;
  if not pras_private.payment_execution_actor(auth.uid(),draft.created_by,item) or pras_private.payment_backup_submitter(p_id) then
    raise exception 'An independent Treasury operator is required' using errcode='42501';
  end if;
  if not p_check and item.status='paid' and draft.version=p_version+1 and exists (
    select 1 from pras_private.payment_executions e where e.draft_id=p_id and e.recorded_by=auth.uid()
      and e.payment_reference=pay_ref and e.executed_on=p_executed_on
      and e.actual_fx_rate is not distinct from p_rate and e.actual_fx_fee is not distinct from p_fee
  ) then return; end if;
  if item.status is distinct from 'approved' or draft.version is distinct from p_version then
    raise exception 'This request is no longer awaiting execution. Refresh the queue.' using errcode='P0001';
  end if;
  select (recorded_at at time zone 'Asia/Riyadh')::date into final_on
    from pras_private.payment_request_events where draft_id=p_id
      and event=case when item.executive_approval_required then 'executive_second_approved' else 'treasury_allocated' end
    order by id desc limit 1;
  final_on:=coalesce(final_on,(item.submitted_at at time zone 'Asia/Riyadh')::date);
  if p_executed_on is null or not isfinite(p_executed_on) or p_executed_on not between final_on and today
    or (not p_check and (length(pay_ref) not between 1 and 120 or length(proof_name) not between 1 and 160
      or proof_name ~ '[[:cntrl:]/]' or strpos(proof_name,chr(92))>0)) then
    raise exception 'Enter a valid execution date, bank or cash receipt reference and proof name' using errcode='22023';
  end if;
  if not p_check then proof:=pras_private.payment_execution_proof(p_proof_base64,p_proof_mime); end if;
  perform pras_private.verify_payment_submission(draft,p_company);
  approved_sar:=coalesce(item.fx_total_sar,draft.amount);
  if item.reserved_sar<>approved_sar then raise exception 'The reserved budget differs from the approved amount' using errcode='P0001'; end if;
  if draft.currency='SAR' then
    if p_rate is not null or p_fee is not null then raise exception 'SAR payments do not use FX fields' using errcode='22023'; end if;
    debit_sar:=draft.amount;
  else
    select sar_per_unit into approved_rate from pras_private.fx_rate_quotes where id=item.fx_quote_id;
    if approved_rate is null or p_rate is null or not(p_rate>0 and p_rate<100000000) or round(p_rate,8)<>p_rate
      or p_fee is null or not(p_fee>=0 and p_fee<1000000000000) or round(p_fee,2)<>p_fee then
      raise exception 'Enter the bank rate and fees in SAR' using errcode='22023';
    end if;
    if abs(p_rate-approved_rate)>approved_rate*item.fx_rate_tol/100 or p_fee>item.fx_estimated_fee+item.fx_fee_tol then
      raise exception 'The rate or fees exceed the approved tolerance' using errcode='22023';
    end if;
    debit_sar:=round(draft.amount*p_rate,2)+p_fee;
    if debit_sar<=p_fee or debit_sar>=1000000000000 then raise exception 'The executed amount is outside the supported range' using errcode='22023'; end if;
  end if;

  perform 1 from pras_private.treasury_accounts where id=item.treasury_account_id and company_id=p_company and status='active'
    and account_type=case draft.payment_method when 'cash' then 'cash' else 'bank' end
    and reserved_sar>=item.covered_liquidity_sar and balance_sar-minimum_sar-reserved_sar+item.covered_liquidity_sar>=debit_sar
    for update;
  if not found then raise exception 'Full liquidity from the approved funding account is required' using errcode='22023'; end if;
  select period into budget_period from pras_private.payment_monthly_limits where id=item.budget_id and reserved_sar>=approved_sar
    and spent_sar+reserved_sar-approved_sar+debit_sar<=limit_sar for update;
  if not found then raise exception 'The available budget does not cover the actual SAR debit' using errcode='22023'; end if;
  perform pras_private.require_open_fiscal_date(p_company,budget_period);
  perform pras_private.require_open_fiscal_date(p_company,p_executed_on);
  if debit_sar>approved_sar then
    perform pras_private.require_approval_amount(p_company,item.finance_by,debit_sar);
    perform pras_private.require_approval_amount(p_company,item.funding_selected_by,debit_sar);
    perform pras_private.require_approval_amount(p_company,item.executive_first_by,debit_sar);
    perform pras_private.require_approval_amount(p_company,item.executive_second_by,debit_sar);
  end if;
  if p_check then return; end if;
  update pras_private.treasury_accounts set balance_sar=balance_sar-debit_sar,reserved_sar=reserved_sar-item.covered_liquidity_sar
    where id=item.treasury_account_id;
  update pras_private.payment_monthly_limits set reserved_sar=reserved_sar-approved_sar,spent_sar=spent_sar+debit_sar where id=item.budget_id;
  insert into pras_private.payment_executions(draft_id,account_id,executed_on,amount_sar,payment_reference,proof_name,proof_mime,proof_bytes,recorded_by,actual_fx_rate,actual_fx_fee)
  values(p_id,item.treasury_account_id,p_executed_on,debit_sar,pay_ref,proof_name,p_proof_mime,proof,auth.uid(),p_rate,p_fee);
  update pras_private.payment_request_submissions set status='paid',reserved_sar=0,covered_liquidity_sar=debit_sar where draft_id=p_id;
  update pras_private.payment_drafts set version=version+1,updated_at=clock_timestamp() where id=p_id;
  insert into pras_private.payment_request_events(draft_id,event,actor_id,budget_id,amount_sar)
  values(p_id,'payment_recorded',auth.uid(),item.budget_id,debit_sar);
exception when unique_violation then
  raise exception 'This bank or cash receipt reference is already recorded for the account' using errcode='23505';
end;
$function$;

create or replace function public.budget_v2_pras_submit_payment(p_id uuid,p_version integer)
returns text language sql security definer set search_path = '' as $$
  select pras_private.submit_payment_amount(p_id,p_version,null,null);
$$;
create function public.budget_v2_pras_submit_fx_payment(p_id uuid,p_version integer,p_quote uuid,p_fee numeric)
returns text language sql security definer set search_path = '' as $$
  select pras_private.submit_payment_amount(p_id,p_version,p_quote,p_fee);
$$;
create or replace function public.budget_v2_pras_record_executed_payment(p_company uuid,p_id uuid,p_version integer,
  p_executed_on date,p_reference text,p_proof_name text,p_proof_mime text,p_proof_base64 text)
returns void language sql security definer set search_path = '' as $$
  select pras_private.record_payment_amount(p_company,p_id,p_version,p_executed_on,p_reference,p_proof_name,p_proof_mime,p_proof_base64,null,null,false);
$$;
create function public.budget_v2_pras_record_fx_payment(p_company uuid,p_id uuid,p_version integer,
  p_executed_on date,p_reference text,p_proof_name text,p_proof_mime text,p_proof_base64 text,p_rate numeric,p_fee numeric)
returns void language sql security definer set search_path = '' as $$
  select pras_private.record_payment_amount(p_company,p_id,p_version,p_executed_on,p_reference,p_proof_name,p_proof_mime,p_proof_base64,p_rate,p_fee,false);
$$;
create function public.budget_v2_pras_check_fx_payment(p_company uuid,p_id uuid,p_version integer,p_executed_on date,p_rate numeric,p_fee numeric)
returns void language sql security definer set search_path = '' as $$
  select pras_private.record_payment_amount(p_company,p_id,p_version,p_executed_on,null,null,null,null,p_rate,p_fee,true);
$$;
revoke all on function pras_private.latest_payment_quote(uuid,text),pras_private.submit_payment_amount(uuid,integer,uuid,numeric),
  pras_private.record_payment_amount(uuid,uuid,integer,date,text,text,text,text,numeric,numeric,boolean) from public,anon,authenticated;
revoke all on function public.budget_v2_pras_payment_fx_quote(uuid),public.budget_v2_pras_fx_payment_policy(uuid),
  public.budget_v2_pras_set_fx_payment_policy(uuid,integer,numeric,numeric),public.budget_v2_pras_submit_fx_payment(uuid,integer,uuid,numeric),
  public.budget_v2_pras_record_fx_payment(uuid,uuid,integer,date,text,text,text,text,numeric,numeric),
  public.budget_v2_pras_check_fx_payment(uuid,uuid,integer,date,numeric,numeric) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_payment_fx_quote(uuid),public.budget_v2_pras_fx_payment_policy(uuid),
  public.budget_v2_pras_set_fx_payment_policy(uuid,integer,numeric,numeric),public.budget_v2_pras_submit_fx_payment(uuid,integer,uuid,numeric),
  public.budget_v2_pras_record_fx_payment(uuid,uuid,integer,date,text,text,text,text,numeric,numeric),
  public.budget_v2_pras_check_fx_payment(uuid,uuid,integer,date,numeric,numeric) to authenticated;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_payment_finance_queue(p_company_id uuid, p_page integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() or not exists (
    select 1 from pras_private.beneficiary_review_roles where company_id=p_company_id and user_id=auth.uid() and role_code='finance'
  ) then raise exception 'Finance approval access is required for this company' using errcode='42501'; end if;
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.submitted_at,q.id) from (
    select d.id,d.version,s.reference,s.submitted_at,d.purpose,d.due_date,d.payment_method,coalesce(s.fx_total_sar,d.amount)::text as amount_sar,d.currency,d.amount::text as original_amount,s.fx_estimated_fee::text,
      c.code as cost_center,b.name as beneficiary,a.bank_name,a.last_four,d.created_by<>auth.uid() as actionable,
      s.status as finance_status, s.review_note as funding_note,
      case when s.status='pending_finance' then co.executive_approval_enabled else s.executive_approval_required end as executive_approval_required
    from pras_private.payment_request_submissions s join pras_private.payment_drafts d on d.id=s.draft_id
    join pras_private.companies co on co.id=s.company_id
    join pras_private.cost_centers c on c.id=d.cost_center_id join pras_private.beneficiaries b on b.id=d.beneficiary_id
    left join pras_private.beneficiary_bank_accounts a on a.id=d.bank_account_id
    where s.company_id=p_company_id and (s.status='pending_finance' or (s.status='pending_treasury' and s.treasury_account_id is null))
    order by s.submitted_at,d.id limit 26 offset 25*p_page
  )q),'[]'::jsonb);
end;
$function$;
CREATE OR REPLACE FUNCTION public.budget_v2_pras_payment_executive_queue(p_company uuid, p_page integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  stage text:=pras_private.payment_executive_stage(p_company,false);
begin
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.submitted_at,q.id) from (
    select d.id,d.version,d.purpose,d.due_date,coalesce(s.fx_total_sar,d.amount)::text as amount_sar,d.currency,d.amount::text as original_amount,s.fx_estimated_fee::text,s.reference,s.submitted_at,
      s.covered_liquidity_sar::text as covered_sar,
      (s.reserved_sar-s.covered_liquidity_sar)::text as shortfall_sar,
      b.name as beneficiary,c.code as cost_center,a.label as funding_account,s.movement_type,
      s.status,s.review_note,prior.display_name as first_approver,
      pras_private.payment_executive_independent(auth.uid(),d.created_by,s) as actionable,
      (b.status is distinct from 'approved' or coalesce(b.document_expiry < (now() at time zone 'Asia/Riyadh')::date,false)
        or a.status is distinct from 'active'
        or (d.payment_method='bank_transfer' and dest.status is distinct from 'approved')) as destination_blocked
    from pras_private.payment_request_submissions s
    join pras_private.payment_drafts d on d.id=s.draft_id
    join pras_private.cost_centers c on c.id=d.cost_center_id
    join pras_private.beneficiaries b on b.id=d.beneficiary_id
    join pras_private.treasury_accounts a on a.id=s.treasury_account_id
    left join pras_private.beneficiary_bank_accounts dest on dest.id=d.bank_account_id
    left join budget_v2.members prior on prior.user_id=s.executive_first_by
    where s.company_id=p_company and s.status=stage
    order by s.submitted_at,d.id limit 26 offset 25*p_page
  )q),'[]'::jsonb);
end;
$function$;
CREATE OR REPLACE FUNCTION public.budget_v2_pras_treasury_payment_queue(p_company uuid, p_page integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform pras_private.treasury_require_role(p_company,'treasury',false);
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.submitted_at,q.id) from (
    select d.id,d.version,d.purpose,d.payment_method,coalesce(s.fx_total_sar,d.amount)::text as amount_sar,d.currency,d.amount::text as original_amount,s.fx_estimated_fee::text,s.reference,s.submitted_at,a.label as account_label,s.executive_approval_required,
      greatest(a.balance_sar-a.minimum_sar-a.reserved_sar,0)::text as available_sar,
      a.status='active' and d.created_by<>auth.uid() and s.finance_by is distinct from auth.uid()
        and s.funding_selected_by is distinct from auth.uid() as actionable
    from pras_private.payment_request_submissions s join pras_private.payment_drafts d on d.id=s.draft_id
    join pras_private.treasury_accounts a on a.id=s.treasury_account_id
    where s.company_id=p_company and s.status='pending_treasury'
    order by s.submitted_at,d.id limit 26 offset 25*p_page
  )q),'[]'::jsonb);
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
    select d.id,d.version,d.purpose,coalesce(e.amount_sar,s.fx_total_sar,d.amount)::text as amount_sar,d.currency,d.amount::text as original_amount,s.fx_estimated_fee::text,s.fx_rate_tol::text,s.fx_fee_tol::text,q.sar_per_unit::text as approved_rate,e.actual_fx_rate::text,e.actual_fx_fee::text,s.reference,s.submitted_at,
      s.status='paid' as paid,e.executed_on,e.record_number,e.payment_reference,
      b.name as beneficiary,a.label as funding_account,s.movement_type,bank.last_four as beneficiary_last_four,
      greatest(coalesce(s.fx_total_sar,d.amount)-s.covered_liquidity_sar-greatest(a.balance_sar-a.minimum_sar-a.reserved_sar,0),0)::text as shortfall_sar,
      pras_private.payment_execution_actor(auth.uid(),d.created_by,s) as actionable,
      (b.payment_hold or b.status is distinct from 'approved' or coalesce(b.document_expiry < (now() at time zone 'Asia/Riyadh')::date,false)
       or a.status is distinct from 'active' or (d.payment_method='bank_transfer' and bank.status is distinct from 'approved')) as destination_blocked,b.payment_hold as beneficiary_on_hold
    from pras_private.payment_request_submissions s
    join pras_private.payment_drafts d on d.id=s.draft_id
    join pras_private.beneficiaries b on b.id=d.beneficiary_id
    join pras_private.treasury_accounts a on a.id=s.treasury_account_id
    left join pras_private.beneficiary_bank_accounts bank on bank.id=d.bank_account_id
    left join pras_private.payment_executions e on e.draft_id=d.id
    left join pras_private.fx_rate_quotes q on q.id=s.fx_quote_id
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
    select r.id, r.cost_center_id, r.project_id::text,r.project_name,r.purpose, r.amount::text as amount, r.currency, r.due_date,
      r.updated_at, r.version, r.created_by = auth.uid() and (s.status is null or s.status in ('withdrawn','returned')) as editable,
      coalesce(s.status,'draft') as request_status, s.reference as request_reference,
      case when administrator or r.created_by=auth.uid() then s.review_note end as request_note, s.executive_approval_required,s.fx_total_sar::text,
      case when administrator or r.created_by=auth.uid() then e.executed_on end as executed_on,
      case when administrator or r.created_by=auth.uid() then e.payment_reference end as execution_reference,
      case when administrator or r.created_by=auth.uid() then e.amount_sar::text end as paid_sar,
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
    'project_options',(select coalesce(jsonb_agg(jsonb_build_object('center',l.cost_center_id,'id',p.id::text,'name',p.name)
      order by p.name,p.id),'[]'::jsonb) from pras_private.project_cost_centers l join budget_v2.projects p on p.id=l.project_id
      where l.active and pras_private.requester_center(l.cost_center_id)),
    'cost_centers', (select coalesce(jsonb_agg(jsonb_build_object(
      'id', cc.id, 'company_id', cc.company_id, 'code', cc.code, 'name', cc.name, 'department_id', d.id::text, 'department', coalesce(d.name, cc.department_name), 'available', d.id is not null
    ) order by cc.code), '[]'::jsonb) from pras_private.cost_centers cc left join budget_v2.departments d on d.id = cc.department_id
      where administrator or (d.id is not null and pras_private.requester_scope(cc.company_id,cc.department_id)))
  );
end;
$function$;
CREATE OR REPLACE FUNCTION public.budget_v2_pras_payment_report(p_company uuid, p_view text, p_from date, p_to date, p_page integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  from_at timestamptz;
  until_at timestamptz;
begin
  perform pras_private.require_payment_report_access(p_company);
  if p_view is null or p_view not in ('outstanding','paid')
    or p_page is null or p_page not between 0 and 100000 or p_from>p_to
    or p_from not between date '1900-01-01' and date '9999-12-31'
    or p_to not between date '1900-01-01' and date '9999-12-31' then
    raise exception 'Invalid payment report filters' using errcode='22023';
  end if;

  from_at := p_from::timestamp at time zone 'Asia/Riyadh';
  until_at := (p_to+1)::timestamp at time zone 'Asia/Riyadh';
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.report_date desc,q.id desc) from (
    select s.draft_id as id,s.reference,s.status,d.due_date,coalesce(e.amount_sar,s.fx_total_sar,d.amount)::text as amount_sar,
      c.code as cost_center,b.name as beneficiary,e.payment_reference,
      case when p_view='paid' then e.executed_on else (s.submitted_at at time zone 'Asia/Riyadh')::date end as report_date
    from pras_private.payment_request_submissions s
    join pras_private.payment_drafts d on d.id=s.draft_id
    join pras_private.cost_centers c on c.id=d.cost_center_id
    left join pras_private.beneficiaries b on b.id=d.beneficiary_id
    left join pras_private.payment_executions e on e.draft_id=s.draft_id
    where s.company_id=p_company and (
      (p_view='paid' and s.status='paid' and e.executed_on is not null
        and (p_from is null or e.executed_on>=p_from) and (p_to is null or e.executed_on<=p_to))
      or (p_view='outstanding' and s.status in ('pending_finance','pending_treasury',
        'pending_executive','pending_executive_second','approved','returned')
        and (p_from is null or s.submitted_at>=from_at) and (p_to is null or s.submitted_at<until_at))
    )
    order by report_date desc,s.draft_id desc limit 26 offset 25*p_page
  )q),'[]'::jsonb);
end;
$function$;