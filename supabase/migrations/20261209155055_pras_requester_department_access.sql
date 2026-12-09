create table pras_private.requester_departments (
  user_id uuid not null references auth.users(id) on delete cascade,
  company_id uuid not null references pras_private.companies(id),
  department_id bigint not null references budget_v2.departments(id) on delete cascade,
  primary key(user_id,company_id,department_id)
);
create index pras_requester_company_idx on pras_private.requester_departments(company_id,department_id,user_id);
alter table pras_private.requester_departments enable row level security;
revoke all on table pras_private.requester_departments from public,anon,authenticated;

create function pras_private.requester_scope(p_company uuid,p_department bigint)
returns boolean language sql stable set search_path = '' as $$
  select exists (
    select 1 from budget_v2.members m where m.user_id=auth.uid() and m.active and m.removed_at is null
      and (m.system_admin or exists (
        select 1 from pras_private.requester_departments r join budget_v2.pras_portal_access p on p.user_id=r.user_id
        where r.user_id=m.user_id and (p_company is null or r.company_id=p_company)
          and (p_department is null or r.department_id=p_department)
      ))
  );
$$;

create function pras_private.requester_center(p_center uuid)
returns boolean language sql stable set search_path = '' as $$
  select exists(select 1 from pras_private.cost_centers cc join budget_v2.departments d on d.id=cc.department_id
    where cc.id=p_center and pras_private.requester_scope(cc.company_id,cc.department_id));
$$;

create function pras_private.require_requester()
returns void language plpgsql stable set search_path = '' as $$
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() or not pras_private.requester_scope(null,null) then
    raise exception 'Verified payment requester access is required' using errcode='42501';
  end if;
end;
$$;

