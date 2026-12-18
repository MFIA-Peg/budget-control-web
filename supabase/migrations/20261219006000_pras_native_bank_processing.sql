-- Existing Finance/Treasury/bank proof controls can act on native direct
-- requests once their scope is evaluated against the charged department.
create function pras_private.native_payment_role(
  p_draft pras_private.payment_drafts,p_role text,p_actions text[]
) returns boolean language sql stable set search_path='' as $$
  select p_draft.native_company_id is not null and public.budget_v2_pras_access()
    and pras_private.review_mfa_ok() and exists(
      select from pras_private.central_effective e
      where e.member=auth.uid() and e.company_id=p_draft.native_company_id and e.portal='pras'
        and e.department_id=p_draft.charged_department_id::text
        and e.path=any(array(select p_draft.native_company_id::text||'/'||
          p_draft.charged_department_id::text||'/pras/'||p_role||'/'||action from unnest(p_actions) action))
    );
$$;
revoke all on function pras_private.native_payment_role(pras_private.payment_drafts,text,text[]) from public,anon,authenticated;

create or replace function pras_private.functional_draft_allowed(p_draft uuid,p_permission text default null,p_action text default null)
returns boolean language sql stable set search_path='' as $$
  select exists(select from pras_private.payment_drafts d
    left join pras_private.payment_request_submissions s on s.draft_id=d.id
    where d.id=p_draft and d.deleted_at is null and (
      case when d.native_company_id is null then
        pras_private.functional_center_allowed(d.cost_center_id,d.project_id,p_permission,p_action)
      when p_permission='create' then d.created_by=auth.uid() and pras_private.may_file_department_payment(
        d.native_company_id,d.origin_department_id,d.charged_department_id,d.project_id,
        case p_action when 'new' then 'add' else 'edit' end)
      when p_permission='initial_approval' then pras_private.native_payment_role(d,'finance',array['approve'])
      when p_permission='review' then
        pras_private.native_payment_role(d,'finance',array['approve'])
        or auth.uid()=s.bank_operator_id and pras_private.native_payment_role(d,'bank',array['upload','proof'])
      when p_permission is null then
        (d.created_by=auth.uid() and (pras_private.may_file_department_payment(d.native_company_id,d.origin_department_id,d.charged_department_id,d.project_id,'add')
          or pras_private.may_file_department_payment(d.native_company_id,d.origin_department_id,d.charged_department_id,d.project_id,'edit')))
        or pras_private.native_payment_role(d,'finance',array['approve'])
        or s.status='paid' and pras_private.native_payment_role(d,'accounting',array['post'])
        or auth.uid()=s.bank_operator_id and pras_private.native_payment_role(d,'bank',array['upload','proof'])
      else false end
    ));
$$;


create or replace function pras_private.guard_native_submission_stage()
returns trigger language plpgsql set search_path='' as $$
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
    finance_actor := pras_private.native_payment_role(d,'finance',array['approve'])
      and exists(select from pras_private.beneficiary_review_roles r where r.company_id=old.company_id
        and r.user_id=auth.uid() and r.role_code='finance');
    bank_upload := auth.uid()=old.bank_operator_id and pras_private.native_payment_role(d,'bank',array['upload'])
      and exists(select from pras_private.beneficiary_review_roles r where r.company_id=old.company_id
        and r.user_id=auth.uid() and r.role_code='treasury');
    bank_proof := auth.uid()=old.bank_operator_id and pras_private.native_payment_role(d,'bank',array['proof'])
      and exists(select from pras_private.beneficiary_review_roles r where r.company_id=old.company_id
        and r.user_id=auth.uid() and r.role_code='treasury');

    if finance_actor and old.status='pending_finance' and new.status in ('pending_finance','pending_treasury','returned')
      and (to_jsonb(new)-array['status','finance_by','funding_selected_by','treasury_account_id','review_note','reserved_sar'])
        =(to_jsonb(old)-array['status','finance_by','funding_selected_by','treasury_account_id','review_note','reserved_sar'])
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
$$;

create or replace function pras_private.finish_payment_finance(p_id uuid,p_version integer,p_action text,p_note text)
returns void
language plpgsql
set search_path = ''
as $$
declare
  draft pras_private.payment_drafts%rowtype;
  request pras_private.payment_request_submissions%rowtype;
  next_status text;
