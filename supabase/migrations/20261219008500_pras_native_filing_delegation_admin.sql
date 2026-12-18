-- A delegation permits creating the employee's own payment request for one
-- target in the same company. Central roles, review rights and reads do not change.
create table pras_private.native_filing_delegation_events (
  id bigint generated always as identity primary key,
  delegation_id bigint not null,
  member uuid not null references budget_v2.members(user_id),
  company_id uuid not null,
  origin_department_id bigint not null,
  charged_department_id bigint not null,
  project_id bigint,
  operation text not null check(operation in ('granted','revoked')),
  actor_id uuid not null,
  recorded_at timestamptz not null default clock_timestamp(),
  unique(delegation_id,operation),
  foreign key(company_id,origin_department_id) references pras_private.payment_company_departments(company_id,department_id),
  foreign key(company_id,charged_department_id) references pras_private.payment_company_departments(company_id,department_id),
  foreign key(company_id,charged_department_id,project_id) references pras_private.payment_company_projects(company_id,department_id,project_id)
);
alter table pras_private.native_filing_delegation_events enable row level security;
revoke all on table pras_private.native_filing_delegation_events from public,anon,authenticated;

create function pras_private.native_filing_delegate_eligible(p_company uuid,p_origin bigint,p_member uuid)
returns boolean language sql stable set search_path='' as $$
  select exists(
    select from budget_v2.members m
    join pras_private.payment_company_departments d on d.company_id=p_company and d.department_id=p_origin and d.active
    join pras_private.central_effective e on e.member=m.user_id and e.company_id=d.company_id
      and e.department_id=d.department_id::text and e.portal='pras'
      and e.path=d.company_id::text||'/'||d.department_id::text||'/pras/creator/add'
    where m.user_id=p_member and m.active and not m.system_admin and m.removed_at is null
  );
$$;
revoke all on function pras_private.native_filing_delegate_eligible(uuid,bigint,uuid) from public,anon,authenticated;

create function public.budget_v2_pras_native_filing_delegation_directory(p_company uuid)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  perform pras_private.require_admin();
  if not exists(select from pras_private.companies c where c.id=p_company) then
    raise exception 'Choose an available company' using errcode='22023';
  end if;
  return jsonb_build_object(
    'departments',coalesce((
      select jsonb_agg(jsonb_build_object(
        'id',d.id::text,'name',d.name,
        'employees',coalesce((
          select jsonb_agg(jsonb_build_object('id',q.user_id,'name',q.display_name) order by q.display_name,q.user_id)
          from (
            select distinct m.user_id,m.display_name
            from pras_private.central_effective e join budget_v2.members m on m.user_id=e.member
            where e.company_id=p_company and e.department_id=d.id::text and e.portal='pras'
              and e.path=p_company::text||'/'||d.id::text||'/pras/creator/add'
              and pras_private.native_filing_delegate_eligible(p_company,d.id,m.user_id)
          ) q),'[]'),
        'projects',coalesce((
          select jsonb_agg(jsonb_build_object('id',p.id::text,'name',p.name) order by p.name,p.id)
          from pras_private.payment_company_projects x join pras_private.projects p on p.id=x.project_id
          where x.company_id=p_company and x.department_id=d.id and p.status in ('planned','active')),'[]')
      ) order by d.name,d.id)
      from pras_private.payment_company_departments x join pras_private.departments d on d.id=x.department_id
      where x.company_id=p_company and x.active),'[]'),
    'delegations',coalesce((
      select jsonb_agg(jsonb_build_object(
        'id',g.id::text,'member',g.member,'name',m.display_name,
        'origin_id',g.origin_department_id::text,'origin',src.name,
        'department_id',g.charged_department_id::text,'department',dst.name,
        'project_id',g.project_id::text,'project',p.name,
        'eligible',pras_private.native_filing_delegate_eligible(p_company,g.origin_department_id,g.member)
          and x.active and (g.project_id is null or p.status in ('planned','active'))
      ) order by m.display_name,src.name,dst.name,p.name,g.id)
      from pras_private.payment_filing_delegations g
      join budget_v2.members m on m.user_id=g.member
      join pras_private.departments src on src.id=g.origin_department_id
      join pras_private.departments dst on dst.id=g.charged_department_id
      join pras_private.payment_company_departments x on x.company_id=g.company_id and x.department_id=g.charged_department_id
      left join pras_private.projects p on p.id=g.project_id
      where g.company_id=p_company),'[]'));
