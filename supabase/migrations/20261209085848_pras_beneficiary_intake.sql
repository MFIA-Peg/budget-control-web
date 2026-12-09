create table pras_private.beneficiaries (
  id uuid primary key,
  beneficiary_no bigint generated always as identity unique,
  company_id uuid not null references pras_private.companies(id),
  name text not null check (length(btrim(name)) between 1 and 150),
  beneficiary_type text not null check (beneficiary_type in ('company','individual')),
  status text not null default 'draft' check (status in ('draft','pending_treasury')),
  document_expiry date check (document_expiry is null or isfinite(document_expiry)),
  created_by uuid not null references budget_v2.members(user_id),
  submitted_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  version integer not null default 1
);
create index pras_beneficiaries_company_no_idx on pras_private.beneficiaries (company_id, beneficiary_no desc);
create index pras_beneficiaries_creator_idx on pras_private.beneficiaries (created_by);
alter table pras_private.beneficiaries enable row level security;
revoke all on table pras_private.beneficiaries from public, anon, authenticated;

alter table pras_private.payment_drafts add column beneficiary_id uuid references pras_private.beneficiaries(id);
create index pras_drafts_beneficiary_idx on pras_private.payment_drafts (beneficiary_id);

create function pras_private.check_payment_beneficiary()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.beneficiary_id is not null and not exists (
    select 1 from pras_private.beneficiaries b
    join pras_private.cost_centers cc on cc.company_id = b.company_id
    where b.id = new.beneficiary_id and cc.id = new.cost_center_id
      and b.status = 'pending_treasury'
      and (b.document_expiry is null or b.document_expiry >= (now() at time zone 'Asia/Riyadh')::date)
  ) then
    raise exception 'Choose a beneficiary from the selected company with current documents and a registration sent for review, or leave the draft unlinked' using errcode = '22023';
  end if;
  return new;
end;
$$;
revoke all on function pras_private.check_payment_beneficiary() from public, anon, authenticated;

create trigger pras_draft_beneficiary_scope
before insert or update of beneficiary_id, cost_center_id on pras_private.payment_drafts
for each row execute function pras_private.check_payment_beneficiary();

create function public.budget_v2_pras_beneficiaries(p_company_id uuid, p_query text, p_page integer, p_for_draft boolean)
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
declare
  term text := lower(btrim(coalesce(p_query, '')));
begin
  perform pras_private.require_admin();
  if p_page is null or p_page not between 0 and 100000 or length(term) > 150 or p_for_draft is null then
    raise exception 'Invalid registry search' using errcode = '22023';
  end if;

  return coalesce((
    select jsonb_agg(to_jsonb(q) order by q.number desc) from (
      select b.id, b.beneficiary_no as number, 'BEN-' || b.beneficiary_no as reference,
        b.name, b.beneficiary_type, b.status, b.document_expiry, b.version,
        b.created_by = auth.uid() and b.status = 'draft' as editable,
        b.document_expiry < (now() at time zone 'Asia/Riyadh')::date as expired
      from pras_private.beneficiaries b
      where b.company_id = p_company_id
        and (not p_for_draft or (b.status = 'pending_treasury'
          and (b.document_expiry is null or b.document_expiry >= (now() at time zone 'Asia/Riyadh')::date)))
        and (term = '' or strpos(lower(b.name), term) > 0 or term in (b.beneficiary_no::text, 'ben-' || b.beneficiary_no))
      order by b.beneficiary_no desc
      limit 26 offset 25 * p_page
    ) q
  ), '[]'::jsonb);
end;
$$;

create function public.budget_v2_pras_save_beneficiary(
  p_id uuid, p_version integer, p_company_id uuid, p_name text, p_type text, p_document_expiry date
)
returns integer
language plpgsql security definer
set search_path = ''
as $$
declare
  result integer;
  actor uuid := auth.uid();
  clean_name text := btrim(p_name);
