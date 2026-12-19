begin;
alter table pras_private.treasury_accounts add column if not exists opening_on date;
alter table pras_private.treasury_accounts add column if not exists bank_name text, add column if not exists account_number text;
alter table pras_private.treasury_accounts drop constraint treasury_accounts_status_check;
alter table pras_private.treasury_accounts add constraint treasury_accounts_status_check check(status in ('defined','pending_finance','active','returned','rejected'));

CREATE OR REPLACE FUNCTION public.budget_v2_pras_central_opening_worklist()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 perform budget_v2.require_operations_identity();
 return coalesce((select jsonb_agg(jsonb_build_object('id',c.id,'name',c.name,
   'can_submit',access.cash_submit or access.bank_submit,'can_approve',access.approve,'accounts',coalesce((
     select jsonb_agg(jsonb_build_object('id',a.id,'label',a.label,'type',a.account_type,'status',a.status,'opening_on',a.opening_on,'bank_name',a.bank_name,'account_number',a.account_number,
       'opening_sar',case when a.status='pending_finance' and access.approve then a.opening_sar::text end,
       'minimum_sar',case when a.status='pending_finance' and access.approve then a.minimum_sar::text end,
       'evidence',case when a.status='pending_finance' and access.approve then a.evidence_reference end,
       'can_submit',(case a.account_type when 'bank' then access.bank_submit when 'cash' then access.cash_submit else false end) and (a.status in ('defined','rejected') or (a.status='returned' and a.created_by=auth.uid())),
       'return_reason',case when a.status='returned' and a.created_by=auth.uid() and (case a.account_type when 'bank' then access.bank_submit when 'cash' then access.cash_submit else false end) then a.decision_note end,
       'can_decide',access.approve and a.status='pending_finance' and a.created_by<>auth.uid()) order by a.account_type,a.label,a.id)
     from pras_private.treasury_accounts a where a.company_id=c.id and
        (((case a.account_type when 'bank' then access.bank_submit when 'cash' then access.cash_submit else false end) and (a.status in ('defined','rejected') or (a.status='returned' and a.created_by=auth.uid()))) or (access.approve and a.status='pending_finance'))
   ),'[]'::jsonb)) order by c.name,c.id)
 from pras_private.companies c
 cross join lateral (select pras_private.central_opening_role(c.id,'treasury',false) cash_submit,
   pras_private.central_opening_role(c.id,'bank',false) bank_submit,
   pras_private.central_opening_role(c.id,'finance',false) approve) access
 where access.cash_submit or access.bank_submit or access.approve),'[]'::jsonb);
