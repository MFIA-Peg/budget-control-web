-- Native bank access is derived from verified central assignments only.
-- The legacy role helper is not expanded or implicitly granted.
create function pras_private.require_bank_request_role(
  p_company uuid,p_id uuid,p_legacy_role text,p_native_role text,p_actions text[],p_fresh boolean
) returns void language plpgsql stable security definer set search_path='' as $$
declare d pras_private.payment_drafts%rowtype;
begin
  select d1.* into d from pras_private.payment_drafts d1
  join pras_private.payment_request_submissions s on s.draft_id=d1.id and s.company_id=p_company
  where d1.id=p_id and d1.deleted_at is null;
  if d.id is null then raise exception 'This bank request is unavailable' using errcode='42501'; end if;
  if d.native_company_id is null then
    perform pras_private.treasury_require_role(p_company,p_legacy_role,p_fresh);
  elsif d.native_company_id is distinct from p_company or
    not coalesce(pras_private.native_payment_role(d,p_native_role,p_actions),false)
    or (p_fresh and not pras_private.recent_review_totp()) then
    raise exception 'The assigned PRAS role for the charged department is required' using errcode='42501';
  end if;
end;
$$;
revoke all on function pras_private.require_bank_request_role(uuid,uuid,text,text,text[],boolean)
  from public,anon,authenticated;

-- Returns whether historical rows can be listed; a central role by itself
-- only reaches native rows and each result still requires its own scope.
create function pras_private.bank_queue_legacy_permission(
  p_company uuid,p_legacy_role text,p_native_role text,p_actions text[]
) returns boolean language plpgsql stable security definer set search_path='' as $$
declare legacy_allowed boolean;
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then
    raise exception 'Verified Payments access is required' using errcode='42501';
  end if;
  select exists(select from pras_private.beneficiary_review_roles r
    where r.company_id=p_company and r.user_id=auth.uid() and r.role_code=p_legacy_role) into legacy_allowed;
  if not legacy_allowed and not exists(
    select from pras_private.central_effective e
    join pras_private.payment_company_departments d on d.company_id=e.company_id
      and d.department_id::text=e.department_id and d.active
    where e.company_id=p_company and e.member=auth.uid() and e.portal='pras'
      and e.path=any(array(select p_company::text||'/'||e.department_id||'/pras/'||p_native_role||'/'||action from unnest(p_actions) action))
  ) then raise exception 'This bank queue is outside your PRAS role' using errcode='42501'; end if;
  return legacy_allowed;
end;
$$;
revoke all on function pras_private.bank_queue_legacy_permission(uuid,text,text,text[])
  from public,anon,authenticated;

create function public.budget_v2_pras_native_bank_funding_options(p_company uuid,p_id uuid)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  perform pras_private.require_bank_request_role(p_company,p_id,'finance','finance',array['approve'],false);
  if not exists(select from pras_private.payment_request_submissions s join pras_private.payment_drafts d on d.id=s.draft_id
    where s.draft_id=p_id and s.company_id=p_company and s.native_request and s.status='pending_finance'
      and d.created_by<>auth.uid() and s.manager_id is distinct from auth.uid()) then
    raise exception 'This native payment cannot be funded here' using errcode='42501';
  end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id',a.id,'label',a.label) order by a.label,a.id)
    from pras_private.treasury_accounts a where a.company_id=p_company and a.status='active' and a.account_type='bank'),'[]');
