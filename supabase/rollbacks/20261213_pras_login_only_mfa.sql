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
    and exists (select 1 from auth.mfa_factors f where f.user_id = auth.uid() and f.status = 'verified');
$function$;

CREATE OR REPLACE FUNCTION pras_private.recent_review_totp()
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  select exists (
    select 1 from jsonb_array_elements(coalesce(auth.jwt()->'amr','[]'::jsonb)) method
    where method->>'method' in ('totp','mfa/totp')
      and (method->>'timestamp')::numeric between extract(epoch from now() - interval '5 minutes') and extract(epoch from now() + interval '5 seconds')
  );
$function$;
