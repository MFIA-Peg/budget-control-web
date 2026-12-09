alter table pras_private.treasury_transfers alter column destination_id drop not null,
  add column destination_company_id uuid references pras_private.companies(id),
  add check ((destination_company_id is null and destination_id is not null)
    or (destination_company_id is not null and destination_company_id<>company_id and destination_id is null));
alter table pras_private.treasury_receipts add column intercompany_transfer_id uuid references pras_private.treasury_transfers(id);
create index pras_intercompany_destination_idx on pras_private.treasury_transfers(destination_company_id,created_at desc)
  where destination_company_id is not null;
create unique index pras_intercompany_receipt_idx on pras_private.treasury_receipts(intercompany_transfer_id)
  where intercompany_transfer_id is not null and status<>'returned';

create function public.budget_v2_pras_submit_intercompany_transfer(
  p_company uuid,p_id uuid,p_source uuid,p_destination_code text,p_amount numeric,p_purpose text)
returns void language plpgsql security definer set search_path = '' as $$
declare receiving uuid; description text:=btrim(p_purpose);
begin
  perform pras_private.treasury_require_role(p_company,'treasury',true);
  if p_id is null or p_amount is null or not(p_amount>0 and p_amount<1000000000000)
    or p_amount<>round(p_amount,2) or coalesce(length(description),0) not between 1 and 250 then
    raise exception 'Provide a valid transfer amount and purpose' using errcode='22023';
  end if;
  select id into receiving from pras_private.companies where code=upper(btrim(p_destination_code)) and id<>p_company;
  if receiving is null or not exists(select 1 from pras_private.treasury_accounts where id=p_source and company_id=p_company and status='active') then
    raise exception 'Choose an active source account and the code of another company' using errcode='22023';
  end if;
  insert into pras_private.treasury_transfers(id,company_id,source_id,destination_company_id,amount_sar,purpose,created_by)
    values(p_id,p_company,p_source,receiving,p_amount,description,auth.uid()) on conflict(id) do nothing;
  if found then
    insert into pras_private.treasury_transfer_events(transfer_id,stage,action,actor) values(p_id,'draft','submit',auth.uid());
  elsif not exists (select 1 from pras_private.treasury_transfers where id=p_id and company_id=p_company and created_by=auth.uid()
    and (source_id,destination_company_id,amount_sar,purpose)=(p_source,receiving,p_amount,description)) then
    raise exception 'This transfer has changed. Open a new transfer form' using errcode='22023';
  end if;
end;
$$;

create function public.budget_v2_pras_receive_intercompany_transfer(p_company uuid,p_transfer uuid,p_receipt uuid,p_account uuid,p_on date)
returns void language plpgsql security definer set search_path = '' as $$
declare entry pras_private.treasury_transfers; source_code text;
begin
  perform pras_private.treasury_require_role(p_company,'treasury',true);
  select * into entry from pras_private.treasury_transfers
    where id=p_transfer and destination_company_id=p_company and status='executed' for update;
  if not found then raise exception 'An executed transfer to the selected company is required' using errcode='42501'; end if;
  if p_on is null or p_on<entry.executed_on then
    raise exception 'The receipt date must be on or after the recorded execution date' using errcode='22023';
  end if;
  if exists(select 1 from pras_private.treasury_receipts
      where intercompany_transfer_id=p_transfer and status<>'returned' and id<>p_receipt) then
    raise exception 'The receiving company already has a pending or approved receipt for this transfer' using errcode='23505';
  end if;
  select code into strict source_code from pras_private.companies where id=entry.company_id;
  perform public.budget_v2_pras_submit_treasury_receipt(p_company,p_receipt,p_account,p_on,entry.amount_sar,entry.record_number,source_code);
  update pras_private.treasury_receipts set intercompany_transfer_id=p_transfer
    where id=p_receipt and submitted_by=auth.uid() and status='pending_finance' and intercompany_transfer_id is null;
  if not found and not exists(select 1 from pras_private.treasury_receipts where id=p_receipt and intercompany_transfer_id=p_transfer) then
    raise exception 'The receipt could not be linked to this transfer' using errcode='22023';
  end if;
end;
$$;

create function public.budget_v2_pras_intercompany_transfers(p_company uuid,p_page integer)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare assigned text:=pras_private.transfer_role(p_company,false); actor uuid:=auth.uid();
begin
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid transfer page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.created_at desc,q.id desc) from (
    select t.id,t.created_at,t.record_number,t.status,t.amount_sar::text,t.purpose,t.executed_on,t.execution_reference,t.return_reason,
      src.code as source_company,dst.code as receiving_company,t.company_id=p_company as outgoing,r.status as receipt_status,
      t.company_id=p_company and t.status=case assigned when 'finance' then 'pending_finance'
        when 'executive_first' then 'pending_executive_first' when 'executive_second' then 'pending_executive_second' when 'treasury' then 'approved' end
        and actor is distinct from t.finance_by and actor is distinct from t.first_by and actor is distinct from t.second_by
        and (assigned='treasury' or actor<>t.created_by) as actionable,
      assigned='treasury' and t.destination_company_id=p_company and t.status='executed'
        and (r.status is null or r.status='returned') as can_receive
    from pras_private.treasury_transfers t join pras_private.companies src on src.id=t.company_id
    join pras_private.companies dst on dst.id=t.destination_company_id
    left join lateral (select x.status from pras_private.treasury_receipts x where x.intercompany_transfer_id=t.id
      order by x.submitted_at desc,x.id desc limit 1) r on true
    where t.company_id=p_company or (t.destination_company_id=p_company and t.status='executed' and assigned in ('finance','treasury'))
    order by t.created_at desc,t.id desc limit 26 offset p_page*25
  )q),'[]'::jsonb);
