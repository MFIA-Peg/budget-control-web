begin;
-- Resolve the company for each distinct department, not each historic purchase.
-- The original resolver deliberately rejects ambiguous department/company links.
create or replace function workspace_org_private.vendor_has_company_history(p_company uuid,p_supplier bigint)
returns boolean language sql stable set search_path='' as $$
 with departments as materialized (
  select distinct h.department_id from budget_v2.pricing_historical_purchases h where h.supplier_id=p_supplier
 ) select exists(select from departments d where workspace_org_private.pricing_company_for_record(null,d.department_id)=p_company)
$$;
revoke all on function workspace_org_private.vendor_has_company_history(uuid,bigint) from public,anon,authenticated;
create or replace function public.budget_v2_vendor_pricing_options(p_company uuid) returns jsonb
language plpgsql stable security definer set search_path='' as $$
begin
 perform budget_v2.require_operations_identity();
 if not (workspace_org_private.vendor_actor(p_company,null,'entry','add') or workspace_org_private.vendor_actor(p_company,null,'entry','edit'))
 then raise exception 'Supplier Pricing entry access required' using errcode='42501';end if;
 return (with departments as materialized (
 select distinct h.department_id from budget_v2.pricing_historical_purchases h
 ), scoped_departments as materialized (
 select d.department_id from departments d where workspace_org_private.pricing_company_for_record(null,d.department_id)=p_company
 ), candidate as (
 select e.supplier_id id from workspace_org_private.vendor_company_enrollment e where e.company_id=p_company
 union select r.supplier_id from workspace_org_private.vendor_registration_requests r where r.company_id=p_company and r.supplier_id is not null
 union select distinct h.supplier_id from budget_v2.pricing_historical_purchases h join scoped_departments d using(department_id)
 ), states as materialized (select s.id,s.name,workspace_org_private.vendor_pricing_state(p_company,s.id) state from candidate c join budget_v2.pricing_suppliers s on s.id=c.id)
 select coalesce(jsonb_agg(jsonb_build_object('id',x.id::text,'name',x.name,'status',x.state,'selectable',x.state in('approved','pending_review','pending_finance'),
 'request_id',(select r.id from workspace_org_private.vendor_registration_requests r where r.company_id=p_company and r.supplier_id=x.id and r.state in('review','finance','returned') order by r.created_at desc limit 1)) order by x.name,x.id),'[]'::jsonb)
 from states x where x.state<>'unavailable');
end $$;
revoke all on function public.budget_v2_vendor_pricing_options(uuid) from public,anon,authenticated;
grant execute on function public.budget_v2_vendor_pricing_options(uuid) to authenticated;
commit;
