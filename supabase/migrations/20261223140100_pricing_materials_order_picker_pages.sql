-- The Materials by Client Purchase Request report needs its own read scope:
-- open orders are available to existing readers, closed orders only when a
-- permitted comparison is reportable. This is not the creator catalog.
begin;
create index if not exists pricing_materials_comparisons_order_id_idx
 on budget_v2.pricing_comparisons(target_order_id,id) where not coalesce(is_preliminary,false);
create index if not exists pricing_materials_completed_routes_comparison_idx
 on budget_v2.pricing_line_routes(comparison_id) where stage='completed' and nullif(btrim(po_reference),'') is not null;

create function public.budget_v2_pricing_materials_order_catalog_page(
 p_search text default '',p_before_id bigint default null,p_limit integer default 50
) returns jsonb
language plpgsql stable security definer set search_path='' as $fn$
declare allowed bigint[]; term text:=lower(btrim(coalesce(p_search,''))); result jsonb;
begin
 perform budget_v2.require_operations_identity();
 if auth.uid() is null or workspace_auth_private.first_login_blocks_session()
    or auth.jwt()->>'aal' is distinct from 'aal2'
    or not exists(select 1 from jsonb_array_elements(
      case when jsonb_typeof(auth.jwt()->'amr')='array' then auth.jwt()->'amr' else '[]'::jsonb end
    ) a where a->>'method' in ('totp','mfa/totp')) then
  raise exception 'Verified sign-in required' using errcode='42501';
 end if;
 if not exists(select 1 from budget_v2.members m join budget_v2.pricing_members p using(user_id)
  where m.user_id=auth.uid() and m.active and p.active and p.can_read) and not workspace_org_private.finance_solo_any() then
  raise exception 'Supplier Pricing read permission required' using errcode='42501';
 end if;
 if length(coalesce(p_search,''))>200 or p_limit is null or p_limit not between 1 and 50 or coalesce(p_before_id,1)<=0 then
  raise exception 'Invalid purchase order search' using errcode='22023';
 end if;
 select coalesce(array_agg(a.id),'{}'::bigint[]) into allowed
 from (select d.id from budget_v2.departments d where budget_v2.can_access_pricing_department(d.id,'read')
   union all select null::bigint where budget_v2.can_access_pricing_department(null,'read')) a;

 with bounded as materialized (
  select o.id,o.code,o.order_number,o.closed_at is not null closed
  from budget_v2.orders o left join budget_v2.projects p on p.id=o.project_id
  where (p_before_id is null or o.id<p_before_id)
   and (term='' or strpos(lower(concat_ws(' · ',o.code,
      case when o.order_number is distinct from o.code then o.order_number end,
      case when o.closed_at is not null then 'Closed' end)),term)>0)
   and (array_position(allowed,coalesce(o.primary_department_id,p.department_id)) is not null
    or exists(select 1 from budget_v2.order_departments od where od.order_id=o.id
      and array_position(allowed,od.department_id) is not null))
   and (o.closed_at is null or exists(
    select 1 from central_read.pricing_comparisons() c
    where c.target_order_id=o.id and not coalesce(c.is_preliminary,false)
    and (c.status in ('draft','submitted','pending_approval','returned','approved','line_workflow')
      or (c.status='rejected' and exists(select 1 from budget_v2.pricing_line_routes r
        where r.comparison_id=c.id and r.stage='completed' and nullif(btrim(r.po_reference),'') is not null)))
    and array_position(allowed,c.department_id) is not null))
  order by o.id desc limit p_limit+1
 ), shown as materialized(select * from bounded order by id desc limit p_limit)
 select jsonb_build_object('rows',coalesce((select jsonb_agg(jsonb_build_object(
  'id',id::text,'code',code,'order_number',order_number,'closed',closed) order by id desc) from shown),'[]'::jsonb),
   'next_before_id',case when (select count(*) from bounded)>p_limit then (select min(id)::text from shown) end)
 into result;
 return result;
end $fn$;
revoke all on function public.budget_v2_pricing_materials_order_catalog_page(text,bigint,integer) from public,anon,authenticated;
grant execute on function public.budget_v2_pricing_materials_order_catalog_page(text,bigint,integer) to authenticated;
commit;