end;
$$;
revoke all on function public.budget_v2_pras_native_bank_funding_options(uuid,uuid) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_native_bank_funding_options(uuid,uuid) to authenticated;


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
    finance_actor := pras_private.native_payment_role(d,'finance',array['approve']);
    bank_upload := auth.uid()=old.bank_operator_id and pras_private.native_payment_role(d,'bank',array['upload']);
    bank_proof := auth.uid()=old.bank_operator_id and pras_private.native_payment_role(d,'bank',array['proof']);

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
    (p_action='withdrawn' and d.created_by=auth.uid() and d.native_company_id is null)
    or (p_action in ('returned','pending_treasury') and d.created_by<>auth.uid())
  ) for update;
  if not found then raise exception 'This action requires the requester or an independent Finance approver assigned to the company' using errcode='42501'; end if;
  select * into request from pras_private.payment_request_submissions where draft_id=p_id;
  if draft.version is distinct from p_version or request.status is distinct from 'pending_finance' then
    raise exception 'This payment request changed. Refresh the queue.' using errcode='P0001';
  end if;
  if p_action<>'withdrawn' then
    perform pras_private.require_bank_request_role(request.company_id,p_id,'finance','finance',array['approve'],true);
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

create or replace function public.budget_v2_pras_approve_funded_payment(p_id uuid,p_version integer,p_account uuid,p_note text)
returns void
language plpgsql security definer
set search_path = ''
as $$
declare
  item pras_private.payment_request_submissions%rowtype;
  draft pras_private.payment_drafts%rowtype;
  note text:=btrim(coalesce(p_note,''));
begin
  select s.* into item from pras_private.payment_request_submissions s where s.draft_id=p_id;
  if not found then raise exception 'Finance access is required for this request' using errcode='42501'; end if;
  perform pras_private.require_bank_request_role(item.company_id,p_id,'finance','finance',array['approve'],true);
  if length(note)>1000 then raise exception 'Review note is too long' using errcode='22023'; end if;
  select * into draft from pras_private.payment_drafts where id=p_id and created_by<>auth.uid() for update;
  if not found then raise exception 'An independent Finance approver is required' using errcode='42501'; end if;
  select * into item from pras_private.payment_request_submissions where draft_id=p_id;
  if draft.version is distinct from p_version or (item.status<>'pending_finance'
    and not(item.status='pending_treasury' and item.treasury_account_id is null)) then
    raise exception 'This payment request changed. Refresh the queue.' using errcode='P0001';
  end if;
  perform 1 from pras_private.treasury_accounts where id=p_account and company_id=item.company_id and status='active'
    and account_type=case draft.payment_method when 'cash' then 'cash' when 'bank_transfer' then 'bank' end;
  if not found then raise exception 'Select an approved funding account matching the payment method and company' using errcode='22023'; end if;

  update pras_private.payment_request_submissions set treasury_account_id=p_account,funding_selected_by=auth.uid() where draft_id=p_id;
  if item.status='pending_finance' then
    perform pras_private.finish_payment_finance(p_id,p_version,'pending_treasury',nullif(note,''));
  else
    perform pras_private.verify_payment_submission(draft,item.company_id);
    update pras_private.payment_drafts set version=version+1,updated_at=clock_timestamp() where id=p_id;
    insert into pras_private.payment_request_events(draft_id,event,actor_id,budget_id,amount_sar,note)
    values(p_id,'funding_selected',auth.uid(),item.budget_id,item.reserved_sar,nullif(note,''));
  end if;
end;
$$;

create or replace function public.budget_v2_pras_bank_dispatch_choices(p_company uuid,p_id uuid)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  perform pras_private.require_bank_request_role(p_company,p_id,'finance','finance',array['approve'],false);
  if not exists(select 1 from pras_private.payment_request_submissions s join pras_private.payment_drafts d on d.id=s.draft_id
    where s.company_id=p_company and s.draft_id=p_id and d.payment_method='bank_transfer'
      and s.status in ('pending_finance','pending_treasury') and d.created_by<>auth.uid()
      and pras_private.functional_draft_allowed(d.id,'initial_approval')) then
    raise exception 'Bank request is unavailable for this Finance approval' using errcode='42501';
  end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id',m.user_id,'name',m.display_name) order by m.display_name,m.user_id)
    from budget_v2.members m
    join pras_private.payment_request_submissions s on s.draft_id=p_id
    join pras_private.payment_drafts d on d.id=s.draft_id
    where m.active and m.removed_at is null
      and (s.native_request or m.system_admin
        or exists(select 1 from budget_v2.pras_portal_access p where p.user_id=m.user_id))
      and (s.native_request or exists(select from pras_private.beneficiary_review_roles r
        where r.company_id=p_company and r.role_code='treasury' and r.user_id=m.user_id))
      and m.user_id not in (d.created_by,auth.uid())
      and m.user_id is distinct from s.manager_id
      and (not s.native_request or exists(select from pras_private.central_effective e
        where e.member=m.user_id and e.company_id=p_company and e.portal='pras'
          and e.path=p_company::text||'/'||d.charged_department_id::text||'/pras/bank/upload')
        and exists(select from pras_private.central_effective e
          where e.member=m.user_id and e.company_id=p_company and e.portal='pras'
            and e.path=p_company::text||'/'||d.charged_department_id::text||'/pras/bank/proof'))),'[]'::jsonb);
