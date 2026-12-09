create function public.budget_v2_pras_treasury_statement(
  p_company uuid,p_account uuid,p_from date,p_to date,p_page integer)
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
declare
  reviewer text;
  account pras_private.treasury_accounts;
begin
  select role_code into reviewer from pras_private.beneficiary_review_roles
    where company_id=p_company and user_id=auth.uid() and role_code in ('finance','treasury');
  perform pras_private.treasury_require_role(p_company,reviewer,false);
  if p_page is null or p_page not between 0 and 100000 or p_from>p_to
    or p_from not between date '1900-01-01' and date '9999-12-31'
    or p_to not between date '1900-01-01' and date '9999-12-31' then
    raise exception 'Invalid Treasury statement filters' using errcode='22023';
  end if;
  select * into account from pras_private.treasury_accounts
    where id=p_account and company_id=p_company and status='active';
  if not found then raise exception 'The Treasury account is unavailable for this company' using errcode='42501'; end if;
  return (
    with posted as (
      select r.id,r.received_on as movement_on,r.decided_at as posted_at,'receipt'::text as kind,
        r.receipt_reference as reference,r.amount_sar as amount
      from pras_private.treasury_receipts r where r.account_id=account.id and r.status='approved'
      union all
      select p.draft_id,p.executed_on,p.recorded_at,'payment',p.payment_reference,-p.amount_sar
      from pras_private.payment_executions p where p.account_id=account.id
    ),
    opening as (
      select account.opening_sar+coalesce(sum(amount),0) as amount
      from posted where movement_on<p_from
    ),
    period as (
      select id,movement_on,posted_at,kind,reference,amount,
        (select amount from opening)+sum(amount) over (
          order by movement_on,posted_at,kind,id rows unbounded preceding
        ) as balance
      from posted where (p_from is null or movement_on>=p_from) and (p_to is null or movement_on<=p_to)
    ),
    period_totals as (
      select coalesce(sum(amount) filter (where amount>0),0) as receipts,
        coalesce(sum(-amount) filter (where amount<0),0) as payments from period
    ),
    page as (
      select * from period order by movement_on,posted_at,kind,id limit 26 offset p_page*25
    )
    select jsonb_build_object(
      'account_label',account.label,
      'opening_sar',opening.amount::text,
      'receipts_sar',period_totals.receipts::text,
      'payments_sar',period_totals.payments::text,
      'closing_sar',(opening.amount+period_totals.receipts-period_totals.payments)::text,
      'current_balance_sar',account.balance_sar::text,
      'reserved_sar',account.reserved_sar::text,
      'minimum_sar',account.minimum_sar::text,
      'available_sar',greatest(account.balance_sar-account.minimum_sar-account.reserved_sar,0)::text,
      'items',coalesce((select jsonb_agg(jsonb_build_object(
        'movement_on',p.movement_on,'kind',p.kind,'reference',p.reference,
        'amount_sar',abs(p.amount)::text,'balance_sar',p.balance::text
      ) order by p.movement_on,p.posted_at,p.kind,p.id) from page p),'[]'::jsonb)
    ) from opening cross join period_totals
  );
end;
$$;

revoke all on function public.budget_v2_pras_treasury_statement(uuid,uuid,date,date,integer) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_treasury_statement(uuid,uuid,date,date,integer) to authenticated;

alter table pras_private.companies
  add column bank_account_limit integer check (bank_account_limit>=0),
  add column cash_box_limit integer check (cash_box_limit>=0),
  add column treasury_limits_version integer not null default 1;

create function public.budget_v2_pras_treasury_limits(p_company uuid)
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
declare
  result jsonb;
begin
  perform pras_private.require_admin();
  select jsonb_build_object('bank_limit',c.bank_account_limit,'cash_limit',c.cash_box_limit,
    'version',c.treasury_limits_version,'bank_used',usage.bank_used,'cash_used',usage.cash_used)
  into result from pras_private.companies c cross join lateral (
    select count(*) filter (where account_type='bank') as bank_used,
      count(*) filter (where account_type='cash') as cash_used
    from pras_private.treasury_accounts where company_id=c.id and status in ('active','pending_finance')
  )usage where c.id=p_company;
  if not found then raise exception 'Select an existing company' using errcode='22023'; end if;
  return result;