begin
  select d.* into draft from pras_private.payment_drafts d where d.id=p_id and (
    (p_action='withdrawn' and d.created_by=auth.uid()) or (p_action in ('returned','pending_treasury') and d.created_by<>auth.uid()
      and exists (select 1 from pras_private.payment_request_submissions s join pras_private.beneficiary_review_roles r
        on r.company_id=s.company_id and r.user_id=auth.uid() and r.role_code='finance' where s.draft_id=d.id))
  ) for update;
  if not found then raise exception 'This action requires the requester or an independent Finance approver assigned to the company' using errcode='42501'; end if;
  select * into request from pras_private.payment_request_submissions where draft_id=p_id;
  if draft.version is distinct from p_version or request.status is distinct from 'pending_finance' then
    raise exception 'This payment request changed. Refresh the queue.' using errcode='P0001';
  end if;
  if p_action<>'withdrawn' then
    perform 1 from pras_private.beneficiary_review_roles where company_id=request.company_id and user_id=auth.uid() and role_code='finance' for share;
    if not found then raise exception 'Finance approval access is required' using errcode='42501'; end if;
  end if;
  if p_action='pending_treasury' then
    perform pras_private.verify_payment_submission(draft,request.company_id);
  elsif request.native_request then
    update pras_private.department_payment_budget_allocations set state='released'
    where request_id=p_id and state='reserved';
    if not found then raise exception 'Native reservation unavailable for release' using errcode='P0001'; end if;
  else
    update pras_private.payment_monthly_limits set reserved_sar=reserved_sar-request.reserved_sar where id=request.budget_id;
  end if;
  next_status:=p_action;
  update pras_private.payment_request_submissions set status=next_status,review_note=p_note,
    finance_by=case when p_action='pending_treasury' then auth.uid() end,
    reserved_sar=case when p_action='pending_treasury' then request.reserved_sar else 0 end
  where draft_id=p_id;
  update pras_private.payment_drafts set version=version+1,updated_at=clock_timestamp() where id=p_id;
  insert into pras_private.payment_request_events(draft_id,event,actor_id,budget_id,amount_sar,note)
  values(p_id,next_status,auth.uid(),request.budget_id,request.reserved_sar,p_note);
end;
$$;

CREATE OR REPLACE FUNCTION pras_private.record_payment_amount(p_company uuid, p_id uuid, p_version integer, p_executed_on date, p_reference text, p_proof_name text, p_proof_mime text, p_proof_base64 text, p_rate numeric, p_fee numeric, p_check boolean)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  draft pras_private.payment_drafts%rowtype;
  item pras_private.payment_request_submissions%rowtype;
  today date:=(now() at time zone 'Asia/Riyadh')::date;
  proof_name text:=btrim(coalesce(p_proof_name,''));
  pay_ref text:=btrim(coalesce(p_reference,''));
  proof bytea;
  final_on date;
  v_approved_sar numeric;
  debit_sar numeric;
  approved_rate numeric;
  budget_period date;
