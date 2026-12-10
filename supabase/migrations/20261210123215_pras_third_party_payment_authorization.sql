alter table pras_private.payment_drafts
  add column third_party_original_id uuid references pras_private.beneficiaries(id),
  add column third_party_reason text,
  add column third_party_document_id uuid references pras_private.payment_documents(id),
  add check ((third_party_original_id is null and third_party_reason is null and third_party_document_id is null)
    or (third_party_original_id is not null and third_party_reason is not null
      and length(btrim(third_party_reason)) between 1 and 500 and third_party_original_id<>beneficiary_id));

create function public.budget_v2_pras_third_party_originals(p_company uuid,p_query text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare term text:=lower(btrim(coalesce(p_query,'')));
begin
  perform pras_private.require_requester();
  if p_company is null or not pras_private.requester_scope(p_company,null) then
    raise exception 'Requester access is required for this company' using errcode='42501';
  end if;
  if length(term)>150 then raise exception 'Enter a shorter beneficiary search' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.name,q.id) from (
    select b.id,b.name,'BEN-'||b.beneficiary_no as reference
    from pras_private.beneficiaries b where b.company_id=p_company and b.status='approved' and not b.payment_hold
      and (b.document_expiry is null or b.document_expiry >= (now() at time zone 'Asia/Riyadh')::date)
      and (term='' or strpos(lower(b.name),term)>0 or term in (b.beneficiary_no::text,'ben-'||b.beneficiary_no))
    order by b.name,b.id limit 25
  )q),'[]'::jsonb);
end;
$$;

create function public.budget_v2_pras_save_payment_with_third_party(
  p_id uuid,p_version integer,p_cost_center_id uuid,p_purpose text,p_currency text,p_amount numeric,p_due_date date,
  p_beneficiary_id uuid,p_payment_method text,p_bank_account_id uuid,p_project bigint,p_original uuid,p_reason text)
returns integer language plpgsql security definer set search_path = '' as $$
declare saved integer; reason text:=nullif(btrim(p_reason),''); current_draft pras_private.payment_drafts;
begin
  perform pras_private.require_requester();
  if not pras_private.requester_center(p_cost_center_id) then raise exception 'Requester access is required for this cost center' using errcode='42501'; end if;
  if p_original is not null and (p_original=p_beneficiary_id or coalesce(length(reason),0) not between 1 and 500
    or not exists(select 1 from pras_private.beneficiaries b join pras_private.cost_centers c on c.id=p_cost_center_id and c.company_id=b.company_id
      where b.id=p_original and b.status='approved' and not b.payment_hold
        and (b.document_expiry is null or b.document_expiry >= (now() at time zone 'Asia/Riyadh')::date))) then
    raise exception 'Select a different approved original beneficiary and provide a reason for paying the third party' using errcode='22023';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('pras_draft_project:'||p_id::text,0));
  select * into current_draft from pras_private.payment_drafts where id=p_id and created_by=auth.uid() for update;
  if found and p_version is null and (current_draft.third_party_original_id,current_draft.third_party_reason)
    is distinct from (p_original,case when p_original is not null then reason end) then
    raise exception 'The draft already exists with different third-party details. Reopen it.' using errcode='22023';
  end if;
  if current_draft.id is not null and current_draft.version=p_version and p_original is distinct from current_draft.third_party_original_id then
    if exists(select 1 from pras_private.payment_request_submissions where draft_id=p_id and status not in ('returned','withdrawn')) then
      raise exception 'Only editable drafts can change the original beneficiary' using errcode='22023';
    end if;
    update pras_private.payment_drafts set third_party_original_id=null,third_party_reason=null,third_party_document_id=null where id=p_id;
  end if;
  saved:=public.budget_v2_pras_save_project_payment_draft(p_id,p_version,p_cost_center_id,p_purpose,p_currency,p_amount,p_due_date,
    p_beneficiary_id,p_payment_method,p_bank_account_id,p_project);
  update pras_private.payment_drafts set third_party_original_id=p_original,
    third_party_reason=case when p_original is not null then reason end,third_party_document_id=null
    where id=p_id and created_by=auth.uid() and version=saved;
  return saved;
