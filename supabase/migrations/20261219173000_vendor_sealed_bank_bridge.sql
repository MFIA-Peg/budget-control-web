begin;
create table workspace_org_private.vendor_sealed_bank(
 request_id uuid primary key references workspace_org_private.vendor_registration_requests(id),
 secret_id uuid, last_four text not null, staged_by uuid not null,
 proof_bytes bytea, proof_name text, proof_mime text,
 sealed_at timestamptz not null default clock_timestamp(), consumed_at timestamptz,
 beneficiary_id uuid references pras_private.beneficiaries(id)
);
alter table workspace_org_private.vendor_sealed_bank enable row level security;
revoke all on workspace_org_private.vendor_sealed_bank from public,anon,authenticated;

-- Validation below mirrors the installed verified-payee helper; the final
-- bridge invokes the helper again before any beneficiary becomes payable.
create function workspace_org_private.validate_vendor_bank_stage(p_id uuid,p_data jsonb)
returns void language plpgsql set search_path='' as $$
declare
  bank text:=btrim(coalesce(p_data->>'bank',''));
  holder text:=btrim(coalesce(p_data->>'holder',''));
  country_code text:=upper(btrim(coalesce(p_data->>'country','')));
  currency_code text:=upper(btrim(coalesce(p_data->>'currency','')));
  bank_bic text:=nullif(upper(btrim(coalesce(p_data->>'bic',''))),'');
  middle_name text:=nullif(btrim(coalesce(p_data->>'intermediary','')),'');
  middle_bic text:=nullif(upper(btrim(coalesce(p_data->>'intermediary_bic',''))),'');
  kind text:=coalesce(p_data->>'kind','');
  number_value text:=regexp_replace(upper(coalesce(p_data->>'number','')),'[[:space:]-]','','g');
  secondary_number text:=nullif(regexp_replace(upper(coalesce(p_data->>'account_number','')),'[[:space:]-]','','g'),'');
  validation_message text;
  filename text := btrim(p_data->>'proof_name');
begin
  validation_message:=case
    when p_id is null or jsonb_typeof(p_data) is distinct from 'object'
      then 'Bank account details are missing. Reopen the form and re-enter the account.'
    when length(bank) not between 1 and 150 then 'Enter the bank name (1 to 150 characters).'
    when length(holder) not between 1 and 150 then 'Enter the account holder name (1 to 150 characters).'
    when country_code !~ '^[A-Z]{2}$' then 'Select the bank country.'
    when currency_code !~ '^[A-Z]{3}$' then 'Choose a currency with a three-letter code.'
    when kind not in ('iban','account') then 'Choose IBAN or account number.'
    when bank_bic is not null and bank_bic !~ '^[A-Z]{6}[A-Z0-9]{2}([A-Z0-9]{3})?$'
      then 'Enter a SWIFT/BIC code of 8 or 11 characters.'
    when bank_bic is not null and substr(bank_bic,5,2)<>country_code
      then 'The country in the SWIFT/BIC code does not match the selected bank country.'
    when country_code <> 'SA' and kind='account' and bank_bic is null
      then 'Enter the SWIFT/BIC code when using an account number without an IBAN.'
    when (middle_name is null) <> (middle_bic is null)
      then 'Enter both the intermediary bank name and its SWIFT/BIC code, or leave both blank.'
    when length(middle_name)>150 then 'Enter an intermediary bank name of at most 150 characters.'
    when middle_bic is not null and middle_bic !~ '^[A-Z]{6}[A-Z0-9]{2}([A-Z0-9]{3})?$'
      then 'Enter an intermediary bank SWIFT/BIC code of 8 or 11 characters.'
    when country_code='SA' and kind<>'iban' then 'Enter the Saudi IBAN. An account number alone cannot be used for a Saudi bank.'
    when kind='iban' and not pras_private.bank_iban_ok(number_value,country_code)
      then 'Enter a valid IBAN that matches the selected bank country.'
    when secondary_number is not null and (kind<>'iban' or secondary_number !~ '^[A-Z0-9]{4,34}$')
      then 'Enter the optional account number alongside the IBAN, using 4 to 34 letters or digits.'
    when kind='account' and number_value !~ '^[A-Z0-9]{4,34}$'
      then 'Enter an account number using 4 to 34 letters or digits.'
  end;
  if validation_message is not null then
    raise exception '%',validation_message using errcode='22023';
  end if;

  if filename is null or length(filename) not between 1 and 180 or filename ~ '[[:cntrl:]/\\]' then
    raise exception 'Attach an account ownership proof' using errcode='22023';
  end if;
  perform pras_private.payment_execution_proof(p_data->>'proof_base64',p_data->>'proof_mime');
