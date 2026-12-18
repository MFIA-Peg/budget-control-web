-- Native PRAS department/project budget administration. No data migration or
-- automatic department/project setup; no dependencies on the legacy budget layer.
alter table pras_private.department_payment_budgets
  add column approval_version integer not null default 0 check (approval_version>=0);

create table pras_private.native_payment_budget_approval_events (
  id bigint generated always as identity primary key,
  budget_id uuid not null references pras_private.department_payment_budgets(id),
  approval_version integer not null,
  previous_approved_sar numeric(14,2),
  approved_sar numeric(14,2) not null,
  previous_reference text,
  approved_reference text not null,
  actor_id uuid not null,
  approved_at timestamptz not null default clock_timestamp(),
  unique(budget_id,approval_version)
);
alter table pras_private.native_payment_budget_approval_events enable row level security;
revoke all on table pras_private.native_payment_budget_approval_events from public,anon,authenticated;

create function pras_private.require_native_budget_scope(
  p_company uuid,p_department bigint,p_project bigint,p_kind text,p_period date
) returns void language plpgsql stable set search_path='' as $$
begin
  if p_period is null or not isfinite(p_period) or extract(day from p_period)<>1
    or extract(year from p_period) not between 2000 and 9999 or p_kind is null
    or p_kind not in ('operating','payroll') or (p_kind='payroll' and p_project is not null) then
    raise exception 'Choose a valid month and budget category; payroll cannot be charged to a project' using errcode='22023';
  end if;
  if not exists(select from pras_private.payment_company_departments a
    where a.company_id=p_company and a.department_id=p_department and a.active)
    or (p_project is not null and not exists(select from pras_private.payment_company_projects l
      join pras_private.projects p on p.id=l.project_id and p.status in ('planned','active')
      where l.company_id=p_company and l.department_id=p_department and l.project_id=p_project)) then
    raise exception 'Choose an active native PRAS department and project for the selected company' using errcode='22023';
  end if;
end;
$$;
revoke all on function pras_private.require_native_budget_scope(uuid,bigint,bigint,text,date) from public,anon,authenticated;

create function public.budget_v2_pras_native_budget_directory(p_company uuid)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  perform pras_private.require_admin();
  if not exists(select from pras_private.companies c where c.id=p_company) then
    raise exception 'Select an available company' using errcode='22023';
  end if;
  return coalesce((select jsonb_agg(jsonb_build_object(
    'id',d.id::text,'name',d.name,'projects',coalesce((select jsonb_agg(jsonb_build_object('id',p.id::text,'name',p.name) order by p.name,p.id)
      from pras_private.payment_company_projects l
      join pras_private.projects p on p.id=l.project_id and p.status in ('planned','active')
      where l.company_id=a.company_id and l.department_id=a.department_id),'[]'))
    order by d.name,d.id)
  from pras_private.payment_company_departments a
  join pras_private.departments d on d.id=a.department_id
  where a.company_id=p_company and a.active),'[]');
end;
$$;

create function public.budget_v2_pras_native_budget_plan(
  p_company uuid,p_department bigint,p_project bigint,p_kind text,p_period date
) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
  item pras_private.department_payment_budgets%rowtype;
  booked numeric;
  held numeric;
begin
  perform pras_private.require_admin();
  perform pras_private.require_native_budget_scope(p_company,p_department,p_project,p_kind,p_period);
  select * into item from pras_private.department_payment_budgets b
    where b.company_id=p_company and b.department_id=p_department and b.project_id is not distinct from p_project
      and b.kind=p_kind and b.period=p_period;
  select coalesce(sum(a.amount_sar) filter(where a.state='posted'),0),
    coalesce(sum(a.amount_sar) filter(where a.state='reserved'),0) into booked,held
    from pras_private.department_payment_budget_allocations a where a.budget_id=item.id;
  return jsonb_build_object('state',case when item.approved_sar is null then 'missing_budget' else 'approved' end,
    'approved_sar',item.approved_sar::text,'approved_reference',item.approved_reference,
    'version',case when item.approved_sar is null then null else item.approval_version end,
    'spent_sar',booked::text,'reserved_sar',held::text,
    'available_sar',case when item.approved_sar is not null then greatest(0,item.approved_sar-booked-held)::text end,
    'shortfall_sar',case when item.approved_sar is not null then greatest(0,booked+held-item.approved_sar)::text end);
end;
$$;

create function public.budget_v2_pras_save_native_budget_plan(
  p_company uuid,p_department bigint,p_project bigint,p_kind text,p_period date,
  p_limit numeric,p_source text,p_version integer
) returns integer language plpgsql security definer set search_path='' as $$
declare
  item pras_private.department_payment_budgets%rowtype;
  approved_note text:=btrim(coalesce(p_source,''));
  new_version integer;
begin
  perform pras_private.require_admin();
  if not pras_private.recent_review_totp() then
    raise exception 'Sign in again before recording a payment budget' using errcode='42501';
  end if;
  perform pras_private.require_native_budget_scope(p_company,p_department,p_project,p_kind,p_period);
  if p_limit is null or not(p_limit>=0 and p_limit<1000000000000) or p_limit<>round(p_limit,2)
    or length(approved_note) not between 1 and 150 or approved_note ~ '[[:cntrl:]]' then
    raise exception 'Enter a SAR limit with at most two decimals and an approved budget reference' using errcode='22023';
  end if;
  -- The same line may already exist with an unknown limit because requests
  -- can accrue before approval. Only the plan fields and its own version change.
  insert into pras_private.department_payment_budgets(company_id,department_id,project_id,kind,period)
    values(p_company,p_department,p_project,p_kind,p_period) on conflict do nothing;
  select * into strict item from pras_private.department_payment_budgets b
    where b.company_id=p_company and b.department_id=p_department and b.project_id is not distinct from p_project
      and b.kind=p_kind and b.period=p_period for update;
  if (case when item.approved_sar is null then null else item.approval_version end) is distinct from p_version then
    raise exception 'Another user changed this budget. Reload the latest plan before saving.' using errcode='P0001';
  end if;
  if item.approved_sar=p_limit and item.approved_reference=approved_note then return item.approval_version; end if;
  update pras_private.department_payment_budgets set
    approved_sar=p_limit,approved_reference=approved_note,approval_version=approval_version+1
    where id=item.id returning approval_version into new_version;
  insert into pras_private.native_payment_budget_approval_events(
    budget_id,approval_version,previous_approved_sar,approved_sar,previous_reference,approved_reference,actor_id)
  values(item.id,new_version,item.approved_sar,p_limit,item.approved_reference,approved_note,auth.uid());
  return new_version;
end;
$$;
revoke all on function public.budget_v2_pras_native_budget_directory(uuid),
  public.budget_v2_pras_native_budget_plan(uuid,bigint,bigint,text,date),
  public.budget_v2_pras_save_native_budget_plan(uuid,bigint,bigint,text,date,numeric,text,integer) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_native_budget_directory(uuid),
  public.budget_v2_pras_native_budget_plan(uuid,bigint,bigint,text,date),
  public.budget_v2_pras_save_native_budget_plan(uuid,bigint,bigint,text,date,numeric,text,integer) to authenticated;
