alter table pras_private.beneficiary_review_roles
  drop constraint beneficiary_review_roles_role_code_check,
  add check (role_code in ('treasury','finance','executive'));
alter table pras_private.beneficiary_role_requests
  drop constraint beneficiary_role_requests_requested_role_check,
  add check (requested_role in ('treasury','finance','executive','remove'));

create or replace function public.budget_v2_pras_beneficiary_review_queue(p_company_id uuid, p_page integer)
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
declare
  actor_role text;
  queue_status text;
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then
    raise exception 'A verified PRAS session is required' using errcode = '42501';
  end if;
  select role_code into actor_role from pras_private.beneficiary_review_roles where company_id=p_company_id and user_id=auth.uid();
  if actor_role is null or actor_role not in ('treasury','finance') then raise exception 'Reviewer access is required for this company' using errcode = '42501'; end if;
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  queue_status := case actor_role when 'treasury' then 'pending_treasury' else 'pending_finance' end;
  return coalesce((
    select jsonb_agg(to_jsonb(q) order by q.submitted_at, q.id) from (
      select b.id, b.version, b.name, b.beneficiary_type, 'BEN-' || b.beneficiary_no as reference, b.document_expiry,
        b.submitted_at, actor_role as role, b.created_by<>auth.uid() and b.treasury_verified_by is distinct from auth.uid() as actionable,
        coalesce(b.document_expiry < (now() at time zone 'Asia/Riyadh')::date, false) as expired,
        b.review_note
      from pras_private.beneficiaries b where b.company_id=p_company_id and b.status=queue_status
      order by b.submitted_at, b.id limit 26 offset 25*p_page
    ) q
  ),'[]'::jsonb);
end;
$$;

create or replace function public.budget_v2_pras_decide_beneficiary(p_id uuid, p_version integer, p_decision text, p_note text)
returns void
language plpgsql security definer
set search_path = ''
as $$
declare
  item pras_private.beneficiaries%rowtype;
  actor uuid := auth.uid();
  actor_label text;
  actor_role text;
  next_status text;
  note text := btrim(coalesce(p_note,''));
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then
    raise exception 'A verified PRAS session is required' using errcode = '42501';
  end if;
  select b.* into item from pras_private.beneficiaries b where b.id = p_id and exists (
    select 1 from pras_private.beneficiary_review_roles r where r.company_id=b.company_id and r.user_id=actor
  ) for update;
  select r.role_code, m.display_name into actor_role, actor_label
  from pras_private.beneficiary_review_roles r join budget_v2.members m on m.user_id = r.user_id
  where r.company_id = item.company_id and r.user_id = actor
  for share of r, m;

  if actor_role is null or actor_role not in ('treasury','finance') or item.created_by = actor or item.treasury_verified_by = actor then
    raise exception 'An independent reviewer assigned to this company is required' using errcode='42501';
  end if;
  if p_version is distinct from item.version
    or (actor_role = 'treasury' and item.status <> 'pending_treasury')
    or (actor_role = 'finance' and (item.status <> 'pending_finance' or item.treasury_verified_by is null)) then
    raise exception 'This registration changed. Refresh the queue.' using errcode='P0001';
  end if;
  if p_decision is null or p_decision not in ('advance','return') or length(note) > 1000
    or ((actor_role = 'treasury' or p_decision = 'return') and note = '') then
    raise exception 'Add a verification note or a reason for returning the registration' using errcode='22023';
  end if;
  if p_decision = 'advance' and item.document_expiry < (now() at time zone 'Asia/Riyadh')::date then
    raise exception 'Return the registration to update its expired document' using errcode='22023';
  end if;
  if p_decision = 'advance' and actor_role='finance' and not pras_private.recent_review_totp() then
    raise exception 'Verify your authenticator again before approving' using errcode='42501';
  end if;

  next_status := case when p_decision='return' then 'returned'
    when actor_role='treasury' then 'pending_finance' else 'approved' end;
  update pras_private.beneficiaries
  set status=next_status, review_note=nullif(note,''), updated_at=clock_timestamp(), version=version+1,
    treasury_verified_by=case when next_status='pending_finance' then actor else treasury_verified_by end
  where id=p_id;
  insert into pras_private.beneficiary_review_events (beneficiary_id,from_status,to_status,actor_id,actor_name,note)
  values (p_id,item.status,next_status,actor,actor_label,note);