begin
  perform pras_private.treasury_require_role(p_company,'treasury',not p_check);
  select d.* into draft from pras_private.payment_drafts d join pras_private.payment_request_submissions s
    on s.draft_id=d.id and s.company_id=p_company where d.id=p_id for update of d;
  if not found then raise exception 'This request is unavailable in the company' using errcode='42501'; end if;
  select * into item from pras_private.payment_request_submissions where draft_id=p_id;
  if not pras_private.payment_execution_actor(auth.uid(),draft.created_by,item) or pras_private.payment_backup_submitter(p_id) then
    raise exception 'An independent Treasury operator is required' using errcode='42501';
  end if;
  if not pras_private.functional_draft_allowed(p_id,'review','new') then
    raise exception 'Your functional role does not allow this payment action' using errcode='42501';
  end if;
  if not p_check and item.status='paid' and draft.version=p_version+1 and exists (
    select 1 from pras_private.payment_executions e where e.draft_id=p_id and e.recorded_by=auth.uid()
      and e.payment_reference=pay_ref and e.executed_on=p_executed_on
      and e.actual_fx_rate is not distinct from p_rate and e.actual_fx_fee is not distinct from p_fee
  ) then return; end if;
  if item.status is distinct from 'approved' or draft.version is distinct from p_version then
    raise exception 'This request is no longer awaiting execution. Refresh the queue.' using errcode='P0001';
  end if;
  if not p_check and (item.treasury_handoff_at is null or (draft.payment_method='bank_transfer' and item.bank_confirmed_at is null)) then
    raise exception 'Complete Treasury handoff and any bank authorization before recording payment' using errcode='22023';
  end if;
  if item.scheduled_payment_on is not null and p_executed_on<item.scheduled_payment_on then
    raise exception 'Execution cannot precede the scheduled payment date' using errcode='22023';
  end if;
  select (recorded_at at time zone 'Asia/Riyadh')::date into final_on
    from pras_private.payment_request_events where draft_id=p_id
      and event=case when item.executive_approval_required then 'executive_second_approved' else 'treasury_allocated' end
    order by id desc limit 1;
  final_on:=coalesce(final_on,(item.submitted_at at time zone 'Asia/Riyadh')::date);
  if p_executed_on is null or not isfinite(p_executed_on) or p_executed_on not between final_on and today
    or (not p_check and (length(pay_ref) not between 1 and 120 or length(proof_name) not between 1 and 160
      or proof_name ~ '[[:cntrl:]/]' or strpos(proof_name,chr(92))>0)) then
    raise exception 'Enter a valid execution date, bank or cash receipt reference and proof name' using errcode='22023';
  end if;
  if not p_check then proof:=pras_private.payment_execution_proof(p_proof_base64,p_proof_mime); end if;
  perform pras_private.verify_payment_submission(draft,p_company);
  v_approved_sar:=coalesce(item.fx_total_sar,draft.amount);
  if item.reserved_sar<>v_approved_sar then raise exception 'The reserved budget differs from the approved amount' using errcode='P0001'; end if;
  if draft.currency='SAR' then
    if p_rate is not null or p_fee is not null then raise exception 'SAR payments do not use FX fields' using errcode='22023'; end if;
    debit_sar:=draft.amount;
  else
    select sar_per_unit into approved_rate from pras_private.fx_rate_quotes where id=item.fx_quote_id;
    if approved_rate is null or p_rate is null or not(p_rate>0 and p_rate<100000000) or round(p_rate,8)<>p_rate
      or p_fee is null or not(p_fee>=0 and p_fee<1000000000000) or round(p_fee,2)<>p_fee then
      raise exception 'Enter the bank rate and fees in SAR' using errcode='22023';
    end if;
    if abs(p_rate-approved_rate)>approved_rate*item.fx_rate_tol/100 or p_fee>item.fx_estimated_fee+item.fx_fee_tol then
      raise exception 'The rate or fees exceed the approved tolerance' using errcode='22023';
    end if;
    debit_sar:=round(draft.amount*p_rate,2)+p_fee;
    if debit_sar<=p_fee or debit_sar>=1000000000000 then raise exception 'The executed amount is outside the supported range' using errcode='22023'; end if;
  end if;

  perform 1 from pras_private.treasury_accounts where id=item.treasury_account_id and company_id=p_company and status='active'
    and account_type=case draft.payment_method when 'cash' then 'cash' else 'bank' end
    and reserved_sar>=item.covered_liquidity_sar and balance_sar+pras_private.payment_overdraft_limit(id,p_executed_on)-minimum_sar-reserved_sar+item.covered_liquidity_sar>=debit_sar
    for update;
  if not found then raise exception 'Full liquidity from the approved funding account is required' using errcode='22023'; end if;
  if item.native_request then
    if not pras_private.native_payment_role(draft,'bank',array['proof']) then
      raise exception 'Bank proof permission is required for the charge department' using errcode='42501';
    end if;
    select b.period into budget_period from pras_private.department_payment_budget_allocations a
    join pras_private.department_payment_budgets b on b.id=a.budget_id
    where a.request_id=p_id and a.state='reserved' and a.amount_sar=v_approved_sar
      and b.company_id=p_company and b.department_id=draft.charged_department_id
      and b.project_id is not distinct from draft.project_id and b.kind='operating' for update of a,b;
  else
    select period into budget_period from pras_private.payment_monthly_limits where id=item.budget_id and reserved_sar>=v_approved_sar
      and spent_sar+reserved_sar-v_approved_sar+debit_sar<=limit_sar for update;
  end if;
  if not found then raise exception 'The available budget does not cover the actual SAR debit' using errcode='22023'; end if;
  perform pras_private.require_open_fiscal_date(p_company,budget_period);
  perform pras_private.require_open_fiscal_date(p_company,p_executed_on);
  if debit_sar>v_approved_sar then
    perform pras_private.require_approval_amount(p_company,item.finance_by,debit_sar);
    perform pras_private.require_approval_amount(p_company,item.funding_selected_by,debit_sar);
    perform pras_private.require_approval_amount(p_company,item.executive_first_by,debit_sar);
    perform pras_private.require_approval_amount(p_company,item.executive_second_by,debit_sar);
  end if;
  if p_check then return; end if;
  update pras_private.treasury_accounts set balance_sar=balance_sar-debit_sar,reserved_sar=reserved_sar-item.covered_liquidity_sar
    where id=item.treasury_account_id;
  if item.native_request then
    update pras_private.department_payment_budget_allocations set amount_sar=debit_sar,state='posted'
    where request_id=p_id and state='reserved';
    if not found then raise exception 'Native reservation unavailable for posting' using errcode='P0001'; end if;
  else
    update pras_private.payment_monthly_limits set reserved_sar=reserved_sar-v_approved_sar,spent_sar=spent_sar+debit_sar where id=item.budget_id;
  end if;
  insert into pras_private.payment_executions(draft_id,account_id,executed_on,amount_sar,payment_reference,proof_name,proof_mime,proof_bytes,recorded_by,actual_fx_rate,actual_fx_fee)
  values(p_id,item.treasury_account_id,p_executed_on,debit_sar,pay_ref,proof_name,p_proof_mime,proof,auth.uid(),p_rate,p_fee);
  update pras_private.payment_request_submissions set status='paid',reserved_sar=0,covered_liquidity_sar=debit_sar where draft_id=p_id;
  update pras_private.payment_drafts set version=version+1,updated_at=clock_timestamp() where id=p_id;
  insert into pras_private.payment_request_events(draft_id,event,actor_id,budget_id,amount_sar)
  values(p_id,'payment_recorded',auth.uid(),item.budget_id,debit_sar);
