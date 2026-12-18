-- Read-only onboarding projection. No backfill or changes to existing grants.
create function public.budget_v2_pras_first_entry()
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  perform pras_private.require_admin();
  return (select coalesce(jsonb_agg(jsonb_build_object(
    'id', c.id, 'name', c.name,
    'departments', exists(select from pras_private.cost_centers cc
      where cc.company_id=c.id and cc.department_id is not null),
    'banks', exists(select from pras_private.treasury_accounts t
      where t.company_id=c.id and t.status='active'),
    'budgets', exists(select from pras_private.project_cost_centers pc
      join pras_private.cost_centers cc on cc.id=pc.cost_center_id
      where cc.company_id=c.id and pc.active),
    'roles', exists(select from pras_private.functional_roles),
    'policy', exists(select from pras_private.payment_approval_policy_events e where e.company_id=c.id),
    'assigned', exists(select from pras_private.functional_assignments a
      join budget_v2.members m on m.user_id=a.user_id
      join budget_v2.pras_portal_access p on p.user_id=m.user_id
      where a.company_id=c.id and m.active and m.removed_at is null),
    'centers', (select coalesce(jsonb_agg(distinct cc.department_id::text),'[]'::jsonb)
      from pras_private.cost_centers cc where cc.company_id=c.id and cc.department_id is not null)
  ) order by c.name,c.id),'[]'::jsonb) from pras_private.companies c);
end;
$$;
revoke all on function public.budget_v2_pras_first_entry() from public,anon,authenticated;
grant execute on function public.budget_v2_pras_first_entry() to authenticated;
