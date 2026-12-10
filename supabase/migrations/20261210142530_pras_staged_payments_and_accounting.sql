alter table pras_private.payment_request_submissions
  add column scheduled_payment_on date,
  add column treasury_handoff_reference text,
  add column treasury_handoff_by uuid,
  add column treasury_handoff_at timestamptz,
  add column bank_confirmed_by uuid,
  add column bank_confirmed_at timestamptz;

alter table pras_private.beneficiary_review_roles
  drop constraint beneficiary_review_roles_role_code_check,
  add constraint beneficiary_review_roles_role_code_check
    check (role_code in ('treasury','finance','executive','executive_first','executive_second','accounting'));
alter table pras_private.beneficiary_role_requests
  drop constraint beneficiary_role_requests_requested_role_check,
  add constraint beneficiary_role_requests_requested_role_check
    check (requested_role in ('treasury','finance','executive','executive_first','executive_second','accounting','remove'));

CREATE OR REPLACE FUNCTION public.budget_v2_pras_set_beneficiary_role(p_company_id uuid, p_email text, p_role text)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  actor uuid:=auth.uid();
  actor_name text;
  target uuid;
  target_name text;
  existing_role text;
  desired_role text;
  decision_time timestamptz:=clock_timestamp();
begin
  perform pras_private.require_admin();
  if not pras_private.recent_review_totp() then
    raise exception 'Verify your authenticator before changing a review role' using errcode='42501';
  end if;
  if p_role is null or p_role not in ('treasury','finance','executive','executive_first','executive_second','accounting','remove') then
    raise exception 'Select a valid role' using errcode='22023';
  end if;
  if not exists(select 1 from pras_private.companies where id=p_company_id) then
    raise exception 'Select an available company' using errcode='22023';
  end if;

  select m.user_id,m.display_name into target,target_name
  from budget_v2.members m join auth.users u on u.id=m.user_id
  where lower(u.email)=lower(btrim(p_email)) and m.removed_at is null
    and (p_role='remove' or (m.active and (m.system_admin or exists(
      select 1 from budget_v2.pras_portal_access p where p.user_id=m.user_id
    ))))
  for no key update of m;
  if target is null then
    raise exception 'Use the email of an eligible PRAS account' using errcode='22023';
  end if;

  select role_code into existing_role from pras_private.beneficiary_review_roles
    where company_id=p_company_id and user_id=target;
  desired_role:=nullif(p_role,'remove');

  update pras_private.beneficiary_role_requests
  set outcome='declined',decided_by=actor,decided_at=decision_time
  where company_id=p_company_id and target_id=target and outcome='pending';

  if existing_role is not distinct from desired_role then return false; end if;

  if desired_role is null then
    delete from pras_private.beneficiary_review_roles where company_id=p_company_id and user_id=target;
  else
    insert into pras_private.beneficiary_review_roles(company_id,user_id,role_code)
    values(p_company_id,target,desired_role)
    on conflict(company_id,user_id) do update set role_code=excluded.role_code;
  end if;

  select display_name into actor_name from budget_v2.members where user_id=actor;
  insert into pras_private.beneficiary_role_requests
    (company_id,target_id,target_name,requested_role,requested_by,requested_by_name,requested_at,outcome,decided_by,decided_at)
  values(p_company_id,target,target_name,p_role,actor,actor_name,decision_time,'approved',actor,decision_time);
  return true;
end;
$function$
;

create function public.budget_v2_pras_schedule_funded_payment(
  p_id uuid, p_version integer, p_account uuid, p_note text, p_payment_on date
) returns void language plpgsql security definer set search_path='' as $$
begin
  if p_payment_on is null or not isfinite(p_payment_on)
    or p_payment_on not between (now() at time zone 'Asia/Riyadh')::date and date '9999-12-31' then
    raise exception 'Choose a scheduled payment date on or after today' using errcode='22023';
  end if;
  perform public.budget_v2_pras_approve_funded_payment(p_id,p_version,p_account,p_note);
  update pras_private.payment_request_submissions set scheduled_payment_on=p_payment_on where draft_id=p_id;
  insert into pras_private.payment_request_events(draft_id,event,actor_id,budget_id,amount_sar,note)
    select draft_id,'payment_scheduled',auth.uid(),budget_id,reserved_sar,to_char(p_payment_on,'YYYY-MM-DD')
    from pras_private.payment_request_submissions where draft_id=p_id;
