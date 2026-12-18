-- Initial native bank route. Finance execution remains fail-closed until all downstream
-- native transitions are wired; the existing legacy workflow is unchanged.
alter table pras_private.payment_request_submissions
  alter column budget_id drop not null,
  add column native_request boolean not null default false,
  add constraint pras_legacy_budget_reference check(native_request=(budget_id is null));
alter table pras_private.payment_request_events alter column budget_id drop not null;

create function pras_private.native_payment_manager_candidates(p_draft pras_private.payment_drafts)
returns setof uuid language sql stable set search_path='' as $$
  select distinct e.member
  from pras_private.central_effective e
  where e.company_id=p_draft.native_company_id and e.portal='pras' and e.member<>p_draft.created_by
    and e.department_id=p_draft.charged_department_id::text
    and e.path=p_draft.native_company_id::text||'/'||p_draft.charged_department_id::text||'/pras/'||
      case when p_draft.project_id is null then 'manager/review' else 'project/review' end
    and (p_draft.project_id is null or exists(select from pras_private.project_manager_assignments a
      where a.company_id=p_draft.native_company_id and a.project_id=p_draft.project_id and a.user_id=e.member));
$$;
revoke all on function pras_private.native_payment_manager_candidates(pras_private.payment_drafts)
  from public,anon,authenticated;

create function pras_private.guard_native_submission_stage()
returns trigger language plpgsql set search_path='' as $$
declare d pras_private.payment_drafts%rowtype;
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
  raise exception 'This native payment workflow action is unavailable' using errcode='42501';
end;
$$;
revoke all on function pras_private.guard_native_submission_stage() from public,anon,authenticated;
create trigger a_pras_native_submission_stage before insert or update
  on pras_private.payment_request_submissions for each row execute function pras_private.guard_native_submission_stage();

create function public.budget_v2_pras_submit_native_bank(
  p_id uuid,p_version integer,p_quote uuid default null,p_fee numeric default null
) returns text language plpgsql security definer set search_path='' as $$
declare
  d pras_private.payment_drafts%rowtype;
  s pras_private.payment_request_submissions%rowtype;
  manager_ids uuid[];
  target_period date;
  budget_line uuid;
  equivalent numeric;
  quote pras_private.fx_rate_quotes%rowtype;
  rate_tolerance numeric;
  fee_tolerance numeric;
  ref text;
  company_code text;
  next_number bigint;
  y integer:=extract(year from now() at time zone 'Asia/Riyadh');
