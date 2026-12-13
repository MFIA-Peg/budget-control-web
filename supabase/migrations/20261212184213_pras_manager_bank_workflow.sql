-- New submissions follow manager review before Finance. Existing payment history keeps its original stages.
create table pras_private.payment_line_managers (
  company_id uuid not null references pras_private.companies(id),
  requester_id uuid not null references budget_v2.members(user_id),
  manager_id uuid not null references budget_v2.members(user_id),
  assigned_by uuid not null,
  assigned_at timestamptz not null default clock_timestamp(),
  primary key (company_id, requester_id),
  check (requester_id <> manager_id)
);
alter table pras_private.payment_line_managers enable row level security;
revoke all on pras_private.payment_line_managers from public, anon, authenticated;

alter table pras_private.payment_request_submissions
  add column manager_id uuid references budget_v2.members(user_id),
  add column manager_approved_at timestamptz,
  add column bank_operation text,
  add column bank_beneficiary_name text,
  drop constraint payment_request_submissions_status_check,
  add constraint payment_request_submissions_status_check check (status in (
    'pending_manager','pending_finance','withdrawn','returned','pending_treasury',
    'pending_executive','pending_executive_second','approved','paid'
  )),
  add constraint pras_payment_bank_operation_check check (bank_operation in (
    'internal','local','international','government','sadad','fast','payroll'
  ));

create function public.budget_v2_pras_set_line_manager(p_company uuid,p_requester text,p_manager text)
returns void language plpgsql security definer set search_path='' as $$
declare
  requester uuid;
  manager uuid;
begin
  perform pras_private.require_admin();
  if not pras_private.recent_review_totp() then
    raise exception 'Verify your authenticator before assigning a manager' using errcode='42501';
  end if;
  select m.user_id into requester from budget_v2.members m
    join auth.users u on u.id=m.user_id
    where lower(u.email)=lower(btrim(p_requester)) and m.active and m.removed_at is null;
  select m.user_id into manager from budget_v2.members m
    join auth.users u on u.id=m.user_id
    where lower(u.email)=lower(btrim(p_manager)) and m.active and m.removed_at is null
      and (m.system_admin or exists(select 1 from budget_v2.pras_portal_access a where a.user_id=m.user_id));
  if requester is null or manager is null or requester=manager
    or not exists(select 1 from pras_private.companies where id=p_company) then
    raise exception 'Choose a company and two different active users, including a manager with Payments access' using errcode='22023';
  end if;
  insert into pras_private.payment_line_managers(company_id,requester_id,manager_id,assigned_by)
  values(p_company,requester,manager,auth.uid())
  on conflict(company_id,requester_id) do update
    set manager_id=excluded.manager_id,assigned_by=excluded.assigned_by,assigned_at=clock_timestamp();
end;
$$;

create function pras_private.route_payment_to_manager()
returns trigger language plpgsql set search_path='' as $$
declare
  draft pras_private.payment_drafts%rowtype;
  candidates uuid[];
begin
  if new.status<>'pending_finance' then return new; end if;
  if tg_op='UPDATE' and old.status not in ('withdrawn','returned') then return new; end if;

  select * into strict draft from pras_private.payment_drafts where id=new.draft_id;
  if draft.payment_method='cash' then
    raise exception 'Cash payments must be submitted as one batch from the Cash Batches workspace' using errcode='22023';
  end if;
  if draft.project_id is null then
    select array_agg(a.manager_id) into candidates from pras_private.payment_line_managers a
    join budget_v2.members m on m.user_id=a.manager_id
    where a.company_id=new.company_id and a.requester_id=draft.created_by
      and m.active and m.removed_at is null and (m.system_admin or exists(
        select 1 from budget_v2.pras_portal_access p where p.user_id=m.user_id));
  else
    select array_agg(a.user_id) into candidates from budget_v2.pricing_project_managers a
    join budget_v2.members m on m.user_id=a.user_id
    where a.project_id=draft.project_id and a.user_id<>draft.created_by
      and m.active and m.removed_at is null and (m.system_admin or exists(
        select 1 from budget_v2.pras_portal_access p where p.user_id=m.user_id));
  end if;
  if cardinality(candidates) is distinct from 1 or candidates[1]=auth.uid() then
    raise exception 'Assign one independent active manager with Payments access before submitting this request' using errcode='22023';
  end if;

  new.status:='pending_manager';
  new.manager_id:=candidates[1];
  new.manager_approved_at:=null;
  new.bank_operation:=null;
  new.bank_beneficiary_name:=null;
  return new;
