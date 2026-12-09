alter table pras_private.payment_drafts
  add column payment_method text,
  add column bank_account_id uuid references pras_private.beneficiary_bank_accounts(id),
  add constraint pras_payment_draft_method_check check (
    (payment_method is null and bank_account_id is null)
    or (payment_method is not null and beneficiary_id is not null and (
      (payment_method='cash' and bank_account_id is null)
      or (payment_method='bank_transfer' and bank_account_id is not null)
    ))
  );
create index pras_payment_draft_bank_account_idx on pras_private.payment_drafts(bank_account_id) where bank_account_id is not null;

create function pras_private.check_payment_destination()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.payment_method is null then return new; end if;

  perform 1 from pras_private.beneficiaries b
  join pras_private.cost_centers c on c.company_id=b.company_id
  where b.id=new.beneficiary_id and c.id=new.cost_center_id and b.status='approved'
    and (b.document_expiry is null or b.document_expiry >= (now() at time zone 'Asia/Riyadh')::date)
  for share of b;
  if not found then
    raise exception 'Choose an approved beneficiary with current documents for this company' using errcode='22023';
  end if;

  if new.payment_method='bank_transfer' then
    perform 1 from pras_private.beneficiary_bank_accounts a where a.id=new.bank_account_id
      and a.beneficiary_id=new.beneficiary_id and a.status='approved' and a.currency=new.currency
    for share of a;
    if not found then
      raise exception 'Choose an approved bank account for the beneficiary and payment currency' using errcode='22023';
    end if;
  end if;
  return new;
end;
$$;
revoke all on function pras_private.check_payment_destination() from public, anon, authenticated;

create trigger pras_payment_draft_destination_guard
before insert or update of payment_method, bank_account_id, beneficiary_id, cost_center_id, currency on pras_private.payment_drafts
for each row execute function pras_private.check_payment_destination();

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
      r.beneficiary_id, b.name as beneficiary_name, b.beneficiary_no::text as beneficiary_no,
      r.payment_method, r.bank_account_id, a.bank_name as payment_bank_name, a.last_four as payment_bank_last_four,
      case
        when r.payment_method is null then null
        when b.status is distinct from 'approved' or b.document_expiry < (now() at time zone 'Asia/Riyadh')::date
          then 'Beneficiary approval or documents must be renewed.'
        when r.payment_method='bank_transfer' and (a.status is distinct from 'approved' or a.currency is distinct from r.currency)
          then 'Select an approved account for the payment currency.'
      end as payment_warning
    from pras_private.payment_drafts r
    join pras_private.cost_centers cc on cc.id = r.cost_center_id
    join pras_private.companies c on c.id = cc.company_id
    left join pras_private.beneficiaries b on b.id = r.beneficiary_id
    left join pras_private.beneficiary_bank_accounts a on a.id = r.bank_account_id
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

