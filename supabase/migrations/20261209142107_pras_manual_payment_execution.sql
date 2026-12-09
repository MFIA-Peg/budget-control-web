alter table pras_private.payment_monthly_limits
  add column spent_sar numeric(14,2) not null default 0,
  add constraint pras_payment_spent_budget_check check (spent_sar>=0 and reserved_sar+spent_sar<=limit_sar);

create table pras_private.payment_executions (
  draft_id uuid primary key references pras_private.payment_request_submissions(draft_id),
  account_id uuid not null references pras_private.treasury_accounts(id),
  executed_on date not null,
  amount_sar numeric(14,2) not null check (amount_sar>0),
  payment_reference text not null check (length(btrim(payment_reference)) between 1 and 120),
  proof_name text not null,
  proof_mime text not null check (proof_mime in ('application/pdf','image/png','image/jpeg')),
  proof_bytes bytea not null check (octet_length(proof_bytes) between 16 and 2097152),
  recorded_by uuid not null,
  recorded_at timestamptz not null default clock_timestamp()
);
create unique index pras_payment_executions_reference_idx on pras_private.payment_executions(account_id,lower(payment_reference));
alter table pras_private.payment_executions enable row level security;
revoke all on table pras_private.payment_executions from public,anon,authenticated;

alter table pras_private.payment_request_submissions
  drop constraint payment_request_submissions_status_check,
  drop constraint pras_payment_budget_reservation_check,
  drop constraint pras_payment_allocation_state_check,
  drop constraint pras_payment_executive_decisions_check,
  add constraint payment_request_submissions_status_check check (status in (
    'pending_finance','withdrawn','returned','pending_treasury','pending_executive','pending_executive_second','approved','paid'
  )),
  add constraint pras_payment_budget_reservation_check check (
    (status in ('withdrawn','returned','paid') and reserved_sar=0)
    or (status not in ('withdrawn','returned','paid') and reserved_sar>0)
  ),
  add constraint pras_payment_allocation_state_check check (
    (status not in ('pending_executive','pending_executive_second','approved','paid')
      and movement_type is null and covered_liquidity_sar is null and treasury_by is null)
    or (status in ('pending_executive','pending_executive_second','approved','paid')
      and movement_type is not null and covered_liquidity_sar is not null and covered_liquidity_sar>=0
      and (status='paid' or covered_liquidity_sar<=reserved_sar)
      and treasury_account_id is not null and treasury_by is not null)
  ),
  add constraint pras_payment_executive_decisions_check check (
    (status in ('approved','paid') and (
      (executive_approval_required and executive_first_by is not null and executive_second_by is not null and executive_first_by<>executive_second_by)
      or (not executive_approval_required and finance_by is not null and executive_first_by is null and executive_second_by is null)
    ))
    or (status='pending_executive_second' and executive_approval_required and executive_first_by is not null and executive_second_by is null)
    or (status='pending_executive' and executive_approval_required and executive_first_by is null and executive_second_by is null)
    or (status not in ('approved','paid','pending_executive','pending_executive_second') and executive_first_by is null and executive_second_by is null)
  );

create or replace function public.budget_v2_pras_payment_limit(p_cost_center_id uuid,p_period date)
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
begin
  perform pras_private.require_admin();
  return (select jsonb_build_object('version',b.version,'limit_sar',b.limit_sar::text,'reserved_sar',b.reserved_sar::text,
    'available_sar',(b.limit_sar-b.reserved_sar-b.spent_sar)::text,'spent_sar',b.spent_sar::text,'source_reference',b.source_reference)
    from pras_private.payment_monthly_limits b where b.cost_center_id=p_cost_center_id and b.period=p_period);
end;
$$;

create or replace function public.budget_v2_pras_set_payment_limit(p_cost_center_id uuid,p_period date,p_limit numeric,p_source text,p_version integer)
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
    if p_limit<old_limit.reserved_sar+old_limit.spent_sar then raise exception 'The limit cannot be lower than spent and reserved amounts' using errcode='22023'; end if;
    if old_limit.limit_sar=p_limit and old_limit.source_reference=source_label then return; end if;
    update pras_private.payment_monthly_limits set limit_sar=p_limit,source_reference=source_label,version=version+1 where id=old_limit.id
    returning id into result;
  end if;
  insert into pras_private.payment_monthly_limit_events(limit_id,previous_limit_sar,limit_sar,source_reference,actor_id)
  values(result,old_limit.limit_sar,p_limit,source_label,auth.uid());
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
  where cost_center_id=draft.cost_center_id and period=budget_month and draft.amount<=limit_sar-reserved_sar-spent_sar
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


create function pras_private.payment_execution_actor(p_actor uuid,p_creator uuid,p_request pras_private.payment_request_submissions)
returns boolean
language sql immutable
set search_path = ''
as $$
  select p_actor is not null and not exists (
    select 1 from unnest(array[p_creator,p_request.finance_by,p_request.funding_selected_by,
      p_request.executive_first_by,p_request.executive_second_by]) actor where actor=p_actor
  );
$$;