create function public.budget_v2_pras_requester_grants(p_company uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  perform pras_private.require_admin();
  return coalesce((select jsonb_agg(jsonb_build_object('email',u.email,'department',d.name,'department_id',d.id::text) order by d.name,u.email)
    from pras_private.requester_departments r join auth.users u on u.id=r.user_id
    join budget_v2.departments d on d.id=r.department_id
    where r.company_id=p_company),'[]'::jsonb);
end;
$$;

create function public.budget_v2_pras_set_requester_grant(p_company uuid,p_department bigint,p_email text,p_grant boolean)
returns void language plpgsql security definer set search_path = '' as $$
declare member_id uuid;
begin
  perform pras_private.require_admin();
  if not pras_private.recent_review_totp() then
    raise exception 'Confirm your authenticator before changing requester access' using errcode='42501';
  end if;
  if p_grant is null or p_company is null or p_department is null then
    raise exception 'Choose a company, department and access action' using errcode='22023';
  end if;
  select m.user_id into member_id from auth.users u join budget_v2.members m on m.user_id=u.id
    where lower(u.email)=lower(btrim(p_email)) and (not p_grant or (m.active and m.removed_at is null));
  if not found then raise exception 'Choose an existing user by email' using errcode='22023'; end if;
  if p_grant then
    if not exists(select 1 from budget_v2.pras_portal_access where user_id=member_id)
       or not exists(select 1 from pras_private.cost_centers where company_id=p_company and department_id=p_department) then
      raise exception 'The user needs PRAS portal access and the department needs a cost center in the selected company' using errcode='22023';
    end if;
    insert into pras_private.requester_departments(user_id,company_id,department_id)
    values(member_id,p_company,p_department) on conflict do nothing;
  else
    delete from pras_private.requester_departments where user_id=member_id and company_id=p_company and department_id=p_department;
  end if;
end;
$$;

revoke all on function pras_private.requester_center(uuid),pras_private.requester_scope(uuid,bigint),
  pras_private.require_requester(),public.budget_v2_pras_requester_grants(uuid),
  public.budget_v2_pras_set_requester_grant(uuid,bigint,text,boolean) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_requester_grants(uuid),
  public.budget_v2_pras_set_requester_grant(uuid,bigint,text,boolean) to authenticated;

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

CREATE OR REPLACE FUNCTION pras_private.save_payment_draft_details(p_id uuid, p_version integer, p_cost_center_id uuid, p_purpose text, p_currency text, p_amount numeric, p_due_date date, p_beneficiary_id uuid, p_set_beneficiary boolean, p_payment_method text, p_bank_account_id uuid, p_set_payment boolean)
 RETURNS integer
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare
  saved_version integer;
  actor uuid := auth.uid();
  clean_purpose text := btrim(p_purpose);
  clean_currency text := upper(btrim(p_currency));
begin
  perform pras_private.require_requester();
  if not pras_private.requester_center(p_cost_center_id) then raise exception 'Requester access is required for this cost center' using errcode='42501'; end if;

  if p_id is null or p_cost_center_id is null or nullif(clean_purpose, '') is null
    or length(clean_purpose) > 1000 or clean_currency is null or clean_currency !~ '^[A-Z]{3}$'
    or p_amount is null or not (p_amount > 0 and p_amount < 1000000000000)
    or p_amount <> round(p_amount, 2) or p_due_date is null or not isfinite(p_due_date) then
    raise exception 'Provide a cost center, purpose, three-letter currency, positive amount with up to two decimals, and due date' using errcode = '22023';
  end if;

  if not exists (
    select 1 from pras_private.cost_centers cc join budget_v2.departments d on d.id = cc.department_id
    where cc.id = p_cost_center_id
  ) then
    raise exception 'Choose a cost center linked to an available department' using errcode = '22023';
  end if;

  if p_version is null then
    insert into pras_private.payment_drafts (id, cost_center_id, created_by, purpose, currency, amount, due_date, beneficiary_id, payment_method, bank_account_id)
    values (p_id, p_cost_center_id, actor, clean_purpose, clean_currency, p_amount, p_due_date, p_beneficiary_id, p_payment_method, p_bank_account_id)
    on conflict (id) do nothing returning version into saved_version;
    if saved_version is null then
      select r.version into saved_version from pras_private.payment_drafts r
      where r.id = p_id and r.created_by = actor and r.version = 1
        and (r.cost_center_id, r.purpose, r.currency, r.amount, r.due_date) =
          (p_cost_center_id, clean_purpose, clean_currency, p_amount, p_due_date)
        and (not p_set_beneficiary or r.beneficiary_id is not distinct from p_beneficiary_id)
        and (not p_set_payment or (r.payment_method,r.bank_account_id) is not distinct from (p_payment_method,p_bank_account_id));
    end if;
  else
    update pras_private.payment_drafts
    set cost_center_id = p_cost_center_id, purpose = clean_purpose, currency = clean_currency, amount = p_amount,
      due_date = p_due_date,
      beneficiary_id = case when p_set_beneficiary then p_beneficiary_id else beneficiary_id end,
      payment_method = case when p_set_payment then p_payment_method else payment_method end,
      bank_account_id = case when p_set_payment then p_bank_account_id else bank_account_id end,
      version = version + 1, updated_at = clock_timestamp()
    where id = p_id and created_by = actor and version = p_version
      and (pras_private.admin_state()='ready' or pras_private.requester_center(cost_center_id))
      and not exists(select 1 from pras_private.payment_request_submissions s
        where s.draft_id=p_id and (s.status not in ('withdrawn','returned') or s.company_id<>(select company_id from pras_private.cost_centers where id=p_cost_center_id)))
    returning version into saved_version;
  end if;

  if saved_version is null then
    raise exception 'This draft has changed or is unavailable. Reopen the latest version.' using errcode = 'P0001';
  end if;
  return saved_version;
exception when foreign_key_violation then
  raise exception 'Choose an available cost center' using errcode = '22023';
end;
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_save_draft_payment(p_id uuid, p_version integer, p_cost_center_id uuid, p_purpose text, p_currency text, p_amount numeric, p_due_date date, p_beneficiary_id uuid, p_payment_method text, p_bank_account_id uuid)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform pras_private.require_requester();
  if (p_payment_method is null and p_bank_account_id is not null)
    or (p_payment_method is not null and (p_beneficiary_id is null or p_payment_method not in ('cash','bank_transfer')))
    or (p_payment_method='cash' and p_bank_account_id is not null)
    or (p_payment_method='bank_transfer' and p_bank_account_id is null) then
    raise exception 'Select the beneficiary and the details required for this payment method' using errcode='22023';
  end if;
  return pras_private.save_payment_draft_details(p_id,p_version,p_cost_center_id,p_purpose,p_currency,p_amount,p_due_date,
    p_beneficiary_id,true,p_payment_method,p_bank_account_id,true);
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
      and b.status='approved' and (b.document_expiry is null or b.document_expiry >= (now() at time zone 'Asia/Riyadh')::date)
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
        b.name, b.beneficiary_type, b.status, b.document_expiry, b.version,
        b.created_by = auth.uid() and b.status in ('draft', 'returned') as editable,
        case when b.created_by=auth.uid() or pras_private.admin_state()='ready' then b.review_note end as review_note,
        b.document_expiry < (now() at time zone 'Asia/Riyadh')::date as expired
      from pras_private.beneficiaries b
      where b.company_id = p_company_id
        and (pras_private.admin_state()='ready' or b.created_by=auth.uid() or b.status in ('pending_treasury','pending_finance','approved'))
        and (not p_for_draft or (b.status in ('pending_treasury', 'pending_finance', 'approved')
          and (b.document_expiry is null or b.document_expiry >= (now() at time zone 'Asia/Riyadh')::date)))
        and (term = '' or strpos(lower(b.name), term) > 0 or term in (b.beneficiary_no::text, 'ben-' || b.beneficiary_no))
      order by b.beneficiary_no desc
      limit 26 offset 25 * p_page
    ) q
  ), '[]'::jsonb);
