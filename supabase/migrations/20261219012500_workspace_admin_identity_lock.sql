create function budget_v2.protect_system_admin_member()
returns trigger language plpgsql set search_path='' as $$
begin
  if old.system_admin then
    if TG_OP='DELETE' then
      raise exception 'System Administrator cannot be removed' using errcode='42501';
    end if;
    if (to_jsonb(old) - 'username') is distinct from (to_jsonb(new) - 'username') then
      raise exception 'System Administrator role and account settings are locked' using errcode='42501';
    end if;
  end if;
  if TG_OP='DELETE' then return old; end if;
  return new;
end $$;
revoke all on function budget_v2.protect_system_admin_member() from public,anon,authenticated;
create trigger system_admin_member_identity_only before update or delete on budget_v2.members
  for each row execute function budget_v2.protect_system_admin_member();

create function budget_v2.protect_system_admin_grants()
returns trigger language plpgsql security definer set search_path='' as $$
declare before_id uuid; after_id uuid;
begin
  if TG_OP <> 'INSERT' then before_id := old.user_id; end if;
  if TG_OP <> 'DELETE' then after_id := new.user_id; end if;
  if exists(select 1 from budget_v2.members m where m.system_admin and m.user_id in (before_id,after_id)) then
    raise exception 'System Administrator portal grants are locked' using errcode='42501';
  end if;
  if TG_OP='DELETE' then return old; end if;
  return new;
end $$;
revoke all on function budget_v2.protect_system_admin_grants() from public,anon,authenticated;
do $guards$
declare r regclass;
begin
  foreach r in array array[
    'budget_v2.member_contact_profiles'::regclass,'budget_v2.member_department_access'::regclass,
    'budget_v2.portal_department_permissions'::regclass,'budget_v2.pras_portal_access'::regclass,
    'budget_v2.pricing_members'::regclass,'budget_v2.pricing_finance_overlap_grants'::regclass,
    'budget_v2.pricing_po_issuers'::regclass,'budget_v2.pricing_project_managers'::regclass,
    'pras_private.functional_access_users'::regclass,'pras_private.functional_assignments'::regclass,
    -- Project manager assignments are a view over functional_assignments, guarded above.
    'pras_private.requester_departments'::regclass,
    'pras_private.beneficiary_review_roles'::regclass,'budget_dashboard_private.allowed_users'::regclass,
    'budget_dashboard_private.project_editors'::regclass
  ] loop
    execute format('create trigger system_admin_grants_locked before insert or update or delete on %s for each row execute function budget_v2.protect_system_admin_grants()',r);
  end loop;
end $guards$;

create function public.budget_v2_save_own_admin_username(p_username text,p_expected_username text)
returns text language plpgsql security definer set search_path='' as $$
declare v_self uuid := auth.uid(); v_before text; v_next text := btrim(p_username);
begin
  perform budget_v2.require_workspace_system_admin();
  if v_next is null or char_length(v_next) not between 3 and 60 or v_next ~ '[[:cntrl:]]' then
    raise exception 'Enter a username of 3–60 characters' using errcode='22023';
  end if;
  perform pg_advisory_xact_lock(5846927481204435319);
  select m.username into strict v_before from budget_v2.members m
    where m.user_id=v_self and m.system_admin and m.active and m.removed_at is null for update;
  if p_expected_username is distinct from v_before then
    raise exception 'Username changed. Reload and try again.' using errcode='40001';
  end if;
  if exists(select 1 from budget_v2.members m where lower(m.username)=lower(v_next) and m.user_id<>v_self) then
    raise exception 'This username is already in use' using errcode='23505';
  end if;
  update budget_v2.members set username=v_next where user_id=v_self;
  return v_next;
end $$;
revoke all on function public.budget_v2_save_own_admin_username(text,text) from public,anon;
grant execute on function public.budget_v2_save_own_admin_username(text,text) to authenticated;
