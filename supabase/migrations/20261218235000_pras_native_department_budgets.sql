-- Native PRAS financial dimensions. This migration declares independent
-- company departments, projects, duties and budget entries; it does not backfill
-- them, delete history or change how an existing payment is executed.
create table pras_private.payment_company_departments (
  company_id uuid references pras_private.companies(id),
  department_id bigint references pras_private.departments(id),
  active boolean not null default true,
  primary key(company_id,department_id)
);
create table pras_private.payment_company_projects (
  company_id uuid not null,
  department_id bigint not null,
  project_id bigint references pras_private.projects(id),
  primary key(company_id,project_id),
  unique(company_id,department_id,project_id),
  foreign key(company_id,department_id)
    references pras_private.payment_company_departments(company_id,department_id)
);

-- Only an explicit filing grant for this employee, originating department and
-- charge destination can cross department boundaries. No read/review grant.
create table pras_private.payment_filing_delegations (
  id bigint generated always as identity primary key,
  member uuid not null references budget_v2.members(user_id),
  company_id uuid not null,
  origin_department_id bigint not null,
  charged_department_id bigint not null,
  project_id bigint,
  foreign key(company_id,origin_department_id)
    references pras_private.payment_company_departments(company_id,department_id),
  foreign key(company_id,charged_department_id)
    references pras_private.payment_company_departments(company_id,department_id),
  foreign key(company_id,charged_department_id,project_id)
    references pras_private.payment_company_projects(company_id,department_id,project_id),
  check(origin_department_id<>charged_department_id)
);
create unique index pras_department_filing_grant_uq
  on pras_private.payment_filing_delegations(member,company_id,origin_department_id,charged_department_id)
  where project_id is null;
create unique index pras_project_filing_grant_uq
  on pras_private.payment_filing_delegations(member,company_id,origin_department_id,charged_department_id,project_id)
  where project_id is not null;

create table pras_private.department_payment_budgets (
  id uuid primary key default gen_random_uuid(),
  company_id uuid not null,
  department_id bigint not null,
  project_id bigint,
  kind text not null check(kind in ('operating','payroll')),
  period date not null check(isfinite(period) and extract(day from period)=1),
  approved_sar numeric(14,2) check(approved_sar>=0 and approved_sar<1000000000000),
  approved_reference text,
  foreign key(company_id,department_id)
    references pras_private.payment_company_departments(company_id,department_id),
  foreign key(company_id,department_id,project_id)
    references pras_private.payment_company_projects(company_id,department_id,project_id),
  check(kind<>'payroll' or project_id is null),
  check((approved_sar is null and approved_reference is null) or
        (approved_sar is not null and approved_reference is not null and length(btrim(approved_reference)) between 1 and 150))
);
create unique index pras_native_department_budgets_uq
  on pras_private.department_payment_budgets(company_id,department_id,kind,period) where project_id is null;
create unique index pras_native_project_budgets_uq
  on pras_private.department_payment_budgets(company_id,project_id,period) where project_id is not null;

-- Exposure belongs to the concrete budget line for its department/project.
-- One row per request and budget line, later transitions update the same row.
-- Caller must establish request ownership, fiscal state and authorization before
-- inserting/updating allocations. No public writer is installed here.
create table pras_private.department_payment_budget_allocations (
  request_id uuid not null,
  budget_id uuid references pras_private.department_payment_budgets(id),
  amount_sar numeric(14,2) not null check(amount_sar>0 and amount_sar<1000000000000),
  state text not null check(state in ('reserved','released','posted')),
  primary key(request_id,budget_id)
);
create index pras_native_budget_exposure_idx
  on pras_private.department_payment_budget_allocations(budget_id,state);

alter table pras_private.payment_company_departments enable row level security;
alter table pras_private.payment_company_projects enable row level security;
alter table pras_private.payment_filing_delegations enable row level security;
alter table pras_private.department_payment_budgets enable row level security;
alter table pras_private.department_payment_budget_allocations enable row level security;
revoke all on pras_private.payment_company_departments,pras_private.payment_company_projects,
  pras_private.payment_filing_delegations,pras_private.department_payment_budgets,
  pras_private.department_payment_budget_allocations from public,anon,authenticated;

