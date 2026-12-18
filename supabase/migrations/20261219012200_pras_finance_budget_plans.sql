begin;

-- No role changes and no fallback to company-wide or legacy administrator rights.
create function pras_private.native_budget_finance_departments(p_company uuid)
returns table(company_id uuid, department_id bigint)
language sql stable set search_path='' as $$
 select distinct a.company_id,a.department_id
 from pras_private.payment_company_departments a
 join pras_private.central_effective e on e.company_id=a.company_id
   and e.department_id=a.department_id::text and e.member=auth.uid() and e.portal='pras'
   and e.path=a.company_id::text||'/'||a.department_id::text||'/pras/finance/approve'
 where a.active and (p_company is null or a.company_id=p_company)
   and exists(select from budget_v2.members m where m.user_id=auth.uid()
     and m.active and m.removed_at is null and not m.system_admin)
   and public.budget_v2_pras_access() and pras_private.review_mfa_ok()
$$;
revoke all on function pras_private.native_budget_finance_departments(uuid) from public,anon,authenticated;

create function pras_private.require_native_budget_finance(p_company uuid,p_department bigint)
returns void language plpgsql stable set search_path='' as $$
begin
  if p_company is null or not exists (
    select from pras_private.native_budget_finance_departments(p_company) f
    where p_department is null or f.department_id=p_department
  ) then
    raise exception 'Verified Finance approval access for this PRAS scope is required' using errcode='42501';
  end if;
end
$$;
revoke all on function pras_private.require_native_budget_finance(uuid,bigint) from public,anon,authenticated;

create function public.budget_v2_pras_native_budget_companies()
returns jsonb language sql stable security definer set search_path='' as $$
 select coalesce(jsonb_agg(jsonb_build_object('id',c.id::text,'name',c.name) order by c.name,c.id),'[]'::jsonb)
 from pras_private.companies c
 where exists(select from pras_private.native_budget_finance_departments(null) f where f.company_id=c.id)
$$;
revoke all on function public.budget_v2_pras_native_budget_companies() from public,anon,authenticated;
grant execute on function public.budget_v2_pras_native_budget_companies() to authenticated;

-- Replace the public #110 admin wrappers in place (same OIDs, owners and ACLs).
-- Historical private admin bodies stay inaccessible through PostgREST.
create or replace function public.budget_v2_pras_native_budget_directory(p_company uuid)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  perform pras_private.require_native_budget_finance(p_company,null);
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
  where a.company_id=p_company and a.active and exists(
    select from pras_private.native_budget_finance_departments(p_company) f where f.department_id=a.department_id)),'[]');
end;
$$;

create or replace function public.budget_v2_pras_native_budget_plan(
  p_company uuid,p_department bigint,p_project bigint,p_kind text,p_period date
) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
  item pras_private.department_payment_budgets%rowtype;
  booked numeric;
  held numeric;
begin
  if p_department is null then raise exception 'Finance department required' using errcode='42501'; end if;
  perform pras_private.require_native_budget_finance(p_company,p_department);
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

create or replace function public.budget_v2_pras_save_native_budget_plan(
  p_company uuid,p_department bigint,p_project bigint,p_kind text,p_period date,
  p_limit numeric,p_source text,p_version integer
) returns integer language plpgsql security definer set search_path='' as $$
declare
  item pras_private.department_payment_budgets%rowtype;
  approved_note text:=btrim(coalesce(p_source,''));
  new_version integer;
begin
  if p_department is null then raise exception 'Finance department required' using errcode='42501'; end if;
  perform pras_private.require_native_budget_finance(p_company,p_department);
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

commit;