begin
  select * into d from pras_private.payment_drafts where id=p_id and native_company_id is not null
    and deleted_at is null and created_by=auth.uid() for update;
  if not found then raise exception 'Native bank draft unavailable' using errcode='42501'; end if;
  select * into s from pras_private.payment_request_submissions where draft_id=p_id for update;
  if not pras_private.may_file_department_payment(d.native_company_id,d.origin_department_id,d.charged_department_id,
    d.project_id,case when s.draft_id is null or s.status='pending_manager' and s.submitted_from_version=p_version
      then 'add' else 'edit' end)
    and not (s.native_request and s.status='pending_manager' and s.submitted_from_version=p_version
      and pras_private.may_file_department_payment(d.native_company_id,d.origin_department_id,d.charged_department_id,d.project_id,'edit')) then
    raise exception 'Filing this request is outside your permission' using errcode='42501';
  end if;
  if s.native_request and s.status='pending_manager' and s.submitted_from_version=p_version and d.version=p_version+1
    and s.fx_quote_id is not distinct from p_quote and s.fx_estimated_fee is not distinct from p_fee then
    return s.reference;
  end if;
  if d.version is distinct from p_version or (s.draft_id is not null and s.status<>'returned') then
    raise exception 'This native request changed. Reopen it.' using errcode='P0001';
  end if;
  if coalesce(to_jsonb(d)->>'native_payment_kind','direct')<>'direct'
    or d.payment_method is distinct from 'bank_transfer' or d.third_party_original_id is not null then
    raise exception 'Use a verified direct bank beneficiary for native direct payments' using errcode='22023';
  end if;
  perform pras_private.verify_payment_submission(d,d.native_company_id);
  if d.currency='SAR' then
    if p_quote is not null or p_fee is not null then raise exception 'SAR payments do not use FX fields' using errcode='22023'; end if;
    equivalent:=d.amount;
  else
    select * into quote from pras_private.latest_payment_quote(d.native_company_id,d.currency);
    if quote.id is null or quote.id is distinct from p_quote or p_fee is null or not (p_fee>=0 and p_fee<1000000000000)
      or p_fee<>round(p_fee,2) then
      raise exception 'Review the latest approved quote and enter the estimated fee in SAR' using errcode='22023';
    end if;
    equivalent:=round(d.amount*quote.sar_per_unit,2)+p_fee;
    if equivalent<=p_fee or equivalent>=1000000000000 then raise exception 'Invalid SAR equivalent' using errcode='22023'; end if;
    select fx_rate_tolerance_pct,fx_fee_tolerance_sar into rate_tolerance,fee_tolerance
    from pras_private.companies where id=d.native_company_id;
  end if;
  select array_agg(x) into manager_ids from pras_private.native_payment_manager_candidates(d) x;
  if cardinality(manager_ids) is distinct from 1 then
    raise exception 'Assign exactly one independent manager to this department or project' using errcode='22023';
  end if;
  target_period:=date_trunc('month',d.due_date::timestamp)::date;
  perform pras_private.require_open_fiscal_date(d.native_company_id,target_period);

  insert into pras_private.department_payment_budgets(company_id,department_id,project_id,kind,period)
  values(d.native_company_id,d.charged_department_id,d.project_id,'operating',target_period) on conflict do nothing;
  select b.id into strict budget_line from pras_private.department_payment_budgets b
    where b.company_id=d.native_company_id and b.department_id=d.charged_department_id
      and b.project_id is not distinct from d.project_id and b.kind='operating' and b.period=target_period
    for update;
  insert into pras_private.department_payment_budget_allocations as a(request_id,budget_id,amount_sar,state)
  values(p_id,budget_line,equivalent,'reserved')
  on conflict(request_id,budget_id) do update set amount_sar=excluded.amount_sar,state='reserved' where a.state='released';
  if not found then raise exception 'A live native budget allocation already exists' using errcode='P0001'; end if;

  ref:=s.reference;
  if ref is null then
    select code into strict company_code from pras_private.companies where id=d.native_company_id;
    insert into pras_private.payment_request_sequences as seq(company_id,fiscal_year,last_number)
      values(d.native_company_id,y,1) on conflict(company_id,fiscal_year)
      do update set last_number=seq.last_number+1 returning last_number into next_number;
    ref:=company_code||'-PAY-'||y||'-'||lpad(next_number::text,greatest(6,length(next_number::text)),'0');
    insert into pras_private.payment_request_submissions(
      draft_id,company_id,reference,budget_id,native_request,reserved_sar,status,manager_id,submitted_at,
      submitted_from_version,fx_quote_id,fx_estimated_fee,fx_total_sar,fx_rate_tol,fx_fee_tol)
    values(p_id,d.native_company_id,ref,null,true,equivalent,'pending_manager',manager_ids[1],clock_timestamp(),
      p_version,p_quote,p_fee,case when p_quote is not null then equivalent end,rate_tolerance,fee_tolerance);
  else
    update pras_private.payment_request_submissions set reserved_sar=equivalent,status='pending_manager',
      manager_id=manager_ids[1],manager_approved_at=null,submitted_at=clock_timestamp(),submitted_from_version=p_version,
      review_note=null,fx_quote_id=p_quote,fx_estimated_fee=p_fee,fx_total_sar=case when p_quote is not null then equivalent end,
      fx_rate_tol=rate_tolerance,fx_fee_tol=fee_tolerance
    where draft_id=p_id;
  end if;
  update pras_private.payment_drafts set version=version+1,updated_at=clock_timestamp() where id=p_id;
  insert into pras_private.payment_request_events(draft_id,event,actor_id,budget_id,amount_sar)
    values(p_id,case when s.draft_id is null then 'submitted' else 'resubmitted' end,auth.uid(),null,equivalent);
  return ref;
