begin;
create or replace view workspace_org_private.shared_beneficiary_directory
with (security_invoker=true) as
with supplier_companies as (
 select company_id,supplier_id from workspace_org_private.vendor_company_enrollment
 union
 select d.company_id,h.supplier_id from budget_v2.pricing_historical_purchases h
 join workspace_org_private.company_departments d on d.shared_department_id=h.department_id
 where h.supplier_id is not null
 and (select count(*) from workspace_org_private.company_departments x where x.shared_department_id=h.department_id)=1
 union
 select company_id,supplier_id from pras_private.canonical_vendor_beneficiaries
), bank_readiness as (
 select b.id,case
  when b.payment_hold then 'On hold'
  when b.status<>'approved' then 'Not approved'
  when b.document_expiry is not null and b.document_expiry<(now() at time zone 'Asia/Riyadh')::date then 'Documents expired'
  when exists(select 1 from pras_private.beneficiary_bank_accounts a
   join pras_private.verified_payee_proofs p on p.bank_id=a.id
   where a.beneficiary_id=b.id and a.status='approved') then 'Verified bank on file'
  else 'Bank verification required' end as bank_status
 from pras_private.beneficiaries b
)
select sc.company_id,v.id as supplier_id,b.id as beneficiary_id,v.name as display_name,
 'Supplier'::text as party_type,
 case when b.id is not null then 'BEN-'||b.beneficiary_no::text else 'SUP-'||v.id::text end as reference,
 case when en.supplier_id is not null then 'Vendor approved' else 'Historical · not approved' end as registration_status,
 case when en.supplier_id is null then 'Vendor approval required' else coalesce(br.bank_status,'Bank verification required') end as bank_status
 from supplier_companies sc join budget_v2.pricing_suppliers v on v.id=sc.supplier_id
 left join workspace_org_private.vendor_company_enrollment en on en.company_id=sc.company_id and en.supplier_id=v.id
 left join pras_private.canonical_vendor_beneficiaries cv on cv.company_id=sc.company_id and cv.supplier_id=v.id
 left join pras_private.beneficiaries b on b.id=cv.beneficiary_id and b.company_id=sc.company_id and b.status<>'removed'
 left join bank_readiness br on br.id=b.id
 where v.is_active or b.id is not null
union all
select b.company_id,null::bigint,b.id,b.name,'Other'::text,'BEN-'||b.beneficiary_no::text,
 initcap(replace(b.status,'_',' ')),br.bank_status
 from pras_private.beneficiaries b join bank_readiness br on br.id=b.id
 where b.status<>'removed' and not exists(
  select from pras_private.canonical_vendor_beneficiaries cv join budget_v2.pricing_suppliers v on v.id=cv.supplier_id
  where cv.company_id=b.company_id and cv.beneficiary_id=b.id
 );
revoke all on workspace_org_private.shared_beneficiary_directory from public,anon,authenticated;
create or replace function public.budget_v2_scoped_shared_data(p_register text)
returns jsonb language plpgsql stable security definer set search_path to ''
as $function$
declare scope_ids bigint[]; company_ids uuid[]; result jsonb;
begin
 perform budget_v2.require_operations_identity();
 select array_agg(distinct s.shared_department_id),array_agg(distinct e.company_id)
 into scope_ids,company_ids
 from pras_private.central_effective e
 join pras_private.departments d on d.id::text=e.department_id
 join workspace_org_private.company_departments s on s.company_id=e.company_id and s.shared_department_id=d.shared_id
 where e.member=auth.uid() and e.portal='budget'
 and split_part(e.path,'/',4)='approver' and split_part(e.path,'/',5)='approve'
 and (select count(*) from workspace_org_private.company_departments x where x.shared_department_id=s.shared_department_id)=1;
 if p_register='access' then return to_jsonb(coalesce(cardinality(scope_ids)>0,false)); end if;
 if coalesce(cardinality(scope_ids),0)=0 then
  raise exception 'Scoped Shared Data access is required' using errcode='42501';
 end if;
 case p_register
 when 'customers' then
  select jsonb_agg(jsonb_build_array(c.name) order by c.name,c.id) into result
  from budget_v2.customers c where exists(select 1 from budget_v2.department_customers dc where dc.customer_id=c.id and dc.department_id=any(scope_ids));
 when 'suppliers' then
  select jsonb_agg(jsonb_build_array(v.name,case when flags.approved then 'Approved' else 'Historical · not approved' end) order by v.name,v.id) into result
  from budget_v2.pricing_suppliers v
  cross join lateral (
   select exists(select 1 from workspace_org_private.vendor_company_enrollment en where en.supplier_id=v.id and en.company_id=any(company_ids)) as approved
  ) flags
  where v.is_active and (flags.approved or exists(
    select 1 from budget_v2.pricing_historical_purchases h
    join workspace_org_private.company_departments d on d.shared_department_id=h.department_id and d.company_id=any(company_ids)
    where h.supplier_id=v.id and (select count(*) from workspace_org_private.company_departments x where x.shared_department_id=h.department_id)=1
  ));
 when 'beneficiaries' then
  select jsonb_agg(jsonb_build_array(d.display_name,d.party_type,c.name,d.reference,d.registration_status,d.bank_status)
    order by d.display_name,d.party_type,c.name,d.reference) into result
  from workspace_org_private.shared_beneficiary_directory d join pras_private.companies c on c.id=d.company_id
  where d.company_id=any(company_ids);
 when 'projects' then
  select jsonb_agg(jsonb_build_array(p.name,c.name,p.status) order by p.name,p.id) into result
  from budget_v2.projects p join budget_v2.customers c on c.id=p.customer_id where p.department_id=any(scope_ids);
 when 'orders' then
  select jsonb_agg(jsonb_build_array(o.order_number,o.code,p.name,c.name,null) order by o.order_number,o.id) into result
  from budget_v2.orders o join budget_v2.projects p on p.id=o.project_id join budget_v2.customers c on c.id=coalesce(o.customer_id,p.customer_id)
  where p.department_id=any(scope_ids) and coalesce(o.primary_department_id,p.department_id)=any(scope_ids);
 when 'item-costs' then
  select jsonb_agg(jsonb_build_array(i.item_code,i.description,h.purchase_date,h.unit,h.unit_price,h.currency) order by h.purchase_date desc,h.id) into result
  from budget_v2.pricing_historical_purchases h join budget_v2.pricing_item_master i on i.id=h.item_id where h.department_id=any(scope_ids);
 else raise exception 'Unknown scoped Shared Data register' using errcode='22023';
 end case;
 return coalesce(result,'[]'::jsonb);
end;
$function$;
revoke all on function public.budget_v2_scoped_shared_data(text) from public,anon,authenticated;
grant execute on function public.budget_v2_scoped_shared_data(text) to authenticated;
commit;
