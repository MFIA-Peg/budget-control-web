-- Power Energy bank payments: a single final executive approval at the bank.
-- No automatic changes to existing company settings, legacy requests, or historical approvals.
alter table pras_private.companies add column single_external_bank_executive boolean not null default false,
  add constraint pras_company_single_external_executive check (not single_external_bank_executive or (code='PEG' and not executive_approval_enabled));
alter table pras_private.payment_approval_policy_events add column single_external_bank_executive boolean not null default false;
alter table pras_private.payment_request_submissions add column single_external_bank_executive boolean not null default false;

create function public.budget_v2_pras_payment_approval_mode(p_company uuid)
returns text language plpgsql stable security definer set search_path='' as $$
declare current_mode text;
begin
  perform pras_private.require_admin();
  select case when single_external_bank_executive then 'external_one'
    when executive_approval_enabled then 'executive' else 'finance' end into current_mode
  from pras_private.companies where id=p_company;
  if not found then raise exception 'Select an available company' using errcode='22023'; end if;
  return current_mode;
end;
$$;

create function public.budget_v2_pras_set_payment_approval_mode(p_company uuid,p_mode text,p_expected text)
returns boolean language plpgsql security definer set search_path='' as $$
declare previous text; company_code text;
begin
  perform pras_private.require_admin();
  if not pras_private.recent_review_totp() then
    raise exception 'Sign in again before updating the company approval workflow' using errcode='42501';
  end if;
  if p_mode is null or p_expected is null or p_mode not in ('finance','executive','external_one') then
    raise exception 'Choose an approval workflow' using errcode='22023';
  end if;
  select code,case when single_external_bank_executive then 'external_one'
    when executive_approval_enabled then 'executive' else 'finance' end into company_code,previous
    from pras_private.companies where id=p_company for update;
  if not found then raise exception 'Select an available company' using errcode='22023'; end if;
  if p_mode='external_one' and company_code<>'PEG' then
    raise exception 'This external bank workflow is only available for Power Energy Gulf Company' using errcode='22023';
  end if;
  if previous=p_mode and exists(select 1 from pras_private.payment_approval_policy_events where company_id=p_company) then
    return false;
  end if;
  if previous<>p_expected then raise exception 'This workflow was changed. Refresh the company settings.' using errcode='P0001'; end if;
  update pras_private.companies set executive_approval_enabled=(p_mode='executive'),
    single_external_bank_executive=(p_mode='external_one') where id=p_company;
  insert into pras_private.payment_approval_policy_events(company_id,executive_approval_enabled,single_external_bank_executive,actor_id)
    values(p_company,p_mode='executive',p_mode='external_one',auth.uid());
  return true;
end;
$$;
revoke all on function public.budget_v2_pras_payment_approval_mode(uuid),
  public.budget_v2_pras_set_payment_approval_mode(uuid,text,text) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_payment_approval_mode(uuid),
  public.budget_v2_pras_set_payment_approval_mode(uuid,text,text) to authenticated;

create or replace function public.budget_v2_pras_set_payment_approval_policy(p_company uuid,p_enabled boolean,p_expected boolean)
returns boolean
language plpgsql security definer
set search_path = ''
as $$
declare
  previous boolean;
  external_mode boolean;
begin
  perform pras_private.require_admin();
  if not pras_private.recent_review_totp() then
    raise exception 'Verify your authenticator before updating the company approval workflow' using errcode='42501';
  end if;
  if p_enabled is null or p_expected is null then raise exception 'Choose an approval workflow' using errcode='22023'; end if;
  select executive_approval_enabled,single_external_bank_executive into previous,external_mode from pras_private.companies where id=p_company for update;
  if not found then raise exception 'Select an available company' using errcode='22023'; end if;
  if external_mode then
    raise exception 'Refresh the page to manage the external bank approval policy' using errcode='P0001';
  end if;
  if previous=p_enabled then return false; end if;
  if previous is distinct from p_expected then
    raise exception 'This workflow was changed. Refresh the company settings.' using errcode='P0001';
  end if;
  update pras_private.companies set executive_approval_enabled=p_enabled where id=p_company;
  insert into pras_private.payment_approval_policy_events(company_id,executive_approval_enabled,actor_id)
  values(p_company,p_enabled,auth.uid());
  return true;
end;
$$;

