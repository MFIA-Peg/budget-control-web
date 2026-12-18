-- Consolidated payroll processing is separate from the individual-beneficiary
-- payment path. It records, but cannot initiate, external bank activity.
create table pras_private.native_payroll_processing (
  draft_id uuid primary key,
  attempt integer not null,
  company_id uuid not null references pras_private.companies(id),
  account_id uuid not null references pras_private.treasury_accounts(id),
  finance_id uuid not null references budget_v2.members(user_id),
  officer_id uuid not null references budget_v2.members(user_id),
  scheduled_on date not null check(isfinite(scheduled_on)),
  require_external_executive boolean not null,
  stage text not null check(stage in ('funded','handed_off','bank_verified','paid','posted')),
  version integer not null default 1 check(version>0),
  bank_reference text,
  verified_by uuid references budget_v2.members(user_id),
  executive_reference text,
  receipt_name text,
  receipt_mime text,
  receipt_bytes bytea,
  paid_on date,
  accounting_reference text,
  posted_by uuid references budget_v2.members(user_id),
  foreign key(draft_id,attempt) references pras_private.native_payroll_reviews(draft_id,attempt),
  unique(company_id,bank_reference),
  check(finance_id<>officer_id),
  check((stage='funded' and bank_reference is null) or (stage<>'funded' and bank_reference is not null)),
  check((stage in ('funded','handed_off') and verified_by is null) or
        (stage in ('bank_verified','paid','posted') and verified_by is not null and verified_by<>officer_id)),
  check((stage in ('paid','posted'))=(receipt_bytes is not null and paid_on is not null)),
  check(not require_external_executive or stage not in ('paid','posted') or executive_reference is not null),
  check((stage='posted')=(accounting_reference is not null and posted_by is not null))
);
create table pras_private.native_payroll_processing_events (
  id bigint generated always as identity primary key,
  draft_id uuid not null references pras_private.native_payroll_processing(draft_id),
  actor uuid not null references budget_v2.members(user_id),
  stage text not null check(stage in ('funded','handed_off','bank_verified','paid','posted')),
  created_at timestamptz not null default clock_timestamp()
);
alter table pras_private.native_payroll_processing enable row level security;
alter table pras_private.native_payroll_processing_events enable row level security;
revoke all on pras_private.native_payroll_processing,pras_private.native_payroll_processing_events
  from public,anon,authenticated;

create function pras_private.native_payroll_full_scope(
  p_draft uuid,p_attempt integer,p_actor uuid,p_scope text
) returns boolean language sql stable set search_path='' as $$
  select case when p_actor is null or p_scope not in ('finance/approve','bank/upload','bank/proof','accounting/post') then false
    else exists(select from pras_private.native_payroll_review_lines l
      where l.draft_id=p_draft and l.attempt=p_attempt)
    and not exists(
      select from pras_private.native_payroll_review_lines l
      where l.draft_id=p_draft and l.attempt=p_attempt
        and (l.status<>'approved' or not exists(
          select from pras_private.central_effective e
          join pras_private.payment_company_departments pd on pd.company_id=l.company_id and pd.department_id=l.department_id and pd.active
          where e.member=p_actor and e.company_id=l.company_id and e.portal='pras'
            and e.path=l.company_id::text||'/'||l.department_id::text||'/pras/'||p_scope))
    ) end;
$$;
revoke all on function pras_private.native_payroll_full_scope(uuid,integer,uuid,text) from public,anon,authenticated;

-- Authorize only for this workflow; deliberately do not add this permission
-- to company-wide Treasury, account statement or beneficiary administration.
create function pras_private.require_native_payroll_session(p_fresh boolean)
returns void language plpgsql stable set search_path='' as $$
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok()
    or (p_fresh and not pras_private.recent_review_totp()) then
    raise exception 'A verified PRAS session is required.' using errcode='42501';
  end if;
end;
$$;
revoke all on function pras_private.require_native_payroll_session(boolean) from public,anon,authenticated;

