-- Aggregate payroll department review only. No budget reservations, Finance
-- approval, Treasury action, funding, bank submission or execution is installed.
create table pras_private.native_payroll_review_numbers(
  company_id uuid references pras_private.companies(id),
  calendar_year integer,
  last_number bigint not null check(last_number>0),
  primary key(company_id,calendar_year)
);

create table pras_private.native_payroll_reviews(
  draft_id uuid not null,
  attempt integer not null check(attempt>0),
  company_id uuid not null,
  origin_department_id bigint not null,
  created_by uuid not null references budget_v2.members(user_id),
  reference text not null,
  period date not null check(isfinite(period) and extract(day from period)=1),
  total_sar numeric(14,2) not null check(total_sar>0 and total_sar<1000000000000),
  submitted_from_version integer not null,
  submitted_at timestamptz not null default clock_timestamp(),
  status text not null default 'pending_manager' check(status in ('pending_manager','pending_finance','returned')),
  closed_at timestamptz,
  primary key(draft_id,attempt),
  unique(draft_id,attempt,company_id),
  unique(reference,attempt),
  foreign key(draft_id,company_id) references pras_private.payment_drafts(id,native_company_id),
  foreign key(company_id,origin_department_id)
    references pras_private.payment_company_departments(company_id,department_id),
  check((status='pending_manager')=(closed_at is null)),
  check(submitted_from_version>0)
);
create unique index pras_only_one_open_payroll_review
  on pras_private.native_payroll_reviews(draft_id) where status in ('pending_manager','pending_finance');

create table pras_private.native_payroll_review_lines(
  draft_id uuid not null,
  attempt integer not null,
  company_id uuid not null,
  department_id bigint not null,
  amount_sar numeric(14,2) not null check(amount_sar>0 and amount_sar<1000000000000),
  manager_id uuid not null references budget_v2.members(user_id),
  status text not null default 'pending' check(status in ('pending','approved','returned','cancelled')),
  version integer not null default 1 check(version>0),
  decided_at timestamptz,
  decided_by uuid references budget_v2.members(user_id),
  return_note text check(length(return_note) between 1 and 1000),
  primary key(draft_id,attempt,department_id),
  foreign key(draft_id,attempt,company_id) references pras_private.native_payroll_reviews(draft_id,attempt,company_id),
  foreign key(company_id,department_id) references pras_private.payment_company_departments(company_id,department_id),
  check((status='pending' and decided_at is null and decided_by is null and return_note is null)
    or (status='cancelled' and decided_at is not null and decided_by is not null and return_note is null)
    or (status in ('approved','returned') and decided_at is not null and decided_by is not null and decided_by=manager_id
      and (status='returned')=(return_note is not null)))
);
create index pras_native_payroll_manager_scope_idx
  on pras_private.native_payroll_review_lines(manager_id,company_id,department_id) where status='pending';

alter table pras_private.native_payroll_review_numbers enable row level security;
alter table pras_private.native_payroll_reviews enable row level security;
alter table pras_private.native_payroll_review_lines enable row level security;
revoke all on pras_private.native_payroll_review_numbers,pras_private.native_payroll_reviews,
  pras_private.native_payroll_review_lines from public,anon,authenticated;

create function pras_private.native_payroll_manager_candidates(p_company uuid,p_department bigint,p_creator uuid)
returns setof uuid language sql stable set search_path='' as $$
  select distinct e.member
  from pras_private.central_effective e
  join budget_v2.members m on m.user_id=e.member and m.active and m.removed_at is null

  join pras_private.payment_company_departments d on d.company_id=p_company and d.department_id=p_department and d.active
  where e.company_id=p_company and e.portal='pras' and e.member<>p_creator
    and e.department_id=p_department::text
    and e.path=p_company::text||'/'||p_department::text||'/pras/manager/review';
$$;
revoke all on function pras_private.native_payroll_manager_candidates(uuid,bigint,uuid) from public,anon,authenticated;

create function pras_private.freeze_submitted_payroll_draft()
returns trigger language plpgsql set search_path='' as $$
begin
  if old.native_payment_kind='payroll' and exists (
     select from pras_private.native_payroll_reviews r where r.draft_id=old.id
       and r.status in ('pending_manager','pending_finance')) then
    raise exception 'Payroll is in review. Only a returned draft can be edited.' using errcode='42501';
  end if;
  return new;