CREATE OR REPLACE FUNCTION pras_private.require_payment_funding()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
begin
  if new.status='pending_treasury' and old.status is distinct from new.status then
    if new.treasury_account_id is null then
      raise exception 'Select an approved paying bank or cash box before routing to Treasury' using errcode='22023';
    end if;
    select (new.manager_id is null and executive_approval_enabled) or exists(select 1 from pras_private.payment_drafts d
      where d.id=new.draft_id and d.third_party_original_id is not null) into strict new.executive_approval_required
    from pras_private.companies where id=new.company_id for share;
    -- Third-party payments retain their separately mandated dual approval.
    select co.single_external_bank_executive and coalesce(d.payment_method='bank_transfer',false)
      and d.third_party_original_id is null into strict new.single_external_bank_executive
      from pras_private.companies co join pras_private.payment_drafts d on d.id=new.draft_id
      where co.id=new.company_id;
    if new.single_external_bank_executive then new.executive_approval_required := false; end if;
  end if;
  return new;
end;
$function$;


CREATE OR REPLACE FUNCTION public.budget_v2_pras_payment_execution_stage_queue(p_company uuid, p_page integer, p_stage text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform pras_private.treasury_require_role(p_company,'treasury',false);
  if p_stage is null or p_stage not in ('treasury','proof') or p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.paid,q.submitted_at,q.id) from (
    select d.id,d.version,(select b.name from pras_private.beneficiaries b where b.id=d.third_party_original_id) as third_party_original,
      d.third_party_reason,(select filename from pras_private.payment_documents where id=d.third_party_document_id) as third_party_authorization,d.purpose,coalesce(e.amount_sar,s.fx_total_sar,d.amount)::text as amount_sar,d.currency,d.amount::text as original_amount,s.fx_estimated_fee::text,s.fx_rate_tol::text,s.fx_fee_tol::text,q.sar_per_unit::text as approved_rate,e.actual_fx_rate::text,e.actual_fx_fee::text,s.reference,s.submitted_at,s.scheduled_payment_on,s.treasury_handoff_reference,s.treasury_handoff_at,s.bank_confirmed_at,d.payment_method,s.single_external_bank_executive,
      s.status='paid' as paid,e.executed_on,e.record_number,e.payment_reference,
      b.name as beneficiary,a.label as funding_account,s.movement_type,bank.last_four as beneficiary_last_four,
      greatest(coalesce(s.fx_total_sar,d.amount)-greatest(a.balance_sar+pras_private.overdraft_limit(a.id,(now() at time zone 'Asia/Riyadh')::date)-a.minimum_sar-a.reserved_sar+s.covered_liquidity_sar,0),0)::text as shortfall_sar,
      pras_private.payment_execution_actor(auth.uid(),d.created_by,s) as actionable,
      pras_private.functional_draft_allowed(d.id,'review','new') as can_approve,
      pras_private.functional_draft_allowed(d.id,'review','edit') as can_return,
      (b.payment_hold or b.status is distinct from 'approved' or coalesce(b.document_expiry < (now() at time zone 'Asia/Riyadh')::date,false)
       or a.status is distinct from 'active' or (d.payment_method='bank_transfer' and bank.status is distinct from 'approved')) as destination_blocked,b.payment_hold as beneficiary_on_hold
    from pras_private.payment_request_submissions s
    join pras_private.payment_drafts d on d.id=s.draft_id
    join pras_private.beneficiaries b on b.id=d.beneficiary_id
    join pras_private.treasury_accounts a on a.id=s.treasury_account_id
    left join pras_private.beneficiary_bank_accounts bank on bank.id=d.bank_account_id
    left join pras_private.payment_executions e on e.draft_id=d.id
    left join pras_private.fx_rate_quotes q on q.id=s.fx_quote_id
    where s.company_id=p_company and (s.bank_operator_id is null or s.bank_operator_id=auth.uid()) and pras_private.functional_draft_allowed(d.id,'review') and s.status in ('approved','paid')
    and ((p_stage='treasury' and s.status='approved' and s.treasury_handoff_at is null)
      or (p_stage='proof' and (s.status='approved' and (s.treasury_handoff_at is not null
        and (d.payment_method='cash' or s.bank_confirmed_at is not null)))))
    order by s.status='paid',s.submitted_at,d.id limit 26 offset 25*p_page
  )q),'[]'::jsonb);
