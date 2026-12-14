CREATE OR REPLACE FUNCTION pras_private.insert_registration_bank(p_id uuid, p_beneficiary_id uuid, p_replaces_id uuid, p_data jsonb, p_initial boolean)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  payee pras_private.beneficiaries%rowtype;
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
begin
  if not p_initial then perform pras_private.require_admin(); end if;
  select * into payee from pras_private.beneficiaries where id=p_beneficiary_id for share;
  if not found or (case when p_initial then
      payee.status<>'draft' or payee.created_by is distinct from auth.uid() or p_replaces_id is not null
    else payee.status<>'approved' end) or payee.document_expiry < (now() at time zone 'Asia/Riyadh')::date then
    raise exception 'An approved beneficiary with current documents is required' using errcode='22023';
  end if;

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

  if exists(select 1 from pras_private.beneficiary_bank_accounts where id=p_id and created_by=auth.uid()
    and beneficiary_id=p_beneficiary_id) then return; end if;
  if p_replaces_id is not null then
    perform 1 from pras_private.beneficiary_bank_accounts where id=p_replaces_id and beneficiary_id=p_beneficiary_id and status='approved' for update;
    if not found then raise exception 'Select an approved account for this beneficiary' using errcode='22023'; end if;
  end if;

  if secondary_number is not null then
    secondary_id:=vault.create_secret(secondary_number,null,'PRAS beneficiary account number',null);
  end if;
  secured:=vault.create_secret(number_value,null,'PRAS beneficiary bank identifier',null);
  insert into pras_private.beneficiary_bank_accounts(id,beneficiary_id,replaces_id,bank_name,holder_name,country,currency,bic,
    intermediary_name,intermediary_bic,account_kind,last_four,secret_id,created_by,account_number_secret_id)
  values(p_id,p_beneficiary_id,p_replaces_id,bank,holder,country_code,currency_code,bank_bic,middle_name,middle_bic,
    kind,right(number_value,4),secured,auth.uid(),secondary_id);
  perform pras_private.bank_event(p_id,'submitted');
exception when unique_violation then
  if exists(select 1 from pras_private.beneficiary_bank_accounts where id=p_id and created_by=auth.uid()
    and beneficiary_id=p_beneficiary_id) then return; end if;
  raise exception 'A replacement is already awaiting review. Refresh the bank register.' using errcode='23505';
end;
$function$;

CREATE OR REPLACE FUNCTION pras_private.insert_verified_payee_bank(p_id uuid, p_beneficiary_id uuid, p_replaces_id uuid, p_data jsonb)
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
  proof:=pras_private.payment_execution_proof(p_data->>'proof_base64',p_data->>'proof_mime');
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
    intermediary_name,intermediary_bic,account_kind,last_four,secret_id,created_by,account_number_secret_id,status)
  values(p_id,p_beneficiary_id,p_replaces_id,bank,holder,country_code,currency_code,bank_bic,middle_name,middle_bic,
    kind,right(number_value,4),secured,auth.uid(),secondary_id,'approved');
  insert into pras_private.verified_payee_proofs(bank_id,filename,mime,content)
  values(p_id,filename,p_data->>'proof_mime',proof);
  perform pras_private.bank_event(p_id,'approved_with_attachment');
end;
$function$;
