-- Comparison entry: bounded, permission-scoped customer/project/order lookups.
-- Keep the two old catalogs' visibility intersection and eligible department array:
-- no new access, write paths or workflow changes.
begin;
create index if not exists pricing_lookup_orders_customer_project_id_idx
 on budget_v2.orders(customer_id,project_id,id desc);
create index if not exists pricing_lookup_projects_customer_id_idx
 on budget_v2.projects(customer_id,id desc);
create index if not exists pricing_lookup_order_departments_order_dept_idx
 on budget_v2.order_departments(order_id,department_id);
create index if not exists pricing_lookup_project_departments_project_dept_idx
 on budget_v2.project_departments(project_id,department_id);
create index if not exists pricing_lookup_department_customers_customer_dept_idx
 on budget_v2.department_customers(customer_id,department_id);

-- The ordinary Data API already requires TOTP AAL2 and cleared first-login
-- state. Make these checks explicit on the new endpoints as defense in depth.
create function workspace_operations_impl.pricing_lookup_guard() returns void
language plpgsql stable set search_path='' as $fn$
begin
 perform workspace_operations_impl.pricing_tender_catalog_read_guard();
 if auth.uid() is null or workspace_auth_private.first_login_blocks_session()
    or auth.jwt()->>'aal' is distinct from 'aal2'
    or not exists(select 1 from jsonb_array_elements(
      case when jsonb_typeof(auth.jwt()->'amr')='array' then auth.jwt()->'amr' else '[]'::jsonb end
    ) a where a->>'method' in ('totp','mfa/totp')) then
  raise exception 'Verified sign-in required' using errcode='42501';
 end if;
end $fn$;
revoke all on function workspace_operations_impl.pricing_lookup_guard() from public,anon,authenticated;

create function workspace_operations_impl.pricing_lookup_allowed() returns bigint[]
language sql stable set search_path='' as $fn$
 select coalesce(array_agg(a.id),'{}'::bigint[])
 from (select d.id from budget_v2.departments d
   where workspace_org_private.pricing_comparison_catalog_department(d.id)
   union all select null::bigint where workspace_org_private.pricing_comparison_catalog_department(null)) a
$fn$;
revoke all on function workspace_operations_impl.pricing_lookup_allowed() from public,anon,authenticated;

create function workspace_operations_impl.pricing_lookup_project_visible(p_id bigint,p_department bigint,p_allowed bigint[]) returns boolean
language sql stable set search_path='' as $fn$
 select array_position(p_allowed,p_department) is not null
    or exists(select 1 from budget_v2.project_departments pd
      where pd.project_id=p_id and array_position(p_allowed,pd.department_id) is not null)
$fn$;
revoke all on function workspace_operations_impl.pricing_lookup_project_visible(bigint,bigint,bigint[]) from public,anon,authenticated;

create function workspace_operations_impl.pricing_lookup_customer_visible(p_id bigint,p_allowed bigint[]) returns boolean
language sql stable set search_path='' as $fn$
 select exists(select 1 from budget_v2.projects p where p.customer_id=p_id
   and workspace_operations_impl.pricing_lookup_project_visible(p.id,p.department_id,p_allowed))
 or exists(select 1 from budget_v2.department_customers dc
   where dc.customer_id=p_id and array_position(p_allowed,dc.department_id) is not null)
$fn$;
revoke all on function workspace_operations_impl.pricing_lookup_customer_visible(bigint,bigint[]) from public,anon,authenticated;

-- Old tender catalog exposed only order-specific authorized departments,
-- not an inferred project fallback; preserve that precise eligibility.
create function workspace_operations_impl.pricing_lookup_order_eligible(p_id bigint,p_department bigint,p_allowed bigint[]) returns boolean
language sql stable set search_path='' as $fn$
 select (p_department is not null and p_department=any(p_allowed) is true)
 or exists(select 1 from budget_v2.order_departments od where od.order_id=p_id
     and od.department_id is not null and od.department_id=any(p_allowed))
$fn$;
revoke all on function workspace_operations_impl.pricing_lookup_order_eligible(bigint,bigint,bigint[]) from public,anon,authenticated;

