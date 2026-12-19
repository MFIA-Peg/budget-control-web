
-- Native direct bank requests only. No rows or active company policies are changed.
alter table pras_private.companies add column portal_executive_required boolean not null default false,
 add constraint portal_executive_uses_external_mode check (not portal_executive_required or single_external_bank_executive);
alter table pras_private.payment_request_submissions add column portal_executive_required boolean not null default false,
 add constraint portal_executive_is_native_bank check (not portal_executive_required or (native_request and single_external_bank_executive));
alter table pras_private.payment_approval_policy_events add column portal_executive_required boolean not null default false;
create table pras_private.bank_final_review_events (
 id bigint generated always as identity primary key,
 draft_id uuid not null references pras_private.payment_request_submissions(draft_id) on delete restrict,
 bank_confirmed_at timestamptz not null,
 action text not null check(action in ('approve','return','resubmit','bank_rejected','bank_returned')),
 actor_id uuid not null,
 reason text check(length(reason)<=1000),
 recorded_at timestamptz not null default clock_timestamp()
);
create index bank_final_review_lookup on pras_private.bank_final_review_events(draft_id,bank_confirmed_at,id desc);
alter table pras_private.bank_final_review_events enable row level security;
revoke all on pras_private.bank_final_review_events from public,anon,authenticated;

create function pras_private.portal_final_review_state(item pras_private.payment_request_submissions)
returns text language sql stable set search_path='' as $$
 select case when not item.portal_executive_required then 'not_required'
  else coalesce((select case when e.action='resubmit' then 'pending' else e.action end
    from pras_private.bank_final_review_events e where e.draft_id=item.draft_id
      and e.bank_confirmed_at=item.bank_confirmed_at order by e.id desc limit 1),'pending') end;
$$;
revoke all on function pras_private.portal_final_review_state(pras_private.payment_request_submissions) from public,anon,authenticated;

create function pras_private.portal_final_independent(d pras_private.payment_drafts,s pras_private.payment_request_submissions)
returns boolean language sql stable set search_path='' as $$
 select coalesce(auth.uid()<>d.created_by and not exists (
   select 1 from unnest(array[s.manager_id,s.finance_by,s.funding_selected_by,s.treasury_handoff_by,s.bank_confirmed_by,s.bank_operator_id]) a
   where a=auth.uid()) and not pras_private.payment_backup_submitter(d.id),false);
$$;
revoke all on function pras_private.portal_final_independent(pras_private.payment_drafts,pras_private.payment_request_submissions) from public,anon,authenticated;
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
    select coalesce(new.native_request and new.single_external_bank_executive and c.portal_executive_required,false)
      into strict new.portal_executive_required from pras_private.companies c where c.id=new.company_id;
    if new.single_external_bank_executive then new.executive_approval_required := false; end if;
  end if;
  return new;
end;
$function$;

CREATE OR REPLACE FUNCTION pras_private.guard_native_submission_stage()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare d pras_private.payment_drafts%rowtype;
  finance_actor boolean;
  bank_upload boolean;
  bank_proof boolean;
