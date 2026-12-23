-- Bound native admin directories without changing any save/permission rule.
-- The existing endpoints are kept intact for rollback and older clients.
begin;
create index if not exists pras_active_project_name_page_idx
  on pras_private.projects(name,id) where status in ('planned','active');
create index if not exists pras_project_department_page_idx
  on pras_private.projects(department_id,name,id) where status in ('planned','active');
create index if not exists pras_project_membership_department_idx
  on pras_private.project_departments(department_id,project_id);
create index if not exists pras_project_link_owner_idx
  on pras_private.payment_company_projects(project_id,company_id);

create function public.budget_v2_pras_native_budget_departments(p_company uuid)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  perform pras_private.require_native_budget_finance(p_company,null);
  if not exists(select from pras_private.companies c where c.id=p_company) then
    raise exception 'Select an available company' using errcode='22023';
  end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id',d.id::text,'name',d.name) order by d.name,d.id)
    from pras_private.native_budget_finance_departments(p_company) f
    join pras_private.departments d on d.id=f.department_id),'[]');
end;
$$;

create function public.budget_v2_pras_native_project_choices_page(
  p_company uuid,p_department bigint,p_kind text,p_search text default null,
  p_after_name text default null,p_after_id bigint default null,p_limit int default 50)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
  term text := lower(btrim(coalesce(p_search,'')));
  rows jsonb;
begin
  -- Do not use the administrator grant as a fallback for Finance.
  if p_kind='budget' then
    if p_department is null then raise exception 'Finance department required' using errcode='42501'; end if;
    perform pras_private.require_native_budget_finance(p_company,p_department);
  elsif p_kind in ('organization','filing') then
    perform pras_private.require_admin();
  else
    raise exception 'Invalid project choice directory' using errcode='22023';
  end if;
  if p_department is null or not exists(select from pras_private.payment_company_departments x
      where x.company_id=p_company and x.department_id=p_department and x.active) then
    raise exception 'Choose an active department in the selected company' using errcode='22023';
  end if;
  if p_limit is null or p_limit not between 1 and 50 or length(term)>150
    or (p_after_name is null)<>(p_after_id is null)
    or (p_after_id is not null and p_after_id<=0) then
    raise exception 'Invalid project page' using errcode='22023';
  end if;

  if p_kind='organization' then
    -- Same eligibility as the old organization directory, restricted to the chosen
    -- active department. No project already owned by ANY company is a choice.
    select coalesce(jsonb_agg(jsonb_build_object('id',q.id::text,'name',q.name) order by q.name,q.id),'[]') into rows
    from (
      select p.id,p.name from pras_private.projects p
      where p.status in ('planned','active')
        and (p.department_id=p_department or exists(select from pras_private.project_departments pd
          where pd.project_id=p.id and pd.department_id=p_department))
        and not exists(select from pras_private.payment_company_projects l where l.project_id=p.id)
        and (p_after_id is null or (p.name,p.id)>(p_after_name,p_after_id))
        and (term='' or strpos(lower(p.name),term)>0)
      order by p.name,p.id limit p_limit+1
    ) q;
  else
    select coalesce(jsonb_agg(jsonb_build_object('id',q.id::text,'name',q.name) order by q.name,q.id),'[]') into rows
    from (
      select p.id,p.name from pras_private.payment_company_projects l
      join pras_private.projects p on p.id=l.project_id
      where l.company_id=p_company and l.department_id=p_department and p.status in ('planned','active')
        and (p_after_id is null or (p.name,p.id)>(p_after_name,p_after_id))
        and (term='' or strpos(lower(p.name),term)>0)
      order by p.name,p.id limit p_limit+1
    ) q;
  end if;
  return jsonb_build_object('rows',case when jsonb_array_length(rows)>p_limit then rows-p_limit else rows end,
    'next',case when jsonb_array_length(rows)>p_limit then rows->(p_limit-1) else null end);
end;
$$;

