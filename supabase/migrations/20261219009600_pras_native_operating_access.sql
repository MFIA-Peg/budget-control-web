-- Directory only: central PRAS leaves drive native queue visibility. No legacy
-- company roles are created and no underlying action grant is broadened here.
create function public.budget_v2_pras_native_operating_access()
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  if not public.budget_v2_pras_access() then return jsonb_build_object('state','denied'); end if;
  if not pras_private.review_mfa_ok() then return jsonb_build_object('state','mfa_required'); end if;
  return jsonb_build_object('state','ready','companies',coalesce((
    select jsonb_agg(to_jsonb(q) order by q.label,q.id,q.role) from (
      select c.id,(c.code||' · '||c.name) as label,x.role,
        jsonb_agg(distinct x.permission order by x.permission) as permissions
      from pras_private.central_effective e
      join budget_v2.members m on m.user_id=e.member and m.active and m.removed_at is null
      join pras_private.payment_company_departments d on d.company_id=e.company_id and d.active
        and d.department_id::text=e.department_id
      join pras_private.companies c on c.id=d.company_id
      join (values ('finance','finance/approve'),('treasury','bank/upload'),('treasury','bank/proof'),
                   ('accounting','accounting/post')) x(role,permission)
        on e.path=c.id::text||'/'||d.department_id::text||'/pras/'||x.permission
      where e.member=auth.uid() and e.portal='pras'
      group by c.id,c.code,c.name,x.role
    ) q
  ),'[]'::jsonb));
end;
$$;
revoke all on function public.budget_v2_pras_native_operating_access() from public,anon,authenticated;
grant execute on function public.budget_v2_pras_native_operating_access() to authenticated;