begin
  perform pras_private.require_admin();

  if p_id is null or p_company_id is null or clean_name is null or length(clean_name) not between 1 and 150
    or p_type is null or p_type not in ('company','individual')
    or (p_document_expiry is not null and not isfinite(p_document_expiry)) then
    raise exception 'Provide a company, beneficiary name, valid type and optional document expiry date' using errcode = '22023';
  end if;

  if p_version is null then
    insert into pras_private.beneficiaries (id, company_id, name, beneficiary_type, document_expiry, created_by)
    values (p_id, p_company_id, clean_name, p_type, p_document_expiry, actor)
    on conflict (id) do nothing returning version into result;
    if result is null then
      select version into result from pras_private.beneficiaries
      where id = p_id and created_by = actor and status = 'draft' and version = 1
        and (company_id, name, beneficiary_type) = (p_company_id, clean_name, p_type)
        and document_expiry is not distinct from p_document_expiry;
    end if;
  else
    update pras_private.beneficiaries set name = clean_name, beneficiary_type = p_type,
      document_expiry = p_document_expiry, updated_at = clock_timestamp(), version = version + 1
    where id = p_id and company_id = p_company_id and created_by = actor and status = 'draft' and version = p_version
    returning version into result;
  end if;

  if result is null then
    raise exception 'This registration changed or is unavailable. Refresh the registry.' using errcode = 'P0001';
  end if;
  return result;
exception when foreign_key_violation then
  raise exception 'Choose an available company' using errcode = '22023';
end;
$$;

create function public.budget_v2_pras_queue_beneficiary(p_id uuid, p_version integer)
returns void
language plpgsql security definer
set search_path = ''
as $$
begin
  perform pras_private.require_admin();
  update pras_private.beneficiaries
  set status = 'pending_treasury', submitted_at = clock_timestamp(),
    updated_at = clock_timestamp(), version = version + 1
  where id = p_id and created_by = auth.uid() and status = 'draft' and version = p_version
    and (document_expiry is null or document_expiry >= (now() at time zone 'Asia/Riyadh')::date);
  if not found and not exists (
    select 1 from pras_private.beneficiaries
    where id = p_id and created_by = auth.uid() and status = 'pending_treasury' and version = p_version + 1
  ) then
    raise exception 'Refresh this registration and check its document expiry date before sending it for Treasury review' using errcode = 'P0001';
  end if;
end;
$$;

create or replace function public.budget_v2_pras_draft_workspace(p_page integer default 0)
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
declare
  access_state text := pras_private.admin_state();
  records jsonb;
begin
  if access_state <> 'ready' then
    return jsonb_build_object('state', access_state);
  end if;
  if p_page is null or p_page < 0 or p_page > 100000 then
    raise exception 'Invalid page' using errcode = '22023';
  end if;

  select coalesce(jsonb_agg(to_jsonb(q) order by q.updated_at desc, q.id desc), '[]'::jsonb)
  into records from (
    select r.id, r.cost_center_id, r.purpose, r.amount::text as amount, r.currency, r.due_date,
      r.updated_at, r.version, r.created_by = auth.uid() as editable,
      c.id as company_id, c.code as company_code, cc.code as cost_center_code,
      r.beneficiary_id, b.name as beneficiary_name, b.beneficiary_no::text as beneficiary_no
    from pras_private.payment_drafts r
    join pras_private.cost_centers cc on cc.id = r.cost_center_id
    join pras_private.companies c on c.id = cc.company_id
    left join pras_private.beneficiaries b on b.id = r.beneficiary_id
    order by r.updated_at desc, r.id desc
    limit 26 offset p_page * 25
  ) q;

  return jsonb_build_object(
    'state', access_state,
    'drafts', records,
    'companies', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'code', code, 'name', name) order by name), '[]'::jsonb) from pras_private.companies),
    'departments', (select coalesce(jsonb_agg(jsonb_build_object('id', id::text, 'name', name) order by name), '[]'::jsonb) from budget_v2.departments),
    'cost_centers', (select coalesce(jsonb_agg(jsonb_build_object(
      'id', cc.id, 'company_id', cc.company_id, 'code', cc.code, 'name', cc.name, 'department', coalesce(d.name, cc.department_name), 'available', d.id is not null
    ) order by cc.code), '[]'::jsonb) from pras_private.cost_centers cc left join budget_v2.departments d on d.id = cc.department_id)
  );
end;
$$;

create function pras_private.save_payment_draft(
  p_id uuid, p_version integer, p_cost_center_id uuid, p_purpose text,
  p_currency text, p_amount numeric, p_due_date date,
  p_beneficiary_id uuid, p_set_beneficiary boolean
)
returns integer
language plpgsql
set search_path = ''
as $$
declare
  saved_version integer;
  actor uuid := auth.uid();
  clean_purpose text := btrim(p_purpose);
  clean_currency text := upper(btrim(p_currency));
