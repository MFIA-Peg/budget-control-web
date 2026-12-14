create function public.budget_v2_set_user_portal_choices(p_user_id uuid,p_budget boolean,p_pricing boolean,p_pras boolean)
returns void language plpgsql security definer set search_path='' as $$
declare
  target budget_v2.members%rowtype;
  pricing budget_v2.pricing_members%rowtype;
  email text;
  budget_role text;
  pricing_scope jsonb;
begin
  if public.budget_v2_can_manage_users() is distinct from true then
    raise exception 'Finance Manager or System Administrator permission required' using errcode='42501';
  end if;
  select * into target from budget_v2.members where user_id=p_user_id and active and removed_at is null for update;
  if not found or target.system_admin then
    raise exception 'Choose an active user without System Administrator access' using errcode='42501';
  end if;
  select u.email into email from auth.users u where u.id=target.user_id and u.email_confirmed_at is not null;
  if email is null then raise exception 'The user must have a verified email' using errcode='22023'; end if;

  if p_budget is not null and p_budget is distinct from (target.role_code<>'restricted') then
    if target.finance_admin then raise exception 'Budget access is set by the Finance Manager role' using errcode='42501'; end if;
    budget_role:='restricted';
    if p_budget then
      select case when count(distinct role_code)=1
        then case min(role_code) when 'final_approver' then 'approver' else min(role_code) end
        else 'report_viewer' end into budget_role
      from budget_v2.portal_department_permissions
      where user_id=p_user_id and portal_code='budget' and can_view having count(*)>0;
      if budget_role is null then
        raise exception 'Set the Project Budgeting department permissions first' using errcode='22023';
      end if;
    end if;
    update budget_v2.members set role_code=budget_role where user_id=p_user_id;
  end if;

  if p_pricing is not null and not target.project_manager then
    select * into pricing from budget_v2.pricing_members where user_id=p_user_id for update;
    if p_pricing then
      select jsonb_agg(to_jsonb(p)-'user_id'-'portal_code'-'updated_at') into pricing_scope
      from budget_v2.portal_department_permissions p
      where p.user_id=p_user_id and p.portal_code='supplier_pricing' and p.can_view;
      if pricing_scope is null then
        raise exception 'Set the Supplier Pricing department permissions first' using errcode='22023';
      end if;
      perform public.budget_v2_save_pricing_user_permissions(email,true,true,true,
        exists(select 1 from jsonb_array_elements(pricing_scope) p where (p->>'can_review')::boolean),
        exists(select 1 from jsonb_array_elements(pricing_scope) p where (p->>'can_add')::boolean),
        exists(select 1 from jsonb_array_elements(pricing_scope) p where (p->>'can_edit')::boolean),
        exists(select 1 from jsonb_array_elements(pricing_scope) p where (p->>'can_delete')::boolean),
        exists(select 1 from jsonb_array_elements(pricing_scope) p where (p->>'can_final_approve')::boolean),pricing_scope);
    elsif pricing.active then
      perform public.budget_v2_pricing_manage_permissions(email,false,pricing.can_enter,pricing.can_read,
        pricing.can_review,pricing.can_add,pricing.can_edit,pricing.can_delete,pricing.can_approve);
    end if;
  end if;
  if p_pras is not null then perform public.budget_v2_set_pras_portal_access(p_user_id,p_pras); end if;
end;
$$;
revoke all on function public.budget_v2_set_user_portal_choices(uuid,boolean,boolean,boolean) from public,anon;
grant execute on function public.budget_v2_set_user_portal_choices(uuid,boolean,boolean,boolean) to authenticated;
