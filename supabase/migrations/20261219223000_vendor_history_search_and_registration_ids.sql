begin;
alter table workspace_org_private.vendor_registration_requests add column commercial_registration text, add column tax_registration text;
alter table workspace_org_private.vendor_company_enrollment add column commercial_registration text, add column tax_registration text;
alter table workspace_org_private.vendor_contact_return_history add column prior_commercial_registration text, add column prior_tax_registration text;
alter table workspace_org_private.vendor_returned_bank_revisions add column prior_commercial_registration text, add column prior_tax_registration text;
create function workspace_org_private.vendor_registration_identifier(p_value text)
returns text language plpgsql immutable set search_path='' as $$
declare v text:=nullif(btrim(p_value),'');
begin
 if v is not null and (length(v)>40 or v !~ '^[A-Za-z0-9][A-Za-z0-9 ./-]*$')
 then raise exception 'Enter a valid commercial or tax registration identifier' using errcode='22023';end if;
 return v;
end $$;
revoke all on function workspace_org_private.vendor_registration_identifier(text) from public,anon,authenticated;
create function workspace_org_private.vendor_has_company_history(p_company uuid,p_supplier bigint)
returns boolean language sql stable set search_path='' as $$
 select exists(select from budget_v2.pricing_historical_purchases h
  where h.supplier_id=p_supplier and workspace_org_private.pricing_company_for_record(null,h.department_id)=p_company)