begin
  perform pras_private.require_admin();

  if p_id is null or p_cost_center_id is null or nullif(clean_purpose, '') is null
    or length(clean_purpose) > 1000 or clean_currency is null or clean_currency !~ '^[A-Z]{3}$'
    or p_amount is null or not (p_amount > 0 and p_amount < 1000000000000)
    or p_amount <> round(p_amount, 2) or p_due_date is null or not isfinite(p_due_date) then
    raise exception 'Provide a cost center, purpose, three-letter currency, positive amount with up to two decimals, and due date' using errcode = '22023';
  end if;

  if not exists (
    select 1 from pras_private.cost_centers cc join budget_v2.departments d on d.id = cc.department_id
    where cc.id = p_cost_center_id
  ) then
    raise exception 'Choose a cost center linked to an available department' using errcode = '22023';
  end if;

  if p_version is null then
    insert into pras_private.payment_drafts (id, cost_center_id, created_by, purpose, currency, amount, due_date, beneficiary_id)
    values (p_id, p_cost_center_id, actor, clean_purpose, clean_currency, p_amount, p_due_date, p_beneficiary_id)
    on conflict (id) do nothing returning version into saved_version;
    if saved_version is null then
      select r.version into saved_version from pras_private.payment_drafts r
      where r.id = p_id and r.created_by = actor and r.version = 1
        and (r.cost_center_id, r.purpose, r.currency, r.amount, r.due_date) =
          (p_cost_center_id, clean_purpose, clean_currency, p_amount, p_due_date)
        and (not p_set_beneficiary or r.beneficiary_id is not distinct from p_beneficiary_id);
    end if;
  else
    update pras_private.payment_drafts
    set cost_center_id = p_cost_center_id, purpose = clean_purpose, currency = clean_currency, amount = p_amount,
      due_date = p_due_date,
      beneficiary_id = case when p_set_beneficiary then p_beneficiary_id else beneficiary_id end,
      version = version + 1, updated_at = clock_timestamp()
    where id = p_id and created_by = actor and version = p_version
    returning version into saved_version;
  end if;

  if saved_version is null then
    raise exception 'This draft has changed or is unavailable. Reopen the latest version.' using errcode = 'P0001';
  end if;
  return saved_version;
exception when foreign_key_violation then
  raise exception 'Choose an available cost center' using errcode = '22023';
end;
$$;


revoke all on function pras_private.save_payment_draft(uuid, integer, uuid, text, text, numeric, date, uuid, boolean) from public, anon, authenticated;

create or replace function public.budget_v2_pras_save_draft(
  p_id uuid, p_version integer, p_cost_center_id uuid, p_purpose text,
  p_currency text, p_amount numeric, p_due_date date
)
returns integer
language sql security definer
set search_path = ''
as $$
  select pras_private.save_payment_draft(p_id, p_version, p_cost_center_id, p_purpose, p_currency, p_amount, p_due_date, null, false);
$$;

create function public.budget_v2_pras_save_draft_with_beneficiary(
  p_id uuid, p_version integer, p_cost_center_id uuid, p_purpose text,
  p_currency text, p_amount numeric, p_due_date date, p_beneficiary_id uuid
)
returns integer
language sql security definer
set search_path = ''
as $$
  select pras_private.save_payment_draft(p_id, p_version, p_cost_center_id, p_purpose, p_currency, p_amount, p_due_date, p_beneficiary_id, true);
$$;

revoke all on function public.budget_v2_pras_beneficiaries(uuid, text, integer, boolean) from public, anon;
revoke all on function public.budget_v2_pras_save_beneficiary(uuid, integer, uuid, text, text, date) from public, anon;
revoke all on function public.budget_v2_pras_queue_beneficiary(uuid, integer) from public, anon;
revoke all on function public.budget_v2_pras_save_draft_with_beneficiary(uuid, integer, uuid, text, text, numeric, date, uuid) from public, anon;
grant execute on function public.budget_v2_pras_beneficiaries(uuid, text, integer, boolean) to authenticated;
grant execute on function public.budget_v2_pras_save_beneficiary(uuid, integer, uuid, text, text, date) to authenticated;
grant execute on function public.budget_v2_pras_queue_beneficiary(uuid, integer) to authenticated;
grant execute on function public.budget_v2_pras_save_draft_with_beneficiary(uuid, integer, uuid, text, text, numeric, date, uuid) to authenticated;