end;
$$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_allocate_payment(p_company uuid, p_id uuid, p_version integer, p_movement text)
 RETURNS numeric
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  draft pras_private.payment_drafts%rowtype;
  item pras_private.payment_request_submissions%rowtype;
  account pras_private.treasury_accounts%rowtype;
  coverage numeric(14,2);
begin
  perform pras_private.require_bank_request_role(p_company,p_id,'treasury','bank',array['upload'],true);
  select d.* into draft from pras_private.payment_drafts d join pras_private.payment_request_submissions s
    on s.draft_id=d.id and s.company_id=p_company where d.id=p_id for update of d;
  if not found then raise exception 'This request is unavailable in the company' using errcode='42501'; end if;
  select * into item from pras_private.payment_request_submissions where draft_id=p_id;
  if (item.status='pending_executive' or (item.status='approved' and not item.executive_approval_required)) and item.treasury_by=auth.uid() and draft.version=p_version+1 and item.movement_type=p_movement then
    return item.covered_liquidity_sar;
  end if;
  if item.status is distinct from 'pending_treasury' or draft.version is distinct from p_version then
    raise exception 'This request changed. Refresh the Treasury queue.' using errcode='P0001';
  end if;
  if auth.uid() in (draft.created_by,item.finance_by,item.funding_selected_by) or pras_private.payment_backup_submitter(p_id) then
    raise exception 'An independent Treasury reviewer is required' using errcode='42501';
  end if;
  if p_movement is null or not(
    (draft.payment_method='cash' and p_movement='cash')
    or (draft.payment_method='bank_transfer' and p_movement in ('local','international','fast','sadad'))
  ) then raise exception 'Select a movement type matching the payment method' using errcode='22023'; end if;
  perform pras_private.verify_payment_submission(draft,p_company);

  select * into account from pras_private.treasury_accounts where id=item.treasury_account_id and company_id=p_company and status='active'
    and account_type=case draft.payment_method when 'cash' then 'cash' when 'bank_transfer' then 'bank' end for update;
  if not found then raise exception 'An approved funding account is required' using errcode='22023'; end if;
  coverage:=least(item.reserved_sar,greatest(account.balance_sar+pras_private.overdraft_limit(account.id,(now() at time zone 'Asia/Riyadh')::date)-account.minimum_sar-account.reserved_sar,0));
  update pras_private.treasury_accounts set reserved_sar=reserved_sar+coverage where id=account.id;
  update pras_private.payment_request_submissions set status=case when item.executive_approval_required then 'pending_executive' else 'approved' end,movement_type=p_movement,
    covered_liquidity_sar=coverage,treasury_by=auth.uid() where draft_id=p_id;
  update pras_private.payment_drafts set version=version+1,updated_at=clock_timestamp() where id=p_id;
  insert into pras_private.payment_request_events(draft_id,event,actor_id,budget_id,amount_sar,note)
  values(p_id,'treasury_allocated',auth.uid(),item.budget_id,coverage,'Movement: '||p_movement);
  return coverage;
end;
$function$;

