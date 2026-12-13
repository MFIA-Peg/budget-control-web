CREATE OR REPLACE FUNCTION public.budget_v2_pras_save_verified_payee(p_id uuid, p_version integer, p_company uuid, p_name text, p_type text, p_expiry date, p_contact jsonb, p_accounts jsonb)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  phone text:=nullif(btrim(translate(p_contact->>'phone','٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹  ‐‑–—','01234567890123456789  ----')),'');
  alternate text:=nullif(btrim(translate(p_contact->>'alternate','٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹  ‐‑–—','01234567890123456789  ----')),'');
  email text:=nullif(btrim(p_contact->>'email'),'');
  payee pras_private.beneficiaries%rowtype;
  prior_status text;
  account jsonb;
  account_count integer;
begin
  perform pras_private.require_payee_company(p_company);
  if p_id is null then
    raise exception 'Reopen the beneficiary form and try again.' using errcode='22023';
  end if;
  if p_name is null or length(btrim(p_name)) not between 1 and 150 then
    raise exception 'Enter a beneficiary name of 1 to 150 characters.' using errcode='22023',detail='name';
  end if;
  if p_type is null or p_type not in ('company','individual') then
    raise exception 'Select Company or Individual.' using errcode='22023',detail='type';
  end if;
  if p_expiry is not null and (not isfinite(p_expiry) or p_expiry<(now() at time zone 'Asia/Riyadh')::date) then
    raise exception 'Document Expiry must be today or later. Leave it blank if the document has no expiry.' using errcode='22023',detail='expiry';
  end if;
  if jsonb_typeof(p_contact) is distinct from 'object' then
    raise exception 'Enter the contact details again.' using errcode='22023';
  end if;
  if phone !~ '^[+]?[0-9() .-]{5,30}$' or phone !~ '[0-9]' then
    raise exception 'Enter a valid Phone number, for example +966 50 123 4567.' using errcode='22023',detail='phone';
  end if;
  if alternate !~ '^[+]?[0-9() .-]{5,30}$' or alternate !~ '[0-9]' then
    raise exception 'Enter a valid Alternate Phone number or leave it blank.' using errcode='22023',detail='alternate';
  end if;
  if length(email)>254 or email !~ '^[^@[:space:]]+@[^@[:space:]]+[.][^@[:space:]]+$' then
    raise exception 'Enter an email address such as name@example.com or leave it blank.' using errcode='22023',detail='email';
  end if;
  if jsonb_typeof(p_accounts) is distinct from 'array' then
    raise exception 'Re-enter the bank account information.' using errcode='22023';
  end if;
  account_count:=jsonb_array_length(p_accounts);
  if account_count>5 then raise exception 'Submit up to five accounts at a time' using errcode='22023'; end if;

  perform pg_advisory_xact_lock(hashtextextended(p_id::text,0));
  select * into payee from pras_private.beneficiaries where id=p_id for update;
  if found then
    if payee.company_id<>p_company or payee.status='removed'
      or (payee.created_by<>auth.uid() and not pras_private.payee_bank_officer(p_company)) then
      raise exception 'Beneficiary is unavailable' using errcode='42501';
    end if;
    if p_version is null and payee.created_by=auth.uid() and payee.status='approved'
      and payee.name=btrim(p_name) and payee.beneficiary_type=p_type then
      return 'BEN-'||payee.beneficiary_no;
    end if;
    if payee.version is distinct from p_version then
      raise exception 'This registration changed. Refresh the beneficiary list.' using errcode='22023';
    end if;
    prior_status:=payee.status;
    update pras_private.beneficiaries set name=btrim(p_name),beneficiary_type=p_type,document_expiry=p_expiry,
      contact_phone=phone,alternate_phone=alternate,contact_email=email,status='approved',
      updated_at=clock_timestamp(),version=version+1
    where id=p_id returning * into payee;
  else
    if p_version is not null then raise exception 'Beneficiary is unavailable' using errcode='42501'; end if;
    prior_status:='draft';
    insert into pras_private.beneficiaries(id,company_id,name,beneficiary_type,status,document_expiry,created_by,
      contact_phone,alternate_phone,contact_email,submitted_at)
    values(p_id,p_company,btrim(p_name),p_type,'approved',p_expiry,auth.uid(),phone,alternate,email,clock_timestamp())
    returning * into payee;
  end if;
  if prior_status<>'approved' and account_count=0 then
    raise exception 'Attach proof for at least one bank account' using errcode='22023';
  end if;
  for account in select value from jsonb_array_elements(p_accounts) loop
    perform pras_private.insert_verified_payee_bank(gen_random_uuid(),p_id,(account->>'replaces_id')::uuid,account);
  end loop;
  insert into pras_private.beneficiary_review_events(beneficiary_id,from_status,to_status,actor_id,actor_name,note)
  select p_id,prior_status,'approved',user_id,display_name,
    case when prior_status='approved' then 'Beneficiary details updated' else 'Beneficiary activated with attached account proof' end
  from budget_v2.members where user_id=auth.uid();
  return 'BEN-'||payee.beneficiary_no;
end;
$function$;