end;
$$;

create function public.budget_v2_pras_confirm_payment_handoff(
  p_company uuid, p_id uuid, p_version integer, p_step text, p_reference text
) returns void language plpgsql security definer set search_path='' as $$
declare
  draft pras_private.payment_drafts%rowtype;
  item pras_private.payment_request_submissions%rowtype;
  today date:=(now() at time zone 'Asia/Riyadh')::date;
  reference_text text:=btrim(coalesce(p_reference,''));
  entry_event text;
begin
  if p_step is null or p_step not in ('treasury','bank') then
    raise exception 'Invalid payment stage' using errcode='22023';
  end if;
  perform pras_private.treasury_require_role(p_company,case p_step when 'treasury' then 'treasury' else 'finance' end,true);
  select d.* into draft from pras_private.payment_drafts d join pras_private.payment_request_submissions s
    on s.draft_id=d.id and s.company_id=p_company where d.id=p_id for update of d;
  if not found then raise exception 'This request is unavailable in the company' using errcode='42501'; end if;
  select * into item from pras_private.payment_request_submissions where draft_id=p_id;
  if item.status is distinct from 'approved' or draft.version is distinct from p_version then
    raise exception 'This request changed. Refresh the queue.' using errcode='P0001';
  end if;
  if draft.created_by=auth.uid() or pras_private.payment_backup_submitter(p_id) then
    raise exception 'An independent assigned operator is required' using errcode='42501';
  end if;
  perform pras_private.verify_payment_submission(draft,p_company);
  if p_step='treasury' then
    if not pras_private.payment_execution_actor(auth.uid(),draft.created_by,item) then
      raise exception 'An independent Treasury operator is required' using errcode='42501';
    end if;
    if item.treasury_handoff_at is not null then raise exception 'Treasury already confirmed this payment'; end if;
    if draft.payment_method='cash' and item.scheduled_payment_on>today then
      raise exception 'Cash payment cannot be confirmed before its scheduled date' using errcode='22023';
    end if;
    if length(reference_text) not between 1 and 120 or reference_text ~ '[[:cntrl:]]' then
      raise exception 'Enter the bank submission or cash receipt reference' using errcode='22023';
    end if;
    perform 1 from pras_private.treasury_accounts a where a.id=item.treasury_account_id and a.company_id=p_company
      and a.status='active' and a.balance_sar+pras_private.overdraft_limit(a.id,today)-a.minimum_sar-a.reserved_sar
      +item.covered_liquidity_sar>=coalesce(item.fx_total_sar,draft.amount) for share;
    if not found then raise exception 'Full liquidity from the approved funding account is required' using errcode='22023'; end if;
    update pras_private.payment_request_submissions set treasury_handoff_reference=reference_text,
      treasury_handoff_by=auth.uid(),treasury_handoff_at=clock_timestamp() where draft_id=p_id;
    entry_event:=case when draft.payment_method='cash' then 'cash_payment_confirmed' else 'bank_submission_confirmed' end;
  else
    if draft.payment_method is distinct from 'bank_transfer' or item.treasury_handoff_at is null
      or item.bank_confirmed_at is not null or item.treasury_handoff_by=auth.uid() then
      raise exception 'Bank authorization must follow an independent Treasury submission' using errcode='22023';
    end if;
    update pras_private.payment_request_submissions set bank_confirmed_by=auth.uid(),bank_confirmed_at=clock_timestamp()
      where draft_id=p_id;
    entry_event:='bank_authorization_confirmed';
    reference_text:=item.treasury_handoff_reference;
  end if;
  update pras_private.payment_drafts set version=version+1,updated_at=clock_timestamp() where id=p_id;
  insert into pras_private.payment_request_events(draft_id,event,actor_id,budget_id,amount_sar,note)
    values(p_id,entry_event,auth.uid(),item.budget_id,item.reserved_sar,reference_text);
end;
$$;

