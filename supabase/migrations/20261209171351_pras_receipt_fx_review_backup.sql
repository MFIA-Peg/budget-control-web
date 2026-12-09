-- Narrow, audited fallback only for existing Finance review of receipts and FX quotes.
create table pras_private.receipt_fx_backup_log (
  id bigint generated always as identity primary key,
  company_id uuid not null references pras_private.companies(id),
  kind text not null check (kind in ('receipt','fx')),
  record_id uuid not null,
  revision_token text not null check (revision_token ~ '^\d+$'),
  original_stage text not null check (original_stage='pending_finance'),
  original_role text not null check (original_role='finance'),
  actor_id uuid not null,
  decision text not null check (decision in ('approve','return')),
  reference text not null,
  reason text not null check (length(reason) between 1 and 1000 and reason ~ '[^[:space:]]'),
  invocation_xid bigint not null,
  active boolean not null default true,
  occurred_at timestamptz not null default clock_timestamp(),
  unique (kind,record_id,revision_token)
);
alter table pras_private.receipt_fx_backup_log enable row level security;
revoke all on pras_private.receipt_fx_backup_log from public,anon,authenticated;
create index pras_receipt_fx_backup_invocation_idx on pras_private.receipt_fx_backup_log(invocation_xid,actor_id) where active;
create index pras_receipt_fx_backup_company_idx on pras_private.receipt_fx_backup_log(company_id,id desc) where not active;

create function pras_private.receipt_fx_backup_context(p_kind text,p_company uuid,p_id uuid)
returns boolean language sql stable set search_path='' as $$
  select exists(
    select 1 from pras_private.receipt_fx_backup_log a
    where a.company_id=p_company and a.kind=p_kind and a.record_id=p_id and a.active
      and a.invocation_xid=txid_current_if_assigned() and a.actor_id=auth.uid()
  );
$$;
revoke all on function pras_private.receipt_fx_backup_context(text,uuid,uuid) from public,anon,authenticated;

-- Keep both existing workflows and their triggers; replace only the exact role guard.
-- A concurrent change to either guard requires a rebase instead of silently overwriting it.
do $patch$
declare
  edit record;
  definition text;
  predicate text:='perform pras_private.treasury_require_role(p_company,''finance'',true);';
begin
  for edit in select * from (values
    ('receipt','public.budget_v2_pras_decide_treasury_receipt(uuid,uuid,text,text)'),
    ('fx','public.budget_v2_pras_decide_fx_rate(uuid,uuid,boolean,text)')
  ) p(kind,signature) loop
    select pg_get_functiondef(edit.signature::regprocedure) into definition;
    if strpos(definition,predicate)=0 or
      length(definition)-length(replace(definition,predicate,''))<>length(predicate) then
      raise exception 'PRAS receipt/FX backup requires rebase: %',edit.signature;
    end if;
    execute replace(definition,predicate,format(
      'if not pras_private.receipt_fx_backup_context(%L,p_company,p_id) then %s end if;',edit.kind,predicate));
  end loop;
end;
$patch$;

