-- Backup reviews of existing beneficiary and bank-account records only.
-- Bank identifier reveal is intentionally untouched and never enabled by this migration.
create table pras_private.master_review_backup_log (
  id bigint generated always as identity primary key,
  company_id uuid not null references pras_private.companies(id),
  kind text not null check(kind in ('beneficiary','bank')),
  record_id uuid not null,
  version_before integer not null,
  actor_id uuid not null,
  prior_role text not null check(prior_role in ('treasury','finance','executive')),
  prior_stage text not null check(prior_stage in ('pending_treasury','pending_finance','pending_executive')),
  decision text not null check(decision in ('advance','return')),
  reason text not null check(char_length(reason) between 1 and 1000 and reason ~ '[^[:space:]]'),
  occurred_at timestamptz not null default clock_timestamp(),
  invocation_xid bigint not null,
  active boolean not null default true,
  unique(kind,record_id,version_before)
);
alter table pras_private.master_review_backup_log enable row level security;
revoke all on pras_private.master_review_backup_log from public,anon,authenticated;
create index pras_master_backup_invocation_idx on pras_private.master_review_backup_log(invocation_xid,actor_id) where active;

create function pras_private.master_review_backup_company(p_company uuid) returns boolean
language sql stable set search_path='' as $$
  select public.budget_v2_pras_access() and pras_private.review_mfa_ok() and exists (
    select 1 from budget_v2.members m join pras_private.companies c on c.id=p_company
    where m.user_id=auth.uid() and m.active and m.removed_at is null and (
      m.system_admin or exists (select 1 from pras_private.beneficiary_review_roles r
        where r.company_id=c.id and r.user_id=m.user_id and r.role_code='finance')
    )
  );
$$;

create function pras_private.master_review_backup_role(p_kind text,p_id uuid,p_company uuid) returns text
language sql stable set search_path='' as $$
  select l.prior_role from pras_private.master_review_backup_log l
   where l.invocation_xid=txid_current_if_assigned() and l.active and l.actor_id=auth.uid()
     and l.company_id=p_company and l.kind=p_kind and l.record_id=p_id;
$$;
revoke all on function pras_private.master_review_backup_company(uuid),pras_private.master_review_backup_role(text,uuid,uuid) from public,anon,authenticated;

