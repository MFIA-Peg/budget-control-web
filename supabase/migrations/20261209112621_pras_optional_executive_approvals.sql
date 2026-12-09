alter table pras_private.companies add column executive_approval_enabled boolean not null default false;

-- Preserve approvals already routed under the original executive chain.
alter table pras_private.payment_request_submissions add column executive_approval_required boolean not null default true;
alter table pras_private.payment_request_submissions alter column executive_approval_required set default false;
alter table pras_private.payment_request_submissions
  drop constraint pras_payment_executive_decisions_check,
  add constraint pras_payment_executive_decisions_check check (
    (status='approved' and (
      (executive_approval_required and executive_first_by is not null and executive_second_by is not null and executive_first_by<>executive_second_by)
      or (not executive_approval_required and finance_by is not null and executive_first_by is null and executive_second_by is null)
    ))
    or (status='pending_executive_second' and executive_approval_required and executive_first_by is not null and executive_second_by is null)
    or (status='pending_executive' and executive_approval_required and executive_first_by is null and executive_second_by is null)
    or (status not in ('approved','pending_executive','pending_executive_second') and executive_first_by is null and executive_second_by is null)
  );

create table pras_private.payment_approval_policy_events (
  id bigint generated always as identity primary key,
  company_id uuid not null references pras_private.companies(id),
  executive_approval_enabled boolean not null,
  actor_id uuid not null,
  changed_at timestamptz not null default clock_timestamp()
);
create index pras_payment_approval_policy_company_idx on pras_private.payment_approval_policy_events(company_id,id desc);
alter table pras_private.payment_approval_policy_events enable row level security;
revoke all on table pras_private.payment_approval_policy_events from public,anon,authenticated;

create function public.budget_v2_pras_set_payment_approval_policy(p_company uuid,p_enabled boolean,p_expected boolean)
returns boolean
language plpgsql security definer
set search_path = ''
as $$
declare
  previous boolean;
begin
  perform pras_private.require_admin();
  if not pras_private.recent_review_totp() then
    raise exception 'Verify your authenticator before updating the company approval workflow' using errcode='42501';
  end if;
  if p_enabled is null or p_expected is null then raise exception 'Choose an approval workflow' using errcode='22023'; end if;
  select executive_approval_enabled into previous from pras_private.companies where id=p_company for update;
  if not found then raise exception 'Select an available company' using errcode='22023'; end if;
  if previous=p_enabled then return false; end if;
  if previous is distinct from p_expected then
    raise exception 'This workflow was changed. Refresh the company settings.' using errcode='P0001';
  end if;
  update pras_private.companies set executive_approval_enabled=p_enabled where id=p_company;
  insert into pras_private.payment_approval_policy_events(company_id,executive_approval_enabled,actor_id)
  values(p_company,p_enabled,auth.uid());
  return true;
end;
$$;

create or replace function pras_private.require_payment_funding()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.status='pending_treasury' and old.status is distinct from new.status then
    if new.treasury_account_id is null then
      raise exception 'Select an approved paying bank or cash box before routing to Treasury' using errcode='22023';
    end if;
    select executive_approval_enabled into strict new.executive_approval_required
    from pras_private.companies where id=new.company_id for share;
  end if;
  return new;
end;
$$;

create or replace function public.budget_v2_pras_allocate_payment(p_company uuid,p_id uuid,p_version integer,p_movement text)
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
  if (item.status='pending_executive' or (item.status='approved' and not item.executive_approval_required)) and item.treasury_by=auth.uid() and draft.version=p_version+1 and item.movement_type=p_movement then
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
  update pras_private.payment_request_submissions set status=case when item.executive_approval_required then 'pending_executive' else 'approved' end,movement_type=p_movement,
    covered_liquidity_sar=coverage,treasury_by=auth.uid() where draft_id=p_id;
  update pras_private.payment_drafts set version=version+1,updated_at=clock_timestamp() where id=p_id;
  insert into pras_private.payment_request_events(draft_id,event,actor_id,budget_id,amount_sar,note)
  values(p_id,'treasury_allocated',auth.uid(),item.budget_id,coverage,'Movement: '||p_movement);
  return coverage;
end;
$$;

create or replace function public.budget_v2_pras_treasury_payment_queue(p_company uuid,p_page integer)
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
begin
  perform pras_private.treasury_require_role(p_company,'treasury',false);
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.submitted_at,q.id) from (
    select d.id,d.version,d.purpose,d.payment_method,d.amount::text as amount_sar,s.reference,s.submitted_at,a.label as account_label,s.executive_approval_required,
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
      s.review_note as request_note, s.executive_approval_required, s.covered_liquidity_sar::text as covered_liquidity_sar, r.created_by = auth.uid() and s.status='pending_finance' as can_withdraw,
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
    'companies', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'code', code, 'name', name, 'executive_approval_enabled', executive_approval_enabled) order by name), '[]'::jsonb) from pras_private.companies),
    'departments', (select coalesce(jsonb_agg(jsonb_build_object('id', id::text, 'name', name) order by name), '[]'::jsonb) from budget_v2.departments),
    'cost_centers', (select coalesce(jsonb_agg(jsonb_build_object(
      'id', cc.id, 'company_id', cc.company_id, 'code', cc.code, 'name', cc.name, 'department', coalesce(d.name, cc.department_name), 'available', d.id is not null
    ) order by cc.code), '[]'::jsonb) from pras_private.cost_centers cc left join budget_v2.departments d on d.id = cc.department_id)
  );
end;
$$;




revoke all on function public.budget_v2_pras_set_payment_approval_policy(uuid,boolean,boolean) from public,anon;
grant execute on function public.budget_v2_pras_set_payment_approval_policy(uuid,boolean,boolean) to authenticated;
