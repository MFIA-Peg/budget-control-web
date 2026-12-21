begin;
alter table pras_private.beneficiaries add column registration_policy jsonb;
create table pras_private.beneficiary_registration_documents(
 beneficiary_id uuid not null references pras_private.beneficiaries(id),
 kind text not null check(kind in ('commercial','address','vat','zakat')),
 filename text not null,mime text not null,content bytea not null,updated_at timestamptz not null default now(),
 primary key(beneficiary_id,kind)
);
alter table pras_private.beneficiary_registration_documents enable row level security;
revoke all on pras_private.beneficiary_registration_documents from public,anon,authenticated;
-- Government agencies may repeat for distinct service types, but a duplicate
-- agency/service pair or approved biller number within a company is prohibited.
create unique index classified_government_service_unique on pras_private.beneficiaries(company_id,lower(btrim(name)),lower(btrim(registration_policy->>'service_type')))
 where registration_policy->>'kind'='government' and status<>'removed';
create unique index classified_biller_number_unique on pras_private.beneficiaries(company_id,(registration_policy->>'biller_number'))
 where registration_policy->>'kind'='approved_biller' and status<>'removed';
CREATE FUNCTION pras_private.insert_registered_payee_bank(p_id uuid, p_beneficiary_id uuid, p_replaces_id uuid, p_data jsonb,p_classification text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
  secondary_id uuid;
  secured uuid;
  validation_message text;
  proof bytea;
  filename text := btrim(p_data->>'proof_name');
begin
  validation_message:=case
    when p_id is null or jsonb_typeof(p_data) is distinct from 'object'
      then 'Bank account details are missing. Reopen the form and re-enter the account.'
    when length(bank)>150 or (p_classification<>'local_individual' and length(bank)<1) then 'Enter the bank name (1 to 150 characters).'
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

  if nullif(p_data->>'proof_base64','') is not null then
    if filename is null or length(filename) not between 1 and 180 or filename ~ '[[:cntrl:]/\\]' then raise exception 'Invalid account ownership proof' using errcode='22023';end if;
    proof:=pras_private.payment_execution_proof(p_data->>'proof_base64',p_data->>'proof_mime');
    if proof is null or octet_length(proof)=0 then raise exception 'Invalid account ownership proof' using errcode='22023';end if;
  elsif nullif(filename,'') is not null or nullif(p_data->>'proof_mime','') is not null then raise exception 'Attach the complete evidence file or leave it empty' using errcode='22023';end if;
  if p_replaces_id is not null then
    if exists(select 1 from pras_private.payment_drafts where bank_account_id=p_replaces_id)
      or exists(select 1 from pras_private.beneficiary_bank_accounts where replaces_id=p_replaces_id
        and status in ('pending_treasury','pending_finance','pending_executive')) then
      raise exception 'This account is in use or has a pending change. Add an alternative account instead.' using errcode='22023';
    end if;
    update pras_private.beneficiary_bank_accounts set status='superseded',version=version+1,updated_at=clock_timestamp()
    where id=p_replaces_id and beneficiary_id=p_beneficiary_id and status='approved';
    if not found then raise exception 'Select an active account for this beneficiary' using errcode='22023'; end if;
    perform pras_private.bank_event(p_replaces_id,'superseded');
  end if;

  if exists(select 1 from pras_private.beneficiary_bank_accounts a join vault.decrypted_secrets s on s.id=a.secret_id
    where a.beneficiary_id=p_beneficiary_id and a.status='approved' and s.decrypted_secret=number_value) then
    raise exception 'This bank account is already registered' using errcode='22023';
  end if;

  if secondary_number is not null then
    secondary_id:=vault.create_secret(secondary_number,null,'PRAS beneficiary account number',null);
  end if;
  secured:=vault.create_secret(number_value,null,'PRAS beneficiary bank identifier',null);
  insert into pras_private.beneficiary_bank_accounts(id,beneficiary_id,replaces_id,bank_name,holder_name,country,currency,bic,
    intermediary_name,intermediary_bic,account_kind,last_four,secret_id,created_by,account_number_secret_id,status,registration_proof_pending)
  values(p_id,p_beneficiary_id,p_replaces_id,bank,holder,country_code,currency_code,bank_bic,middle_name,middle_bic,
    kind,right(number_value,4),secured,auth.uid(),secondary_id,'approved',proof is null);
  if proof is not null then
    insert into pras_private.verified_payee_proofs(bank_id,filename,mime,content) values(p_id,filename,p_data->>'proof_mime',proof);
    perform pras_private.bank_event(p_id,'approved_with_attachment');
  else perform pras_private.bank_event(p_id,'registered_awaiting_ownership_proof');end if;
end;
$function$;
revoke all on function pras_private.insert_registered_payee_bank(uuid,uuid,uuid,jsonb,text) from public,anon,authenticated;
create function pras_private.store_classified_payee_documents(p_id uuid,p_docs jsonb)
returns void language plpgsql set search_path='' as $$
declare k text;doc jsonb;filename text;mime text;bytes bytea;
begin
 if jsonb_typeof(p_docs) is distinct from 'object' or exists(select from jsonb_object_keys(p_docs) x where x not in ('commercial','address','vat','zakat')) then raise exception 'Invalid registration documents';end if;
 for k,doc in select key,value from jsonb_each(p_docs) loop
  filename:=btrim(doc->>'filename');mime:=doc->>'mime';
  if filename is null or length(filename) not between 1 and 180 or filename ~ '[[:cntrl:]/\\]' then raise exception 'Invalid registration attachment';end if;
  bytes:=pras_private.payment_execution_proof(doc->>'content_base64',mime);
  insert into pras_private.beneficiary_registration_documents(beneficiary_id,kind,filename,mime,content) values(p_id,k,filename,mime,bytes)
    on conflict(beneficiary_id,kind) do update set filename=excluded.filename,mime=excluded.mime,content=excluded.content,updated_at=clock_timestamp();
 end loop;
end $$;
revoke all on function pras_private.store_classified_payee_documents(uuid,jsonb) from public,anon,authenticated;

create function public.budget_v2_pras_save_classified_payee(p_id uuid,p_version integer,p_company uuid,p_details jsonb,p_accounts jsonb,p_documents jsonb)
returns text language plpgsql security definer set search_path='' as $$
declare
 b pras_private.beneficiaries; existing_bank jsonb; account jsonb; error_text text;
 kind text:=p_details->>'kind'; nm text:=btrim(p_details->>'name'); entity text;
 ph text:=nullif(btrim(p_details->>'phone'),'');em text:=nullif(btrim(p_details->>'email'),'');
 expiry date:=nullif(p_details->>'document_expiry','')::date; prior_status text;
 biller boolean:=kind in('government','approved_biller');
begin
 perform budget_v2.require_operations_identity();
 perform pras_private.require_payee_company(p_company);
 if p_id is null or jsonb_typeof(p_accounts) is distinct from 'array' or jsonb_array_length(p_accounts)>5 then raise exception 'Invalid registration' using errcode='22023';end if;
 if expiry is not null and (not isfinite(expiry) or expiry<(now() at time zone 'Asia/Riyadh')::date) then raise exception 'Enter a current expiry date' using errcode='22023';end if;
 if exists(select from jsonb_object_keys(p_details) x where x not in('kind','name','entity_type','commercial_registration','phone','email','currency','tax_status','tax_number','national_address','bank_address','beneficiary_address','service_type','biller_number','document_expiry')) then raise exception 'Unknown registration field';end if;
 perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(p_id::text,0));
 select * into b from pras_private.beneficiaries x where x.id=p_id for update;
 if found then
  if b.company_id<>p_company or b.status='removed' or (b.created_by<>auth.uid() and not pras_private.payee_bank_officer(p_company)) then raise exception 'Beneficiary unavailable' using errcode='42501';end if;
  if b.version is distinct from p_version then raise exception 'Registration changed. Refresh the register' using errcode='40001';end if;
  if b.registration_policy is not null and b.registration_policy->>'kind'<>kind then raise exception 'The registration type cannot be changed; create the correct registration separately';end if;
  if pras_private.payee_has_payments(p_id) and (b.name<>nm or b.registration_policy is not null and (b.registration_policy->>'service_type' is distinct from p_details->>'service_type' or b.registration_policy->>'biller_number' is distinct from p_details->>'biller_number')) then raise exception 'A used beneficiary cannot change identity';end if;
  prior_status:=b.status;
 else
  if p_version is not null then raise exception 'Beneficiary unavailable' using errcode='42501';end if;
  prior_status:='draft';
 end if;
 if biller then
  if jsonb_array_length(p_accounts)<>0 then raise exception 'Billers do not have beneficiary bank accounts';end if;
  error_text:=workspace_org_private.counterparty_registration_error(p_details,null);
 elsif jsonb_array_length(p_accounts)>0 then
  for account in select value from jsonb_array_elements(p_accounts) loop
   error_text:=workspace_org_private.counterparty_registration_error(p_details,account);if error_text is not null then raise exception '%' ,error_text using errcode='22023';end if;
  end loop;
 else
  -- Validate unchanged banking details without exposing identifiers to the client.
  select jsonb_build_object('bank',a.bank_name,'holder',a.holder_name,'country',a.country,'currency',a.currency,'bic',a.bic,'kind',a.account_kind,'number',v.decrypted_secret,'account_number',v2.decrypted_secret)
   into existing_bank from pras_private.beneficiary_bank_accounts a
   join vault.decrypted_secrets v on v.id=a.secret_id left join vault.decrypted_secrets v2 on v2.id=a.account_number_secret_id
   where a.beneficiary_id=p_id and a.status='approved' order by a.updated_at desc limit 1;
  error_text:=workspace_org_private.counterparty_registration_error(p_details,existing_bank);
 end if;
 if error_text is not null then raise exception '%',error_text using errcode='22023';end if;
 entity:=case kind when 'local_individual' then 'individual' when 'international' then p_details->>'entity_type' else 'company' end;
 -- Billers are defined in the register, not disguised as bank accounts. Until a
 -- dedicated biller payment method is available they cannot be paid as transfers.
 if b.id is null then
   insert into pras_private.beneficiaries(id,company_id,name,beneficiary_type,status,document_expiry,created_by,contact_phone,contact_email,submitted_at,registration_policy,payment_hold)
   values(p_id,p_company,nm,entity,'approved',expiry,auth.uid(),ph,em,clock_timestamp(),p_details,biller) returning * into b;
 else
   update pras_private.beneficiaries set name=nm,beneficiary_type=entity,status='approved',document_expiry=expiry,
    contact_phone=ph,contact_email=em,registration_policy=p_details,version=version+1,updated_at=clock_timestamp() where id=p_id returning * into b;
 end if;
 for account in select value from jsonb_array_elements(p_accounts) loop
  perform pras_private.insert_registered_payee_bank(gen_random_uuid(),p_id,(account->>'replaces_id')::uuid,account,kind);
 end loop;
 perform pras_private.store_classified_payee_documents(p_id,p_documents);
 insert into pras_private.beneficiary_review_events(beneficiary_id,from_status,to_status,actor_id,actor_name,note)
 select p_id,prior_status,'approved',user_id,display_name,'Classified beneficiary registration saved' from budget_v2.members where user_id=auth.uid();
 return 'BEN-'||b.beneficiary_no;