end;
$$;

create or replace function public.budget_v2_pras_request_beneficiary_role(p_company_id uuid, p_email text, p_role text)
returns void
language plpgsql security definer
set search_path = ''
as $$
declare
  target uuid;
  target_name text;
  requester text;
begin
  perform pras_private.require_admin();
  if p_role is null or p_role not in ('treasury','finance','executive','remove') then raise exception 'Select a valid role' using errcode='22023'; end if;
  select m.user_id,m.display_name into target,target_name
  from budget_v2.members m join auth.users u on u.id=m.user_id
  where lower(u.email)=lower(btrim(p_email)) and m.removed_at is null
    and (p_role='remove' or (m.active and (m.system_admin or exists(
      select 1 from budget_v2.pras_portal_access p where p.user_id=m.user_id
    ))));
  if target is null then raise exception 'Use the email of an eligible PRAS account' using errcode='22023'; end if;
  if p_role='remove' and not exists (
    select 1 from pras_private.beneficiary_review_roles where user_id=target and company_id=p_company_id
  ) then raise exception 'This user has no review role for the company' using errcode='22023'; end if;
  select display_name into requester from budget_v2.members where user_id=auth.uid();
  insert into pras_private.beneficiary_role_requests (company_id,target_id,target_name,requested_role,requested_by,requested_by_name)
  values (p_company_id,target,target_name,p_role,auth.uid(),requester);
exception when unique_violation then
  raise exception 'There is already a pending role change for this user and company' using errcode='23505';
when foreign_key_violation then
  raise exception 'Choose an available company' using errcode='22023';
end;
$$;


create or replace function public.budget_v2_pras_beneficiary_review_history(p_id uuid)
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() or not exists (
    select 1 from pras_private.beneficiaries b
    where b.id=p_id and (pras_private.admin_state()='ready' or (
      b.status<>'draft' and exists (
        select 1 from pras_private.beneficiary_review_roles r where r.company_id=b.company_id and r.user_id=auth.uid() and r.role_code in ('treasury','finance')
      )
    ))
  ) then
    raise exception 'Access to this beneficiary is required' using errcode='42501';
  end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.id desc) from (
    select id, from_status, to_status, actor_name, note, decided_at
    from pras_private.beneficiary_review_events where beneficiary_id=p_id order by id desc limit 100
  ) q),'[]'::jsonb);
end;
$$;

create table pras_private.beneficiary_bank_accounts (
  id uuid primary key,
  beneficiary_id uuid not null references pras_private.beneficiaries(id),
  replaces_id uuid references pras_private.beneficiary_bank_accounts(id),
  bank_name text not null,
  holder_name text not null,
  country text not null check(country ~ '^[A-Z]{2}$'),
  currency text not null check(currency ~ '^[A-Z]{3}$'),
  bic text,
  intermediary_name text,
  intermediary_bic text,
  account_kind text not null check(account_kind in ('iban','account')),
  last_four text not null check(last_four ~ '^[A-Z0-9]{4}$'),
  secret_id uuid not null unique,
  status text not null default 'pending_treasury'
    check(status in ('pending_treasury','pending_finance','pending_executive','approved','returned','superseded')),
  version integer not null default 1,
  created_by uuid not null references budget_v2.members(user_id),
  revealed_by uuid,
  treasury_by uuid,
  finance_by uuid,
  updated_at timestamptz not null default now()
);
create index pras_bank_beneficiary_idx on pras_private.beneficiary_bank_accounts(beneficiary_id,updated_at desc);
create index pras_bank_creator_idx on pras_private.beneficiary_bank_accounts(created_by);
create unique index pras_bank_replacement_pending_idx on pras_private.beneficiary_bank_accounts(replaces_id)
  where status in ('pending_treasury','pending_finance','pending_executive');

