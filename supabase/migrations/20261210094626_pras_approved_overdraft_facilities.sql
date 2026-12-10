create table pras_private.treasury_overdraft_facilities (
  id uuid primary key,
  account_id uuid not null references pras_private.treasury_accounts(id),
  limit_sar numeric(14,2) not null check (limit_sar>0 and limit_sar<1000000000000),
  effective_on date not null,
  expires_on date not null,
  facility_reference text not null check (length(facility_reference) between 1 and 150),
  status text not null default 'pending_finance' check (status in ('pending_finance','approved','returned','terminated')),
  submitted_by uuid not null references budget_v2.members(user_id),
  submitted_at timestamptz not null default clock_timestamp(),
  decided_by uuid references budget_v2.members(user_id),
  decided_at timestamptz,
  decision_note text,
  terminated_by uuid references budget_v2.members(user_id),
  terminated_at timestamptz,
  termination_note text,
  check (effective_on<=expires_on and isfinite(effective_on) and isfinite(expires_on)),
  check (decided_by is null or decided_by<>submitted_by)
);
create unique index pras_overdraft_pending_idx on pras_private.treasury_overdraft_facilities(account_id) where status='pending_finance';
create index pras_overdraft_period_idx on pras_private.treasury_overdraft_facilities(account_id,effective_on,expires_on) where status='approved';
alter table pras_private.treasury_overdraft_facilities enable row level security;
revoke all on table pras_private.treasury_overdraft_facilities from public,anon,authenticated;

create function pras_private.overdraft_limit(p_account uuid,p_day date)
returns numeric language sql stable set search_path = '' as $$
  select coalesce(max(f.limit_sar),0) from pras_private.treasury_overdraft_facilities f
    where f.account_id=p_account and f.status='approved' and p_day between f.effective_on and f.expires_on
      and (f.decided_at at time zone 'Asia/Riyadh')::date<=p_day;
$$;
create function pras_private.payment_overdraft_limit(p_account uuid,p_day date)
returns numeric language sql stable set search_path = '' as $$
  select least(pras_private.overdraft_limit(p_account,p_day),
    pras_private.overdraft_limit(p_account,(now() at time zone 'Asia/Riyadh')::date));
$$;
create function pras_private.guard_treasury_liquidity()
returns trigger language plpgsql set search_path = '' as $$
declare capacity numeric;
begin
  if tg_op='UPDATE' then
    if new.balance_sar>=old.balance_sar and new.reserved_sar<=old.reserved_sar and new.minimum_sar<=old.minimum_sar then return new; end if;
  end if;
  capacity:=case when new.account_type='bank' and new.status='active'
    then pras_private.overdraft_limit(new.id,(now() at time zone 'Asia/Riyadh')::date) else 0 end;
  if new.balance_sar<-capacity or new.reserved_sar>greatest(new.balance_sar+capacity-new.minimum_sar,0)
    or (tg_op='UPDATE' and new.balance_sar<old.balance_sar and new.balance_sar+capacity-new.minimum_sar<new.reserved_sar) then
    raise exception 'This operation exceeds the account liquidity, reservations or approved overdraft' using errcode='22023';
  end if;
  return new;
end;
$$;

create trigger pras_guard_treasury_liquidity before insert or update of balance_sar,reserved_sar,minimum_sar
  on pras_private.treasury_accounts for each row execute function pras_private.guard_treasury_liquidity();
alter table pras_private.treasury_accounts
  drop constraint treasury_accounts_balance_sar_check,
  drop constraint treasury_accounts_check,
  add constraint pras_treasury_cash_nonnegative check (account_type='bank' or balance_sar>=0),
  add constraint pras_treasury_reservations_nonnegative check (reserved_sar>=0);

create function public.budget_v2_pras_submit_overdraft(p_company uuid,p_id uuid,p_account uuid,p_limit numeric,
  p_start date,p_end date,p_reference text)
