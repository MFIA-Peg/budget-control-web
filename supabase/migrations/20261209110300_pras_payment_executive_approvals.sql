alter table pras_private.beneficiary_review_roles
  drop constraint beneficiary_review_roles_role_code_check,
  add constraint beneficiary_review_roles_role_code_check check (role_code in ('treasury','finance','executive','executive_first','executive_second'));
alter table pras_private.beneficiary_role_requests
  drop constraint beneficiary_role_requests_requested_role_check,
  add constraint beneficiary_role_requests_requested_role_check check (requested_role in ('treasury','finance','executive','executive_first','executive_second','remove'));

alter table pras_private.payment_request_submissions
  drop constraint payment_request_submissions_status_check,
  drop constraint payment_request_submissions_check,
  drop constraint payment_request_submissions_check1,
  add column executive_first_by uuid,
  add column executive_second_by uuid,
  add constraint payment_request_submissions_status_check check (status in (
    'pending_finance','withdrawn','returned','pending_treasury','pending_executive','pending_executive_second','approved'
  )),
  add constraint pras_payment_budget_reservation_check check (
    (status in ('withdrawn','returned') and reserved_sar=0)
    or (status not in ('withdrawn','returned') and reserved_sar>0)
  ),
  add constraint pras_payment_allocation_state_check check (
    (status not in ('pending_executive','pending_executive_second','approved')
      and movement_type is null and covered_liquidity_sar is null and treasury_by is null)
    or (status in ('pending_executive','pending_executive_second','approved')
      and movement_type is not null and covered_liquidity_sar is not null and covered_liquidity_sar between 0 and reserved_sar
      and treasury_account_id is not null and treasury_by is not null)
  ),
  add constraint pras_payment_executive_decisions_check check (
    (status='approved' and executive_first_by is not null and executive_second_by is not null and executive_first_by<>executive_second_by)
    or (status='pending_executive_second' and executive_first_by is not null and executive_second_by is null)
    or (status not in ('approved','pending_executive_second') and executive_first_by is null and executive_second_by is null)
  );

create or replace function public.budget_v2_pras_set_beneficiary_role(p_company_id uuid,p_email text,p_role text)
returns boolean
language plpgsql security definer
set search_path = ''
as $$
declare
  actor uuid:=auth.uid();
  actor_name text;
  target uuid;
  target_name text;
  existing_role text;
  desired_role text;
  decision_time timestamptz:=clock_timestamp();
begin
  perform pras_private.require_admin();
  if not pras_private.recent_review_totp() then
    raise exception 'Verify your authenticator before changing a review role' using errcode='42501';
  end if;
  if p_role is null or p_role not in ('treasury','finance','executive','executive_first','executive_second','remove') then
    raise exception 'Select a valid role' using errcode='22023';
  end if;
  if not exists(select 1 from pras_private.companies where id=p_company_id) then
    raise exception 'Select an available company' using errcode='22023';
  end if;

  select m.user_id,m.display_name into target,target_name
  from budget_v2.members m join auth.users u on u.id=m.user_id
  where lower(u.email)=lower(btrim(p_email)) and m.removed_at is null
    and (p_role='remove' or (m.active and (m.system_admin or exists(
      select 1 from budget_v2.pras_portal_access p where p.user_id=m.user_id
    ))))
  for no key update of m;
  if target is null then
    raise exception 'Use the email of an eligible PRAS account' using errcode='22023';
  end if;

  select role_code into existing_role from pras_private.beneficiary_review_roles
    where company_id=p_company_id and user_id=target;
  desired_role:=nullif(p_role,'remove');

  update pras_private.beneficiary_role_requests
  set outcome='declined',decided_by=actor,decided_at=decision_time
  where company_id=p_company_id and target_id=target and outcome='pending';

  if existing_role is not distinct from desired_role then return false; end if;

  if desired_role is null then
    delete from pras_private.beneficiary_review_roles where company_id=p_company_id and user_id=target;
  else
    insert into pras_private.beneficiary_review_roles(company_id,user_id,role_code)
    values(p_company_id,target,desired_role)
    on conflict(company_id,user_id) do update set role_code=excluded.role_code;
  end if;

  select display_name into actor_name from budget_v2.members where user_id=actor;
  insert into pras_private.beneficiary_role_requests
    (company_id,target_id,target_name,requested_role,requested_by,requested_by_name,requested_at,outcome,decided_by,decided_at)
  values(p_company_id,target,target_name,p_role,actor,actor_name,decision_time,'approved',actor,decision_time);
  return true;
end;
$$;


create function pras_private.payment_executive_stage(p_company uuid,p_fresh boolean)
returns text
language plpgsql
set search_path = ''
as $$
declare
  assigned text;
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok()
    or (p_fresh and not pras_private.recent_review_totp()) then
    raise exception 'A verified PRAS session is required. Confirm your authenticator before taking action.' using errcode='42501';
  end if;
  if p_fresh then
    select role_code into assigned from pras_private.beneficiary_review_roles
    where company_id=p_company and user_id=auth.uid() for share;
  else
    select role_code into assigned from pras_private.beneficiary_review_roles
    where company_id=p_company and user_id=auth.uid();
  end if;
  if assigned is null or assigned not in ('executive_first','executive_second') then
    raise exception 'Executive approval access is required for this company' using errcode='42501';
  end if;
  return case assigned when 'executive_first' then 'pending_executive' else 'pending_executive_second' end;
end;
$$;

create function pras_private.payment_executive_independent(
  p_actor uuid,p_creator uuid,p_request pras_private.payment_request_submissions
)
returns boolean
language sql immutable
set search_path = ''
as $$
  select p_actor is not null and not exists (
    select 1 from unnest(array[p_creator,p_request.finance_by,p_request.funding_selected_by,
      p_request.treasury_by,p_request.executive_first_by,p_request.executive_second_by]) reviewer
    where reviewer=p_actor
  );