create function public.budget_v2_pras_native_organization_departments(p_company uuid)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  perform pras_private.require_admin();
  if not exists(select from pras_private.companies c where c.id=p_company) then
    raise exception 'Select an available company' using errcode='22023';
  end if;
  return jsonb_build_object(
    'department_choices',coalesce((select jsonb_agg(jsonb_build_object('id',d.id::text,'name',d.name) order by d.name,d.id)
      from pras_private.departments d where not exists(select from pras_private.payment_company_departments x
        where x.company_id=p_company and x.department_id=d.id and x.active)),'[]'),
    'linked_departments',coalesce((select jsonb_agg(jsonb_build_object('id',d.id::text,'name',d.name,'active',x.active) order by d.name,d.id)
      from pras_private.payment_company_departments x join pras_private.departments d on d.id=x.department_id
      where x.company_id=p_company),'[]'));
end;
$$;

create function public.budget_v2_pras_native_organization_projects_page(
  p_company uuid,p_search text default null,p_after_department text default null,
  p_after_name text default null,p_after_id bigint default null,p_limit int default 50)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
  term text:=lower(btrim(coalesce(p_search,'')));
  rows jsonb;
begin
  perform pras_private.require_admin();
  if not exists(select from pras_private.companies c where c.id=p_company) then
    raise exception 'Select an available company' using errcode='22023';
  end if;
  if p_limit is null or p_limit not between 1 and 50 or length(term)>150
    or (p_after_id is null)<>(p_after_department is null) or (p_after_id is null)<>(p_after_name is null)
    or (p_after_id is not null and p_after_id<=0) then
    raise exception 'Invalid linked project page' using errcode='22023';
  end if;
  select coalesce(jsonb_agg(jsonb_build_object('id',q.id::text,'name',q.name,
    'department_id',q.department_id::text,'department',q.department,'status',q.status,'department_active',q.active)
    order by q.department,q.name,q.id),'[]') into rows
  from (
    select p.id,p.name,d.id as department_id,d.name as department,p.status,x.active
    from pras_private.payment_company_projects l
    join pras_private.payment_company_departments x on x.company_id=l.company_id and x.department_id=l.department_id
    join pras_private.departments d on d.id=x.department_id
    join pras_private.projects p on p.id=l.project_id
    where l.company_id=p_company
      and (p_after_id is null or (d.name,p.name,p.id)>(p_after_department,p_after_name,p_after_id))
      and (term='' or strpos(lower(p.name),term)>0 or strpos(lower(d.name),term)>0)
    order by d.name,p.name,p.id limit p_limit+1
  ) q;
  return jsonb_build_object('rows',case when jsonb_array_length(rows)>p_limit then rows-p_limit else rows end,
    'next',case when jsonb_array_length(rows)>p_limit then rows->(p_limit-1) else null end);
end;
$$;

revoke all on function public.budget_v2_pras_native_budget_departments(uuid),
  public.budget_v2_pras_native_project_choices_page(uuid,bigint,text,text,text,bigint,int),
  public.budget_v2_pras_native_organization_departments(uuid),
  public.budget_v2_pras_native_organization_projects_page(uuid,text,text,text,bigint,int) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_native_budget_departments(uuid),
  public.budget_v2_pras_native_project_choices_page(uuid,bigint,text,text,text,bigint,int),
  public.budget_v2_pras_native_organization_departments(uuid),
  public.budget_v2_pras_native_organization_projects_page(uuid,text,text,text,bigint,int) to authenticated;

create index if not exists pras_filing_company_page_idx on pras_private.payment_filing_delegations(company_id,id);

