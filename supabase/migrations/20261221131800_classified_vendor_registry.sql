begin;
alter table workspace_org_private.vendor_registration_requests add column registration_policy jsonb;
alter table workspace_org_private.vendor_company_enrollment add column registration_policy jsonb;

create function workspace_org_private.vendor_policy_details(p_policy jsonb,p_name text,p_phone text,p_email text,p_currency text,p_cr text,p_tax_status text,p_tax text)
returns jsonb language sql immutable set search_path='' as $$
 select p_policy||jsonb_build_object('name',p_name,'phone',p_phone,'email',p_email,'currency',p_currency,'commercial_registration',p_cr,'tax_status',p_tax_status,'tax_number',p_tax)
$$;
revoke all on function workspace_org_private.vendor_policy_details(jsonb,text,text,text,text,text,text,text) from public,anon,authenticated;
create function workspace_org_private.vendor_registered_bank(p_company uuid,p_supplier bigint)
returns jsonb language sql stable set search_path='' as $$
 select jsonb_build_object('bank',a.bank_name,'holder',a.holder_name,'country',a.country,'currency',a.currency,'bic',a.bic,'kind',a.account_kind,'number',v.decrypted_secret,'account_number',v2.decrypted_secret)
 from pras_private.canonical_vendor_beneficiaries l join pras_private.beneficiary_bank_accounts a on a.beneficiary_id=l.beneficiary_id and a.status='approved'
 join vault.decrypted_secrets v on v.id=a.secret_id left join vault.decrypted_secrets v2 on v2.id=a.account_number_secret_id
 where l.company_id=p_company and l.supplier_id=p_supplier order by a.updated_at desc limit 1
$$;
revoke all on function workspace_org_private.vendor_registered_bank(uuid,bigint) from public,anon,authenticated;
create function workspace_org_private.validate_classified_vendor(p_details jsonb,p_bank jsonb)
returns void language plpgsql set search_path='' as $$
declare m text; country text:=upper(btrim(p_bank->>'country'));number_value text:=regexp_replace(upper(coalesce(p_bank->>'number','')),'[[:space:]-]','','g');bic text:=nullif(upper(btrim(p_bank->>'bic')),'');
begin
 if p_details->>'kind' not in ('local_company','local_individual','international') then raise exception 'Only suppliers can be registered in Supplier Pricing';end if;
 m:=workspace_org_private.counterparty_registration_error(p_details,p_bank);
 if m is not null then raise exception '%',m using errcode='22023';end if;
 if p_bank->>'kind'='iban' and not pras_private.bank_iban_ok(number_value,country) then raise exception 'Enter a valid IBAN for the selected bank country';end if;
 if bic is not null and (bic!~'^[A-Z]{6}[A-Z0-9]{2}([A-Z0-9]{3})?$' or substr(bic,5,2)<>country) then raise exception 'Enter the correct SWIFT/BIC';end if;
 if nullif(p_bank->>'proof_base64','') is not null and (length(coalesce(btrim(p_bank->>'proof_name'),'')) not between 1 and 180 or p_bank->>'proof_name' ~ '[[:cntrl:]/\\]') then raise exception 'Invalid bank certificate filename';end if;
 if (nullif(btrim(p_bank->>'intermediary'),'') is null)<>(nullif(btrim(p_bank->>'intermediary_bic'),'') is null) then raise exception 'Enter both intermediary bank details or neither';end if;
end $$;
revoke all on function workspace_org_private.validate_classified_vendor(jsonb,jsonb) from public,anon,authenticated;