create table pras_private.beneficiary_bank_events (
  id bigint generated always as identity primary key,
  bank_id uuid not null references pras_private.beneficiary_bank_accounts(id),
  actor_id uuid not null,
  actor_name text not null,
  event text not null,
  note text,
  occurred_at timestamptz not null default clock_timestamp()
);
create index pras_bank_events_bank_idx on pras_private.beneficiary_bank_events(bank_id,id desc);
alter table pras_private.beneficiary_bank_accounts enable row level security;
alter table pras_private.beneficiary_bank_events enable row level security;
revoke all on table pras_private.beneficiary_bank_accounts, pras_private.beneficiary_bank_events from public, anon, authenticated;

create function pras_private.bank_iban_ok(p_value text,p_country text)
returns boolean
language plpgsql immutable
set search_path = ''
as $$
declare
  rearranged text;
  ch text;
  remainder integer:=0;
begin
  if p_value !~ '^[A-Z]{2}[0-9]{2}[A-Z0-9]{11,30}$' or left(p_value,2)<>p_country
    or (p_country='SA' and length(p_value)<>24) then return false; end if;
  rearranged:=substr(p_value,5)||left(p_value,4);
  for position in 1..length(rearranged) loop
    ch:=substr(rearranged,position,1);
    if ch between '0' and '9' then remainder:=(remainder*10+ascii(ch)-48)%97;
    else remainder:=(remainder*100+ascii(ch)-55)%97; end if;
  end loop;
  return remainder=1;
end;
$$;

create function pras_private.bank_event(p_bank uuid,p_event text,p_note text default null)
returns void
language sql
set search_path = ''
as $$
  insert into pras_private.beneficiary_bank_events(bank_id,actor_id,actor_name,event,note)
  select p_bank,user_id,display_name,p_event,p_note from budget_v2.members where user_id=auth.uid();
$$;

create function pras_private.bank_stage(p_role text)
returns text
language sql immutable
set search_path = ''
as $$
  select case p_role when 'treasury' then 'pending_treasury' when 'finance' then 'pending_finance' when 'executive' then 'pending_executive' end;
$$;

revoke all on function pras_private.bank_iban_ok(text,text), pras_private.bank_event(uuid,text,text), pras_private.bank_stage(text) from public, anon, authenticated;

create function public.budget_v2_pras_bank_submit(p_id uuid,p_beneficiary_id uuid,p_replaces_id uuid,p_data jsonb)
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
  secured uuid;
begin
  perform pras_private.require_admin();
  select * into payee from pras_private.beneficiaries where id=p_beneficiary_id for share;
  if not found or payee.status<>'approved' or payee.document_expiry < (now() at time zone 'Asia/Riyadh')::date then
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
    or (kind='account' and number_value !~ '^[A-Z0-9]{4,34}$') then
    raise exception 'Check the bank, country, currency, account identifier and optional intermediary details' using errcode='22023';
  end if;

  if exists(select 1 from pras_private.beneficiary_bank_accounts where id=p_id and created_by=auth.uid()
    and beneficiary_id=p_beneficiary_id) then return; end if;
  if p_replaces_id is not null then
    perform 1 from pras_private.beneficiary_bank_accounts where id=p_replaces_id and beneficiary_id=p_beneficiary_id and status='approved' for update;
    if not found then raise exception 'Select an approved account for this beneficiary' using errcode='22023'; end if;
  end if;

  secured:=vault.create_secret(number_value,null,'PRAS beneficiary bank identifier',null);
  insert into pras_private.beneficiary_bank_accounts(id,beneficiary_id,replaces_id,bank_name,holder_name,country,currency,bic,
    intermediary_name,intermediary_bic,account_kind,last_four,secret_id,created_by)
  values(p_id,p_beneficiary_id,p_replaces_id,bank,holder,country_code,currency_code,bank_bic,middle_name,middle_bic,
    kind,right(number_value,4),secured,auth.uid());
  perform pras_private.bank_event(p_id,'submitted');
exception when unique_violation then
  if exists(select 1 from pras_private.beneficiary_bank_accounts where id=p_id and created_by=auth.uid()
    and beneficiary_id=p_beneficiary_id) then return; end if;
  raise exception 'A replacement is already awaiting review. Refresh the bank register.' using errcode='23505';
end;
$$;

create function public.budget_v2_pras_bank_records(p_company_id uuid,p_beneficiary_id uuid,p_page integer)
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
      a.account_kind,a.last_four,a.status,a.updated_at,b.name as beneficiary_name,'BEN-'||b.beneficiary_no as reference,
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

