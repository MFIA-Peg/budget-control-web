-- Explicit organization setup only. Never delete historical links or grant users
-- access to departments/projects as a side effect of configuration.
create table pras_private.native_payment_organization_events (
  id bigint generated always as identity primary key,
  company_id uuid not null references pras_private.companies(id),
  department_id bigint not null references pras_private.departments(id),
  project_id bigint references pras_private.projects(id),
  action text not null check(action in ('department_added','department_reactivated','project_added')),
  actor_id uuid not null,
  recorded_at timestamptz not null default clock_timestamp(),
  check((action='project_added')=(project_id is not null))
);
alter table pras_private.native_payment_organization_events enable row level security;
revoke all on table pras_private.native_payment_organization_events from public,anon,authenticated;

create function public.budget_v2_pras_native_organization_directory(p_company uuid)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  perform pras_private.require_admin();
  if not exists(select from pras_private.companies c where c.id=p_company) then
    raise exception 'Select an available company' using errcode='22023';
  end if;
  return jsonb_build_object(
    'department_choices',coalesce((select jsonb_agg(jsonb_build_object('id',d.id::text,'name',d.name) order by d.name,d.id)
      from pras_private.departments d
      where not exists(select from pras_private.payment_company_departments x
        where x.company_id=p_company and x.department_id=d.id and x.active)),'[]'),
    'linked_departments',coalesce((select jsonb_agg(jsonb_build_object('id',d.id::text,'name',d.name,'active',x.active)
        order by d.name,d.id)
      from pras_private.payment_company_departments x join pras_private.departments d on d.id=x.department_id
      where x.company_id=p_company),'[]'),
    'linked_projects',coalesce((select jsonb_agg(jsonb_build_object('id',p.id::text,'name',p.name,
        'department_id',d.id::text,'department',d.name,'status',p.status,'department_active',x.active)
        order by d.name,p.name,p.id)
      from pras_private.payment_company_projects l
      join pras_private.payment_company_departments x on x.company_id=l.company_id and x.department_id=l.department_id
      join pras_private.departments d on d.id=x.department_id
      join pras_private.projects p on p.id=l.project_id
      where l.company_id=p_company),'[]'),
    'project_choices',coalesce((select jsonb_agg(jsonb_build_object('id',p.id::text,'name',p.name,
        'department_id',x.department_id::text) order by p.name,p.id,x.department_id)
      from pras_private.payment_company_departments x join pras_private.projects p on
        (p.department_id=x.department_id or exists(select from pras_private.project_departments pd
          where pd.project_id=p.id and pd.department_id=x.department_id))
      where x.company_id=p_company and x.active and p.status in ('planned','active')
        and not exists(select from pras_private.payment_company_projects l where l.project_id=p.id)),'[]'));
end;
$$;

create function public.budget_v2_pras_save_native_organization_membership(p_company uuid,p_department bigint,p_project bigint)
returns boolean language plpgsql security definer set search_path='' as $$
declare
  current_active boolean;
  previous pras_private.payment_company_projects%rowtype;
  event_name text;
begin
  perform pras_private.require_admin();
  if not pras_private.recent_review_totp() then
    raise exception 'Sign in again before changing PRAS organization setup' using errcode='42501';
  end if;
  perform 1 from pras_private.companies c where c.id=p_company for key share;
  if not found then raise exception 'Select an available company' using errcode='22023'; end if;
  perform 1 from pras_private.departments d where d.id=p_department for key share;
  if not found then raise exception 'Select an available department' using errcode='22023'; end if;

  if p_project is null then
    insert into pras_private.payment_company_departments(company_id,department_id)
      values(p_company,p_department) on conflict do nothing;
    if found then
      event_name:='department_added';
    else
      select x.active into strict current_active from pras_private.payment_company_departments x
        where x.company_id=p_company and x.department_id=p_department for update;
      if current_active then return false; end if;
      update pras_private.payment_company_departments x set active=true
        where x.company_id=p_company and x.department_id=p_department;
      event_name:='department_reactivated';
    end if;
  else
    perform 1 from pras_private.payment_company_departments x
      where x.company_id=p_company and x.department_id=p_department and x.active for share;
    if not found then raise exception 'Add this department to the selected company first' using errcode='22023'; end if;
    -- One owning company/department is selected explicitly. Lock the catalog
    -- project so competing organization admins cannot assign it twice.
    perform 1 from pras_private.projects p where p.id=p_project and p.status in ('planned','active')
      and (p.department_id=p_department or exists(select from pras_private.project_departments pd
        where pd.project_id=p.id and pd.department_id=p_department)) for update;
    if not found then raise exception 'Select an unassigned active or planned project for this department' using errcode='22023'; end if;
    select * into previous from pras_private.payment_company_projects l where l.project_id=p_project
      order by (l.company_id=p_company and l.department_id=p_department) desc limit 1;
    if found then
      if previous.company_id=p_company and previous.department_id=p_department then return false; end if;
      raise exception 'This project already has an owning company and department. No records were moved.' using errcode='P0001';
    end if;
    insert into pras_private.payment_company_projects(company_id,department_id,project_id)
      values(p_company,p_department,p_project);
    event_name:='project_added';
  end if;
  insert into pras_private.native_payment_organization_events(company_id,department_id,project_id,action,actor_id)
    values(p_company,p_department,p_project,event_name,auth.uid());
  return true;
end;
$$;
revoke all on function public.budget_v2_pras_native_organization_directory(uuid),
  public.budget_v2_pras_save_native_organization_membership(uuid,bigint,bigint) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_native_organization_directory(uuid),
  public.budget_v2_pras_save_native_organization_membership(uuid,bigint,bigint) to authenticated;