end;
$$;
revoke all on function pras_private.freeze_submitted_payroll_draft() from public,anon,authenticated;
create trigger a_pras_freeze_payroll_draft before update of amount,due_date,origin_department_id,native_payment_kind,
  native_company_id,charged_department_id,project_id,purpose,beneficiary_id,bank_account_id,payment_method,deleted_at
  on pras_private.payment_drafts for each row execute function pras_private.freeze_submitted_payroll_draft();

create function public.budget_v2_pras_submit_native_payroll_review(p_id uuid,p_version integer)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  d pras_private.payment_drafts%rowtype;
  last_review pras_private.native_payroll_reviews%rowtype;
  line record;
  managers uuid[];
  choices jsonb:='[]'::jsonb;
  next_attempt integer;
  total numeric;
  n integer;
  ref text;
  year_value integer:=extract(year from now() at time zone 'Asia/Riyadh');
  next_number bigint;
  company_code text;
  filing_action text;
  month_period date;
begin
  if p_id is null or p_version is null or p_version<1
    or not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then
    raise exception 'Verified payroll draft access is required' using errcode='42501';
  end if;
  -- Same lock order as the owner draft saver and the review action.
  perform pg_advisory_xact_lock(hashtextextended(p_id::text,0));
  select * into d from pras_private.payment_drafts where id=p_id and created_by=auth.uid()
    and native_payment_kind='payroll' and deleted_at is null for update;
  if not found then raise exception 'Payroll draft unavailable' using errcode='42501'; end if;
  select * into last_review from pras_private.native_payroll_reviews where draft_id=p_id
    order by attempt desc limit 1 for update;
  filing_action:=case when last_review.draft_id is null or last_review.attempt=1 and
      last_review.submitted_from_version=p_version and last_review.status<>'returned' then 'add' else 'edit' end;
  if not pras_private.native_payroll_draft_scope(p_id,d.native_company_id,d.origin_department_id,filing_action) then
    raise exception 'Filing this payroll draft is outside your permission' using errcode='42501';
  end if;
  if last_review.status in ('pending_manager','pending_finance') and last_review.submitted_from_version=p_version
    and d.version=p_version+1 then
    return jsonb_build_object('reference',last_review.reference,'attempt',last_review.attempt,'status',last_review.status);
  end if;
  if d.version is distinct from p_version or (last_review.draft_id is not null and last_review.status<>'returned') then
    raise exception 'This payroll draft changed. Reopen it.' using errcode='P0001';
  end if;
  select count(*),coalesce(sum(a.amount_sar),0) into n,total
    from pras_private.payroll_draft_allocations a where a.draft_id=p_id;
  if n not between 1 and 75 or total<>d.amount or d.currency<>'SAR' then
    raise exception 'Payroll department allocations must equal the exact SAR draft total' using errcode='22023';
  end if;
  month_period:=date_trunc('month',d.due_date::timestamp)::date;
  perform pras_private.require_open_fiscal_date(d.native_company_id,month_period);
  for line in select a.department_id,a.amount_sar from pras_private.payroll_draft_allocations a
      where a.draft_id=p_id order by a.department_id
  loop
    select array_agg(x) into managers from pras_private.native_payroll_manager_candidates(
      d.native_company_id,line.department_id,d.created_by) x;
    if cardinality(managers) is distinct from 1 then
      raise exception 'Assign exactly one independent Payroll reviewer to each charged department' using errcode='22023';
    end if;
    choices:=choices||jsonb_build_array(jsonb_build_object('department_id',line.department_id,
      'amount_sar',line.amount_sar,'manager_id',managers[1]));
  end loop;
  ref:=last_review.reference;
  next_attempt:=coalesce(last_review.attempt,0)+1;
  if ref is null then
    select code into strict company_code from pras_private.companies where id=d.native_company_id;
    insert into pras_private.native_payroll_review_numbers as seq(company_id,calendar_year,last_number)
    values(d.native_company_id,year_value,1) on conflict(company_id,calendar_year)
      do update set last_number=seq.last_number+1 returning last_number into next_number;
    ref:=company_code||'-PRL-'||year_value||'-'||lpad(next_number::text,greatest(6,length(next_number::text)),'0');
  end if;
  insert into pras_private.native_payroll_reviews(
    draft_id,attempt,company_id,origin_department_id,created_by,reference,period,total_sar,submitted_from_version)
  values(p_id,next_attempt,d.native_company_id,d.origin_department_id,d.created_by,ref,month_period,total,p_version);
  insert into pras_private.native_payroll_review_lines(draft_id,attempt,company_id,department_id,amount_sar,manager_id)
    select p_id,next_attempt,d.native_company_id,x.department_id,x.amount_sar,x.manager_id
    from jsonb_to_recordset(choices) as x(department_id bigint,amount_sar numeric,manager_id uuid);
  update pras_private.payment_drafts set version=version+1,updated_at=clock_timestamp() where id=p_id;
  return jsonb_build_object('reference',ref,'attempt',next_attempt,'status','pending_manager');
