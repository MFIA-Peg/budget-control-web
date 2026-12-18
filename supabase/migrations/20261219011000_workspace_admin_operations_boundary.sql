-- Keep the central administration identity separate from operational roles.
-- A dual-flagged member is still an administrator for exclusion purposes;
-- change only the person's explicit account/roles outside this migration.
create function budget_v2.workspace_system_admin()
returns boolean language sql stable security definer set search_path='' as $$
  select exists(select from budget_v2.members m
    where m.user_id=auth.uid() and m.system_admin);
$$;
revoke all on function budget_v2.workspace_system_admin() from public,anon,authenticated;

create function budget_v2.require_operations_identity()
returns void language plpgsql stable security definer set search_path='' as $$
begin
  if budget_v2.workspace_system_admin() then
    raise exception 'System Administrator accounts can only use central System Administration' using errcode='42501';
  end if;
end;
$$;
revoke all on function budget_v2.require_operations_identity() from public,anon,authenticated;

create function public.budget_v2_workspace_access_mode()
returns jsonb language sql stable security definer set search_path='' as $$
  select coalesce((
    select jsonb_build_object('active',true,'system_admin',m.system_admin,'finance_admin',coalesce(m.finance_admin,false),
      'admin_only',coalesce(m.system_admin,false),'can_operate',not coalesce(m.system_admin,false))
    from budget_v2.members m
    where m.user_id=auth.uid() and m.active and m.removed_at is null
  ),jsonb_build_object('active',false,'system_admin',false,'finance_admin',false,'admin_only',false,'can_operate',false));
$$;
revoke all on function public.budget_v2_workspace_access_mode() from public,anon,authenticated;
grant execute on function public.budget_v2_workspace_access_mode() to authenticated;

-- Direct Storage access must not bypass the operational pricing RPC boundary.
-- This clause only denies admin identities on the operating quote bucket: it
-- cannot grant access, and every original scoped quote policy remains in force.
create function public.budget_v2_quote_operations_identity()
returns boolean language sql stable security definer set search_path='' as $$
  select not budget_v2.workspace_system_admin();
$$;
revoke all on function public.budget_v2_quote_operations_identity() from public,anon,authenticated;
grant execute on function public.budget_v2_quote_operations_identity() to authenticated;

do $storage_guard$
begin
  if to_regclass('storage.objects') is not null then
    execute $policy$
      create policy pricing_quote_require_operating_identity on storage.objects
      as restrictive for all to authenticated
      using(bucket_id<>'supplier-pricing-quotes' or public.budget_v2_quote_operations_identity())
      with check(bucket_id<>'supplier-pricing-quotes' or public.budget_v2_quote_operations_identity())
    $policy$;
  end if;
end;
$storage_guard$;

-- Keep each protected RPC's public identity/OID, signature, grants and existing
-- filters; copy the original implementation into a non-exposed private schema.
-- Security-invoker routines may not be wrapped as SECURITY DEFINER.
create schema workspace_operations_impl;
revoke all on schema workspace_operations_impl from public,anon,authenticated;

do $boundary$
declare
  r record;
  implementation text;
  arguments text;
  invocation text;
  statement text;
  volatility text;
  protected_count integer:=0;
