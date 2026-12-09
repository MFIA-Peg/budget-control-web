create table pras_private.approver_limits (
  company_id uuid not null references pras_private.companies(id),
  user_id uuid not null references budget_v2.members(user_id),
  limit_sar numeric(14,2) check (limit_sar>=0 and limit_sar<1000000000000),
  version integer not null default 1,
  primary key(company_id,user_id)
);
create table pras_private.approver_limit_events (
  id bigint generated always as identity primary key,
  company_id uuid not null,
  user_id uuid not null,
  previous_sar numeric(14,2),
  limit_sar numeric(14,2),
  changed_by uuid not null references budget_v2.members(user_id),
  recorded_at timestamptz not null default clock_timestamp(),
  foreign key(company_id,user_id) references pras_private.approver_limits(company_id,user_id)
);
alter table pras_private.approver_limits enable row level security;
alter table pras_private.approver_limit_events enable row level security;
revoke all on table pras_private.approver_limits,pras_private.approver_limit_events from public,anon,authenticated;

create function public.budget_v2_pras_approver_limits(p_company uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  perform pras_private.require_admin();
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.name,q.id) from (
    select m.user_id as id,m.display_name as name,r.role_code as role,
      al.limit_sar::text as limit_sar,coalesce(al.version,0) as version
    from pras_private.beneficiary_review_roles r join budget_v2.members m on m.user_id=r.user_id
    left join pras_private.approver_limits al on al.company_id=r.company_id and al.user_id=r.user_id
    where r.company_id=p_company and r.role_code in ('finance','executive_first','executive_second') and m.active and m.removed_at is null
  )q),'[]'::jsonb);
end;
$$;

create function public.budget_v2_pras_set_approver_limit(p_company uuid,p_user uuid,p_limit numeric,p_version integer)
returns void language plpgsql security definer set search_path = '' as $$
declare current_limit pras_private.approver_limits;
begin
  perform pras_private.require_admin();
  if not pras_private.recent_review_totp() then
    raise exception 'Confirm your authenticator before changing approval limits' using errcode='42501';
  end if;
  if p_limit is not null and (not(p_limit>=0 and p_limit<1000000000000) or p_limit<>round(p_limit,2)) then
    raise exception 'Enter a valid SAR approval limit' using errcode='22023';
  end if;
  perform pras_private.lock_fiscal_company(p_company);
  perform 1 from pras_private.beneficiary_review_roles r join budget_v2.members m on m.user_id=r.user_id
    where r.company_id=p_company and r.user_id=p_user and r.role_code in ('finance','executive_first','executive_second')
    and m.active and m.removed_at is null for share of r;
  if not found then raise exception 'Select an assigned Finance or Executive approver' using errcode='22023'; end if;
  select * into current_limit from pras_private.approver_limits where company_id=p_company and user_id=p_user;
  if p_version is distinct from coalesce(current_limit.version,0) then
    raise exception 'The approval limit changed. Refresh and try again' using errcode='22023';
  end if;
  if current_limit.limit_sar is not distinct from p_limit then return; end if;
  insert into pras_private.approver_limits (company_id,user_id,limit_sar) values(p_company,p_user,p_limit)
    on conflict(company_id,user_id) do update set limit_sar=excluded.limit_sar,version=approver_limits.version+1;
  insert into pras_private.approver_limit_events(company_id,user_id,previous_sar,limit_sar,changed_by)
    values(p_company,p_user,current_limit.limit_sar,p_limit,auth.uid());
end;
$$;

create function pras_private.require_approval_amount(p_company uuid,p_actor uuid,p_amount numeric)
returns void language plpgsql set search_path = '' as $$
begin
  if p_actor is null then return; end if;
  perform pras_private.lock_fiscal_company(p_company);
  if exists(select 1 from pras_private.approver_limits where company_id=p_company and user_id=p_actor and limit_sar<p_amount) then
    raise exception 'This amount exceeds the assigned approval limit' using errcode='22023';
  end if;
end;
$$;

create function pras_private.guard_monetary_approval()
returns trigger language plpgsql set search_path = '' as $$
declare company uuid;
begin
  case tg_table_name
    when 'payment_request_submissions' then
      if new.finance_by is distinct from old.finance_by then perform pras_private.require_approval_amount(new.company_id,new.finance_by,new.reserved_sar); end if;
      if new.funding_selected_by is distinct from old.funding_selected_by then perform pras_private.require_approval_amount(new.company_id,new.funding_selected_by,new.reserved_sar); end if;
      if new.executive_first_by is distinct from old.executive_first_by then perform pras_private.require_approval_amount(new.company_id,new.executive_first_by,new.reserved_sar); end if;
      if new.executive_second_by is distinct from old.executive_second_by then perform pras_private.require_approval_amount(new.company_id,new.executive_second_by,new.reserved_sar); end if;
    when 'treasury_transfers' then
      if new.finance_by is distinct from old.finance_by then perform pras_private.require_approval_amount(new.company_id,new.finance_by,new.amount_sar); end if;
      if new.first_by is distinct from old.first_by then perform pras_private.require_approval_amount(new.company_id,new.first_by,new.amount_sar); end if;
      if new.second_by is distinct from old.second_by then perform pras_private.require_approval_amount(new.company_id,new.second_by,new.amount_sar); end if;
    when 'treasury_accounts' then
      if new.status='active' and old.status<>'active' then perform pras_private.require_approval_amount(new.company_id,new.finance_by,new.opening_sar); end if;
    when 'treasury_receipts' then
      if new.status='approved' and old.status<>'approved' then
        select company_id into company from pras_private.treasury_accounts where id=new.account_id;
        perform pras_private.require_approval_amount(company,new.decided_by,new.amount_sar);
      end if;
  end case;
  return new;
end;
$$;

create trigger pras_monetary_payment_authority before update of finance_by,funding_selected_by,executive_first_by,executive_second_by on pras_private.payment_request_submissions
  for each row execute function pras_private.guard_monetary_approval();
create trigger pras_monetary_transfer_authority before update of finance_by,first_by,second_by on pras_private.treasury_transfers
  for each row execute function pras_private.guard_monetary_approval();
create trigger pras_monetary_opening_authority before update of status on pras_private.treasury_accounts
  for each row execute function pras_private.guard_monetary_approval();
create trigger pras_monetary_receipt_authority before update of status on pras_private.treasury_receipts
  for each row execute function pras_private.guard_monetary_approval();

revoke all on function public.budget_v2_pras_approver_limits(uuid),public.budget_v2_pras_set_approver_limit(uuid,uuid,numeric,integer),
  pras_private.require_approval_amount(uuid,uuid,numeric),pras_private.guard_monetary_approval() from public,anon,authenticated;
grant execute on function public.budget_v2_pras_approver_limits(uuid),public.budget_v2_pras_set_approver_limit(uuid,uuid,numeric,integer) to authenticated;

create function public.budget_v2_pras_reviewer_work(p_company uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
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
    'cash_receipts',(select count(*) from pras_private.treasury_receipts r join pras_private.treasury_accounts a on a.id=r.account_id
      where assigned='finance' and a.company_id=p_company and r.status='pending_finance' and r.submitted_by<>actor),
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
$$;

revoke all on function public.budget_v2_pras_reviewer_work(uuid) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_reviewer_work(uuid) to authenticated;