begin
  select * into strict d from pras_private.payment_drafts where id=new.draft_id;
  if new.native_request is distinct from (d.native_company_id is not null)
    or (tg_op='UPDATE' and old.native_request is distinct from new.native_request) then
    raise exception 'A request cannot switch payment workflow generations' using errcode='42501';
  end if;
  if not new.native_request then return new; end if;
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok()
    or d.deleted_at is not null or new.company_id is distinct from d.native_company_id then
    raise exception 'Verified Payments access is required for this request' using errcode='42501';
  end if;
  if new.status='pending_manager' and (tg_op='INSERT' or old.status='returned') then
    if auth.uid()=d.created_by and exists(select from pras_private.native_payment_manager_candidates(d) x where x=new.manager_id)
      and pras_private.may_file_department_payment(d.native_company_id,d.origin_department_id,d.charged_department_id,
        d.project_id,case when tg_op='INSERT' then 'add' else 'edit' end) then return new; end if;
  elsif tg_op='UPDATE' and old.status='pending_manager' and new.status in ('pending_finance','returned')
    and new.manager_id is not distinct from old.manager_id and auth.uid()=old.manager_id then
    if exists(select from pras_private.native_payment_manager_candidates(d) x where x=auth.uid()) then return new; end if;
  end if;
  if tg_op='UPDATE' and auth.uid() is distinct from d.created_by and auth.uid() is distinct from old.manager_id then
    finance_actor := pras_private.native_payment_role(d,'finance',array['approve']);
    bank_upload := auth.uid()=old.bank_operator_id and pras_private.native_payment_role(d,'bank',array['upload']);
    bank_proof := auth.uid()=old.bank_operator_id and pras_private.native_payment_role(d,'bank',array['proof']);

    if finance_actor and old.status='pending_finance' and new.status in ('pending_finance','pending_treasury','returned')
      and (to_jsonb(new)-array['status','finance_by','funding_selected_by','treasury_account_id','review_note','reserved_sar','portal_executive_required'])
        =(to_jsonb(old)-array['status','finance_by','funding_selected_by','treasury_account_id','review_note','reserved_sar','portal_executive_required'])
      then return new;
    elsif finance_actor and old.status='pending_treasury' and new.status='pending_treasury'
      and (to_jsonb(new)-array['scheduled_payment_on','bank_operator_id'])
        =(to_jsonb(old)-array['scheduled_payment_on','bank_operator_id']) then
      if new.bank_operator_id is distinct from old.bank_operator_id and not exists(
        select from pras_private.central_effective e
        where e.member=new.bank_operator_id and e.company_id=d.native_company_id and e.portal='pras'
          and e.path=d.native_company_id::text||'/'||d.charged_department_id::text||'/pras/bank/upload'
      ) then raise exception 'Bank officer must have upload permission for the charge department' using errcode='42501'; end if;
      return new;
    elsif bank_upload and old.status='pending_treasury' and new.status='approved'
      and old.bank_operator_id is not null and old.scheduled_payment_on is not null
      and (to_jsonb(new)-array['status','movement_type','covered_liquidity_sar','treasury_by'])
        =(to_jsonb(old)-array['status','movement_type','covered_liquidity_sar','treasury_by'])
      then return new;
    elsif bank_upload and old.status='approved' and new.status='approved' and old.treasury_handoff_at is null
      and (to_jsonb(new)-array['treasury_handoff_reference','treasury_handoff_by','treasury_handoff_at','bank_beneficiary_name','bank_operation'])
        =(to_jsonb(old)-array['treasury_handoff_reference','treasury_handoff_by','treasury_handoff_at','bank_beneficiary_name','bank_operation'])
      then return new;
    elsif finance_actor and old.status='approved' and new.status='approved' and old.bank_confirmed_at is null
      and old.treasury_handoff_at is not null
      and (to_jsonb(new)-array['bank_confirmed_by','bank_confirmed_at'])
        =(to_jsonb(old)-array['bank_confirmed_by','bank_confirmed_at']) then return new;
    elsif old.status in ('pending_treasury','approved') and new.status='returned'
      and ((old.status='pending_treasury' and bank_upload)
        or (old.status='approved' and old.treasury_handoff_at is null and bank_upload)
        or (old.status='approved' and old.treasury_handoff_at is not null and old.bank_confirmed_at is null and finance_actor)
        or (old.status='approved' and old.bank_confirmed_at is not null and bank_proof))
      and (to_jsonb(new)-array['status','reserved_sar','treasury_account_id','funding_selected_by','treasury_by',
        'movement_type','covered_liquidity_sar','finance_by','executive_first_by','executive_second_by','scheduled_payment_on',
        'manager_approved_at','treasury_handoff_reference','treasury_handoff_by','treasury_handoff_at','bank_confirmed_by',
        'bank_confirmed_at','bank_operation','bank_beneficiary_name','review_note'])
        =(to_jsonb(old)-array['status','reserved_sar','treasury_account_id','funding_selected_by','treasury_by',
        'movement_type','covered_liquidity_sar','finance_by','executive_first_by','executive_second_by','scheduled_payment_on',
        'manager_approved_at','treasury_handoff_reference','treasury_handoff_by','treasury_handoff_at','bank_confirmed_by',
        'bank_confirmed_at','bank_operation','bank_beneficiary_name','review_note'])
      then return new;
    elsif bank_proof and old.status='approved' and new.status='paid'
      and old.bank_confirmed_at is not null
      and (to_jsonb(new)-array['status','reserved_sar','covered_liquidity_sar'])
        =(to_jsonb(old)-array['status','reserved_sar','covered_liquidity_sar'])
      then return new;
    end if;
  end if;
  raise exception 'This native payment workflow action is unavailable' using errcode='42501';
