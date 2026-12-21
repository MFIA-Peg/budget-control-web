begin;
-- A registration can be complete without a bank certificate. It is never payable
-- until a verified account with official ownership evidence has been created.
create function workspace_org_private.counterparty_registration_error(p_details jsonb,p_bank jsonb)
returns text language plpgsql immutable set search_path='' as $$
declare
 kind text:=p_details->>'kind';
 nm text:=btrim(coalesce(p_details->>'name',''));
 cr text:=btrim(coalesce(p_details->>'commercial_registration',''));
 ph text:=btrim(coalesce(p_details->>'phone',''));
 em text:=btrim(coalesce(p_details->>'email',''));
 cur text:=upper(btrim(coalesce(p_details->>'currency','')));
 tax_status text:=btrim(coalesce(p_details->>'tax_status',''));
 tax_number text:=btrim(coalesce(p_details->>'tax_number',''));
 bank_country text:=upper(btrim(coalesce(p_bank->>'country','')));
 bank_kind text:=p_bank->>'kind';
begin
 if jsonb_typeof(p_details) is distinct from 'object' or kind is null or kind not in ('local_individual','local_company','international','government','approved_biller') then return 'Choose a beneficiary registration type';end if;
 if length(nm) not between 1 and 150 then return 'Enter the beneficiary or biller name';end if;
 if kind='government' then
   if length(btrim(coalesce(p_details->>'service_type',''))) not between 1 and 150 then return 'Enter the government service type';end if;
   if p_bank is not null and p_bank<>'null'::jsonb then return 'Government billers do not use a beneficiary bank account';end if;
   return null;
 elsif kind='approved_biller' then
   if btrim(coalesce(p_details->>'biller_number',''))!~'^[0-9]{1,30}$' then return 'Enter the approved biller number';end if;
   if p_bank is not null and p_bank<>'null'::jsonb then return 'Approved billers do not use a beneficiary bank account';end if;
   return null;
 end if;
 if kind='local_company' and cr='' then return 'Enter the commercial registration number';end if;
 if cr<>'' and (length(cr)>40 or cr!~'^[A-Za-z0-9][A-Za-z0-9 ./-]*$') then return 'Enter a valid commercial registration number';end if;
 if ph<>'' and (ph!~'^[+]?[0-9() .-]{5,30}$' or ph!~'[0-9]') then return 'Enter a valid phone number';end if;
 if em<>'' and (length(em)>200 or em!~'^[^@[:space:]]+@[^@[:space:]]+[.][^@[:space:]]+$') then return 'Enter a valid email address';end if;
 if cur<>'' and cur!~'^[A-Z]{3}$' then return 'Choose a valid currency';end if;
 if tax_status<>'' and tax_status not in ('registered','not_registered','not_applicable') then return 'Choose a valid tax registration status';end if;
 if tax_number<>'' and (length(tax_number)>40 or tax_number!~'^[A-Za-z0-9][A-Za-z0-9 ./-]*$') then return 'Enter a valid tax number';end if;
 if length(btrim(coalesce(p_details->>'national_address','')))>500 then return 'National address must be at most 500 characters';end if;
 if jsonb_typeof(p_bank) is distinct from 'object' then return 'Enter the bank account details';end if;
 if length(btrim(coalesce(p_bank->>'holder',''))) not between 1 and 150 then return 'Enter the account holder name';end if;
 if kind in ('local_individual','local_company') then
   if bank_country<>'SA' or bank_kind is distinct from 'iban' then return 'Enter a Saudi IBAN';end if;
   if regexp_replace(upper(coalesce(p_bank->>'number','')),'[[:space:]-]','','g')!~'^SA[0-9]{2}[A-Z0-9]{20}$' then return 'Enter a Saudi IBAN';end if;
   if regexp_replace(upper(coalesce(p_bank->>'account_number','')),'[[:space:]-]','','g')!~'^[A-Z0-9]{4,34}$' then return 'Enter the account number alongside the IBAN';end if;
   if kind='local_company' and length(btrim(coalesce(p_bank->>'bank',''))) not between 1 and 150 then return 'Enter the bank name';end if;
 else
   if coalesce(p_details->>'entity_type','') not in ('company','individual') then return 'Select Company or Individual';end if;
   if ph='' then return 'Enter the telephone number';end if;
   if em='' then return 'Enter the email address';end if;
   if cur='' then return 'Choose the currency';end if;
   if bank_country!~'^[A-Z]{2}$' then return 'Choose the bank country';end if;
   if length(btrim(coalesce(p_bank->>'bank',''))) not between 1 and 150 then return 'Enter the bank name';end if;
   if length(btrim(coalesce(p_details->>'bank_address',''))) not between 1 and 500 then return 'Enter the bank address';end if;
   if length(btrim(coalesce(p_details->>'beneficiary_address',''))) not between 1 and 500 then return 'Enter the beneficiary address';end if;
   if bank_kind='iban' then
     if regexp_replace(upper(coalesce(p_bank->>'number','')),'[[:space:]-]','','g')!~'^[A-Z]{2}[0-9]{2}[A-Z0-9]{10,30}$' then return 'Enter a valid IBAN';end if;
   elsif bank_kind='account' then
     if regexp_replace(upper(coalesce(p_bank->>'number','')),'[[:space:]-]','','g')!~'^[A-Z0-9]{4,34}$' then return 'Enter the account number';end if;
     if upper(btrim(coalesce(p_bank->>'bic','')))!~'^[A-Z]{6}[A-Z0-9]{2}([A-Z0-9]{3})?$' then return 'Enter SWIFT/BIC with the account number';end if;
   else return 'Choose IBAN or account number';end if;
 end if;
 if length(btrim(coalesce(p_bank->>'bank','')))>150 then return 'Bank name must be at most 150 characters';end if;
 return null;
end $$;
revoke all on function workspace_org_private.counterparty_registration_error(jsonb,jsonb) from public,anon,authenticated;
commit;