end;
$$;

-- Runs after the functional scope trigger, which validates the original requester action.
create trigger pras_manager_submission_route before insert or update of status on pras_private.payment_request_submissions
for each row execute function pras_private.route_payment_to_manager();

create function public.budget_v2_pras_manager_payment_queue(p_page integer,p_scope text default null)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok()
    or p_page is null or p_page not between 0 and 100000 then
    raise exception 'Verified Payments access and a valid page are required' using errcode='42501';
  end if;
  return coalesce((
    select jsonb_agg(to_jsonb(q) order by q.submitted_at,q.id) from (
      select d.id,d.version,s.reference,d.purpose,d.amount::text,d.currency,d.due_date,
        d.project_name,c.name as company,m.display_name as requester,b.name as beneficiary,s.submitted_at
      from pras_private.payment_request_submissions s
      join pras_private.payment_drafts d on d.id=s.draft_id
      join pras_private.companies c on c.id=s.company_id
      join budget_v2.members m on m.user_id=d.created_by
      left join pras_private.beneficiaries b on b.id=d.beneficiary_id
      where s.status='pending_manager' and s.manager_id=auth.uid()
        and (p_scope is null or p_scope=case when d.project_id is null then 'department' else 'project' end)
      order by s.submitted_at,d.id limit 26 offset 25*p_page
    ) q
  ),'[]'::jsonb);
end;
$$;

create function public.budget_v2_pras_decide_manager_payment(p_id uuid,p_version integer,p_approved boolean,p_note text)
returns void language plpgsql security definer set search_path='' as $$
declare
  draft pras_private.payment_drafts%rowtype;
  item pras_private.payment_request_submissions%rowtype;
  decision_note text:=nullif(btrim(p_note),'');
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok()
    or not pras_private.recent_review_totp() then
    raise exception 'Verify your authenticator before reviewing a payment' using errcode='42501';
  end if;
  select * into draft from pras_private.payment_drafts where id=p_id for update;
  select * into item from pras_private.payment_request_submissions where draft_id=p_id for update;
  if item.manager_id is distinct from auth.uid() or draft.created_by=auth.uid() then
    raise exception 'Only the assigned independent manager may review this payment' using errcode='42501';
  end if;
  if item.status is distinct from 'pending_manager' or draft.version is distinct from p_version then
    raise exception 'This request changed. Refresh the queue.' using errcode='P0001';
  end if;
  if p_approved is null or length(decision_note)>1000 or (not p_approved and decision_note is null) then
    raise exception 'Enter a return reason of at most 1,000 characters' using errcode='22023';
  end if;

  if not p_approved then
    update pras_private.payment_monthly_limits set reserved_sar=reserved_sar-item.reserved_sar
      where id=item.budget_id and reserved_sar>=item.reserved_sar;
    if not found then raise exception 'The budget reservation could not be released' using errcode='P0001'; end if;
  end if;
  update pras_private.payment_request_submissions
    set status=case when p_approved then 'pending_finance' else 'returned' end,
        manager_approved_at=case when p_approved then clock_timestamp() end,
        reserved_sar=case when p_approved then reserved_sar else 0 end,review_note=decision_note
    where draft_id=p_id;
  update pras_private.payment_drafts set version=version+1,updated_at=clock_timestamp() where id=p_id;
  insert into pras_private.payment_request_events(draft_id,event,actor_id,budget_id,amount_sar,note)
    values(p_id,case when p_approved then 'manager_approved' else 'manager_returned' end,
      auth.uid(),item.budget_id,item.reserved_sar,decision_note);