end;
$$;

revoke all on function public.budget_v2_pras_submit_intercompany_transfer(uuid,uuid,uuid,text,numeric,text),
  public.budget_v2_pras_receive_intercompany_transfer(uuid,uuid,uuid,uuid,date),
  public.budget_v2_pras_intercompany_transfers(uuid,integer) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_submit_intercompany_transfer(uuid,uuid,uuid,text,numeric,text),
  public.budget_v2_pras_receive_intercompany_transfer(uuid,uuid,uuid,uuid,date),
  public.budget_v2_pras_intercompany_transfers(uuid,integer) to authenticated;
CREATE OR REPLACE FUNCTION public.budget_v2_pras_act_transfer(p_company uuid, p_id uuid, p_action text, p_note text, p_on date)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
      where (id=entry.source_id or id=entry.destination_id) and company_id=p_company order by id for update;
    update pras_private.treasury_accounts set balance_sar=balance_sar-entry.amount_sar where id=entry.source_id
      and status='active' and balance_sar-minimum_sar-reserved_sar>=entry.amount_sar;
    if not found then raise exception 'The source account has insufficient available liquidity or is inactive' using errcode='22023'; end if;
    if entry.destination_company_id is null then
      update pras_private.treasury_accounts set balance_sar=balance_sar+entry.amount_sar where id=entry.destination_id and status='active';
      if not found then raise exception 'The destination account is inactive' using errcode='22023'; end if;
    end if;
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
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_treasury_statement(p_company uuid, p_account uuid, p_from date, p_to date, p_page integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
      select r.id,r.received_on as movement_on,r.decided_at as posted_at,case when r.intercompany_transfer_id is null then 'receipt' else 'transfer_in' end as kind,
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
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_reviewer_work(p_company uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare assigned text; actor uuid:=auth.uid();
begin
  select role_code into assigned from pras_private.beneficiary_review_roles where company_id=p_company and user_id=actor;
  perform pras_private.treasury_require_role(p_company,assigned,false);
  return jsonb_build_object(
    'payments',(select count(*) from pras_private.payment_request_submissions s join pras_private.payment_drafts d on d.id=s.draft_id
      where s.company_id=p_company and d.created_by<>actor and (
        (assigned='finance' and (s.status='pending_finance' or (s.status='pending_treasury' and s.treasury_account_id is null)))
        or (assigned='treasury' and s.status='pending_treasury' and s.treasury_account_id is not null and s.finance_by is distinct from actor)
        or (assigned='executive_first' and s.status='pending_executive' and s.finance_by is distinct from actor and s.treasury_by is distinct from actor)
        or (assigned='executive_second' and s.status='pending_executive_second' and s.finance_by is distinct from actor
          and s.treasury_by is distinct from actor and s.executive_first_by is distinct from actor)
      )),
    'execution',(select count(*) from pras_private.payment_request_submissions s join pras_private.payment_drafts d on d.id=s.draft_id
      where assigned='treasury' and s.company_id=p_company and s.status='approved'
        and pras_private.payment_execution_actor(actor,d.created_by,s)),
    'transfers',(select count(*) from pras_private.treasury_transfers t where t.company_id=p_company
      and t.status=case assigned when 'finance' then 'pending_finance' when 'executive_first' then 'pending_executive_first'
        when 'executive_second' then 'pending_executive_second' when 'treasury' then 'approved' end
      and (assigned='treasury' or t.created_by<>actor)
      and t.finance_by is distinct from actor and t.first_by is distinct from actor and t.second_by is distinct from actor),
    'fx_rates',(select count(*) from pras_private.fx_rate_quotes f where assigned='finance' and f.company_id=p_company
      and f.status='pending_finance' and f.submitted_by<>actor),
    'incoming_transfers',(select count(*) from pras_private.treasury_transfers t where assigned='treasury'
      and t.destination_company_id=p_company and t.status='executed' and not exists(select 1 from pras_private.treasury_receipts r
        where r.intercompany_transfer_id=t.id and r.status<>'returned')),
    'cash_receipts',(select count(*) from pras_private.treasury_receipts r join pras_private.treasury_accounts a on a.id=r.account_id
      where assigned='finance' and a.company_id=p_company and r.status='pending_finance' and r.submitted_by<>actor),
    'opening_balances',(select count(*) from pras_private.treasury_accounts a
      where assigned='finance' and a.company_id=p_company and a.status='pending_finance' and a.created_by<>actor),
    'beneficiaries',(select count(*) from pras_private.beneficiaries b where b.company_id=p_company and b.created_by<>actor
      and ((assigned='treasury' and b.status='pending_treasury') or
        (assigned='finance' and b.status='pending_finance' and b.treasury_verified_by is distinct from actor))),
    'bank_accounts',(select count(*) from pras_private.beneficiary_bank_accounts a join pras_private.beneficiaries b on b.id=a.beneficiary_id
      where b.company_id=p_company and a.status=pras_private.bank_stage(assigned) and a.created_by<>actor
        and a.treasury_by is distinct from actor and a.finance_by is distinct from actor)
  );
end;
$function$;