$$;
revoke all on function pras_private.payment_executive_stage(uuid,boolean),
  pras_private.payment_executive_independent(uuid,uuid,pras_private.payment_request_submissions) from public,anon,authenticated;

create function public.budget_v2_pras_payment_executive_queue(p_company uuid,p_page integer)
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
declare
  stage text:=pras_private.payment_executive_stage(p_company,false);
begin
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.submitted_at,q.id) from (
    select d.id,d.version,d.purpose,d.due_date,d.amount::text as amount_sar,s.reference,s.submitted_at,
      s.covered_liquidity_sar::text as covered_sar,
      (s.reserved_sar-s.covered_liquidity_sar)::text as shortfall_sar,
      b.name as beneficiary,c.code as cost_center,a.label as funding_account,s.movement_type,
      s.status,s.review_note,prior.display_name as first_approver,
      pras_private.payment_executive_independent(auth.uid(),d.created_by,s) as actionable,
      (b.status is distinct from 'approved' or coalesce(b.document_expiry < (now() at time zone 'Asia/Riyadh')::date,false)
        or a.status is distinct from 'active'
        or (d.payment_method='bank_transfer' and dest.status is distinct from 'approved')) as destination_blocked
    from pras_private.payment_request_submissions s
    join pras_private.payment_drafts d on d.id=s.draft_id
    join pras_private.cost_centers c on c.id=d.cost_center_id
    join pras_private.beneficiaries b on b.id=d.beneficiary_id
    join pras_private.treasury_accounts a on a.id=s.treasury_account_id
    left join pras_private.beneficiary_bank_accounts dest on dest.id=d.bank_account_id
    left join budget_v2.members prior on prior.user_id=s.executive_first_by
    where s.company_id=p_company and s.status=stage
    order by s.submitted_at,d.id limit 26 offset 25*p_page
  )q),'[]'::jsonb);
end;
$$;

create function public.budget_v2_pras_decide_payment_executive(p_company uuid,p_id uuid,p_version integer,p_decision text,p_note text)
returns void
language plpgsql security definer
set search_path = ''
as $$
declare
  stage text:=pras_private.payment_executive_stage(p_company,true);
  draft pras_private.payment_drafts%rowtype;
  item pras_private.payment_request_submissions%rowtype;
  note text:=btrim(coalesce(p_note,''));
  event_name text;
begin
  if p_decision is null or p_decision not in ('approve','return') or length(note)>1000 or (p_decision='return' and note='') then
    raise exception 'Select a valid decision and provide a reason for returning the request' using errcode='22023';
  end if;
  select d.* into draft from pras_private.payment_drafts d join pras_private.payment_request_submissions s
    on s.draft_id=d.id and s.company_id=p_company where d.id=p_id for update of d;
  if not found then raise exception 'This request is unavailable in the company' using errcode='42501'; end if;
  select * into item from pras_private.payment_request_submissions where draft_id=p_id;
  if not pras_private.payment_executive_independent(auth.uid(),draft.created_by,item) then
    raise exception 'An independent Executive approver is required for this request' using errcode='42501';
  end if;
  if item.status is distinct from stage or draft.version is distinct from p_version then
    raise exception 'This payment request changed or is awaiting a different approval stage. Refresh the queue.' using errcode='P0001';
  end if;

  if p_decision='return' then
    update pras_private.treasury_accounts set reserved_sar=reserved_sar-item.covered_liquidity_sar
    where id=item.treasury_account_id and company_id=p_company and reserved_sar>=item.covered_liquidity_sar;
    if not found then raise exception 'Treasury reservation is inconsistent. Refresh the request.' using errcode='P0001'; end if;
    update pras_private.payment_request_submissions set status='pending_finance',treasury_account_id=null,
      funding_selected_by=null,treasury_by=null,movement_type=null,covered_liquidity_sar=null,
      executive_first_by=null,executive_second_by=null,review_note=note where draft_id=p_id;
    event_name:=case stage when 'pending_executive' then 'executive_first_returned' else 'executive_second_returned' end;
  else
    perform pras_private.verify_payment_submission(draft,p_company);
    perform 1 from pras_private.treasury_accounts where id=item.treasury_account_id and company_id=p_company
      and status='active' and reserved_sar>=item.covered_liquidity_sar for share;
    if not found then raise exception 'The funding account is unavailable. Return the request to Finance.' using errcode='22023'; end if;

    if stage='pending_executive' then
      update pras_private.payment_request_submissions set status='pending_executive_second',
        executive_first_by=auth.uid(),review_note=nullif(note,'') where draft_id=p_id;
      event_name:='executive_first_approved';
    else
      update pras_private.payment_request_submissions set status='approved',
        executive_second_by=auth.uid(),review_note=nullif(note,'') where draft_id=p_id;
      event_name:='executive_second_approved';
    end if;
  end if;

  update pras_private.payment_drafts set version=version+1,updated_at=clock_timestamp() where id=p_id;
  insert into pras_private.payment_request_events(draft_id,event,actor_id,budget_id,amount_sar,note)
  values(p_id,event_name,auth.uid(),item.budget_id,item.reserved_sar,nullif(note,''));
end;
$$;

revoke all on function public.budget_v2_pras_payment_executive_queue(uuid,integer),
  public.budget_v2_pras_decide_payment_executive(uuid,uuid,integer,text,text) from public,anon;
grant execute on function public.budget_v2_pras_payment_executive_queue(uuid,integer),
  public.budget_v2_pras_decide_payment_executive(uuid,uuid,integer,text,text) to authenticated;