exception when unique_violation then
  raise exception 'This bank or cash receipt reference is already recorded for the account' using errcode='23505';
end;
$function$
;


CREATE OR REPLACE FUNCTION public.budget_v2_pras_payment_finance_queue(p_company_id uuid, p_page integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() or not exists (
    select 1 from pras_private.beneficiary_review_roles where company_id=p_company_id and user_id=auth.uid() and role_code='finance'
  ) then raise exception 'Finance approval access is required for this company' using errcode='42501'; end if;
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.submitted_at,q.id) from (
    select d.id,d.version,(select b.name from pras_private.beneficiaries b where b.id=d.third_party_original_id) as third_party_original,
      d.third_party_reason,(select filename from pras_private.payment_documents where id=d.third_party_document_id) as third_party_authorization,s.reference,s.submitted_at,d.purpose,d.due_date,d.payment_method,coalesce(s.fx_total_sar,d.amount)::text as amount_sar,d.currency,d.amount::text as original_amount,s.fx_estimated_fee::text,
      dep.name as department,d.project_name as project,s.native_request,
      case when s.native_request then pras_private.native_payment_budget_advisory(s.company_id,d.charged_department_id,
        d.project_id,'operating',date_trunc('month',d.due_date::timestamp)::date,d.id,coalesce(s.fx_total_sar,d.amount)) end as budget_advisory,
      b.name as beneficiary,a.bank_name,a.last_four,d.created_by<>auth.uid() as actionable,
      pras_private.functional_draft_allowed(d.id,'initial_approval','new') as can_approve,
      pras_private.functional_draft_allowed(d.id,'initial_approval','edit') as can_return,
      s.status as finance_status, s.review_note as funding_note,
      case when s.status='pending_finance' then ((s.manager_id is null and co.executive_approval_enabled) or d.third_party_original_id is not null) else s.executive_approval_required end as executive_approval_required
    from pras_private.payment_request_submissions s join pras_private.payment_drafts d on d.id=s.draft_id
    join pras_private.companies co on co.id=s.company_id
    left join pras_private.departments dep on dep.id=coalesce(d.charged_department_id,
      (select c.department_id from pras_private.cost_centers c where c.id=d.cost_center_id and c.company_id=s.company_id))
    join pras_private.beneficiaries b on b.id=d.beneficiary_id
    left join pras_private.beneficiary_bank_accounts a on a.id=d.bank_account_id
    where s.company_id=p_company_id and (pras_private.functional_draft_allowed(d.id,'initial_approval') or pras_private.functional_draft_allowed(d.id,'review')) and (s.status='pending_finance' or (s.status='pending_treasury' and s.treasury_account_id is null))
    order by s.submitted_at,d.id limit 26 offset 25*p_page
  )q),'[]'::jsonb);