end;
$$;

revoke all on function pras_private.route_payment_to_manager(),
  public.budget_v2_pras_set_line_manager(uuid,text,text),
  public.budget_v2_pras_manager_payment_queue(integer,text),
  public.budget_v2_pras_decide_manager_payment(uuid,integer,boolean,text) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_set_line_manager(uuid,text,text),
  public.budget_v2_pras_manager_payment_queue(integer,text),
  public.budget_v2_pras_decide_manager_payment(uuid,integer,boolean,text) to authenticated;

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
  end if;
  return new;
end;
$function$;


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
      c.code as cost_center,b.name as beneficiary,a.bank_name,a.last_four,d.created_by<>auth.uid() as actionable,
      pras_private.functional_draft_allowed(d.id,'initial_approval','new') as can_approve,
      pras_private.functional_draft_allowed(d.id,'initial_approval','edit') as can_return,
      s.status as finance_status, s.review_note as funding_note,
      case when s.status='pending_finance' then ((s.manager_id is null and co.executive_approval_enabled) or d.third_party_original_id is not null) else s.executive_approval_required end as executive_approval_required
    from pras_private.payment_request_submissions s join pras_private.payment_drafts d on d.id=s.draft_id
    join pras_private.companies co on co.id=s.company_id
    join pras_private.cost_centers c on c.id=d.cost_center_id join pras_private.beneficiaries b on b.id=d.beneficiary_id
    left join pras_private.beneficiary_bank_accounts a on a.id=d.bank_account_id
    where s.company_id=p_company_id and (pras_private.functional_draft_allowed(d.id,'initial_approval') or pras_private.functional_draft_allowed(d.id,'review')) and (s.status='pending_finance' or (s.status='pending_treasury' and s.treasury_account_id is null))
    order by s.submitted_at,d.id limit 26 offset 25*p_page
  )q),'[]'::jsonb);
end;
$function$
;

create or replace function public.budget_v2_pras_bank_authorization_queue(p_company uuid,p_page integer)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  perform pras_private.treasury_require_role(p_company,'finance',false);
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.submitted_at,q.id) from (
    select d.id,d.version,s.reference,d.purpose,b.name as beneficiary,a.label as funding_account,
      s.treasury_handoff_reference,s.bank_operation,s.bank_beneficiary_name,s.scheduled_payment_on,s.submitted_at,coalesce(s.fx_total_sar,d.amount) as amount_sar
    from pras_private.payment_request_submissions s join pras_private.payment_drafts d on d.id=s.draft_id
    join pras_private.beneficiaries b on b.id=d.beneficiary_id
    join pras_private.treasury_accounts a on a.id=s.treasury_account_id
    where s.company_id=p_company and s.status='approved' and d.payment_method='bank_transfer'
      and s.treasury_handoff_at is not null and s.bank_confirmed_at is null and (s.manager_id is null or s.bank_operation is not null)
    order by s.submitted_at,d.id limit 26 offset 25*p_page
  )q),'[]'::jsonb);
end;
$$;

create function public.budget_v2_pras_record_payment_handoff(p_company uuid,p_id uuid,p_version integer,
  p_step text,p_reference text,p_bank_operation text,p_bank_beneficiary_name text)
returns void language plpgsql security definer set search_path='' as $$
declare
  method text;
  bank_name text:=nullif(btrim(p_bank_beneficiary_name),'');
begin
  if p_step='treasury' then
    perform pras_private.treasury_require_role(p_company,'treasury',true);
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

revoke all on function public.budget_v2_pras_confirm_payment_handoff(uuid,uuid,integer,text,text)
  from public,anon,authenticated;
revoke all on function public.budget_v2_pras_record_payment_handoff(uuid,uuid,integer,text,text,text,text)
  from public,anon,authenticated;
grant execute on function public.budget_v2_pras_record_payment_handoff(uuid,uuid,integer,text,text,text,text) to authenticated;