create function pras_private.save_payment_draft_details(
  p_id uuid, p_version integer, p_cost_center_id uuid, p_purpose text,
  p_currency text, p_amount numeric, p_due_date date,
  p_beneficiary_id uuid, p_set_beneficiary boolean,
  p_payment_method text, p_bank_account_id uuid, p_set_payment boolean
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
    insert into pras_private.payment_drafts (id, cost_center_id, created_by, purpose, currency, amount, due_date, beneficiary_id, payment_method, bank_account_id)
    values (p_id, p_cost_center_id, actor, clean_purpose, clean_currency, p_amount, p_due_date, p_beneficiary_id, p_payment_method, p_bank_account_id)
    on conflict (id) do nothing returning version into saved_version;
    if saved_version is null then
      select r.version into saved_version from pras_private.payment_drafts r
      where r.id = p_id and r.created_by = actor and r.version = 1
        and (r.cost_center_id, r.purpose, r.currency, r.amount, r.due_date) =
          (p_cost_center_id, clean_purpose, clean_currency, p_amount, p_due_date)
        and (not p_set_beneficiary or r.beneficiary_id is not distinct from p_beneficiary_id)
        and (not p_set_payment or (r.payment_method,r.bank_account_id) is not distinct from (p_payment_method,p_bank_account_id));
    end if;
  else
    update pras_private.payment_drafts
    set cost_center_id = p_cost_center_id, purpose = clean_purpose, currency = clean_currency, amount = p_amount,
      due_date = p_due_date,
      beneficiary_id = case when p_set_beneficiary then p_beneficiary_id else beneficiary_id end,
      payment_method = case when p_set_payment then p_payment_method else payment_method end,
      bank_account_id = case when p_set_payment then p_bank_account_id else bank_account_id end,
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



revoke all on function pras_private.save_payment_draft_details(uuid,integer,uuid,text,text,numeric,date,uuid,boolean,text,uuid,boolean)
  from public, anon, authenticated;

create or replace function pras_private.save_payment_draft(
  p_id uuid,p_version integer,p_cost_center_id uuid,p_purpose text,p_currency text,p_amount numeric,p_due_date date,
  p_beneficiary_id uuid,p_set_beneficiary boolean
)
returns integer
language sql
set search_path = ''
as $$
  select pras_private.save_payment_draft_details(p_id,p_version,p_cost_center_id,p_purpose,p_currency,p_amount,p_due_date,
    p_beneficiary_id,p_set_beneficiary,null,null,false);
$$;

create function public.budget_v2_pras_save_draft_payment(
  p_id uuid,p_version integer,p_cost_center_id uuid,p_purpose text,p_currency text,p_amount numeric,p_due_date date,
  p_beneficiary_id uuid,p_payment_method text,p_bank_account_id uuid
)
returns integer
language plpgsql security definer
set search_path = ''
as $$
begin
  perform pras_private.require_admin();
  if (p_payment_method is null and p_bank_account_id is not null)
    or (p_payment_method is not null and (p_beneficiary_id is null or p_payment_method not in ('cash','bank_transfer')))
    or (p_payment_method='cash' and p_bank_account_id is not null)
    or (p_payment_method='bank_transfer' and p_bank_account_id is null) then
    raise exception 'Select the beneficiary and the details required for this payment method' using errcode='22023';
  end if;
  return pras_private.save_payment_draft_details(p_id,p_version,p_cost_center_id,p_purpose,p_currency,p_amount,p_due_date,
    p_beneficiary_id,true,p_payment_method,p_bank_account_id,true);
end;
$$;

create function public.budget_v2_pras_draft_payment_options(p_company_id uuid,p_beneficiary_id uuid,p_currency text)
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
declare
  eligible boolean;
begin
  perform pras_private.require_admin();
  select exists (
    select 1 from pras_private.beneficiaries b where b.id=p_beneficiary_id and b.company_id=p_company_id
      and b.status='approved' and (b.document_expiry is null or b.document_expiry >= (now() at time zone 'Asia/Riyadh')::date)
  ) into eligible;
  return jsonb_build_object(
    'eligible',eligible,
    'accounts',case when eligible then coalesce((
      select jsonb_agg(jsonb_build_object('id',a.id,'bank_name',a.bank_name,'last_four',a.last_four) order by a.bank_name,a.last_four,a.id)
      from pras_private.beneficiary_bank_accounts a
      where a.beneficiary_id=p_beneficiary_id and a.status='approved' and a.currency=p_currency
    ),'[]'::jsonb) else '[]'::jsonb end
  );
end;
$$;

revoke all on function public.budget_v2_pras_save_draft_payment(uuid,integer,uuid,text,text,numeric,date,uuid,text,uuid),
  public.budget_v2_pras_draft_payment_options(uuid,uuid,text) from public, anon;
grant execute on function public.budget_v2_pras_save_draft_payment(uuid,integer,uuid,text,text,numeric,date,uuid,text,uuid),
  public.budget_v2_pras_draft_payment_options(uuid,uuid,text) to authenticated;