end;
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_save_beneficiary(p_id uuid, p_version integer, p_company_id uuid, p_name text, p_type text, p_document_expiry date)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  result integer;
  actor uuid := auth.uid();
  clean_name text := btrim(p_name);
begin
  perform pras_private.require_requester();
  if p_company_id is null or not pras_private.requester_scope(p_company_id,null) then raise exception 'Requester access is required for this company' using errcode='42501'; end if;

  if p_id is null or p_company_id is null or clean_name is null or length(clean_name) not between 1 and 150
    or p_type is null or p_type not in ('company','individual')
    or (p_document_expiry is not null and not isfinite(p_document_expiry)) then
    raise exception 'Provide a company, beneficiary name, valid type and optional document expiry date' using errcode = '22023';
  end if;

  if p_version is null then
    insert into pras_private.beneficiaries (id, company_id, name, beneficiary_type, document_expiry, created_by)
    values (p_id, p_company_id, clean_name, p_type, p_document_expiry, actor)
    on conflict (id) do nothing returning version into result;
    if result is null then
      select version into result from pras_private.beneficiaries
      where id = p_id and created_by = actor and status = 'draft' and version = 1
        and (company_id, name, beneficiary_type) = (p_company_id, clean_name, p_type)
        and document_expiry is not distinct from p_document_expiry;
    end if;
  else
    update pras_private.beneficiaries set name = clean_name, beneficiary_type = p_type,
      document_expiry = p_document_expiry, updated_at = clock_timestamp(), version = version + 1
    where id = p_id and company_id = p_company_id and created_by = actor and status in ('draft', 'returned') and version = p_version
    returning version into result;
  end if;

  if result is null then
    raise exception 'This registration changed or is unavailable. Refresh the registry.' using errcode = 'P0001';
  end if;
  return result;
exception when foreign_key_violation then
  raise exception 'Choose an available company' using errcode = '22023';
end;
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_queue_beneficiary(p_id uuid, p_version integer)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform pras_private.require_requester();
  if not exists (select 1 from pras_private.beneficiaries where id=p_id and pras_private.requester_scope(company_id,null)) then raise exception 'Requester access is required for this registration' using errcode='42501'; end if;
  update pras_private.beneficiaries
  set status = 'pending_treasury', submitted_at = clock_timestamp(), treasury_verified_by = null, review_note = null,
    updated_at = clock_timestamp(), version = version + 1
  where id = p_id and created_by = auth.uid() and status in ('draft', 'returned') and version = p_version
    and (document_expiry is null or document_expiry >= (now() at time zone 'Asia/Riyadh')::date);
  if not found and not exists (
    select 1 from pras_private.beneficiaries
    where id = p_id and created_by = auth.uid() and status = 'pending_treasury' and version = p_version + 1
  ) then
    raise exception 'Refresh this registration and check its document expiry date before sending it for Treasury review' using errcode = 'P0001';
  end if;
end;
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_submit_payment(p_id uuid, p_version integer)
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
begin
  perform pras_private.require_requester();
  select * into draft from pras_private.payment_drafts where id=p_id and created_by=auth.uid() for update;
  if not found then raise exception 'This draft is unavailable for submission' using errcode='42501'; end if;
  if not pras_private.requester_center(draft.cost_center_id) then raise exception 'Requester access is required for this cost center' using errcode='42501'; end if;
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
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_withdraw_payment(p_id uuid, p_version integer)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform pras_private.require_requester();
  if not exists (select 1 from pras_private.payment_drafts where id=p_id and created_by=auth.uid() and (pras_private.admin_state()='ready' or pras_private.requester_center(cost_center_id))) then raise exception 'Requester access is required for this request' using errcode='42501'; end if;
  perform pras_private.finish_payment_finance(p_id,p_version,'withdrawn',null);
end;
$function$;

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
      and r.role_code in ('treasury','finance')
  ));
  if not found then raise exception 'Payment proof is unavailable for this user' using errcode='42501'; end if;
  return result;
end;
$function$;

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
      where d.created_by=caller and (pras_private.admin_state()='ready' or pras_private.requester_center(d.cost_center_id)) and e.actor_id<>caller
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
$function$;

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
    where e.id=p_event and d.created_by=caller and (pras_private.admin_state()='ready' or pras_private.requester_center(d.cost_center_id)) and e.actor_id<>caller
      and pras_private.payment_notification_title(e.event) is not null
  ) then
    raise exception 'Payment notification is unavailable for this user' using errcode='42501';
  end if;
  insert into pras_private.payment_notification_reads(user_id,event_id)
    values(caller,p_event) on conflict do nothing;
end;
$function$;