begin;

create or replace function public.budget_v2_user_contact_profile(p_user_id uuid)
returns jsonb language plpgsql stable security definer set search_path = ''
as $$
declare v_result jsonb;
begin
  if public.budget_v2_can_manage_users() is distinct from true then
    raise exception 'Verified System Administrator permission required' using errcode = '42501';
  end if;
  select jsonb_build_object('name', coalesce(nullif(m.display_name,''),m.username),'address',c.address)
  into v_result
  from budget_v2.members m left join budget_v2.member_contact_profiles c using (user_id)
  where m.user_id = p_user_id and m.removed_at is null;
  if not found then raise exception 'User not found' using errcode = 'P0002'; end if;
  return v_result;
end
$$;

create or replace function public.budget_v2_save_user_contact_profile(
 p_user_id uuid, p_name text, p_address text, p_expected_name text, p_expected_address text
)
returns jsonb language plpgsql security definer set search_path = ''
as $$
declare
  v_name text := btrim(p_name);
  v_address text := nullif(btrim(p_address),'');
  v_old_name text;
  v_old_address text;
begin
  if public.budget_v2_can_manage_users() is distinct from true then
    raise exception 'Verified System Administrator permission required' using errcode = '42501';
  end if;
  if v_name is null or char_length(v_name) not between 3 and 60 or v_name ~ '[[:cntrl:]]' then
    raise exception 'Enter a name of 3–60 characters' using errcode = '22023';
  end if;
  if char_length(v_address) > 500 then
    raise exception 'Enter an address of at most 500 characters' using errcode = '22023';
  end if;
  select coalesce(nullif(m.display_name,''),m.username) into v_old_name
  from budget_v2.members m where m.user_id = p_user_id and m.removed_at is null for update;
  if not found then raise exception 'User not found' using errcode = 'P0002'; end if;
  select c.address into v_old_address from budget_v2.member_contact_profiles c where c.user_id = p_user_id;
  if p_expected_name is distinct from v_old_name or p_expected_address is distinct from v_old_address then
    raise exception 'User details changed. Reload and try again.' using errcode = '40001';
  end if;
  if v_name is distinct from v_old_name then
    update budget_v2.members set display_name = v_name where user_id = p_user_id;
  end if;
  if v_address is distinct from v_old_address then
    if v_address is null then
      delete from budget_v2.member_contact_profiles where user_id = p_user_id;
    else
      insert into budget_v2.member_contact_profiles(user_id,address) values(p_user_id,v_address)
      on conflict(user_id) do update set address=excluded.address;
    end if;
  end if;
  return jsonb_build_object('name',v_name,'address',v_address);
end
$$;
revoke all on function public.budget_v2_user_contact_profile(uuid) from public, anon;
revoke all on function public.budget_v2_save_user_contact_profile(uuid,text,text,text,text) from public, anon;
grant execute on function public.budget_v2_user_contact_profile(uuid) to authenticated;
grant execute on function public.budget_v2_save_user_contact_profile(uuid,text,text,text,text) to authenticated;
commit;