create function pras_private.native_payroll_independent_scope(p_draft uuid,p_attempt integer,p_actor uuid,p_scope text)
returns boolean language sql stable set search_path='' as $$
  select pras_private.native_payroll_full_scope(p_draft,p_attempt,p_actor,p_scope)
    and exists(select from pras_private.native_payroll_reviews r
      where r.draft_id=p_draft and r.attempt=p_attempt and r.created_by<>p_actor)
    and not exists(select from pras_private.native_payroll_review_lines l
      where l.draft_id=p_draft and l.attempt=p_attempt and (l.manager_id=p_actor or l.decided_by=p_actor));
$$;
revoke all on function pras_private.native_payroll_independent_scope(uuid,integer,uuid,text) from public,anon,authenticated;

create function public.budget_v2_pras_fund_native_payroll(
  p_id uuid,p_attempt integer,p_account uuid,p_officer uuid,p_date date
) returns integer language plpgsql security definer set search_path='' as $$
declare
  r pras_private.native_payroll_reviews%rowtype;
  d pras_private.payment_drafts%rowtype;
  a pras_private.treasury_accounts%rowtype;
  c pras_private.companies%rowtype;
  line record;
  b uuid;
begin
  perform pras_private.require_native_payroll_session(true);
  select * into d from pras_private.payment_drafts where id=p_id and native_payment_kind='payroll'
    and deleted_at is null for update;
  select * into r from pras_private.native_payroll_reviews where draft_id=p_id and attempt=p_attempt for update;
  if d.id is null or r.draft_id is null or r.status<>'pending_finance' or r.company_id is distinct from d.native_company_id
    or exists(select from pras_private.native_payroll_reviews later where later.draft_id=p_id and later.attempt>p_attempt)
    or exists(select from pras_private.native_payroll_processing f where f.draft_id=p_id) then
    raise exception 'This payroll run is not awaiting Finance funding' using errcode='P0001';
  end if;
  if p_officer is null or p_officer=auth.uid()
    or not pras_private.native_payroll_independent_scope(p_id,p_attempt,auth.uid(),'finance/approve')
    or not pras_private.native_payroll_independent_scope(p_id,p_attempt,p_officer,'bank/upload')
    or not pras_private.native_payroll_independent_scope(p_id,p_attempt,p_officer,'bank/proof') then
    raise exception 'Separate Finance and bank officers authorized for every payroll department are required' using errcode='42501';
  end if;
  if p_date is null or not isfinite(p_date) or p_date<(now() at time zone 'Asia/Riyadh')::date then
    raise exception 'Choose a scheduled date on or after today' using errcode='22023';
  end if;
  perform pras_private.require_open_fiscal_date(r.company_id,r.period);
  perform pras_private.require_open_fiscal_date(r.company_id,p_date);
  perform pras_private.require_approval_amount(r.company_id,auth.uid(),r.total_sar);
  select * into a from pras_private.treasury_accounts where id=p_account and company_id=r.company_id
    and account_type='bank' and status='active' for share;
  if not found then raise exception 'Select an approved payroll funding bank account' using errcode='22023'; end if;
  select * into strict c from pras_private.companies where id=r.company_id for share;
  if c.executive_approval_enabled and not c.single_external_bank_executive then
    raise exception 'This company requires a separate dual approval workflow for payroll' using errcode='22023';
  end if;
  if r.total_sar is distinct from d.amount or r.total_sar is distinct from (
    select sum(amount_sar) from pras_private.native_payroll_review_lines where draft_id=p_id and attempt=p_attempt
  ) then raise exception 'Payroll approved allocations do not reconcile to the run total' using errcode='P0001'; end if;

  for line in select department_id,amount_sar from pras_private.native_payroll_review_lines
    where draft_id=p_id and attempt=p_attempt order by department_id
  loop
    insert into pras_private.department_payment_budgets(company_id,department_id,kind,period)
      values(r.company_id,line.department_id,'payroll',r.period) on conflict do nothing;
    select id into strict b from pras_private.department_payment_budgets where company_id=r.company_id
      and department_id=line.department_id and kind='payroll' and period=r.period and project_id is null for update;
    insert into pras_private.department_payment_budget_allocations(request_id,budget_id,amount_sar,state)
      values(p_id,b,line.amount_sar,'reserved');
  end loop;

  insert into pras_private.native_payroll_processing(draft_id,attempt,company_id,account_id,finance_id,officer_id,
    scheduled_on,require_external_executive,stage)
  values(p_id,p_attempt,r.company_id,p_account,auth.uid(),p_officer,p_date,c.single_external_bank_executive,'funded');
  insert into pras_private.native_payroll_processing_events(draft_id,actor,stage) values(p_id,auth.uid(),'funded');
  return 1;
