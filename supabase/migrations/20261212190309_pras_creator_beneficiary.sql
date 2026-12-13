alter table pras_private.beneficiaries
  add column contact_phone text,
  add column alternate_phone text,
  add column contact_email text;
alter table pras_private.beneficiary_bank_accounts add column account_number_secret_id uuid unique;

create function pras_private.insert_registration_bank(p_id uuid,p_beneficiary_id uuid,p_replaces_id uuid,p_data jsonb,p_initial boolean)
returns void
language plpgsql security definer
set search_path = ''
as $$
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
begin
  if not p_initial then perform pras_private.require_admin(); end if;
  select * into payee from pras_private.beneficiaries where id=p_beneficiary_id for share;
  if not found or (case when p_initial then
      payee.status<>'draft' or payee.created_by is distinct from auth.uid() or p_replaces_id is not null
    else payee.status<>'approved' end) or payee.document_expiry < (now() at time zone 'Asia/Riyadh')::date then
    raise exception 'An approved beneficiary with current documents is required' using errcode='22023';
  end if;

  if p_id is null or jsonb_typeof(p_data) is distinct from 'object' or length(bank) not between 1 and 150 or length(holder) not between 1 and 150
    or country_code !~ '^[A-Z]{2}$' or currency_code !~ '^[A-Z]{3}$' or kind not in ('iban','account')
    or (bank_bic is not null and (bank_bic !~ '^[A-Z]{6}[A-Z0-9]{2}([A-Z0-9]{3})?$' or substr(bank_bic,5,2)<>country_code))
    or (country_code <> 'SA' and bank_bic is null)
    or (middle_name is null) <> (middle_bic is null)
    or length(middle_name)>150 or (middle_bic is not null and middle_bic !~ '^[A-Z]{6}[A-Z0-9]{2}([A-Z0-9]{3})?$')
    or (country_code='SA' and kind<>'iban')
    or (kind='iban' and not pras_private.bank_iban_ok(number_value,country_code))
    or (secondary_number is not null and (kind<>'iban' or secondary_number !~ '^[A-Z0-9]{4,34}$'))
    or (kind='account' and number_value !~ '^[A-Z0-9]{4,34}$') then
    raise exception 'Check the bank, country, currency, account identifier and optional intermediary details' using errcode='22023';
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
$$;

revoke all on function pras_private.insert_registration_bank(uuid,uuid,uuid,jsonb,boolean) from public,anon,authenticated;

create or replace function public.budget_v2_pras_bank_submit(p_id uuid,p_beneficiary_id uuid,p_replaces_id uuid,p_data jsonb)
returns void language sql security definer set search_path='' as $$
  select pras_private.insert_registration_bank(p_id,p_beneficiary_id,p_replaces_id,p_data,false);
$$;

create function public.budget_v2_pras_register_payee(p_id uuid,p_company_id uuid,p_name text,p_type text,
  p_document_expiry date,p_contact jsonb,p_accounts jsonb,p_queue boolean,p_version integer)
returns text language plpgsql security definer set search_path='' as $$
declare
  phone text:=nullif(btrim(p_contact->>'phone'),'');
  alternate text:=nullif(btrim(p_contact->>'alternate'),'');
  email text:=nullif(btrim(p_contact->>'email'),'');
  account jsonb;
  identifier text;
  identifiers text[]:='{}';
  saved_version integer;
  payee pras_private.beneficiaries%rowtype;