end;
$function$;

CREATE OR REPLACE FUNCTION pras_private.require_external_executive_evidence()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
begin
  if exists(select 1 from pras_private.payment_request_submissions s
    where s.draft_id=new.draft_id and s.portal_executive_required
      and pras_private.portal_final_review_state(s)<>'approve') then
    raise exception 'Final approval in PRAS is required before recording payment' using errcode='42501';
  end if;
  if exists(select 1 from pras_private.payment_request_submissions s
      where s.draft_id=new.draft_id and s.single_external_bank_executive)
    and not exists(select 1 from pras_private.payment_external_executive_evidence e
      join pras_private.payment_drafts d on d.id=e.draft_id where e.draft_id=new.draft_id
      and e.recorded_by=new.recorded_by and e.submission_version=d.version) then
    raise exception 'Record the single final executive approval from the bank before sending proof' using errcode='22023';
  end if;
  return new;
end;
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_payment_approval_mode(p_company uuid)
 RETURNS text
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare current_mode text;
begin
  perform pras_private.require_admin();
  select case when portal_executive_required then 'external_one_pras' when single_external_bank_executive then 'external_one'
    when executive_approval_enabled then 'executive' else 'finance' end into current_mode
  from pras_private.companies where id=p_company;
  if not found then raise exception 'Select an available company' using errcode='22023'; end if;
  return current_mode;
end;
$function$;

CREATE OR REPLACE FUNCTION workspace_admin_impl.budget_v2_pras_set_payment_approval_mode(p_company uuid, p_mode text, p_expected text)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare previous text; company_code text;
begin
  perform pras_private.require_admin();
  if not pras_private.recent_review_totp() then
    raise exception 'Sign in again before updating the company approval workflow' using errcode='42501';
  end if;
  if p_mode is null or p_expected is null or p_mode not in ('finance','executive','external_one','external_one_pras') then
    raise exception 'Choose an approval workflow' using errcode='22023';
  end if;
  select code,case when portal_executive_required then 'external_one_pras' when single_external_bank_executive then 'external_one'
    when executive_approval_enabled then 'executive' else 'finance' end into company_code,previous
    from pras_private.companies where id=p_company for update;
  if not found then raise exception 'Select an available company' using errcode='22023'; end if;
  if p_mode in ('external_one','external_one_pras') and company_code<>'PEG' then
    raise exception 'This external bank workflow is only available for Power Energy Gulf Company' using errcode='22023';
  end if;
  if previous=p_mode and exists(select 1 from pras_private.payment_approval_policy_events where company_id=p_company) then
    return false;
  end if;
  if previous<>p_expected then raise exception 'This workflow was changed. Refresh the company settings.' using errcode='P0001'; end if;
  update pras_private.companies set executive_approval_enabled=(p_mode='executive'),
    single_external_bank_executive=(p_mode in ('external_one','external_one_pras')),portal_executive_required=(p_mode='external_one_pras') where id=p_company;
  insert into pras_private.payment_approval_policy_events(company_id,executive_approval_enabled,single_external_bank_executive,portal_executive_required,actor_id)
    values(p_company,p_mode='executive',p_mode in ('external_one','external_one_pras'),p_mode='external_one_pras',auth.uid());
  return true;
