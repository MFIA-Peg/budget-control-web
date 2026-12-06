-- Keep the status in server-owned Auth metadata, never in editable user_metadata.
create schema if not exists workspace_auth_private;
revoke all on schema workspace_auth_private from public, anon;
grant usage on schema workspace_auth_private to authenticated, service_role;

create or replace function workspace_auth_private.first_login_blocks_session()
returns boolean language sql stable security definer set search_path = '' as $$
  select coalesce(auth.jwt()->'app_metadata'->'workspace_first_login_pending' = 'true'::jsonb, false)
      or exists (
        select 1 from auth.users u
        where u.id = (select auth.uid())
          and u.raw_app_meta_data->'workspace_first_login_pending' = 'true'::jsonb
      );
$$;
revoke all on function workspace_auth_private.first_login_blocks_session() from public, anon;
grant execute on function workspace_auth_private.first_login_blocks_session() to authenticated;

create or replace function workspace_auth_private.first_login_pre_request()
returns void language plpgsql set search_path = '' as $$
begin
  if current_user = 'authenticated' then
    if workspace_auth_private.first_login_blocks_session() then
      raise sqlstate 'PT403' using message = 'Set a new password at Workspace Home before using the portals.';
    end if;
  end if;
end;
$$;
revoke all on function workspace_auth_private.first_login_pre_request() from public;
grant usage on schema workspace_auth_private to anon;
grant execute on function workspace_auth_private.first_login_pre_request() to anon, authenticated, service_role;

-- The published Edge Function is the only caller. Check the generation recorded by GoTrue so a
-- competing admin password reissue cannot release the gate.
create or replace function workspace_auth_private.complete_first_login(p_user_id uuid, p_generation uuid)
returns boolean language plpgsql security definer set search_path = '' as $$
begin
  update auth.users
  set raw_app_meta_data = raw_app_meta_data - 'workspace_first_login_pending' - 'workspace_first_login_generation'
  where id = p_user_id and raw_app_meta_data->>'workspace_first_login_generation' = p_generation::text
    and raw_app_meta_data->'workspace_first_login_pending' = 'true'::jsonb;
  return found;
end;
$$;
revoke all on function workspace_auth_private.complete_first_login(uuid,uuid) from public, anon, authenticated;
grant execute on function workspace_auth_private.complete_first_login(uuid,uuid) to service_role;

create or replace function public.budget_v2_complete_first_login(p_user_id uuid, p_generation uuid)
returns boolean language sql set search_path = '' as $$
  select workspace_auth_private.complete_first_login(p_user_id, p_generation);
$$;
revoke all on function public.budget_v2_complete_first_login(uuid,uuid) from public, anon, authenticated;
grant execute on function public.budget_v2_complete_first_login(uuid,uuid) to service_role;

do $$
begin
  if exists (
    select 1 from pg_catalog.pg_db_role_setting s
    join pg_catalog.pg_roles r on r.oid = s.setrole
    cross join lateral unnest(s.setconfig) c(setting)
    where r.rolname = 'authenticator' and c.setting like 'pgrst.db_pre_request=%'
      and c.setting <> 'pgrst.db_pre_request=workspace_auth_private.first_login_pre_request'
  ) then
    raise exception 'The Data API already has a pre-request hook; combine the checks before rollout.';
  end if;
end;
$$;

-- Storage and Realtime do not call the PostgREST pre-request hook.
create policy workspace_first_login_storage_objects on storage.objects
  as restrictive for all to authenticated
  using (not (select workspace_auth_private.first_login_blocks_session()))
  with check (not (select workspace_auth_private.first_login_blocks_session()));
create policy workspace_first_login_storage_buckets on storage.buckets
  as restrictive for all to authenticated
  using (not (select workspace_auth_private.first_login_blocks_session()))
  with check (not (select workspace_auth_private.first_login_blocks_session()));

do $$
declare t record;
begin
  for t in
    select p.schemaname, p.tablename, c.relrowsecurity
    from pg_catalog.pg_publication_tables p
    join pg_catalog.pg_namespace n on n.nspname = p.schemaname
    join pg_catalog.pg_class c on c.relnamespace = n.oid and c.relname = p.tablename
    where p.pubname = 'supabase_realtime'
  loop
    if t.schemaname = 'storage' and t.tablename in ('objects','buckets') then continue; end if;
    if not t.relrowsecurity then
      raise exception 'Test first-login access for Realtime %.% before rollout.', t.schemaname,t.tablename;
    end if;
    execute format('create policy workspace_first_login_realtime on %I.%I as restrictive for select to authenticated using (not (select workspace_auth_private.first_login_blocks_session()))',t.schemaname,t.tablename);
  end loop;
  if to_regclass('realtime.messages') is not null then
    execute 'create policy workspace_first_login_realtime on realtime.messages as restrictive for all to authenticated using (not (select workspace_auth_private.first_login_blocks_session())) with check (not (select workspace_auth_private.first_login_blocks_session()))';
  end if;
end;
$$;

alter role authenticator set pgrst.db_pre_request = 'workspace_auth_private.first_login_pre_request';
notify pgrst, 'reload config';
notify pgrst, 'reload schema';