end;
$$;
revoke all on function public.budget_v2_pras_submit_native_bank(uuid,integer,uuid,numeric) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_submit_native_bank(uuid,integer,uuid,numeric) to authenticated;

create function public.budget_v2_pras_decide_native_manager(
  p_id uuid,p_version integer,p_approved boolean,p_note text
) returns void language plpgsql security definer set search_path='' as $$
declare
  d pras_private.payment_drafts%rowtype;
  s pras_private.payment_request_submissions%rowtype;
  note_text text:=nullif(btrim(p_note),'');
  changed integer;
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then
    raise exception 'Verified Payments access is required' using errcode='42501';
  end if;
  select * into d from pras_private.payment_drafts where id=p_id and native_company_id is not null for update;
  select * into s from pras_private.payment_request_submissions where draft_id=p_id and native_request for update;
  if d.id is null or s.manager_id is distinct from auth.uid()
    or not exists(select from pras_private.native_payment_manager_candidates(d) x where x=auth.uid()) then
    raise exception 'Only the assigned independent manager can review this native payment' using errcode='42501';
  end if;
  if s.status is distinct from 'pending_manager' or d.version is distinct from p_version then
    raise exception 'This request changed. Refresh the queue.' using errcode='P0001';
  end if;
  if p_approved is null or length(note_text)>1000 or (not p_approved and note_text is null) then
    raise exception 'Enter a return reason of at most 1,000 characters' using errcode='22023';
  end if;
  if not p_approved then
    update pras_private.department_payment_budget_allocations set state='released'
    where request_id=p_id and state='reserved';
    get diagnostics changed=row_count;
    if changed<>1 then raise exception 'Native reservation could not be released' using errcode='P0001'; end if;
  end if;
  update pras_private.payment_request_submissions set
    status=case when p_approved then 'pending_finance' else 'returned' end,
    manager_approved_at=case when p_approved then clock_timestamp() end,
    reserved_sar=case when p_approved then reserved_sar else 0 end,review_note=note_text
  where draft_id=p_id;
  update pras_private.payment_drafts set version=version+1,updated_at=clock_timestamp() where id=p_id;
  insert into pras_private.payment_request_events(draft_id,event,actor_id,budget_id,amount_sar,note)
    values(p_id,case when p_approved then 'manager_approved' else 'manager_returned' end,
      auth.uid(),null,s.reserved_sar,note_text);
end;
$$;
revoke all on function public.budget_v2_pras_decide_native_manager(uuid,integer,boolean,text) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_decide_native_manager(uuid,integer,boolean,text) to authenticated;

create function pras_private.guard_native_budget_event()
returns trigger language plpgsql set search_path='' as $$
begin
  if (new.budget_id is null) is distinct from coalesce((
    select s.native_request from pras_private.payment_request_submissions s where s.draft_id=new.draft_id
  ),false) then
    raise exception 'Event budget generation does not match the request' using errcode='23514';
  end if;
  return new;
end;
$$;
revoke all on function pras_private.guard_native_budget_event() from public,anon,authenticated;
create trigger a_pras_native_budget_event before insert or update of draft_id,budget_id
  on pras_private.payment_request_events for each row execute function pras_private.guard_native_budget_event();

create or replace function pras_private.guard_functional_payment_stage()
returns trigger language plpgsql set search_path='' as $$
declare
  phase text;
  action text;