create function public.budget_v2_pras_bank_authorization_queue(p_company uuid,p_page integer)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  perform pras_private.treasury_require_role(p_company,'finance',false);
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.submitted_at,q.id) from (
    select d.id,d.version,s.reference,d.purpose,b.name as beneficiary,a.label as funding_account,
      s.treasury_handoff_reference,s.scheduled_payment_on,s.submitted_at,coalesce(s.fx_total_sar,d.amount) as amount_sar
    from pras_private.payment_request_submissions s join pras_private.payment_drafts d on d.id=s.draft_id
    join pras_private.beneficiaries b on b.id=d.beneficiary_id
    join pras_private.treasury_accounts a on a.id=s.treasury_account_id
    where s.company_id=p_company and s.status='approved' and d.payment_method='bank_transfer'
      and s.treasury_handoff_at is not null and s.bank_confirmed_at is null
    order by s.submitted_at,d.id limit 26 offset 25*p_page
  )q),'[]'::jsonb);
end;
$$;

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
  if not p_check and (item.treasury_handoff_at is null or (draft.payment_method='bank_transfer' and item.bank_confirmed_at is null)) then
    raise exception 'Complete Treasury handoff and any bank authorization before recording payment' using errcode='22023';
  end if;
  if item.scheduled_payment_on is not null and p_executed_on<item.scheduled_payment_on then
    raise exception 'Execution cannot precede the scheduled payment date' using errcode='22023';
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
$function$
;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_return_approved_payment(p_company uuid, p_id uuid, p_version integer, p_reason text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  draft pras_private.payment_drafts%rowtype;
  item pras_private.payment_request_submissions%rowtype;
  reason text:=btrim(coalesce(p_reason,''));
begin
  perform pras_private.treasury_require_role(p_company,'treasury',true);
  if length(reason) not between 1 and 1000 then raise exception 'Explain why Finance needs to reapprove the request' using errcode='22023'; end if;
  select d.* into draft from pras_private.payment_drafts d join pras_private.payment_request_submissions s
    on s.draft_id=d.id and s.company_id=p_company where d.id=p_id for update of d;
  if not found then raise exception 'This request is unavailable in the company' using errcode='42501'; end if;
  select * into item from pras_private.payment_request_submissions where draft_id=p_id;
  if not pras_private.payment_execution_actor(auth.uid(),draft.created_by,item) or pras_private.payment_backup_submitter(p_id) then
    raise exception 'An independent Treasury operator is required' using errcode='42501';
  end if;
  if item.status is distinct from 'approved' or draft.version is distinct from p_version then
    raise exception 'This request is no longer awaiting execution. Refresh the queue.' using errcode='P0001';
  end if;
  update pras_private.treasury_accounts set reserved_sar=reserved_sar-item.covered_liquidity_sar
  where id=item.treasury_account_id and company_id=p_company and reserved_sar>=item.covered_liquidity_sar;
  if not found then raise exception 'The existing Treasury reservation is inconsistent' using errcode='P0001'; end if;
  update pras_private.payment_request_submissions set status='pending_finance',treasury_account_id=null,
    funding_selected_by=null,treasury_by=null,movement_type=null,covered_liquidity_sar=null,
    executive_first_by=null,executive_second_by=null,scheduled_payment_on=null,
    treasury_handoff_reference=null,treasury_handoff_by=null,treasury_handoff_at=null,bank_confirmed_by=null,bank_confirmed_at=null,review_note=reason where draft_id=p_id;
  update pras_private.payment_drafts set version=version+1,updated_at=clock_timestamp() where id=p_id;
  insert into pras_private.payment_request_events(draft_id,event,actor_id,budget_id,amount_sar,note)
  values(p_id,'payment_returned_for_reapproval',auth.uid(),item.budget_id,item.reserved_sar,reason);
end;
$function$
;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_payment_execution_stage_queue(p_company uuid, p_page integer, p_stage text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform pras_private.treasury_require_role(p_company,'treasury',false);
  if p_stage is null or p_stage not in ('treasury','proof') or p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.paid,q.submitted_at,q.id) from (
    select d.id,d.version,(select b.name from pras_private.beneficiaries b where b.id=d.third_party_original_id) as third_party_original,
      d.third_party_reason,(select filename from pras_private.payment_documents where id=d.third_party_document_id) as third_party_authorization,d.purpose,coalesce(e.amount_sar,s.fx_total_sar,d.amount)::text as amount_sar,d.currency,d.amount::text as original_amount,s.fx_estimated_fee::text,s.fx_rate_tol::text,s.fx_fee_tol::text,q.sar_per_unit::text as approved_rate,e.actual_fx_rate::text,e.actual_fx_fee::text,s.reference,s.submitted_at,s.scheduled_payment_on,s.treasury_handoff_reference,s.treasury_handoff_at,s.bank_confirmed_at,d.payment_method,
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
    and ((p_stage='treasury' and s.status='approved' and s.treasury_handoff_at is null)
      or (p_stage='proof' and (s.status='paid' or (s.treasury_handoff_at is not null
        and (d.payment_method='cash' or s.bank_confirmed_at is not null)))))
    order by s.status='paid',s.submitted_at,d.id limit 26 offset 25*p_page
  )q),'[]'::jsonb);