create or replace function public.budget_v2_pras_record_payment_handoff(p_company uuid,p_id uuid,p_version integer,
  p_step text,p_reference text,p_bank_operation text,p_bank_beneficiary_name text)
returns void language plpgsql security definer set search_path='' as $$
declare
  method text;
  bank_name text:=nullif(btrim(p_bank_beneficiary_name),'');
begin
  if p_step='treasury' then
    perform pras_private.require_bank_request_role(p_company,p_id,'treasury','bank',array['upload'],true);
    select d.payment_method into method from pras_private.payment_drafts d
      join pras_private.payment_request_submissions s on s.draft_id=d.id and s.company_id=p_company
      where d.id=p_id for update of d;
    if method='bank_transfer' then
      if p_bank_operation is null or p_bank_operation not in ('internal','local','international','government','sadad','fast','payroll')
        or bank_name is null or length(bank_name)>180 or bank_name ~ '[[:cntrl:]]' then
        raise exception 'Enter the operation type and beneficiary name shown by the bank' using errcode='22023';
      end if;
      update pras_private.payment_request_submissions set bank_operation=p_bank_operation,
        bank_beneficiary_name=bank_name where draft_id=p_id;
    elsif p_bank_operation is not null or bank_name is not null then
      raise exception 'Bank details apply only to bank payments' using errcode='22023';
    end if;
  end if;
  -- The original function enforces role, version, independence, destination and liquidity.
  perform public.budget_v2_pras_confirm_payment_handoff(p_company,p_id,p_version,p_step,p_reference);
end;
$$;

create or replace function public.budget_v2_pras_confirm_payment_handoff(
  p_company uuid, p_id uuid, p_version integer, p_step text, p_reference text
) returns void language plpgsql security definer set search_path='' as $$
declare
  draft pras_private.payment_drafts%rowtype;
  item pras_private.payment_request_submissions%rowtype;
  today date:=(now() at time zone 'Asia/Riyadh')::date;
  reference_text text:=btrim(coalesce(p_reference,''));
  entry_event text;
begin
  if p_step is null or p_step not in ('treasury','bank') then
    raise exception 'Invalid payment stage' using errcode='22023';
  end if;
  perform pras_private.require_bank_request_role(p_company,p_id,
    case p_step when 'treasury' then 'treasury' else 'finance' end,
    case p_step when 'treasury' then 'bank' else 'finance' end,
    case p_step when 'treasury' then array['upload'] else array['approve'] end,true);
  select d.* into draft from pras_private.payment_drafts d join pras_private.payment_request_submissions s
    on s.draft_id=d.id and s.company_id=p_company where d.id=p_id for update of d;
  if not found then raise exception 'This request is unavailable in the company' using errcode='42501'; end if;
  select * into item from pras_private.payment_request_submissions where draft_id=p_id;
  if item.status is distinct from 'approved' or draft.version is distinct from p_version then
    raise exception 'This request changed. Refresh the queue.' using errcode='P0001';
  end if;
  if draft.created_by=auth.uid() or pras_private.payment_backup_submitter(p_id) then
    raise exception 'An independent assigned operator is required' using errcode='42501';
  end if;
  perform pras_private.verify_payment_submission(draft,p_company);
  if p_step='treasury' then
    if not pras_private.payment_execution_actor(auth.uid(),draft.created_by,item) then
      raise exception 'An independent Treasury operator is required' using errcode='42501';
    end if;
    if item.treasury_handoff_at is not null then raise exception 'Treasury already confirmed this payment'; end if;
    if draft.payment_method='cash' and item.scheduled_payment_on>today then
      raise exception 'Cash payment cannot be confirmed before its scheduled date' using errcode='22023';
    end if;
    if length(reference_text) not between 1 and 120 or reference_text ~ '[[:cntrl:]]' then
      raise exception 'Enter the bank submission or cash receipt reference' using errcode='22023';
    end if;
    perform 1 from pras_private.treasury_accounts a where a.id=item.treasury_account_id and a.company_id=p_company
      and a.status='active' and a.balance_sar+pras_private.overdraft_limit(a.id,today)-a.minimum_sar-a.reserved_sar
      +item.covered_liquidity_sar>=coalesce(item.fx_total_sar,draft.amount) for share;
    if not found then raise exception 'Full liquidity from the approved funding account is required' using errcode='22023'; end if;
    update pras_private.payment_request_submissions set treasury_handoff_reference=reference_text,
      treasury_handoff_by=auth.uid(),treasury_handoff_at=clock_timestamp() where draft_id=p_id;
    entry_event:=case when draft.payment_method='cash' then 'cash_payment_confirmed' else 'bank_submission_confirmed' end;
  else
    if draft.payment_method is distinct from 'bank_transfer' or item.treasury_handoff_at is null
      or item.bank_confirmed_at is not null or item.treasury_handoff_by=auth.uid() then
      raise exception 'Bank authorization must follow an independent Treasury submission' using errcode='22023';
    end if;
    update pras_private.payment_request_submissions set bank_confirmed_by=auth.uid(),bank_confirmed_at=clock_timestamp()
      where draft_id=p_id;
    entry_event:='bank_authorization_confirmed';
    reference_text:=item.treasury_handoff_reference;
  end if;
  update pras_private.payment_drafts set version=version+1,updated_at=clock_timestamp() where id=p_id;
  insert into pras_private.payment_request_events(draft_id,event,actor_id,budget_id,amount_sar,note)
    values(p_id,entry_event,auth.uid(),item.budget_id,item.reserved_sar,reference_text);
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
  perform pras_private.require_bank_request_role(p_company,p_id,'treasury','bank',array['proof'],not p_check);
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

