create schema pras_private;
revoke all on schema pras_private from public, anon, authenticated;

create table pras_private.companies (
  id uuid primary key default gen_random_uuid(),
  code text not null unique check (code ~ '^[A-Z0-9][A-Z0-9-]{1,15}$'),
  name text not null check (length(btrim(name)) between 1 and 150),
  created_at timestamptz not null default now()
);
create unique index pras_company_name_key on pras_private.companies (lower(name));

create table pras_private.cost_centers (
  id uuid primary key default gen_random_uuid(),
  company_id uuid not null references pras_private.companies(id),
  department_id bigint not null,
  department_name text not null,
  code text not null check (code ~ '^[A-Z0-9][A-Z0-9-]{1,15}$'),
  name text not null check (length(btrim(name)) between 1 and 150),
  created_by uuid not null,
  created_at timestamptz not null default now(),
  unique (company_id, code)
);

create table pras_private.payment_drafts (
  id uuid primary key,
  cost_center_id uuid not null references pras_private.cost_centers(id),
  created_by uuid not null references budget_v2.members(user_id),
  purpose text not null check (length(btrim(purpose)) between 1 and 1000),
  currency text not null check (currency ~ '^[A-Z]{3}$'),
  amount numeric(14,2) not null check (amount > 0 and amount < 1000000000000),
  due_date date not null check (isfinite(due_date)),
  version integer not null default 1,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index pras_draft_updated_idx on pras_private.payment_drafts (updated_at desc, id desc);
create index pras_draft_creator_idx on pras_private.payment_drafts (created_by);
create index pras_draft_cost_center_idx on pras_private.payment_drafts (cost_center_id);

alter table pras_private.companies enable row level security;
alter table pras_private.cost_centers enable row level security;
alter table pras_private.payment_drafts enable row level security;
revoke all on all tables in schema pras_private from public, anon, authenticated;

insert into pras_private.companies (code, name) values ('PEG', 'Power Energy Gulf Company');

create function pras_private.admin_state()
returns text
language sql stable
set search_path = ''
as $$
  select case
    when not public.budget_v2_pras_access() then 'denied'
    when not exists (
      select 1 from budget_v2.members
      where user_id = auth.uid() and active and system_admin and removed_at is null
    ) then 'landing'
    when (auth.jwt()->>'aal') = 'aal2'
      and exists (
        select 1 from auth.sessions s
        where s.id = nullif(auth.jwt()->>'session_id', '')::uuid and s.user_id = auth.uid()
          and (s.not_after is null or s.not_after > now())
      )
      and exists (
        select 1 from auth.mfa_factors f
        where f.user_id = auth.uid() and f.status = 'verified'
      ) then 'ready'
    else 'mfa_required'
  end;
$$;
revoke all on function pras_private.admin_state() from public, anon, authenticated;

create function pras_private.require_admin()
returns void
language plpgsql stable
set search_path = ''
as $$
begin
  if pras_private.admin_state() <> 'ready' then
    raise exception 'An active System Administrator session with two-step verification is required' using errcode = '42501';
  end if;
end;
$$;
revoke all on function pras_private.require_admin() from public, anon, authenticated;

create function public.budget_v2_pras_draft_workspace(p_page integer default 0)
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
      c.id as company_id, c.code as company_code, cc.code as cost_center_code
    from pras_private.payment_drafts r
    join pras_private.cost_centers cc on cc.id = r.cost_center_id
    join pras_private.companies c on c.id = cc.company_id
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

create function public.budget_v2_pras_create_company(p_code text, p_name text)
returns void
language plpgsql security definer
set search_path = ''
as $$
begin
  perform pras_private.require_admin();
  insert into pras_private.companies (code, name) values (upper(btrim(p_code)), btrim(p_name));
exception when unique_violation then
  raise exception 'A company with this code or name already exists' using errcode = '23505';
end;
$$;

create function public.budget_v2_pras_create_cost_center(p_company_id uuid, p_department_id bigint, p_code text, p_name text)
returns void
language plpgsql security definer
set search_path = ''
as $$
begin
  perform pras_private.require_admin();
  -- Retain the department label without adding a dependency to the shared register's delete path.
  insert into pras_private.cost_centers (company_id, department_id, department_name, code, name, created_by)
  select p_company_id, d.id, d.name, upper(btrim(p_code)), btrim(p_name), auth.uid()
  from budget_v2.departments d where d.id = p_department_id;
  if not found then
    raise exception 'Select an available department' using errcode = '22023';
  end if;
exception when unique_violation then
  raise exception 'This cost center code already exists for the selected company' using errcode = '23505';
when foreign_key_violation then
  raise exception 'Select an available company and department' using errcode = '22023';
end;
$$;

create function public.budget_v2_pras_save_draft(
  p_id uuid, p_version integer, p_cost_center_id uuid, p_purpose text,
  p_currency text, p_amount numeric, p_due_date date
)
returns integer
language plpgsql security definer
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
    insert into pras_private.payment_drafts (id, cost_center_id, created_by, purpose, currency, amount, due_date)
    values (p_id, p_cost_center_id, actor, clean_purpose, clean_currency, p_amount, p_due_date)
    on conflict (id) do nothing returning version into saved_version;
    if saved_version is null then
      select r.version into saved_version from pras_private.payment_drafts r
      where r.id = p_id and r.created_by = actor and r.version = 1
        and (r.cost_center_id, r.purpose, r.currency, r.amount, r.due_date) =
          (p_cost_center_id, clean_purpose, clean_currency, p_amount, p_due_date);
    end if;
  else
    update pras_private.payment_drafts
    set cost_center_id = p_cost_center_id, purpose = clean_purpose, currency = clean_currency, amount = p_amount,
      due_date = p_due_date, version = version + 1, updated_at = clock_timestamp()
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

revoke all on function public.budget_v2_pras_draft_workspace(integer) from public, anon;
revoke all on function public.budget_v2_pras_create_company(text, text) from public, anon;
revoke all on function public.budget_v2_pras_create_cost_center(uuid, bigint, text, text) from public, anon;
revoke all on function public.budget_v2_pras_save_draft(uuid, integer, uuid, text, text, numeric, date) from public, anon;
grant execute on function public.budget_v2_pras_draft_workspace(integer) to authenticated;
grant execute on function public.budget_v2_pras_create_company(text, text) to authenticated;
grant execute on function public.budget_v2_pras_create_cost_center(uuid, bigint, text, text) to authenticated;
grant execute on function public.budget_v2_pras_save_draft(uuid, integer, uuid, text, text, numeric, date) to authenticated;