end;
$function$
;

CREATE OR REPLACE FUNCTION pras_private.require_payment_report_access(p_company uuid)
 RETURNS void
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then
    raise exception 'A verified PRAS session is required' using errcode='42501';
  end if;
  if not exists (
    select 1 from pras_private.beneficiary_review_roles
    where company_id=p_company and user_id=auth.uid() and role_code in ('finance','treasury','accounting')
  ) then
    raise exception 'Payment reports require an assigned Finance, Treasury or Accounting role for this company' using errcode='42501';
  end if;
end;
$function$
;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_payment_report_by(p_company uuid, p_view text, p_from date, p_to date, p_page integer, p_dimension text, p_term text)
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
    or p_dimension is null or p_dimension not in ('all','account','beneficiary','department','center')
    or length(coalesce(p_term,''))>150 or p_page is null or p_page not between 0 and 100000 or p_from>p_to
    or p_from not between date '1900-01-01' and date '9999-12-31'
    or p_to not between date '1900-01-01' and date '9999-12-31' then
    raise exception 'Invalid payment report filters' using errcode='22023';
  end if;

  from_at := p_from::timestamp at time zone 'Asia/Riyadh';
  until_at := (p_to+1)::timestamp at time zone 'Asia/Riyadh';
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.report_date desc,q.id desc) from (
    select s.draft_id as id,s.reference,s.status,d.due_date,coalesce(e.amount_sar,s.fx_total_sar,d.amount)::text as amount_sar,
      c.code as cost_center,c.department_name as department,b.name as beneficiary,a.label as funding_account,e.payment_reference,
      case when p_view='paid' then e.executed_on else (s.submitted_at at time zone 'Asia/Riyadh')::date end as report_date
    from pras_private.payment_request_submissions s
    join pras_private.payment_drafts d on d.id=s.draft_id
    join pras_private.cost_centers c on c.id=d.cost_center_id
    left join pras_private.beneficiaries b on b.id=d.beneficiary_id
    left join pras_private.payment_executions e on e.draft_id=s.draft_id
    left join pras_private.treasury_accounts a on a.id=s.treasury_account_id
    where s.company_id=p_company
      and (p_dimension='all' or coalesce(btrim(p_term),'')='' or strpos(lower(coalesce(case p_dimension
        when 'account' then a.label when 'beneficiary' then b.name when 'department' then c.department_name
        when 'center' then c.code||' '||c.name end,'')),lower(btrim(p_term)))>0)
      and (
      (p_view='paid' and s.status='paid' and e.executed_on is not null
        and (p_from is null or e.executed_on>=p_from) and (p_to is null or e.executed_on<=p_to))
      or (p_view='outstanding' and s.status in ('pending_finance','pending_treasury',
        'pending_executive','pending_executive_second','approved','returned')
        and (p_from is null or s.submitted_at>=from_at) and (p_to is null or s.submitted_at<until_at))
    )
    order by report_date desc,s.draft_id desc limit 26 offset 25*p_page
  )q),'[]'::jsonb);