begin
  if exists(select 1 from pras_private.payment_drafts where id=new.draft_id and deleted_at is not null) then
    raise exception 'The draft has been deleted' using errcode='42501';
  end if;
  if tg_op='UPDATE' and old.status='pending_manager' and new.status in ('pending_finance','returned')
    and old.manager_id=auth.uid() then
    return new;
  end if;
  if new.native_request then return new; end if; -- independently checked by guard_native_submission_stage
  if not pras_private.functional_managed() then return new; end if;
  if tg_op='INSERT' then
    -- The existing submission RPC uses INSERT ON CONFLICT for resubmission.
    action:=case when exists(select 1 from pras_private.payment_request_submissions where draft_id=new.draft_id)
      then 'edit' else 'new' end;
    if not pras_private.functional_draft_allowed(new.draft_id,'create',action) then
      raise exception 'This request is outside your functional scope' using errcode='42501';
    end if;
    return new;
  end if;

  if new.status is distinct from old.status then
    case
      when old.status in ('returned','withdrawn') and new.status='pending_finance' then
        phase:='create'; action:='edit';
      when new.status='withdrawn' then phase:='create'; action:='edit';
      when old.status='pending_finance' then phase:='initial_approval'; action:=case when new.status='pending_treasury' then 'new' else 'edit' end;
      when old.status='pending_treasury' then phase:='review'; action:=case when new.status in ('pending_executive','approved') then 'new' else 'edit' end;
      when old.status in ('pending_executive','pending_executive_second') then
        phase:='final_approval'; action:=case when new.status in ('pending_executive_second','approved') then 'new' else 'edit' end;
      when old.status='approved' then phase:='review'; action:=case when new.status='paid' then 'new' else 'edit' end;
      else phase:='review'; action:='edit';
    end case;
  elsif (new.funding_selected_by is distinct from old.funding_selected_by and new.funding_selected_by is not null)
    or (new.scheduled_payment_on is distinct from old.scheduled_payment_on and new.scheduled_payment_on is not null)
    then phase:='initial_approval'; action:='new';
  elsif new.bank_confirmed_at is distinct from old.bank_confirmed_at and new.bank_confirmed_at is not null then phase:='initial_approval'; action:='new';
  elsif new.treasury_handoff_at is distinct from old.treasury_handoff_at and new.treasury_handoff_at is not null then phase:='review'; action:='new';
  else return new;
  end if;
  if not pras_private.functional_draft_allowed(new.draft_id,phase,action) then
    raise exception 'Your functional role does not allow this workflow action in the request scope' using errcode='42501';
  end if;
  return new;
end;
$$;

create or replace function pras_private.guard_central_review() returns trigger
language plpgsql security definer set search_path='' as $$
declare
  project bigint;
  department bigint;
  center uuid;
  duty text;
  op text;
begin
  if not exists(select from pras_private.central_managed m where m.member=auth.uid()
      and m.portal=case when tg_table_name='pricing_review_rounds' then 'pricing' else 'pras' end) then return null; end if;
  if tg_table_name='pricing_review_rounds' then
    select project_id,department_id into project,department from budget_v2.pricing_comparisons
      where id=new.comparison_id;
    if tg_op='UPDATE' and new.issued_at is distinct from old.issued_at and new.issued_at is not null then
      if auth.uid()=new.finance_id then raise exception 'Issuer must be independent' using errcode='42501'; end if;
      duty := 'issuer'; op := 'issue';
    elsif tg_op='INSERT' then
      duty := 'reviewer';
      op := case when new.purchasing_outcome='returned' then 'return' else 'review' end;
    else
      duty := 'approver';
      op := 'approve';
    end if;
    perform pras_private.check_central_action('pricing',duty,op,null,project,department);
  else
    if exists(select from pras_private.payment_drafts d where d.id=new.draft_id and d.native_company_id is not null) then
      return null; -- native stage changes enforced by the native submission guard
    end if;
    select cost_center_id,project_id into center,project from pras_private.payment_drafts where id=new.draft_id;
    if new.event in ('manager_approved','manager_returned') then
      duty := case when project is null then 'manager' else 'project' end; op := 'review';
    elsif new.event='treasury_allocated' then
      duty := 'treasury'; op := 'add';
    elsif new.event='treasury_returned' then
      duty := 'treasury'; op := 'edit';
    elsif new.event in ('executive_first_approved','executive_second_approved','executive_first_returned','executive_second_returned') then
      duty := 'final'; op := 'approve';
    elsif new.event='bank_submission_confirmed' then
      duty := 'bank'; op := 'upload';
    elsif new.event='cash_payment_confirmed' then
      duty := 'cash'; op := 'add';
    elsif left(new.event,16)='bank_accounting_' then
      duty := 'accounting'; op := 'post';
    else return null;
    end if;
    perform pras_private.check_central_action('pras',duty,op,center,null,null);
  end if;
  return null;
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