do $patch$
declare edit record; definition text;
begin
 for edit in select * from (values
   ('public.budget_v2_pras_decide_beneficiary(uuid,integer,text,text)',
    'where b.id = p_id and exists (
    select 1 from pras_private.beneficiary_review_roles r where r.company_id=b.company_id and r.user_id=actor
  ) for update;',
    'where b.id = p_id and (pras_private.master_review_backup_role(''beneficiary'',p_id,b.company_id) is not null
    or exists (select 1 from pras_private.beneficiary_review_roles r where r.company_id=b.company_id and r.user_id=actor))
    for update;'),
   ('public.budget_v2_pras_decide_beneficiary(uuid,integer,text,text)',
    '  if actor_role is null or actor_role not in',
    '  if pras_private.master_review_backup_role(''beneficiary'',p_id,item.company_id) is not null then
       actor_role:=pras_private.master_review_backup_role(''beneficiary'',p_id,item.company_id);
       select m.display_name into actor_label from budget_v2.members m where m.user_id=actor and m.active and m.removed_at is null for share;
     end if;
     if actor_role is null or actor_role not in'),
   ('public.budget_v2_pras_bank_decide(uuid,integer,text,text)',
    'where a.id=p_id and exists(select 1 from pras_private.beneficiary_review_roles r where r.company_id=b.company_id and r.user_id=actor)',
    'where a.id=p_id and (pras_private.master_review_backup_role(''bank'',p_id,b.company_id) is not null
       or exists(select 1 from pras_private.beneficiary_review_roles r where r.company_id=b.company_id and r.user_id=actor))'),
   ('public.budget_v2_pras_bank_decide(uuid,integer,text,text)',
    '  if assigned is null or item.created_by=actor',
    '  assigned:=coalesce(pras_private.master_review_backup_role(''bank'',p_id,payee.company_id),assigned);
     if assigned is null or item.created_by=actor')
 ) p(signature,existing,replacement) loop
  select pg_get_functiondef(edit.signature::regprocedure) into definition;
  if strpos(definition,edit.existing)=0 or length(definition)-length(replace(definition,edit.existing,''))<>length(edit.existing) then
    raise exception 'PRAS master backup requires rebase: %',edit.signature;
  end if;
  execute replace(definition,edit.existing,edit.replacement);
 end loop;
end;
$patch$;

create function public.budget_v2_pras_master_review_backup_companies() returns jsonb
language sql stable security definer set search_path='' as $$
  select coalesce(jsonb_agg(jsonb_build_object('id',c.id,'label',c.code||' · '||c.name) order by c.name,c.id),'[]')
  from pras_private.companies c where pras_private.master_review_backup_company(c.id);
$$;

create function public.budget_v2_pras_master_review_backup_queue(p_company uuid,p_kind text,p_page integer) returns jsonb
language plpgsql stable security definer set search_path='' as $$
begin
  if not pras_private.master_review_backup_company(p_company) then raise exception 'Verified backup access is required in this company' using errcode='42501'; end if;
  if p_kind is null or p_kind not in ('beneficiary','bank') or p_page is null or p_page not between 0 and 100000 then
    raise exception 'Choose a valid review queue and page' using errcode='22023';
  end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.updated_at,q.id) from (
    select lines.* from (
      select b.id,b.version,'BEN-'||b.beneficiary_no as reference,b.name as beneficiary,b.document_expiry,b.updated_at,b.status as stage,
        null::text as bank_name,null::text as masked_account,null::text as currency,
        (b.document_expiry is null or b.document_expiry >= (now() at time zone 'Asia/Riyadh')::date)
          and (b.status='pending_treasury' or b.treasury_verified_by is not null) as may_advance
      from pras_private.beneficiaries b
      where p_kind='beneficiary' and b.company_id=p_company and b.status in ('pending_treasury','pending_finance')
        and b.created_by<>auth.uid() and b.treasury_verified_by is distinct from auth.uid()
      union all
      select a.id,a.version,'BEN-'||b.beneficiary_no,b.name,b.document_expiry,a.updated_at,a.status,
        a.bank_name,'•••• '||a.last_four,a.currency,
        b.status='approved' and (b.document_expiry is null or b.document_expiry >= (now() at time zone 'Asia/Riyadh')::date)
          and (a.status<>'pending_treasury' or a.revealed_by=auth.uid()) IS TRUE as may_advance
      from pras_private.beneficiary_bank_accounts a join pras_private.beneficiaries b on b.id=a.beneficiary_id
      where p_kind='bank' and b.company_id=p_company and a.status in ('pending_treasury','pending_finance','pending_executive')
        and a.created_by<>auth.uid() and a.treasury_by is distinct from auth.uid() and a.finance_by is distinct from auth.uid()
    ) lines
    order by lines.updated_at,lines.id limit 26 offset 25*p_page
  ) q),'[]');
end;
$$;

create function public.budget_v2_pras_master_review_backup_act(p_company uuid,p_kind text,p_id uuid,p_version integer,p_decision text,p_reason text) returns void
language plpgsql security definer set search_path='' as $$
declare
  acting_user uuid:=auth.uid();
  original_stage text;
  original_role text;
  version_now integer;
  audit_id bigint;
  reviewer_note text:=regexp_replace(p_reason,'^[[:space:]]+|[[:space:]]+$','','g');
  payee pras_private.beneficiaries%rowtype;
  bank pras_private.beneficiary_bank_accounts%rowtype;