end; $function$;
CREATE OR REPLACE FUNCTION public.budget_v2_pras_central_submit_opening(p_company uuid, p_id uuid, p_opening numeric, p_minimum numeric, p_evidence text, p_opening_on date, p_bank_name text, p_account_number text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare account pras_private.treasury_accounts%rowtype;
 company pras_private.companies%rowtype; account_limit integer;
 evidence text:=btrim(coalesce(p_evidence,''));
begin
 perform budget_v2.require_operations_identity();
 if not (pras_private.central_opening_role(p_company,'treasury',true) or pras_private.central_opening_role(p_company,'bank',true)) then
  raise exception 'A verified Bank Officer or Treasury Reviewer is required' using errcode='42501';
 end if;
 if p_opening_on is null or p_opening_on not between date '1900-01-01' and (now() at time zone 'Asia/Riyadh')::date then raise exception 'Enter the actual opening balance date' using errcode='22023'; end if;
 perform pras_private.require_open_fiscal_date(p_company,p_opening_on);
 if p_id is null or length(evidence) not between 1 and 150 or p_opening is null
   or not(p_opening>=0 and p_opening<1000000000000) or p_opening<>round(p_opening,2)
   or p_minimum is null or not(p_minimum>=0 and p_minimum<1000000000000) or p_minimum<>round(p_minimum,2) then
  raise exception 'Enter a valid opening balance, minimum balance, and evidence reference' using errcode='22023';
 end if;
 select * into company from pras_private.companies where id=p_company for update;
 select * into account from pras_private.treasury_accounts where id=p_id and company_id=p_company for update;
 if not found then raise exception 'Select an account defined for this company' using errcode='42501'; end if;
 if not coalesce(pras_private.central_opening_role(p_company,case account.account_type when 'bank' then 'bank' when 'cash' then 'treasury' end,true),false) then
  raise exception 'Bank Officer submits bank balances; Treasury Reviewer submits cash box balances' using errcode='42501';
 end if;
 if account.account_type='bank' and (length(btrim(coalesce(p_bank_name,''))) not between 1 and 120 or length(btrim(coalesce(p_account_number,''))) not between 1 and 100) then raise exception 'Enter the bank name and real account number' using errcode='22023'; end if;
 if account.status='pending_finance' and account.created_by=auth.uid()
  and (account.opening_sar,account.minimum_sar,account.evidence_reference,account.opening_on,coalesce(account.bank_name,''),coalesce(account.account_number,''))=(p_opening,p_minimum,evidence,p_opening_on,case when account.account_type='bank' then btrim(p_bank_name) else '' end,case when account.account_type='bank' then btrim(p_account_number) else '' end) then return; end if;
 if not (account.status in ('defined','rejected') or (account.status='returned' and account.created_by=auth.uid())) then raise exception 'This account no longer awaits its opening balance. Refresh the list.' using errcode='P0001'; end if;
 account_limit:=case account.account_type when 'bank' then company.bank_account_limit else company.cash_box_limit end;
 if account_limit is not null and (select count(*) from pras_private.treasury_accounts
   where company_id=p_company and account_type=account.account_type and status in ('pending_finance','active'))>=account_limit then
  raise exception 'The company has reached its limit for this Treasury account type' using errcode='22023';
 end if;
 update pras_private.treasury_accounts set opening_sar=p_opening,opening_on=p_opening_on,bank_name=case when account.account_type='bank' then btrim(p_bank_name) end,account_number=case when account.account_type='bank' then btrim(p_account_number) end,minimum_sar=p_minimum,evidence_reference=evidence,
  created_by=auth.uid(),status='pending_finance',definition_submission_id=p_id,finance_by=null,decision_note=null
  where id=p_id and company_id=p_company and (status in ('defined','rejected') or (status='returned' and created_by=auth.uid()));
 if not found then raise exception 'This account changed. Refresh the list.' using errcode='P0001'; end if;
 insert into pras_private.treasury_account_events(account_id,event,actor_id) values(p_id,'submitted',auth.uid());
end; $function$;
CREATE OR REPLACE FUNCTION public.budget_v2_pras_central_decide_opening(p_company uuid, p_id uuid, p_approve boolean, p_note text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare note text:=btrim(coalesce(p_note,''));
begin
 perform budget_v2.require_operations_identity();
 if not pras_private.central_opening_role(p_company,'finance',true) then
   raise exception 'Sign in as a verified Finance Manager with Final Approval for this company' using errcode='42501';
 end if;
 if p_approve and exists(select 1 from pras_private.treasury_accounts where id=p_id and company_id=p_company and status='pending_finance' and (opening_on is null or account_type='bank' and (bank_name is null or account_number is null))) then raise exception 'Opening Balance Date or bank identity is missing. Return to submitter to complete the actual details.' using errcode='22023'; end if;
 if p_approve then perform pras_private.require_open_fiscal_date(p_company,(select opening_on from pras_private.treasury_accounts where id=p_id and company_id=p_company)); end if;
 if p_approve is null or length(note)>1000 or (not p_approve and note='') then
  raise exception 'Enter a return reason, or approve the opening balance' using errcode='22023';
 end if;
 update pras_private.treasury_accounts set status=case when p_approve then 'active' else 'returned' end,
  balance_sar=case when p_approve then opening_sar else 0 end, finance_by=auth.uid(),decision_note=nullif(note,'')
 where id=p_id and company_id=p_company and status='pending_finance' and created_by<>auth.uid() and (not p_approve or opening_on is not null);
 if not found then raise exception 'An independent Finance Manager must review a pending account for this company' using errcode='42501'; end if;
 insert into pras_private.treasury_account_events(account_id,event,actor_id,note)
 values(p_id,case when p_approve then 'approved' else 'returned' end,auth.uid(),nullif(note,''));
end; $function$;
create or replace function public.budget_v2_pras_central_submit_opening(p_company uuid,p_id uuid,p_opening numeric,p_minimum numeric,p_evidence text)
returns void language plpgsql security definer set search_path='' as $$begin raise exception 'Opening Balance Date is required. Refresh PRAS.' using errcode='22023';end;$$;
revoke all on function public.budget_v2_pras_central_submit_opening(uuid,uuid,numeric,numeric,text,date,text,text) from public,anon;
grant execute on function public.budget_v2_pras_central_submit_opening(uuid,uuid,numeric,numeric,text,date,text,text) to authenticated;
create or replace function public.budget_v2_pras_central_reject_opening(p_company uuid,p_id uuid,p_note text)
returns void language plpgsql security definer set search_path='' as $$
declare a pras_private.treasury_accounts%rowtype;
begin
 perform budget_v2.require_operations_identity();
 if not pras_private.central_opening_role(p_company,'finance',true) then raise exception 'Independent Finance Manager required' using errcode='42501'; end if;
 if length(btrim(coalesce(p_note,''))) not between 1 and 1000 then raise exception 'Enter rejection reason' using errcode='22023'; end if;
 update pras_private.treasury_accounts set status='rejected',finance_by=auth.uid(),decision_note=btrim(p_note)
 where id=p_id and company_id=p_company and status='pending_finance' and created_by<>auth.uid()
 returning * into a;
 if not found then raise exception 'Pending opening balance is not available for independent rejection' using errcode='42501'; end if;
 insert into pras_private.treasury_account_events(account_id,event,actor_id,note) values (a.id,'rejected',auth.uid(),jsonb_build_object('reason',btrim(p_note),'opening_on',a.opening_on,'opening_sar',a.opening_sar,'minimum_sar',a.minimum_sar,'evidence',a.evidence_reference)::text);
end; $$;
revoke all on function public.budget_v2_pras_central_reject_opening(uuid,uuid,text) from public,anon;
grant execute on function public.budget_v2_pras_central_reject_opening(uuid,uuid,text) to authenticated;
create table if not exists pras_private.balance_adjustments (
 id uuid primary key, company_id uuid not null references pras_private.companies(id),account_id uuid not null references pras_private.treasury_accounts(id),
 balance_before numeric not null,target_sar numeric not null,delta_sar numeric generated always as (target_sar-balance_before) stored,
 evidence_on date not null,evidence_reference text not null,reason text not null,
 status text not null check(status in ('pending_finance','returned','accounting_queue','posted')),
 submitted_by uuid not null,created_at timestamptz not null default now(),decided_by uuid,decided_at timestamptz,decision_note text,approved_at timestamptz,
 posted_by uuid,posted_at timestamptz,accounting_reference text,
 check(target_sar<>balance_before),check(length(btrim(evidence_reference)) between 1 and 150),check(length(btrim(reason)) between 1 and 1000)
);
create unique index if not exists pras_one_pending_adjustment on pras_private.balance_adjustments(account_id) where status='pending_finance';
alter table pras_private.balance_adjustments enable row level security;
revoke all on pras_private.balance_adjustments from public,anon,authenticated;

create or replace function public.budget_v2_pras_balance_adjustment_workspace()
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
 perform pras_private.cash_funding_verified(false);
 return coalesce((select jsonb_agg(jsonb_build_object('id',c.id,'name',c.name,
 'can_bank',access.bank,'can_cash',access.cash,'can_finance',access.finance,'can_accounting',access.accounting,
 'accounts',coalesce((select jsonb_agg(jsonb_build_object('id',a.id,'label',a.label,'type',a.account_type,'balance',a.balance_sar::text,'opening_on',a.opening_on)
 order by a.account_type,a.label) from pras_private.treasury_accounts a where a.company_id=c.id and a.status='active'
 and (a.account_type='bank' and access.bank or a.account_type='cash' and access.cash)),'[]'::jsonb),
 'rows',coalesce((select jsonb_agg(to_jsonb(r) order by r.created_at desc,r.id) from (
   select a.id,t.label,a.balance_before::text,a.target_sar::text,a.delta_sar::text,a.evidence_on,a.evidence_reference,
    a.reason,a.status,a.created_at,a.decision_note,a.approved_at,a.accounting_reference,
    access.finance and a.status='pending_finance' and a.submitted_by<>auth.uid() as can_decide,
    access.accounting and a.status='accounting_queue' and a.decided_by<>auth.uid() as can_post
   from pras_private.balance_adjustments a join pras_private.treasury_accounts t on t.id=a.account_id
   where a.company_id=c.id and (access.finance or a.submitted_by=auth.uid() or access.accounting and a.status in ('accounting_queue','posted'))
   order by a.created_at desc,a.id limit 150
 )r),'[]'::jsonb)) order by c.name,c.id)
 from pras_private.companies c cross join lateral (
 select pras_private.central_opening_role(c.id,'bank',false) bank,
 pras_private.central_opening_role(c.id,'treasury',false) cash,
 pras_private.central_opening_role(c.id,'finance',false) finance,
 pras_private.cash_funding_actor_role(auth.uid(),c.id,'accounting') accounting
 ) access where access.bank or access.cash or access.finance or access.accounting),'[]'::jsonb);
end; $$;

create or replace function public.budget_v2_pras_balance_adjustment_submit(p_id uuid,p_company uuid,p_account uuid,p_expected numeric,p_target numeric,p_evidence_on date,p_reference text,p_reason text)
returns void language plpgsql security definer set search_path='' as $$
declare a pras_private.treasury_accounts%rowtype; existing pras_private.balance_adjustments%rowtype;
begin
 perform pras_private.cash_funding_verified(true);
 if p_id is null or p_target is null or p_expected is null or p_target<>round(p_target,2) or abs(p_target)>=1000000000000 or p_target=p_expected
 or p_evidence_on is null or p_evidence_on not between date '1900-01-01' and (now() at time zone 'Asia/Riyadh')::date
 or length(btrim(coalesce(p_reference,''))) not between 1 and 150 or length(btrim(coalesce(p_reason,''))) not between 1 and 1000
 then raise exception 'Enter a different verified balance, evidence date, reference, and reason' using errcode='22023'; end if;
 select * into a from pras_private.treasury_accounts where id=p_account and company_id=p_company and status='active' for update;
 if not found or not pras_private.central_opening_role(p_company,case a.account_type when 'bank' then 'bank' when 'cash' then 'treasury' end,true) then raise exception 'Select an authorized active account' using errcode='42501'; end if;
 if a.opening_on is null or p_evidence_on<a.opening_on then raise exception 'Evidence must be on or after the approved opening date' using errcode='22023'; end if;
 if a.account_type='cash' and p_target<0 then raise exception 'A cash box cannot be negative' using errcode='22023'; end if;
 select * into existing from pras_private.balance_adjustments where id=p_id;
 if found then
  if existing.submitted_by=auth.uid() and existing.company_id=p_company and existing.account_id=p_account and existing.balance_before=p_expected and existing.target_sar=p_target and existing.evidence_on=p_evidence_on and existing.evidence_reference=btrim(p_reference) and existing.reason=btrim(p_reason) then return; end if;
  raise exception 'Request ID already used' using errcode='23505';
 end if;
 if a.balance_sar<>p_expected then raise exception 'Balance changed. Refresh and reconcile again.' using errcode='40001'; end if;
 insert into pras_private.balance_adjustments(id,company_id,account_id,balance_before,target_sar,evidence_on,evidence_reference,reason,status,submitted_by)
 values(p_id,p_company,p_account,p_expected,p_target,p_evidence_on,btrim(p_reference),btrim(p_reason),'pending_finance',auth.uid());
end; $$;

create or replace function public.budget_v2_pras_balance_adjustment_decide(p_id uuid,p_company uuid,p_approve boolean,p_note text)
returns void language plpgsql security definer set search_path='' as $$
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
 perform pras_private.lock_fiscal_company(p_company);
 perform pras_private.require_open_fiscal_date(p_company,today);
 if exists(select 1 from pras_private.approver_limits l where l.company_id=p_company and l.user_id=auth.uid() and l.limit_sar is not null and abs(r.delta_sar)>l.limit_sar) then raise exception 'Adjustment exceeds your approval limit' using errcode='22023'; end if;
 select * into a from pras_private.treasury_accounts where id=r.account_id and company_id=p_company and status='active' for update;
 if not found or a.balance_sar<>r.balance_before then raise exception 'Balance changed since submission. Return for reconciliation.' using errcode='40001'; end if;
 update pras_private.treasury_accounts set balance_sar=r.target_sar where id=a.id;
 insert into pras_private.treasury_account_events(account_id,event,actor_id,note)
 values(a.id,'balance_adjustment',auth.uid(),'Adjustment '||r.id::text||' · '||r.evidence_reference);
 update pras_private.balance_adjustments set status='accounting_queue',decided_by=auth.uid(),decided_at=now(),decision_note=nullif(btrim(coalesce(p_note,'')),''),approved_at=now() where id=r.id;
end; $$;

create or replace function public.budget_v2_pras_balance_adjustment_post(p_id uuid,p_company uuid,p_reference text)
returns void language plpgsql security definer set search_path='' as $$
begin
 perform pras_private.cash_funding_verified(true);
 if not pras_private.cash_funding_actor_role(auth.uid(),p_company,'accounting') then raise exception 'Accountant required' using errcode='42501'; end if;
 if length(btrim(coalesce(p_reference,''))) not between 1 and 150 then raise exception 'External accounting reference required' using errcode='22023'; end if;
 update pras_private.balance_adjustments set status='posted',posted_by=auth.uid(),posted_at=now(),accounting_reference=btrim(p_reference)
 where id=p_id and company_id=p_company and status='accounting_queue' and decided_by<>auth.uid();
 if not found then raise exception 'Approved movement awaiting independent Accounting is required' using errcode='42501'; end if;
end; $$;
revoke all on function public.budget_v2_pras_balance_adjustment_workspace(),public.budget_v2_pras_balance_adjustment_submit(uuid,uuid,uuid,numeric,numeric,date,text,text),
public.budget_v2_pras_balance_adjustment_decide(uuid,uuid,boolean,text),public.budget_v2_pras_balance_adjustment_post(uuid,uuid,text) from public,anon;
grant execute on function public.budget_v2_pras_balance_adjustment_workspace(),public.budget_v2_pras_balance_adjustment_submit(uuid,uuid,uuid,numeric,numeric,date,text,text),
public.budget_v2_pras_balance_adjustment_decide(uuid,uuid,boolean,text),public.budget_v2_pras_balance_adjustment_post(uuid,uuid,text) to authenticated;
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
      select a.id,(a.approved_at at time zone 'Asia/Riyadh')::date,a.approved_at,'adjustment',a.evidence_reference,a.delta_sar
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
commit;