create function workspace_operations_impl.pricing_lookup_order_json(
 p_id bigint,p_code text,p_number text,p_customer bigint,p_project bigint,p_department bigint,p_allowed bigint[]
) returns jsonb
language sql stable set search_path='' as $fn$
 select jsonb_build_object('id',p_id::text,'code',p_code,'order_number',p_number,
   'customer_id',p_customer::text,'project_id',p_project::text,'department_id',p_department::text,
   'department_ids',array(select distinct x.id::text from
      (select p_department as id union all select od.department_id from budget_v2.order_departments od where od.order_id=p_id) x
      where x.id is not null and x.id=any(p_allowed) order by x.id::text))
$fn$;
revoke all on function workspace_operations_impl.pricing_lookup_order_json(bigint,text,text,bigint,bigint,bigint,bigint[]) from public,anon,authenticated;

create function public.budget_v2_pricing_tender_lookup_context() returns jsonb
language plpgsql stable security definer set search_path='' as $fn$
declare allowed bigint[];
begin
 perform workspace_operations_impl.pricing_lookup_guard();
 allowed:=workspace_operations_impl.pricing_lookup_allowed();
 return jsonb_build_object(
  'departments',coalesce((select jsonb_agg(jsonb_build_object('id',d.id::text,'name',d.name,
   'company_id',workspace_org_private.pricing_company_for_record(null,d.id)) order by d.name,d.id)
   from budget_v2.departments d where d.id=any(allowed)),'[]'::jsonb),
  'categories',public.budget_v2_pricing_categories(),
  'item_groups',coalesce((select jsonb_agg(jsonb_build_object('id',id,'name',name,'parent_group_id',parent_group_id) order by name,id)
   from budget_v2.pricing_item_groups where active),'[]'::jsonb));
end $fn$;
revoke all on function public.budget_v2_pricing_tender_lookup_context() from public,anon,authenticated;
grant execute on function public.budget_v2_pricing_tender_lookup_context() to authenticated;

create function public.budget_v2_pricing_tender_lookup_page(
 p_kind text,p_customer_id bigint default null,p_project_id bigint default null,
 p_search text default '',p_before_id bigint default null,p_limit integer default 50
) returns jsonb
language plpgsql stable security definer set search_path='' as $fn$
declare allowed bigint[]; term text:=lower(btrim(coalesce(p_search,''))); result jsonb;
begin
 perform workspace_operations_impl.pricing_lookup_guard();
 if p_kind is null or p_kind not in ('customer','project','order')
   or length(coalesce(p_search,''))>200 or p_limit is null or p_limit not between 1 and 50
   or coalesce(p_before_id,1)<=0
   or (p_kind='customer' and (p_customer_id is not null or p_project_id is not null))
   or (p_kind='project' and (coalesce(p_customer_id,0)<=0 or p_project_id is not null))
   or (p_kind='order' and (coalesce(p_customer_id,0)<=0 or coalesce(p_project_id,0)<=0)) then
   raise exception 'Invalid catalog search or scope' using errcode='22023';
 end if;
 allowed:=workspace_operations_impl.pricing_lookup_allowed();
 if p_kind in ('project','order') and not exists(select 1 from budget_v2.customers c
    where c.id=p_customer_id and workspace_operations_impl.pricing_lookup_customer_visible(c.id,allowed)) then
   return '{"rows":[],"next_before_id":null}'::jsonb;
 end if;
 if p_kind='order' and not exists(select 1 from budget_v2.projects p
    where p.id=p_project_id and workspace_operations_impl.pricing_lookup_project_visible(p.id,p.department_id,allowed)) then
   return '{"rows":[],"next_before_id":null}'::jsonb;
 end if;

 if p_kind='customer' then
  with bounded as materialized(select c.id,c.name
   from budget_v2.customers c
   where (p_before_id is null or c.id<p_before_id)
    and (term='' or strpos(lower(c.name),term)>0)
    and workspace_operations_impl.pricing_lookup_customer_visible(c.id,allowed)
    and exists(select 1 from budget_v2.orders o where o.customer_id=c.id and o.project_id is not null
       and workspace_operations_impl.pricing_lookup_order_eligible(o.id,o.primary_department_id,allowed))
   order by c.id desc limit p_limit+1), shown as materialized(select * from bounded order by id desc limit p_limit)
  select jsonb_build_object('rows',coalesce((select jsonb_agg(jsonb_build_object('id',id::text,'name',name) order by id desc) from shown),'[]'::jsonb),
    'next_before_id',case when (select count(*) from bounded)>p_limit then (select min(id)::text from shown) end) into result;
 elsif p_kind='project' then
  with bounded as materialized(select p.id,p.name
   from budget_v2.projects p
   where (p_before_id is null or p.id<p_before_id)
    and (term='' or strpos(lower(p.name),term)>0)
    and workspace_operations_impl.pricing_lookup_project_visible(p.id,p.department_id,allowed)
    and exists(select 1 from budget_v2.orders o where o.customer_id=p_customer_id and o.project_id=p.id
       and workspace_operations_impl.pricing_lookup_order_eligible(o.id,o.primary_department_id,allowed))
   order by p.id desc limit p_limit+1), shown as materialized(select * from bounded order by id desc limit p_limit)
  select jsonb_build_object('rows',coalesce((select jsonb_agg(jsonb_build_object('id',id::text,'name',name) order by id desc) from shown),'[]'::jsonb),
    'next_before_id',case when (select count(*) from bounded)>p_limit then (select min(id)::text from shown) end) into result;
 else
  with bounded as materialized(select o.id,o.code,o.order_number,o.customer_id,o.project_id,o.primary_department_id
   from budget_v2.orders o
   where o.customer_id=p_customer_id and o.project_id=p_project_id
    and (p_before_id is null or o.id<p_before_id)
    and (term='' or strpos(lower(concat_ws(' · ',case when nullif(btrim(o.order_number),'') is not null then 'PO '||btrim(o.order_number) end,
            case when nullif(btrim(o.code),'') is not null then 'ERP '||btrim(o.code) end)),term)>0)
    and workspace_operations_impl.pricing_lookup_order_eligible(o.id,o.primary_department_id,allowed)
   order by o.id desc limit p_limit+1), shown as materialized(select * from bounded order by id desc limit p_limit)
  select jsonb_build_object('rows',coalesce((select jsonb_agg(workspace_operations_impl.pricing_lookup_order_json(
    id,code,order_number,customer_id,project_id,primary_department_id,allowed) order by id desc) from shown),'[]'::jsonb),
    'next_before_id',case when (select count(*) from bounded)>p_limit then (select min(id)::text from shown) end) into result;
 end if;
 return result;
