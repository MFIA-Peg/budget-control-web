begin;
alter table pras_private.balance_adjustments add column if not exists adjustment_on date;
-- Existing approved records retain their original approval-date effect. Pending legacy requests must be returned.
create or replace function pras_private.require_adjustment_date(p_company uuid,p_opening date,p_day date)
returns void language plpgsql set search_path='' as $$
begin
 if p_day is null or p_opening is null or p_day<p_opening or p_day>(now() at time zone 'Asia/Riyadh')::date then
  raise exception 'Adjustment Date must be on or after opening and not in the future' using errcode='22023';end if;
 perform pras_private.lock_fiscal_company(p_company);
 perform pras_private.require_open_fiscal_date(p_company,p_day);
 if exists(select 1 from pras_private.fiscal_closures c where c.company_id=p_company and c.closed
  and (c.fiscal_year>extract(year from p_day) or (c.fiscal_year=extract(year from p_day) and (c.fiscal_month=0 or c.fiscal_month>=extract(month from p_day))))) then
  raise exception 'Adjustment would change a closed fiscal period' using errcode='22023';end if;
end; $$;
create or replace function pras_private.adjustment_balance_at(p_company uuid,p_account uuid,p_day date)
returns numeric language plpgsql stable set search_path='' as $$
declare acct pras_private.treasury_accounts%rowtype; total numeric; historical numeric; invalid_dates bigint;
begin
 select * into acct from pras_private.treasury_accounts where id=p_account and company_id=p_company and status='active';
 if not found then raise exception 'Active account required' using errcode='22023';end if;
 with posted as (
      select r.id,r.received_on as movement_on,r.decided_at as posted_at,case when r.intercompany_transfer_id is null then 'receipt' else 'transfer_in' end as kind,
        r.receipt_reference as reference,r.amount_sar as amount
      from pras_private.treasury_receipts r where r.account_id=p_account and r.status='approved'
      union all
      select p.draft_id,p.executed_on,p.recorded_at,'payment',p.payment_reference,-p.amount_sar
      from pras_private.payment_executions p where p.account_id=p_account
      union all
      select w.draft_id,w.paid_on,ev.created_at,'payroll',
        null::text,
        -r.total_sar
      from pras_private.native_payroll_processing w join pras_private.native_payroll_reviews r
        on r.draft_id=w.draft_id and r.attempt=w.attempt
      join pras_private.native_payroll_processing_events ev on ev.draft_id=w.draft_id and ev.stage='paid'
      where w.account_id=p_account and w.company_id=p_company and w.stage in ('paid','posted')
      union all
      select t.id,t.executed_on,e.recorded_at,case when t.destination_id=p_account then 'transfer_in' else 'transfer_out' end,
        t.execution_reference,case when t.destination_id=p_account then t.amount_sar else -t.amount_sar end
      from pras_private.treasury_transfers t join pras_private.treasury_transfer_events e on e.transfer_id=t.id and e.stage='approved' and e.action='execute'
      where t.status='executed' and (t.source_id=p_account or t.destination_id=p_account)
      union all
      select f.id,(f.posted_at at time zone 'Asia/Riyadh')::date,f.posted_at,
        case when f.route='outside_receipt' then 'receipt' when f.destination_id=p_account then 'transfer_in' else 'transfer_out' end,
        coalesce(f.proof_reference,f.bank_reference,f.reference),
        case when f.destination_id=p_account then f.amount_sar else -f.amount_sar end
      from pras_private.cash_funding_requests f
      where f.company_id=p_company and f.posted_at is not null and (f.source_id=p_account or f.destination_id=p_account)
      union all
      select a.id,coalesce(a.adjustment_on,(a.approved_at at time zone 'Asia/Riyadh')::date),a.approved_at,'adjustment',a.evidence_reference,a.delta_sar
      from pras_private.balance_adjustments a where a.account_id=p_account and a.company_id=p_company and a.approved_at is not null
 )
 select acct.opening_sar+coalesce(sum(amount),0),acct.opening_sar+coalesce(sum(amount) filter(where movement_on<=p_day),0),count(*) filter(where movement_on is null or movement_on<acct.opening_on)
 into total,historical,invalid_dates from posted;
 if total<>acct.balance_sar or invalid_dates<>0 then raise exception 'Ledger does not reconcile to current balance. Investigate before adjusting.' using errcode='40001';end if;
 return historical;