end;
$$;
revoke all on function public.budget_v2_pras_fund_native_payroll(uuid,integer,uuid,uuid,date) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_fund_native_payroll(uuid,integer,uuid,uuid,date) to authenticated;

create function public.budget_v2_pras_advance_native_payroll(
  p_id uuid,p_version integer,p_action text,p_reference text default null,
  p_receipt_name text default null,p_receipt_mime text default null,p_receipt_base64 text default null,
  p_paid_on date default null,p_confirmed_bank_amount numeric default null
) returns integer language plpgsql security definer set search_path='' as $$
declare
  w pras_private.native_payroll_processing%rowtype;
  r pras_private.native_payroll_reviews%rowtype;
  clean_ref text:=nullif(btrim(p_reference),'');
  clean_name text:=btrim(p_receipt_name);
  role_code text;
  role_scope text;
  next_stage text;
  proof bytea;
  day_now date:=(now() at time zone 'Asia/Riyadh')::date;
  changed integer;
begin
  perform pras_private.require_native_payroll_session(true);
  select * into w from pras_private.native_payroll_processing where draft_id=p_id for update;
  if not found or w.version is distinct from p_version then
    raise exception 'Payroll processing stage unavailable or changed' using errcode='P0001';
  end if;
  select * into strict r from pras_private.native_payroll_reviews where draft_id=p_id and attempt=w.attempt;
  role_code:=case when p_action in ('handoff','proof') then 'treasury'
    when p_action='verify' then 'finance' when p_action='post' then 'accounting' end;
  role_scope:=case p_action when 'handoff' then 'bank/upload' when 'proof' then 'bank/proof'
    when 'verify' then 'finance/approve' when 'post' then 'accounting/post' end;
  next_stage:=case p_action when 'handoff' then 'handed_off' when 'verify' then 'bank_verified'
    when 'proof' then 'paid' when 'post' then 'posted' end;
  if role_code is null or w.stage is distinct from (case p_action when 'handoff' then 'funded'
      when 'verify' then 'handed_off' when 'proof' then 'bank_verified' when 'post' then 'paid' end) then
    raise exception 'Payroll is not awaiting this action' using errcode='P0001';
  end if;
  if not pras_private.native_payroll_independent_scope(p_id,w.attempt,auth.uid(),role_scope)
    or (role_code='treasury' and auth.uid()<>w.officer_id)
    or (role_code='finance' and auth.uid()=w.officer_id)
    or (role_code='accounting' and auth.uid() in(w.officer_id,w.finance_id,w.verified_by)) then
    raise exception 'Independent payroll processing access is required across the approved departments' using errcode='42501';
  end if;

  if p_action in ('handoff','verify','post') and (clean_ref is null or length(clean_ref)>120 or clean_ref ~ '[[:cntrl:]]') then
    raise exception 'Enter a valid bank or accounting reference' using errcode='22023';
  end if;
  if p_action='handoff' then
    perform 1 from pras_private.treasury_accounts a where a.id=w.account_id and a.company_id=w.company_id
      and a.status='active' and a.account_type='bank'
      and a.balance_sar+pras_private.payment_overdraft_limit(a.id,day_now)-a.minimum_sar-a.reserved_sar>=r.total_sar
      for share;
    if not found then raise exception 'Full liquidity is required before submitting the consolidated payroll at the bank' using errcode='22023'; end if;
  elsif p_action='verify' and (clean_ref is distinct from w.bank_reference or p_confirmed_bank_amount is distinct from r.total_sar) then
    raise exception 'Verify the same bank reference and approved payroll total' using errcode='22023';
  elsif p_action='proof' then
    if w.require_external_executive and (clean_ref is null or length(clean_ref)>120 or clean_ref ~ '[[:cntrl:]]') then
      raise exception 'Record the final external executive approval reference before uploading proof' using errcode='22023';
    end if;
    if not w.require_external_executive and clean_ref is not null then
      raise exception 'This payroll policy does not use an executive reference' using errcode='22023';
    end if;
    if p_paid_on is null or not isfinite(p_paid_on) or p_paid_on not between w.scheduled_on and day_now
      or p_confirmed_bank_amount is distinct from r.total_sar or clean_name is null or length(clean_name) not between 1 and 160
      or clean_name ~ '[[:cntrl:]/]' or strpos(clean_name,chr(92))>0 then
      raise exception 'Enter the actual payroll payment date, matching total and aggregate bank proof' using errcode='22023';
    end if;
    perform pras_private.require_open_fiscal_date(w.company_id,r.period);
    perform pras_private.require_open_fiscal_date(w.company_id,p_paid_on);
    proof:=pras_private.payment_execution_proof(p_receipt_base64,p_receipt_mime);
    update pras_private.treasury_accounts a set balance_sar=a.balance_sar-r.total_sar
      where a.id=w.account_id and a.company_id=w.company_id and a.status='active' and a.account_type='bank'
        and a.balance_sar+pras_private.payment_overdraft_limit(a.id,p_paid_on)-a.minimum_sar-a.reserved_sar>=r.total_sar;
    if not found then raise exception 'Full liquidity from the approved funding bank is required' using errcode='22023'; end if;
    update pras_private.department_payment_budget_allocations a set state='posted'
      from pras_private.department_payment_budgets b,pras_private.native_payroll_review_lines l
      where a.request_id=p_id and a.state='reserved' and a.budget_id=b.id and b.kind='payroll'
        and b.company_id=w.company_id and b.period=r.period and l.draft_id=p_id and l.attempt=w.attempt
        and b.department_id=l.department_id and a.amount_sar=l.amount_sar;
    get diagnostics changed=row_count;
    if changed<>(select count(*) from pras_private.native_payroll_review_lines where draft_id=p_id and attempt=w.attempt) then
      raise exception 'Payroll budget allocation reconciliation failed; no payment was recorded' using errcode='P0001';
    end if;
  end if;

  update pras_private.native_payroll_processing set stage=next_stage,version=version+1,
    bank_reference=case when p_action='handoff' then clean_ref else bank_reference end,
    verified_by=case when p_action='verify' then auth.uid() else verified_by end,
    executive_reference=case when p_action='proof' then clean_ref else executive_reference end,
    receipt_name=case when p_action='proof' then clean_name else receipt_name end,
    receipt_mime=case when p_action='proof' then p_receipt_mime else receipt_mime end,
    receipt_bytes=case when p_action='proof' then proof else receipt_bytes end,
    paid_on=case when p_action='proof' then p_paid_on else paid_on end,
    accounting_reference=case when p_action='post' then clean_ref else accounting_reference end,
    posted_by=case when p_action='post' then auth.uid() else posted_by end
  where draft_id=p_id returning version into changed;
  insert into pras_private.native_payroll_processing_events(draft_id,actor,stage) values(p_id,auth.uid(),next_stage);
  return changed;
