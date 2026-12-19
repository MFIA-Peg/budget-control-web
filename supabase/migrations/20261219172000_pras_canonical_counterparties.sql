begin;
create table pras_private.canonical_vendor_beneficiaries(
  company_id uuid not null, supplier_id bigint not null,
  beneficiary_id uuid not null references pras_private.beneficiaries(id),
  linked_by uuid not null, linked_at timestamptz not null default clock_timestamp(),
  primary key(company_id,supplier_id), unique(beneficiary_id),
  foreign key(company_id,supplier_id) references workspace_org_private.vendor_company_enrollment(company_id,supplier_id)
);
create table pras_private.canonical_client_receipts(
  receipt_id uuid primary key references pras_private.treasury_receipts(id),
  customer_id bigint not null references budget_v2.customers(id),
  company_id uuid not null references pras_private.companies(id),
  recorded_by uuid not null, recorded_at timestamptz not null default clock_timestamp()
);
alter table pras_private.canonical_vendor_beneficiaries enable row level security;
alter table pras_private.canonical_client_receipts enable row level security;
revoke all on pras_private.canonical_vendor_beneficiaries,pras_private.canonical_client_receipts from public,anon,authenticated;

create function pras_private.pras_finance_vendor_binding(p_company uuid)
returns boolean language sql stable set search_path='' as $$
 select public.budget_v2_pras_access() and pras_private.review_mfa_ok()
 and exists(select from budget_v2.members m where m.user_id=auth.uid() and m.active and m.removed_at is null and not m.system_admin)
 and exists(select from pras_private.central_effective e
   join pras_private.payment_company_departments a on a.company_id=e.company_id and a.department_id::text=e.department_id and a.active
   where e.member=auth.uid() and e.company_id=p_company and e.portal='pras'
   and e.path=p_company::text||'/'||e.department_id||'/pras/finance/approve')
$$;
revoke all on function pras_private.pras_finance_vendor_binding(uuid) from public,anon,authenticated;

create function public.budget_v2_pras_bind_canonical_vendor(p_company uuid,p_supplier bigint,p_beneficiary uuid)
returns void language plpgsql security definer set search_path='' as $$
declare legal_name text;
begin
 if not coalesce(pras_private.pras_finance_vendor_binding(p_company),false)
    or not coalesce(pras_private.recent_review_totp(),false) then
   raise exception 'Verified Finance access required' using errcode='42501';
 end if;
 select s.name into legal_name from workspace_org_private.vendor_company_enrollment e
 join budget_v2.pricing_suppliers s on s.id=e.supplier_id and s.is_active
 where e.company_id=p_company and e.supplier_id=p_supplier for share of e,s;
 if not found then
   raise exception 'Vendor is not eligible for this company' using errcode='42501';
 end if;
 if not exists(select from pras_private.beneficiaries b
   where b.id=p_beneficiary and b.company_id=p_company and b.status='approved'
   and not b.payment_hold and (b.document_expiry is null or b.document_expiry >= (now() at time zone 'Asia/Riyadh')::date)
   and exists(select from pras_private.beneficiary_bank_accounts a where a.beneficiary_id=b.id and a.status='approved')) then
   raise exception 'Choose an existing eligible beneficiary with an approved bank account' using errcode='22023';
 end if;
 if not exists(select from pras_private.beneficiaries b where b.id=p_beneficiary and b.company_id=p_company
   and lower(btrim(b.name))=lower(btrim(legal_name)) for share) then
   raise exception 'The verified payee legal name must match the canonical vendor name exactly' using errcode='22023';
 end if;
 insert into pras_private.canonical_vendor_beneficiaries(company_id,supplier_id,beneficiary_id,linked_by)
 values(p_company,p_supplier,p_beneficiary,auth.uid()) on conflict do nothing;
 if not found and not exists(select from pras_private.canonical_vendor_beneficiaries l
   where l.company_id=p_company and l.supplier_id=p_supplier and l.beneficiary_id=p_beneficiary) then
   raise exception 'That vendor or beneficiary already has a different canonical link' using errcode='23505';
 end if;
end $$;

create function public.budget_v2_pras_canonical_vendor_payees(p_company uuid,p_origin bigint,p_action text,p_query text,p_page integer)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare term text:=btrim(coalesce(p_query,''));
begin
 if not coalesce(pras_private.may_file_department_payment(p_company,p_origin,p_origin,null,p_action),false) then
   raise exception 'Native filing access required' using errcode='42501';
 end if;
 if p_page is null or p_page not between 0 and 10000 or length(term)>150 then raise exception 'Invalid search' using errcode='22023'; end if;
 return coalesce((select jsonb_agg(to_jsonb(q) order by q.name,q.supplier_id) from (
   select s.id::text supplier_id,b.id beneficiary_id,s.name,'BEN-'||b.beneficiary_no reference
   from pras_private.canonical_vendor_beneficiaries l
   join workspace_org_private.vendor_company_enrollment e using(company_id,supplier_id)
   join budget_v2.pricing_suppliers s on s.id=l.supplier_id and s.is_active
   join pras_private.beneficiaries b on b.id=l.beneficiary_id and b.company_id=l.company_id
   where l.company_id=p_company and lower(btrim(b.name))=lower(btrim(s.name))
   and b.status='approved' and not b.payment_hold
   and (b.document_expiry is null or b.document_expiry >= (now() at time zone 'Asia/Riyadh')::date)
   and exists(select from pras_private.beneficiary_bank_accounts a where a.beneficiary_id=b.id and a.status='approved')
   and (term='' or strpos(lower(s.name),lower(term))>0 or s.id::text=term)
   order by s.name,s.id limit 26 offset 25*p_page) q),'[]');