end $$;
revoke all on function public.budget_v2_pras_save_classified_payee(uuid,integer,uuid,jsonb,jsonb,jsonb) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_save_classified_payee(uuid,integer,uuid,jsonb,jsonb,jsonb) to authenticated;
-- The shared register exposes policy fields only to the existing authorized editors.
do $patch$
declare f text;old text;replacement text;
begin
 f:=pg_get_functiondef(coalesce(to_regprocedure('workspace_operations_impl.budget_v2_pras_payee_registry(uuid,text,integer)'),'public.budget_v2_pras_payee_registry(uuid,text,integer)'::regprocedure));
 old:='b.status,b.document_expiry,b.version,b.payment_hold';
 replacement:='b.status,b.document_expiry,b.version,b.payment_hold,b.registration_policy->>''kind'' as registration_kind,case when bank_access or b.created_by=auth.uid() then b.registration_policy end as registration_policy';
 if strpos(f,old)=0 then raise exception 'Unexpected beneficiary register projection';end if;
 f:=replace(f,old,replacement);
 old:='''currency'',a.currency,''country'',a.country';
 replacement:='''currency'',a.currency,''country'',a.country,''registration_proof_pending'',a.registration_proof_pending';
 if strpos(f,old)=0 then raise exception 'Unexpected beneficiary bank projection';end if;
 execute replace(f,old,replacement);
end $patch$;
commit;