end;
$function$
;

create or replace function public.budget_v2_pras_bank_dispatch_choices(p_company uuid,p_id uuid)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  perform pras_private.treasury_require_role(p_company,'finance',false);
  if not exists(select 1 from pras_private.payment_request_submissions s join pras_private.payment_drafts d on d.id=s.draft_id
    where s.company_id=p_company and s.draft_id=p_id and d.payment_method='bank_transfer'
      and s.status in ('pending_finance','pending_treasury') and d.created_by<>auth.uid()
      and pras_private.functional_draft_allowed(d.id,'initial_approval')) then
    raise exception 'Bank request is unavailable for this Finance approval' using errcode='42501';
  end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id',m.user_id,'name',m.display_name) order by m.display_name,m.user_id)
    from pras_private.beneficiary_review_roles r join budget_v2.members m on m.user_id=r.user_id
    join pras_private.payment_request_submissions s on s.draft_id=p_id
    join pras_private.payment_drafts d on d.id=s.draft_id
    where r.company_id=p_company and r.role_code='treasury' and m.active and m.removed_at is null
      and (m.system_admin or exists(select 1 from budget_v2.pras_portal_access p where p.user_id=m.user_id))
      and m.user_id not in (d.created_by,auth.uid())
      and m.user_id is distinct from s.manager_id
      and (not s.native_request or exists(select from pras_private.central_effective e
        where e.member=m.user_id and e.company_id=p_company and e.portal='pras'
          and e.path=p_company::text||'/'||d.charged_department_id::text||'/pras/bank/upload'))),'[]'::jsonb);
end;
$$;

create or replace function public.budget_v2_pras_bank_authorization_queue(p_company uuid,p_page integer)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  perform pras_private.treasury_require_role(p_company,'finance',false);
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.submitted_at,q.id) from (
    select (select dep.name from pras_private.departments dep where dep.id=d.charged_department_id) as department,d.project_name as project,d.id,d.version,s.reference,d.purpose,b.name as beneficiary,a.label as funding_account,
      s.treasury_handoff_reference,s.bank_operation,s.bank_beneficiary_name,s.scheduled_payment_on,s.submitted_at,coalesce(s.fx_total_sar,d.amount) as amount_sar
    from pras_private.payment_request_submissions s join pras_private.payment_drafts d on d.id=s.draft_id
    join pras_private.beneficiaries b on b.id=d.beneficiary_id
    join pras_private.treasury_accounts a on a.id=s.treasury_account_id
    where s.company_id=p_company and s.status='approved'
      and (not s.native_request or pras_private.native_payment_role(d,'finance',array['approve'])) and d.payment_method='bank_transfer'
      and s.treasury_handoff_at is not null and s.bank_confirmed_at is null and (s.manager_id is null or s.bank_operation is not null)
    order by s.submitted_at,d.id limit 26 offset 25*p_page
  )q),'[]'::jsonb);