end $$;
revoke all on function workspace_org_private.validate_vendor_bank_stage(uuid,jsonb) from public,anon,authenticated;
create function public.budget_v2_vendor_request_submit_with_bank(
 p_company uuid,p_department bigint,p_id uuid,p_name text,p_phone text,p_email text,p_currency text,
 p_supplier bigint,p_expected_version integer,p_bank jsonb)
returns void language plpgsql security definer set search_path='' as $$
declare sealed uuid; proof bytea; bank_payload jsonb; old_req workspace_org_private.vendor_registration_requests; prior workspace_org_private.vendor_sealed_bank; old_payload jsonb; allow_keys text[]:=array['bank','holder','country','currency','bic','intermediary','intermediary_bic','kind','number','account_number','proof_name','proof_mime','proof_base64'];
begin
 -- Serialize retries and require identical data; do not replace snapshots.
 perform budget_v2.require_operations_identity();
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
 select * into old_req from workspace_org_private.vendor_registration_requests r where r.id=p_id for update;
 if found then
   if old_req.created_by is distinct from auth.uid() or
    (old_req.company_id,old_req.department_id,old_req.supplier_id,old_req.expected_version,old_req.vendor_name,old_req.phone,old_req.email,old_req.currency)
    is distinct from (p_company,p_department,p_supplier,p_expected_version,btrim(p_name),nullif(btrim(p_phone),''),nullif(btrim(p_email),''),upper(btrim(p_currency))) then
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
 perform public.budget_v2_vendor_request_submit(p_company,p_department,p_id,p_name,p_phone,p_email,p_currency,p_supplier,p_expected_version);
 if p_expected_version>0 then return;end if;
 sealed:=vault.create_secret(bank_payload::text,null,'Sealed vendor bank intake',null);
 insert into workspace_org_private.vendor_sealed_bank(request_id,secret_id,last_four,staged_by,proof_bytes,proof_name,proof_mime)
 values(p_id,sealed,right(regexp_replace(upper(p_bank->>'number'),'[[:space:]-]','','g'),4),auth.uid(),proof,p_bank->>'proof_name',p_bank->>'proof_mime');
end $$;
revoke execute on function public.budget_v2_vendor_request_submit(uuid,bigint,uuid,text,text,text,text,bigint,integer) from public,anon,authenticated;
revoke all on function public.budget_v2_vendor_request_submit_with_bank(uuid,bigint,uuid,text,text,text,text,bigint,integer,jsonb) from public,anon,authenticated;
grant execute on function public.budget_v2_vendor_request_submit_with_bank(uuid,bigint,uuid,text,text,text,text,bigint,integer,jsonb) to authenticated;

