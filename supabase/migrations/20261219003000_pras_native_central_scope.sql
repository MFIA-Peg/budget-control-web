-- Central identity and assignments stay shared. Only the PRAS branch changes
-- how it obtains its companies/departments. Budget and pricing keep their
-- existing source and path semantics.
create view pras_private.central_portal_departments as
  select distinct c.company_id,c.company,c.department_id,c.department,p.key as portal
  from pras_private.central_centers c
  cross join jsonb_each(pras_private.central_catalog()->'catalog') p
  where p.key<>'pras'
  union all
  select co.id,co.name,d.id::text,d.name,'pras'::text
  from pras_private.payment_company_departments pd
  join pras_private.companies co on co.id=pd.company_id
  join pras_private.departments d on d.id=pd.department_id
  where pd.active;
revoke all on pras_private.central_portal_departments from public,anon,authenticated;

create or replace view pras_private.central_paths as
  with leaves as (
    select array[c.company_id::text,c.department_id,c.portal,r.key,a.value] parts
    from pras_private.central_portal_departments c
    cross join lateral jsonb_each(pras_private.central_catalog()->'catalog'->c.portal->'roles') r
    cross join lateral jsonb_array_elements_text(r.value - 0) a
  )
  select distinct array_to_string(parts[1:i],'/') path,i depth
  from leaves cross join generate_series(1,5) i;

create or replace function public.budget_v2_tree_read(p_user uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare target text; nodes jsonb;
begin
  perform pras_private.require_functional_admin();
  select display_name into target from budget_v2.members
   where user_id=p_user and user_id<>auth.uid() and active and not system_admin and removed_at is null;
  if not found then raise exception 'Invalid target' using errcode='42501'; end if;
  select coalesce(jsonb_agg(path order by path),'[]') into nodes
    from pras_private.central_nodes join pras_private.central_paths using(path) where member=p_user;
  return pras_private.central_catalog() || jsonb_build_object(
    'name',target,'keys',nodes,'version',md5(nodes::text),
    'centers',coalesce((select jsonb_agg(to_jsonb(q) order by company,company_id,department,department_id)
      from (select company_id,company,department_id,department,jsonb_agg(portal order by portal) as portals
        from pras_private.central_portal_departments group by 1,2,3,4) q),'[]'));
end;
$$;

create or replace function public.budget_v2_pras_onboarding_status()
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  perform pras_private.require_admin();
  return (select coalesce(jsonb_agg(jsonb_build_object(
    'id', c.id, 'name', c.name,
    'departments', exists(select from pras_private.payment_company_departments ct where ct.company_id=c.id and ct.active),
    'banks', exists(select from pras_private.treasury_accounts t where t.company_id=c.id and t.status='active'),
    'roles', exists(select from jsonb_each(pras_private.central_catalog()->'catalog'->'pras'->'roles')),
    'policy', exists(select from pras_private.payment_approval_policy_events e where e.company_id=c.id),
    'assigned', exists(select from pras_private.central_effective e
      where e.company_id=c.id and e.portal='pras' and split_part(e.path,'/',4)<>'report')
  ) order by c.name,c.id),'[]'::jsonb) from pras_private.companies c);
end;
$$;

-- Explicit central PRAS leaves are the portal entitlement for native staff.
-- Preserve old portal grants only for existing legacy/archive access. This
-- computes access; it does not assign a base grant or any additional role.
create or replace function public.budget_v2_pras_access()
returns boolean language sql stable security definer set search_path='' as $$
  select exists(
    select from budget_v2.members m
    where m.user_id=auth.uid() and m.active and m.removed_at is null and (
      m.system_admin or exists(select from budget_v2.pras_portal_access legacy where legacy.user_id=m.user_id)
      or exists(select from pras_private.central_effective e
        join pras_private.payment_company_departments d on d.company_id=e.company_id
          and d.department_id::text=e.department_id and d.active
        where e.member=m.user_id and e.portal='pras')
    )
  );
$$;