end;
$$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_payment_report_by(p_company uuid, p_view text, p_from date, p_to date, p_page integer, p_dimension text, p_term text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  from_at timestamptz;
  until_at timestamptz;
begin
  perform pras_private.require_payment_report_access(p_company);
  if p_view is null or p_view not in ('outstanding','paid')
    or p_dimension is null or p_dimension not in ('all','account','beneficiary','department','project')
    or length(coalesce(p_term,''))>150 or p_page is null or p_page not between 0 and 100000 or p_from>p_to
    or p_from not between date '1900-01-01' and date '9999-12-31'
    or p_to not between date '1900-01-01' and date '9999-12-31' then
    raise exception 'Invalid payment report filters' using errcode='22023';
  end if;

  from_at := p_from::timestamp at time zone 'Asia/Riyadh';
  until_at := (p_to+1)::timestamp at time zone 'Asia/Riyadh';
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.report_date desc,q.id desc) from (
    select s.draft_id as id,s.reference,s.status,d.due_date,coalesce(e.amount_sar,s.fx_total_sar,d.amount)::text as amount_sar,
      department_row.name as department, d.project_name as project,b.name as beneficiary,a.label as funding_account,e.payment_reference,
      case when p_view='paid' then e.executed_on else (s.submitted_at at time zone 'Asia/Riyadh')::date end as report_date
    from pras_private.payment_request_submissions s
    join pras_private.payment_drafts d on d.id=s.draft_id
    left join pras_private.departments department_row on department_row.id=coalesce(d.charged_department_id,
      (select c.department_id from pras_private.cost_centers c where c.id=d.cost_center_id and c.company_id=s.company_id))
    left join pras_private.beneficiaries b on b.id=d.beneficiary_id
    left join pras_private.payment_executions e on e.draft_id=s.draft_id
    left join pras_private.treasury_accounts a on a.id=s.treasury_account_id
    where s.company_id=p_company and
      (s.status='paid' or pras_private.can_read_outstanding_bank_payments(p_company)) and pras_private.functional_draft_allowed(d.id)
      and (p_dimension='all' or coalesce(btrim(p_term),'')='' or strpos(lower(coalesce(case p_dimension
        when 'account' then a.label when 'beneficiary' then b.name when 'department' then department_row.name
        when 'project' then d.project_name end,'')),lower(btrim(p_term)))>0)
      and (
      (p_view='paid' and s.status='paid' and e.executed_on is not null
        and (p_from is null or e.executed_on>=p_from) and (p_to is null or e.executed_on<=p_to))
      or (p_view='outstanding' and s.status in ('pending_finance','pending_treasury',
        'pending_executive','pending_executive_second','approved','returned')
        and (p_from is null or s.submitted_at>=from_at) and (p_to is null or s.submitted_at<until_at))
    )
    order by report_date desc,s.draft_id desc limit 26 offset 25*p_page
  )q),'[]'::jsonb);
end;
$function$
;

