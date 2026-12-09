-- Per-action PRAS backup. Never replace the authenticated actor or give permanent role grants.
create table pras_private.payment_workflow_backup_log (
  id bigint generated always as identity primary key,
  company_id uuid not null references pras_private.companies(id),
  draft_id uuid not null,
  actor_id uuid not null,
  prior_user_id uuid,
  prior_role text not null check (prior_role in ('requester','finance','treasury','executive_first','executive_second')),
  prior_stage text not null,
  action_code text not null,
  reason text not null check (length(reason) between 1 and 1000 and reason ~ '[^[:space:]]'),
  version_before integer not null,
  occurred_at timestamptz not null default clock_timestamp(),
  invocation_xid bigint not null,
  active boolean not null default true,
  unique(draft_id,version_before)
);
alter table pras_private.payment_workflow_backup_log enable row level security;
revoke all on pras_private.payment_workflow_backup_log from public,anon,authenticated;
create index pras_payment_backup_invocation_idx on pras_private.payment_workflow_backup_log(invocation_xid,actor_id) where active;
create index pras_payment_backup_company_idx on pras_private.payment_workflow_backup_log(company_id,id desc);

create function pras_private.payment_backup_company(p_company uuid)
returns boolean language sql stable set search_path='' as $$
  select exists (
    select 1 from budget_v2.members m join pras_private.companies c on c.id=p_company
    where m.user_id=auth.uid() and m.active and m.removed_at is null and (
      m.system_admin or exists(
        select 1 from pras_private.beneficiary_review_roles r where r.company_id=c.id and r.user_id=m.user_id and r.role_code='finance'
      )
    )
  ) and public.budget_v2_pras_access() and pras_private.review_mfa_ok();
$$;

create function pras_private.payment_backup_role(p_company uuid,p_role text,p_draft uuid)
returns boolean language sql stable set search_path='' as $$
  select exists (
    select 1 from pras_private.payment_workflow_backup_log l
    where l.invocation_xid=txid_current_if_assigned() and l.active and l.actor_id=auth.uid()
      and (p_company is null or l.company_id=p_company) and l.prior_role=p_role
      and (p_draft is null or l.draft_id=p_draft)
  );
$$;

-- PRAS events attribute a submitted request to both its owner and the actual submission actor.
-- Do not let a backup requester become an independent reviewer of their own submission.
create function pras_private.payment_backup_submitter(p_draft uuid)
returns boolean language sql stable set search_path='' as $$
  select exists(select 1 from pras_private.payment_workflow_backup_log l
    where l.draft_id=p_draft and l.action_code='submit_request' and l.actor_id=auth.uid() and not l.active);
$$;

revoke all on function pras_private.payment_backup_company(uuid),
  pras_private.payment_backup_role(uuid,text,uuid),pras_private.payment_backup_submitter(uuid) from public,anon,authenticated;

-- Patch only the existing permission predicates, leaving payment logic in one place.
-- Fail if parallel work moved a predicate, instead of replacing newer workflow logic.
do $patch$
declare
  edit record;
  definition text;