-- The cash batch is one approval record. Its movements and documents remain attached throughout.
create table pras_private.cash_batches (
  id uuid primary key,
  company_id uuid not null references pras_private.companies(id),
  center_id uuid not null references pras_private.cost_centers(id),
  project_id bigint references budget_v2.projects(id),
  created_by uuid not null references budget_v2.members(user_id),
  manager_id uuid not null references budget_v2.members(user_id),
  title text not null,
  status text not null check(status in ('manager','accounting_audit','finance','accounting_posting','returned')),
  total_sar numeric(14,2) not null check(total_sar>0),
  version integer not null default 1,
  note text,
  created_at timestamptz not null default clock_timestamp()
);
create index pras_cash_batches_queue on pras_private.cash_batches(company_id,status,created_at,id);
create table pras_private.cash_batch_movements (
  batch_id uuid not null references pras_private.cash_batches(id),
  line integer not null,
  movement_on date not null,
  beneficiary text not null,
  purpose text not null,
  amount_sar numeric(14,2) not null check(amount_sar>0),
  primary key(batch_id,line)
);
create table pras_private.cash_batch_documents (
  batch_id uuid not null,
  line integer not null,
  document_no integer not null,
  filename text not null,
  mime text not null,
  content bytea not null,
  primary key(batch_id,line,document_no),
  foreign key(batch_id,line) references pras_private.cash_batch_movements(batch_id,line)
);
create table pras_private.cash_batch_events (
  batch_id uuid not null references pras_private.cash_batches(id),
  version integer not null,
  actor uuid not null,
  status text not null,
  note text,
  recorded_at timestamptz not null default clock_timestamp(),
  primary key(batch_id,version)
);
alter table pras_private.cash_batches enable row level security;
alter table pras_private.cash_batch_movements enable row level security;
alter table pras_private.cash_batch_documents enable row level security;
alter table pras_private.cash_batch_events enable row level security;
revoke all on pras_private.cash_batches,pras_private.cash_batch_movements,pras_private.cash_batch_documents,
  pras_private.cash_batch_events from public,anon,authenticated;

create function pras_private.cash_batch_role(p_batch pras_private.cash_batches)
returns text language sql stable set search_path='' as $$
  select case
    when not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then null
    when p_batch.created_by=auth.uid() then 'creator'
    when p_batch.status='manager' and p_batch.manager_id=auth.uid() then 'manager'
    when p_batch.status in ('accounting_audit','accounting_posting') and p_batch.manager_id<>auth.uid()
      and pras_private.functional_center_allowed(p_batch.center_id,p_batch.project_id,null)
      and exists(select 1 from pras_private.beneficiary_review_roles r where r.company_id=p_batch.company_id
        and r.user_id=auth.uid() and r.role_code='accounting') then 'accounting'
    when p_batch.status='finance' and p_batch.manager_id<>auth.uid()
      and pras_private.functional_center_allowed(p_batch.center_id,p_batch.project_id,'initial_approval','new')
      and not exists(select 1 from pras_private.cash_batch_events e
        where e.batch_id=p_batch.id and e.status='finance' and e.actor=auth.uid())
      and exists(select 1 from pras_private.beneficiary_review_roles r where r.company_id=p_batch.company_id
        and r.user_id=auth.uid() and r.role_code='finance') then 'finance'
  end;
$$;