CREATE OR REPLACE FUNCTION pras_private.payment_document_access(p_draft uuid)
 RETURNS text
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  select case
    when not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then null
    when d.deleted_at is not null then null
    when d.native_company_id is not null then
      case when d.created_by=auth.uid() and (s.status is null or s.status in ('returned','withdrawn'))
        and (pras_private.may_file_department_payment(d.native_company_id,d.origin_department_id,
               d.charged_department_id,d.project_id,'edit')
          or (d.version=1 and s.draft_id is null and pras_private.may_file_department_payment(d.native_company_id,
               d.origin_department_id,d.charged_department_id,d.project_id,'add')))
        then 'edit'
        when s.status='pending_manager' and s.manager_id=auth.uid()
          and exists(select from pras_private.native_payment_manager_candidates(d) x where x=auth.uid()) then 'view'
        when d.created_by=auth.uid() and (
          pras_private.may_file_department_payment(d.native_company_id,d.origin_department_id,d.charged_department_id,d.project_id,'add')
          or pras_private.may_file_department_payment(d.native_company_id,d.origin_department_id,d.charged_department_id,d.project_id,'edit'))
          then 'view'
        when s.status in ('pending_finance','pending_treasury','approved','paid')
          and pras_private.native_payment_role(d,'finance',array['approve'])
          and exists(select from pras_private.beneficiary_review_roles br where br.company_id=s.company_id
            and br.user_id=auth.uid() and br.role_code='finance') then 'view'
        when s.status in ('pending_treasury','approved','paid') and s.bank_operator_id=auth.uid()
          and pras_private.native_payment_role(d,'bank',array['upload','proof'])
          and exists(select from pras_private.beneficiary_review_roles br where br.company_id=s.company_id
            and br.user_id=auth.uid() and br.role_code='treasury') then 'view'
        when s.status='paid' and pras_private.native_payment_role(d,'accounting',array['post'])
          and exists(select from pras_private.beneficiary_review_roles br where br.company_id=s.company_id
            and br.user_id=auth.uid() and br.role_code='accounting') then 'view'
      end
    when s.status='pending_manager' and s.manager_id=auth.uid() then 'view'
    when not pras_private.functional_draft_allowed(d.id) then null
    when d.created_by=auth.uid() and (pras_private.admin_state()='ready' or pras_private.requester_center(d.cost_center_id))
      then case when (s.status is null or s.status in ('returned','withdrawn'))
        and (pras_private.functional_draft_allowed(d.id,'create','edit')
          or (d.version=1 and s.draft_id is null and pras_private.functional_draft_allowed(d.id,'create','new'))) then 'edit' else 'view' end
    when s.status is not null and exists (
      select 1 from pras_private.beneficiary_review_roles r where r.company_id=s.company_id and r.user_id=auth.uid() and (
        r.role_code='finance'
        or (r.role_code='accounting' and s.status='paid')
        or (r.role_code='treasury' and s.status in ('pending_treasury','pending_executive','pending_executive_second','approved','paid'))
        or (s.executive_approval_required and r.role_code='executive_first'
          and s.status in ('pending_executive','pending_executive_second','approved','paid'))
        or (s.executive_approval_required and r.role_code='executive_second'
          and s.status in ('pending_executive_second','approved','paid'))
      )
    ) then 'view'
    when d.created_by<>auth.uid() and not pras_private.payment_backup_submitter(d.id)
      and s.company_id=(select cc.company_id from pras_private.cost_centers cc where cc.id=d.cost_center_id)
      and pras_private.payment_backup_company(s.company_id) and case s.status
        when 'pending_finance' then true
        when 'pending_treasury' then s.treasury_account_id is null
          or not coalesce(auth.uid() in (s.finance_by,s.funding_selected_by),false)
        when 'approved' then pras_private.payment_execution_actor(auth.uid(),d.created_by,s)
        when 'pending_executive' then pras_private.payment_executive_independent(auth.uid(),d.created_by,s)
        when 'pending_executive_second' then pras_private.payment_executive_independent(auth.uid(),d.created_by,s)
        else false end then 'view'
  end
  from pras_private.payment_drafts d left join pras_private.payment_request_submissions s on s.draft_id=d.id where d.id=p_draft;
$function$
;

create or replace function public.budget_v2_pras_bank_posting_action_queue(p_company uuid,p_page integer)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  if p_company is null or not public.budget_v2_pras_access() or not pras_private.review_mfa_ok()
    or (p_company is not null and not exists(select 1 from pras_private.beneficiary_review_roles
      where company_id=p_company and user_id=auth.uid() and role_code='accounting')) then
    raise exception 'Accounting or request owner access required' using errcode='42501';
  end if;
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.report_date desc,q.id) from (
    select (select dep.name from pras_private.departments dep where dep.id=d.charged_department_id) as department,d.project_name as project,d.id,s.reference,b.name as beneficiary,t.label as funding_account,e.amount_sar::text,
      e.payment_reference,e.executed_on as report_date,coalesce(a.status,'review') as stage,
      coalesce(a.version,0) as review_version,a.note
    from pras_private.payment_drafts d
    join pras_private.payment_request_submissions s on s.draft_id=d.id
    join pras_private.payment_executions e on e.draft_id=d.id
    join pras_private.treasury_accounts t on t.id=e.account_id
    left join pras_private.beneficiaries b on b.id=d.beneficiary_id
    left join pras_private.bank_accounting_review a on a.draft_id=d.id
    where d.payment_method='bank_transfer' and s.status='paid' and d.deleted_at is null
      and pras_private.functional_draft_allowed(d.id)
      and s.company_id=p_company and d.created_by<>auth.uid()
      and coalesce(a.status,'review')='review'
    order by e.executed_on desc,d.id limit 26 offset p_page*25
  ) q),'[]'::jsonb);