end;
$$;

create function public.budget_v2_pras_submit_third_party_payment(p_id uuid,p_version integer,p_document uuid,p_quote uuid,p_fee numeric)
returns text language plpgsql security definer set search_path = '' as $$
declare draft pras_private.payment_drafts; item pras_private.payment_request_submissions;
begin
  perform pras_private.require_requester();
  select * into draft from pras_private.payment_drafts where id=p_id and created_by=auth.uid() for update;
  if not found or not pras_private.requester_center(draft.cost_center_id) then
    raise exception 'This request is unavailable for submission' using errcode='42501';
  end if;
  if draft.third_party_original_id is null or not exists(select 1 from pras_private.payment_documents
    where id=p_document and draft_id=p_id and withdrawn_at is null) then
    raise exception 'Choose the authorization document attached to this third-party request' using errcode='22023';
  end if;
  select * into item from pras_private.payment_request_submissions where draft_id=p_id;
  if item.status='pending_finance' and draft.version=p_version+1 and draft.third_party_document_id=p_document then
    return pras_private.submit_payment_amount(p_id,p_version,p_quote,p_fee);
  end if;
  if draft.version is distinct from p_version or (item.status is not null and item.status not in ('withdrawn','returned')) then
    raise exception 'Only editable drafts can change the authorization document' using errcode='22023';
  end if;
  update pras_private.payment_drafts set third_party_document_id=p_document where id=p_id;
  return pras_private.submit_payment_amount(p_id,p_version,p_quote,p_fee);
end;
$$;

revoke all on function public.budget_v2_pras_third_party_originals(uuid,text),
  public.budget_v2_pras_save_payment_with_third_party(uuid,integer,uuid,text,text,numeric,date,uuid,text,uuid,bigint,uuid,text),
  public.budget_v2_pras_submit_third_party_payment(uuid,integer,uuid,uuid,numeric) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_third_party_originals(uuid,text),
  public.budget_v2_pras_save_payment_with_third_party(uuid,integer,uuid,text,text,numeric,date,uuid,text,uuid,bigint,uuid,text),
  public.budget_v2_pras_submit_third_party_payment(uuid,integer,uuid,uuid,numeric) to authenticated;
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
  if p_draft.third_party_original_id is not null then
    perform 1 from pras_private.beneficiaries b where b.id=p_draft.third_party_original_id
      and b.company_id=p_company and b.id<>p_draft.beneficiary_id and b.status='approved' and not b.payment_hold
      and (b.document_expiry is null or b.document_expiry >= (now() at time zone 'Asia/Riyadh')::date) for share;
    if not found then raise exception 'The original beneficiary must be a different approved beneficiary with current documents' using errcode='22023'; end if;
    if not exists(select 1 from pras_private.payment_documents where id=p_draft.third_party_document_id
      and draft_id=p_draft.id and withdrawn_at is null) then
      raise exception 'A supporting authorization document is required for this third-party payment' using errcode='22023';
    end if;
  end if;
  if p_draft.payment_method='bank_transfer' then
    perform 1 from pras_private.beneficiary_bank_accounts a where a.id=p_draft.bank_account_id and a.beneficiary_id=p_draft.beneficiary_id
      and a.currency=p_draft.currency and a.status='approved' for share;
    if not found then raise exception 'An approved bank account for this beneficiary and currency is required' using errcode='22023'; end if;
  end if;
end;
$function$;

CREATE OR REPLACE FUNCTION pras_private.require_payment_funding()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
begin
  if new.status='pending_treasury' and old.status is distinct from new.status then
    if new.treasury_account_id is null then
      raise exception 'Select an approved paying bank or cash box before routing to Treasury' using errcode='22023';
    end if;
    select executive_approval_enabled or exists(select 1 from pras_private.payment_drafts d
      where d.id=new.draft_id and d.third_party_original_id is not null) into strict new.executive_approval_required
    from pras_private.companies where id=new.company_id for share;
  end if;
  return new;