create function pras_private.payment_execution_proof(p_base64 text,p_mime text)
returns bytea
language plpgsql immutable
set search_path = ''
as $$
declare
  content bytea;
  header text;
begin
  if p_base64 is null or length(p_base64)>2796204 or p_mime is null or p_mime not in ('application/pdf','image/png','image/jpeg') then
    raise exception 'Attach a PDF, PNG or JPEG proof up to 2 MB' using errcode='22023';
  end if;
  content:=decode(p_base64,'base64');
  header:=encode(substring(content for 8),'hex');
  if octet_length(content) not between 16 and 2097152
    or (p_mime='application/pdf' and header not like '255044462d%')
    or (p_mime='image/png' and header<>'89504e470d0a1a0a')
    or (p_mime='image/jpeg' and header not like 'ffd8ff%') then
    raise exception 'Proof content does not match PDF, PNG or JPEG' using errcode='22023';
  end if;
  return content;
end;
$$;
revoke all on function pras_private.payment_execution_actor(uuid,uuid,pras_private.payment_request_submissions),
  pras_private.payment_execution_proof(text,text) from public,anon,authenticated;

create function public.budget_v2_pras_payment_execution_queue(p_company uuid,p_page integer)
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
begin
  perform pras_private.treasury_require_role(p_company,'treasury',false);
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.paid,q.submitted_at,q.id) from (
    select d.id,d.version,d.purpose,d.amount::text as amount_sar,s.reference,s.submitted_at,
      s.status='paid' as paid,e.executed_on,e.payment_reference,
      b.name as beneficiary,a.label as funding_account,s.movement_type,bank.last_four as beneficiary_last_four,
      greatest(d.amount-s.covered_liquidity_sar-greatest(a.balance_sar-a.minimum_sar-a.reserved_sar,0),0)::text as shortfall_sar,
      pras_private.payment_execution_actor(auth.uid(),d.created_by,s) as actionable,
      (b.status is distinct from 'approved' or coalesce(b.document_expiry < (now() at time zone 'Asia/Riyadh')::date,false)
       or a.status is distinct from 'active' or (d.payment_method='bank_transfer' and bank.status is distinct from 'approved')) as destination_blocked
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
$$;

create function public.budget_v2_pras_record_executed_payment(
  p_company uuid,p_id uuid,p_version integer,p_executed_on date,p_reference text,p_proof_name text,p_proof_mime text,p_proof_base64 text
)
returns void
language plpgsql security definer
set search_path = ''
as $$
declare
  draft pras_private.payment_drafts%rowtype;
  item pras_private.payment_request_submissions%rowtype;
  today date:=(now() at time zone 'Asia/Riyadh')::date;
  proof_name text:=btrim(coalesce(p_proof_name,''));
  pay_ref text:=btrim(coalesce(p_reference,''));
  proof bytea;
  final_on date;
begin
  perform pras_private.treasury_require_role(p_company,'treasury',true);
  select d.* into draft from pras_private.payment_drafts d join pras_private.payment_request_submissions s
    on s.draft_id=d.id and s.company_id=p_company where d.id=p_id for update of d;
  if not found then raise exception 'This request is unavailable in the company' using errcode='42501'; end if;
  select * into item from pras_private.payment_request_submissions where draft_id=p_id;
  if not pras_private.payment_execution_actor(auth.uid(),draft.created_by,item) then
    raise exception 'An independent Treasury operator is required' using errcode='42501';
  end if;
  if item.status='paid' and draft.version=p_version+1 and exists (
    select 1 from pras_private.payment_executions e where e.draft_id=p_id and e.recorded_by=auth.uid()
      and e.payment_reference=pay_ref and e.executed_on=p_executed_on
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
    or length(pay_ref) not between 1 and 120 or length(proof_name) not between 1 and 160 or proof_name ~ '[[:cntrl:]/]' then
    raise exception 'Enter a valid execution date, bank or cash receipt reference and proof name' using errcode='22023';
  end if;
  proof:=pras_private.payment_execution_proof(p_proof_base64,p_proof_mime);
  perform pras_private.verify_payment_submission(draft,p_company);
  if item.reserved_sar<>draft.amount then raise exception 'The reserved budget differs from the approved amount' using errcode='P0001'; end if;

  update pras_private.treasury_accounts
  set balance_sar=balance_sar-draft.amount,reserved_sar=reserved_sar-item.covered_liquidity_sar
  where id=item.treasury_account_id and company_id=p_company and status='active'
    and account_type=case draft.payment_method when 'cash' then 'cash' else 'bank' end
    and reserved_sar>=item.covered_liquidity_sar
    and balance_sar-minimum_sar-reserved_sar+item.covered_liquidity_sar>=draft.amount;
  if not found then raise exception 'Full liquidity from the approved funding account is required to record payment' using errcode='22023'; end if;

  update pras_private.payment_monthly_limits set reserved_sar=reserved_sar-draft.amount,spent_sar=spent_sar+draft.amount
  where id=item.budget_id and reserved_sar>=draft.amount;
  if not found then raise exception 'The payment budget reservation is inconsistent' using errcode='P0001'; end if;
  insert into pras_private.payment_executions(draft_id,account_id,executed_on,amount_sar,payment_reference,proof_name,proof_mime,proof_bytes,recorded_by)
  values(p_id,item.treasury_account_id,p_executed_on,draft.amount,pay_ref,proof_name,p_proof_mime,proof,auth.uid());
  update pras_private.payment_request_submissions set status='paid',reserved_sar=0,covered_liquidity_sar=draft.amount where draft_id=p_id;
  update pras_private.payment_drafts set version=version+1,updated_at=clock_timestamp() where id=p_id;
  insert into pras_private.payment_request_events(draft_id,event,actor_id,budget_id,amount_sar)
  values(p_id,'payment_recorded',auth.uid(),item.budget_id,draft.amount);
exception when unique_violation then
  raise exception 'This bank or cash receipt reference is already recorded for the account' using errcode='23505';
end;
$$;

create function public.budget_v2_pras_return_approved_payment(p_company uuid,p_id uuid,p_version integer,p_reason text)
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
  if length(reason) not between 1 and 1000 then raise exception 'Explain why Finance needs to reapprove the request' using errcode='22023'; end if;
  select d.* into draft from pras_private.payment_drafts d join pras_private.payment_request_submissions s
    on s.draft_id=d.id and s.company_id=p_company where d.id=p_id for update of d;
  if not found then raise exception 'This request is unavailable in the company' using errcode='42501'; end if;
  select * into item from pras_private.payment_request_submissions where draft_id=p_id;
  if not pras_private.payment_execution_actor(auth.uid(),draft.created_by,item) then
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
    executive_first_by=null,executive_second_by=null,review_note=reason where draft_id=p_id;
  update pras_private.payment_drafts set version=version+1,updated_at=clock_timestamp() where id=p_id;
  insert into pras_private.payment_request_events(draft_id,event,actor_id,budget_id,amount_sar,note)
  values(p_id,'payment_returned_for_reapproval',auth.uid(),item.budget_id,item.reserved_sar,reason);
end;
$$;

create function public.budget_v2_pras_payment_proof(p_id uuid)
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
declare
  result jsonb;
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then
    raise exception 'A verified PRAS session is required' using errcode='42501';
  end if;
  select jsonb_build_object('name',e.proof_name,'mime',e.proof_mime,'content',encode(e.proof_bytes,'base64')) into result
  from pras_private.payment_executions e join pras_private.payment_request_submissions s on s.draft_id=e.draft_id
  join pras_private.payment_drafts d on d.id=e.draft_id
  where e.draft_id=p_id and (d.created_by=auth.uid() or exists (
    select 1 from pras_private.beneficiary_review_roles r where r.company_id=s.company_id and r.user_id=auth.uid()
      and r.role_code in ('treasury','finance')
  ));
  if not found then raise exception 'Payment proof is unavailable for this user' using errcode='42501'; end if;
  return result;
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
      s.review_note as request_note, s.executive_approval_required,
      e.executed_on, e.payment_reference as execution_reference,
      s.status='paid' and r.created_by=auth.uid() as can_view_proof, s.covered_liquidity_sar::text as covered_liquidity_sar, r.created_by = auth.uid() and s.status='pending_finance' as can_withdraw,
      c.id as company_id, c.code as company_code, cc.code as cost_center_code,
      r.beneficiary_id, b.name as beneficiary_name, b.beneficiary_no::text as beneficiary_no,
      r.payment_method, r.bank_account_id, a.bank_name as payment_bank_name, a.last_four as payment_bank_last_four,
      case
        when s.status='paid' or r.payment_method is null then null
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
    order by r.updated_at desc, r.id desc
    limit 26 offset p_page * 25
  ) q;

  return jsonb_build_object(
    'state', access_state,
    'drafts', records,
    'companies', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'code', code, 'name', name, 'executive_approval_enabled', executive_approval_enabled) order by name), '[]'::jsonb) from pras_private.companies),
    'departments', (select coalesce(jsonb_agg(jsonb_build_object('id', id::text, 'name', name) order by name), '[]'::jsonb) from budget_v2.departments),
    'cost_centers', (select coalesce(jsonb_agg(jsonb_build_object(
      'id', cc.id, 'company_id', cc.company_id, 'code', cc.code, 'name', cc.name, 'department', coalesce(d.name, cc.department_name), 'available', d.id is not null
    ) order by cc.code), '[]'::jsonb) from pras_private.cost_centers cc left join budget_v2.departments d on d.id = cc.department_id)
  );
end;
$$;





revoke all on function public.budget_v2_pras_payment_execution_queue(uuid,integer),
  public.budget_v2_pras_record_executed_payment(uuid,uuid,integer,date,text,text,text,text),
  public.budget_v2_pras_return_approved_payment(uuid,uuid,integer,text),
  public.budget_v2_pras_payment_proof(uuid) from public,anon;
grant execute on function public.budget_v2_pras_payment_execution_queue(uuid,integer),
  public.budget_v2_pras_record_executed_payment(uuid,uuid,integer,date,text,text,text,text),
  public.budget_v2_pras_return_approved_payment(uuid,uuid,integer,text),
  public.budget_v2_pras_payment_proof(uuid) to authenticated;
