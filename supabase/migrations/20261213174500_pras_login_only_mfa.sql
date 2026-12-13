CREATE OR REPLACE FUNCTION pras_private.base_review_mfa_ok()
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  select coalesce(auth.jwt()->>'aal' = 'aal2', false)
    and exists (
      select 1 from auth.sessions s
      where s.id = nullif(auth.jwt()->>'session_id','')::uuid and s.user_id = auth.uid()
        and (s.not_after is null or s.not_after > now())
    )
    and exists (
      select 1 from jsonb_array_elements(coalesce(auth.jwt()->'amr','[]'::jsonb)) method
      where method->>'method' in ('totp','mfa/totp')
    )
    and exists (select 1 from auth.mfa_factors f where f.user_id = auth.uid() and f.status = 'verified');
$function$;

-- Retain this private name for existing procedures. They now use the sign-in TOTP and active PRAS session.
create or replace function pras_private.recent_review_totp()
returns boolean language sql stable set search_path='' as $$
  select pras_private.review_mfa_ok();
$$;