end;
$$;

create function public.budget_v2_pras_set_treasury_limits(p_company uuid,p_bank integer,p_cash integer,p_version integer)
returns void
language plpgsql security definer
set search_path = ''
as $$
declare
  settings jsonb;
begin
  perform pras_private.require_admin();
  if not pras_private.recent_review_totp() then
    raise exception 'Confirm your authenticator before saving Treasury account limits' using errcode='42501';
  end if;
  perform 1 from pras_private.companies where id=p_company for update;
  if not found then raise exception 'Select an existing company' using errcode='22023'; end if;
  settings := public.budget_v2_pras_treasury_limits(p_company);
  if p_version is distinct from (settings->>'version')::integer then
    raise exception 'Treasury account limits changed. Reload and try again' using errcode='22023';
  end if;
  if p_bank<(settings->>'bank_used')::integer or p_cash<(settings->>'cash_used')::integer then
    raise exception 'A limit must cover existing active accounts and those awaiting approval' using errcode='22023';
  end if;
  update pras_private.companies set bank_account_limit=p_bank,cash_box_limit=p_cash,
    treasury_limits_version=treasury_limits_version+1 where id=p_company;
end;
$$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_submit_treasury_account(p_id uuid, p_company uuid, p_kind text, p_label text, p_opening numeric, p_minimum numeric, p_evidence text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  account_label text:=btrim(coalesce(p_label,''));
  evidence text:=btrim(coalesce(p_evidence,''));
  account_limit integer;
begin
  perform pras_private.treasury_require_role(p_company,'treasury',true);
  if p_id is null or p_kind is null or p_kind not in ('bank','cash') or length(account_label) not between 1 and 120
    or length(evidence) not between 1 and 150 or p_opening is null or not(p_opening>=0 and p_opening<1000000000000)
    or p_opening<>round(p_opening,2) or p_minimum is null or not(p_minimum>=0 and p_minimum<1000000000000)
    or p_minimum<>round(p_minimum,2) then
    raise exception 'Provide a label, type, opening balance, minimum balance and evidence reference' using errcode='22023';
  end if;
  select case when p_kind='bank' then bank_account_limit else cash_box_limit end into account_limit
    from pras_private.companies where id=p_company for update;
  if exists(select 1 from pras_private.treasury_accounts where id=p_id and company_id=p_company and created_by=auth.uid()
    and(account_type,label,opening_sar,minimum_sar,evidence_reference)=(p_kind,account_label,p_opening,p_minimum,evidence)) then
    return;
  end if;
  if account_limit is not null and (select count(*) from pras_private.treasury_accounts
    where company_id=p_company and account_type=p_kind and status in ('pending_finance','active'))>=account_limit then
    raise exception 'The company has reached its limit for this Treasury account type' using errcode='22023';
  end if;
  insert into pras_private.treasury_accounts (id,company_id,account_type,label,opening_sar,balance_sar,minimum_sar,evidence_reference,created_by)
  values(p_id,p_company,p_kind,account_label,p_opening,0,p_minimum,evidence,auth.uid())
  on conflict (id) do nothing;
  if found then
    insert into pras_private.treasury_account_events(account_id,event,actor_id) values(p_id,'submitted',auth.uid());
  elsif not exists(select 1 from pras_private.treasury_accounts where id=p_id and company_id=p_company and created_by=auth.uid()
    and(account_type,label,opening_sar,minimum_sar,evidence_reference)=(p_kind,account_label,p_opening,p_minimum,evidence)) then
    raise exception 'This account submission changed. Reopen the account form.' using errcode='P0001';
  end if;
exception when unique_violation then
  raise exception 'This account label is already in use for the company' using errcode='23505';
end;
$function$;

revoke all on function public.budget_v2_pras_treasury_limits(uuid),
  public.budget_v2_pras_set_treasury_limits(uuid,integer,integer,integer) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_treasury_limits(uuid),
  public.budget_v2_pras_set_treasury_limits(uuid,integer,integer,integer) to authenticated;