begin
  for edit in select * from (values
    ('pras_private.treasury_require_role(uuid,text,boolean)',
      'if not found then raise exception ''This action requires the assigned role for this company''',
      'if not found and not pras_private.payment_backup_role(p_company,p_role,null) then raise exception ''This action requires the assigned role for this company'''),
    ('pras_private.payment_executive_stage(uuid,boolean)',
      'if assigned is null or assigned not in (''executive_first'',''executive_second'') then',
      'if pras_private.payment_backup_role(p_company,''executive_first'',null) then assigned:=''executive_first'';
       elsif pras_private.payment_backup_role(p_company,''executive_second'',null) then assigned:=''executive_second''; end if;
       if assigned is null or assigned not in (''executive_first'',''executive_second'') then'),
    ('public.budget_v2_pras_submit_payment(uuid,integer)',
      'perform pras_private.require_requester();
  select * into draft from pras_private.payment_drafts where id=p_id and created_by=auth.uid() for update;',
      'if not pras_private.payment_backup_role(null,''requester'',p_id) then perform pras_private.require_requester(); end if;
       select * into draft from pras_private.payment_drafts where id=p_id and (created_by=auth.uid() or pras_private.payment_backup_role(null,''requester'',p_id)) for update;'),
    ('public.budget_v2_pras_submit_payment(uuid,integer)',
      'if not pras_private.requester_center(draft.cost_center_id) then',
      'if not pras_private.requester_center(draft.cost_center_id) and not pras_private.payment_backup_role(null,''requester'',p_id) then'),
    ('public.budget_v2_pras_approve_funded_payment(uuid,integer,uuid,text)',
      's.draft_id=p_id and exists (
    select 1 from pras_private.beneficiary_review_roles r where r.company_id=s.company_id and r.user_id=auth.uid() and r.role_code=''finance''
  );',
      's.draft_id=p_id and (pras_private.payment_backup_role(s.company_id,''finance'',p_id) or exists (
       select 1 from pras_private.beneficiary_review_roles r where r.company_id=s.company_id and r.user_id=auth.uid() and r.role_code=''finance''
       ));'),
    ('public.budget_v2_pras_approve_funded_payment(uuid,integer,uuid,text)',
      'where id=p_id and created_by<>auth.uid() for update;',
      'where id=p_id and created_by<>auth.uid() and not pras_private.payment_backup_submitter(p_id) for update;'),
    ('pras_private.finish_payment_finance(uuid,integer,text,text)',
      'and exists (select 1 from pras_private.payment_request_submissions s join pras_private.beneficiary_review_roles r
        on r.company_id=s.company_id and r.user_id=auth.uid() and r.role_code=''finance'' where s.draft_id=d.id))',
      'and not pras_private.payment_backup_submitter(p_id)
       and (pras_private.payment_backup_role(null,''finance'',p_id) or exists
         (select 1 from pras_private.payment_request_submissions s join pras_private.beneficiary_review_roles r
          on r.company_id=s.company_id and r.user_id=auth.uid() and r.role_code=''finance'' where s.draft_id=d.id)))'),
    ('pras_private.finish_payment_finance(uuid,integer,text,text)',
      'if not found then raise exception ''Finance approval access is required''',
      'if not found and not pras_private.payment_backup_role(request.company_id,''finance'',p_id) then raise exception ''Finance approval access is required'''),
    ('public.budget_v2_pras_allocate_payment(uuid,uuid,integer,text)',
      'if auth.uid() in (draft.created_by,item.finance_by,item.funding_selected_by) then',
      'if auth.uid() in (draft.created_by,item.finance_by,item.funding_selected_by) or pras_private.payment_backup_submitter(p_id) then'),
    ('public.budget_v2_pras_return_treasury_payment(uuid,uuid,integer,text)',
      'if auth.uid() in (draft.created_by,item.finance_by,item.funding_selected_by) then',
      'if auth.uid() in (draft.created_by,item.finance_by,item.funding_selected_by) or pras_private.payment_backup_submitter(p_id) then'),
    ('public.budget_v2_pras_decide_payment_executive(uuid,uuid,integer,text,text)',
      'if not pras_private.payment_executive_independent(auth.uid(),draft.created_by,item) then',
      'if not pras_private.payment_executive_independent(auth.uid(),draft.created_by,item) or pras_private.payment_backup_submitter(p_id) then'),
    ('public.budget_v2_pras_record_executed_payment(uuid,uuid,integer,date,text,text,text,text)',
      'if not pras_private.payment_execution_actor(auth.uid(),draft.created_by,item) then',
      'if not pras_private.payment_execution_actor(auth.uid(),draft.created_by,item) or pras_private.payment_backup_submitter(p_id) then'),
    ('public.budget_v2_pras_return_approved_payment(uuid,uuid,integer,text)',
      'if not pras_private.payment_execution_actor(auth.uid(),draft.created_by,item) then',
      'if not pras_private.payment_execution_actor(auth.uid(),draft.created_by,item) or pras_private.payment_backup_submitter(p_id) then')
  ) p(signature,existing,replacement) loop
    select pg_get_functiondef(edit.signature::regprocedure) into definition;
    if strpos(definition,edit.existing)=0 or
      length(definition)-length(replace(definition,edit.existing,''))<>length(edit.existing) then
      raise exception 'PRAS payment backup requires rebase: %',edit.signature;
    end if;
    execute replace(definition,edit.existing,edit.replacement);
  end loop;