create function workspace_org_private.vendor_activate_verified_bank()
returns trigger language plpgsql security definer set search_path='' as $$
declare stage workspace_org_private.vendor_sealed_bank; bank_data jsonb; beneficiary uuid;
begin
 if old.state=new.state or new.state not in('finance','approved') or new.expected_version<>0 then return new; end if;
 select * into stage from workspace_org_private.vendor_sealed_bank s where s.request_id=new.id and s.secret_id is not null for update;
 if not found or stage.staged_by is distinct from new.created_by then
   raise exception 'Initial vendor bank ownership evidence is missing' using errcode='22023';
 end if;
 if new.state='finance' then return new; end if;
 if old.state<>'finance' or new.finance_by is distinct from auth.uid() or new.reviewer_by is null
  or new.finance_by in(new.created_by,new.reviewer_by) or new.reviewer_by=new.created_by
  or not coalesce(workspace_org_private.vendor_actor(new.company_id,null,'approver','approve'),false) then
  raise exception 'Independent Procurement and Finance approval required' using errcode='42501';
 end if;
 if not exists(select from workspace_org_private.vendor_company_enrollment e
   where e.company_id=new.company_id and e.supplier_id=new.supplier_id and e.approved_by=new.finance_by) then
  raise exception 'Vendor company approval is not available' using errcode='42501';
 end if;
 if not exists(select from workspace_org_private.vendor_bank_evidence_events e where e.request_id=new.id and e.actor=auth.uid()
   and e.viewed_at>=new.reviewed_at and e.stage='finance') then
   raise exception 'Open the vendor bank ownership evidence before final approval' using errcode='42501';
 end if;
 if exists(select from pras_private.beneficiaries b where b.company_id=new.company_id and b.status='approved'
   and lower(btrim(b.name))=lower(btrim(new.vendor_name))) then
   raise exception 'A verified payee with this exact name exists. An explicit verified payee link is required before provisioning.' using errcode='23505';
 end if;
 select v.decrypted_secret::jsonb into strict bank_data from vault.decrypted_secrets v where v.id=stage.secret_id;
 -- Match the same current direct verified-payee policy: company beneficiary
 -- and current official proof, not a legacy Treasury-approval bypass.
 if length(btrim(new.vendor_name)) not between 1 and 150 then raise exception 'Vendor payee name must be 1–150 characters' using errcode='22023';end if;
 bank_data:=bank_data||jsonb_build_object('proof_name',stage.proof_name,'proof_mime',stage.proof_mime,
  'proof_base64',encode(stage.proof_bytes,'base64'));
 beneficiary:=gen_random_uuid();
 insert into pras_private.beneficiaries(id,company_id,name,beneficiary_type,status,created_by,submitted_at,contact_phone,contact_email)
 values(beneficiary,new.company_id,btrim(new.vendor_name),'company','approved',new.finance_by,clock_timestamp(),new.phone,new.email);
 perform pras_private.insert_verified_payee_bank(gen_random_uuid(),beneficiary,null,bank_data);
 insert into pras_private.beneficiary_review_events(beneficiary_id,from_status,to_status,actor_id,actor_name,note)
 select beneficiary,'draft','approved',m.user_id,m.display_name,'Approved canonical vendor activated with attached bank ownership evidence'
 from budget_v2.members m where m.user_id=new.finance_by;
 insert into pras_private.canonical_vendor_beneficiaries(company_id,supplier_id,beneficiary_id,linked_by)
 values(new.company_id,new.supplier_id,beneficiary,new.finance_by);
 update workspace_org_private.vendor_sealed_bank s set secret_id=null,proof_bytes=null,proof_name=null,proof_mime=null,beneficiary_id=beneficiary,consumed_at=clock_timestamp() where s.request_id=new.id;
 delete from vault.secrets v where v.id=stage.secret_id;
 return new;
end $$;
revoke all on function workspace_org_private.vendor_activate_verified_bank() from public,anon,authenticated;
create trigger workspace_vendor_verified_bank after update of state on workspace_org_private.vendor_registration_requests
 for each row execute function workspace_org_private.vendor_activate_verified_bank();

