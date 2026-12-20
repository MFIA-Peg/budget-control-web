-- Preserve the effective ACL exactly. Use a cached PL/pgSQL plan for the
-- frequently called single-leaf check instead of re-planning its complex view.
create or replace function project_budget_live.workflow_role_allowed(p_company uuid,p_shared_department bigint,p_role text,p_permission text)
returns boolean language plpgsql stable set search_path='' as $$
begin
 return exists (
  select 1 from pras_private.central_effective e
  join pras_private.departments d on d.id::text=e.department_id
  join workspace_org_private.company_departments s on s.company_id=e.company_id and s.shared_department_id=d.shared_id
  where e.member=auth.uid() and e.company_id=p_company and e.portal='budget'
    and d.shared_id=p_shared_department
    and split_part(e.path,'/',4)=p_role and split_part(e.path,'/',5)=p_permission
 );
end
$$;
-- The five report types use the very same effective grants. Scan them once
-- rather than evaluating the whole central permission tree for each type.
create or replace function project_budget_live.report_kinds(p_company uuid,p_departments bigint[])
returns text[] language sql stable set search_path='' as $$
 with allowed as materialized (
   select distinct d.shared_id,split_part(e.path,'/',4) role_code,split_part(e.path,'/',5) permission_code
   from pras_private.central_effective e
   join pras_private.departments d on d.id::text=e.department_id
   join workspace_org_private.company_departments s on s.company_id=e.company_id and s.shared_department_id=d.shared_id
   where e.member=auth.uid() and e.company_id=p_company and e.portal='budget'
 ), finance as (
   select exists(select from allowed a where a.shared_id=project_budget_live.workflow_company_department(p_company,'finance')
     and a.role_code='approver' and a.permission_code in ('approve','return')) ok
 )
 select coalesce(array_agg(k.kind order by k.ord),'{}'::text[])
 from unnest(array['request','department','customer','project','company']::text[]) with ordinality k(kind,ord)
 cross join finance f
 where p_company is not null and (f.ok or (
   coalesce(cardinality(p_departments),0)>0
   and not exists(select from unnest(p_departments) d(dep) where d.dep is null or not exists(
     select from allowed a where a.shared_id=d.dep and a.role_code='report' and a.permission_code=k.kind||'_comparison'
   ))
 ))
$$;
create or replace function project_budget_live.available_report_kinds()
returns text[] language sql stable set search_path='' as $$
 with allowed as materialized (
   select distinct e.company_id,d.shared_id,split_part(e.path,'/',4) role_code,split_part(e.path,'/',5) permission_code
   from pras_private.central_effective e
   join pras_private.departments d on d.id::text=e.department_id
   join workspace_org_private.company_departments s on s.company_id=e.company_id and s.shared_department_id=d.shared_id
   where e.member=auth.uid() and e.portal='budget'
 ), finance_companies as (
   select distinct company_id from allowed a
   where a.role_code='approver' and a.permission_code in ('approve','return')
     and a.shared_id=project_budget_live.workflow_company_department(a.company_id,'finance')
 )
 select coalesce(array_agg(k.kind order by k.kind),'{}'::text[])
 from unnest(array['request','department','customer','project','company']::text[]) k(kind)
 where exists(select from finance_companies)
    or exists(select from allowed a where a.role_code='report' and a.permission_code=k.kind||'_comparison')
$$;
revoke all on function project_budget_live.workflow_role_allowed(uuid,bigint,text,text) from public,anon,authenticated;
revoke all on function project_budget_live.report_kinds(uuid,bigint[]) from public,anon,authenticated;
revoke all on function project_budget_live.available_report_kinds() from public,anon,authenticated;