returns void language plpgsql security definer set search_path = '' as $$
declare evidence text:=btrim(p_reference);
begin
  perform pras_private.treasury_require_role(p_company,'treasury',true);
  if p_id is null or p_limit is null or not(p_limit>0 and p_limit<1000000000000) or p_limit<>round(p_limit,2)
    or p_start is null or p_end is null or not isfinite(p_start) or not isfinite(p_end) or p_end<p_start
    or p_end<(now() at time zone 'Asia/Riyadh')::date or coalesce(length(evidence),0) not between 1 and 150 then
    raise exception 'Enter a valid bank facility limit, term and agreement reference' using errcode='22023';
  end if;
  if not exists(select 1 from pras_private.treasury_accounts where id=p_account and company_id=p_company and account_type='bank' and status='active') then
    raise exception 'Select an active bank account in this company' using errcode='22023';
  end if;
  insert into pras_private.treasury_overdraft_facilities(id,account_id,limit_sar,effective_on,expires_on,facility_reference,submitted_by)
    values(p_id,p_account,p_limit,p_start,p_end,evidence,auth.uid()) on conflict do nothing;
  if not found and not exists(select 1 from pras_private.treasury_overdraft_facilities
    where id=p_id and submitted_by=auth.uid() and (account_id,limit_sar,effective_on,expires_on,facility_reference)=(p_account,p_limit,p_start,p_end,evidence)) then
    raise exception 'A facility for this bank account is already awaiting Finance' using errcode='23505';
  end if;
end;
$$;

create function public.budget_v2_pras_decide_overdraft(p_company uuid,p_id uuid,p_action text,p_note text)
returns void language plpgsql security definer set search_path = '' as $$
declare facility pras_private.treasury_overdraft_facilities; account pras_private.treasury_accounts;
  note text:=nullif(btrim(p_note),''); today date:=(now() at time zone 'Asia/Riyadh')::date;
begin
  perform pras_private.treasury_require_role(p_company,'finance',true);
  if p_action is null or p_action not in ('approve','return','terminate') or length(note)>500 or (p_action<>'approve' and note is null) then
    raise exception 'Choose a decision and enter a reason when returning or ending a facility' using errcode='22023';
  end if;
  select f.* into facility from pras_private.treasury_overdraft_facilities f join pras_private.treasury_accounts a on a.id=f.account_id
    where f.id=p_id and a.company_id=p_company for update of f;
  if not found or facility.submitted_by=auth.uid() then
    raise exception 'An independent Finance approver is required in this company' using errcode='42501';
  end if;
  select * into account from pras_private.treasury_accounts where id=facility.account_id for update;
  if p_action='terminate' then
    if facility.status='terminated' and facility.terminated_by=auth.uid() and facility.termination_note=note then return; end if;
    if facility.status<>'approved' or facility.expires_on<today then
      raise exception 'Select an approved facility that has not expired' using errcode='22023';
    end if;
    if facility.effective_on<=today and (account.balance_sar<0 or account.reserved_sar>greatest(account.balance_sar-account.minimum_sar,0)) then
      raise exception 'Repay the overdraft and cover existing reservations before ending this facility' using errcode='22023';
    end if;
    update pras_private.treasury_overdraft_facilities set status='terminated',terminated_at=clock_timestamp(),
      terminated_by=auth.uid(),termination_note=note where id=p_id;
    return;
  end if;
  if facility.status<>'pending_finance' then
    if facility.status=(case p_action when 'approve' then 'approved' else 'returned' end)
      and facility.decided_by=auth.uid() and facility.decision_note is not distinct from note then return; end if;
    raise exception 'The facility has already been reviewed' using errcode='22023';
  end if;
  if p_action='approve' then
    if account.status<>'active' or facility.expires_on<today then
      raise exception 'The bank account must be active and the facility must be unexpired' using errcode='22023';
    end if;
    if exists(select 1 from pras_private.treasury_overdraft_facilities f where f.account_id=account.id and f.status='approved'
      and f.effective_on<=facility.expires_on and f.expires_on>=greatest(facility.effective_on,today)) then
      raise exception 'An approved facility already covers part of this term' using errcode='22023';
    end if;
    perform pras_private.require_approval_amount(p_company,auth.uid(),facility.limit_sar);
  end if;
  update pras_private.treasury_overdraft_facilities set status=case when p_action='approve' then 'approved' else 'returned' end,
    decided_by=auth.uid(),decided_at=clock_timestamp(),decision_note=note where id=p_id;
end;
$$;