end; $$;
revoke all on function pras_private.adjustment_balance_at(uuid,uuid,date),pras_private.require_adjustment_date(uuid,date,date) from public,anon,authenticated;
create or replace function public.budget_v2_pras_balance_adjustment_quote(p_company uuid,p_account uuid,p_adjustment_on date)
returns jsonb language plpgsql security definer set search_path='' as $$
declare a pras_private.treasury_accounts%rowtype;
begin
 perform pras_private.cash_funding_verified(false);
 if not pras_private.central_opening_role(p_company,'treasury',false) then raise exception 'Treasury Reviewer required' using errcode='42501';end if;
 select * into a from pras_private.treasury_accounts where id=p_account and company_id=p_company and status='active';
 if not found then raise exception 'Authorized active account required' using errcode='42501';end if;
 perform pras_private.require_adjustment_date(p_company,a.opening_on,p_adjustment_on);
 return jsonb_build_object('balance',pras_private.adjustment_balance_at(p_company,p_account,p_adjustment_on)::text,'current_balance',a.balance_sar::text);
end; $$;
revoke all on function public.budget_v2_pras_balance_adjustment_quote(uuid,uuid,date) from public,anon;
grant execute on function public.budget_v2_pras_balance_adjustment_quote(uuid,uuid,date) to authenticated;
CREATE OR REPLACE FUNCTION public.budget_v2_pras_balance_adjustment_submit(p_id uuid, p_company uuid, p_account uuid, p_expected numeric, p_target numeric, p_evidence_on date, p_reference text, p_reason text, p_files jsonb, p_adjustment_on date)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare a pras_private.treasury_accounts%rowtype; existing pras_private.balance_adjustments%rowtype; f jsonb; file_bytes bytea; total integer:=0; slot_number integer:=0; decoded jsonb:='[]'::jsonb;
begin
 perform pras_private.cash_funding_verified(true);
 if jsonb_typeof(p_files) is distinct from 'array' or jsonb_array_length(p_files) not between 1 and 3 then raise exception 'Attach one to three supporting documents' using errcode='22023';end if;
 for f in select value from jsonb_array_elements(p_files) loop
  if jsonb_typeof(f)<>'object' or length(coalesce(f->>'name','')) not between 1 and 120 or (f->>'name') ~ '[[:cntrl:]/\\\\]' or coalesce(f->>'mime','') not in ('application/pdf','image/png','image/jpeg') or length(coalesce(f->>'content','')) not between 1 and 2796210 then raise exception 'Invalid supporting document' using errcode='22023';end if;
  begin file_bytes:=decode(f->>'content','base64');exception when others then raise exception 'Invalid attachment encoding' using errcode='22023';end;
  if octet_length(file_bytes) not between 1 and 2097152 or not (case f->>'mime' when 'application/pdf' then substring(file_bytes from 1 for 5)=decode('255044462d','hex') when 'image/png' then substring(file_bytes from 1 for 8)=decode('89504e470d0a1a0a','hex') when 'image/jpeg' then substring(file_bytes from 1 for 3)=decode('ffd8ff','hex') else false end) then raise exception 'Invalid document type or size' using errcode='22023';end if;
  total:=total+octet_length(file_bytes);if total>5242880 then raise exception 'Total evidence size must not exceed 5 MB' using errcode='22023';end if;
  decoded:=decoded||jsonb_build_array(jsonb_build_object('name',f->>'name','mime',f->>'mime','hex',encode(file_bytes,'hex')));
 end loop;
 if p_id is null or p_target is null or p_expected is null or p_target<>round(p_target,2) or abs(p_target)>=1000000000000 or p_target=p_expected
 or p_evidence_on is null or p_evidence_on not between date '1900-01-01' and (now() at time zone 'Asia/Riyadh')::date
 or length(btrim(coalesce(p_reference,''))) not between 1 and 150 or length(btrim(coalesce(p_reason,''))) not between 1 and 1000
 then raise exception 'Enter a different verified balance, evidence date, reference, and reason' using errcode='22023'; end if;
 perform pras_private.lock_fiscal_company(p_company);
 select * into a from pras_private.treasury_accounts where id=p_account and company_id=p_company and status='active' for update;
 if not found or not pras_private.central_opening_role(p_company,'treasury',true) then raise exception 'Verified Treasury Reviewer with Add is required to adjust an active account' using errcode='42501'; end if;
 perform pras_private.require_adjustment_date(p_company,a.opening_on,p_adjustment_on);
 if a.opening_on is null or p_evidence_on<a.opening_on then raise exception 'Evidence must be on or after the approved opening date' using errcode='22023'; end if;
 if a.account_type='cash' and p_target<0 then raise exception 'A cash box cannot be negative' using errcode='22023'; end if;
 select * into existing from pras_private.balance_adjustments where id=p_id;
 if found then
  if existing.submitted_by=auth.uid() and existing.company_id=p_company and existing.account_id=p_account and existing.balance_before=p_expected and existing.target_sar=p_target and existing.adjustment_on=p_adjustment_on and existing.evidence_on=p_evidence_on and existing.evidence_reference=btrim(p_reference) and existing.reason=btrim(p_reason) and (select coalesce(jsonb_agg(jsonb_build_object('name',e.file_name,'mime',e.mime_type,'hex',encode(e.contents,'hex')) order by e.slot),'[]'::jsonb) from pras_private.balance_adjustment_evidence e where e.adjustment_id=p_id)=decoded then return; end if;
  raise exception 'Request ID already used' using errcode='23505';
 end if;
 if pras_private.adjustment_balance_at(p_company,a.id,p_adjustment_on)<>p_expected then raise exception 'Balance changed. Refresh and reconcile again.' using errcode='40001'; end if;
 insert into pras_private.balance_adjustments(id,company_id,account_id,balance_before,target_sar,adjustment_on,evidence_on,evidence_reference,reason,status,submitted_by)
 values(p_id,p_company,p_account,p_expected,p_target,p_adjustment_on,p_evidence_on,btrim(p_reference),btrim(p_reason),'pending_finance',auth.uid());
 for f in select value from jsonb_array_elements(decoded) loop
 slot_number:=slot_number+1;insert into pras_private.balance_adjustment_evidence(adjustment_id,slot,file_name,mime_type,contents) values(p_id,slot_number,f->>'name',f->>'mime',decode(f->>'hex','hex'));
 end loop;
