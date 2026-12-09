create table budget_v2.pras_portal_access (
  user_id uuid primary key references budget_v2.members(user_id) on delete cascade
);

alter table budget_v2.pras_portal_access enable row level security;
revoke all on table budget_v2.pras_portal_access from public, anon, authenticated;

create function public.budget_v2_pras_access()
returns boolean
language sql stable security definer
set search_path = ''
as $$
  select exists (
    select 1
    from budget_v2.members m
    where m.user_id = auth.uid() and m.active and m.removed_at is null
      and (m.system_admin or exists (
        select 1 from budget_v2.pras_portal_access p where p.user_id = m.user_id
      ))
  );
$$;

create function public.budget_v2_pras_portal_grants()
returns uuid[]
language plpgsql stable security definer
set search_path = ''
as $$
begin
  if not public.budget_v2_can_manage_users() then
    raise exception 'Finance Manager or System Administrator permission required' using errcode = '42501';
  end if;

  return array(
    select p.user_id
    from budget_v2.pras_portal_access p
    join budget_v2.members m using (user_id)
    where m.removed_at is null
  );
end;
$$;

create function public.budget_v2_set_pras_portal_access(p_user_id uuid, p_enabled boolean)
returns void
language plpgsql security definer
set search_path = ''
as $$
declare
  target_is_admin boolean;
begin
  if not public.budget_v2_can_manage_users() then
    raise exception 'Finance Manager or System Administrator permission required' using errcode = '42501';
  end if;

  if p_enabled is null then
    raise exception 'Select whether to enable Payments Management access' using errcode = '22023';
  end if;

  select m.system_admin into target_is_admin
  from budget_v2.members m
  where m.user_id = p_user_id and m.removed_at is null
  for update;

  if not found then
    raise exception 'User account is unavailable' using errcode = '22023';
  end if;
  if target_is_admin then
    raise exception 'System Administrators already have Payments Management access' using errcode = '22023';
  end if;

  if p_enabled then
    insert into budget_v2.pras_portal_access (user_id) values (p_user_id)
    on conflict (user_id) do nothing;
  else
    delete from budget_v2.pras_portal_access where user_id = p_user_id;
  end if;
end;
$$;

revoke all on function public.budget_v2_pras_access() from public, anon;
revoke all on function public.budget_v2_pras_portal_grants() from public, anon;
revoke all on function public.budget_v2_set_pras_portal_access(uuid, boolean) from public, anon;
grant execute on function public.budget_v2_pras_access() to authenticated;
grant execute on function public.budget_v2_pras_portal_grants() to authenticated;
grant execute on function public.budget_v2_set_pras_portal_access(uuid, boolean) to authenticated;