end;
$$;


create or replace function public.budget_v2_pras_return_bank_to_creator(p_company uuid,p_id uuid,p_version integer,
  p_stage text,p_note text,p_unpaid boolean)
returns void language plpgsql security definer set search_path='' as $$
declare
  d pras_private.payment_drafts%rowtype;
  s pras_private.payment_request_submissions%rowtype;
  note text:=btrim(coalesce(p_note,''));
begin
  if p_stage is null or p_stage not in ('allocation','prepare','authorize','execute') or p_unpaid is distinct from true
    or length(note) not between 1 and 1000 then
    raise exception 'Enter a reason and confirm that the bank payment has not been made and no submission can still execute' using errcode='22023';
  end if;
  perform pras_private.treasury_require_role(p_company,case when p_stage='authorize' then 'finance' else 'treasury' end,true);
  select * into d from pras_private.payment_drafts where id=p_id and deleted_at is null for update;
  select * into s from pras_private.payment_request_submissions where draft_id=p_id and company_id=p_company for update;
  if not found or d.payment_method is distinct from 'bank_transfer' or d.created_by=auth.uid()
    or not pras_private.functional_draft_allowed(p_id) or pras_private.payment_backup_submitter(p_id)
    or (p_stage in ('prepare','execute') and not pras_private.payment_execution_actor(auth.uid(),d.created_by,s))
    or (p_stage='allocation' and (coalesce(auth.uid() in (s.finance_by,s.funding_selected_by),false)
      or not pras_private.functional_draft_allowed(p_id,'review','edit')))
    or (p_stage='authorize' and auth.uid()=s.treasury_handoff_by) then
    raise exception 'An independent assigned reviewer is required' using errcode='42501';
  end if;
  if d.version is distinct from p_version or s.status<>(case when p_stage='allocation' then 'pending_treasury' else 'approved' end)
    or p_stage='prepare' and s.treasury_handoff_at is not null
    or p_stage='authorize' and (s.treasury_handoff_at is null or s.bank_confirmed_at is not null)
    or p_stage='execute' and s.bank_confirmed_at is null
    or exists(select 1 from pras_private.payment_executions where draft_id=p_id) then
    raise exception 'This request no longer awaits the selected stage' using errcode='P0001';
  end if;
  if s.native_request then
    update pras_private.department_payment_budget_allocations set state='released'
      where request_id=p_id and state='reserved' and amount_sar=s.reserved_sar;
  else
    update pras_private.payment_monthly_limits set reserved_sar=reserved_sar-s.reserved_sar
      where id=s.budget_id and reserved_sar>=s.reserved_sar;
  end if;
  if not found then raise exception 'Budget reservation is inconsistent' using errcode='P0001'; end if;
  if p_stage<>'allocation' then
    update pras_private.treasury_accounts set reserved_sar=reserved_sar-s.covered_liquidity_sar
      where id=s.treasury_account_id and company_id=p_company and reserved_sar>=s.covered_liquidity_sar;
    if not found then raise exception 'Treasury reservation is inconsistent' using errcode='P0001'; end if;
  end if;
  update pras_private.payment_request_submissions set status='returned',reserved_sar=0,treasury_account_id=null,
    funding_selected_by=null,treasury_by=null,movement_type=null,covered_liquidity_sar=null,finance_by=null,
    executive_first_by=null,executive_second_by=null,scheduled_payment_on=null,manager_approved_at=null,
    treasury_handoff_reference=null,treasury_handoff_by=null,treasury_handoff_at=null,bank_confirmed_by=null,
    bank_confirmed_at=null,bank_operation=null,bank_beneficiary_name=null,review_note=note where draft_id=p_id;
  update pras_private.payment_drafts set version=version+1,updated_at=clock_timestamp() where id=p_id;
  insert into pras_private.payment_request_events(draft_id,event,actor_id,budget_id,amount_sar,note)
    values(p_id,'bank_returned_to_creator',auth.uid(),s.budget_id,s.reserved_sar,note);
end;
$$;