create function public.budget_v2_pras_cash_batch_workspace(p_page integer,p_scope text default null)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok()
    or p_page is null or p_page not between 0 and 100000 then
    raise exception 'Verified Payments access and a valid page are required' using errcode='42501';
  end if;
  return jsonb_build_object(
    'centers',coalesce((select jsonb_agg(jsonb_build_object('id',cc.id,'company',cc.company_id,
      'label',co.name||' · '||cc.code||' · '||cc.name,
      'projects',coalesce((select jsonb_agg(jsonb_build_object('id',p.id::text,'name',p.name) order by p.name)
        from pras_private.project_cost_centers l join budget_v2.projects p on p.id=l.project_id
        where l.cost_center_id=cc.id and l.active
          and pras_private.functional_center_allowed(cc.id,p.id,'review','new')),'[]'::jsonb),
      'without_project',pras_private.functional_center_allowed(cc.id,null,'review','new')
    ) order by co.name,cc.code)
    from pras_private.cost_centers cc join pras_private.companies co on co.id=cc.company_id
    where cc.department_id is not null and exists(select 1 from pras_private.beneficiary_review_roles r
      where r.company_id=cc.company_id and r.user_id=auth.uid() and r.role_code='treasury')
      and pras_private.functional_allowed(cc.company_id,cc.department_id,null,'review','new',true)), '[]'::jsonb),
    'batches',coalesce((select jsonb_agg(to_jsonb(q) order by q.created_at desc,q.id) from (
      select b.id,b.title,b.status,b.total_sar::text,b.version,b.note,b.created_at,
        pras_private.cash_batch_role(b) as role,cc.name as center,p.name as project
      from pras_private.cash_batches b join pras_private.cost_centers cc on cc.id=b.center_id
      left join budget_v2.projects p on p.id=b.project_id
      where pras_private.cash_batch_role(b) is not null
        and (p_scope is null or p_scope=case pras_private.cash_batch_role(b)
          when 'creator' then 'cash'
          when 'manager' then case when b.project_id is null then 'department' else 'project' end
          when 'finance' then 'initial'
          when 'accounting' then case when b.status='accounting_audit' then 'audit' else 'posting' end
        end)
      order by b.created_at desc,b.id limit 26 offset 25*p_page
    ) q),'[]'::jsonb));
end;
$$;

create function public.budget_v2_pras_submit_cash_batch(p_id uuid,p_center uuid,p_project bigint,p_title text,p_lines jsonb)
returns void language plpgsql security definer set search_path='' as $$
declare
  center pras_private.cost_centers%rowtype;
  managers uuid[];
  line record;
  attachment record;
  total numeric:=0;
  batch_title text:=nullif(btrim(p_title),'');