end;
$$;
revoke all on function public.budget_v2_pras_advance_native_payroll(uuid,integer,text,text,text,text,text,date,numeric)
  from public,anon,authenticated;
grant execute on function public.budget_v2_pras_advance_native_payroll(uuid,integer,text,text,text,text,text,date,numeric)
  to authenticated;

-- Consolidated queue not shared with departmental reviewers. Every row is
-- re-evaluated at the caller's current role and all-department scope.
create function public.budget_v2_pras_native_payroll_processing_queue(p_company uuid,p_stage text,p_page integer)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare scope_name text;
begin
  perform pras_private.require_native_payroll_session(false);
  scope_name:=case p_stage when 'fund' then 'finance/approve' when 'verify' then 'finance/approve'
    when 'handoff' then 'bank/upload' when 'proof' then 'bank/proof' when 'post' then 'accounting/post' end;
  if p_company is null or scope_name is null or p_page is null or p_page not between 0 and 100000 then
    raise exception 'Invalid payroll queue' using errcode='22023';
  end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.submitted_at desc,q.id) from (
    select r.draft_id as id,r.attempt,coalesce(w.version,0) as version,r.reference,r.period,r.total_sar::text,
      r.submitted_at,w.scheduled_on,w.bank_reference,w.require_external_executive,
      case when p_stage='fund' then (
        select jsonb_agg(jsonb_build_object('department',d.name,'amount_sar',l.amount_sar::text,
          'advisory',pras_private.native_payment_budget_advisory(r.company_id,l.department_id,null,'payroll',
            r.period,r.draft_id,l.amount_sar)) order by d.name,d.id)
        from pras_private.native_payroll_review_lines l join pras_private.departments d on d.id=l.department_id
        where l.draft_id=r.draft_id and l.attempt=r.attempt
      ) end as department_totals,
      case when p_stage='fund' then (
        select coalesce(jsonb_agg(jsonb_build_object('id',a.id,'label',a.label) order by a.label,a.id),'[]'::jsonb)
        from pras_private.treasury_accounts a where a.company_id=r.company_id and a.status='active' and a.account_type='bank'
      ) end as funding_accounts,
      case when p_stage='fund' then (
        select coalesce(jsonb_agg(jsonb_build_object('id',m.user_id,'name',m.display_name) order by m.display_name,m.user_id),'[]'::jsonb)
        from budget_v2.members m
        where m.active and not m.system_admin and m.removed_at is null and m.user_id<>auth.uid()
          and pras_private.native_payroll_independent_scope(r.draft_id,r.attempt,m.user_id,'bank/upload')
          and pras_private.native_payroll_independent_scope(r.draft_id,r.attempt,m.user_id,'bank/proof')
      ) end as bank_officers
    from pras_private.native_payroll_reviews r left join pras_private.native_payroll_processing w
      on w.draft_id=r.draft_id and w.attempt=r.attempt
    where r.company_id=p_company and r.status='pending_finance'
      and not exists(select from pras_private.native_payroll_reviews newer where newer.draft_id=r.draft_id and newer.attempt>r.attempt)
      and pras_private.native_payroll_independent_scope(r.draft_id,r.attempt,auth.uid(),scope_name)
      and case p_stage when 'fund' then w.draft_id is null
        when 'handoff' then w.stage='funded' and w.officer_id=auth.uid()
        when 'verify' then w.stage='handed_off' and w.officer_id<>auth.uid()
        when 'proof' then w.stage='bank_verified' and w.officer_id=auth.uid()
        when 'post' then w.stage='paid' and auth.uid() not in (w.officer_id,w.finance_id,w.verified_by)
        else false end
    order by r.submitted_at desc,r.draft_id limit 26 offset p_page*25
  ) q),'[]'::jsonb);