end;
$$;
revoke all on function public.budget_v2_pras_submit_native_payroll_review(uuid,integer) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_submit_native_payroll_review(uuid,integer) to authenticated;

-- Directory is limited to the verified manager's current native permissions.
-- It discloses scope labels, never counts or a cross-department payroll summary.
create function public.budget_v2_pras_native_payroll_manager_scopes()
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then
    raise exception 'Verified Payments access is required' using errcode='42501';
  end if;
  return coalesce((
    select jsonb_agg(to_jsonb(q) order by q.company_name,q.department_name,q.department_id)
    from (
      select distinct a.company_id,c.name as company_name,a.department_id::text,d.name as department_name
      from pras_private.payment_company_departments a
      join pras_private.companies c on c.id=a.company_id
      join pras_private.departments d on d.id=a.department_id
      join pras_private.central_effective e on e.company_id=a.company_id and e.member=auth.uid()
        and e.portal='pras' and e.department_id=a.department_id::text
        and e.path=a.company_id::text||'/'||a.department_id::text||'/pras/manager/review'
      join budget_v2.members m on m.user_id=e.member and m.active and m.removed_at is null

      where a.active
    ) q
  ),'[]'::jsonb);
end;
$$;
revoke all on function public.budget_v2_pras_native_payroll_manager_scopes() from public,anon,authenticated;
grant execute on function public.budget_v2_pras_native_payroll_manager_scopes() to authenticated;

create function public.budget_v2_pras_native_payroll_manager_queue(p_company uuid,p_department bigint,p_page integer default 0)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok()
    or p_page is null or p_page not between 0 and 100000 then
    raise exception 'Verified Payments access and a valid page are required' using errcode='42501';
  end if;
  return coalesce((
    select jsonb_agg(to_jsonb(q) order by q.submitted_at,q.id) from (
      select l.draft_id as id,l.attempt,l.version,r.reference,l.department_id::text,d.name as department,
        l.amount_sar::text,'SAR'::text as currency,r.period,r.submitted_at,
        pras_private.native_payment_budget_advisory(l.company_id,l.department_id,null,'payroll',
          r.period,l.draft_id,l.amount_sar) as budget_advisory
      from pras_private.native_payroll_review_lines l
      join pras_private.native_payroll_reviews r using(draft_id,attempt,company_id)
      join pras_private.departments d on d.id=l.department_id
      where l.company_id=p_company and l.department_id=p_department and l.manager_id=auth.uid()
        and l.status='pending' and r.status='pending_manager'
        and exists(select from pras_private.native_payroll_manager_candidates(l.company_id,l.department_id,r.created_by) m
          where m=auth.uid())
      order by r.submitted_at,l.draft_id limit 26 offset p_page*25
    ) q
  ),'[]'::jsonb);
end;
$$;
revoke all on function public.budget_v2_pras_native_payroll_manager_queue(uuid,bigint,integer) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_native_payroll_manager_queue(uuid,bigint,integer) to authenticated;

