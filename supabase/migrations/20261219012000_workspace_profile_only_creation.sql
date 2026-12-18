begin;

create table if not exists budget_v2.member_contact_profiles (
  user_id uuid primary key references auth.users(id) on delete cascade,
  address text not null check (char_length(address) between 1 and 500)
);
alter table budget_v2.member_contact_profiles enable row level security;
revoke all on budget_v2.member_contact_profiles from public, anon, authenticated, service_role;

create or replace function public.budget_v2_provision_auth_profile(
  p_user_id uuid, p_username text, p_address text
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare v_address text := nullif(btrim(p_address), '');
begin
  if auth.role() is distinct from 'service_role' then
    raise exception 'Service role required' using errcode = '42501';
  end if;
  if char_length(v_address) > 500 then
    raise exception 'Address must be at most 500 characters' using errcode = '22023';
  end if;
  perform public.budget_v2_provision_auth_member(p_user_id, p_username);
  if v_address is not null then
    insert into budget_v2.member_contact_profiles(user_id, address)
    values (p_user_id, v_address);
  end if;
end
$$;
revoke all on function public.budget_v2_provision_auth_profile(uuid, text, text) from public, anon, authenticated;
grant execute on function public.budget_v2_provision_auth_profile(uuid, text, text) to service_role;

commit;