create or replace function public.budget_v2_pras_record_external_executive_payment(
  p_company uuid,p_id uuid,p_version integer,p_executed_on date,p_reference text,
  p_proof_name text,p_proof_mime text,p_proof_base64 text,p_external_approval_reference text,
  p_rate numeric default null,p_fee numeric default null
) returns void language plpgsql security definer set search_path='' as $$
declare
  draft pras_private.payment_drafts%rowtype;
  item pras_private.payment_request_submissions%rowtype;
  ref text:=btrim(coalesce(p_external_approval_reference,''));
begin
  perform pras_private.require_bank_request_role(p_company,p_id,'treasury','bank',array['proof'],true);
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
  perform pras_private.require_bank_request_role(p_company,p_id,
    case when p_stage='authorize' then 'finance' else 'treasury' end,
    case when p_stage='authorize' then 'finance' else 'bank' end,
    case when p_stage='authorize' then array['approve'] when p_stage='execute' then array['proof'] else array['upload'] end,true);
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

create or replace function public.budget_v2_pras_decide_bank_posting(p_id uuid,p_version integer,p_action text,p_note text,
  p_name text default null,p_mime text default null,p_base64 text default null)
returns void language plpgsql security definer set search_path='' as $$
declare
  item record;
  result text;
  note text:=btrim(coalesce(p_note,''));
  verified_file bytea;
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then
    raise exception 'Verified Payments access required' using errcode='42501';
  end if;
  select d.created_by,s.company_id,s.budget_id,e.amount_sar,coalesce(a.status,'review') as stage,coalesce(a.version,0) as version
    into item from pras_private.payment_drafts d join pras_private.payment_request_submissions s on s.draft_id=d.id
    join pras_private.payment_executions e on e.draft_id=d.id left join pras_private.bank_accounting_review a on a.draft_id=d.id
    where d.id=p_id and d.deleted_at is null and d.payment_method='bank_transfer' and s.status='paid' for update of d;
  if not found or not pras_private.functional_draft_allowed(p_id) then raise exception 'Payment unavailable' using errcode='42501'; end if;
  -- Recheck the separate review row after taking the draft lock.
  select coalesce((select version from pras_private.bank_accounting_review where draft_id=p_id),0),
    coalesce((select status from pras_private.bank_accounting_review where draft_id=p_id),'review') into item.version,item.stage;
  if p_action='resubmit' then
    if item.created_by<>auth.uid() or item.stage<>'correction' then
      raise exception 'Only the creator may resubmit a returned file' using errcode='42501';
    end if;
    result:='review';
  elsif p_action in ('post','return') then
    perform pras_private.require_bank_request_role(item.company_id,p_id,'accounting','accounting',array['post'],false);
    if item.created_by=auth.uid() or item.stage<>'review' then
      raise exception 'An independent Accounting reviewer is required' using errcode='42501';
    end if;
    result:=case when p_action='post' then 'posted' else 'correction' end;
  else raise exception 'Invalid Accounting action' using errcode='22023';
  end if;
  if item.version is distinct from p_version or length(note) not between 1 and 1000 then
    raise exception 'Enter the posting reference or correction note. Refresh if the request changed.' using errcode='22023';
  end if;
  if p_name is not null or p_mime is not null or p_base64 is not null then
    if p_action<>'resubmit' or p_name is null or length(btrim(p_name)) not between 1 and 160
      or p_name ~ '[[:cntrl:]/]' or strpos(p_name,chr(92))>0 then
      raise exception 'Choose a valid supporting document' using errcode='22023';
    end if;
    verified_file:=pras_private.payment_execution_proof(p_base64,p_mime);
    if (select coalesce(sum(octet_length(bytes)),0) from pras_private.payment_documents where draft_id=p_id)
      + octet_length(verified_file)>20971520 then
      raise exception 'The request supports up to 20 MB of retained documents' using errcode='22023';
    end if;
    insert into pras_private.payment_documents(id,draft_id,filename,mime,bytes,uploaded_by)
      values(gen_random_uuid(),p_id,btrim(p_name),p_mime,verified_file,auth.uid());
  end if;
  insert into pras_private.bank_accounting_review(draft_id,status,version,note)
    values(p_id,result,item.version+1,note)
    on conflict (draft_id) do update set status=excluded.status,version=excluded.version,note=excluded.note;
  insert into pras_private.payment_request_events(draft_id,event,actor_id,budget_id,amount_sar,note)
    values(p_id,'bank_accounting_'||result,auth.uid(),item.budget_id,item.amount_sar,note);