create function public.budget_v2_pras_decide_native_payroll_review(
  p_id uuid,p_attempt integer,p_department bigint,p_version integer,p_approved boolean,p_note text default null
) returns text language plpgsql security definer set search_path='' as $$
declare
  r pras_private.native_payroll_reviews%rowtype;
  l pras_private.native_payroll_review_lines%rowtype;
  reason text:=nullif(btrim(p_note),'');
  outcome text;
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then
    raise exception 'Verified Payments access is required' using errcode='42501';
  end if;
  if p_id is null or p_attempt is null or p_attempt<1 or p_department is null or p_version is null or p_version<1
    or p_approved is null or (p_approved and reason is not null)
    or (not p_approved and (reason is null or length(reason)>1000)) then
    raise exception 'Choose Approve or provide a return reason of at most 1,000 characters' using errcode='22023';
  end if;
  perform pg_advisory_xact_lock(hashtextextended(p_id::text,0));
  select * into r from pras_private.native_payroll_reviews where draft_id=p_id and attempt=p_attempt for update;
  select * into l from pras_private.native_payroll_review_lines
    where draft_id=p_id and attempt=p_attempt and department_id=p_department for update;
  if r.draft_id is null or l.manager_id is distinct from auth.uid()
    or not exists(select from pras_private.native_payroll_manager_candidates(r.company_id,p_department,r.created_by) m
      where m=auth.uid()) then
    raise exception 'Only this department’s assigned independent manager may review its payroll amount' using errcode='42501';
  end if;
  if exists(select from pras_private.native_payroll_reviews x where x.draft_id=p_id and x.attempt>p_attempt) then
    raise exception 'This payroll review was superseded. Refresh the queue.' using errcode='P0001';
  end if;
  if l.version=p_version+1 and
     ((p_approved and l.status='approved' and r.status<>'returned') or
      (not p_approved and l.status='returned' and r.status='returned' and l.return_note=reason)) then
    return case when p_approved then 'approved' else 'returned' end; -- never discloses other departments' decisions
  end if;
  if r.status<>'pending_manager' or l.status<>'pending' or l.version<>p_version then
    raise exception 'This payroll review changed. Refresh the queue.' using errcode='P0001';
  end if;
  if p_approved then perform pras_private.require_open_fiscal_date(r.company_id,r.period); end if;
  outcome:=case when p_approved then 'approved' else 'returned' end;
  update pras_private.native_payroll_review_lines set status=outcome,version=version+1,
    decided_at=clock_timestamp(),decided_by=auth.uid(),return_note=reason
    where draft_id=p_id and attempt=p_attempt and department_id=p_department;
  if not p_approved then
    update pras_private.native_payroll_review_lines set status='cancelled',version=version+1,
      decided_at=clock_timestamp(),decided_by=auth.uid()
      where draft_id=p_id and attempt=p_attempt and status='pending';
    update pras_private.native_payroll_reviews set status='returned',closed_at=clock_timestamp()
      where draft_id=p_id and attempt=p_attempt;
    update pras_private.payment_drafts set version=version+1,updated_at=clock_timestamp() where id=p_id;
  elsif not exists(select from pras_private.native_payroll_review_lines x where x.draft_id=p_id
       and x.attempt=p_attempt and x.status<>'approved') then
    update pras_private.native_payroll_reviews set status='pending_finance',closed_at=clock_timestamp()
      where draft_id=p_id and attempt=p_attempt;
  end if;
  return outcome;
end;
$$;
revoke all on function public.budget_v2_pras_decide_native_payroll_review(uuid,integer,bigint,integer,boolean,text)
  from public,anon,authenticated;
grant execute on function public.budget_v2_pras_decide_native_payroll_review(uuid,integer,bigint,integer,boolean,text)
  to authenticated;

-- Owner-only workspace keeps draft/retry and review states separate.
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
        coalesce(pr.status,s.status,'draft') as request_status,coalesce(pr.reference,s.reference) as request_reference,
        case when pr.status='returned' then (
          select l.return_note from pras_private.native_payroll_review_lines l
          where l.draft_id=pr.draft_id and l.attempt=pr.attempt and l.status='returned'
        ) else s.review_note end as request_note,
        d.native_payment_kind='payroll' and (pr.status is null or pr.status='returned') and
          pras_private.native_payroll_draft_scope(d.id,d.native_company_id,d.origin_department_id,
            case when pr.status is null then 'add' else 'edit' end) as can_submit_payroll,
        s.executive_approval_required,s.fx_total_sar::text,s.covered_liquidity_sar::text,
        e.executed_on,e.payment_reference as execution_reference,e.amount_sar::text as paid_sar,
        pras_private.payment_document_access(d.id) is not null as can_view_documents,
        s.status='paid' as can_view_proof,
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
        select r.draft_id,r.attempt,r.status,r.reference from pras_private.native_payroll_reviews r
        where r.draft_id=d.id and d.native_payment_kind='payroll' order by r.attempt desc limit 1
      ) pr on true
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
