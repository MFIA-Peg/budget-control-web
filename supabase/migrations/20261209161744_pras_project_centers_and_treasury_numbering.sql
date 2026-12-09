create table pras_private.project_cost_centers (
  project_id bigint not null references budget_v2.projects(id) on delete cascade,
  cost_center_id uuid not null references pras_private.cost_centers(id),
  active boolean not null,
  changed_by uuid not null references budget_v2.members(user_id),
  changed_at timestamptz not null default clock_timestamp(),
  primary key(project_id,cost_center_id)
);
create index pras_project_cost_center_idx on pras_private.project_cost_centers(cost_center_id,project_id) where active;
alter table pras_private.project_cost_centers enable row level security;
revoke all on table pras_private.project_cost_centers from public,anon,authenticated;
alter table pras_private.payment_drafts add column project_id bigint, add column project_name text;

create function public.budget_v2_pras_project_links(p_company uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  perform pras_private.require_admin();
  return jsonb_build_object(
    'projects',coalesce((select jsonb_agg(jsonb_build_object('id',p.id::text,'name',p.name) order by p.name,p.id)
      from budget_v2.projects p),'[]'::jsonb),
    'links',coalesce((select jsonb_agg(jsonb_build_object('project',p.name,'center',c.code||' · '||c.name,'department',c.department_name)
      order by p.name,c.code) from pras_private.project_cost_centers l join budget_v2.projects p on p.id=l.project_id
        join pras_private.cost_centers c on c.id=l.cost_center_id where c.company_id=p_company and l.active),'[]'::jsonb)
  );
end;
$$;

create function public.budget_v2_pras_set_project_link(p_company uuid,p_center uuid,p_project bigint,p_active boolean)
returns void language plpgsql security definer set search_path = '' as $$
begin
  perform pras_private.require_admin();
  if not pras_private.recent_review_totp() then raise exception 'Confirm your authenticator before changing project links' using errcode='42501'; end if;
  if p_active is null or not exists(select 1 from pras_private.cost_centers c where c.id=p_center and c.company_id=p_company)
    or not exists(select 1 from budget_v2.projects p where p.id=p_project) then
    raise exception 'Choose a project and a cost center from the selected company' using errcode='22023';
  end if;
  insert into pras_private.project_cost_centers(project_id,cost_center_id,active,changed_by)
    values(p_project,p_center,p_active,auth.uid()) on conflict(project_id,cost_center_id)
    do update set active=excluded.active,changed_by=excluded.changed_by,changed_at=clock_timestamp();
end;
$$;

create function pras_private.payment_project_name(p_project bigint,p_center uuid)
returns text language plpgsql set search_path = '' as $$
declare result text;
begin
  if p_project is null then return null; end if;
  select p.name into result from pras_private.project_cost_centers l join budget_v2.projects p on p.id=l.project_id
    where l.project_id=p_project and l.cost_center_id=p_center and l.active for share of l;
  if not found then raise exception 'This project is unavailable for the selected cost center' using errcode='22023'; end if;
  return result;
end;
$$;

create function public.budget_v2_pras_save_project_payment_draft(
  p_id uuid,p_version integer,p_cost_center_id uuid,p_purpose text,p_currency text,p_amount numeric,p_due_date date,
  p_beneficiary_id uuid,p_payment_method text,p_bank_account_id uuid,p_project bigint)
returns integer language plpgsql security definer set search_path = '' as $$
declare saved integer; label text;
begin
  perform pras_private.require_requester();
  if not pras_private.requester_center(p_cost_center_id) then
    raise exception 'Requester access is required for this cost center' using errcode='42501';
  end if;
  if p_version is null then
    perform pg_advisory_xact_lock(hashtextextended('pras_draft_project:'||p_id::text,0));
    if exists(select 1 from pras_private.payment_drafts where id=p_id and created_by=auth.uid() and project_id is distinct from p_project) then
      raise exception 'The project on this draft changed. Reopen the latest draft' using errcode='22023';
    end if;
  end if;
  saved:=public.budget_v2_pras_save_draft_payment(p_id,p_version,p_cost_center_id,p_purpose,p_currency,p_amount,p_due_date,
    p_beneficiary_id,p_payment_method,p_bank_account_id);
  label:=pras_private.payment_project_name(p_project,p_cost_center_id);
  update pras_private.payment_drafts set project_id=p_project,project_name=label
    where id=p_id and created_by=auth.uid() and version=saved;
  return saved;
end;
$$;

revoke all on function public.budget_v2_pras_project_links(uuid),public.budget_v2_pras_set_project_link(uuid,uuid,bigint,boolean),
  public.budget_v2_pras_save_project_payment_draft(uuid,integer,uuid,text,text,numeric,date,uuid,text,uuid,bigint),pras_private.payment_project_name(bigint,uuid)
  from public,anon,authenticated;
grant execute on function public.budget_v2_pras_project_links(uuid),public.budget_v2_pras_set_project_link(uuid,uuid,bigint,boolean),
  public.budget_v2_pras_save_project_payment_draft(uuid,integer,uuid,text,text,numeric,date,uuid,text,uuid,bigint) to authenticated;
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
  perform pras_private.payment_project_name(draft.project_id,draft.cost_center_id);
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

create table pras_private.treasury_reference_sequences (
  company_id uuid not null references pras_private.companies(id),
  record_type text not null check (record_type in ('RCP','TRF','EXE')),
  fiscal_year integer not null,
  last_number bigint not null check (last_number>0),
  primary key(company_id,record_type,fiscal_year)
);
alter table pras_private.treasury_reference_sequences enable row level security;
revoke all on table pras_private.treasury_reference_sequences from public,anon,authenticated;

alter table pras_private.treasury_receipts add column record_number text unique;
alter table pras_private.treasury_transfers add column record_number text unique;
alter table pras_private.payment_executions add column record_number text unique;

create function pras_private.number_treasury_record()
returns trigger language plpgsql set search_path = '' as $$
declare co uuid; ref_kind text; yr integer; next_value bigint; code text; ref text;
begin
  case tg_table_name
    when 'treasury_receipts' then
      select company_id into co from pras_private.treasury_accounts where id=new.account_id;
      ref_kind:='RCP'; yr:=extract(year from new.received_on);
    when 'treasury_transfers' then
      co:=new.company_id; ref_kind:='TRF'; yr:=extract(year from new.created_at at time zone 'Asia/Riyadh');
    when 'payment_executions' then
      select company_id into co from pras_private.treasury_accounts where id=new.account_id;
      ref_kind:='EXE'; yr:=extract(year from new.executed_on);
  end case;
  select c.code into strict code from pras_private.companies c where c.id=co;
  insert into pras_private.treasury_reference_sequences as sequence(company_id,record_type,fiscal_year,last_number)
    values(co,ref_kind,yr,1) on conflict(company_id,record_type,fiscal_year)
    do update set last_number=sequence.last_number+1 returning last_number into next_value;
  ref:=code||'-'||ref_kind||'-'||yr||'-'||lpad(next_value::text,greatest(6,length(next_value::text)),'0');
  case tg_table_name
    when 'treasury_receipts' then update pras_private.treasury_receipts set record_number=ref where id=new.id;
    when 'treasury_transfers' then update pras_private.treasury_transfers set record_number=ref where id=new.id;
    when 'payment_executions' then update pras_private.payment_executions set record_number=ref where draft_id=new.draft_id;
  end case;
  return null;
end;
$$;

create trigger pras_number_receipt after insert on pras_private.treasury_receipts
  for each row execute function pras_private.number_treasury_record();
create trigger pras_number_transfer after insert on pras_private.treasury_transfers
  for each row execute function pras_private.number_treasury_record();
create trigger pras_number_execution after insert on pras_private.payment_executions
  for each row execute function pras_private.number_treasury_record();
revoke all on function pras_private.number_treasury_record() from public,anon,authenticated;
CREATE OR REPLACE FUNCTION public.budget_v2_pras_treasury_receipts(p_company uuid, p_page integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  reviewer text;
begin
  select role_code into reviewer from pras_private.beneficiary_review_roles
    where company_id=p_company and user_id=auth.uid() and role_code in ('finance','treasury');
  perform pras_private.treasury_require_role(p_company,reviewer,false);
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid receipt page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.reviewed,q.submitted_at desc,q.id desc) from (
    select r.id,r.record_number,r.received_on,r.amount_sar::text as amount_sar,r.receipt_reference,r.payer,r.status,r.decided_at,
      r.status<>'pending_finance' as reviewed,r.submitted_at,r.decision_note,a.label as account_label,
      reviewer='finance' and r.status='pending_finance' and r.submitted_by<>auth.uid() as can_decide
    from pras_private.treasury_receipts r join pras_private.treasury_accounts a on a.id=r.account_id
    where a.company_id=p_company
    order by reviewed,r.submitted_at desc,r.id desc limit 26 offset p_page*25
  )q),'[]'::jsonb);