-- Keep existing strict checks in place for older registrations, while the new
-- classified entries use this explicit, server-validated registration policy.
do $patch$
declare f text;old text;replacement text;fn regprocedure;r_call text:='workspace_org_private.vendor_details_complete(r.phone,r.email,r.legal_registration_country,r.commercial_registration,r.tax_registration_status,r.tax_registration)';e_call text:='workspace_org_private.vendor_details_complete(e.phone,e.email,e.legal_registration_country,e.commercial_registration,e.tax_registration_status,e.tax_registration)';
begin
 for fn in select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid=p.pronamespace
  where n.nspname in('public','workspace_org_private') and p.proname in ('budget_v2_vendor_company_catalog','budget_v2_vendor_request_decide','vendor_assert_comparison_enrolled','vendor_pricing_state') loop
  f:=pg_get_functiondef(fn);
  f:=replace(f,r_call,'(r.registration_policy is not null or '||r_call||')');
  f:=replace(f,e_call,'(e.registration_policy is not null or '||e_call||')');
  f:=replace(f,'and b.proof_bytes is not null and b.consumed_at is null','and (r.registration_policy is not null or b.proof_bytes is not null) and b.consumed_at is null');
  f:=replace(f,$old$'pricing_eligible',$old$,$new$'registration_policy',e.registration_policy,'pricing_eligible',$new$);
  if (select proname from pg_proc where oid=fn::oid)='budget_v2_vendor_request_decide' then
    f:=replace(f,'documents_verified)','documents_verified,registration_policy)');
    f:=replace(f,'r.tax_registration_status,true);','r.tax_registration_status,true,r.registration_policy);');
    f:=replace(f,'documents_verified=true,version=v+1','documents_verified=true,registration_policy=r.registration_policy,version=v+1');
  end if;
  execute f;
 end loop;
end $patch$;

