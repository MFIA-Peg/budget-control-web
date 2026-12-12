CREATE FUNCTION public.budget_v2_user_portal_department_permissions_batch(p_emails text[])
RETURNS jsonb
LANGUAGE plpgsql
STABLE SECURITY INVOKER
SET search_path = ''
AS $function$
DECLARE
  email text;
  permissions jsonb;
  result jsonb := '[]'::jsonb;
BEGIN
  IF array_ndims(p_emails) IS DISTINCT FROM 1
    OR cardinality(p_emails) NOT BETWEEN 1 AND 20 THEN
    RAISE EXCEPTION 'Send between 1 and 20 member emails' USING ERRCODE = '22023';
  END IF;

  FOREACH email IN ARRAY p_emails LOOP
    IF email IS NULL OR btrim(email) = '' OR length(email) > 254 THEN
      RAISE EXCEPTION 'Invalid member email' USING ERRCODE = '22023';
    END IF;

    BEGIN
      permissions := public.budget_v2_user_portal_department_permissions(email);
    EXCEPTION WHEN raise_exception THEN
      IF SQLERRM <> 'Verified member not found' THEN
        RAISE;
      END IF;
      permissions := NULL;
    END;

    result := result || jsonb_build_array(permissions);
  END LOOP;

  RETURN result;
END
$function$;

REVOKE ALL ON FUNCTION public.budget_v2_user_portal_department_permissions_batch(text[]) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.budget_v2_user_portal_department_permissions_batch(text[]) TO authenticated;
