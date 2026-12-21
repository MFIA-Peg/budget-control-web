begin;
-- Canonical identity exists for a fully submitted new vendor, but is inactive until Finance approval.
alter table workspace_org_private.vendor_registration_requests add column intake_created_supplier boolean not null default false;
create function workspace_org_private.vendor_pricing_state(p_company uuid,p_supplier bigint) returns text
language sql stable set search_path='' as $$
 select case
 when exists(select from workspace_org_private.vendor_company_enrollment e join budget_v2.pricing_suppliers s on s.id=e.supplier_id and s.is_active
  where e.company_id=p_company and e.supplier_id=p_supplier and e.documents_verified
   and workspace_org_private.vendor_details_complete(e.phone,e.email,e.legal_registration_country,e.commercial_registration,e.tax_registration_status,e.tax_registration))
 then 'approved'
 when exists(select from workspace_org_private.vendor_registration_requests r join budget_v2.pricing_suppliers s on s.id=r.supplier_id
   where r.company_id=p_company and r.supplier_id=p_supplier and (s.is_active or r.intake_created_supplier) and r.state in('review','finance')
   and workspace_org_private.vendor_details_complete(r.phone,r.email,r.legal_registration_country,r.commercial_registration,r.tax_registration_status,r.tax_registration)
   and workspace_org_private.vendor_evidence_complete(r.id,r.request_revision,r.legal_registration_country,r.tax_registration_status)
   and ((r.expected_version=0 and exists(select from workspace_org_private.vendor_sealed_bank b where b.request_id=r.id and b.secret_id is not null and b.proof_bytes is not null and b.consumed_at is null))
     or (r.expected_version>0 and exists(select from workspace_org_private.vendor_company_enrollment e where e.company_id=p_company and e.supplier_id=p_supplier and e.version=r.expected_version))))
 then case when exists(select from workspace_org_private.vendor_registration_requests r where r.company_id=p_company and r.supplier_id=p_supplier and r.state='finance') then 'pending_finance' else 'pending_review' end
 when exists(select from workspace_org_private.vendor_registration_requests r where r.company_id=p_company and r.supplier_id=p_supplier and r.state='returned') then 'returned'
 when exists(select from budget_v2.pricing_suppliers s where s.id=p_supplier and s.is_active and
  (workspace_org_private.vendor_has_company_history(p_company,s.id) or exists(select from workspace_org_private.vendor_company_enrollment e where e.company_id=p_company and e.supplier_id=s.id)))
 then 'needs_completion'
 else 'unavailable' end
$$;
revoke all on function workspace_org_private.vendor_pricing_state(uuid,bigint) from public,anon,authenticated;
create function public.budget_v2_vendor_pricing_options(p_company uuid) returns jsonb
language plpgsql stable security definer set search_path='' as $$
begin
 perform budget_v2.require_operations_identity();
 if not (workspace_org_private.vendor_actor(p_company,null,'entry','add') or workspace_org_private.vendor_actor(p_company,null,'entry','edit'))
 then raise exception 'Supplier Pricing entry access required' using errcode='42501';end if;
 return (with candidate as (
 select e.supplier_id id from workspace_org_private.vendor_company_enrollment e where e.company_id=p_company
 union select r.supplier_id from workspace_org_private.vendor_registration_requests r where r.company_id=p_company and r.supplier_id is not null
 union select distinct h.supplier_id from budget_v2.pricing_historical_purchases h where workspace_org_private.pricing_company_for_record(null,h.department_id)=p_company
 ), states as (select s.id,s.name,workspace_org_private.vendor_pricing_state(p_company,s.id) state from candidate c join budget_v2.pricing_suppliers s on s.id=c.id)
 select coalesce(jsonb_agg(jsonb_build_object('id',x.id::text,'name',x.name,'status',x.state,'selectable',x.state in('approved','pending_review','pending_finance'),
 'request_id',(select r.id from workspace_org_private.vendor_registration_requests r where r.company_id=p_company and r.supplier_id=x.id and r.state in('review','finance','returned') order by r.created_at desc limit 1)) order by x.name,x.id),'[]'::jsonb)
 from states x where x.state<>'unavailable');
