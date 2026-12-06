create or replace function public.budget_v2_assign_project_manager_role(p_user_id uuid, p_project_id bigint)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
 target_email text;
begin
 if not exists (
  select 1 from budget_v2.members where user_id = auth.uid() and active and system_admin
 ) then
  raise exception 'System Administrator access required' using errcode = '42501';
 end if;

 select u.email into target_email
 from budget_v2.members m join auth.users u on u.id = m.user_id
 where m.user_id = p_user_id and m.active and m.removed_at is null
   and not (m.finance_admin or m.system_admin) and u.email_confirmed_at is not null
 for update of m;
 if not found then
  raise exception 'Select an active, verified user without administrator access';
 end if;
 perform 1 from budget_v2.projects where id = p_project_id;
 if not found then raise exception 'Select an existing project'; end if;

 if exists (select 1 from budget_v2.pricing_po_issuers where user_id = p_user_id) then
  raise exception 'Remove Vendor Purchase Order Issuer assignments before assigning Project Manager';
 end if;

 if exists (select 1 from budget_v2.pricing_members where user_id = p_user_id and active) then
  perform public.budget_v2_pricing_manage_permissions(target_email,false,false,false,false,false,false,false,false);
  perform public.budget_v2_save_portal_department_permissions(target_email,'supplier_pricing','[]');
  perform public.budget_v2_save_member_departments(target_email,'[]');
 end if;

 return public.budget_v2_pricing_project_manager_permissions(p_user_id,p_project_id,true);
end;
$$;

revoke all on function public.budget_v2_assign_project_manager_role(uuid,bigint) from public, anon;
grant execute on function public.budget_v2_assign_project_manager_role(uuid,bigint) to authenticated;
