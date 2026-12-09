create table pras_private.treasury_transfers (
  id uuid primary key,
  company_id uuid not null references pras_private.companies(id),
  source_id uuid not null references pras_private.treasury_accounts(id),
  destination_id uuid not null references pras_private.treasury_accounts(id),
  amount_sar numeric(14,2) not null check (amount_sar>0 and amount_sar<1000000000000),
  purpose text not null check (length(purpose) between 1 and 250),
  created_by uuid not null references budget_v2.members(user_id),
  created_at timestamptz not null default clock_timestamp(),
  status text not null default 'pending_finance' check (status in ('pending_finance','pending_executive_first','pending_executive_second','approved','returned','executed')),
  finance_by uuid references budget_v2.members(user_id),
  first_by uuid references budget_v2.members(user_id),
  second_by uuid references budget_v2.members(user_id),
  approved_at timestamptz,
  executed_on date,
  execution_reference text,
  return_reason text,
  check (source_id<>destination_id)
);
create unique index pras_executed_transfer_reference_idx on pras_private.treasury_transfers(source_id,lower(execution_reference))
  where execution_reference is not null;
create index pras_transfer_company_idx on pras_private.treasury_transfers(company_id,created_at desc,id desc);
create index pras_transfer_source_idx on pras_private.treasury_transfers(source_id) where status='executed';
create index pras_transfer_destination_idx on pras_private.treasury_transfers(destination_id) where status='executed';
create table pras_private.treasury_transfer_events (
  transfer_id uuid not null references pras_private.treasury_transfers(id),
  stage text not null,
  action text not null,
  actor uuid not null references budget_v2.members(user_id),
  recorded_at timestamptz not null default clock_timestamp(),
  primary key (transfer_id,stage)
);
alter table pras_private.treasury_transfers enable row level security;
alter table pras_private.treasury_transfer_events enable row level security;
revoke all on table pras_private.treasury_transfers,pras_private.treasury_transfer_events from public,anon,authenticated;

create function pras_private.transfer_role(p_company uuid,p_fresh boolean)
returns text language plpgsql stable set search_path = '' as $$
declare assigned text;
begin
  select role_code into assigned from pras_private.beneficiary_review_roles
    where company_id=p_company and user_id=auth.uid() and role_code in ('treasury','finance','executive_first','executive_second');
  perform pras_private.treasury_require_role(p_company,assigned,p_fresh);
  return assigned;
end;
$$;