begin
  select * into center from pras_private.cost_centers where id=p_center and department_id is not null;
  if not found then raise exception 'Choose a company cost center' using errcode='22023'; end if;
  perform pras_private.treasury_require_role(center.company_id,'treasury',true);
  if not pras_private.functional_center_allowed(center.id,p_project,'review','new') then
    raise exception 'This cost center or project is outside your Treasury scope' using errcode='42501';
  end if;
  perform pras_private.payment_project_name(p_project,center.id);
  if p_id is null or batch_title is null or length(batch_title)>180 or jsonb_typeof(p_lines) is distinct from 'array'
    or octet_length(p_lines::text)>8388608 then
    raise exception 'Enter the batch title, movements and up to 6 MB of documents' using errcode='22023';
  end if;
  if jsonb_array_length(p_lines) not between 1 and 30 then
    raise exception 'Enter between 1 and 30 cash movements' using errcode='22023';
  end if;
  if p_project is null then
    select array_agg(distinct a.user_id) into managers from pras_private.functional_assignments a
    join pras_private.functional_roles r on r.id=a.role_id and r.name='Department Manager'
    join budget_v2.members m on m.user_id=a.user_id
    where a.company_id=center.company_id and a.project_id is null
      and (a.department_id is null or a.department_id=center.department_id)
      and (a.unit_id is null or exists(select 1 from pras_private.management_unit_departments ud
        where ud.company_id=a.company_id and ud.unit_id=a.unit_id and ud.department_id=center.department_id))
      and a.user_id<>auth.uid() and m.active and m.removed_at is null
      and (m.system_admin or exists(select 1 from budget_v2.pras_portal_access x where x.user_id=m.user_id));
  else
    select array_agg(a.user_id) into managers from budget_v2.pricing_project_managers a
    join budget_v2.members m on m.user_id=a.user_id
    where a.project_id=p_project and a.user_id<>auth.uid() and m.active and m.removed_at is null
      and (m.system_admin or exists(select 1 from budget_v2.pras_portal_access x where x.user_id=m.user_id));
  end if;
  if cardinality(managers) is distinct from 1 then
    raise exception 'Assign exactly one independent manager with Payments access to this department or project' using errcode='22023';
  end if;
  select sum((v->>'amount_sar')::numeric) into total from jsonb_array_elements(p_lines) as v;
  if total is null or not(total>0 and total<1000000000000) then
    raise exception 'Enter valid movement amounts' using errcode='22023';
  end if;
  insert into pras_private.cash_batches(id,company_id,center_id,project_id,created_by,manager_id,title,status,total_sar)
    values(p_id,center.company_id,center.id,p_project,auth.uid(),managers[1],batch_title,'manager',total);
  for line in select * from jsonb_array_elements(p_lines) with ordinality as l(data,n) loop
    if length(btrim(coalesce(line.data->>'beneficiary',''))) not between 1 and 180
      or length(btrim(coalesce(line.data->>'purpose',''))) not between 1 and 1000
      or coalesce(line.data->>'amount_sar','') !~ '^[0-9]{1,12}(\.[0-9]{1,2})?$'
      or not coalesce(isfinite((line.data->>'movement_on')::date),false)
      or jsonb_typeof(line.data->'documents') is distinct from 'array'
      or jsonb_array_length(line.data->'documents') not between 1 and 3 then
      raise exception 'Complete movement % and attach 1 to 3 supporting documents',line.n using errcode='22023';
    end if;
    insert into pras_private.cash_batch_movements(batch_id,line,movement_on,beneficiary,purpose,amount_sar)
      values(p_id,line.n,(line.data->>'movement_on')::date,btrim(line.data->>'beneficiary'),
        btrim(line.data->>'purpose'),(line.data->>'amount_sar')::numeric);
    for attachment in select * from jsonb_array_elements(line.data->'documents') with ordinality as a(data,n) loop
      if length(btrim(coalesce(attachment.data->>'name',''))) not between 1 and 160
        or (attachment.data->>'name') ~ '[[:cntrl:]/]' or strpos(attachment.data->>'name',chr(92))>0 then
        raise exception 'Enter a valid attachment filename' using errcode='22023';
      end if;
      insert into pras_private.cash_batch_documents(batch_id,line,document_no,filename,mime,content)
        values(p_id,line.n,attachment.n,btrim(attachment.data->>'name'),attachment.data->>'mime',
          pras_private.payment_execution_proof(attachment.data->>'base64',attachment.data->>'mime'));
    end loop;
  end loop;
  insert into pras_private.cash_batch_events(batch_id,version,actor,status)
    values(p_id,1,auth.uid(),'manager');
end;
$$;

create function public.budget_v2_pras_cash_batch_detail(p_id uuid)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
  item pras_private.cash_batches%rowtype;
begin
  select * into item from pras_private.cash_batches where id=p_id;
  if not found or pras_private.cash_batch_role(item) is null then
    raise exception 'This cash batch is unavailable to your account' using errcode='42501';
  end if;
  return jsonb_build_object('lines',coalesce((
    select jsonb_agg(to_jsonb(l) || jsonb_build_object('documents',coalesce((
      select jsonb_agg(jsonb_build_object('number',d.document_no,'filename',d.filename) order by d.document_no)
      from pras_private.cash_batch_documents d where d.batch_id=l.batch_id and d.line=l.line
    ),'[]'::jsonb)) order by l.line) from pras_private.cash_batch_movements l where l.batch_id=p_id
  ),'[]'::jsonb));
end;
$$;

create function public.budget_v2_pras_cash_batch_document(p_id uuid,p_line integer,p_document integer)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
  item pras_private.cash_batches%rowtype;
  result jsonb;
begin
  select * into item from pras_private.cash_batches where id=p_id;
  if not found or pras_private.cash_batch_role(item) is null then
    raise exception 'This cash batch is unavailable to your account' using errcode='42501';
  end if;
  select jsonb_build_object('filename',filename,'mime',mime,'base64',encode(content,'base64')) into result
    from pras_private.cash_batch_documents where batch_id=p_id and line=p_line and document_no=p_document;
  if result is null then raise exception 'Document unavailable' using errcode='22023'; end if;
  return result;
end;
$$;

