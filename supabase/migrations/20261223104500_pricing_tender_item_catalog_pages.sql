-- Item catalog search and exact reconciliation; avoids all-item downloads.
begin;
create index if not exists pricing_catalog_code_identity_idx on budget_v2.pricing_item_master(budget_v2.pricing_catalog_identity(item_code)) where active and item_code is not null;
create index if not exists pricing_catalog_name_identity_idx on budget_v2.pricing_item_master(budget_v2.pricing_catalog_identity(description)) where active and item_code is not null;
CREATE FUNCTION public.budget_v2_pricing_tender_entry_context()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 perform budget_v2.require_operations_identity();
 if not exists(select 1 from budget_v2.members m join budget_v2.pricing_members p using(user_id)
  where m.user_id=auth.uid() and m.active and p.active and p.can_read
  and (m.finance_admin and m.system_admin or exists(select 1 from budget_v2.member_department_access a where a.user_id=m.user_id and a.can_view))) and not (public.budget_v2_my_pricing_assignments() @> '[{"portal":"pricing","role_code":"entry","permission_code":"add"}]'::jsonb) then raise exception 'No department Supplier Pricing access';end if;
 return (with allowed as materialized (
 select d.id from budget_v2.departments d where workspace_org_private.pricing_comparison_catalog_department(d.id)
 union all select null::bigint where workspace_org_private.pricing_comparison_catalog_department(null)
) select jsonb_build_object('orders',coalesce((select jsonb_agg(jsonb_build_object('id',o.id,'code',o.code,'project_id',o.project_id,'customer_id',o.customer_id,'department_id',o.primary_department_id,'order_number',o.order_number,'department_ids',array(select distinct x.id from (select o.primary_department_id as id union all select od.department_id from budget_v2.order_departments od where od.order_id=o.id) x where x.id is not null and exists(select 1 from allowed a where a.id=x.id))) order by o.code)
 from budget_v2.orders o where exists(select 1 from allowed a where a.id is not distinct from coalesce(o.primary_department_id,(select p.department_id from budget_v2.projects p where p.id=o.project_id))) or exists(select 1 from budget_v2.order_departments od where od.order_id=o.id and exists(select 1 from allowed a where a.id is not distinct from od.department_id))),'[]'::jsonb),
'item_groups',coalesce((select jsonb_agg(jsonb_build_object('id',id,'name',name,'parent_group_id',parent_group_id) order by name)
 from budget_v2.pricing_item_groups where active),'[]'::jsonb)));
end $function$;
revoke all on function public.budget_v2_pricing_tender_entry_context() from public,anon,authenticated;
grant execute on function public.budget_v2_pricing_tender_entry_context() to authenticated;
create function workspace_operations_impl.pricing_tender_catalog_read_guard() returns void language plpgsql stable set search_path='' as $fn$
begin
 perform budget_v2.require_operations_identity();
 if not exists(select 1 from budget_v2.members m join budget_v2.pricing_members p using(user_id)
  where m.user_id=auth.uid() and m.active and p.active and p.can_read
  and (m.finance_admin and m.system_admin or exists(select 1 from budget_v2.member_department_access a where a.user_id=m.user_id and a.can_view))) and not (public.budget_v2_my_pricing_assignments() @> '[{"portal":"pricing","role_code":"entry","permission_code":"add"}]'::jsonb) then raise exception 'No department Supplier Pricing access';end if;
end $fn$;
revoke all on function workspace_operations_impl.pricing_tender_catalog_read_guard() from public,anon,authenticated;
create function public.budget_v2_pricing_tender_item_catalog_page(p_search text default '',p_before_id bigint default null,p_limit integer default 50)
returns jsonb language plpgsql stable security definer set search_path='' as $fn$
declare result jsonb;term text:=coalesce(budget_v2.pricing_catalog_identity(p_search),'');
begin
 perform workspace_operations_impl.pricing_tender_catalog_read_guard();
 if length(coalesce(p_search,''))>400 or p_limit is null or p_limit not between 1 and 50 or coalesce(p_before_id,1)<=0 then raise exception 'Invalid item catalog search' using errcode='22023';end if;
 with bounded as materialized(select i.id,i.item_code,i.description,i.unit,g.name main_group,s.name sub_group
 from budget_v2.pricing_item_master i left join budget_v2.pricing_item_groups g on g.id=i.main_group_id left join budget_v2.pricing_item_groups s on s.id=i.sub_group_id
 where i.active and i.item_code is not null and (p_before_id is null or i.id<p_before_id)
 and (term='' or strpos(budget_v2.pricing_catalog_identity(i.item_code),term)>0 or strpos(budget_v2.pricing_catalog_identity(i.description),term)>0)
 order by i.id desc limit p_limit+1), displayed as materialized(select * from bounded order by id desc limit p_limit)
 select jsonb_build_object('rows',coalesce((select jsonb_agg(to_jsonb(x) order by id desc) from displayed x),'[]'::jsonb),'next_before_id',case when (select count(*) from bounded)>p_limit then (select min(id)::text from displayed) end) into result;
 return result;
end $fn$;
revoke all on function public.budget_v2_pricing_tender_item_catalog_page(text,bigint,integer) from public,anon,authenticated;
grant execute on function public.budget_v2_pricing_tender_item_catalog_page(text,bigint,integer) to authenticated;
create function public.budget_v2_pricing_tender_item_catalog_matches(p_codes text[] default '{}',p_names text[] default '{}')
returns jsonb language plpgsql stable security definer set search_path='' as $fn$
declare result jsonb;
begin
 perform workspace_operations_impl.pricing_tender_catalog_read_guard();
 if coalesce(cardinality(p_codes),0)>100 or coalesce(cardinality(p_names),0)>100 or exists(select 1 from unnest(p_codes) c where length(c)>150) or exists(select 1 from unnest(p_names) n where length(n)>400) then raise exception 'Invalid item identity lookup' using errcode='22023';end if;
 with matches as materialized (
 select i.id,i.item_code,i.description,i.unit,g.name main_group,s.name sub_group
 from budget_v2.pricing_item_master i left join budget_v2.pricing_item_groups g on g.id=i.main_group_id left join budget_v2.pricing_item_groups s on s.id=i.sub_group_id
 where i.active and i.item_code is not null
 and (budget_v2.pricing_catalog_identity(i.item_code) in (select budget_v2.pricing_catalog_identity(c) from unnest(p_codes) c)
 or budget_v2.pricing_catalog_identity(i.description) in (select budget_v2.pricing_catalog_identity(n) from unnest(p_names) n))
 order by i.id limit 1001
 )
 select coalesce(jsonb_agg(to_jsonb(x) order by id),'[]'::jsonb) into result from matches x;
 if jsonb_array_length(result)>1000 then raise exception 'Too many matches for an item identity; ask Shared Data administrator to resolve duplicates.' using errcode='22023';end if;
 return result;
end $fn$;
revoke all on function public.budget_v2_pricing_tender_item_catalog_matches(text[],text[]) from public,anon,authenticated;
grant execute on function public.budget_v2_pricing_tender_item_catalog_matches(text[],text[]) to authenticated;
commit;