end;
$function$
;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_payment_proof(p_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  result jsonb;
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then
    raise exception 'A verified PRAS session is required' using errcode='42501';
  end if;
  select jsonb_build_object('name',e.proof_name,'mime',e.proof_mime,'content',encode(e.proof_bytes,'base64')) into result
  from pras_private.payment_executions e join pras_private.payment_request_submissions s on s.draft_id=e.draft_id
  join pras_private.payment_drafts d on d.id=e.draft_id
  where e.draft_id=p_id and ((d.created_by=auth.uid() and (pras_private.admin_state()='ready' or pras_private.requester_center(d.cost_center_id))) or exists (
    select 1 from pras_private.beneficiary_review_roles r where r.company_id=s.company_id and r.user_id=auth.uid()
      and r.role_code in ('finance','treasury','accounting')
  ));
  if not found then raise exception 'Payment proof is unavailable for this user' using errcode='42501'; end if;
  return result;
end;
$function$
;
CREATE OR REPLACE FUNCTION public.budget_v2_pras_treasury_accounts(p_company uuid, p_page integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() or not exists(
    select 1 from pras_private.beneficiary_review_roles where company_id=p_company and user_id=auth.uid()
      and role_code in ('finance','treasury','accounting')
  ) then raise exception 'Treasury, Finance or Accounting access is required for this company' using errcode='42501'; end if;
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.created_at desc,q.id) from (
    select id,account_type,label,opening_sar::text as opening_sar,balance_sar::text as balance_sar,minimum_sar::text as minimum_sar,
      reserved_sar::text as reserved_sar,greatest(balance_sar+pras_private.overdraft_limit(id,(now() at time zone 'Asia/Riyadh')::date)-minimum_sar-reserved_sar,0)::text as available_sar,
      pras_private.overdraft_limit(id,(now() at time zone 'Asia/Riyadh')::date)::text as overdraft_limit_sar,greatest(-balance_sar,0)::text as overdraft_used_sar,
      evidence_reference,status,decision_note,created_at,created_by<>auth.uid() as independent
    from pras_private.treasury_accounts where company_id=p_company order by created_at desc,id limit 26 offset p_page*25
  )q),'[]'::jsonb);
end;
$function$
;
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
    where company_id=p_company and user_id=auth.uid() and role_code in ('finance','treasury','accounting');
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
$function$
;

