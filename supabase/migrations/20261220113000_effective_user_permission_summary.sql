begin;
-- Administrative display only. Read the same effective assignment sources used
-- by the three portals; never change stored role grants or identity state.
create function public.budget_v2_user_effective_permission_summary(p_users uuid[])
returns jsonb
language plpgsql stable security definer set search_path=''
as $summary$
begin
 perform budget_v2.require_workspace_system_admin();
 if p_users is null or cardinality(p_users)>20
   or cardinality(p_users)<>(select count(distinct x) from unnest(p_users) v(x)) then
  raise exception 'Select up to 20 distinct registered users' using errcode='22023';
 end if;
 return (
  with requested as (
   select m.user_id,m.active,m.system_admin
   from budget_v2.members m where m.user_id=any(p_users) and m.removed_at is null
  ), leaves as (
   select e.member,e.portal,e.company_id,
     coalesce(d.shared_id::text,'pras:'||e.department_id) as department_id,
     coalesce(c.name,e.company_id::text) as company,
     coalesce(d.name,e.department_id) as department,
     split_part(e.path,'/',4) as role_code,split_part(e.path,'/',5) as permission_code
   from pras_private.central_effective e join requested u on u.user_id=e.member and u.active and not u.system_admin
   left join pras_private.departments d on d.id::text=e.department_id
   left join budget_v2.shared_companies c on c.id=e.company_id
   where e.portal in ('pras','budget')
   union
   select e.member,'pricing',e.company_id,e.department_id::text,e.company,e.department,e.role_code,e.permission_code
   from workspace_org_private.pricing_effective_assignments e
   join requested u on u.user_id=e.member and u.active and not u.system_admin
  )
  select coalesce(jsonb_agg(jsonb_build_object('user_id',u.user_id,
    'permissions',coalesce((select jsonb_agg(jsonb_build_object(
     'portal',l.portal,'company_id',l.company_id,'department_id',l.department_id,
     'company',l.company,'department',l.department,'role_code',l.role_code,
     'permission_code',l.permission_code) order by l.company,l.department,l.portal,l.role_code,l.permission_code)
     from leaves l where l.member=u.user_id),'[]'::jsonb),
    'pras_master',exists(select 1 from pras_private.master_user_grants g where g.member=u.user_id and g.enabled and u.active and not u.system_admin),
    'operational_master',exists(select 1 from workspace_org_private.operational_master_portal_scope s where s.member=u.user_id)
   ) order by u.user_id),'[]'::jsonb)
  from requested u
 );
end
$summary$;
revoke all on function public.budget_v2_user_effective_permission_summary(uuid[]) from public,anon,authenticated;
grant execute on function public.budget_v2_user_effective_permission_summary(uuid[]) to authenticated;
commit;