create function pras_private.may_file_department_payment(
  p_company uuid,p_origin bigint,p_department bigint,p_project bigint,p_action text
) returns boolean language sql stable set search_path='' as $$
  select coalesce(p_action in ('add','edit') and public.budget_v2_pras_access() and pras_private.review_mfa_ok()
    and exists (
      select from budget_v2.members m
      join pras_private.payment_company_departments origin on origin.company_id=p_company
        and origin.department_id=p_origin and origin.active
      join pras_private.payment_company_departments target on target.company_id=p_company
        and target.department_id=p_department and target.active
      join pras_private.central_effective e on e.member=m.user_id and e.company_id=p_company
        and e.department_id=p_origin::text and e.portal='pras'
        and e.path=p_company::text||'/'||p_origin::text||'/pras/creator/'||p_action
      where m.user_id=auth.uid() and m.active and m.removed_at is null
        and (p_project is null or exists (
          select from pras_private.payment_company_projects a join pras_private.projects p on p.id=a.project_id
          where a.company_id=p_company and a.department_id=p_department and a.project_id=p_project
            and p.status in ('planned','active')
        ))
        and (p_origin=p_department or exists (
          select from pras_private.payment_filing_delegations g
          where g.member=m.user_id and g.company_id=p_company and g.origin_department_id=p_origin
            and g.charged_department_id=p_department and g.project_id is not distinct from p_project
        ))
    ),false);
$$;
revoke all on function pras_private.may_file_department_payment(uuid,bigint,bigint,bigint,text)
  from public,anon,authenticated;

-- Excludes the request's own reservation so seeing the warning repeatedly
-- cannot double-count it. No caller can use it as a generic exposed lookup.
create function pras_private.native_payment_budget_advisory(
  p_company uuid,p_department bigint,p_project bigint,p_kind text,p_period date,p_request uuid,p_amount_sar numeric
) returns jsonb language sql stable set search_path='' as $$
  select case when matched.approved_sar is null then
    jsonb_build_object('state','missing_budget','available_sar',null,'shortfall_sar',null)
    else jsonb_build_object('state',case when p_amount_sar>matched.available then 'over_budget' else 'within_budget' end,
      'available_sar',matched.available::text,'shortfall_sar',greatest(0,p_amount_sar-matched.available)::text)
    end
  from (select 1) anchor
  left join lateral (
    select b.approved_sar,greatest(0,b.approved_sar-coalesce(sum(a.amount_sar),0)) as available
    from pras_private.department_payment_budgets b
    left join pras_private.department_payment_budget_allocations a on a.budget_id=b.id
      and a.state in ('posted','reserved')
      and not(a.request_id is not distinct from p_request and a.state='reserved')
    where b.company_id=p_company and b.department_id=p_department and b.project_id is not distinct from p_project
      and b.kind=p_kind and b.period=p_period
    group by b.id
  ) matched on true
  where p_amount_sar>0 and p_amount_sar<1000000000000;
$$;
revoke all on function pras_private.native_payment_budget_advisory(uuid,bigint,bigint,text,date,uuid,numeric)
  from public,anon,authenticated;

-- Explicit scoped directory for the creator UI. Same filing predicate as a
-- future save path; no documents, other creators' requests, budgets or amounts.
create function public.budget_v2_pras_native_filing_choices(p_company uuid,p_origin bigint)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then
    raise exception 'Verified Payments access is required' using errcode='42501';
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'department_id',q.department_id::text,'department_name',q.name,'can_add_without_project',q.can_operating,
      'projects',q.projects) order by q.name,q.department_id)
    from (
      select t.department_id,d.name,
        pras_private.may_file_department_payment(p_company,p_origin,t.department_id,null,'add') as can_operating,
        coalesce((
          select jsonb_agg(jsonb_build_object('id',x.project_id::text,'name',p.name) order by p.name,x.project_id)
          from pras_private.payment_company_projects x
          join pras_private.projects p on p.id=x.project_id
          where x.company_id=t.company_id and x.department_id=t.department_id
            and pras_private.may_file_department_payment(p_company,p_origin,t.department_id,x.project_id,'add')
        ),'[]'::jsonb) as projects
      from pras_private.payment_company_departments t join pras_private.departments d on d.id=t.department_id
      where t.company_id=p_company and t.active
    ) q where q.can_operating or jsonb_array_length(q.projects)>0
  ),'[]'::jsonb);
end;
$$;
revoke all on function public.budget_v2_pras_native_filing_choices(uuid,bigint) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_native_filing_choices(uuid,bigint) to authenticated;