create function public.budget_v2_pras_overdraft_facilities(p_company uuid,p_page integer)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare assigned text; today date:=(now() at time zone 'Asia/Riyadh')::date;
begin
  select role_code into assigned from pras_private.beneficiary_review_roles where company_id=p_company and user_id=auth.uid()
    and role_code in ('treasury','finance');
  perform pras_private.treasury_require_role(p_company,assigned,false);
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid facility page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.actionable desc,q.submitted_at desc,q.id desc) from (
    select f.id,a.label,f.limit_sar::text,f.effective_on,f.expires_on,f.facility_reference,f.submitted_at,
      case when f.status='approved' and f.expires_on<today then 'expired'
        when f.status='approved' and f.effective_on>today then 'scheduled' else f.status end as status,
      coalesce(f.termination_note,f.decision_note) as note,
      assigned='finance' and f.submitted_by<>auth.uid() and f.status='pending_finance' as actionable,
      assigned='finance' and f.submitted_by<>auth.uid() and f.status='approved' and f.expires_on>=today as can_terminate
    from pras_private.treasury_overdraft_facilities f join pras_private.treasury_accounts a on a.id=f.account_id
    where a.company_id=p_company order by actionable desc,f.submitted_at desc,f.id desc limit 26 offset p_page*25
  )q),'[]'::jsonb);
end;
$$;

revoke all on function pras_private.overdraft_limit(uuid,date),pras_private.payment_overdraft_limit(uuid,date),
  pras_private.guard_treasury_liquidity(),public.budget_v2_pras_submit_overdraft(uuid,uuid,uuid,numeric,date,date,text),
  public.budget_v2_pras_decide_overdraft(uuid,uuid,text,text),public.budget_v2_pras_overdraft_facilities(uuid,integer)
  from public,anon,authenticated;
grant execute on function public.budget_v2_pras_submit_overdraft(uuid,uuid,uuid,numeric,date,date,text),
  public.budget_v2_pras_decide_overdraft(uuid,uuid,text,text),public.budget_v2_pras_overdraft_facilities(uuid,integer) to authenticated;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_treasury_accounts(p_company uuid, p_page integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() or not exists(
    select 1 from pras_private.beneficiary_review_roles where company_id=p_company and user_id=auth.uid()
      and role_code in ('treasury','finance')
  ) then raise exception 'Treasury or Finance access is required for this company' using errcode='42501'; end if;
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.created_at desc,q.id) from (
    select id,account_type,label,opening_sar::text as opening_sar,balance_sar::text as balance_sar,minimum_sar::text as minimum_sar,
      reserved_sar::text as reserved_sar,greatest(balance_sar+pras_private.overdraft_limit(id,(now() at time zone 'Asia/Riyadh')::date)-minimum_sar-reserved_sar,0)::text as available_sar,
      pras_private.overdraft_limit(id,(now() at time zone 'Asia/Riyadh')::date)::text as overdraft_limit_sar,greatest(-balance_sar,0)::text as overdraft_used_sar,
      evidence_reference,status,decision_note,created_at,created_by<>auth.uid() as independent
    from pras_private.treasury_accounts where company_id=p_company order by created_at desc,id limit 26 offset p_page*25
  )q),'[]'::jsonb);
end;
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_allocate_payment(p_company uuid, p_id uuid, p_version integer, p_movement text)
 RETURNS numeric
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
  if (item.status='pending_executive' or (item.status='approved' and not item.executive_approval_required)) and item.treasury_by=auth.uid() and draft.version=p_version+1 and item.movement_type=p_movement then
    return item.covered_liquidity_sar;
  end if;
  if item.status is distinct from 'pending_treasury' or draft.version is distinct from p_version then
    raise exception 'This request changed. Refresh the Treasury queue.' using errcode='P0001';
  end if;
  if auth.uid() in (draft.created_by,item.finance_by,item.funding_selected_by) or pras_private.payment_backup_submitter(p_id) then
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
  coverage:=least(item.reserved_sar,greatest(account.balance_sar+pras_private.overdraft_limit(account.id,(now() at time zone 'Asia/Riyadh')::date)-account.minimum_sar-account.reserved_sar,0));
  update pras_private.treasury_accounts set reserved_sar=reserved_sar+coverage where id=account.id;
  update pras_private.payment_request_submissions set status=case when item.executive_approval_required then 'pending_executive' else 'approved' end,movement_type=p_movement,
    covered_liquidity_sar=coverage,treasury_by=auth.uid() where draft_id=p_id;
  update pras_private.payment_drafts set version=version+1,updated_at=clock_timestamp() where id=p_id;
  insert into pras_private.payment_request_events(draft_id,event,actor_id,budget_id,amount_sar,note)
  values(p_id,'treasury_allocated',auth.uid(),item.budget_id,coverage,'Movement: '||p_movement);
  return coverage;
end;
$function$;