end;
$function$;

CREATE OR REPLACE FUNCTION pras_private.submit_payment_amount(p_id uuid, p_version integer, p_quote uuid, p_fee numeric)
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
  insert into pras_private.payment_request_events(draft_id,event,actor_id,budget_id,amount_sar,note)
  values(p_id,'submitted',auth.uid(),budget,approved_sar,case when draft.third_party_original_id is not null then
    (select 'Third-party payment · Original: '||original.name||' · Payee: '||payee.name||' · Reason: '||draft.third_party_reason
      ||' · Authorization: '||doc.filename
      from pras_private.beneficiaries original cross join pras_private.beneficiaries payee cross join pras_private.payment_documents doc
      where original.id=draft.third_party_original_id and payee.id=draft.beneficiary_id and doc.id=draft.third_party_document_id) end);
  return request.reference;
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
    select r.id, pras_private.payment_document_access(r.id) is not null as can_view_documents,r.cost_center_id,
      case when r.created_by=auth.uid() then r.third_party_original_id end as third_party_original_id,
      case when r.created_by=auth.uid() then r.third_party_reason end as third_party_reason,
      case when r.created_by=auth.uid() then (select name from pras_private.beneficiaries where id=r.third_party_original_id) end as third_party_original_name,
      r.project_id::text,r.project_name,r.purpose, r.amount::text as amount, r.currency, r.due_date,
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
    select d.id,d.version,(select b.name from pras_private.beneficiaries b where b.id=d.third_party_original_id) as third_party_original,
      d.third_party_reason,(select filename from pras_private.payment_documents where id=d.third_party_document_id) as third_party_authorization,s.reference,s.submitted_at,d.purpose,d.due_date,d.payment_method,coalesce(s.fx_total_sar,d.amount)::text as amount_sar,d.currency,d.amount::text as original_amount,s.fx_estimated_fee::text,
      c.code as cost_center,b.name as beneficiary,a.bank_name,a.last_four,d.created_by<>auth.uid() as actionable,
      s.status as finance_status, s.review_note as funding_note,
      case when s.status='pending_finance' then (co.executive_approval_enabled or d.third_party_original_id is not null) else s.executive_approval_required end as executive_approval_required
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
    select d.id,d.version,(select b.name from pras_private.beneficiaries b where b.id=d.third_party_original_id) as third_party_original,
      d.third_party_reason,(select filename from pras_private.payment_documents where id=d.third_party_document_id) as third_party_authorization,d.purpose,d.due_date,coalesce(s.fx_total_sar,d.amount)::text as amount_sar,d.currency,d.amount::text as original_amount,s.fx_estimated_fee::text,s.reference,s.submitted_at,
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
    select d.id,d.version,(select b.name from pras_private.beneficiaries b where b.id=d.third_party_original_id) as third_party_original,
      d.third_party_reason,(select filename from pras_private.payment_documents where id=d.third_party_document_id) as third_party_authorization,d.purpose,coalesce(e.amount_sar,s.fx_total_sar,d.amount)::text as amount_sar,d.currency,d.amount::text as original_amount,s.fx_estimated_fee::text,s.fx_rate_tol::text,s.fx_fee_tol::text,q.sar_per_unit::text as approved_rate,e.actual_fx_rate::text,e.actual_fx_fee::text,s.reference,s.submitted_at,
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
    select d.id,d.version,(select b.name from pras_private.beneficiaries b where b.id=d.third_party_original_id) as third_party_original,d.purpose,d.payment_method,coalesce(s.fx_total_sar,d.amount)::text as amount_sar,d.currency,d.amount::text as original_amount,s.fx_estimated_fee::text,s.reference,s.submitted_at,a.label as account_label,s.executive_approval_required,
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