begin
  if not pras_private.master_review_backup_company(p_company) or not pras_private.recent_review_totp() then
    raise exception 'Confirm your authenticator and use a company where you have backup access' using errcode='42501';
  end if;
  if p_kind is null or p_kind not in ('beneficiary','bank') or p_decision is null or p_decision not in ('advance','return')
    or reviewer_note is null or char_length(reviewer_note) not between 1 and 1000 then
    raise exception 'Enter a reason and choose a supported review decision' using errcode='22023';
  end if;
  perform 1 from budget_v2.members where user_id=acting_user and active and removed_at is null for share;
  if not found then raise exception 'Backup access is no longer active' using errcode='42501'; end if;
  if not exists(select 1 from budget_v2.members where user_id=acting_user and system_admin) then
    perform 1 from budget_v2.pras_portal_access where user_id=acting_user for share;
    if not found then raise exception 'PRAS access is no longer active' using errcode='42501'; end if;
    perform 1 from pras_private.beneficiary_review_roles where company_id=p_company and user_id=acting_user and role_code='finance' for share;
    if not found then raise exception 'Company Finance access is no longer active' using errcode='42501'; end if;
  end if;

  if p_kind='beneficiary' then
    select * into payee from pras_private.beneficiaries where id=p_id and company_id=p_company for update;
    if not found then raise exception 'This registration is not available in the company' using errcode='42501'; end if;
    version_now:=payee.version;
    original_stage:=payee.status;
    original_role:=case payee.status when 'pending_treasury' then 'treasury' when 'pending_finance' then 'finance' end;
  else
    select a.* into bank from pras_private.beneficiary_bank_accounts a
      join pras_private.beneficiaries b on b.id=a.beneficiary_id and b.company_id=p_company
      where a.id=p_id for update of a for share of b;
    if not found then raise exception 'This bank account is not available in the company' using errcode='42501'; end if;
    version_now:=bank.version;
    original_stage:=bank.status;
    original_role:=case bank.status when 'pending_treasury' then 'treasury' when 'pending_finance' then 'finance' when 'pending_executive' then 'executive' end;
  end if;

  if original_role is null or p_version is distinct from version_now then
    raise exception 'This review has changed. Refresh the backup queue.' using errcode='P0001';
  end if;
  if p_kind='bank' and original_role='treasury' and p_decision='advance' and bank.revealed_by is distinct from acting_user then
    raise exception 'An assigned Treasury reviewer must complete the protected bank-identifier check before advancing' using errcode='42501';
  end if;
  insert into pras_private.master_review_backup_log(company_id,kind,record_id,version_before,actor_id,prior_role,prior_stage,decision,reason,invocation_xid)
    values(p_company,p_kind,p_id,p_version,acting_user,original_role,original_stage,p_decision,reviewer_note,txid_current()) returning id into audit_id;
  if p_kind='beneficiary' then
    perform public.budget_v2_pras_decide_beneficiary(p_id,p_version,p_decision,reviewer_note);
    select version into version_now from pras_private.beneficiaries where id=p_id;
  else
    perform public.budget_v2_pras_bank_decide(p_id,p_version,p_decision,reviewer_note);
    select version into version_now from pras_private.beneficiary_bank_accounts where id=p_id;
  end if;
  if version_now is distinct from p_version+1 then
    raise exception 'The review was not recorded. Refresh and retry.' using errcode='P0001';
  end if;
  update pras_private.master_review_backup_log set active=false where id=audit_id;
end;
$$;

create function public.budget_v2_pras_master_review_backup_history(p_company uuid,p_kind text,p_id uuid) returns jsonb
language plpgsql stable security definer set search_path='' as $$
begin
  if not pras_private.master_review_backup_company(p_company) then raise exception 'Verified backup access is required in this company' using errcode='42501'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.id desc) from (
    select l.id,coalesce(m.display_name,l.actor_id::text) as actor,l.prior_role,l.prior_stage,l.decision,l.reason,l.occurred_at
    from pras_private.master_review_backup_log l left join budget_v2.members m on m.user_id=l.actor_id
    where l.company_id=p_company and l.kind=p_kind and l.record_id=p_id and not l.active order by l.id desc limit 30
  ) q),'[]');
end;
$$;

revoke all on function public.budget_v2_pras_master_review_backup_companies(),
 public.budget_v2_pras_master_review_backup_queue(uuid,text,integer),
 public.budget_v2_pras_master_review_backup_act(uuid,text,uuid,integer,text,text),
 public.budget_v2_pras_master_review_backup_history(uuid,text,uuid) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_master_review_backup_companies(),
 public.budget_v2_pras_master_review_backup_queue(uuid,text,integer),
 public.budget_v2_pras_master_review_backup_act(uuid,text,uuid,integer,text,text),
 public.budget_v2_pras_master_review_backup_history(uuid,text,uuid) to authenticated;