CREATE OR REPLACE FUNCTION pras_private.record_payment_amount(p_company uuid, p_id uuid, p_version integer, p_executed_on date, p_reference text, p_proof_name text, p_proof_mime text, p_proof_base64 text, p_rate numeric, p_fee numeric, p_check boolean)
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
    and reserved_sar>=item.covered_liquidity_sar and balance_sar+pras_private.payment_overdraft_limit(id,p_executed_on)-minimum_sar-reserved_sar+item.covered_liquidity_sar>=debit_sar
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
      greatest(a.balance_sar+pras_private.overdraft_limit(a.id,(now() at time zone 'Asia/Riyadh')::date)-a.minimum_sar-a.reserved_sar,0)::text as available_sar,
      a.status='active' and d.created_by<>auth.uid() and s.finance_by is distinct from auth.uid()
        and s.funding_selected_by is distinct from auth.uid() as actionable
    from pras_private.payment_request_submissions s join pras_private.payment_drafts d on d.id=s.draft_id
    join pras_private.treasury_accounts a on a.id=s.treasury_account_id
    where s.company_id=p_company and s.status='pending_treasury'
    order by s.submitted_at,d.id limit 26 offset 25*p_page
  )q),'[]'::jsonb);
end;
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_act_transfer(p_company uuid, p_id uuid, p_action text, p_note text, p_on date)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  assigned text:=pras_private.transfer_role(p_company,true);
  caller uuid:=auth.uid();
  entry pras_private.treasury_transfers;
  note text:=nullif(btrim(p_note),'');
  stage text;
  result text;
begin
  if p_action is null or p_action not in ('approve','return','execute') then
    raise exception 'Choose a valid action' using errcode='22023';
  end if;
  select * into entry from pras_private.treasury_transfers where id=p_id and company_id=p_company for update;
  if not found then raise exception 'This transfer is unavailable' using errcode='42501'; end if;
  stage := case assigned when 'finance' then 'pending_finance' when 'executive_first' then 'pending_executive_first'
    when 'executive_second' then 'pending_executive_second' when 'treasury' then 'approved' end;

  if entry.status<>stage then
    if p_action='execute' and entry.status='executed' and entry.execution_reference=note and entry.executed_on=p_on and assigned='treasury'
      and exists(select 1 from pras_private.treasury_transfer_events where transfer_id=p_id and treasury_transfer_events.stage='approved' and actor=caller) then return; end if;
    raise exception 'Refresh the transfer queue to see its current stage' using errcode='22023';
  end if;
  if caller in (entry.finance_by,entry.first_by,entry.second_by) or (assigned<>'treasury' and caller=entry.created_by) then
    raise exception 'An independent operator is required at this stage' using errcode='42501';
  end if;
  if p_action='execute' and assigned='treasury' then
    if p_on is null or p_on not between (entry.approved_at at time zone 'Asia/Riyadh')::date and (now() at time zone 'Asia/Riyadh')::date
      or coalesce(length(note),0) not between 1 and 120 then
      raise exception 'Enter a valid execution date and payment reference' using errcode='22023';
    end if;
    perform 1 from pras_private.treasury_accounts
      where (id=entry.source_id or id=entry.destination_id) and company_id=p_company order by id for update;
    update pras_private.treasury_accounts set balance_sar=balance_sar-entry.amount_sar where id=entry.source_id
      and status='active' and balance_sar+pras_private.payment_overdraft_limit(id,p_on)-minimum_sar-reserved_sar>=entry.amount_sar;
    if not found then raise exception 'The source account has insufficient available liquidity or is inactive' using errcode='22023'; end if;
    if entry.destination_company_id is null then
      update pras_private.treasury_accounts set balance_sar=balance_sar+entry.amount_sar where id=entry.destination_id and status='active';
      if not found then raise exception 'The destination account is inactive' using errcode='22023'; end if;
    end if;
    update pras_private.treasury_transfers set status='executed',executed_on=p_on,execution_reference=note where id=p_id;
  elsif p_action='return' then
    if coalesce(length(note),0) not between 1 and 500 then raise exception 'Provide a return reason' using errcode='22023'; end if;
    update pras_private.treasury_transfers set status='returned',return_reason=note where id=p_id;
  elsif p_action='approve' and assigned<>'treasury' then
    result:=case assigned when 'finance' then 'pending_executive_first'
      when 'executive_first' then 'pending_executive_second' when 'executive_second' then 'approved' end;
    update pras_private.treasury_transfers set status=result,
      finance_by=case when assigned='finance' then caller else finance_by end,
      first_by=case when assigned='executive_first' then caller else first_by end,
      second_by=case when assigned='executive_second' then caller else second_by end,
      approved_at=case when result='approved' then clock_timestamp() else approved_at end
    where id=p_id;
  else
    raise exception 'This action is unavailable for the assigned role' using errcode='42501';
  end if;
  insert into pras_private.treasury_transfer_events(transfer_id,stage,action,actor) values(p_id,stage,p_action,caller);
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
      greatest(coalesce(s.fx_total_sar,d.amount)-greatest(a.balance_sar+pras_private.overdraft_limit(a.id,(now() at time zone 'Asia/Riyadh')::date)-a.minimum_sar-a.reserved_sar+s.covered_liquidity_sar,0),0)::text as shortfall_sar,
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