create function public.budget_v2_pras_transfer_accounts(p_company uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  perform pras_private.treasury_require_role(p_company,'treasury',false);
  return coalesce((select jsonb_agg(jsonb_build_object('id',id,'label',label) order by label,id)
    from pras_private.treasury_accounts where company_id=p_company and status='active'),'[]'::jsonb);
end;
$$;

create function public.budget_v2_pras_submit_transfer(p_company uuid,p_id uuid,p_source uuid,p_destination uuid,p_amount numeric,p_purpose text)
returns void language plpgsql security definer set search_path = '' as $$
declare description text:=btrim(p_purpose);
begin
  perform pras_private.treasury_require_role(p_company,'treasury',true);
  if p_id is null or p_source=p_destination or p_amount is null or not(p_amount>0 and p_amount<1000000000000)
    or p_amount<>round(p_amount,2) or coalesce(length(description),0) not between 1 and 250 then
    raise exception 'Choose two different accounts, enter a valid SAR amount and describe the transfer' using errcode='22023';
  end if;
  if (select count(*) from pras_private.treasury_accounts where id in (p_source,p_destination) and company_id=p_company and status='active')<>2 then
    raise exception 'Choose two active Treasury accounts in the selected company' using errcode='22023';
  end if;
  insert into pras_private.treasury_transfers(id,company_id,source_id,destination_id,amount_sar,purpose,created_by)
    values(p_id,p_company,p_source,p_destination,p_amount,description,auth.uid()) on conflict(id) do nothing;
  if found then
    insert into pras_private.treasury_transfer_events(transfer_id,stage,action,actor) values(p_id,'draft','submit',auth.uid());
  elsif not exists (select 1 from pras_private.treasury_transfers where id=p_id and company_id=p_company and created_by=auth.uid()
      and (source_id,destination_id,amount_sar,purpose)=(p_source,p_destination,p_amount,description)) then
    raise exception 'This transfer has changed. Open a new transfer form' using errcode='22023';
  end if;
end;
$$;

create function public.budget_v2_pras_act_transfer(p_company uuid,p_id uuid,p_action text,p_note text,p_on date)
returns void language plpgsql security definer set search_path = '' as $$
declare
  assigned text:=pras_private.transfer_role(p_company,true);
  caller uuid:=auth.uid();
  entry pras_private.treasury_transfers;
  note text:=nullif(btrim(p_note),'');
  stage text;
  result text;
begin
  if p_action is null or p_action not in ('approve','return','execute') then
    raise exception 'Choose a valid action' using errcode='22023';
  end if;
  select * into entry from pras_private.treasury_transfers where id=p_id and company_id=p_company for update;
  if not found then raise exception 'This transfer is unavailable' using errcode='42501'; end if;
  stage := case assigned when 'finance' then 'pending_finance' when 'executive_first' then 'pending_executive_first'
    when 'executive_second' then 'pending_executive_second' when 'treasury' then 'approved' end;

  if entry.status<>stage then
    if p_action='execute' and entry.status='executed' and entry.execution_reference=note and entry.executed_on=p_on and assigned='treasury'
      and exists(select 1 from pras_private.treasury_transfer_events where transfer_id=p_id and treasury_transfer_events.stage='approved' and actor=caller) then return; end if;
    raise exception 'Refresh the transfer queue to see its current stage' using errcode='22023';
  end if;
  if caller in (entry.finance_by,entry.first_by,entry.second_by) or (assigned<>'treasury' and caller=entry.created_by) then
    raise exception 'An independent operator is required at this stage' using errcode='42501';
  end if;
  if p_action='execute' and assigned='treasury' then
    if p_on is null or p_on not between (entry.approved_at at time zone 'Asia/Riyadh')::date and (now() at time zone 'Asia/Riyadh')::date
      or coalesce(length(note),0) not between 1 and 120 then
      raise exception 'Enter a valid execution date and payment reference' using errcode='22023';
    end if;
    perform 1 from pras_private.treasury_accounts
      where id in (entry.source_id,entry.destination_id) and company_id=p_company order by id for update;
    update pras_private.treasury_accounts set balance_sar=balance_sar-entry.amount_sar where id=entry.source_id
      and status='active' and balance_sar-minimum_sar-reserved_sar>=entry.amount_sar;
    if not found then raise exception 'The source account has insufficient available liquidity or is inactive' using errcode='22023'; end if;
    update pras_private.treasury_accounts set balance_sar=balance_sar+entry.amount_sar where id=entry.destination_id and status='active';
    if not found then raise exception 'The destination account is inactive' using errcode='22023'; end if;
    update pras_private.treasury_transfers set status='executed',executed_on=p_on,execution_reference=note where id=p_id;
  elsif p_action='return' then
    if coalesce(length(note),0) not between 1 and 500 then raise exception 'Provide a return reason' using errcode='22023'; end if;
    update pras_private.treasury_transfers set status='returned',return_reason=note where id=p_id;
  elsif p_action='approve' and assigned<>'treasury' then
    result:=case assigned when 'finance' then 'pending_executive_first'
      when 'executive_first' then 'pending_executive_second' when 'executive_second' then 'approved' end;
    update pras_private.treasury_transfers set status=result,
      finance_by=case when assigned='finance' then caller else finance_by end,
      first_by=case when assigned='executive_first' then caller else first_by end,
      second_by=case when assigned='executive_second' then caller else second_by end,
      approved_at=case when result='approved' then clock_timestamp() else approved_at end
    where id=p_id;
  else
    raise exception 'This action is unavailable for the assigned role' using errcode='42501';
  end if;
  insert into pras_private.treasury_transfer_events(transfer_id,stage,action,actor) values(p_id,stage,p_action,caller);
end;
$$;

create function public.budget_v2_pras_transfers(p_company uuid,p_page integer)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare assigned text:=pras_private.transfer_role(p_company,false);
begin
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid transfer page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.actionable desc,q.created_at desc,q.id desc) from (
    select t.id,t.created_at,t.status,t.amount_sar::text,t.purpose,t.return_reason,t.executed_on,t.execution_reference,
      src.label as source,dst.label as destination,
      (t.status=case assigned when 'finance' then 'pending_finance' when 'executive_first' then 'pending_executive_first'
       when 'executive_second' then 'pending_executive_second' when 'treasury' then 'approved' end
       and auth.uid() is distinct from t.finance_by and auth.uid() is distinct from t.first_by and auth.uid() is distinct from t.second_by
       and (assigned='treasury' or auth.uid()<>t.created_by)) as actionable
    from pras_private.treasury_transfers t join pras_private.treasury_accounts src on src.id=t.source_id
      join pras_private.treasury_accounts dst on dst.id=t.destination_id
    where t.company_id=p_company order by actionable desc,t.created_at desc,t.id desc limit 26 offset p_page*25
  )q),'[]'::jsonb);
end;
$$;

revoke all on function pras_private.transfer_role(uuid,boolean),public.budget_v2_pras_transfer_accounts(uuid),
  public.budget_v2_pras_submit_transfer(uuid,uuid,uuid,uuid,numeric,text),public.budget_v2_pras_act_transfer(uuid,uuid,text,text,date),
  public.budget_v2_pras_transfers(uuid,integer) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_transfer_accounts(uuid),
  public.budget_v2_pras_submit_transfer(uuid,uuid,uuid,uuid,numeric,text),public.budget_v2_pras_act_transfer(uuid,uuid,text,text,date),
  public.budget_v2_pras_transfers(uuid,integer) to authenticated;

create or replace function public.budget_v2_pras_treasury_statement(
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
      union all
      select t.id,t.executed_on,e.recorded_at,case when t.destination_id=account.id then 'transfer_in' else 'transfer_out' end,
        t.execution_reference,case when t.destination_id=account.id then t.amount_sar else -t.amount_sar end
      from pras_private.treasury_transfers t join pras_private.treasury_transfer_events e on e.transfer_id=t.id and e.stage='approved' and e.action='execute'
      where t.status='executed' and (t.source_id=account.id or t.destination_id=account.id)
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
      select coalesce(sum(amount) filter (where kind='receipt'),0) as receipts,
        coalesce(sum(-amount) filter (where kind='payment'),0) as payments,
        coalesce(sum(amount) filter (where kind='transfer_in'),0) as transfers_in,
        coalesce(sum(-amount) filter (where kind='transfer_out'),0) as transfers_out from period
    ),
    page as (
      select * from period order by movement_on,posted_at,kind,id limit 26 offset p_page*25
    )
    select jsonb_build_object(
      'account_label',account.label,
      'opening_sar',opening.amount::text,
      'receipts_sar',period_totals.receipts::text,
      'payments_sar',period_totals.payments::text,
      'transfers_in_sar',period_totals.transfers_in::text,
      'transfers_out_sar',period_totals.transfers_out::text,
      'closing_sar',(opening.amount+period_totals.receipts-period_totals.payments+period_totals.transfers_in-period_totals.transfers_out)::text,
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

