alter table pras_private.beneficiaries
  drop constraint beneficiaries_status_check,
  add constraint beneficiaries_status_check check(status in
    ('draft','pending_treasury','pending_finance','returned','approved','removed'));

create table pras_private.verified_payee_proofs (
  bank_id uuid primary key references pras_private.beneficiary_bank_accounts(id),
  filename text not null,
  mime text not null,
  content bytea not null,
  created_at timestamptz not null default now()
);
alter table pras_private.verified_payee_proofs enable row level security;
revoke all on pras_private.verified_payee_proofs from public,anon,authenticated;

create function pras_private.payee_bank_officer(p_company uuid)
returns boolean language sql stable set search_path='' as $$
  select pras_private.admin_state()='ready' or exists (
    select 1 from pras_private.beneficiary_review_roles
    where company_id=p_company and user_id=auth.uid() and role_code='treasury'
  );
$$;

create function pras_private.require_payee_company(p_company uuid)
returns void language plpgsql stable set search_path='' as $$
begin
  if p_company is null or not public.budget_v2_pras_access() or not pras_private.review_mfa_ok()
    or not (pras_private.payee_bank_officer(p_company) or pras_private.requester_scope(p_company,null)) then
    raise exception 'Beneficiary access is required for this company' using errcode='42501';
  end if;
end;
$$;

create function pras_private.payee_has_payments(p_id uuid)
returns boolean language sql stable set search_path='' as $$
  select exists (
    select 1 from pras_private.payment_drafts d
    where d.beneficiary_id=p_id or d.third_party_original_id=p_id or d.bank_account_id in (
      select a.id from pras_private.beneficiary_bank_accounts a where a.beneficiary_id=p_id
    )
  );
$$;

create function pras_private.guard_payee_payment_link()
returns trigger language plpgsql security definer set search_path='' as $$
declare
  item record;
begin
  for item in
    select b.status from pras_private.beneficiaries b
    where b.id in (new.beneficiary_id,new.third_party_original_id)
      or b.id=(select a.beneficiary_id from pras_private.beneficiary_bank_accounts a where a.id=new.bank_account_id)
    order by b.id for share
  loop
    if item.status='removed' then
      raise exception 'This beneficiary has been removed' using errcode='22023';
    end if;
  end loop;
  return new;
end;
$$;
create trigger a_pras_verify_payee_payment_link
before insert or update of beneficiary_id,third_party_original_id,bank_account_id on pras_private.payment_drafts
for each row execute function pras_private.guard_payee_payment_link();

revoke all on function pras_private.payee_bank_officer(uuid),pras_private.require_payee_company(uuid),
  pras_private.payee_has_payments(uuid),pras_private.guard_payee_payment_link() from public,anon,authenticated;

create function pras_private.insert_verified_payee_bank(p_id uuid,p_beneficiary_id uuid,p_replaces_id uuid,p_data jsonb)
returns void
language plpgsql security definer
set search_path = ''
as $$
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
  proof bytea;
  filename text := btrim(p_data->>'proof_name');
begin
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
$$;

revoke all on function pras_private.insert_verified_payee_bank(uuid,uuid,uuid,jsonb) from public,anon,authenticated;

create function public.budget_v2_pras_payee_companies()
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then
    return '[]'::jsonb;
  end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id',c.id,'code',c.code,'name',c.name,
    'bank_access',pras_private.payee_bank_officer(c.id)) order by c.name)
    from pras_private.companies c
    where pras_private.payee_bank_officer(c.id) or pras_private.requester_scope(c.id,null)), '[]'::jsonb);
end;
$$;

create function public.budget_v2_pras_payee_registry(p_company uuid,p_query text,p_page integer)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
  term text:=lower(btrim(coalesce(p_query,'')));
  bank_access boolean;
