-- Assign a role to an existing active member; never create a login or modify
-- department memberships, profile data, or approval assignments.
create function public.budget_v2_set_workspace_role(p_user uuid,p_role text)
returns void language plpgsql volatile security definer set search_path='' as $$
declare target budget_v2.members%rowtype;
begin
  perform budget_v2.require_workspace_system_admin();
  if p_role is null or p_role not in ('system_admin','finance_manager','portal_roles_only') then
    raise exception 'Select a supported workspace role' using errcode='22023';
  end if;
  perform pg_catalog.pg_advisory_xact_lock(5846927481204435319);
  select * into target from budget_v2.members m where m.user_id=p_user
    and m.active and m.removed_at is null for update;
  if not found then raise exception 'Select an active workspace member' using errcode='P0001'; end if;
  if target.system_admin and p_role<>'system_admin' then
    raise exception 'This account is reserved for System Administration' using errcode='42501';
  end if;
  if target.finance_admin and p_role<>'finance_manager' and not exists(
    select from budget_v2.members m where m.active and m.removed_at is null
      and m.finance_admin and not m.system_admin and m.user_id<>p_user
  ) then
    raise exception 'Assign Finance Manager to another active account first' using errcode='55006';
  end if;
  update budget_v2.members set system_admin=(p_role='system_admin'),finance_admin=(p_role='finance_manager')
    where user_id=p_user;
end;
$$;
revoke all on function public.budget_v2_set_workspace_role(uuid,text) from public,anon,authenticated;
grant execute on function public.budget_v2_set_workspace_role(uuid,text) to authenticated;

-- Keep the last operational Finance seat available if another admin screen
-- suspends, changes, or deletes a member after the role cutover.
create function budget_v2.preserve_last_workspace_finance()
returns trigger language plpgsql security definer set search_path='' as $$
begin
  if old.active and old.removed_at is null and old.finance_admin and not old.system_admin then
    if TG_OP='UPDATE' then
      if new.active and new.removed_at is null and new.finance_admin and not new.system_admin then return new; end if;
    end if;
    perform pg_catalog.pg_advisory_xact_lock(5846927481204435319);
    if not exists(select from budget_v2.members m where m.active and m.removed_at is null
        and m.finance_admin and not m.system_admin and m.user_id<>old.user_id) then
      raise exception 'At least one active Finance Manager without System Administration must remain' using errcode='55006';
    end if;
  end if;
  if TG_OP='DELETE' then return old; end if;
  return new;
end;
$$;
revoke all on function budget_v2.preserve_last_workspace_finance() from public,anon,authenticated;
create trigger workspace_last_finance_update before update of active,removed_at,finance_admin,system_admin on budget_v2.members
for each row execute function budget_v2.preserve_last_workspace_finance();
create trigger workspace_last_finance_delete before delete on budget_v2.members
for each row execute function budget_v2.preserve_last_workspace_finance();
