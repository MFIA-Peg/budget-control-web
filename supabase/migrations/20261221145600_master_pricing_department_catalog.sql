begin;
-- Include departments with a verified effective Procurement Officer entry grant.
-- An operational master already receives these leaves; the legacy read/cross-
-- department checks only recognized manually assigned officers.
-- Preserve company resolution, identity verification, and existing access paths.
create or replace function workspace_org_private.pricing_comparison_catalog_department(d bigint)
returns boolean language plpgsql stable set search_path='' as $catalog$
declare company uuid; assignments jsonb;
begin
 if budget_v2.can_access_pricing_department(d,'read') then return true;end if;
 company:=workspace_org_private.pricing_company_for_record(null,d);
 if company is null then return false;end if;
 assignments:=public.budget_v2_my_pricing_assignments();
 return coalesce(
  assignments @> jsonb_build_array(jsonb_build_object(
    'portal','pricing','company_id',company,'department_id',d,'role_code','entry','permission_code','add'))
  or (assignments @> '[{"portal":"pricing","role_code":"entry","permission_code":"add"}]'::jsonb
    and workspace_org_private.pricing_cross_department_officer(auth.uid(),company,d,'add')),false);
end
$catalog$;
revoke all on function workspace_org_private.pricing_comparison_catalog_department(bigint) from public,anon,authenticated;
commit;