end;
$$;
revoke all on function public.budget_v2_pras_native_payroll_processing_queue(uuid,text,integer) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_native_payroll_processing_queue(uuid,text,integer) to authenticated;

create function public.budget_v2_pras_native_payroll_receipt(p_id uuid)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare w pras_private.native_payroll_processing%rowtype;
begin
  perform pras_private.require_native_payroll_session(false);
  select * into w from pras_private.native_payroll_processing where draft_id=p_id and stage in ('paid','posted');
  if not found or not ((w.officer_id=auth.uid() and pras_private.native_payroll_independent_scope(p_id,w.attempt,auth.uid(),'bank/proof'))
      or pras_private.native_payroll_independent_scope(p_id,w.attempt,auth.uid(),'finance/approve')
      or (auth.uid() not in (w.officer_id,w.finance_id,w.verified_by) and
        pras_private.native_payroll_independent_scope(p_id,w.attempt,auth.uid(),'accounting/post'))) then
    raise exception 'Consolidated payroll proof is unavailable for this session' using errcode='42501';
  end if;
  return jsonb_build_object('name',w.receipt_name,'mime',w.receipt_mime,'content',encode(w.receipt_bytes,'base64'));
end;
$$;
revoke all on function public.budget_v2_pras_native_payroll_receipt(uuid) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_native_payroll_receipt(uuid) to authenticated;

