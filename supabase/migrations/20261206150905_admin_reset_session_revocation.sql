-- Users reset by an administrator may still hold old JWTs. Keep rejecting
-- revoked sessions even after a new password has cleared the temporary gate.
create or replace function workspace_auth_private.first_login_blocks_session()
returns boolean language sql stable security definer set search_path = '' as $$
  with session_claim as (
    select case when auth.jwt()->>'session_id' ~* '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
      then (auth.jwt()->>'session_id')::uuid end as id
  )
  select coalesce(auth.jwt()->'app_metadata'->'workspace_first_login_pending' = 'true'::jsonb, false)
      or exists (
        select 1 from auth.users u
        where u.id = (select auth.uid())
          and (
            u.raw_app_meta_data->'workspace_first_login_pending' = 'true'::jsonb
            or (
              u.raw_app_meta_data->'workspace_admin_reset_revoke' = 'true'::jsonb
              and not exists (
                select 1 from auth.sessions s
                where s.id = (select id from session_claim) and s.user_id = u.id
              )
            )
          )
      );
$$;