end; $function$;
CREATE OR REPLACE FUNCTION public.budget_v2_pras_balance_adjustment_decide(p_id uuid, p_company uuid, p_approve boolean, p_note text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare a pras_private.treasury_accounts%rowtype; r pras_private.balance_adjustments%rowtype; today date:=(now() at time zone 'Asia/Riyadh')::date;
begin
 perform pras_private.cash_funding_verified(true);
 if p_approve is null or not pras_private.central_opening_role(p_company,'finance',true) then raise exception 'Independent Finance Manager approval required' using errcode='42501'; end if;
 if length(btrim(coalesce(p_note,'')))>1000 or (not p_approve and length(btrim(coalesce(p_note,'')))=0) then raise exception 'Enter a return reason' using errcode='22023'; end if;
 select * into r from pras_private.balance_adjustments where id=p_id and company_id=p_company for update;
 if not found or r.submitted_by=auth.uid() or r.status<>'pending_finance' then raise exception 'An independent Finance Manager must review this pending adjustment' using errcode='42501'; end if;
 if not p_approve then
  update pras_private.balance_adjustments set status='returned',decided_by=auth.uid(),decided_at=now(),decision_note=btrim(p_note) where id=p_id;
  return;
 end if;
 if not exists(select 1 from pras_private.balance_adjustment_evidence where adjustment_id=r.id) then raise exception 'Supporting document missing. Return the adjustment for attachment.' using errcode='22023';end if;
 perform pras_private.lock_fiscal_company(p_company);
 if r.adjustment_on is null then raise exception 'Return this legacy adjustment and resubmit with Adjustment Date' using errcode='22023';end if;
 if exists(select 1 from pras_private.approver_limits l where l.company_id=p_company and l.user_id=auth.uid() and l.limit_sar is not null and abs(r.delta_sar)>l.limit_sar) then raise exception 'Adjustment exceeds your approval limit' using errcode='22023'; end if;
 select * into a from pras_private.treasury_accounts where id=r.account_id and company_id=p_company and status='active' for update;
 if not found then raise exception 'Active account required' using errcode='22023';end if;
 perform pras_private.require_adjustment_date(p_company,a.opening_on,r.adjustment_on);
 if pras_private.adjustment_balance_at(p_company,a.id,r.adjustment_on)<>r.balance_before then raise exception 'Balance changed since submission. Return for reconciliation.' using errcode='40001'; end if;
 if a.account_type='cash' and a.balance_sar+r.delta_sar<0 then raise exception 'Adjustment would make the current cash box negative' using errcode='22023';end if;
 update pras_private.treasury_accounts set balance_sar=balance_sar+r.delta_sar where id=a.id;
 insert into pras_private.treasury_account_events(account_id,event,actor_id,note)
 values(a.id,'balance_adjustment',auth.uid(),'Adjustment '||r.id::text||' · '||r.evidence_reference);
 update pras_private.balance_adjustments set status='accounting_queue',decided_by=auth.uid(),decided_at=now(),decision_note=nullif(btrim(coalesce(p_note,'')),''),approved_at=now() where id=r.id;
end; $function$;
CREATE OR REPLACE FUNCTION public.budget_v2_pras_balance_adjustment_workspace()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 perform pras_private.cash_funding_verified(false);
 return coalesce((select jsonb_agg(jsonb_build_object('id',c.id,'name',c.name,
 'can_bank',access.bank,'can_cash',access.cash,'can_finance',access.finance,'can_accounting',access.accounting,
 'accounts',coalesce((select jsonb_agg(jsonb_build_object('id',a.id,'label',a.label,'type',a.account_type,'balance',a.balance_sar::text,'opening_on',a.opening_on)
 order by a.account_type,a.label) from pras_private.treasury_accounts a where a.company_id=c.id and a.status='active'
 and access.cash),'[]'::jsonb),
 'rows',coalesce((select jsonb_agg(to_jsonb(r) order by r.created_at desc,r.id) from (
   select a.id,t.label,a.balance_before::text,a.target_sar::text,a.delta_sar::text,a.adjustment_on,a.evidence_on,a.evidence_reference,
    a.reason,a.status,a.created_at,a.decision_note,a.approved_at,a.accounting_reference,(select count(*) from pras_private.balance_adjustment_evidence e where e.adjustment_id=a.id) as attachment_count,
    access.finance and a.status='pending_finance' and a.submitted_by<>auth.uid() as can_decide,
    access.accounting and a.status='accounting_queue' and a.decided_by<>auth.uid() as can_post
   from pras_private.balance_adjustments a join pras_private.treasury_accounts t on t.id=a.account_id
   where a.company_id=c.id and (access.finance or a.submitted_by=auth.uid() or access.accounting and a.status in ('accounting_queue','posted'))
   order by a.created_at desc,a.id limit 150
 )r),'[]'::jsonb)) order by c.name,c.id)
 from pras_private.companies c cross join lateral (
 select false bank,
 pras_private.central_opening_role(c.id,'treasury',false) cash,
 pras_private.central_opening_role(c.id,'finance',false) finance,
 pras_private.cash_funding_actor_role(auth.uid(),c.id,'accounting') accounting
 ) access where access.bank or access.cash or access.finance or access.accounting),'[]'::jsonb);
end; $function$;
CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pras_treasury_statement(p_company uuid, p_account uuid, p_from date, p_to date, p_page integer)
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
    where company_id=p_company and user_id=auth.uid() and role_code in ('finance','treasury','accounting');
  perform pras_private.treasury_require_role(p_company,reviewer,false);
  if p_page is null or p_page not between 0 and 100000 or p_from>p_to
    or p_from not between date '1900-01-01' and date '9999-12-31'
    or p_to not between date '1900-01-01' and date '9999-12-31' then
    raise exception 'Invalid Treasury statement filters' using errcode='22023';
  end if;
  select * into account from pras_private.treasury_accounts
    where id=p_account and company_id=p_company and status='active';
  if not found then raise exception 'The Treasury account is unavailable for this company' using errcode='42501'; end if;
  if account.opening_on is not null and p_to is not null and p_to<account.opening_on then raise exception 'Statement date precedes the opening balance date' using errcode='22023'; end if;
  if account.opening_on is not null then p_from:=greatest(coalesce(p_from,account.opening_on),account.opening_on); end if;
  return (
    with posted as (
      select r.id,r.received_on as movement_on,r.decided_at as posted_at,case when r.intercompany_transfer_id is null then 'receipt' else 'transfer_in' end as kind,
        r.receipt_reference as reference,r.amount_sar as amount
      from pras_private.treasury_receipts r where r.account_id=account.id and r.status='approved'
      union all
      select p.draft_id,p.executed_on,p.recorded_at,'payment',p.payment_reference,-p.amount_sar
      from pras_private.payment_executions p where p.account_id=account.id
      union all
      select w.draft_id,w.paid_on,ev.created_at,'payroll',
        case when pras_private.native_payroll_full_scope(w.draft_id,w.attempt,auth.uid(),'finance/approve')
          or pras_private.native_payroll_full_scope(w.draft_id,w.attempt,auth.uid(),'bank/proof')
          or pras_private.native_payroll_full_scope(w.draft_id,w.attempt,auth.uid(),'accounting/post')
          then w.bank_reference else 'Payroll payment' end,
        -r.total_sar
      from pras_private.native_payroll_processing w join pras_private.native_payroll_reviews r
        on r.draft_id=w.draft_id and r.attempt=w.attempt
      join pras_private.native_payroll_processing_events ev on ev.draft_id=w.draft_id and ev.stage='paid'
      where w.account_id=account.id and w.company_id=p_company and w.stage in ('paid','posted')
      union all
      select t.id,t.executed_on,e.recorded_at,case when t.destination_id=account.id then 'transfer_in' else 'transfer_out' end,
        t.execution_reference,case when t.destination_id=account.id then t.amount_sar else -t.amount_sar end
      from pras_private.treasury_transfers t join pras_private.treasury_transfer_events e on e.transfer_id=t.id and e.stage='approved' and e.action='execute'
      where t.status='executed' and (t.source_id=account.id or t.destination_id=account.id)
      union all
      select f.id,(f.posted_at at time zone 'Asia/Riyadh')::date,f.posted_at,
        case when f.route='outside_receipt' then 'receipt' when f.destination_id=account.id then 'transfer_in' else 'transfer_out' end,
        coalesce(f.proof_reference,f.bank_reference,f.reference),
        case when f.destination_id=account.id then f.amount_sar else -f.amount_sar end
      from pras_private.cash_funding_requests f
      where f.company_id=p_company and f.posted_at is not null and (f.source_id=account.id or f.destination_id=account.id)
      union all
      select a.id,coalesce(a.adjustment_on,(a.approved_at at time zone 'Asia/Riyadh')::date),a.approved_at,'adjustment',a.evidence_reference,a.delta_sar
      from pras_private.balance_adjustments a where a.account_id=account.id and a.company_id=p_company and a.approved_at is not null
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
        coalesce(sum(-amount) filter (where kind in ('payment','payroll')),0) as payments,
        coalesce(sum(amount) filter (where kind='transfer_in'),0) as transfers_in,
        coalesce(sum(-amount) filter (where kind='transfer_out'),0) as transfers_out,coalesce(sum(amount) filter(where kind='adjustment'),0) as adjustments from period
    ),
    page as (
      select * from period order by movement_on,posted_at,kind,id limit 26 offset p_page*25
    )
    select jsonb_build_object(
      'account_label',account.label,'opening_on',account.opening_on,'effective_from',p_from,
      'opening_sar',opening.amount::text,
      'receipts_sar',period_totals.receipts::text,
      'payments_sar',period_totals.payments::text,
      'transfers_in_sar',period_totals.transfers_in::text,
      'transfers_out_sar',period_totals.transfers_out::text,
      'adjustments_sar',period_totals.adjustments::text,'closing_sar',(opening.amount+period_totals.receipts-period_totals.payments+period_totals.transfers_in-period_totals.transfers_out+period_totals.adjustments)::text,
      'current_balance_sar',account.balance_sar::text,
      'reserved_sar',account.reserved_sar::text,
      'minimum_sar',account.minimum_sar::text,
      'available_sar',greatest(account.balance_sar+pras_private.overdraft_limit(account.id,(now() at time zone 'Asia/Riyadh')::date)-account.minimum_sar-account.reserved_sar,0)::text,
      'overdraft_limit_sar',pras_private.overdraft_limit(account.id,(now() at time zone 'Asia/Riyadh')::date)::text,'overdraft_used_sar',greatest(-account.balance_sar,0)::text,
      'items',coalesce((select jsonb_agg(jsonb_build_object(
        'movement_on',p.movement_on,'kind',p.kind,'reference',p.reference,
        'amount_sar',(case when p.kind='adjustment' then p.amount else abs(p.amount) end)::text,'balance_sar',p.balance::text
      ) order by p.movement_on,p.posted_at,p.kind,p.id) from page p),'[]'::jsonb)
    ) from opening cross join period_totals
  );
end;
$function$;
create or replace function public.budget_v2_pras_balance_adjustment_submit(p_id uuid,p_company uuid,p_account uuid,p_expected numeric,p_target numeric,p_evidence_on date,p_reference text,p_reason text,p_files jsonb) returns void language plpgsql security definer set search_path='' as $$begin raise exception 'Adjustment Date required. Refresh PRAS.' using errcode='22023';end;$$;
revoke all on function public.budget_v2_pras_balance_adjustment_submit(uuid,uuid,uuid,numeric,numeric,date,text,text,jsonb,date) from public,anon;
grant execute on function public.budget_v2_pras_balance_adjustment_submit(uuid,uuid,uuid,numeric,numeric,date,text,text,jsonb,date) to authenticated;
commit;