end $$;

-- Shared client IDs are eligible only through an active PRAS department whose
-- shared ID identifies this one company unambiguously. No inferred name match.
create function pras_private.canonical_company_clients(p_company uuid)
returns table(customer_id bigint,name text) language sql stable set search_path='' as $$
  select distinct c.id,c.name from budget_v2.customers c
  join budget_v2.department_customers dc on dc.customer_id=c.id
  join pras_private.departments d on d.shared_id=dc.department_id
  join pras_private.payment_company_departments a on a.department_id=d.id and a.active and a.company_id=p_company
  where not exists(select from pras_private.payment_company_departments other
    join pras_private.departments od on od.id=other.department_id
    where other.company_id<>p_company and other.active and od.shared_id=dc.department_id)
$$;
revoke all on function pras_private.canonical_company_clients(uuid) from public,anon,authenticated;

create function public.budget_v2_pras_canonical_receipt_clients(p_company uuid,p_query text,p_page integer)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare term text:=btrim(coalesce(p_query,''));
begin
 perform pras_private.treasury_require_role(p_company,'treasury',false);
 if p_page is null or p_page not between 0 and 10000 or length(term)>150 then raise exception 'Invalid search' using errcode='22023'; end if;
 return coalesce((select jsonb_agg(to_jsonb(q) order by q.name,q.id) from (
 select c.customer_id::text id,c.name from pras_private.canonical_company_clients(p_company) c
 where term='' or strpos(lower(c.name),lower(term))>0 or c.customer_id::text=term
 order by c.name,c.customer_id limit 26 offset 25*p_page) q),'[]');
end $$;

-- Share locking with inserts on the generic receipt path; this affects only
-- concurrent reuse of the same request ID, not generic receipt eligibility.
create function pras_private.lock_canonical_receipt_identity()
returns trigger language plpgsql set search_path='' as $$
begin
 perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('pras-canonical-receipt:'||new.id::text,0));
 return new;
end $$;
revoke all on function pras_private.lock_canonical_receipt_identity() from public,anon,authenticated;
create trigger pras_lock_canonical_receipt_identity before insert on pras_private.treasury_receipts
 for each row execute function pras_private.lock_canonical_receipt_identity();

create function public.budget_v2_pras_submit_canonical_client_receipt(
 p_company uuid,p_id uuid,p_account uuid,p_on date,p_amount numeric,p_reference text,p_customer bigint)
returns void language plpgsql security definer set search_path='' as $$
declare payer text; previous bigint;
begin
 perform pras_private.treasury_require_role(p_company,'treasury',true);
 -- Serialize canonical retries; never attach a canonical identity to existing generic history.
 perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('pras-canonical-receipt:'||p_id::text,0));
 select r.payer,l.customer_id into payer,previous
 from pras_private.treasury_receipts r left join pras_private.canonical_client_receipts l on l.receipt_id=r.id
 where r.id=p_id and r.submitted_by=auth.uid() and r.account_id=p_account;
 if found then
   if previous is distinct from p_customer then raise exception 'Receipt ID already used' using errcode='23505'; end if;
 else
   select c.name into payer from pras_private.canonical_company_clients(p_company) c where c.customer_id=p_customer;
   if not found then raise exception 'Client is not linked to this company' using errcode='42501'; end if;
 end if;
 perform public.budget_v2_pras_submit_treasury_receipt(p_company,p_id,p_account,p_on,p_amount,p_reference,payer);
 insert into pras_private.canonical_client_receipts(receipt_id,customer_id,company_id,recorded_by)
 values(p_id,p_customer,p_company,auth.uid()) on conflict do nothing;
end $$;

