create table pras_private.treasury_receipts (
  id uuid primary key,
  account_id uuid not null references pras_private.treasury_accounts(id),
  received_on date not null check (isfinite(received_on)),
  amount_sar numeric(14,2) not null check (amount_sar > 0 and amount_sar < 1000000000000),
  receipt_reference text not null check (length(btrim(receipt_reference)) between 1 and 120),
  payer text not null check (length(btrim(payer)) between 1 and 150),
  status text not null default 'pending_finance' check (status in ('pending_finance','approved','returned')),
  submitted_by uuid not null references budget_v2.members(user_id),
  submitted_at timestamptz not null default clock_timestamp(),
  decided_by uuid references budget_v2.members(user_id),
  decided_at timestamptz,
  decision_note text,
  check (decided_by is null or decided_by<>submitted_by),
  check ((status='pending_finance' and decided_by is null and decided_at is null and decision_note is null)
    or (status<>'pending_finance' and decided_by is not null and decided_at is not null)),
  check (status<>'returned' or coalesce(length(btrim(decision_note)),0)>0)
);
create unique index pras_receipt_reference_idx on pras_private.treasury_receipts(account_id,lower(receipt_reference))
  where status<>'returned';
create index pras_receipt_account_idx on pras_private.treasury_receipts(account_id,submitted_at desc,id desc);
alter table pras_private.treasury_receipts enable row level security;
revoke all on table pras_private.treasury_receipts from public,anon,authenticated;

create function public.budget_v2_pras_submit_treasury_receipt(
  p_company uuid,p_id uuid,p_account uuid,p_on date,p_amount numeric,p_reference text,p_payer text)
returns void
language plpgsql security definer
set search_path = ''
as $$
declare
  reference text := btrim(p_reference);
  payer_name text := btrim(p_payer);
begin
  perform pras_private.treasury_require_role(p_company,'treasury',true);
  if p_id is null or p_on is null or p_on not between date '1900-01-01' and (now() at time zone 'Asia/Riyadh')::date
    or p_amount is null or p_amount<=0 or p_amount>=1000000000000 or p_amount<>round(p_amount,2)
    or coalesce(length(reference),0) not between 1 and 120 or coalesce(length(payer_name),0) not between 1 and 150 then
    raise exception 'Enter a valid receipt date, SAR amount, payer and payment reference' using errcode='22023';
  end if;
  perform 1 from pras_private.treasury_accounts
    where id=p_account and company_id=p_company and status='active';
  if not found then raise exception 'Choose an active account for the selected company' using errcode='22023'; end if;

  insert into pras_private.treasury_receipts(id,account_id,received_on,amount_sar,receipt_reference,payer,submitted_by)
    values(p_id,p_account,p_on,p_amount,reference,payer_name,auth.uid())
    on conflict do nothing;
  if not found and not exists (
    select 1 from pras_private.treasury_receipts r
    where r.id=p_id and r.account_id=p_account and r.submitted_by=auth.uid()
      and (r.received_on,r.amount_sar,r.receipt_reference,r.payer)=(p_on,p_amount,reference,payer_name)
  ) then
    raise exception 'A receipt with this reference is already pending or approved for this account' using errcode='23505';
  end if;
end;
$$;

create function public.budget_v2_pras_decide_treasury_receipt(p_company uuid,p_id uuid,p_decision text,p_note text)
returns void
language plpgsql security definer
set search_path = ''
as $$
declare
  receipt pras_private.treasury_receipts;
  outcome text;
  note text := nullif(btrim(p_note),'');
begin
  perform pras_private.treasury_require_role(p_company,'finance',true);
  if p_decision is null or p_decision not in ('approve','return')
    or (p_decision='return' and note is null) or length(note)>500 then
    raise exception 'Choose a valid decision and provide a reason when returning a receipt' using errcode='22023';
  end if;
  outcome := case when p_decision='approve' then 'approved' else 'returned' end;
  select r.* into receipt from pras_private.treasury_receipts r
    join pras_private.treasury_accounts a on a.id=r.account_id
    where r.id=p_id and a.company_id=p_company for update of r;
  if not found or receipt.submitted_by=auth.uid() then
    raise exception 'An independent Finance approver is required for this receipt' using errcode='42501';
  end if;
  if receipt.status<>'pending_finance' then
    if receipt.status=outcome and receipt.decided_by=auth.uid() and receipt.decision_note is not distinct from note then return; end if;
    raise exception 'This receipt has already been reviewed' using errcode='22023';
  end if;
  if outcome='approved' then
    update pras_private.treasury_accounts set balance_sar=balance_sar+receipt.amount_sar
      where id=receipt.account_id and company_id=p_company and status='active';
    if not found then raise exception 'The receiving account must be active' using errcode='22023'; end if;
  end if;
  update pras_private.treasury_receipts set status=outcome,decided_by=auth.uid(),decided_at=clock_timestamp(),decision_note=note where id=p_id;
end;
$$;

create function public.budget_v2_pras_treasury_receipts(p_company uuid,p_page integer)
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
declare
  reviewer text;
begin
  select role_code into reviewer from pras_private.beneficiary_review_roles
    where company_id=p_company and user_id=auth.uid() and role_code in ('finance','treasury');
  perform pras_private.treasury_require_role(p_company,reviewer,false);
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid receipt page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.reviewed,q.submitted_at desc,q.id desc) from (
    select r.id,r.received_on,r.amount_sar::text as amount_sar,r.receipt_reference,r.payer,r.status,r.decided_at,
      r.status<>'pending_finance' as reviewed,r.submitted_at,r.decision_note,a.label as account_label,
      reviewer='finance' and r.status='pending_finance' and r.submitted_by<>auth.uid() as can_decide
    from pras_private.treasury_receipts r join pras_private.treasury_accounts a on a.id=r.account_id
    where a.company_id=p_company
    order by reviewed,r.submitted_at desc,r.id desc limit 26 offset p_page*25
  )q),'[]'::jsonb);
end;
$$;

revoke all on function public.budget_v2_pras_submit_treasury_receipt(uuid,uuid,uuid,date,numeric,text,text),
  public.budget_v2_pras_decide_treasury_receipt(uuid,uuid,text,text),public.budget_v2_pras_treasury_receipts(uuid,integer)
  from public,anon,authenticated;
grant execute on function public.budget_v2_pras_submit_treasury_receipt(uuid,uuid,uuid,date,numeric,text,text),
  public.budget_v2_pras_decide_treasury_receipt(uuid,uuid,text,text),public.budget_v2_pras_treasury_receipts(uuid,integer)
  to authenticated;