-- Initial registration, correction, and contacts use the same classified policy.
do $patch$
declare f text;old text;replacement text;fn regprocedure;
begin
 f:=pg_get_functiondef('workspace_org_private.vendor_evidence_complete(uuid,integer,text,text)'::regprocedure);
 old:='select (select count(*)';
 replacement:='select exists(select from workspace_org_private.vendor_registration_requests r where r.id=p_request and r.request_revision=p_revision and r.registration_policy is not null) or (select count(*)';
 if strpos(f,old)=0 then raise exception 'Unexpected vendor evidence helper';end if;execute replace(f,old,replacement);

 f:=pg_get_functiondef('workspace_org_private.vendor_stage_documents(uuid,integer,text,text,jsonb)'::regprocedure);
 old:='begin';
 replacement:=$new$begin
 if p_docs?'policy' then
   if jsonb_typeof(p_docs->'policy') is distinct from 'object' or exists(select from jsonb_object_keys(p_docs->'policy') as policy_key(v) where policy_key.v not in ('kind','entity_type','national_address','bank_address','beneficiary_address','bank_proof_pending')) then raise exception 'Invalid supplier registration policy';end if;
   if exists(select from workspace_org_private.vendor_registration_requests r where r.id=p_id and r.request_revision=p_revision and r.registration_policy is not null and r.registration_policy is distinct from p_docs->'policy') then raise exception 'Registration policy changed; reopen the current request';end if;
   update workspace_org_private.vendor_registration_requests set registration_policy=p_docs->'policy' where id=p_id;
   p_docs:=p_docs-'policy';
 end if;$new$;
 -- Only replace the first BEGIN, as the original body has one outer block.
 if strpos(f,old)=0 then raise exception 'Unexpected supplier document routine';end if;
 f:=overlay(f placing replacement from strpos(f,old) for length(old));
 old:='o:=p_docs->k;f:=null;m:=null;b:=null;reason_text:=null;';
 replacement:=old||$new$
  if o is null and exists(select from workspace_org_private.vendor_registration_requests r where r.id=p_id and r.registration_policy is not null) then continue;end if;$new$;
 if strpos(f,old)=0 then raise exception 'Unexpected supplier document iteration';end if;f:=replace(f,old,replacement);
 f:=replace(f,$old$if k='vat' and p_tax_status<>'registered' then$old$,$new$if k='vat' and p_tax_status<>'registered' and not exists(select from workspace_org_private.vendor_registration_requests r where r.id=p_id and r.registration_policy is not null) then$new$);
 execute f;

 -- Replace the strict legacy field gate only for an explicit new classification.
 for fn in select unnest(array[
 'public.budget_v2_vendor_request_submit_with_bank(uuid,bigint,uuid,text,text,text,text,bigint,integer,jsonb,text,text,text,text,jsonb)'::regprocedure,
 'public.budget_v2_vendor_request_resubmit_with_bank(uuid,uuid,integer,text,text,text,jsonb,text,text,text,text,jsonb)'::regprocedure,
 'public.budget_v2_vendor_contact_resubmit(uuid,uuid,integer,text,text,text,text,text,text,text,jsonb)'::regprocedure]) loop
  f:=pg_get_functiondef(fn);
  old:='if not workspace_org_private.vendor_details_complete(btrim(p_phone),btrim(p_email),lc,cr,ts,tx)';
  replacement:='if not (p_documents?''policy'') and not workspace_org_private.vendor_details_complete(btrim(p_phone),btrim(p_email),lc,cr,ts,tx)';
  if strpos(f,old)=0 then raise exception 'Unexpected vendor required fields';end if;f:=replace(f,old,replacement);
  if (select proname from pg_proc where oid=fn::oid)='budget_v2_vendor_request_submit_with_bank' then
   old:='if p_expected_version=0 then';
   replacement:=$new$if p_documents?'policy' then
    perform workspace_org_private.validate_classified_vendor(workspace_org_private.vendor_policy_details(p_documents->'policy',p_name,p_phone,p_email,p_currency,cr,ts,tx),
    case when p_expected_version=0 then p_bank else workspace_org_private.vendor_registered_bank(p_company,p_supplier) end);
    p_documents:=jsonb_set(p_documents,'{policy,bank_proof_pending}',to_jsonb(case when p_expected_version=0 then nullif(p_bank->>'proof_base64','') is null else exists(select from pras_private.canonical_vendor_beneficiaries l join pras_private.beneficiary_bank_accounts a on a.beneficiary_id=l.beneficiary_id and a.status='approved' where l.company_id=p_company and l.supplier_id=p_supplier and a.registration_proof_pending) end));
   end if;
 if p_expected_version=0 then$new$;
  elsif (select proname from pg_proc where oid=fn::oid)='budget_v2_vendor_request_resubmit_with_bank' then
   old:='perform workspace_org_private.validate_vendor_bank_stage(p_id,p_bank);';
   replacement:=$new$if p_documents?'policy' then
      perform workspace_org_private.validate_classified_vendor(workspace_org_private.vendor_policy_details(p_documents->'policy',r.vendor_name,p_phone,p_email,p_currency,cr,ts,tx),p_bank);
      p_documents:=jsonb_set(p_documents,'{policy,bank_proof_pending}',to_jsonb(nullif(p_bank->>'proof_base64','') is null));
    else perform workspace_org_private.validate_vendor_bank_stage(p_id,p_bank);end if;$new$;
  else
   old:='perform workspace_org_private.vendor_stage_documents(p_id,r.request_revision+1,lc,ts,p_documents);';
   replacement:=$new$if p_documents?'policy' then
    perform workspace_org_private.validate_classified_vendor(workspace_org_private.vendor_policy_details(p_documents->'policy',r.vendor_name,p_phone,p_email,p_currency,cr,ts,tx),workspace_org_private.vendor_registered_bank(p_company,r.supplier_id));
    p_documents:=jsonb_set(p_documents,'{policy,bank_proof_pending}',to_jsonb(exists(select from pras_private.canonical_vendor_beneficiaries l join pras_private.beneficiary_bank_accounts a on a.beneficiary_id=l.beneficiary_id and a.status='approved' where l.company_id=p_company and l.supplier_id=r.supplier_id and a.registration_proof_pending)));
   end if;
 perform workspace_org_private.vendor_stage_documents(p_id,r.request_revision+1,lc,ts,p_documents);$new$;
  end if;
  if strpos(f,old)=0 then raise exception 'Unexpected classified supplier validation point';end if;f:=replace(f,old,replacement);
  if (select proname from pg_proc where oid=fn::oid)='budget_v2_vendor_request_submit_with_bank' then
   old:='perform workspace_org_private.validate_vendor_bank_stage(p_id,p_bank);';
   replacement:='if not (p_documents?''policy'') then perform workspace_org_private.validate_vendor_bank_stage(p_id,p_bank);end if;';
   if strpos(f,old)=0 then raise exception 'Unexpected initial supplier bank validation';end if;f:=replace(f,old,replacement);
  end if;
  if (select proname from pg_proc where oid=fn::oid)<>'budget_v2_vendor_contact_resubmit' then
   old:='proof:=pras_private.payment_execution_proof(p_bank->>''proof_base64'',p_bank->>''proof_mime'');';
   replacement:=$new$if not (p_documents?'policy') or nullif(p_bank->>'proof_base64','') is not null then
     proof:=pras_private.payment_execution_proof(p_bank->>'proof_base64',p_bank->>'proof_mime');
   elsif nullif(p_bank->>'proof_name','') is not null or nullif(p_bank->>'proof_mime','') is not null then raise exception 'Attach the complete bank certificate or leave it empty';end if;$new$;
   if strpos(f,old)=0 then raise exception 'Unexpected supplier bank proof validation';end if;f:=replace(f,old,replacement);
   -- Returned registration history stores a digest of the old proof. A missing
   -- certificate has a stable empty digest, not an invented proof document.
   f:=replace(f,'sha256(old_bank.proof_bytes)','sha256(coalesce(old_bank.proof_bytes,''''::bytea))');
  end if;
  execute f;
 end loop;
 f:=pg_get_functiondef('workspace_org_private.vendor_activate_verified_bank()'::regprocedure);
 old:='if not exists(select from workspace_org_private.vendor_bank_evidence_events e';
 replacement:='if (new.registration_policy is null or stage.proof_bytes is not null) and not exists(select from workspace_org_private.vendor_bank_evidence_events e';
 if strpos(f,old)=0 then raise exception 'Unexpected supplier approval evidence gate';end if;f:=replace(f,old,replacement);
 old:='values(beneficiary,new.company_id,btrim(new.vendor_name),''company'',''approved'',new.finance_by,clock_timestamp(),new.phone,new.email);';
 replacement:=$new$values(beneficiary,new.company_id,btrim(new.vendor_name),case when new.registration_policy->>'kind'='local_individual' or new.registration_policy->>'entity_type'='individual' then 'individual' else 'company' end,'approved',new.finance_by,clock_timestamp(),new.phone,new.email);
 if new.registration_policy is not null then
    update pras_private.beneficiaries set registration_policy=workspace_org_private.vendor_policy_details(new.registration_policy,new.vendor_name,new.phone,new.email,new.currency,new.commercial_registration,new.tax_registration_status,new.tax_registration) where id=beneficiary;
 end if;$new$;
 if strpos(f,old)=0 then raise exception 'Unexpected canonical beneficiary insert';end if;f:=replace(f,old,replacement);
 old:='perform pras_private.insert_verified_payee_bank(gen_random_uuid(),beneficiary,null,bank_data);';
 replacement:=$new$if new.registration_policy is null then perform pras_private.insert_verified_payee_bank(gen_random_uuid(),beneficiary,null,bank_data);
 else perform pras_private.insert_registered_payee_bank(gen_random_uuid(),beneficiary,null,bank_data,new.registration_policy->>'kind');end if;$new$;
 if strpos(f,old)=0 then raise exception 'Unexpected canonical bank insertion';end if;execute replace(f,old,replacement);
end $patch$;

-- The Finance comparison response carries only the registration status,
-- not protected bank identifiers or attachments.
do $patch$
declare f text;old text;replacement text;
begin
 f:=pg_get_functiondef('public.budget_v2_vendor_comparison_status(bigint)'::regprocedure);
 old:='''status'',workspace_org_private.vendor_pricing_state(company,cs.supplier_id),';
 replacement:=$new$'status',workspace_org_private.vendor_pricing_state(company,cs.supplier_id),
 'bank_proof_pending',exists(select from pras_private.canonical_vendor_beneficiaries l join pras_private.beneficiary_bank_accounts a on a.beneficiary_id=l.beneficiary_id and a.status='approved' where l.company_id=company and l.supplier_id=cs.supplier_id and a.registration_proof_pending)
  or exists(select from workspace_org_private.vendor_registration_requests r join workspace_org_private.vendor_sealed_bank b on b.request_id=r.id where r.company_id=company and r.supplier_id=cs.supplier_id and r.state in('review','finance','returned') and b.secret_id is not null and b.proof_bytes is null),$new$;
 if strpos(f,old)=0 then raise exception 'Unexpected Finance vendor status projection';end if;execute replace(f,old,replacement);
end $patch$;
commit;