end;
$function$;


-- Each recorded payment has at most one evidence record. Treasury attests to evidence
-- seen at the bank; this application does not itself issue a bank approval.
create table pras_private.payment_external_executive_evidence (
  draft_id uuid primary key references pras_private.payment_request_submissions(draft_id),
  bank_approval_reference text not null,
  recorded_by uuid not null,
  submission_version integer not null,
  recorded_at timestamptz not null default clock_timestamp(),
  constraint pras_external_approval_reference_valid check (
    length(btrim(bank_approval_reference)) between 1 and 120 and bank_approval_reference !~ '[[:cntrl:]]')
);
alter table pras_private.payment_external_executive_evidence enable row level security;
revoke all on table pras_private.payment_external_executive_evidence from public,anon,authenticated;

create function pras_private.require_external_executive_evidence()
returns trigger language plpgsql set search_path='' as $$
begin
  if exists(select 1 from pras_private.payment_request_submissions s
      where s.draft_id=new.draft_id and s.single_external_bank_executive)
    and not exists(select 1 from pras_private.payment_external_executive_evidence e
      join pras_private.payment_drafts d on d.id=e.draft_id where e.draft_id=new.draft_id
      and e.recorded_by=new.recorded_by and e.submission_version=d.version) then
    raise exception 'Record the single final executive approval from the bank before sending proof' using errcode='22023';
  end if;
  return new;
end;
$$;
revoke all on function pras_private.require_external_executive_evidence() from public,anon,authenticated;
create trigger pras_require_external_executive_evidence before insert on pras_private.payment_executions
  for each row execute function pras_private.require_external_executive_evidence();

create function public.budget_v2_pras_record_external_executive_payment(
  p_company uuid,p_id uuid,p_version integer,p_executed_on date,p_reference text,
  p_proof_name text,p_proof_mime text,p_proof_base64 text,p_external_approval_reference text,
  p_rate numeric default null,p_fee numeric default null
) returns void language plpgsql security definer set search_path='' as $$
declare
  draft pras_private.payment_drafts%rowtype;
  item pras_private.payment_request_submissions%rowtype;
  ref text:=btrim(coalesce(p_external_approval_reference,''));
begin
  perform pras_private.treasury_require_role(p_company,'treasury',true);
  select d.* into draft from pras_private.payment_drafts d where d.id=p_id for update;
  select * into item from pras_private.payment_request_submissions where draft_id=p_id and company_id=p_company;
  if not found or not item.single_external_bank_executive or draft.payment_method is distinct from 'bank_transfer'
    or not pras_private.payment_execution_actor(auth.uid(),draft.created_by,item)
    or not pras_private.functional_draft_allowed(p_id,'review','new') then
    raise exception 'This external bank approval is unavailable' using errcode='42501';
  end if;
  if length(ref) not between 1 and 120 or ref ~ '[[:cntrl:]]' then
    raise exception 'Enter the final executive approval reference shown in the bank' using errcode='22023';
  end if;
  if item.status='approved' and draft.version=p_version and item.bank_confirmed_at is not null then
    insert into pras_private.payment_external_executive_evidence(draft_id,bank_approval_reference,recorded_by,submission_version)
      values (p_id,ref,auth.uid(),p_version);
  elsif not (item.status='paid' and draft.version=p_version+1 and exists(
     select 1 from pras_private.payment_external_executive_evidence e where e.draft_id=p_id and
       e.bank_approval_reference=ref and e.recorded_by=auth.uid() and e.submission_version=p_version)) then
    raise exception 'Refresh the request or complete Finance bank verification before recording proof' using errcode='P0001';
  end if;
  -- Run the unchanged original payment checks and posting atomically with the evidence.
  perform pras_private.record_payment_amount(p_company,p_id,p_version,p_executed_on,p_reference,
    p_proof_name,p_proof_mime,p_proof_base64,p_rate,p_fee,false);
end;
$$;
revoke all on function public.budget_v2_pras_record_external_executive_payment(uuid,uuid,integer,date,text,text,text,text,text,numeric,numeric)
  from public,anon,authenticated;
grant execute on function public.budget_v2_pras_record_external_executive_payment(uuid,uuid,integer,date,text,text,text,text,text,numeric,numeric)
  to authenticated;