create function public.budget_v2_pras_receipt_fx_backup_queue(p_company uuid,p_kind text,p_page integer)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare result jsonb;
begin
  if not pras_private.payment_backup_company(p_company) then
    raise exception 'Verified backup access is required in this company' using errcode='42501';
  end if;
  if p_kind is null or p_kind not in ('receipt','fx') or p_page is null or p_page not between 0 and 100000 then
    raise exception 'Select a valid queue and page' using errcode='22023';
  end if;
  if p_kind='receipt' then
    select coalesce(jsonb_agg(to_jsonb(x) order by x.submitted_at desc,x.id desc),'[]') into result from (
      select r.id,r.xmin::text as revision_token,r.receipt_reference as reference,r.received_on as date,
        r.amount_sar::text as amount,r.payer,a.label as account,r.submitted_at,r.status,a.status='active' as can_approve,
        m.display_name as submitted_by,(r.intercompany_transfer_id is not null) as intercompany
      from pras_private.treasury_receipts r join pras_private.treasury_accounts a on a.id=r.account_id and a.company_id=p_company
      left join budget_v2.members m on m.user_id=r.submitted_by
      where r.status='pending_finance' and r.submitted_by<>auth.uid()
        and (r.intercompany_transfer_id is null or exists (
          select 1 from pras_private.treasury_transfers t where t.id=r.intercompany_transfer_id
            and t.destination_company_id=p_company and t.status='executed'
        ))
      order by r.submitted_at desc,r.id desc limit 26 offset 25*p_page
    ) x;
  else
    select coalesce(jsonb_agg(to_jsonb(x) order by x.submitted_at desc,x.id desc),'[]') into result from (
      select q.id,q.xmin::text as revision_token,q.source_reference as reference,q.quote_date as date,
        q.currency,q.sar_per_unit::text as amount,q.submitted_at,q.status,true as can_approve,
        m.display_name as submitted_by
      from pras_private.fx_rate_quotes q left join budget_v2.members m on m.user_id=q.submitted_by
      where q.company_id=p_company and q.status='pending_finance' and q.submitted_by<>auth.uid()
      order by q.submitted_at desc,q.id desc limit 26 offset 25*p_page
    ) x;
  end if;
  return result;
end;
$$;

create function public.budget_v2_pras_receipt_fx_backup_act(
  p_company uuid,p_kind text,p_id uuid,p_revision text,p_decision text,p_reason text,p_note text)
returns void language plpgsql security definer set search_path='' as $$
declare
  submitter uuid;
  old_stage text;
  actual_revision text;
  item_ref text;
  item_amount numeric;
  linked_transfer uuid;
  source_limit numeric;
  next_stage text;
  acting_user uuid:=auth.uid();
  log_id bigint;
  reason_text text:=btrim(coalesce(p_reason,''));
  review_note text:=nullif(btrim(p_note),'');