end;
$patch$;

create function public.budget_v2_pras_payment_backup_companies()
returns jsonb language sql stable security definer set search_path='' as $$
  select coalesce(jsonb_agg(jsonb_build_object('id',c.id,'label',c.code||' · '||c.name) order by c.name),'[]')
  from pras_private.companies c where pras_private.payment_backup_company(c.id);
$$;

create function public.budget_v2_pras_payment_backup_queue(p_company uuid,p_page integer)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  if not pras_private.payment_backup_company(p_company) then raise exception 'Verified backup access is required in this company' using errcode='42501'; end if;
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.updated_at desc,q.id) from (
    select d.id,d.version,d.purpose,d.amount::text as amount,d.currency,d.payment_method,d.updated_at,
      case when s.status='pending_treasury' and s.treasury_account_id is null then 'finance_funding'
        else coalesce(s.status,'draft') end as stage,s.reference, m.display_name as requester,
      d.due_date,c.code as cost_center,b.name as beneficiary,a.label as current_funding_account,
      dest.bank_name as destination_bank,dest.last_four as destination_last_four,
      case when s.status='pending_finance' or (s.status='pending_treasury' and s.treasury_account_id is null) then coalesce((
        select jsonb_agg(jsonb_build_object('id',a.id,'label',a.label) order by a.label,a.id)
        from pras_private.treasury_accounts a where a.company_id=p_company and a.status='active'
          and a.account_type=case d.payment_method when 'cash' then 'cash' when 'bank_transfer' then 'bank' end
      ),'[]'::jsonb) else '[]'::jsonb end as funding_accounts
    from pras_private.payment_drafts d join pras_private.cost_centers c on c.id=d.cost_center_id
    left join pras_private.payment_request_submissions s on s.draft_id=d.id
    left join budget_v2.members m on m.user_id=d.created_by
    left join pras_private.beneficiaries b on b.id=d.beneficiary_id and b.company_id=c.company_id
    left join pras_private.treasury_accounts a on a.id=s.treasury_account_id and a.company_id=c.company_id
    left join pras_private.beneficiary_bank_accounts dest on dest.id=d.bank_account_id and dest.beneficiary_id=b.id
    where c.company_id=p_company and (s.company_id=p_company or s.draft_id is null)
      and coalesce(s.status,'draft') in ('draft','withdrawn','returned','pending_finance','pending_treasury','pending_executive','pending_executive_second','approved')
      and case coalesce(s.status,'draft')
        when 'draft' then d.created_by<>auth.uid()
        when 'returned' then d.created_by<>auth.uid()
        when 'withdrawn' then d.created_by<>auth.uid()
        when 'pending_finance' then d.created_by<>auth.uid() and not pras_private.payment_backup_submitter(d.id)
        when 'pending_treasury' then (case when s.treasury_account_id is null then d.created_by<>auth.uid()
          else not coalesce(auth.uid() in (d.created_by,s.finance_by,s.funding_selected_by),false) end)
          and not pras_private.payment_backup_submitter(d.id)
        when 'approved' then pras_private.payment_execution_actor(auth.uid(),d.created_by,s) and not pras_private.payment_backup_submitter(d.id)
        else pras_private.payment_executive_independent(auth.uid(),d.created_by,s) and not pras_private.payment_backup_submitter(d.id)
      end
    order by d.updated_at desc,d.id limit 26 offset 25*p_page
  ) q),'[]'::jsonb);
end;
$$;