end $$;
revoke all on function public.budget_v2_vendor_pricing_options(uuid) from public,anon,authenticated;
grant execute on function public.budget_v2_vendor_pricing_options(uuid) to authenticated;
-- Finance warning scoped to the comparison's company and actual Finance approval entitlement.
create function public.budget_v2_vendor_comparison_status(p_comparison_id bigint) returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare c budget_v2.pricing_comparisons; company uuid;
begin
 perform budget_v2.require_operations_identity();
 select * into c from budget_v2.pricing_comparisons where id=p_comparison_id;
 company:=workspace_org_private.pricing_company_for_record(c.project_id,c.department_id);
 if not found or company is null or not workspace_org_private.pricing_has_scoped_action(auth.uid(),company,c.department_id,'pricing','approver','approve')
 then raise exception 'Finance comparison access required' using errcode='42501';end if;
 return jsonb_build_object('company_id',company,'vendors',coalesce((select jsonb_agg(jsonb_build_object('id',cs.supplier_id::text,'name',cs.supplier_name_snapshot,
 'status',workspace_org_private.vendor_pricing_state(company,cs.supplier_id),
 'request_id',(select r.id from workspace_org_private.vendor_registration_requests r where r.company_id=company and r.supplier_id=cs.supplier_id and r.state in('review','finance','returned') order by r.created_at desc limit 1)) order by cs.sort_order)
 from budget_v2.pricing_comparison_suppliers cs where cs.comparison_id=p_comparison_id),'[]'::jsonb));
end $$;
revoke all on function public.budget_v2_vendor_comparison_status(bigint) from public,anon,authenticated;
grant execute on function public.budget_v2_vendor_comparison_status(bigint) to authenticated;

-- Single request lookup uses the same role/ownership rules as the existing queue.
create function public.budget_v2_vendor_request_queue(p_company uuid,p_request uuid) returns jsonb
language sql stable security definer set search_path='' as $$
 select coalesce(jsonb_agg(to_jsonb(r)),'[]'::jsonb) from workspace_org_private.vendor_registration_requests r
 where r.company_id=p_company and r.id=p_request
 and ((r.created_by=auth.uid() and workspace_org_private.vendor_actor(p_company,r.department_id,'entry','add'))
 or workspace_org_private.vendor_actor(p_company,r.department_id,'reviewer','review')
 or (r.state in('finance','approved','returned') and workspace_org_private.vendor_actor(p_company,null,'approver','approve')))
$$;
revoke all on function public.budget_v2_vendor_request_queue(uuid,uuid) from public,anon,authenticated;
grant execute on function public.budget_v2_vendor_request_queue(uuid,uuid) to authenticated;

-- Allow a complete submitted intake for draft/review only. Preserve existing approval/issuance guard.
create function workspace_org_private.vendor_assert_comparison_ready(p_comparison bigint) returns void
language plpgsql stable set search_path='' as $$
declare company uuid;
begin
 select workspace_org_private.pricing_company_for_record(c.project_id,c.department_id) into company from budget_v2.pricing_comparisons c where c.id=p_comparison;
 if company is null or not exists(select from budget_v2.pricing_comparison_suppliers cs where cs.comparison_id=p_comparison) or exists(
  select from budget_v2.pricing_comparison_suppliers cs where cs.comparison_id=p_comparison and
    workspace_org_private.vendor_pricing_state(company,cs.supplier_id) not in ('approved','pending_review','pending_finance'))
 then raise exception 'Complete all vendor registration details and bank proof before sending this comparison' using errcode='42501';end if;
end $$;
revoke all on function workspace_org_private.vendor_assert_comparison_ready(bigint) from public,anon,authenticated;
create or replace function workspace_org_private.vendor_enrollment_lifecycle_guard() returns trigger
language plpgsql security definer set search_path='' as $$
declare cid bigint; final_gate boolean:=true;
begin
 case TG_TABLE_NAME
 when 'pricing_comparisons' then
  if new.status not in ('submitted','pending_approval','line_workflow','approved') then return null;end if;
  if TG_OP='UPDATE' and old.status is not distinct from new.status then return null;end if;
  cid:=new.id; final_gate:=new.status='approved';
 when 'pricing_line_routes' then
  if TG_OP='UPDATE' and old.stage is not distinct from new.stage and old.po_reference is not distinct from new.po_reference then return null;end if;
  if new.stage in ('returned','cancelled','creator') and new.po_reference is null then return null;end if;
  cid:=new.comparison_id; final_gate:=new.stage not in ('project','purchasing','finance') or new.po_reference is not null;
 when 'pricing_preliminary_reviews' then
  if new.state<>'in_review' then return null;end if;
  if TG_OP='UPDATE' and old.state is not distinct from new.state and old.recipient is not distinct from new.recipient then return null;end if;
  cid:=new.comparison_id;final_gate:=false;
 when 'pricing_review_rounds' then
  if new.po_reference is null and new.issued_at is null and coalesce(new.finance_outcome,'')<>'approved' then return null;end if;
  if TG_OP='UPDATE' and old.po_reference is not distinct from new.po_reference and old.issued_at is not distinct from new.issued_at and old.finance_outcome is not distinct from new.finance_outcome then return null;end if;
  cid:=new.comparison_id;
 when 'pricing_quote_discount_issuance' then
  select o.comparison_id into cid from budget_v2.pricing_offers o where o.id=new.offer_id;
 else raise exception 'Unexpected vendor enrollment guard source';
 end case;
 if final_gate then perform workspace_org_private.vendor_assert_comparison_enrolled(cid);
 else perform workspace_org_private.vendor_assert_comparison_ready(cid);end if;
 return null;