create function public.budget_v2_pras_decide_cash_batch(p_id uuid,p_version integer,p_approved boolean,p_note text)
returns void language plpgsql security definer set search_path='' as $$
declare
  item pras_private.cash_batches%rowtype;
  actor_role text;
  next_status text;
  decision_note text:=nullif(btrim(p_note),'');
  budget record;
begin
  select * into item from pras_private.cash_batches where id=p_id for update;
  if not found then raise exception 'Cash batch unavailable' using errcode='42501'; end if;
  actor_role:=pras_private.cash_batch_role(item);
  if actor_role is null or actor_role='creator' or not pras_private.recent_review_totp()
    or item.status not in ('manager','accounting_audit','finance') then
    raise exception 'Verified approval access is required at this stage' using errcode='42501';
  end if;
  if item.version is distinct from p_version then
    raise exception 'The cash batch changed. Refresh the queue.' using errcode='P0001';
  end if;
  if p_approved is null or length(decision_note)>1000 or (not p_approved and decision_note is null) then
    raise exception 'Enter a return reason of at most 1,000 characters' using errcode='22023';
  end if;
  next_status:=case when not p_approved then 'returned' when item.status='manager' then 'accounting_audit'
    when item.status='accounting_audit' then 'finance' else 'accounting_posting' end;
  if next_status='accounting_posting' then
    perform pras_private.require_approval_amount(item.company_id,auth.uid(),item.total_sar);
    for budget in select date_trunc('month',l.movement_on::timestamp)::date as period,sum(l.amount_sar) as amount
      from pras_private.cash_batch_movements l where l.batch_id=p_id group by 1 order by 1
    loop
      perform pras_private.require_open_fiscal_date(item.company_id,budget.period);
      update pras_private.payment_monthly_limits b set spent_sar=b.spent_sar+budget.amount
        where b.cost_center_id=item.center_id and b.period=budget.period
          and b.spent_sar+b.reserved_sar+budget.amount<=b.limit_sar;
      if not found then
        raise exception 'Insufficient approved payment budget for %',budget.period using errcode='22023';
      end if;
    end loop;
  end if;
  update pras_private.cash_batches set status=next_status,version=version+1,note=decision_note where id=p_id;
  insert into pras_private.cash_batch_events(batch_id,version,actor,status,note)
    values(p_id,item.version+1,auth.uid(),next_status,decision_note);
end;
$$;

revoke all on function pras_private.cash_batch_role(pras_private.cash_batches),
  public.budget_v2_pras_cash_batch_workspace(integer,text),
  public.budget_v2_pras_submit_cash_batch(uuid,uuid,bigint,text,jsonb),
  public.budget_v2_pras_cash_batch_detail(uuid),
  public.budget_v2_pras_cash_batch_document(uuid,integer,integer),
  public.budget_v2_pras_decide_cash_batch(uuid,integer,boolean,text) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_cash_batch_workspace(integer,text),
  public.budget_v2_pras_submit_cash_batch(uuid,uuid,bigint,text,jsonb),
  public.budget_v2_pras_cash_batch_detail(uuid),
  public.budget_v2_pras_cash_batch_document(uuid,integer,integer),
  public.budget_v2_pras_decide_cash_batch(uuid,integer,boolean,text) to authenticated;

create function pras_private.can_read_outstanding_bank_payments(p_company uuid)
returns boolean language sql stable set search_path='' as $$
  select exists(select 1 from pras_private.beneficiary_review_roles
    where company_id=p_company and user_id=auth.uid() and role_code in ('finance','treasury'));
$$;
revoke all on function pras_private.can_read_outstanding_bank_payments(uuid) from public,anon,authenticated;

CREATE OR REPLACE FUNCTION pras_private.payment_document_access(p_draft uuid)
 RETURNS text
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  select case
    when not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then null
    when d.deleted_at is not null then null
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