begin
  perform pras_private.require_payee_company(p_company);
  bank_access:=pras_private.payee_bank_officer(p_company);
  if length(term)>150 or p_page is null or p_page not between 0 and 100000 then
    raise exception 'Invalid registry search' using errcode='22023';
  end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.number desc) from (
    select b.id,b.beneficiary_no as number,'BEN-'||b.beneficiary_no as reference,b.name,b.beneficiary_type,
      b.status,b.document_expiry,b.version,b.payment_hold,b.document_expiry<(now() at time zone 'Asia/Riyadh')::date as expired,
      bank_access as bank_access,
      (bank_access or b.created_by=auth.uid()) as editable,
      (bank_access or b.created_by=auth.uid()) and not pras_private.payee_has_payments(b.id) as deletable,
      case when bank_access or b.created_by=auth.uid() then
        jsonb_build_object('phone',b.contact_phone,'alternate',b.alternate_phone,'email',b.contact_email) end as contact,
      case when bank_access or b.created_by=auth.uid() then
        (select coalesce(jsonb_agg(jsonb_build_object('id',a.id,'bank',a.bank_name,'last_four',a.last_four,
         'currency',a.currency,'country',a.country) order by a.replaces_id nulls first,a.updated_at,a.id),'[]'::jsonb)
         from pras_private.beneficiary_bank_accounts a where a.beneficiary_id=b.id and a.status='approved') end as accounts
    from pras_private.beneficiaries b
    where b.company_id=p_company and b.status<>'removed'
      and (bank_access or b.created_by=auth.uid() or b.status='approved')
      and (term='' or strpos(lower(b.name),term)>0 or term in (b.beneficiary_no::text,'ben-'||b.beneficiary_no))
    order by b.beneficiary_no desc limit 26 offset 25*p_page
  )q),'[]'::jsonb);
end;
$$;

create function public.budget_v2_pras_save_verified_payee(p_id uuid,p_version integer,p_company uuid,
  p_name text,p_type text,p_expiry date,p_contact jsonb,p_accounts jsonb)
returns text language plpgsql security definer set search_path='' as $$
declare
  phone text:=nullif(btrim(p_contact->>'phone'),'');
  alternate text:=nullif(btrim(p_contact->>'alternate'),'');
  email text:=nullif(btrim(p_contact->>'email'),'');
  payee pras_private.beneficiaries%rowtype;
  prior_status text;
  account jsonb;
  account_count integer;
begin
  perform pras_private.require_payee_company(p_company);
  if p_id is null or p_name is null or length(btrim(p_name)) not between 1 and 150
    or p_type is null or p_type not in ('company','individual')
    or (p_expiry is not null and (not isfinite(p_expiry) or p_expiry<(now() at time zone 'Asia/Riyadh')::date))
    or jsonb_typeof(p_accounts) is distinct from 'array' or jsonb_typeof(p_contact) is distinct from 'object'
    or phone !~ '^[+]?[0-9() .-]{5,30}$' or alternate !~ '^[+]?[0-9() .-]{5,30}$'
    or phone !~ '[0-9]' or alternate !~ '[0-9]'
    or length(email)>254 or email !~ '^[^@[:space:]]+@[^@[:space:]]+[.][^@[:space:]]+$' then
    raise exception 'Check the beneficiary name, contact details, expiry and bank information' using errcode='22023';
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
$$;

create function public.budget_v2_pras_remove_verified_payee(p_id uuid,p_company uuid,p_version integer)
returns void language plpgsql security definer set search_path='' as $$
declare
  payee pras_private.beneficiaries%rowtype;
begin
  perform pras_private.require_payee_company(p_company);
  select * into payee from pras_private.beneficiaries where id=p_id and company_id=p_company for update;
  if not found or (payee.created_by<>auth.uid() and not pras_private.payee_bank_officer(p_company)) then
    raise exception 'Beneficiary is unavailable' using errcode='42501';
  end if;
  if payee.status='removed' then return; end if;
  if payee.version is distinct from p_version then
    raise exception 'This registration changed. Refresh the beneficiary list.' using errcode='22023';
  end if;
  if pras_private.payee_has_payments(p_id) then
    raise exception 'A beneficiary linked to a payment cannot be removed' using errcode='22023';
  end if;
  update pras_private.beneficiaries set status='removed',payment_hold=true,version=version+1,
    updated_at=clock_timestamp() where id=p_id;
  insert into pras_private.beneficiary_review_events(beneficiary_id,from_status,to_status,actor_id,actor_name,note)
    select p_id,payee.status,'removed',user_id,display_name,'Beneficiary removed'
    from budget_v2.members where user_id=auth.uid();