CREATE OR REPLACE FUNCTION public.budget_v2_pras_treasury_statement(p_company uuid, p_account uuid, p_from date, p_to date, p_page integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  reviewer text;
  account pras_private.treasury_accounts;
begin
  select role_code into reviewer from pras_private.beneficiary_review_roles
    where company_id=p_company and user_id=auth.uid() and role_code in ('finance','treasury');
  perform pras_private.treasury_require_role(p_company,reviewer,false);
  if p_page is null or p_page not between 0 and 100000 or p_from>p_to
    or p_from not between date '1900-01-01' and date '9999-12-31'
    or p_to not between date '1900-01-01' and date '9999-12-31' then
    raise exception 'Invalid Treasury statement filters' using errcode='22023';
  end if;
  select * into account from pras_private.treasury_accounts
    where id=p_account and company_id=p_company and status='active';
  if not found then raise exception 'The Treasury account is unavailable for this company' using errcode='42501'; end if;
  return (
    with posted as (
      select r.id,r.received_on as movement_on,r.decided_at as posted_at,case when r.intercompany_transfer_id is null then 'receipt' else 'transfer_in' end as kind,
        r.receipt_reference as reference,r.amount_sar as amount
      from pras_private.treasury_receipts r where r.account_id=account.id and r.status='approved'
      union all
      select p.draft_id,p.executed_on,p.recorded_at,'payment',p.payment_reference,-p.amount_sar
      from pras_private.payment_executions p where p.account_id=account.id
      union all
      select t.id,t.executed_on,e.recorded_at,case when t.destination_id=account.id then 'transfer_in' else 'transfer_out' end,
        t.execution_reference,case when t.destination_id=account.id then t.amount_sar else -t.amount_sar end
      from pras_private.treasury_transfers t join pras_private.treasury_transfer_events e on e.transfer_id=t.id and e.stage='approved' and e.action='execute'
      where t.status='executed' and (t.source_id=account.id or t.destination_id=account.id)
    ),
    opening as (
      select account.opening_sar+coalesce(sum(amount),0) as amount
      from posted where movement_on<p_from
    ),
    period as (
      select id,movement_on,posted_at,kind,reference,amount,
        (select amount from opening)+sum(amount) over (
          order by movement_on,posted_at,kind,id rows unbounded preceding
        ) as balance
      from posted where (p_from is null or movement_on>=p_from) and (p_to is null or movement_on<=p_to)
    ),
    period_totals as (
      select coalesce(sum(amount) filter (where kind='receipt'),0) as receipts,
        coalesce(sum(-amount) filter (where kind='payment'),0) as payments,
        coalesce(sum(amount) filter (where kind='transfer_in'),0) as transfers_in,
        coalesce(sum(-amount) filter (where kind='transfer_out'),0) as transfers_out from period
    ),
    page as (
      select * from period order by movement_on,posted_at,kind,id limit 26 offset p_page*25
    )
    select jsonb_build_object(
      'account_label',account.label,
      'opening_sar',opening.amount::text,
      'receipts_sar',period_totals.receipts::text,
      'payments_sar',period_totals.payments::text,
      'transfers_in_sar',period_totals.transfers_in::text,
      'transfers_out_sar',period_totals.transfers_out::text,
      'closing_sar',(opening.amount+period_totals.receipts-period_totals.payments+period_totals.transfers_in-period_totals.transfers_out)::text,
      'current_balance_sar',account.balance_sar::text,
      'reserved_sar',account.reserved_sar::text,
      'minimum_sar',account.minimum_sar::text,
      'available_sar',greatest(account.balance_sar+pras_private.overdraft_limit(account.id,(now() at time zone 'Asia/Riyadh')::date)-account.minimum_sar-account.reserved_sar,0)::text,
      'overdraft_limit_sar',pras_private.overdraft_limit(account.id,(now() at time zone 'Asia/Riyadh')::date)::text,'overdraft_used_sar',greatest(-account.balance_sar,0)::text,
      'items',coalesce((select jsonb_agg(jsonb_build_object(
        'movement_on',p.movement_on,'kind',p.kind,'reference',p.reference,
        'amount_sar',abs(p.amount)::text,'balance_sar',p.balance::text
      ) order by p.movement_on,p.posted_at,p.kind,p.id) from page p),'[]'::jsonb)
    ) from opening cross join period_totals
  );
end;
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_reviewer_work(p_company uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare assigned text; actor uuid:=auth.uid();
begin
  select role_code into assigned from pras_private.beneficiary_review_roles where company_id=p_company and user_id=actor;
  perform pras_private.treasury_require_role(p_company,assigned,false);
  return jsonb_build_object(
    'payments',(select count(*) from pras_private.payment_request_submissions s join pras_private.payment_drafts d on d.id=s.draft_id
      where s.company_id=p_company and d.created_by<>actor and (
        (assigned='finance' and (s.status='pending_finance' or (s.status='pending_treasury' and s.treasury_account_id is null)))
        or (assigned='treasury' and s.status='pending_treasury' and s.treasury_account_id is not null and s.finance_by is distinct from actor)
        or (assigned='executive_first' and s.status='pending_executive' and s.finance_by is distinct from actor and s.treasury_by is distinct from actor)
        or (assigned='executive_second' and s.status='pending_executive_second' and s.finance_by is distinct from actor
          and s.treasury_by is distinct from actor and s.executive_first_by is distinct from actor)
      )),
    'execution',(select count(*) from pras_private.payment_request_submissions s join pras_private.payment_drafts d on d.id=s.draft_id
      where assigned='treasury' and s.company_id=p_company and s.status='approved'
        and pras_private.payment_execution_actor(actor,d.created_by,s)),
    'transfers',(select count(*) from pras_private.treasury_transfers t where t.company_id=p_company
      and t.status=case assigned when 'finance' then 'pending_finance' when 'executive_first' then 'pending_executive_first'
        when 'executive_second' then 'pending_executive_second' when 'treasury' then 'approved' end
      and (assigned='treasury' or t.created_by<>actor)
      and t.finance_by is distinct from actor and t.first_by is distinct from actor and t.second_by is distinct from actor),
    'fx_rates',(select count(*) from pras_private.fx_rate_quotes f where assigned='finance' and f.company_id=p_company
      and f.status='pending_finance' and f.submitted_by<>actor),
    'incoming_transfers',(select count(*) from pras_private.treasury_transfers t where assigned='treasury'
      and t.destination_company_id=p_company and t.status='executed' and not exists(select 1 from pras_private.treasury_receipts r
        where r.intercompany_transfer_id=t.id and r.status<>'returned')),
    'cash_receipts',(select count(*) from pras_private.treasury_receipts r join pras_private.treasury_accounts a on a.id=r.account_id
      where assigned='finance' and a.company_id=p_company and r.status='pending_finance' and r.submitted_by<>actor),
    'overdrafts',(select count(*) from pras_private.treasury_overdraft_facilities f join pras_private.treasury_accounts a on a.id=f.account_id
      where assigned='finance' and a.company_id=p_company and f.status='pending_finance' and f.submitted_by<>actor),
    'opening_balances',(select count(*) from pras_private.treasury_accounts a
      where assigned='finance' and a.company_id=p_company and a.status='pending_finance' and a.created_by<>actor),
    'beneficiaries',(select count(*) from pras_private.beneficiaries b where b.company_id=p_company and b.created_by<>actor
      and ((assigned='treasury' and b.status='pending_treasury') or
        (assigned='finance' and b.status='pending_finance' and b.treasury_verified_by is distinct from actor))),
    'bank_accounts',(select count(*) from pras_private.beneficiary_bank_accounts a join pras_private.beneficiaries b on b.id=a.beneficiary_id
      where b.company_id=p_company and a.status=pras_private.bank_stage(assigned) and a.created_by<>actor
        and a.treasury_by is distinct from actor and a.finance_by is distinct from actor)
  );
end;
$function$;