alter table pras_private.native_payroll_reviews
  add column finance_return_note text,
  add column finance_returned_by uuid references budget_v2.members(user_id),
  add constraint pras_payroll_finance_return_note check(
    (finance_return_note is null and finance_returned_by is null)
    or (status='returned' and finance_returned_by is not null
      and finance_return_note is not null and length(btrim(finance_return_note)) between 1 and 1000));

create function public.budget_v2_pras_return_native_payroll_finance(p_id uuid,p_attempt integer,p_note text)
returns void language plpgsql security definer set search_path='' as $$
declare
  r pras_private.native_payroll_reviews%rowtype;
  note_text text:=nullif(btrim(p_note),'');
begin
  perform pras_private.require_native_payroll_session(true);
  perform 1 from pras_private.payment_drafts where id=p_id and native_payment_kind='payroll'
    and deleted_at is null for update;
  if not found then raise exception 'Payroll run unavailable' using errcode='42501'; end if;
  select * into r from pras_private.native_payroll_reviews where draft_id=p_id and attempt=p_attempt for update;
  if not found or r.status is distinct from 'pending_finance'
    or exists(select from pras_private.native_payroll_processing w where w.draft_id=p_id) then
    raise exception 'Payroll has changed or has already been funded' using errcode='P0001';
  end if;
  if not pras_private.native_payroll_independent_scope(p_id,p_attempt,auth.uid(),'finance/approve') then
    raise exception 'Independent Finance approval for all charged departments is required' using errcode='42501';
  end if;
  if note_text is null or length(note_text)>1000 then
    raise exception 'Enter a return reason of at most 1,000 characters' using errcode='22023';
  end if;
  update pras_private.native_payroll_reviews set status='returned',closed_at=clock_timestamp(),
      finance_return_note=note_text,finance_returned_by=auth.uid() where draft_id=p_id and attempt=p_attempt;
  update pras_private.payment_drafts set version=version+1,updated_at=clock_timestamp() where id=p_id;
end;
$$;
revoke all on function public.budget_v2_pras_return_native_payroll_finance(uuid,integer,text) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_return_native_payroll_finance(uuid,integer,text) to authenticated;