create function public.budget_v2_pras_payment_backup_history(p_company uuid,p_id uuid)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  if not pras_private.payment_backup_company(p_company) then raise exception 'Verified backup access is required in this company' using errcode='42501'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.id desc) from (
    select l.id,l.action_code,l.prior_stage,l.prior_role,l.reason,l.occurred_at,
      coalesce(s.reference,'Unsubmitted draft · '||left(l.draft_id::text,8)) as reference,
      coalesce(a.display_name,l.actor_id::text) as actor,coalesce(u.display_name,l.prior_user_id::text) as prior_user
    from pras_private.payment_workflow_backup_log l left join budget_v2.members a on a.user_id=l.actor_id
    left join budget_v2.members u on u.user_id=l.prior_user_id
    left join pras_private.payment_request_submissions s on s.draft_id=l.draft_id and s.company_id=l.company_id
    where l.company_id=p_company and (p_id is null or l.draft_id=p_id) and not l.active
    order by l.id desc limit 50
  ) q),'[]'::jsonb);
end;
$$;

create function public.budget_v2_pras_payment_backup_act(p_company uuid,p_id uuid,p_version integer,p_action text,p_reason text,p_data jsonb)
returns void language plpgsql security definer set search_path='' as $$
declare
  draft pras_private.payment_drafts%rowtype;
  item pras_private.payment_request_submissions%rowtype;
  stage text;
  original_role text;
  original_user uuid;
  reason text:=btrim(coalesce(p_reason,''));
  audit_id bigint;
  actor uuid:=auth.uid();
  acting_limit numeric;