create function public.budget_v2_pras_canonical_vendor_binding_choices(p_company uuid,p_query text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare term text:=btrim(coalesce(p_query,''));
begin
 if not coalesce(pras_private.pras_finance_vendor_binding(p_company),false) then raise exception 'Verified Finance access required' using errcode='42501'; end if;
 if length(term)>150 then raise exception 'Invalid search' using errcode='22023'; end if;
 return jsonb_build_object('vendors',coalesce((
   select jsonb_agg(to_jsonb(v)) from (
    select s.id::text id,s.name from workspace_org_private.vendor_company_enrollment e
    join budget_v2.pricing_suppliers s on s.id=e.supplier_id and s.is_active
    where e.company_id=p_company and (term='' or strpos(lower(s.name),lower(term))>0 or s.id::text=term)
    and not exists(select from pras_private.canonical_vendor_beneficiaries l where (l.company_id,l.supplier_id)=(e.company_id,e.supplier_id))
    order by s.name,s.id limit 25) v),'[]'),
   'beneficiaries',coalesce((select jsonb_agg(to_jsonb(b)) from (
    select b.id,b.name,'BEN-'||b.beneficiary_no reference from pras_private.beneficiaries b
    where b.company_id=p_company and b.status='approved' and not b.payment_hold
    and (b.document_expiry is null or b.document_expiry >= (now() at time zone 'Asia/Riyadh')::date)
    and (term='' or strpos(lower(b.name),lower(term))>0 or b.beneficiary_no::text=term)
    and exists(select from pras_private.beneficiary_bank_accounts a where a.beneficiary_id=b.id and a.status='approved')
    and not exists(select from pras_private.canonical_vendor_beneficiaries l where l.beneficiary_id=b.id)
    order by b.name,b.id limit 25) b),'[]'));
end $$;
revoke all on function public.budget_v2_pras_canonical_vendor_binding_choices(uuid,text) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_canonical_vendor_binding_choices(uuid,text) to authenticated;

revoke all on function public.budget_v2_pras_bind_canonical_vendor(uuid,bigint,uuid),
 public.budget_v2_pras_canonical_vendor_payees(uuid,bigint,text,text,integer),
 public.budget_v2_pras_canonical_receipt_clients(uuid,text,integer),
 public.budget_v2_pras_submit_canonical_client_receipt(uuid,uuid,uuid,date,numeric,text,bigint) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_bind_canonical_vendor(uuid,bigint,uuid),
 public.budget_v2_pras_canonical_vendor_payees(uuid,bigint,text,text,integer),
 public.budget_v2_pras_canonical_receipt_clients(uuid,text,integer),
 public.budget_v2_pras_submit_canonical_client_receipt(uuid,uuid,uuid,date,numeric,text,bigint) to authenticated;

create table pras_private.canonical_client_collections(
 collection_id uuid primary key references pras_private.native_bank_collections(id),
 customer_id bigint not null references budget_v2.customers(id),
 recorded_by uuid not null, recorded_at timestamptz not null default clock_timestamp()
);
alter table pras_private.canonical_client_collections enable row level security;
revoke all on pras_private.canonical_client_collections from public,anon,authenticated;
create trigger pras_lock_canonical_collection_identity before insert on pras_private.native_bank_collections
 for each row execute function pras_private.lock_canonical_receipt_identity();

create function public.budget_v2_pras_native_bank_collection_clients(p_company uuid,p_query text,p_page integer)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare term text:=btrim(coalesce(p_query,''));
begin
 if not coalesce(pras_private.native_collection_role(p_company,'bank','upload'),false) then raise exception 'Bank Officer access required' using errcode='42501'; end if;
 if p_page is null or p_page not between 0 and 10000 or length(term)>150 then raise exception 'Invalid search' using errcode='22023'; end if;
 return coalesce((select jsonb_agg(to_jsonb(q) order by q.name,q.id) from (
  select c.customer_id::text id,c.name from pras_private.canonical_company_clients(p_company) c
  where term='' or strpos(lower(c.name),lower(term))>0 or c.customer_id::text=term
  order by c.name,c.customer_id limit 26 offset 25*p_page) q),'[]');
end $$;

create function public.budget_v2_pras_native_bank_collection_submit_client(
 p_company uuid,p_id uuid,p_account uuid,p_on date,p_amount numeric,p_customer bigint,p_source_ref text,p_statement_ref text)
returns void language plpgsql security definer set search_path='' as $$
declare v_payer text; prior_customer bigint;
begin
 if not coalesce(pras_private.native_collection_role(p_company,'bank','upload'),false) then raise exception 'Bank Officer access required' using errcode='42501'; end if;
 perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('pras-canonical-receipt:'||p_id::text,0));
 select n.payer,l.customer_id into v_payer,prior_customer from pras_private.native_bank_collections n
 left join pras_private.canonical_client_collections l on l.collection_id=n.id
 where n.id=p_id and n.company_id=p_company and n.submitted_by=auth.uid() and n.account_id=p_account;
 if found then
  if prior_customer is distinct from p_customer then raise exception 'Collection ID already used' using errcode='23505'; end if;
 else
  select c.name into v_payer from pras_private.canonical_company_clients(p_company) c where c.customer_id=p_customer;
  if not found then raise exception 'Client is not linked to this company' using errcode='42501'; end if;
 end if;
 perform public.budget_v2_pras_native_bank_collection_submit(p_company,p_id,p_account,p_on,p_amount,v_payer,p_source_ref,p_statement_ref);
 insert into pras_private.canonical_client_collections(collection_id,customer_id,recorded_by)
 values(p_id,p_customer,auth.uid()) on conflict do nothing;
end $$;
revoke all on function public.budget_v2_pras_native_bank_collection_clients(uuid,text,integer),
 public.budget_v2_pras_native_bank_collection_submit_client(uuid,uuid,uuid,date,numeric,bigint,text,text) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_native_bank_collection_clients(uuid,text,integer),
 public.budget_v2_pras_native_bank_collection_submit_client(uuid,uuid,uuid,date,numeric,bigint,text,text) to authenticated;
commit;
