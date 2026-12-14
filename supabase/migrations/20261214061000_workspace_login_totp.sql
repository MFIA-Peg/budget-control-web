CREATE OR REPLACE FUNCTION workspace_auth_private.first_login_pre_request()
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
begin
  if current_user = 'authenticated' then
    if workspace_auth_private.first_login_blocks_session() then
      raise sqlstate 'PT403' using message = 'Set a new password at Workspace Home before using the portals.';
    end if;
    if coalesce(auth.jwt()->>'aal','') <> 'aal2' or not exists (
      select 1 from jsonb_array_elements(coalesce(auth.jwt()->'amr','[]'::jsonb)) method
      where method->>'method' in ('totp','mfa/totp')
    ) then
      raise sqlstate 'PT403' using message = 'Verify your sign-in at Workspace Home before using the portals.';
    end if;
  end if;
end;
$function$;