create or replace function pras_private.capture_payment_first_submission() returns trigger
language plpgsql security definer set search_path='' as $$
begin
  if new.event<>'submitted' or exists(
    select 1 from pras_private.payment_request_events e
    where e.draft_id=new.draft_id and e.event in ('submitted','resubmitted') and e.id<>new.id
  ) then return new; end if;
  insert into pras_private.payment_first_submissions(draft_id,snapshot,document_ids)
  select d.id,jsonb_build_object('reference',s.reference,'submitted_at',new.recorded_at,
    'initiator',m.display_name,'amount',to_jsonb(d)->'amount',
    'currency',coalesce(to_jsonb(d)->'currency',to_jsonb(d)->'currency_code'),
    'beneficiary',b.name,
    'purpose',to_jsonb(d)->'purpose','company_id',s.company_id,'department',department_row.name,'project',d.project_name),
    coalesce((select array_agg(a.id order by a.uploaded_at,a.id) from pras_private.payment_documents a
      where a.draft_id=d.id and a.withdrawn_at is null),'{}'::uuid[])
  from pras_private.payment_drafts d join pras_private.payment_request_submissions s on s.draft_id=d.id
  left join pras_private.departments department_row on department_row.id=coalesce(d.charged_department_id,
    (select c.department_id from pras_private.cost_centers c where c.id=d.cost_center_id and c.company_id=s.company_id))
  left join pras_private.beneficiaries b on b.id=d.beneficiary_id and b.company_id=s.company_id
  left join budget_v2.members m on m.user_id=new.actor_id where d.id=new.draft_id
  on conflict(draft_id) do nothing;
  return new;
end $$;

create or replace function public.budget_v2_pras_manager_payment_queue(p_page integer,p_scope text default null)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok()
    or p_page is null or p_page not between 0 and 100000 then
    raise exception 'Verified Payments access and a valid page are required' using errcode='42501';
  end if;
  return coalesce((
    select jsonb_agg(to_jsonb(q) order by q.submitted_at,q.id) from (
      select d.id,d.version,s.reference,d.purpose,d.amount::text,d.currency,d.due_date,
        d.project_name,c.name as company,m.display_name as requester,b.name as beneficiary,s.submitted_at,
        s.native_request,dep.name as department,
        case when s.native_request and p_scope='department' and d.project_id is null then
          pras_private.native_payment_budget_advisory(s.company_id,d.charged_department_id,null,'operating',
            date_trunc('month',d.due_date::timestamp)::date,d.id,coalesce(s.fx_total_sar,d.amount)) end as budget_advisory
      from pras_private.payment_request_submissions s
      join pras_private.payment_drafts d on d.id=s.draft_id
      join pras_private.companies c on c.id=s.company_id
      join budget_v2.members m on m.user_id=d.created_by
      left join pras_private.beneficiaries b on b.id=d.beneficiary_id
      left join pras_private.departments dep on dep.id=d.charged_department_id
      where s.status='pending_manager' and s.manager_id=auth.uid()
        and (not s.native_request or exists(select from pras_private.native_payment_manager_candidates(d) x where x=auth.uid()))
        and (p_scope is null or p_scope=case when d.project_id is null then 'department' else 'project' end)
      order by s.submitted_at,d.id limit 26 offset 25*p_page
    ) q
  ),'[]'::jsonb);
end;
$$;