end;
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_transfers(p_company uuid, p_page integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare assigned text:=pras_private.transfer_role(p_company,false);
begin
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid transfer page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.actionable desc,q.created_at desc,q.id desc) from (
    select t.id,t.record_number,t.created_at,t.status,t.amount_sar::text,t.purpose,t.return_reason,t.executed_on,t.execution_reference,
      src.label as source,dst.label as destination,
      (t.status=case assigned when 'finance' then 'pending_finance' when 'executive_first' then 'pending_executive_first'
       when 'executive_second' then 'pending_executive_second' when 'treasury' then 'approved' end
       and auth.uid() is distinct from t.finance_by and auth.uid() is distinct from t.first_by and auth.uid() is distinct from t.second_by
       and (assigned='treasury' or auth.uid()<>t.created_by)) as actionable
    from pras_private.treasury_transfers t join pras_private.treasury_accounts src on src.id=t.source_id
      join pras_private.treasury_accounts dst on dst.id=t.destination_id
    where t.company_id=p_company order by actionable desc,t.created_at desc,t.id desc limit 26 offset p_page*25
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
    select d.id,d.version,d.purpose,d.amount::text as amount_sar,s.reference,s.submitted_at,
      s.status='paid' as paid,e.executed_on,e.record_number,e.payment_reference,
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