end;
$$;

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
          and pras_private.native_payment_role(d,'finance',array['approve']) then 'view'
        when s.status in ('pending_treasury','approved','paid') and s.bank_operator_id=auth.uid()
          and pras_private.native_payment_role(d,'bank',array['upload','proof']) then 'view'
        when s.status='paid' and pras_private.native_payment_role(d,'accounting',array['post']) then 'view'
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


CREATE OR REPLACE FUNCTION public.budget_v2_pras_payment_finance_queue(p_company_id uuid, p_page integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare allow_legacy boolean;
begin
  allow_legacy:=pras_private.bank_queue_legacy_permission(p_company_id,'finance','finance',array['approve']);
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
    where s.company_id=p_company_id
      and ((s.native_request and pras_private.native_payment_role(d,'finance',array['approve']))
        or (not s.native_request and allow_legacy))
      and (pras_private.functional_draft_allowed(d.id,'initial_approval') or pras_private.functional_draft_allowed(d.id,'review')) and (s.status='pending_finance' or (s.status='pending_treasury' and s.treasury_account_id is null))
    order by s.submitted_at,d.id limit 26 offset 25*p_page
  )q),'[]'::jsonb);
end;
$function$
;

create or replace function public.budget_v2_pras_bank_authorization_queue(p_company uuid,p_page integer)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare allow_legacy boolean;
begin
  allow_legacy:=pras_private.bank_queue_legacy_permission(p_company,'finance','finance',array['approve']);
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.submitted_at,q.id) from (
    select (select dep.name from pras_private.departments dep where dep.id=d.charged_department_id) as department,d.project_name as project,d.id,d.version,s.reference,d.purpose,b.name as beneficiary,a.label as funding_account,
      s.treasury_handoff_reference,s.bank_operation,s.bank_beneficiary_name,s.scheduled_payment_on,s.submitted_at,coalesce(s.fx_total_sar,d.amount) as amount_sar
    from pras_private.payment_request_submissions s join pras_private.payment_drafts d on d.id=s.draft_id
    join pras_private.beneficiaries b on b.id=d.beneficiary_id
    join pras_private.treasury_accounts a on a.id=s.treasury_account_id
    where s.company_id=p_company and s.status='approved'
      and ((s.native_request and pras_private.native_payment_role(d,'finance',array['approve'])) or (not s.native_request and allow_legacy)) and d.payment_method='bank_transfer'
      and s.treasury_handoff_at is not null and s.bank_confirmed_at is null and (s.manager_id is null or s.bank_operation is not null)
    order by s.submitted_at,d.id limit 26 offset 25*p_page
  )q),'[]'::jsonb);
