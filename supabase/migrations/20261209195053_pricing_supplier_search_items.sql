-- Catalog suggestion for internal pricing roles: at most 20 item names, no
-- supplier identities, prices, customer records, order metadata, or IDs.
create function public.budget_v2_pricing_supplier_search_items(p_query text)
returns jsonb language plpgsql stable security definer set search_path='' as $fn$
declare actor uuid:=auth.uid(); needle text:=lower(btrim(coalesce(p_query,'')));
begin
 if actor is null or workspace_auth_private.first_login_blocks_session()
 or not exists(select 1 from budget_v2.members m where m.user_id=actor and m.active and m.removed_at is null and (
  m.finance_admin or exists(select 1 from budget_v2.pricing_members a where a.user_id=actor and a.active
      and (a.can_enter or a.can_read or a.can_review or a.can_approve))
  or exists(select 1 from budget_v2.pricing_po_issuers i where i.user_id=actor)
 )) then raise exception 'Supplier Pricing access required' using errcode='42501'; end if;
 if length(needle) not between 2 and 140 then return '[]'::jsonb; end if;
 return (select coalesce(jsonb_agg(s.name order by s.prefix desc,s.name),'[]'::jsonb) from (
  select distinct left(btrim(i.description),140) as name,
   starts_with(lower(btrim(i.description)),needle) as prefix
  from budget_v2.pricing_item_master i where i.active and strpos(lower(i.description),needle)>0
  order by prefix desc,name limit 20
 ) s);
end
$fn$;
revoke all on function public.budget_v2_pricing_supplier_search_items(text) from public,anon,authenticated;
grant execute on function public.budget_v2_pricing_supplier_search_items(text) to authenticated;
notify pgrst,'reload schema';