end $$;
-- Apply narrow, guarded edits to installed functions rather than replacing unrelated code.
do $patch$
declare d text; a text; b text;
begin
 d:=pg_get_functiondef('budget_v2.pricing_write_comparison(jsonb,boolean)'::regprocedure);
 a:=$old$if not exists(select from budget_v2.pricing_suppliers x join workspace_org_private.vendor_company_enrollment e on e.supplier_id=x.id
   where x.id=v_sid and x.is_active and e.company_id=v_company and workspace_org_private.vendor_details_complete(e.phone,e.email,e.legal_registration_country,e.commercial_registration,e.tax_registration_status,e.tax_registration) and e.documents_verified
   and (x.name=btrim(v_supplier->>'name') or (v_previous->>(v_sid::text))=btrim(v_supplier->>'name')))$old$;
 b:=$new$if not exists(select from budget_v2.pricing_suppliers x
   where x.id=v_sid and workspace_org_private.vendor_pricing_state(v_company,x.id) in ('approved','pending_review','pending_finance')
   and (x.name=btrim(v_supplier->>'name') or (v_previous->>(v_sid::text))=btrim(v_supplier->>'name')))$new$;
 if (length(d)-length(replace(d,a,'')))/length(a)<>1 then raise exception 'Unexpected pricing writer anchor';end if;
 execute replace(replace(replace(d,a,b),'Choose an approved canonical vendor ID','Choose a canonical vendor with complete registration'),'Vendor is not approved for this comparison company','Vendor registration is incomplete or unavailable for this comparison company');
 d:=pg_get_functiondef('public.budget_v2_vendor_request_submit_with_bank(uuid,bigint,uuid,text,text,text,text,bigint,integer,jsonb,text,text,text,text,jsonb)'::regprocedure);
 a:='old_req.department_id,old_req.supplier_id,old_req.expected_version';
 b:='old_req.department_id,case when old_req.intake_created_supplier and p_supplier is null then null else old_req.supplier_id end,old_req.expected_version';
 if (length(d)-length(replace(d,a,'')))/length(a)<>1 then raise exception 'Unexpected intake replay anchor';end if;
 d:=replace(d,a,b);
 a:=$old$values(p_id,sealed,right(regexp_replace(upper(p_bank->>'number'),'[[:space:]-]','','g'),4),auth.uid(),proof,p_bank->>'proof_name',p_bank->>'proof_mime');$old$;
 b:=a||$new$
 if p_supplier is null then
   insert into budget_v2.pricing_suppliers(name,is_active,created_by) values(btrim(p_name),false,auth.uid()) returning id into p_supplier;
   update workspace_org_private.vendor_registration_requests set supplier_id=p_supplier,intake_created_supplier=true where id=p_id;
 end if;$new$;
 if (length(d)-length(replace(d,a,'')))/length(a)<>1 then raise exception 'Unexpected sealed intake anchor';end if;
 d:=replace(d,a,b);
 a:='perform workspace_org_private.validate_vendor_bank_stage(p_id,p_bank);';
 b:=$required$if upper(btrim(p_bank->>'country'))='SA' and nullif(btrim(p_bank->>'account_number'),'') is null then raise exception 'Enter the Saudi account number alongside the IBAN' using errcode='22023';end if;
   perform workspace_org_private.validate_vendor_bank_stage(p_id,p_bank);$required$;
 if (length(d)-length(replace(d,a,'')))/length(a)<>1 then raise exception 'Unexpected bank validation anchor';end if;
 execute replace(d,a,b);
 d:=pg_get_functiondef('public.budget_v2_vendor_request_resubmit_with_bank(uuid,uuid,integer,text,text,text,jsonb,text,text,text,text,jsonb)'::regprocedure);
 if (length(d)-length(replace(d,a,'')))/length(a)<>1 then raise exception 'Unexpected bank resubmission validation anchor';end if;
 execute replace(d,a,b);
 d:=pg_get_functiondef('public.budget_v2_vendor_request_decide(uuid,uuid,text,text)'::regprocedure);
 a:=$old$where s.id=sid and s.is_active and s.name=r.vendor_name for update;
  if not found then raise exception 'Vendor identity changed; submit again' using errcode='40001';end if;$old$;
 b:=$new$where s.id=sid and (s.is_active or r.intake_created_supplier) and s.name=r.vendor_name for update;
  if not found then raise exception 'Vendor identity changed; submit again' using errcode='40001';end if;
  if r.intake_created_supplier then update budget_v2.pricing_suppliers set is_active=true where id=sid and not is_active; end if;$new$;
 if (length(d)-length(replace(d,a,'')))/length(a)<>1 then raise exception 'Unexpected vendor approval anchor';end if;
 execute replace(d,a,b);
end $patch$;
commit;