create function public.budget_v2_pras_bank_reveal(p_id uuid,p_version integer)
returns text
language plpgsql security definer
set search_path = ''
as $$
declare
  secret_ref uuid;
  clear_number text;
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() or not pras_private.recent_review_totp() then
    raise exception 'Verify your authenticator again before viewing the account identifier' using errcode='42501';
  end if;
  select a.secret_id into secret_ref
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
  return clear_number;
end;
$$;

create function public.budget_v2_pras_bank_decide(p_id uuid,p_version integer,p_decision text,p_note text)
returns void
language plpgsql security definer
set search_path = ''
as $$
declare
  item pras_private.beneficiary_bank_accounts%rowtype;
  payee pras_private.beneficiaries%rowtype;
  actor uuid:=auth.uid();
  assigned text;
  target_status text;
  note text:=btrim(coalesce(p_note,''));
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then
    raise exception 'A verified PRAS session is required' using errcode='42501';
  end if;
  select a.* into item from pras_private.beneficiary_bank_accounts a
    join pras_private.beneficiaries b on b.id=a.beneficiary_id
    where a.id=p_id and exists(select 1 from pras_private.beneficiary_review_roles r where r.company_id=b.company_id and r.user_id=actor)
    for update of a;
  if not found then raise exception 'Bank reviewer access is required for this company' using errcode='42501'; end if;
  select * into payee from pras_private.beneficiaries where id=item.beneficiary_id for share;
  select role_code into assigned from pras_private.beneficiary_review_roles where company_id=payee.company_id and user_id=actor for share;
  if assigned is null or item.created_by=actor or item.treasury_by=actor or item.finance_by=actor then
    raise exception 'An independent reviewer is required' using errcode='42501';
  end if;
  if p_version is distinct from item.version or item.status is distinct from pras_private.bank_stage(assigned) then
    raise exception 'This account changed. Refresh the queue.' using errcode='P0001';
  end if;
  if p_decision is null or p_decision not in ('advance','return') or length(note)>1000
    or ((assigned='treasury' or p_decision='return') and note='') then
    raise exception 'Provide a verification note or a return reason' using errcode='22023';
  end if;
  if p_decision='advance' then
    if payee.status<>'approved' or payee.document_expiry < (now() at time zone 'Asia/Riyadh')::date then
      raise exception 'The beneficiary must be approved with current documents' using errcode='22023';
    end if;
    if not pras_private.recent_review_totp() or (assigned='treasury' and item.revealed_by is distinct from actor) then
      raise exception 'Verify your identity and complete the required account check before advancing' using errcode='42501';
    end if;
  end if;
  target_status:=case when p_decision='return' then 'returned' when assigned='treasury' then 'pending_finance'
    when assigned='finance' then 'pending_executive' else 'approved' end;
  if target_status='approved' and item.replaces_id is not null then
    update pras_private.beneficiary_bank_accounts set status='superseded',version=version+1,updated_at=clock_timestamp()
    where id=item.replaces_id and beneficiary_id=item.beneficiary_id and status='approved';
    if not found then raise exception 'The previous account changed. Refresh the register.' using errcode='P0001'; end if;
    perform pras_private.bank_event(item.replaces_id,'superseded');
  end if;
  update pras_private.beneficiary_bank_accounts set status=target_status,version=version+1,updated_at=clock_timestamp(),
    treasury_by=case when target_status='pending_finance' then actor else treasury_by end,
    finance_by=case when target_status='pending_executive' then actor else finance_by end
  where id=p_id;
  perform pras_private.bank_event(p_id,target_status,nullif(note,''));
end;
$$;

revoke all on function public.budget_v2_pras_bank_submit(uuid,uuid,uuid,jsonb),public.budget_v2_pras_bank_records(uuid,uuid,integer),
  public.budget_v2_pras_bank_reveal(uuid,integer),public.budget_v2_pras_bank_decide(uuid,integer,text,text) from public, anon;
grant execute on function public.budget_v2_pras_bank_submit(uuid,uuid,uuid,jsonb),public.budget_v2_pras_bank_records(uuid,uuid,integer),
  public.budget_v2_pras_bank_reveal(uuid,integer),public.budget_v2_pras_bank_decide(uuid,integer,text,text) to authenticated;