end;
$$;

create function public.budget_v2_pras_verified_payee_details(p_id uuid,p_company uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  result jsonb;
begin
  perform pras_private.require_payee_company(p_company);
  if not pras_private.payee_bank_officer(p_company) or not pras_private.recent_review_totp() then
    raise exception 'Verified bank officer access is required to view account identifiers' using errcode='42501';
  end if;
  if not exists(select 1 from pras_private.beneficiaries where id=p_id and company_id=p_company and status<>'removed') then
    raise exception 'Beneficiary is unavailable' using errcode='42501';
  end if;
  select coalesce(jsonb_agg(jsonb_build_object('id',a.id,'bank',a.bank_name,'holder',a.holder_name,
    'country',a.country,'currency',a.currency,'bic',a.bic,'kind',a.account_kind,
    'identifier',s.decrypted_secret,'account_number',n.decrypted_secret,'filename',p.filename) order by a.updated_at,a.id),'[]'::jsonb)
  into result from pras_private.beneficiary_bank_accounts a
  join vault.decrypted_secrets s on s.id=a.secret_id
  left join vault.decrypted_secrets n on n.id=a.account_number_secret_id
  left join pras_private.verified_payee_proofs p on p.bank_id=a.id
  where a.beneficiary_id=p_id and a.status='approved';
  insert into pras_private.beneficiary_bank_events(bank_id,actor_id,actor_name,event)
    select (item->>'id')::uuid,m.user_id,m.display_name,'identifier_viewed'
    from jsonb_array_elements(result) item cross join budget_v2.members m where m.user_id=auth.uid();
  return result;
end;
$$;

create function public.budget_v2_pras_verified_payee_proof(p_bank uuid,p_company uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  result jsonb;
begin
  perform pras_private.require_payee_company(p_company);
  if not pras_private.payee_bank_officer(p_company) or not pras_private.recent_review_totp() then
    raise exception 'Verify your identity again to open this account proof' using errcode='42501';
  end if;
  select jsonb_build_object('filename',p.filename,'mime',p.mime,'base64',encode(p.content,'base64'))
    into result from pras_private.verified_payee_proofs p
    join pras_private.beneficiary_bank_accounts a on a.id=p.bank_id
    join pras_private.beneficiaries b on b.id=a.beneficiary_id
    where p.bank_id=p_bank and a.status='approved' and b.company_id=p_company and b.status<>'removed';
  if result is null then raise exception 'Account proof is unavailable' using errcode='42501'; end if;
  perform pras_private.bank_event(p_bank,'proof_downloaded');
  return result;
end;
$$;

revoke all on function public.budget_v2_pras_payee_companies(),public.budget_v2_pras_payee_registry(uuid,text,integer),
  public.budget_v2_pras_save_verified_payee(uuid,integer,uuid,text,text,date,jsonb,jsonb),
  public.budget_v2_pras_remove_verified_payee(uuid,uuid,integer),public.budget_v2_pras_verified_payee_details(uuid,uuid),
  public.budget_v2_pras_verified_payee_proof(uuid,uuid) from public,anon;
grant execute on function public.budget_v2_pras_payee_companies(),public.budget_v2_pras_payee_registry(uuid,text,integer),
  public.budget_v2_pras_save_verified_payee(uuid,integer,uuid,text,text,date,jsonb,jsonb),
  public.budget_v2_pras_remove_verified_payee(uuid,uuid,integer),public.budget_v2_pras_verified_payee_details(uuid,uuid),
  public.budget_v2_pras_verified_payee_proof(uuid,uuid) to authenticated;