end;
$$;

create function public.budget_v2_pras_set_native_filing_delegation(
  p_company uuid,p_member uuid,p_origin bigint,p_department bigint,p_project bigint,p_action text,p_expected_id bigint
) returns text language plpgsql security definer set search_path='' as $$
declare
  old_id bigint;
  changes bigint;
  verb text;
begin
  perform pras_private.require_admin();
  if not pras_private.recent_review_totp() then
    raise exception 'Sign in again before changing filing authority' using errcode='42501';
  end if;
  if p_company is null or p_member is null or p_origin is null or p_department is null or p_origin=p_department
    or p_action is null or p_action not in ('grant','revoke')
    or (p_expected_id is not null) is distinct from (p_action='revoke') then
    raise exception 'Choose an employee, a different department and an exact filing action' using errcode='22023';
  end if;
  -- Serialize concurrent changes to exactly this tuple. The id is also an
  -- optimistic version: after re-grant, an old revoke cannot remove the new row.
  perform pg_advisory_xact_lock(hashtextextended('native-filing-delegation/'||p_company||'/'||p_member||'/'||
    p_origin||'/'||p_department||'/'||coalesce(p_project::text,'-'),0));
  select g.id into old_id from pras_private.payment_filing_delegations g
    where g.company_id=p_company and g.member=p_member and g.origin_department_id=p_origin
      and g.charged_department_id=p_department and g.project_id is not distinct from p_project for update;
  if old_id is distinct from p_expected_id then
    raise exception 'Filing authority changed. Reload before saving.' using errcode='P0001';
  end if;
  if p_action='grant' then
    if not pras_private.native_filing_delegate_eligible(p_company,p_origin,p_member) then
      raise exception 'The employee needs existing PRAS creator access in the originating department' using errcode='42501';
    end if;
    if not exists(select from pras_private.payment_company_departments d
        where d.company_id=p_company and d.department_id=p_department and d.active)
      or (p_project is not null and not exists(select from pras_private.payment_company_projects l
        join pras_private.projects p on p.id=l.project_id and p.status in ('planned','active')
        where l.company_id=p_company and l.department_id=p_department and l.project_id=p_project)) then
      raise exception 'Choose a department or eligible project in the selected company' using errcode='22023';
    end if;
    insert into pras_private.payment_filing_delegations(member,company_id,origin_department_id,charged_department_id,project_id)
    values(p_member,p_company,p_origin,p_department,p_project) returning id into changes;
    verb:='granted';
  else
    -- Expired or disabled employees can still have an old delegation revoked.
    delete from pras_private.payment_filing_delegations where id=old_id returning id into changes;
    verb:='revoked';
  end if;
  insert into pras_private.native_filing_delegation_events(
    delegation_id,member,company_id,origin_department_id,charged_department_id,project_id,operation,actor_id)
  values(changes,p_member,p_company,p_origin,p_department,p_project,verb,auth.uid());
  return changes::text;
end;
$$;
revoke all on function public.budget_v2_pras_native_filing_delegation_directory(uuid),
  public.budget_v2_pras_set_native_filing_delegation(uuid,uuid,bigint,bigint,bigint,text,bigint) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_native_filing_delegation_directory(uuid),
  public.budget_v2_pras_set_native_filing_delegation(uuid,uuid,bigint,bigint,bigint,text,bigint) to authenticated;