begin
  if not pras_private.payment_backup_company(p_company) or not pras_private.recent_review_totp() then
    raise exception 'Verify your authenticator and select a company where you have backup access' using errcode='42501';
  end if;
  if p_kind is null or p_kind not in ('receipt','fx') or p_id is null or p_revision is null or p_revision !~ '^\d{1,10}$'
    or p_decision is null or p_decision not in ('approve','return')
    or length(reason_text) not between 1 and 1000 or reason_text !~ '[^[:space:]]'
    or length(review_note)>500
    or (p_decision='return' and coalesce(review_note,'') !~ '[^[:space:]]') then
    raise exception 'Provide a reason for acting on behalf and a review note when returning an item' using errcode='22023';
  end if;

  perform 1 from budget_v2.members where user_id=acting_user and active and removed_at is null for share;
  if not found then raise exception 'Backup access is no longer active' using errcode='42501'; end if;
  if not exists(select 1 from budget_v2.members where user_id=acting_user and system_admin) then
    perform 1 from budget_v2.pras_portal_access where user_id=acting_user for share;
    if not found then raise exception 'PRAS access is no longer active' using errcode='42501'; end if;
    perform 1 from pras_private.beneficiary_review_roles where company_id=p_company and user_id=acting_user and role_code='finance' for share;
    if not found then raise exception 'Company Finance access is no longer active' using errcode='42501'; end if;
  end if;

  if p_kind='receipt' then
    select r.xmin::text,r.status,r.submitted_by,r.receipt_reference,r.amount_sar,r.intercompany_transfer_id
      into actual_revision,old_stage,submitter,item_ref,item_amount,linked_transfer
    from pras_private.treasury_receipts r join pras_private.treasury_accounts a on a.id=r.account_id and a.company_id=p_company
    where r.id=p_id for update of r;
    if linked_transfer is not null and not exists (
      select 1 from pras_private.treasury_transfers t where t.id=linked_transfer and t.destination_company_id=p_company and t.status='executed'
    ) then raise exception 'An executed incoming transfer for the receiving company is required' using errcode='42501'; end if;
  else
    select q.xmin::text,q.status,q.submitted_by,q.currency||' · '||q.quote_date::text||' · '||q.source_reference
      into actual_revision,old_stage,submitter,item_ref
    from pras_private.fx_rate_quotes q where q.id=p_id and q.company_id=p_company for update;
  end if;
  if actual_revision is null or submitter=acting_user then
    raise exception 'The item is unavailable or requires independent Finance review' using errcode='42501';
  end if;
  if old_stage is distinct from 'pending_finance' or p_revision is distinct from actual_revision then
    raise exception 'This item changed or was already reviewed. Refresh the backup queue.' using errcode='P0001';
  end if;
  insert into pras_private.receipt_fx_backup_log(company_id,kind,record_id,revision_token,original_stage,original_role,actor_id,decision,reference,reason,invocation_xid)
    values(p_company,p_kind,p_id,p_revision,old_stage,'finance',acting_user,p_decision,item_ref,reason_text,txid_current())
    returning id into log_id;

  if p_kind='receipt' then
    perform public.budget_v2_pras_decide_treasury_receipt(p_company,p_id,p_decision,review_note);
    if p_decision='approve' then
      -- The normal approval already runs the real actor monetary cap and the fiscal
      -- trigger. Check the covered role cap while retaining that fiscal lock,
      -- after the normal receipt-to-account lock order; any failure rolls all writes back.
      perform pras_private.lock_fiscal_company(p_company);
      select min(l.limit_sar) into source_limit from pras_private.approver_limits l
      join pras_private.beneficiary_review_roles r on r.company_id=l.company_id and r.user_id=l.user_id and r.role_code='finance'
      join budget_v2.members m on m.user_id=r.user_id and m.active and m.removed_at is null
      where l.company_id=p_company;
      if source_limit is not null and item_amount>source_limit then
        raise exception 'This receipt exceeds the configured limit of the Finance role being covered' using errcode='22023';
      end if;
    end if;
    select status into next_stage from pras_private.treasury_receipts where id=p_id and decided_by=acting_user;
  else
    perform public.budget_v2_pras_decide_fx_rate(p_company,p_id,p_decision='approve',review_note);
    select status into next_stage from pras_private.fx_rate_quotes where id=p_id and decided_by=acting_user;
  end if;
  if next_stage is distinct from (case p_decision when 'approve' then 'approved' else 'returned' end) then
    raise exception 'No review decision was applied. Refresh and try again.' using errcode='P0001';
  end if;
  update pras_private.receipt_fx_backup_log set active=false where id=log_id;
end;
$$;

create function public.budget_v2_pras_receipt_fx_backup_history(p_company uuid,p_kind text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  if not pras_private.payment_backup_company(p_company) then
    raise exception 'Verified backup access is required in this company' using errcode='42501';
  end if;
  if p_kind is null or p_kind not in ('receipt','fx') then raise exception 'Select a valid backup queue' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(x) order by x.id desc) from (
    select a.id,a.reference,a.original_role,a.original_stage,a.occurred_at,a.decision,a.reason,
      coalesce(m.display_name,a.actor_id::text) as actor
    from pras_private.receipt_fx_backup_log a left join budget_v2.members m on m.user_id=a.actor_id
    where a.company_id=p_company and a.kind=p_kind and not a.active order by a.id desc limit 50
  ) x),'[]');
end;
$$;

revoke all on function public.budget_v2_pras_receipt_fx_backup_queue(uuid,text,integer),
  public.budget_v2_pras_receipt_fx_backup_act(uuid,text,uuid,text,text,text,text),
  public.budget_v2_pras_receipt_fx_backup_history(uuid,text) from public,anon;
grant execute on function public.budget_v2_pras_receipt_fx_backup_queue(uuid,text,integer),
  public.budget_v2_pras_receipt_fx_backup_act(uuid,text,uuid,text,text,text,text),
  public.budget_v2_pras_receipt_fx_backup_history(uuid,text) to authenticated;