$$;
revoke all on function workspace_org_private.vendor_has_company_history(uuid,bigint) from public,anon,authenticated;
create function public.budget_v2_vendor_search_historical(p_company uuid,p_department bigint,p_name text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare t text:=btrim(p_name);
begin
 perform budget_v2.require_operations_identity();
 if p_department is null or not workspace_org_private.vendor_actor(p_company,p_department,'entry','add') then
 raise exception 'Scoped Procurement Officer access required' using errcode='42501'; end if;
 if t is null or length(t)<2 or length(t)>150 then return '[]'::jsonb;end if;
 return (select coalesce(jsonb_agg(jsonb_build_object('id',q.id::text,'name',q.name) order by q.name,q.id),'[]'::jsonb)
 from (select s.id,s.name from budget_v2.pricing_suppliers s where s.is_active and strpos(lower(s.name),lower(t))>0
 and workspace_org_private.vendor_has_company_history(p_company,s.id)
 and not exists(select from workspace_org_private.vendor_company_enrollment e where e.company_id=p_company and e.supplier_id=s.id)
 and not exists(select from workspace_org_private.vendor_registration_requests r where r.company_id=p_company and r.supplier_id=s.id and r.state in('review','finance','returned'))
 order by s.name,s.id limit 40) q);
end $$;
revoke all on function public.budget_v2_vendor_search_historical(uuid,bigint,text) from public,anon,authenticated;
grant execute on function public.budget_v2_vendor_search_historical(uuid,bigint,text) to authenticated;
CREATE OR REPLACE FUNCTION public.budget_v2_vendor_company_catalog(p_company uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select coalesce(jsonb_agg(jsonb_build_object('id',s.id::text,'name',s.name,'currency',e.currency,'phone',e.phone,'email',e.email,'version',e.version,'commercial_registration',e.commercial_registration,'tax_registration',e.tax_registration) order by s.name),'[]'::jsonb)
 from workspace_org_private.vendor_company_enrollment e join budget_v2.pricing_suppliers s on s.id=e.supplier_id and s.is_active
 where e.company_id=p_company and (workspace_org_private.vendor_actor(p_company,null,'entry','add')
 or workspace_org_private.vendor_actor(p_company,null,'entry','edit') or workspace_org_private.vendor_actor(p_company,null,'approver','approve'))
$function$
;
CREATE OR REPLACE FUNCTION public.budget_v2_vendor_contact_resubmit(p_company uuid, p_id uuid, p_revision integer, p_phone text, p_email text, p_currency text, p_commercial_registration text, p_tax_registration text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r workspace_org_private.vendor_registration_requests; ph text:=nullif(btrim(p_phone),''); em text:=nullif(btrim(p_email),''); cur text:=upper(btrim(p_currency));
 cr text; tx text;
begin
 perform budget_v2.require_operations_identity();
 cr:=workspace_org_private.vendor_registration_identifier(p_commercial_registration);
 tx:=workspace_org_private.vendor_registration_identifier(p_tax_registration);
 select * into r from workspace_org_private.vendor_registration_requests x where x.id=p_id and x.company_id=p_company and x.created_by=auth.uid() for update;
 if not found or not workspace_org_private.vendor_actor(p_company,r.department_id,'entry','add') or r.state<>'returned' or r.expected_version<=0 or r.supplier_id is null then
  raise exception 'Returned contact change unavailable' using errcode='42501';end if;
 if r.request_revision is distinct from p_revision or not exists(select from workspace_org_private.vendor_company_enrollment e where e.company_id=p_company and e.supplier_id=r.supplier_id and e.version=r.expected_version) then
  raise exception 'Vendor record changed; reload before editing' using errcode='40001';end if;
 if length(ph)>70 or length(em)>200 or (em is not null and em !~ '^[^ @]+@[^ @]+$') or cur is null or cur !~ '^[A-Z]{3}$' then
  raise exception 'Invalid contact or currency' using errcode='22023';end if;
 insert into workspace_org_private.vendor_contact_return_history(request_id,request_revision,reviewer_by,finance_by,prior_note,prior_decided_at,prior_commercial_registration,prior_tax_registration)
 values(r.id,r.request_revision,r.reviewer_by,r.finance_by,r.note,r.decided_at,r.commercial_registration,r.tax_registration);
 update workspace_org_private.vendor_registration_requests set commercial_registration=cr,tax_registration=tx,phone=ph,email=em,currency=cur,state='review',request_revision=r.request_revision+1,reviewer_by=null,finance_by=null,note=null,reviewed_at=null,decided_at=null where id=r.id;
end $function$
;
revoke all on function public.budget_v2_vendor_contact_resubmit(uuid,uuid,integer,text,text,text) from public,anon,authenticated;
revoke all on function public.budget_v2_vendor_contact_resubmit(uuid,uuid,integer,text,text,text,text,text) from public,anon,authenticated;
grant execute on function public.budget_v2_vendor_contact_resubmit(uuid,uuid,integer,text,text,text,text,text) to authenticated;
CREATE OR REPLACE FUNCTION public.budget_v2_vendor_request_decide(p_company uuid, p_id uuid, p_action text, p_note text DEFAULT NULL::text)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r workspace_org_private.vendor_registration_requests; sid bigint; v int; note_value text:=nullif(btrim(p_note),''); actor uuid:=auth.uid();
begin
 perform budget_v2.require_operations_identity();
 if not (workspace_org_private.vendor_actor(p_company,null,'reviewer','review') or workspace_org_private.vendor_actor(p_company,null,'approver','approve'))
 then raise exception 'Vendor decision access required' using errcode='42501';end if;
 select * into r from workspace_org_private.vendor_registration_requests x where x.id=p_id and x.company_id=p_company for update;
 if not found or actor=r.created_by then raise exception 'Independent vendor decision required' using errcode='42501';end if;
 if p_action is null or p_action not in ('review','approve','return') or length(note_value)>500 or (p_action='return' and note_value is null)
 then raise exception 'Invalid vendor decision' using errcode='22023';end if;
 if r.state='review' and p_action in ('review','return') and workspace_org_private.vendor_actor(p_company,r.department_id,'reviewer','review') then
  update workspace_org_private.vendor_registration_requests set state=case p_action when 'review' then 'finance' else 'returned' end,
   reviewer_by=actor,reviewed_at=clock_timestamp(),note=note_value where id=r.id;return null;
 end if;
 if r.state<>'finance' or p_action not in('approve','return') or actor=r.reviewer_by or not workspace_org_private.vendor_actor(p_company,null,'approver','approve') then
  raise exception 'Independent Finance approval follows Procurement review' using errcode='42501';end if;
 if p_action='return' then
  update workspace_org_private.vendor_registration_requests set state='returned',finance_by=actor,decided_at=clock_timestamp(),note=note_value where id=r.id;return null;
 end if;
 sid:=r.supplier_id;
 if sid is null then
  insert into budget_v2.pricing_suppliers(name,phone,email,created_by) values(r.vendor_name,r.phone,r.email,r.created_by) returning id into sid;
 else
  perform 1 from budget_v2.pricing_suppliers s where s.id=sid and s.is_active and s.name=r.vendor_name for update;
  if not found then raise exception 'Vendor identity changed; submit again' using errcode='40001';end if;
 end if;
 select version into v from workspace_org_private.vendor_company_enrollment e where e.company_id=p_company and e.supplier_id=sid for update;
 if coalesce(v,0)<>r.expected_version then raise exception 'Vendor details changed; submit again' using errcode='40001';end if;
 if v is null then
  insert into workspace_org_private.vendor_company_enrollment(company_id,supplier_id,phone,email,currency,approved_by,commercial_registration,tax_registration)
  values(p_company,sid,r.phone,r.email,r.currency,actor,r.commercial_registration,r.tax_registration);
 else
  update workspace_org_private.vendor_company_enrollment set phone=r.phone,email=r.email,currency=r.currency,commercial_registration=r.commercial_registration,tax_registration=r.tax_registration,version=v+1,
   approved_by=actor,approved_at=clock_timestamp() where company_id=p_company and supplier_id=sid;
 end if;
 update workspace_org_private.vendor_registration_requests set supplier_id=sid,state='approved',finance_by=actor,decided_at=clock_timestamp(),note=note_value where id=r.id;
 return sid;
end $function$
;
CREATE OR REPLACE FUNCTION public.budget_v2_vendor_request_resubmit_with_bank(p_company uuid, p_id uuid, p_revision integer, p_phone text, p_email text, p_currency text, p_bank jsonb, p_commercial_registration text, p_tax_registration text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r workspace_org_private.vendor_registration_requests; old_bank workspace_org_private.vendor_sealed_bank;
 proof bytea; payload jsonb; sec uuid; v_phone text:=nullif(btrim(p_phone),''); v_email text:=nullif(btrim(p_email),''); curr text:=upper(btrim(p_currency));
 allow_keys text[]:=array['bank','holder','country','currency','bic','intermediary','intermediary_bic','kind','number','account_number','proof_name','proof_mime','proof_base64'];
 cr text; tx text;
begin
 perform budget_v2.require_operations_identity();
 cr:=workspace_org_private.vendor_registration_identifier(p_commercial_registration);
 tx:=workspace_org_private.vendor_registration_identifier(p_tax_registration);
 select * into r from workspace_org_private.vendor_registration_requests v where v.id=p_id and v.company_id=p_company for update;
 if not found or r.created_by is distinct from auth.uid() or
 not coalesce(workspace_org_private.vendor_actor(p_company,r.department_id,'entry','add'),false) then
   raise exception 'Only the assigned submitting Procurement Officer may correct this request' using errcode='42501';
 end if;
 if r.request_revision is distinct from p_revision or r.state<>'returned' or r.expected_version<>0 then
   raise exception 'Reload the returned initial registration before resubmitting' using errcode='40001';
 end if;
 if (v_phone is not null and (v_phone !~ '^[+]?[0-9() .-]{5,30}$' or v_phone !~ '[0-9]')) or
 (v_email is not null and (length(v_email)>200 or v_email !~ '^[^@[:space:]]+@[^@[:space:]]+[.][^@[:space:]]+$'))
 or curr is null or curr !~ '^[A-Z]{3}$' or jsonb_typeof(p_bank) is distinct from 'object'
 or exists(select from jsonb_object_keys(p_bank) k where not(k=any(allow_keys))) then
   raise exception 'Check contact, currency and bank proof' using errcode='22023';
 end if;
 perform workspace_org_private.validate_vendor_bank_stage(p_id,p_bank);
 proof:=pras_private.payment_execution_proof(p_bank->>'proof_base64',p_bank->>'proof_mime');
 payload:=p_bank-array['proof_name','proof_mime','proof_base64'];
 select * into strict old_bank from workspace_org_private.vendor_sealed_bank b where b.request_id=p_id and b.secret_id is not null for update;
 insert into workspace_org_private.vendor_returned_bank_revisions(
  request_id,request_revision,created_by,reviewer_by,finance_by,returned_note,reviewed_at,decided_at,proof_sha256,prior_last_four,prior_commercial_registration,prior_tax_registration)
 values(p_id,r.request_revision,r.created_by,r.reviewer_by,r.finance_by,r.note,r.reviewed_at,r.decided_at,
  pg_catalog.sha256(old_bank.proof_bytes),old_bank.last_four,r.commercial_registration,r.tax_registration);
 sec:=vault.create_secret(payload::text,null,'Sealed vendor bank intake',null);
 update workspace_org_private.vendor_sealed_bank set secret_id=sec,
   last_four=right(regexp_replace(upper(p_bank->>'number'),'[[:space:]-]','','g'),4),
   proof_bytes=proof,proof_name=p_bank->>'proof_name',proof_mime=p_bank->>'proof_mime',sealed_at=clock_timestamp()
 where request_id=p_id;
 update workspace_org_private.vendor_registration_requests set commercial_registration=cr,tax_registration=tx,phone=v_phone,email=v_email,currency=curr,request_revision=r.request_revision+1,
   state='review',reviewer_by=null,finance_by=null,note=null,reviewed_at=null,decided_at=null where id=p_id;
 delete from vault.secrets where id=old_bank.secret_id;
end $function$
;
revoke all on function public.budget_v2_vendor_request_resubmit_with_bank(uuid,uuid,integer,text,text,text,jsonb) from public,anon,authenticated;
revoke all on function public.budget_v2_vendor_request_resubmit_with_bank(uuid,uuid,integer,text,text,text,jsonb,text,text) from public,anon,authenticated;
grant execute on function public.budget_v2_vendor_request_resubmit_with_bank(uuid,uuid,integer,text,text,text,jsonb,text,text) to authenticated;
CREATE OR REPLACE FUNCTION public.budget_v2_vendor_request_submit_with_bank(p_company uuid, p_department bigint, p_id uuid, p_name text, p_phone text, p_email text, p_currency text, p_supplier bigint, p_expected_version integer, p_bank jsonb, p_commercial_registration text, p_tax_registration text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare sealed uuid; proof bytea; bank_payload jsonb; old_req workspace_org_private.vendor_registration_requests; prior workspace_org_private.vendor_sealed_bank; old_payload jsonb; allow_keys text[]:=array['bank','holder','country','currency','bic','intermediary','intermediary_bic','kind','number','account_number','proof_name','proof_mime','proof_base64'];
 cr text; tx text;
begin
 -- Serialize retries and require identical data; do not replace snapshots.
 perform budget_v2.require_operations_identity();
 cr:=workspace_org_private.vendor_registration_identifier(p_commercial_registration);
 tx:=workspace_org_private.vendor_registration_identifier(p_tax_registration);
 if not coalesce(workspace_org_private.vendor_actor(p_company,p_department,'entry','add'),false) then
  raise exception 'Procurement Officer access required' using errcode='42501'; end if;
 perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('vendor-bank-intake:'||p_id::text,0));
 if p_expected_version=0 then
   if p_bank is null or jsonb_typeof(p_bank) is distinct from 'object' then raise exception 'Initial bank ownership proof is required' using errcode='22023'; end if;
   if length(btrim(p_name))>150 or (nullif(btrim(p_phone),'') is not null and
     (btrim(p_phone) !~ '^[+]?[0-9() .-]{5,30}$' or btrim(p_phone) !~ '[0-9]'))
     or (nullif(btrim(p_email),'') is not null and (length(btrim(p_email))>254 or
       btrim(p_email) !~ '^[^@[:space:]]+@[^@[:space:]]+[.][^@[:space:]]+$')) then
     raise exception 'Check the beneficiary name and contact details' using errcode='22023';
   end if;
   if exists(select from jsonb_object_keys(p_bank) k where not(k=any(allow_keys))) then raise exception 'Invalid initial bank data' using errcode='22023';end if;
   perform workspace_org_private.validate_vendor_bank_stage(p_id,p_bank);
   proof:=pras_private.payment_execution_proof(p_bank->>'proof_base64',p_bank->>'proof_mime');
   bank_payload:=p_bank-array['proof_name','proof_mime','proof_base64'];
 elsif p_bank is not null then
   raise exception 'Later account changes use verified payee administration' using errcode='22023';
 end if;
 if p_expected_version=0 and p_supplier is not null then
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('vendor-history:'||p_company::text||':'||p_supplier::text,0));
 end if;
 select * into old_req from workspace_org_private.vendor_registration_requests r where r.id=p_id for update;
 if found then
   if old_req.created_by is distinct from auth.uid() or
    (old_req.company_id,old_req.department_id,old_req.supplier_id,old_req.expected_version,old_req.vendor_name,old_req.phone,old_req.email,old_req.currency,old_req.commercial_registration,old_req.tax_registration)
    is distinct from (p_company,p_department,p_supplier,p_expected_version,btrim(p_name),nullif(btrim(p_phone),''),nullif(btrim(p_email),''),upper(btrim(p_currency)),cr,tx) then
      raise exception 'Vendor request ID is already used; open the existing request' using errcode='23505';
   end if;
   if p_expected_version>0 then return; end if;
   select * into prior from workspace_org_private.vendor_sealed_bank t where t.request_id=p_id;
   select v.decrypted_secret::jsonb into old_payload from vault.decrypted_secrets v where v.id=prior.secret_id;
   if old_payload is distinct from bank_payload or prior.proof_bytes is distinct from proof
     or prior.proof_name is distinct from p_bank->>'proof_name' or prior.proof_mime is distinct from p_bank->>'proof_mime' then
      raise exception 'Vendor bank request already exists; open its review record' using errcode='23505';
   end if;
   return;
 end if;
 if p_expected_version=0 and p_supplier is not null and not workspace_org_private.vendor_has_company_history(p_company,p_supplier) then
   raise exception 'Select a historical supplier from this company' using errcode='42501';end if;
 if p_expected_version=0 and p_supplier is not null and exists(select from workspace_org_private.vendor_registration_requests r where r.company_id=p_company and r.supplier_id=p_supplier and r.state in('review','finance','returned')) then
   raise exception 'There is already an open request for this historical vendor' using errcode='23505';end if;
 perform public.budget_v2_vendor_request_submit(p_company,p_department,p_id,p_name,p_phone,p_email,p_currency,p_supplier,p_expected_version);
 update workspace_org_private.vendor_registration_requests set commercial_registration=cr,tax_registration=tx where id=p_id;
 if p_expected_version>0 then return;end if;
 sealed:=vault.create_secret(bank_payload::text,null,'Sealed vendor bank intake',null);
 insert into workspace_org_private.vendor_sealed_bank(request_id,secret_id,last_four,staged_by,proof_bytes,proof_name,proof_mime)
 values(p_id,sealed,right(regexp_replace(upper(p_bank->>'number'),'[[:space:]-]','','g'),4),auth.uid(),proof,p_bank->>'proof_name',p_bank->>'proof_mime');
end $function$
;
revoke all on function public.budget_v2_vendor_request_submit_with_bank(uuid,bigint,uuid,text,text,text,text,bigint,integer,jsonb) from public,anon,authenticated;
revoke all on function public.budget_v2_vendor_request_submit_with_bank(uuid,bigint,uuid,text,text,text,text,bigint,integer,jsonb,text,text) from public,anon,authenticated;
grant execute on function public.budget_v2_vendor_request_submit_with_bank(uuid,bigint,uuid,text,text,text,text,bigint,integer,jsonb,text,text) to authenticated;
commit;
