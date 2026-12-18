-- Reverse direction: Finance may work in the operating portals but may not
-- manage accounts, organizations, assignments or permissions. No role rows
-- are changed by this migration.
create function budget_v2.workspace_verified_system_admin()
returns boolean language sql stable security definer set search_path='' as $$
  select exists(select from budget_v2.members m where m.user_id=auth.uid()
    and m.active and m.removed_at is null and m.system_admin)
    and coalesce(auth.jwt()->>'aal','')='aal2'
    and exists(select from jsonb_array_elements(case when jsonb_typeof(auth.jwt()->'amr')='array'
      then auth.jwt()->'amr' else '[]'::jsonb end) method
      where method->>'method' in ('totp','mfa/totp'))
    and exists(select from auth.sessions s where s.id::text=lower(coalesce(auth.jwt()->>'session_id',''))
      and s.user_id=auth.uid() and (s.not_after is null or s.not_after>now()));
$$;
revoke all on function budget_v2.workspace_verified_system_admin() from public,anon,authenticated;

create function budget_v2.require_workspace_system_admin()
returns void language plpgsql stable security definer set search_path='' as $$
begin
  if not budget_v2.workspace_verified_system_admin() then
    raise exception 'Verified System Administrator access required' using errcode='42501';
  end if;
end;
$$;
revoke all on function budget_v2.require_workspace_system_admin() from public,anon,authenticated;

-- The user-admin Edge function already authorizes privileged actions via this
-- exact RPC using the caller's token. Its self-service first-login branch is
-- intentionally independent and remains unchanged.
create or replace function public.budget_v2_can_manage_users()
returns boolean language sql stable security definer set search_path='' as $$
  select budget_v2.workspace_verified_system_admin();
$$;
revoke all on function public.budget_v2_can_manage_users() from public,anon;
grant execute on function public.budget_v2_can_manage_users() to authenticated;
do $owner$
declare owner_name text;
begin
  select pg_get_userbyid(p.proowner) into strict owner_name from pg_proc p
    where p.oid='public.budget_v2_can_manage_users()'::regprocedure;
  execute format('grant execute on function budget_v2.workspace_verified_system_admin() to %I',owner_name);
end;
$owner$;

create schema workspace_admin_impl;
revoke all on schema workspace_admin_impl from public,anon,authenticated;

-- Match account/ACL/configuration entry points, not Finance approvals, funding,
-- postings, Bank/Treasury work, or act-on-behalf authorized by the workflow.
do $admin_boundary$
declare
  r record;
  original text;
  implementation text;
  arguments text;
  invocation text;
  action text;
  volatility text;
begin
  for r in
    select p.*,pg_get_userbyid(p.proowner) owner_name from pg_proc p
    join pg_namespace n on n.oid=p.pronamespace
    where n.nspname='public' and p.prokind='f' and p.prosecdef
      and has_function_privilege('authenticated',p.oid,'EXECUTE')
      and p.proname in (
        'budget_v2_members','budget_v2_set_member_access','budget_v2_remove_member',
        'budget_v2_member_department_access','budget_v2_save_member_departments',
        'budget_v2_save_portal_department_permissions','budget_v2_save_pricing_user_permissions',
        'budget_v2_user_portal_department_permissions','budget_v2_user_portal_department_permissions_batch',
        'budget_v2_set_user_portal_choices','budget_v2_set_pras_portal_access',
        'budget_v2_set_project_manager_role','budget_v2_assign_project_manager_role',
        'budget_v2_tree_read','budget_v2_tree_save',
        'budget_v2_pricing_manage_permissions','budget_v2_pricing_list_members','budget_v2_pricing_save_member',
        'budget_v2_pricing_issuer_permissions','budget_v2_pricing_project_manager_permissions','budget_v2_pricing_save_group',
        'budget_v2_shared_admin_records','budget_v2_shared_save_record','budget_v2_shared_delete_record',
        'budget_v2_pras_portal_grants','budget_v2_pras_onboarding_status',
        'budget_v2_pras_admin_records','budget_v2_pras_create_company','budget_v2_pras_save_admin_record','budget_v2_pras_delete_admin_record',
        'budget_v2_pras_native_organization_directory','budget_v2_pras_save_native_organization_membership',
        'budget_v2_pras_native_budget_directory','budget_v2_pras_native_budget_plan','budget_v2_pras_save_native_budget_plan',
        'budget_v2_pras_native_filing_delegation_directory','budget_v2_pras_set_native_filing_delegation',
        'budget_v2_pras_functional_directory','budget_v2_pras_remove_functional_entry',
        'budget_v2_pras_save_functional_assignment','budget_v2_pras_save_functional_role',
        'budget_v2_pras_save_management_unit','budget_v2_pras_save_scoped_assignment','budget_v2_pras_save_user_project_assignment',
        'budget_v2_pras_session_audit','budget_v2_pras_beneficiary_role_settings','budget_v2_pras_set_beneficiary_role',
        'budget_v2_pras_requester_grants','budget_v2_pras_set_requester_grant','budget_v2_pras_set_line_manager',
        'budget_v2_pras_set_project_link','budget_v2_pras_set_payment_limit',
        'budget_v2_pras_set_fiscal_closure','budget_v2_pras_treasury_definitions','budget_v2_pras_save_treasury_definition',
        'budget_v2_pras_delete_treasury_definition','budget_v2_pras_set_treasury_limits','budget_v2_pras_set_approver_limit',
        'budget_v2_pras_set_fx_payment_policy','budget_v2_pras_set_payment_approval_mode','budget_v2_pras_set_payment_approval_policy'
      )
    order by p.proname,p.oid
  loop
    if r.provolatile='i' or (r.proargmodes is not null and r.proargmodes && array['o','b']::"char"[]) then
      raise exception 'Unsupported central administration function shape: %',r.oid::regprocedure;
    end if;
    original:=pg_get_functiondef(r.oid);
    implementation:=regexp_replace(original,'^CREATE OR REPLACE FUNCTION public\.', 'CREATE FUNCTION workspace_admin_impl.');
    if implementation=original then raise exception 'Unexpected admin function definition: %',r.oid::regprocedure; end if;
    execute implementation;
    execute format('grant usage on schema workspace_admin_impl to %I',r.owner_name);
    execute format('grant execute on function budget_v2.require_workspace_system_admin() to %I',r.owner_name);
    execute format('alter function workspace_admin_impl.%I(%s) owner to %I',
      r.proname,pg_get_function_identity_arguments(r.oid),r.owner_name);
    execute format('revoke all on function workspace_admin_impl.%I(%s) from public,anon,authenticated',
      r.proname,pg_get_function_identity_arguments(r.oid));
    select coalesce(string_agg(case when r.provariadic<>0 and i=r.pronargs then 'variadic ' else '' end||'$'||i,',' order by i),'')
      into arguments from generate_series(1,r.pronargs) i;
    invocation:=format('workspace_admin_impl.%I(%s)',r.proname,arguments);
    action:=case when r.proretset then 'return query select * from '||invocation||'; return;'
      when r.prorettype='void'::regtype then 'perform '||invocation||'; return;' else 'return '||invocation||';' end;
    volatility:=case r.provolatile when 's' then 'stable' else 'volatile' end;
    execute format('create or replace function public.%I(%s) returns %s language plpgsql %s security definer set search_path=''''
      as %L',r.proname,pg_get_function_arguments(r.oid),pg_get_function_result(r.oid),volatility,
      'begin perform budget_v2.require_workspace_system_admin(); '||action||' end;');
  end loop;
end;
$admin_boundary$;