end;
$function$;

create function public.budget_v2_pras_native_final_bank_queue(p_page integer,p_for text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
 perform budget_v2.require_operations_identity();
 if p_page is null or p_page not between 0 and 100000 or p_for is null or p_for not in ('executive','finance','bank') then
   raise exception 'Invalid view' using errcode='22023';
 end if;
 return coalesce((select jsonb_agg(to_jsonb(q) order by q.bank_confirmed_at,q.id) from (
  select d.id,d.version,s.company_id,s.reference,d.purpose,d.amount::text,d.currency,
    s.treasury_handoff_reference,s.bank_confirmed_at,r.stage,
    s.portal_executive_required and p_for='executive' and r.stage='pending'
      and pras_private.portal_final_independent(d,s) as actionable,
    p_for='finance' and r.stage='return' as can_resubmit,
    p_for='bank' as can_record_bank_result,
    (select e.reason from pras_private.bank_final_review_events e
      where e.draft_id=d.id and e.bank_confirmed_at=s.bank_confirmed_at and e.action='return'
      order by e.id desc limit 1) as last_return_reason
  from pras_private.payment_request_submissions s join pras_private.payment_drafts d on d.id=s.draft_id
  cross join lateral (select pras_private.portal_final_review_state(s) stage) r
  where s.native_request and s.single_external_bank_executive and s.bank_confirmed_at is not null
    and s.status='approved' and d.payment_method='bank_transfer' and d.deleted_at is null
    and case p_for
      when 'executive' then pras_private.native_payment_role(d,'final',array['approve'])
      when 'finance' then r.stage='return' and pras_private.native_payment_role(d,'finance',array['approve'])
        and auth.uid()=s.bank_confirmed_by
      when 'bank' then r.stage in ('approve','not_required') and auth.uid()=s.bank_operator_id
        and pras_private.native_payment_role(d,'bank',array['proof'])
        and pras_private.payment_execution_actor(auth.uid(),d.created_by,s)
      else false end
  order by s.bank_confirmed_at,d.id limit 26 offset 25*p_page) q),'[]'::jsonb);
end; $$;
create function public.budget_v2_pras_native_final_bank_decision(p_company uuid,p_id uuid,p_version integer,p_action text,p_reason text)
returns void language plpgsql security definer set search_path='' as $$
declare d pras_private.payment_drafts%rowtype; s pras_private.payment_request_submissions%rowtype;
 state text; reason text:=nullif(btrim(coalesce(p_reason,'')),'');
begin
 perform budget_v2.require_operations_identity();
 if p_action is null or p_action not in ('approve','return','resubmit') or length(reason)>1000
   or p_action in ('return','resubmit') and reason is null then
   raise exception 'Choose a decision and supply a reason for return or resubmission' using errcode='22023';
 end if;
 select * into d from pras_private.payment_drafts where id=p_id and deleted_at is null for update;
 select * into s from pras_private.payment_request_submissions where draft_id=p_id and company_id=p_company for update;
 if not found or d.native_company_id is distinct from p_company or not s.portal_executive_required
   or not s.native_request or d.payment_method is distinct from 'bank_transfer'
   or not pras_private.recent_review_totp() then raise exception 'Final payment action unavailable' using errcode='42501'; end if;
 if p_action='resubmit' then
   if not coalesce(pras_private.native_payment_role(d,'finance',array['approve']),false)
     or auth.uid() is distinct from s.bank_confirmed_by then raise exception 'Assigned Finance required' using errcode='42501'; end if;
 elsif not coalesce(pras_private.native_payment_role(d,'final',array['approve']),false)
   or not pras_private.portal_final_independent(d,s) then raise exception 'Independent Final Approver required' using errcode='42501';
 end if;
 state:=pras_private.portal_final_review_state(s);
 if s.status<>'approved' or s.bank_confirmed_at is null or d.version is distinct from p_version
   or state<>(case when p_action='resubmit' then 'return' else 'pending' end)
   or exists(select 1 from pras_private.payment_executions where draft_id=p_id) then
    raise exception 'The request changed. Refresh the queue.' using errcode='P0001';
 end if;
 if p_action='approve' then perform pras_private.require_approval_amount(p_company,auth.uid(),s.reserved_sar); end if;
 insert into pras_private.bank_final_review_events(draft_id,bank_confirmed_at,action,actor_id,reason)
  values(p_id,s.bank_confirmed_at,p_action,auth.uid(),reason);
 update pras_private.payment_drafts set version=version+1,updated_at=clock_timestamp() where id=p_id;
end; $$;
revoke all on function public.budget_v2_pras_native_final_bank_queue(integer,text),
 public.budget_v2_pras_native_final_bank_decision(uuid,uuid,integer,text,text) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_native_final_bank_queue(integer,text),
 public.budget_v2_pras_native_final_bank_decision(uuid,uuid,integer,text,text) to authenticated;

create function public.budget_v2_pras_native_bank_nonpayment_outcome(p_company uuid,p_id uuid,p_version integer,
 p_outcome text,p_reason text,p_unpaid boolean)
returns void language plpgsql security definer set search_path='' as $$
declare d pras_private.payment_drafts%rowtype; s pras_private.payment_request_submissions%rowtype;
 reason text:=btrim(coalesce(p_reason,''));
begin
 perform budget_v2.require_operations_identity();
 if p_outcome is null or p_outcome not in ('rejected','returned') or p_unpaid is distinct from true
  or length(reason) not between 1 and 1000 then
   raise exception 'Confirm that the payment did not and cannot execute at the bank, and supply a reason' using errcode='22023';
 end if;
 select * into d from pras_private.payment_drafts where id=p_id and deleted_at is null for update;
 select * into s from pras_private.payment_request_submissions where draft_id=p_id and company_id=p_company for update;
 if not found or d.native_company_id is distinct from p_company or not s.native_request
   or not s.single_external_bank_executive or auth.uid() is distinct from s.bank_operator_id
   or not coalesce(pras_private.native_payment_role(d,'bank',array['proof']),false)
   or not coalesce(pras_private.payment_execution_actor(auth.uid(),d.created_by,s),false) then
   raise exception 'Assigned independent Bank Officer required' using errcode='42501';
 end if;
 if s.status<>'approved' or s.bank_confirmed_at is null or d.version is distinct from p_version
   or pras_private.portal_final_review_state(s) not in ('approve','not_required') then
    raise exception 'Refresh the request or complete Final Approval in PRAS' using errcode='P0001';
 end if;
 perform workspace_operations_impl.budget_v2_pras_return_bank_to_creator(p_company,p_id,p_version,'execute',reason,true);
 insert into pras_private.bank_final_review_events(draft_id,bank_confirmed_at,action,actor_id,reason)
  values(p_id,s.bank_confirmed_at,'bank_'||p_outcome,auth.uid(),reason);
end; $$;
revoke all on function public.budget_v2_pras_native_bank_nonpayment_outcome(uuid,uuid,integer,text,text,boolean) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_native_bank_nonpayment_outcome(uuid,uuid,integer,text,text,boolean) to authenticated;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_return_bank_to_creator(p_company uuid, p_id uuid, p_version integer, p_stage text, p_note text, p_unpaid boolean)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 perform budget_v2.require_operations_identity();
 if p_stage='execute' and exists(select 1 from pras_private.payment_request_submissions s
     where s.company_id=p_company and s.draft_id=p_id and s.portal_executive_required
       and pras_private.portal_final_review_state(s)<>'approve') then
   raise exception 'Final approval in PRAS is required before recording the bank result' using errcode='42501';
 end if;
 perform workspace_operations_impl.budget_v2_pras_return_bank_to_creator($1,$2,$3,$4,$5,$6);
end;
$function$;