begin
  perform pras_private.require_requester();
  if not pras_private.requester_scope(p_company_id,null) then
    raise exception 'Requester access is required for this company' using errcode='42501';
  end if;
  if p_queue is null or jsonb_typeof(p_accounts) is distinct from 'array'
    or jsonb_typeof(p_contact) is distinct from 'object'
    or phone !~ '^[+]?[0-9() .-]{5,30}$' or alternate !~ '^[+]?[0-9() .-]{5,30}$'
    or phone !~ '[0-9]' or alternate !~ '[0-9]'
    or length(email)>254 or email !~ '^[^@[:space:]]+@[^@[:space:]]+[.][^@[:space:]]+$' then
    raise exception 'Check the contact numbers and email address' using errcode='22023';
  end if;
  perform pg_advisory_xact_lock(hashtextextended(p_id::text,0));
  select * into payee from pras_private.beneficiaries where id=p_id;
  if found and p_version is null then
    if payee.created_by=auth.uid() and payee.company_id=p_company_id and payee.name=btrim(p_name)
      and payee.beneficiary_type=p_type then return 'BEN-'||payee.beneficiary_no; end if;
    raise exception 'Registration unavailable. Refresh the beneficiary list.' using errcode='22023';
  end if;
  saved_version:=public.budget_v2_pras_save_beneficiary(p_id,p_version,p_company_id,p_name,p_type,p_document_expiry);
  update pras_private.beneficiaries set contact_phone=phone,alternate_phone=alternate,contact_email=email
    where id=p_id returning * into payee;
  if p_version is not null and jsonb_array_length(p_accounts)>0 then
    raise exception 'Use the bank register for subsequent account changes' using errcode='22023';
  end if;
  for account in select value from jsonb_array_elements(p_accounts) loop
    identifier:=regexp_replace(upper(account->>'number'),'[[:space:]-]','','g');
    if identifier=any(identifiers) then
      raise exception 'This bank account appears more than once' using errcode='22023';
    end if;
    identifiers:=array_append(identifiers,identifier);
    perform pras_private.insert_registration_bank(gen_random_uuid(),p_id,null,account,true);
  end loop;
  if p_queue then perform public.budget_v2_pras_queue_beneficiary(p_id,saved_version); end if;
  return 'BEN-'||payee.beneficiary_no;
end;
$$;
revoke all on function public.budget_v2_pras_register_payee(uuid,uuid,text,text,date,jsonb,jsonb,boolean,integer) from public,anon;
grant execute on function public.budget_v2_pras_register_payee(uuid,uuid,text,text,date,jsonb,jsonb,boolean,integer) to authenticated;

create or replace function public.budget_v2_pras_bank_reveal(p_id uuid,p_version integer)
returns text
language plpgsql security definer
set search_path = ''
as $$
declare
  secret_ref uuid;
  secondary_id uuid;
  account_number text;
  clear_number text;
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() or not pras_private.recent_review_totp() then
    raise exception 'Verify your authenticator again before viewing the account identifier' using errcode='42501';
  end if;
  select a.secret_id,a.account_number_secret_id into secret_ref,secondary_id
  from pras_private.beneficiary_bank_accounts a
  join pras_private.beneficiaries b on b.id=a.beneficiary_id
  join pras_private.beneficiary_review_roles r on r.company_id=b.company_id and r.user_id=auth.uid() and r.role_code='treasury'
  where a.id=p_id and a.version=p_version and a.status='pending_treasury' and a.created_by<>auth.uid()
    and b.status='approved' and (b.document_expiry is null or b.document_expiry >= (now() at time zone 'Asia/Riyadh')::date)
  for update of a for share of b,r;
  if not found then raise exception 'An independent Treasury reviewer is required for this account' using errcode='42501'; end if;
  select decrypted_secret into strict clear_number from vault.decrypted_secrets where id=secret_ref;
  update pras_private.beneficiary_bank_accounts set revealed_by=auth.uid() where id=p_id;
  perform pras_private.bank_event(p_id,'identifier_viewed');
  if secondary_id is not null then
    select decrypted_secret into strict account_number from vault.decrypted_secrets where id=secondary_id;
    return 'IBAN '||clear_number||' · Account '||account_number;
  end if;
  return clear_number;