create table workspace_org_private.vendor_bank_evidence_events(
 id bigint generated always as identity primary key, request_id uuid not null references workspace_org_private.vendor_registration_requests(id),
 actor uuid not null, stage text not null, viewed_at timestamptz not null default clock_timestamp()
);
alter table workspace_org_private.vendor_bank_evidence_events enable row level security;
revoke all on workspace_org_private.vendor_bank_evidence_events from public,anon,authenticated;
create function public.budget_v2_vendor_open_bank_evidence(p_company uuid,p_id uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare r workspace_org_private.vendor_registration_requests; stage workspace_org_private.vendor_sealed_bank;
begin
 perform budget_v2.require_operations_identity();
 select * into r from workspace_org_private.vendor_registration_requests v where v.id=p_id and v.company_id=p_company for share;
 if not found or not ((r.state='review' and auth.uid()<>r.created_by and workspace_org_private.vendor_actor(p_company,r.department_id,'reviewer','review'))
   or (r.state='finance' and auth.uid() not in(r.created_by,r.reviewer_by) and workspace_org_private.vendor_actor(p_company,null,'approver','approve'))) then
   raise exception 'Scoped vendor reviewer access required' using errcode='42501';
 end if;
 select * into stage from workspace_org_private.vendor_sealed_bank s where s.request_id=p_id and s.secret_id is not null for share;
 if not found then raise exception 'Bank evidence unavailable' using errcode='42501';end if;
 insert into workspace_org_private.vendor_bank_evidence_events(request_id,actor,stage) values(p_id,auth.uid(),r.state);
 return jsonb_build_object('filename',stage.proof_name,'mime',stage.proof_mime,'content_base64',encode(stage.proof_bytes,'base64'),'last_four',stage.last_four);
end $$;
revoke all on function public.budget_v2_vendor_open_bank_evidence(uuid,uuid) from public,anon,authenticated;
grant execute on function public.budget_v2_vendor_open_bank_evidence(uuid,uuid) to authenticated;

alter table workspace_org_private.vendor_registration_requests add column request_revision integer not null default 1;
create table workspace_org_private.vendor_returned_bank_revisions(
 request_id uuid references workspace_org_private.vendor_registration_requests(id),
 request_revision integer not null, created_by uuid not null, reviewer_by uuid, finance_by uuid,
 returned_note text, reviewed_at timestamptz, decided_at timestamptz, proof_sha256 bytea not null,
 prior_last_four text not null, replaced_at timestamptz not null default clock_timestamp(),
 primary key(request_id,request_revision)
);
alter table workspace_org_private.vendor_returned_bank_revisions enable row level security;
revoke all on workspace_org_private.vendor_returned_bank_revisions from public,anon,authenticated;

create function public.budget_v2_vendor_request_resubmit_with_bank(
 p_company uuid,p_id uuid,p_revision integer,p_phone text,p_email text,p_currency text,p_bank jsonb)
returns void language plpgsql security definer set search_path='' as $$
declare r workspace_org_private.vendor_registration_requests; old_bank workspace_org_private.vendor_sealed_bank;
 proof bytea; payload jsonb; sec uuid; v_phone text:=nullif(btrim(p_phone),''); v_email text:=nullif(btrim(p_email),''); curr text:=upper(btrim(p_currency));
 allow_keys text[]:=array['bank','holder','country','currency','bic','intermediary','intermediary_bic','kind','number','account_number','proof_name','proof_mime','proof_base64'];
begin
 perform budget_v2.require_operations_identity();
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
  request_id,request_revision,created_by,reviewer_by,finance_by,returned_note,reviewed_at,decided_at,proof_sha256,prior_last_four)
 values(p_id,r.request_revision,r.created_by,r.reviewer_by,r.finance_by,r.note,r.reviewed_at,r.decided_at,
  pg_catalog.sha256(old_bank.proof_bytes),old_bank.last_four);
 sec:=vault.create_secret(payload::text,null,'Sealed vendor bank intake',null);
 update workspace_org_private.vendor_sealed_bank set secret_id=sec,
   last_four=right(regexp_replace(upper(p_bank->>'number'),'[[:space:]-]','','g'),4),
   proof_bytes=proof,proof_name=p_bank->>'proof_name',proof_mime=p_bank->>'proof_mime',sealed_at=clock_timestamp()
 where request_id=p_id;
 update workspace_org_private.vendor_registration_requests set phone=v_phone,email=v_email,currency=curr,request_revision=r.request_revision+1,
   state='review',reviewer_by=null,finance_by=null,note=null,reviewed_at=null,decided_at=null where id=p_id;
 delete from vault.secrets where id=old_bank.secret_id;
end $$;
revoke all on function public.budget_v2_vendor_request_resubmit_with_bank(uuid,uuid,integer,text,text,text,jsonb) from public,anon,authenticated;
grant execute on function public.budget_v2_vendor_request_resubmit_with_bank(uuid,uuid,integer,text,text,text,jsonb) to authenticated;
commit;