CREATE OR REPLACE FUNCTION public.budget_v2_pras_payment_report(p_company uuid, p_view text, p_from date, p_to date, p_page integer)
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
    or p_page is null or p_page not between 0 and 100000 or p_from>p_to
    or p_from not between date '1900-01-01' and date '9999-12-31'
    or p_to not between date '1900-01-01' and date '9999-12-31' then
    raise exception 'Invalid payment report filters' using errcode='22023';
  end if;

  from_at := p_from::timestamp at time zone 'Asia/Riyadh';
  until_at := (p_to+1)::timestamp at time zone 'Asia/Riyadh';
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.report_date desc,q.id desc) from (
    select s.draft_id as id,s.reference,s.status,d.due_date,coalesce(e.amount_sar,s.fx_total_sar,d.amount)::text as amount_sar,
      c.code as cost_center,b.name as beneficiary,e.payment_reference,
      case when p_view='paid' then e.executed_on else (s.submitted_at at time zone 'Asia/Riyadh')::date end as report_date
    from pras_private.payment_request_submissions s
    join pras_private.payment_drafts d on d.id=s.draft_id
    join pras_private.cost_centers c on c.id=d.cost_center_id
    left join pras_private.beneficiaries b on b.id=d.beneficiary_id
    left join pras_private.payment_executions e on e.draft_id=s.draft_id
    where s.company_id=p_company and
      (s.status='paid' or pras_private.can_read_outstanding_bank_payments(p_company)) and pras_private.functional_draft_allowed(d.id) and (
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
    or p_dimension is null or p_dimension not in ('all','account','beneficiary','department','center')
    or length(coalesce(p_term,''))>150 or p_page is null or p_page not between 0 and 100000 or p_from>p_to
    or p_from not between date '1900-01-01' and date '9999-12-31'
    or p_to not between date '1900-01-01' and date '9999-12-31' then
    raise exception 'Invalid payment report filters' using errcode='22023';
  end if;

  from_at := p_from::timestamp at time zone 'Asia/Riyadh';
  until_at := (p_to+1)::timestamp at time zone 'Asia/Riyadh';
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.report_date desc,q.id desc) from (
    select s.draft_id as id,s.reference,s.status,d.due_date,coalesce(e.amount_sar,s.fx_total_sar,d.amount)::text as amount_sar,
      c.code as cost_center,c.department_name as department,b.name as beneficiary,a.label as funding_account,e.payment_reference,
      case when p_view='paid' then e.executed_on else (s.submitted_at at time zone 'Asia/Riyadh')::date end as report_date
    from pras_private.payment_request_submissions s
    join pras_private.payment_drafts d on d.id=s.draft_id
    join pras_private.cost_centers c on c.id=d.cost_center_id
    left join pras_private.beneficiaries b on b.id=d.beneficiary_id
    left join pras_private.payment_executions e on e.draft_id=s.draft_id
    left join pras_private.treasury_accounts a on a.id=s.treasury_account_id
    where s.company_id=p_company and
      (s.status='paid' or pras_private.can_read_outstanding_bank_payments(p_company)) and pras_private.functional_draft_allowed(d.id)
      and (p_dimension='all' or coalesce(btrim(p_term),'')='' or strpos(lower(coalesce(case p_dimension
        when 'account' then a.label when 'beneficiary' then b.name when 'department' then c.department_name
        when 'center' then c.code||' '||c.name end,'')),lower(btrim(p_term)))>0)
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

CREATE OR REPLACE FUNCTION public.budget_v2_pras_payment_report_history(p_company uuid, p_id uuid, p_before bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform pras_private.require_payment_report_access(p_company);
  return coalesce((select jsonb_agg(to_jsonb(q)-'sort_id' order by q.sort_id desc) from (
    select e.id as sort_id,e.id::text as cursor,e.event,e.recorded_at,e.note
    from pras_private.payment_request_events e
    join pras_private.payment_request_submissions s on s.draft_id=e.draft_id
    where s.company_id=p_company and
      (s.status='paid' or pras_private.can_read_outstanding_bank_payments(p_company)) and e.draft_id=p_id and pras_private.functional_draft_allowed(p_id) and (p_before is null or e.id<p_before)
    order by e.id desc limit 26
  )q),'[]'::jsonb);
end;
$function$
;