create or replace function public.budget_v2_pras_native_bank_workspace(p_page integer,p_view text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then
    raise exception 'Verified Payments access is required' using errcode='42501';
  end if;
  if p_page is null or p_page not between 0 and 100000 or p_view is null
    or p_view not in ('drafts','sent','returned') then
    raise exception 'Invalid payment workspace view' using errcode='22023';
  end if;
  return coalesce((
    select jsonb_agg(to_jsonb(q) order by q.updated_at desc,q.id) from (
      select d.id,d.version,d.purpose,d.due_date,d.amount::text,d.currency,d.updated_at,
        d.native_company_id as company_id,co.code as company_code,d.origin_department_id::text,
        d.charged_department_id::text,d.project_id::text,d.project_name,dep.name as department,
        d.beneficiary_id,d.bank_account_id,b.name as beneficiary_name,a.bank_name as payment_bank_name,
        a.last_four as payment_bank_last_four,d.payment_method,d.native_payment_kind as request_kind,
        case when d.native_payment_kind='payroll' then (
          select jsonb_agg(jsonb_build_object('department_id',a.department_id::text,'amount_sar',a.amount_sar::text)
            order by a.department_id)
          from pras_private.payroll_draft_allocations a where a.draft_id=d.id
        ) end as payroll_allocations,
        coalesce(case wp.stage when 'funded' then 'pending_treasury' when 'handed_off' then 'approved'
          when 'bank_verified' then 'approved' when 'paid' then 'paid' when 'posted' then 'paid' end,
          pr.status,s.status,'draft') as request_status,coalesce(pr.reference,s.reference) as request_reference,
        case when pr.status='returned' then coalesce(pr.finance_return_note,(
          select l.return_note from pras_private.native_payroll_review_lines l
          where l.draft_id=pr.draft_id and l.attempt=pr.attempt and l.status='returned'
        )) else s.review_note end as request_note,
        d.native_payment_kind='payroll' and (pr.status is null or pr.status='returned') and
          pras_private.native_payroll_draft_scope(d.id,d.native_company_id,d.origin_department_id,
            case when pr.status is null then 'add' else 'edit' end) as can_submit_payroll,
        s.executive_approval_required,s.fx_total_sar::text,s.covered_liquidity_sar::text,
        coalesce(e.executed_on,wp.paid_on) as executed_on,
        coalesce(e.payment_reference,wp.bank_reference) as execution_reference,
        coalesce(e.amount_sar,case when wp.paid_on is not null then pr.total_sar end)::text as paid_sar,
        pras_private.payment_document_access(d.id) is not null as can_view_documents,
        coalesce(s.status='paid',false) as can_view_proof,
        (s.status is null or s.status='returned') and case when d.native_payment_kind='payroll' then
          (pr.status is null or pr.status='returned') and
            pras_private.native_payroll_draft_scope(d.id,d.native_company_id,d.origin_department_id,'edit')
          else pras_private.may_file_department_payment(
            d.native_company_id,d.origin_department_id,d.charged_department_id,d.project_id,'edit') end as editable,
        coalesce(to_jsonb(d)->>'native_payment_kind','direct')<>'payroll' and d.payment_method='bank_transfer'
          and (s.status is null or s.status='returned') and pras_private.may_file_department_payment(
          d.native_company_id,d.origin_department_id,d.charged_department_id,d.project_id,
          case when s.status is null then 'add' else 'edit' end) as can_submit
      from pras_private.payment_drafts d
      join pras_private.companies co on co.id=d.native_company_id
      left join pras_private.departments dep on dep.id=d.charged_department_id
      left join pras_private.payment_request_submissions s on s.draft_id=d.id and s.native_request
      left join lateral (
        select r.draft_id,r.attempt,r.status,r.reference,r.finance_return_note,r.total_sar from pras_private.native_payroll_reviews r
        where r.draft_id=d.id and d.native_payment_kind='payroll' order by r.attempt desc limit 1
      ) pr on true
      left join pras_private.native_payroll_processing wp on wp.draft_id=pr.draft_id and wp.attempt=pr.attempt
      left join pras_private.beneficiaries b on b.id=d.beneficiary_id and b.company_id=co.id
      left join pras_private.beneficiary_bank_accounts a on a.id=d.bank_account_id and a.beneficiary_id=b.id
      left join pras_private.payment_executions e on e.draft_id=d.id
      where d.created_by=auth.uid() and d.deleted_at is null
        and (d.native_payment_kind<>'payroll' or
          pras_private.native_payroll_draft_scope(d.id,d.native_company_id,d.origin_department_id,'add')
          or pras_private.native_payroll_draft_scope(d.id,d.native_company_id,d.origin_department_id,'edit'))
        and case p_view when 'drafts' then s.draft_id is null and pr.draft_id is null
          when 'returned' then s.status='returned' or pr.status='returned'
          when 'sent' then (s.draft_id is not null or pr.draft_id is not null)
            and coalesce(pr.status,s.status)<>'returned' end
      order by d.updated_at desc,d.id limit 26 offset p_page*25
    ) q
  ),'[]'::jsonb);
end;
$$;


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
      select w.draft_id,w.paid_on,ev.created_at,'payroll',
        case when pras_private.native_payroll_full_scope(w.draft_id,w.attempt,auth.uid(),'finance/approve')
          or pras_private.native_payroll_full_scope(w.draft_id,w.attempt,auth.uid(),'bank/proof')
          or pras_private.native_payroll_full_scope(w.draft_id,w.attempt,auth.uid(),'accounting/post')
          then w.bank_reference else 'Payroll payment' end,
        -r.total_sar
      from pras_private.native_payroll_processing w join pras_private.native_payroll_reviews r
        on r.draft_id=w.draft_id and r.attempt=w.attempt
      join pras_private.native_payroll_processing_events ev on ev.draft_id=w.draft_id and ev.stage='paid'
      where w.account_id=account.id and w.company_id=p_company and w.stage in ('paid','posted')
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
        coalesce(sum(-amount) filter (where kind in ('payment','payroll')),0) as payments,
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