end;
$$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_treasury_payment_queue(p_company uuid, p_page integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare allow_legacy boolean;
begin
  allow_legacy:=pras_private.bank_queue_legacy_permission(p_company,'treasury','bank',array['upload']);
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.submitted_at,q.id) from (
    select d.id,d.version,(select b.name from pras_private.beneficiaries b where b.id=d.third_party_original_id) as third_party_original,d.purpose,d.payment_method,coalesce(s.fx_total_sar,d.amount)::text as amount_sar,d.currency,d.amount::text as original_amount,s.fx_estimated_fee::text,s.reference,s.submitted_at,a.label as account_label,s.executive_approval_required,
      greatest(a.balance_sar+pras_private.overdraft_limit(a.id,(now() at time zone 'Asia/Riyadh')::date)-a.minimum_sar-a.reserved_sar,0)::text as available_sar,
      a.status='active' and d.created_by<>auth.uid() and s.finance_by is distinct from auth.uid()
        and s.funding_selected_by is distinct from auth.uid() as actionable,
      pras_private.functional_draft_allowed(d.id,'review','new') as can_approve,
      pras_private.functional_draft_allowed(d.id,'review','edit') as can_return
    from pras_private.payment_request_submissions s join pras_private.payment_drafts d on d.id=s.draft_id
    join pras_private.treasury_accounts a on a.id=s.treasury_account_id
    where s.company_id=p_company and ((s.native_request and pras_private.native_payment_role(d,'bank',array['upload']))
      or (not s.native_request and allow_legacy)) and pras_private.functional_draft_allowed(d.id,'review') and s.status='pending_treasury' and (s.bank_operator_id is null or s.bank_operator_id=auth.uid())
    order by s.submitted_at,d.id limit 26 offset 25*p_page
  )q),'[]'::jsonb);
end;
$function$;

create or replace function public.budget_v2_pras_bank_sent_queue(p_company uuid,p_page integer)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare allow_legacy boolean;
begin
  allow_legacy:=pras_private.bank_queue_legacy_permission(p_company,'treasury','bank',array['upload','proof']);
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.treasury_handoff_at desc,q.id) from (
    select d.id,s.reference,d.purpose,b.name as beneficiary,s.treasury_handoff_reference,s.treasury_handoff_at,
      coalesce(s.fx_total_sar,d.amount)::text as amount_sar
    from pras_private.payment_request_submissions s join pras_private.payment_drafts d on d.id=s.draft_id
    left join pras_private.beneficiaries b on b.id=d.beneficiary_id
    where s.company_id=p_company and ((s.native_request and pras_private.native_payment_role(d,'bank',array['upload','proof']))
      or (not s.native_request and allow_legacy)) and d.payment_method='bank_transfer' and s.status='approved'
      and s.treasury_handoff_by=auth.uid() and s.bank_confirmed_at is null
    order by s.treasury_handoff_at desc,d.id limit 26 offset p_page*25
  )q),'[]'::jsonb);