create function public.budget_v2_pras_native_filing_departments(p_company uuid)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  perform pras_private.require_admin();
  if not exists(select from pras_private.companies c where c.id=p_company) then
    raise exception 'Choose an available company' using errcode='22023';
  end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id',d.id::text,'name',d.name,
      'employees',coalesce((select jsonb_agg(jsonb_build_object('id',q.user_id,'name',q.display_name)
        order by q.display_name,q.user_id)
      from (select distinct m.user_id,m.display_name from pras_private.central_effective e
        join budget_v2.members m on m.user_id=e.member
        where e.company_id=p_company and e.department_id=d.id::text and e.portal='pras'
          and e.path=p_company::text||'/'||d.id::text||'/pras/creator/add'
          and m.active and not m.system_admin and m.removed_at is null) q),'[]'))
      order by d.name,d.id)
    from pras_private.payment_company_departments x join pras_private.departments d on d.id=x.department_id
    where x.company_id=p_company and x.active),'[]');
end;
$$;

create function public.budget_v2_pras_native_filing_grants_page(
  p_company uuid,p_search text default null,p_after jsonb default null,p_limit int default 50)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
  term text:=lower(btrim(coalesce(p_search,'')));
  rows jsonb;
begin
  perform pras_private.require_admin();
  if not exists(select from pras_private.companies c where c.id=p_company) then
    raise exception 'Choose an available company' using errcode='22023';
  end if;
  if p_limit is null or p_limit not between 1 and 50 or length(term)>150
    or (p_after is not null and (jsonb_typeof(p_after)<>'object' or not (p_after ?& array['id','name','origin','department','project'])
       or coalesce((p_after->>'id')::bigint,0)<=0 or p_after->>'origin' is null or p_after->>'department' is null)) then
    raise exception 'Invalid filing-grant page' using errcode='22023';
  end if;
  -- Sort exactly as the old directory, including NULLS LAST for optional project/name.
  -- Expensive eligibility is evaluated only for the bounded displayed rows.
  select coalesce(jsonb_agg(jsonb_build_object(
        'id',q.id::text,'member',q.member,'name',q.name,'origin_id',q.origin_department_id::text,'origin',q.origin,
        'department_id',q.charged_department_id::text,'department',q.department,'project_id',q.project_id::text,'project',q.project,
        'eligible',pras_private.native_filing_delegate_eligible(p_company,q.origin_department_id,q.member)
          and q.active and (q.project_id is null or q.status in ('planned','active')))
      order by q.name,q.origin,q.department,q.project,q.id),'[]') into rows
  from (
    select g.id,g.member,m.display_name as name,g.origin_department_id,src.name as origin,
      g.charged_department_id,dst.name as department,g.project_id,p.name as project,x.active,p.status
    from pras_private.payment_filing_delegations g
    join budget_v2.members m on m.user_id=g.member
    join pras_private.departments src on src.id=g.origin_department_id
    join pras_private.departments dst on dst.id=g.charged_department_id
    join pras_private.payment_company_departments x on x.company_id=g.company_id and x.department_id=g.charged_department_id
    left join pras_private.projects p on p.id=g.project_id
    where g.company_id=p_company
      and (p_after is null or
        (m.display_name is null,coalesce(m.display_name,''),src.name,dst.name,p.name is null,coalesce(p.name,''),g.id)>
        (p_after->>'name' is null,coalesce(p_after->>'name',''),p_after->>'origin',p_after->>'department',
          p_after->>'project' is null,coalesce(p_after->>'project',''),(p_after->>'id')::bigint))
      and (term='' or strpos(lower(coalesce(m.display_name,'')),term)>0
        or strpos(lower(src.name),term)>0 or strpos(lower(dst.name),term)>0
        or strpos(lower(coalesce(p.name,'')),term)>0)
    order by m.display_name,src.name,dst.name,p.name,g.id limit p_limit+1
  ) q;
  return jsonb_build_object('rows',case when jsonb_array_length(rows)>p_limit then rows-p_limit else rows end,
    'next',case when jsonb_array_length(rows)>p_limit then rows->(p_limit-1) else null end);
end;
$$;
revoke all on function public.budget_v2_pras_native_filing_departments(uuid),
  public.budget_v2_pras_native_filing_grants_page(uuid,text,jsonb,int) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_native_filing_departments(uuid),
  public.budget_v2_pras_native_filing_grants_page(uuid,text,jsonb,int) to authenticated;
commit;