end;
$$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_beneficiaries(p_company_id uuid, p_query text, p_page integer, p_for_draft boolean)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  term text := lower(btrim(coalesce(p_query, '')));
begin
  perform pras_private.require_requester();
  if p_company_id is null or not pras_private.requester_scope(p_company_id,null) then raise exception 'Requester access is required for this company' using errcode='42501'; end if;
  if p_page is null or p_page not between 0 and 100000 or length(term) > 150 or p_for_draft is null then
    raise exception 'Invalid registry search' using errcode = '22023';
  end if;

  return coalesce((
    select jsonb_agg(to_jsonb(q) order by q.number desc) from (
      select b.id, b.beneficiary_no as number, 'BEN-' || b.beneficiary_no as reference,
        b.name, b.beneficiary_type, b.status, b.payment_hold, b.document_expiry, b.version,
        case when not p_for_draft and (b.created_by=auth.uid() or pras_private.admin_state()='ready')
          then jsonb_build_object('phone',b.contact_phone,'alternate',b.alternate_phone,'email',b.contact_email) end as contact,
        b.created_by = auth.uid() and b.status in ('draft', 'returned') as editable,
        case when b.created_by=auth.uid() or pras_private.admin_state()='ready' then b.review_note end as review_note,
        b.document_expiry < (now() at time zone 'Asia/Riyadh')::date as expired
      from pras_private.beneficiaries b
      where b.company_id = p_company_id
        and (pras_private.admin_state()='ready' or b.created_by=auth.uid() or b.status in ('pending_treasury','pending_finance','approved'))
        and (not p_for_draft or (not b.payment_hold and b.status in ('pending_treasury', 'pending_finance', 'approved')
          and (b.document_expiry is null or b.document_expiry >= (now() at time zone 'Asia/Riyadh')::date)))
        and (term = '' or strpos(lower(b.name), term) > 0 or term in (b.beneficiary_no::text, 'ben-' || b.beneficiary_no))
      order by b.beneficiary_no desc
      limit 26 offset 25 * p_page
    ) q
  ), '[]'::jsonb);
end;
$function$;

create or replace function public.budget_v2_pras_bank_records(p_company_id uuid,p_beneficiary_id uuid,p_page integer)
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
declare
  stage text;
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then
    raise exception 'A verified PRAS session is required' using errcode='42501';
  end if;
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  if p_beneficiary_id is not null then perform pras_private.require_admin();
  else
    select pras_private.bank_stage(role_code) into stage from pras_private.beneficiary_review_roles where company_id=p_company_id and user_id=auth.uid();
    if stage is null then raise exception 'Bank reviewer access is required for this company' using errcode='42501'; end if;
  end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.updated_at desc,q.id) from (
    select a.id,a.version,a.replaces_id,a.bank_name,a.holder_name,a.country,a.currency,a.bic,a.intermediary_name,a.intermediary_bic,
      b.contact_phone,b.alternate_phone,b.contact_email,a.account_kind,a.last_four,a.status,a.updated_at,b.name as beneficiary_name,'BEN-'||b.beneficiary_no as reference,
      coalesce(b.document_expiry < (now() at time zone 'Asia/Riyadh')::date,false) or b.status<>'approved' as blocked,
      stage is not null and a.created_by<>auth.uid() and a.treasury_by is distinct from auth.uid()
        and a.finance_by is distinct from auth.uid() as actionable,
      coalesce(a.revealed_by=auth.uid(),false) as revealed,
      (select e.note from pras_private.beneficiary_bank_events e where e.bank_id=a.id and e.note is not null order by e.id desc limit 1) as review_note
    from pras_private.beneficiary_bank_accounts a join pras_private.beneficiaries b on b.id=a.beneficiary_id
    where b.company_id=p_company_id and ((p_beneficiary_id is not null and b.id=p_beneficiary_id) or (p_beneficiary_id is null and a.status=stage))
    order by a.updated_at desc,a.id limit 26 offset 25*p_page
  )q),'[]'::jsonb);
end;
$$;