end $fn$;
revoke all on function public.budget_v2_pricing_tender_lookup_page(text,bigint,bigint,text,bigint,integer) from public,anon,authenticated;
grant execute on function public.budget_v2_pricing_tender_lookup_page(text,bigint,bigint,text,bigint,integer) to authenticated;

-- Resolve only the specified order when opening a saved comparison/revision.
-- A guessed ID gets no context outside the same customer/project/order scope.
create function public.budget_v2_pricing_tender_lookup_exact(p_order_id bigint) returns jsonb
language plpgsql stable security definer set search_path='' as $fn$
declare allowed bigint[]; result jsonb;
begin
 perform workspace_operations_impl.pricing_lookup_guard();
 if coalesce(p_order_id,0)<=0 then raise exception 'Invalid purchase order' using errcode='22023';end if;
 allowed:=workspace_operations_impl.pricing_lookup_allowed();
 select jsonb_build_object(
   'order',workspace_operations_impl.pricing_lookup_order_json(o.id,o.code,o.order_number,o.customer_id,o.project_id,o.primary_department_id,allowed),
   'customer',jsonb_build_object('id',c.id::text,'name',c.name),
   'project',jsonb_build_object('id',p.id::text,'name',p.name))
 into result from budget_v2.orders o
 join budget_v2.customers c on c.id=o.customer_id
 join budget_v2.projects p on p.id=o.project_id
 where o.id=p_order_id
 and workspace_operations_impl.pricing_lookup_order_eligible(o.id,o.primary_department_id,allowed)
 and workspace_operations_impl.pricing_lookup_customer_visible(c.id,allowed)
 and workspace_operations_impl.pricing_lookup_project_visible(p.id,p.department_id,allowed);
 if result is null then raise exception 'Purchase order unavailable' using errcode='42501';end if;
 return result;
end $fn$;
revoke all on function public.budget_v2_pricing_tender_lookup_exact(bigint) from public,anon,authenticated;
grant execute on function public.budget_v2_pricing_tender_lookup_exact(bigint) to authenticated;
commit;