end;
$$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_payment_execution_stage_queue(p_company uuid, p_page integer, p_stage text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare allow_legacy boolean;
begin
  allow_legacy:=pras_private.bank_queue_legacy_permission(p_company,'treasury','bank',
    case p_stage when 'treasury' then array['upload'] else array['proof'] end);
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
    where s.company_id=p_company and ((s.native_request and pras_private.native_payment_role(d,'bank',
      case p_stage when 'treasury' then array['upload'] else array['proof'] end)) or (not s.native_request and allow_legacy))
      and (s.bank_operator_id is null or s.bank_operator_id=auth.uid()) and pras_private.functional_draft_allowed(d.id,'review') and s.status in ('approved','paid')
    and ((p_stage='treasury' and s.status='approved' and s.treasury_handoff_at is null)
      or (p_stage='proof' and (s.status='approved' and (s.treasury_handoff_at is not null
        and (d.payment_method='cash' or s.bank_confirmed_at is not null)))))
    order by s.status='paid',s.submitted_at,d.id limit 26 offset 25*p_page
  )q),'[]'::jsonb);
end;
$function$;

create or replace function public.budget_v2_pras_bank_posting_action_queue(p_company uuid,p_page integer)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare allow_legacy boolean;
begin
  allow_legacy:=pras_private.bank_queue_legacy_permission(p_company,'accounting','accounting',array['post']);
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
      and ((s.native_request and pras_private.native_payment_role(d,'accounting',array['post']))
        or (not s.native_request and allow_legacy)) and pras_private.functional_draft_allowed(d.id)
      and s.company_id=p_company and d.created_by<>auth.uid()
      and coalesce(a.status,'review')='review'
    order by e.executed_on desc,d.id limit 26 offset p_page*25
  ) q),'[]'::jsonb);
end;
$$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_payment_proof(p_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  result jsonb;
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then
    raise exception 'A verified PRAS session is required' using errcode='42501';
  end if;
  select jsonb_build_object('name',e.proof_name,'mime',e.proof_mime,'content',encode(e.proof_bytes,'base64')) into result
  from pras_private.payment_executions e join pras_private.payment_request_submissions s on s.draft_id=e.draft_id
  join pras_private.payment_drafts d on d.id=e.draft_id
  where e.draft_id=p_id and (
    case when s.native_request then s.status='paid' and pras_private.functional_draft_allowed(d.id)
      and pras_private.payment_document_access(d.id) is not null
    else (
      (d.created_by=auth.uid() and (pras_private.admin_state()='ready' or pras_private.requester_center(d.cost_center_id))) or exists (
        select from pras_private.beneficiary_review_roles r where r.company_id=s.company_id
          and r.user_id=auth.uid() and r.role_code in ('treasury','finance','accounting')
      )
    ) and pras_private.functional_draft_allowed(d.id) end);
  if not found then raise exception 'Payment proof is unavailable for this user' using errcode='42501'; end if;
  return result;
end;
$function$
;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_payment_report_by(p_company uuid, p_view text, p_from date, p_to date, p_page integer, p_dimension text, p_term text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  allow_legacy boolean;
  from_at timestamptz;
  until_at timestamptz;
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then
    raise exception 'Verified Payments access is required' using errcode='42501';
  end if;
  select exists(select from pras_private.beneficiary_review_roles r where r.company_id=p_company
    and r.user_id=auth.uid() and r.role_code in ('finance','treasury','accounting')) into allow_legacy;
  if allow_legacy then perform pras_private.require_payment_report_access(p_company); end if;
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
      ((s.native_request and (pras_private.native_payment_role(d,'finance',array['approve'])
          or (s.status='paid' and pras_private.native_payment_role(d,'accounting',array['post'])))
        ) or (not s.native_request and allow_legacy and
          (s.status='paid' or pras_private.can_read_outstanding_bank_payments(p_company))))
      and pras_private.functional_draft_allowed(d.id)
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