begin
  if not pras_private.payment_backup_company(p_company) or not pras_private.recent_review_totp() then
    raise exception 'Confirm your authenticator and use a company where you have backup access' using errcode='42501';
  end if;
  if length(reason) not between 1 and 1000 or reason !~ '[^[:space:]]' or p_data is null or jsonb_typeof(p_data)<>'object' then
    raise exception 'Provide a reason for acting on behalf and valid action details' using errcode='22023';
  end if;

  perform 1 from budget_v2.members m where m.user_id=actor and m.active and m.removed_at is null for share;
  if not found then raise exception 'Backup access is no longer active' using errcode='42501'; end if;
  if not exists(select 1 from budget_v2.members m where m.user_id=actor and m.system_admin) then
    perform 1 from pras_private.beneficiary_review_roles r
      where r.company_id=p_company and r.user_id=actor and r.role_code='finance' for share;
    if not found then raise exception 'Company Finance access is no longer active' using errcode='42501'; end if;
  end if;

  select d.* into draft from pras_private.payment_drafts d
    join pras_private.cost_centers c on c.id=d.cost_center_id and c.company_id=p_company where d.id=p_id for update of d;
  if not found then raise exception 'This payment request is not available in the company' using errcode='42501'; end if;
  select * into item from pras_private.payment_request_submissions where draft_id=p_id for update;
  if (item.company_id is not null and item.company_id<>p_company) or draft.version is distinct from p_version then
    raise exception 'This payment request changed. Refresh the backup queue.' using errcode='P0001';
  end if;
  stage:=coalesce(item.status,'draft');

  original_role:=case
    when stage in ('draft','withdrawn','returned') and p_action='submit_request' then 'requester'
    when stage='pending_finance' and p_action in ('approve_finance','return_finance') then 'finance'
    when stage='pending_treasury' and item.treasury_account_id is null and p_action='approve_finance' then 'finance'
    when stage='pending_treasury' and item.treasury_account_id is not null and p_action in ('allocate_treasury','return_treasury') then 'treasury'
    when item.executive_approval_required and stage='pending_executive' and p_action in ('approve_executive','return_executive') then 'executive_first'
    when item.executive_approval_required and stage='pending_executive_second' and p_action in ('approve_executive','return_executive') then 'executive_second'
    when stage='approved' and p_action in ('record_execution','return_execution') then 'treasury'
  end;
  if original_role is null then raise exception 'This action is not available at the current stage' using errcode='22023'; end if;
  if draft.created_by=actor or (original_role<>'requester' and pras_private.payment_backup_submitter(p_id)) then
    raise exception 'Use an independent operator for this step; you cannot be your own backup' using errcode='42501';
  end if;
  if original_role='requester' then
    original_user:=draft.created_by;
    -- The original owner must still be eligible for this request.
    if not exists (
      select 1 from budget_v2.members m where m.user_id=original_user and m.active and m.removed_at is null
        and (m.system_admin or exists (
          select 1 from pras_private.requester_departments r join budget_v2.pras_portal_access p on p.user_id=r.user_id
          join pras_private.cost_centers c on c.id=draft.cost_center_id and c.department_id=r.department_id
          where r.user_id=m.user_id and r.company_id=p_company
        ))
    ) then raise exception 'The original requester no longer has access to this payment cost center' using errcode='42501'; end if;
  end if;

  -- The normal RPC checks the actual actor's approval limit. A backup must also not
  -- exceed the most restrictive configured limit for the role being covered.
  if p_action in ('approve_finance','approve_executive') then
    perform pras_private.lock_fiscal_company(p_company);
    select min(l.limit_sar) into acting_limit from pras_private.approver_limits l
      join pras_private.beneficiary_review_roles r on r.company_id=l.company_id and r.user_id=l.user_id
      join budget_v2.members m on m.user_id=r.user_id and m.active and m.removed_at is null
      where r.company_id=p_company and r.role_code=original_role;
    if acting_limit is not null and item.reserved_sar>acting_limit then
      raise exception 'This amount exceeds the configured approval limit for the backup role' using errcode='22023';
    end if;
  end if;

  insert into pras_private.payment_workflow_backup_log(company_id,draft_id,actor_id,prior_user_id,prior_role,prior_stage,action_code,reason,version_before,invocation_xid)
  values(p_company,p_id,actor,original_user,original_role,stage,p_action,reason,p_version,txid_current())
  returning id into audit_id;

  case p_action
    when 'submit_request' then perform public.budget_v2_pras_submit_payment(p_id,p_version);
    when 'approve_finance' then perform public.budget_v2_pras_approve_funded_payment(p_id,p_version,(p_data->>'account')::uuid,reason);
    when 'return_finance' then perform public.budget_v2_pras_decide_payment_finance(p_id,p_version,'return',reason);
    when 'allocate_treasury' then perform public.budget_v2_pras_allocate_payment(p_company,p_id,p_version,p_data->>'movement');
    when 'return_treasury' then perform public.budget_v2_pras_return_treasury_payment(p_company,p_id,p_version,reason);
    when 'approve_executive' then perform public.budget_v2_pras_decide_payment_executive(p_company,p_id,p_version,'approve',reason);
    when 'return_executive' then perform public.budget_v2_pras_decide_payment_executive(p_company,p_id,p_version,'return',reason);
    when 'record_execution' then perform public.budget_v2_pras_record_executed_payment(
      p_company,p_id,p_version,(p_data->>'date')::date,p_data->>'reference',p_data->>'proof_name',p_data->>'proof_mime',p_data->>'proof_base64');
    when 'return_execution' then
      if p_data->>'unpaid' is distinct from 'true' then raise exception 'Confirm that the request was not paid' using errcode='22023'; end if;
      perform public.budget_v2_pras_return_approved_payment(p_company,p_id,p_version,reason);
  end case;
  if not exists(select 1 from pras_private.payment_drafts d where d.id=p_id and d.version=p_version+1) then
    raise exception 'The backup action was not recorded. Refresh and try again.' using errcode='P0001';
  end if;
  update pras_private.payment_workflow_backup_log set active=false where id=audit_id;
end;
$$;

revoke all on function public.budget_v2_pras_payment_backup_companies(),
  public.budget_v2_pras_payment_backup_queue(uuid,integer),public.budget_v2_pras_payment_backup_history(uuid,uuid),
  public.budget_v2_pras_payment_backup_act(uuid,uuid,integer,text,text,jsonb) from public,anon;
grant execute on function public.budget_v2_pras_payment_backup_companies(),
  public.budget_v2_pras_payment_backup_queue(uuid,integer),public.budget_v2_pras_payment_backup_history(uuid,uuid),
  public.budget_v2_pras_payment_backup_act(uuid,uuid,integer,text,text,jsonb) to authenticated;