CREATE OR REPLACE FUNCTION pras_private.payment_notification_title(p_event text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  select case p_event
    when 'funding_selected' then 'Finance approved and selected funding'
    when 'approved' then 'Finance approved the request'
    when 'returned' then 'Finance returned the request for correction'
    when 'treasury_allocated' then 'Treasury allocated the payment'
    when 'treasury_returned' then 'Treasury returned the request for correction'
    when 'executive_first_approved' then 'Executive approver 1 approved the request'
    when 'executive_second_approved' then 'Executive approver 2 approved the request'
    when 'executive_first_returned' then 'Executive approver 1 returned the request'
    when 'executive_second_returned' then 'Executive approver 2 returned the request'
    when 'payment_returned_for_reapproval' then 'Payment returned to Finance for reapproval'
    when 'payment_recorded' then 'Payment recorded. Proof is available'
  end;
$function$
;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_payment_notifications(p_before bigint, p_count_only boolean)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  caller uuid := auth.uid();
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then
    raise exception 'A verified PRAS session is required' using errcode='42501';
  end if;
  return (
    with notifications as not materialized (
      select e.id,e.recorded_at,s.reference,pras_private.payment_notification_title(e.event) as title,
        r.event_id is null as unread
      from pras_private.payment_drafts d
      join pras_private.payment_request_events e on e.draft_id=d.id
      join pras_private.payment_request_submissions s on s.draft_id=d.id
      left join pras_private.payment_notification_reads r on r.user_id=caller and r.event_id=e.id
      where ((d.created_by=caller and (pras_private.admin_state()='ready' or pras_private.requester_center(d.cost_center_id)))
        or (e.event='payment_recorded' and exists (select 1 from pras_private.beneficiary_review_roles ar
          where ar.company_id=s.company_id and ar.user_id=caller and ar.role_code='accounting'))) and e.actor_id<>caller
        and pras_private.payment_notification_title(e.event) is not null
    )
    select jsonb_build_object(
      'unread',(select count(*) from (select 1 from notifications where unread limit 100) counted),
      'items',coalesce((
        select jsonb_agg(jsonb_build_object('id',q.id::text,'reference',q.reference,
          'title',q.title,'recorded_at',q.recorded_at,'unread',q.unread) order by q.id desc)
        from (
          select * from notifications where p_count_only is false and (p_before is null or id<p_before)
          order by id desc limit 21
        )q
      ),'[]'::jsonb)
    )
  );
end;
$function$
;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_read_payment_notification(p_event bigint)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  caller uuid := auth.uid();
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then
    raise exception 'A verified PRAS session is required' using errcode='42501';
  end if;
  if not exists (
    select 1 from pras_private.payment_request_events e
    join pras_private.payment_drafts d on d.id=e.draft_id
    join pras_private.payment_request_submissions s on s.draft_id=d.id
    where e.id=p_event and ((d.created_by=caller and (pras_private.admin_state()='ready' or pras_private.requester_center(d.cost_center_id)))
      or (e.event='payment_recorded' and exists (select 1 from pras_private.beneficiary_review_roles ar
        where ar.company_id=s.company_id and ar.user_id=caller and ar.role_code='accounting'))) and e.actor_id<>caller
      and pras_private.payment_notification_title(e.event) is not null
  ) then
    raise exception 'Payment notification is unavailable for this user' using errcode='42501';
  end if;
  insert into pras_private.payment_notification_reads(user_id,event_id)
    values(caller,p_event) on conflict do nothing;
end;
$function$
;

revoke all on function public.budget_v2_pras_schedule_funded_payment(uuid,integer,uuid,text,date),
  public.budget_v2_pras_confirm_payment_handoff(uuid,uuid,integer,text,text),
  public.budget_v2_pras_bank_authorization_queue(uuid,integer),
  public.budget_v2_pras_payment_execution_stage_queue(uuid,integer,text),
  public.budget_v2_pras_payment_report_by(uuid,text,date,date,integer,text,text) from public,anon;
grant execute on function public.budget_v2_pras_schedule_funded_payment(uuid,integer,uuid,text,date),
  public.budget_v2_pras_confirm_payment_handoff(uuid,uuid,integer,text,text),
  public.budget_v2_pras_bank_authorization_queue(uuid,integer),
  public.budget_v2_pras_payment_execution_stage_queue(uuid,integer,text),
  public.budget_v2_pras_payment_report_by(uuid,text,date,date,integer,text,text) to authenticated;

CREATE OR REPLACE FUNCTION pras_private.payment_document_access(p_draft uuid)
 RETURNS text
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  select case
    when not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then null
    when d.created_by=auth.uid() and (pras_private.admin_state()='ready' or pras_private.requester_center(d.cost_center_id))
      then case when s.status is null or s.status in ('returned','withdrawn') then 'edit' else 'view' end
    when s.status is not null and exists (
      select 1 from pras_private.beneficiary_review_roles r where r.company_id=s.company_id and r.user_id=auth.uid() and (
        r.role_code='finance'
        or (r.role_code='accounting' and s.status='paid')
        or (r.role_code='treasury' and s.status in ('pending_treasury','pending_executive','pending_executive_second','approved','paid'))
        or (s.executive_approval_required and r.role_code='executive_first'
          and s.status in ('pending_executive','pending_executive_second','approved','paid'))
        or (s.executive_approval_required and r.role_code='executive_second'
          and s.status in ('pending_executive_second','approved','paid'))
      )
    ) then 'view'
    when d.created_by<>auth.uid() and not pras_private.payment_backup_submitter(d.id)
      and s.company_id=(select cc.company_id from pras_private.cost_centers cc where cc.id=d.cost_center_id)
      and pras_private.payment_backup_company(s.company_id) and case s.status
        when 'pending_finance' then true
        when 'pending_treasury' then s.treasury_account_id is null
          or not coalesce(auth.uid() in (s.finance_by,s.funding_selected_by),false)
        when 'approved' then pras_private.payment_execution_actor(auth.uid(),d.created_by,s)
        when 'pending_executive' then pras_private.payment_executive_independent(auth.uid(),d.created_by,s)
        when 'pending_executive_second' then pras_private.payment_executive_independent(auth.uid(),d.created_by,s)
        else false end then 'view'
  end
  from pras_private.payment_drafts d left join pras_private.payment_request_submissions s on s.draft_id=d.id where d.id=p_draft;
$function$
;