begin
  for r in
    select p.*,n.nspname,l.lanname,pg_get_userbyid(p.proowner) owner_name
    from pg_proc p join pg_namespace n on n.oid=p.pronamespace join pg_language l on l.oid=p.prolang
    where n.nspname='public' and p.prokind='f' and (
      p.proname like 'project_budget_%' or p.proname like 'budget_v2_budget_dashboard_%'
      or p.proname in ('budget_dashboard_projects','budget_dashboard_project_entry',
        'budget_dashboard_manage_projects','budget_dashboard_import_monthly',
        'budget_v2_shared_item_supplier_history','budget_v2_can_access_pricing_file','budget_v2_tender_item_price_history')
      or (p.proname like 'budget_v2_pricing_%' and p.proname not in (
        'budget_v2_pricing_access','budget_v2_pricing_list_members','budget_v2_pricing_manage_permissions',
        'budget_v2_pricing_save_member','budget_v2_pricing_issuer_permissions','budget_v2_pricing_project_manager_permissions',
        'budget_v2_pricing_group_data','budget_v2_pricing_save_group'
      ))
      or (p.proname like 'budget_v2_pras_%' and p.proname not in (
        'budget_v2_pras_access','budget_v2_pras_touch_session','budget_v2_pras_close_session',
        'budget_v2_pras_native_bootstrap','budget_v2_pras_onboarding_status','budget_v2_pras_portal_grants',
        'budget_v2_pras_admin_records','budget_v2_pras_create_company',
        'budget_v2_pras_save_admin_record','budget_v2_pras_delete_admin_record',
        'budget_v2_pras_native_organization_directory','budget_v2_pras_save_native_organization_membership',
        'budget_v2_pras_native_budget_directory','budget_v2_pras_native_budget_plan','budget_v2_pras_save_native_budget_plan',
        'budget_v2_pras_native_filing_delegation_directory','budget_v2_pras_set_native_filing_delegation',
        'budget_v2_pras_functional_directory','budget_v2_pras_remove_functional_entry',
        'budget_v2_pras_save_functional_assignment','budget_v2_pras_save_functional_role',
        'budget_v2_pras_save_management_unit','budget_v2_pras_save_scoped_assignment',
        'budget_v2_pras_save_user_project_assignment','budget_v2_pras_session_audit','budget_v2_pras_beneficiary_review_access',
        'budget_v2_pras_beneficiary_role_settings','budget_v2_pras_set_beneficiary_role','budget_v2_pras_requester_grants',
        'budget_v2_pras_set_requester_grant','budget_v2_pras_set_line_manager','budget_v2_pras_project_links',
        'budget_v2_pras_set_project_link','budget_v2_pras_payment_limit','budget_v2_pras_set_payment_limit',
        'budget_v2_pras_fiscal_closures','budget_v2_pras_set_fiscal_closure',
        'budget_v2_pras_treasury_definitions','budget_v2_pras_save_treasury_definition','budget_v2_pras_delete_treasury_definition',
        'budget_v2_pras_treasury_limits','budget_v2_pras_set_treasury_limits','budget_v2_pras_approver_limits','budget_v2_pras_set_approver_limit',
        'budget_v2_pras_fx_payment_policy','budget_v2_pras_set_fx_payment_policy',
        'budget_v2_pras_payment_approval_mode','budget_v2_pras_set_payment_approval_mode','budget_v2_pras_set_payment_approval_policy'
      ))
    ) and has_function_privilege('authenticated',p.oid,'EXECUTE')
      and p.prosecdef
    order by p.proname,p.oid
  loop
    if r.provolatile='i' or (r.proargmodes is not null and r.proargmodes && array['o','b']::"char"[]) then
      raise exception 'Unsupported operational RPC function shape: %',r.oid::regprocedure;
    end if;
    implementation:=regexp_replace(pg_get_functiondef(r.oid),
      '^CREATE OR REPLACE FUNCTION public\.', 'CREATE FUNCTION workspace_operations_impl.');
    if implementation=pg_get_functiondef(r.oid) then
      raise exception 'Unexpected operational RPC function definition: %',r.oid::regprocedure;
    end if;
    execute implementation;
    execute format('grant usage on schema workspace_operations_impl to %I',r.owner_name);
    execute format('grant execute on function budget_v2.require_operations_identity() to %I',r.owner_name);
    execute format('alter function workspace_operations_impl.%I(%s) owner to %I',r.proname,
      pg_get_function_identity_arguments(r.oid),r.owner_name);
    execute format('revoke all on function workspace_operations_impl.%I(%s) from public,anon,authenticated',
      r.proname,pg_get_function_identity_arguments(r.oid));

    select coalesce(string_agg(case when r.provariadic<>0 and g=r.pronargs then 'variadic ' else '' end||'$'||g,',' order by g),'')
      into arguments from generate_series(1,r.pronargs) g;
    invocation:=format('workspace_operations_impl.%I(%s)',r.proname,arguments);
    statement:=case when r.proretset then 'return query select * from '||invocation||'; return;'
      when r.prorettype='void'::regtype then 'perform '||invocation||'; return;'
      else 'return '||invocation||';' end;
    volatility:=case r.provolatile when 's' then 'stable' else 'volatile' end;
    execute format('create or replace function public.%I(%s) returns %s language plpgsql %s security definer set search_path=''''
      as %L',r.proname,pg_get_function_arguments(r.oid),pg_get_function_result(r.oid),volatility,
      'begin perform budget_v2.require_operations_identity(); '||statement||' end;');
    protected_count:=protected_count+1;
  end loop;
  if protected_count=0 then raise exception 'Expected existing operational RPCs to protect'; end if;
end;
$boundary$;
