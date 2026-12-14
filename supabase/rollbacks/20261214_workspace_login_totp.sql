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
  end if;
end;
$function$;
