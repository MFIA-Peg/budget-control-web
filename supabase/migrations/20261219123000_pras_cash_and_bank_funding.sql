-- Deploy all five rules together. No opening balances, accounts, role grants or policy changes.
set local lock_timeout='5s';
-- Revised PRAS petty cash workflow. No account, role, policy or balance is changed by installing it.
create table pras_private.cash_funding_holders (
 account_id uuid primary key references pras_private.treasury_accounts(id),
 company_id uuid not null references pras_private.companies(id),
 holder_id uuid not null references budget_v2.members(user_id),
 assigned_by uuid not null, assigned_at timestamptz not null default clock_timestamp()
);
create table pras_private.cash_funding_requests (
 id uuid primary key default gen_random_uuid(),
 company_id uuid not null references pras_private.companies(id),
 route text not null check(route in ('bank','cash_transfer','outside_receipt')),
 status text not null check(status in ('manager_review','accounting_check','finance_initial','bank_instruction','finance_match','final_approve','bank_proof','bank_correction','batch_pending','finance_receipt','accounting_queue','posted','returned')),
 source_id uuid references pras_private.treasury_accounts(id),
 destination_id uuid not null references pras_private.treasury_accounts(id),
 department_id bigint not null,
 project_id bigint,
 manager_kind text check(manager_kind in ('manager','project')),
 manager_by uuid,
 accounting_check_by uuid,
 batch_id uuid references pras_private.native_cash_requests(id),
 policy_mode text not null check(policy_mode in ('finance','external','portal')),
 source_description text,
 beneficiary text,
 proof_reference text,
 accounting_reference text,
 source_holder uuid,
 destination_holder uuid not null,
 amount_sar numeric(14,2) not null check(amount_sar>0),
 reference text not null,
 batch_reference text,
 bank_reference text,
 created_by uuid not null,
 finance_initial_by uuid,
 bank_entered_by uuid,
 finance_external_by uuid,
 final_approver_by uuid,
 receipt_prepared_by uuid,
 finance_receipt_by uuid,
 received_by uuid,
 proof_version integer,
 version integer not null default 1,
 created_at timestamptz not null default clock_timestamp(),
 posted_at timestamptz,
 check((route='outside_receipt')=(source_id is null)),
 check((route='cash_transfer')=(source_holder is not null)),
 check(source_id is null or source_id<>destination_id)
);
create unique index cash_funding_unique_reference on pras_private.cash_funding_requests(company_id,route,lower(reference)) where status<>'returned';
create unique index cash_funding_bank_ref on pras_private.cash_funding_requests(company_id,source_id,lower(bank_reference)) where route='bank' and bank_reference is not null;
create index cash_funding_company_status on pras_private.cash_funding_requests(company_id,status,created_at desc);
create index cash_funding_batch on pras_private.cash_funding_requests(batch_id) where batch_id is not null;
create index cash_funding_source on pras_private.cash_funding_requests(source_id) where source_id is not null;
create index cash_funding_destination on pras_private.cash_funding_requests(destination_id);
create table pras_private.cash_funding_events (
 request_id uuid not null references pras_private.cash_funding_requests(id),
 version integer not null, actor_id uuid not null,
 action text not null, from_status text, to_status text not null, note text,
 recorded_at timestamptz not null default clock_timestamp(),primary key(request_id,version)
);
create table pras_private.cash_funding_proofs (
 request_id uuid not null references pras_private.cash_funding_requests(id), version integer not null,
 filename text not null,mime text not null,content bytea not null,received_from uuid not null,
 primary key(request_id,version)
);
alter table pras_private.cash_funding_holders enable row level security;
alter table pras_private.cash_funding_requests enable row level security;
alter table pras_private.cash_funding_events enable row level security;
alter table pras_private.cash_funding_proofs enable row level security;
revoke all on pras_private.cash_funding_holders,pras_private.cash_funding_requests,pras_private.cash_funding_events,pras_private.cash_funding_proofs from public,anon,authenticated;

create function pras_private.cash_funding_actor_role(p_actor uuid,p_company uuid,p_role text)
returns boolean language sql stable set search_path='' as $$
 select exists(select 1 from pras_private.central_effective e where e.member=p_actor and e.company_id=p_company and e.portal='pras'
   and split_part(e.path,'/',4)||'/'||split_part(e.path,'/',5)=
   case p_role when 'bank' then 'bank/upload' when 'bank_proof' then 'bank/proof' when 'final' then 'final/approve'
      when 'finance' then 'finance/approve' when 'cash' then 'cash/add'
      when 'accounting' then 'accounting/post' when 'treasury' then 'treasury/add' end);
$$;
create function pras_private.cash_funding_verified(p_write boolean)
returns void language plpgsql stable set search_path='' as $$
begin
 perform budget_v2.require_operations_identity();
 if not coalesce(public.budget_v2_pras_access() and pras_private.review_mfa_ok()
   and (not p_write or pras_private.recent_review_totp()),false) then
   raise exception 'Sign in to PRAS with a verified session' using errcode='42501';
 end if;
end; $$;
create function public.budget_v2_pras_native_cash_funding_assign_holder(p_company uuid,p_account uuid,p_holder uuid)
returns void language plpgsql security definer set search_path='' as $$
begin
 perform budget_v2.require_workspace_system_admin();
 perform 1 from pras_private.companies where id=p_company for update;
 if not exists(select 1 from pras_private.treasury_accounts where id=p_account and company_id=p_company and account_type='cash')
   or (p_holder is not null and not pras_private.cash_funding_actor_role(p_holder,p_company,'cash')) then
   raise exception 'Select a cash box and an assigned Petty Cash Holder in this company' using errcode='42501';
 end if;
 if exists(select 1 from pras_private.cash_funding_requests r where r.company_id=p_company
    and (r.source_id=p_account or r.destination_id=p_account) and r.status not in ('posted','returned','accounting_queue'))
   and (select holder_id from pras_private.cash_funding_holders where account_id=p_account) is distinct from p_holder then
   raise exception 'Complete the open funding requests before reassigning this box' using errcode='P0001';
 end if;
 if p_holder is null then delete from pras_private.cash_funding_holders where account_id=p_account;
 else insert into pras_private.cash_funding_holders(account_id,company_id,holder_id,assigned_by)
  values(p_account,p_company,p_holder,auth.uid()) on conflict(account_id) do update
  set holder_id=excluded.holder_id,assigned_by=excluded.assigned_by,assigned_at=clock_timestamp();
 end if;
end; $$;

create function pras_private.cash_funding_manager(p_actor uuid,p_company uuid,p_department bigint,p_project bigint,p_kind text)
returns boolean language sql stable set search_path='' as $$
 select exists(select 1 from pras_private.central_effective e
  where e.member=p_actor and e.company_id=p_company and e.department_id=p_department::text
    and e.portal='pras' and split_part(e.path,'/',4)=p_kind and split_part(e.path,'/',5)='review'
    and (p_kind='manager' or (p_kind='project' and exists (select 1 from pras_private.project_manager_assignments x
       where x.company_id=p_company and x.project_id=p_project and x.user_id=p_actor))));
$$;
create function pras_private.cash_funding_accounting(p_actor uuid,p_company uuid,p_department bigint)
returns boolean language sql stable set search_path='' as $$
 select exists(select 1 from pras_private.central_effective e
   where e.member=p_actor and e.company_id=p_company and e.department_id=p_department::text
     and e.portal='pras' and split_part(e.path,'/',4)='accounting' and split_part(e.path,'/',5)='post');
$$;
create function pras_private.cash_funding_actions(r pras_private.cash_funding_requests)
returns text[] language sql stable set search_path='' as $$
 select case
  when r.status='manager_review' and auth.uid()<>r.created_by
    and pras_private.cash_funding_manager(auth.uid(),r.company_id,r.department_id,r.project_id,r.manager_kind)
    then array['manager_review','return']
  when r.status='accounting_check' and auth.uid()<>r.created_by and auth.uid() is distinct from r.manager_by
    and pras_private.cash_funding_accounting(auth.uid(),r.company_id,r.department_id)
    then array['accounting_check','return']
  when r.status='finance_initial' and auth.uid()<>r.created_by and auth.uid() is distinct from r.accounting_check_by
    and auth.uid() is distinct from r.manager_by and pras_private.cash_funding_actor_role(auth.uid(),r.company_id,'finance')
    then array['finance_initial','return']
  when r.status='bank_instruction' and auth.uid() not in (r.created_by,r.finance_initial_by)
    and auth.uid() is distinct from r.accounting_check_by and pras_private.cash_funding_actor_role(auth.uid(),r.company_id,'bank')
    then array['bank_instruction']
  when r.status='finance_match' and auth.uid() not in (r.created_by,r.bank_entered_by)
    and auth.uid() is distinct from r.accounting_check_by and pras_private.cash_funding_actor_role(auth.uid(),r.company_id,'finance')
    then array['finance_match','return']
  when r.status='final_approve' and auth.uid() not in (r.created_by,r.finance_initial_by,r.bank_entered_by,r.finance_external_by)
    and auth.uid() is distinct from r.accounting_check_by and pras_private.cash_funding_actor_role(auth.uid(),r.company_id,'final')
    then array['final_approve','return']
  when r.status='bank_proof' and auth.uid()=r.bank_entered_by
    and pras_private.cash_funding_actor_role(auth.uid(),r.company_id,'bank_proof') then array['bank_proof']
  when r.status='bank_correction' and auth.uid()=r.bank_entered_by
    and pras_private.cash_funding_actor_role(auth.uid(),r.company_id,'bank_proof') then array['bank_void']
  when r.status='finance_receipt' and auth.uid()<>r.created_by and auth.uid()<>r.destination_holder
    and pras_private.cash_funding_actor_role(auth.uid(),r.company_id,'finance') then array['finance_receipt','return']
  when r.status='accounting_queue' and r.route<>'cash_transfer'
    and auth.uid()<>r.created_by and auth.uid() is distinct from r.finance_initial_by
    and auth.uid() is distinct from r.finance_external_by and auth.uid() is distinct from r.finance_receipt_by
    and auth.uid() is distinct from r.bank_entered_by
    and pras_private.cash_funding_actor_role(auth.uid(),r.company_id,'accounting') then array['accounting_post']
  else array[]::text[] end;
$$;
revoke all on function pras_private.cash_funding_actor_role(uuid,uuid,text),pras_private.cash_funding_verified(boolean),
 pras_private.cash_funding_manager(uuid,uuid,bigint,bigint,text),pras_private.cash_funding_accounting(uuid,uuid,bigint),
 pras_private.cash_funding_actions(pras_private.cash_funding_requests) from public,anon,authenticated;

create function public.budget_v2_pras_native_cash_funding_start(p_company uuid,p_route text,p_source uuid,p_destination uuid,
 p_amount numeric,p_reference text,p_batch_ref text,p_department bigint,p_project bigint,p_proof_name text,p_proof_mime text,
 p_proof_base64 text,p_source_description text)
returns uuid language plpgsql security definer set search_path='' as $$
declare source pras_private.treasury_accounts%rowtype; dest pras_private.treasury_accounts%rowtype;
 cfg pras_private.companies%rowtype; linked pras_private.native_cash_requests%rowtype;
 sender uuid; receiver uuid; request_id uuid; stage text; kind text; mode text:='finance'; proof bytea;
 existing pras_private.cash_funding_requests%rowtype; actor uuid:=auth.uid();
 ref text:=btrim(coalesce(p_reference,'')); batch text:=nullif(btrim(coalesce(p_batch_ref,'')),'');
 description text:=nullif(btrim(coalesce(p_source_description,'')),'');
 name_text text:=nullif(btrim(coalesce(p_proof_name,'')),'');
begin
 perform pras_private.cash_funding_verified(true);
 if p_route is null or p_route not in ('bank','cash_transfer','outside_receipt') or p_destination is null
  or (p_route='outside_receipt')<>(p_source is null) or p_source=p_destination
  or p_amount is null or not(p_amount>0 and p_amount<1000000000000) or p_amount<>round(p_amount,2)
  or length(ref) not between 1 and 120 or ref ~ '[[:cntrl:]]' or length(description)>300
  or (p_route='outside_receipt' and description is null) then raise exception 'Enter the required accounts, amount, payer and reference' using errcode='22023'; end if;
 if not pras_private.cash_funding_actor_role(actor,p_company,case when p_route='outside_receipt' then 'treasury' else 'cash' end)
 then raise exception 'The assigned role must submit this funding route' using errcode='42501'; end if;
 if p_route='cash_transfer' then
  if batch is null or batch !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
   raise exception 'Select your exact Batch Closer request' using errcode='22023'; end if;
  select * into linked from pras_private.native_cash_requests b where b.id=batch::uuid and b.company_id=p_company
    and b.created_by=actor for update;
  if not found then raise exception 'Select your own cash batch in this company' using errcode='42501'; end if;
  p_department:=linked.department_id;p_project:=linked.project_id;
 end if;
 if p_department is null or not exists(select 1 from pras_private.payment_company_departments x
   where x.company_id=p_company and x.department_id=p_department and x.active)
  or (p_project is not null and not exists(select 1 from pras_private.payment_company_projects x
    join pras_private.projects j on j.id=x.project_id and j.status in ('planned','active')
    where x.company_id=p_company and x.department_id=p_department and x.project_id=p_project)) then
   raise exception 'Select a department and any related project of this company' using errcode='22023';
 end if;
 if p_route='bank' and not exists(select 1 from pras_private.central_effective e where e.member=actor and e.company_id=p_company
  and e.department_id=p_department::text and e.portal='pras' and split_part(e.path,'/',4)='cash' and split_part(e.path,'/',5)='add') then
   raise exception 'Select your assigned department' using errcode='42501';
 end if;
 if p_route in ('cash_transfer','outside_receipt') then
  if name_text is null or length(name_text)>160 or name_text~'[[:cntrl:]/]' or strpos(name_text,chr(92))>0 then
   raise exception 'Attach the original signed receipt' using errcode='22023'; end if;
  proof:=pras_private.payment_execution_proof(p_proof_base64,p_proof_mime);
 end if;
 select * into cfg from pras_private.companies where id=p_company for update;
 if not found then raise exception 'Company unavailable' using errcode='42501'; end if;
 select * into existing from pras_private.cash_funding_requests where company_id=p_company and route=p_route and lower(reference)=lower(ref) and status<>'returned';
 if found then
  if existing.created_by=actor and (existing.source_id,existing.destination_id,existing.amount_sar,existing.batch_id,
      existing.department_id,existing.project_id,existing.source_description)
   is not distinct from (p_source,p_destination,p_amount,linked.id,p_department,p_project,description)
    and (proof is null or exists(select 1 from pras_private.cash_funding_proofs x
      where x.request_id=existing.id and x.version=1 and x.content=proof and x.mime=p_proof_mime and x.filename=name_text)) then return existing.id; end if;
  raise exception 'That source reference is already recorded for this company' using errcode='23505';
 end if;
 if p_route='cash_transfer' and linked.status not in ('draft','returned') then
  raise exception 'Add the transfer to Batch Closer before sending the batch for review' using errcode='P0001'; end if;
 perform 1 from pras_private.treasury_accounts a where a.company_id=p_company and a.id in (p_source,p_destination) order by a.id for update;
 select * into dest from pras_private.treasury_accounts where id=p_destination and company_id=p_company and status='active' and account_type='cash';
 select holder_id into receiver from pras_private.cash_funding_holders where account_id=p_destination and company_id=p_company;
 if dest.id is null or not pras_private.cash_funding_actor_role(receiver,p_company,'cash')
   or (p_route='bank' and receiver is distinct from actor) or (p_route<>'bank' and receiver=actor) then
  raise exception 'Choose the active cash box held by the appropriate Petty Cash Holder' using errcode='42501';
 end if;
 if p_source is not null then
  select * into source from pras_private.treasury_accounts where id=p_source and company_id=p_company and status='active'
   and account_type=(case p_route when 'bank' then 'bank' else 'cash' end);
  if source.id is null then raise exception 'Select an active source account in this company' using errcode='42501'; end if;
 end if;
 if p_route='cash_transfer' then
  select holder_id into sender from pras_private.cash_funding_holders where account_id=p_source and company_id=p_company;
  if sender is distinct from actor then raise exception 'Only the sending holder can attach this voucher' using errcode='42501'; end if;
  update pras_private.treasury_accounts set reserved_sar=reserved_sar+p_amount where id=p_source
    and balance_sar-minimum_sar-reserved_sar>=p_amount;
  if not found then raise exception 'Insufficient unreserved funds in the sending cash box' using errcode='22023'; end if;
  stage:='batch_pending';
 elsif p_route='outside_receipt' then stage:='finance_receipt';
 else
  if cfg.executive_approval_enabled then raise exception 'Choose a supported approval policy before requesting bank funding' using errcode='22023'; end if;
  mode:=case when cfg.portal_executive_required then 'portal' when cfg.single_external_bank_executive then 'external' else 'finance' end;
  if p_project is not null and exists(select 1 from budget_v2.members m where m.user_id<>actor
    and pras_private.cash_funding_manager(m.user_id,p_company,p_department,p_project,'project')) then kind:='project';
  elsif exists(select 1 from budget_v2.members m where pras_private.cash_funding_manager(m.user_id,p_company,p_department,p_project,'manager'))
    and not pras_private.cash_funding_manager(actor,p_company,p_department,p_project,'manager') then kind:='manager'; end if;
  stage:=case when kind is null then 'accounting_check' else 'manager_review' end;
 end if;
 insert into pras_private.cash_funding_requests(company_id,route,status,source_id,destination_id,source_holder,destination_holder,
  amount_sar,reference,batch_reference,batch_id,created_by,department_id,project_id,manager_kind,policy_mode,source_description,
  receipt_prepared_by,proof_version)
 values(p_company,p_route,stage,p_source,p_destination,sender,receiver,p_amount,ref,batch,linked.id,actor,p_department,p_project,kind,mode,description,
   case when proof is not null then actor end,case when proof is not null then 1 end) returning id into request_id;
 if proof is not null then insert into pras_private.cash_funding_proofs values(request_id,1,name_text,p_proof_mime,proof,actor); end if;
 insert into pras_private.cash_funding_events(request_id,version,actor_id,action,to_status) values(request_id,1,actor,'submit',stage);
 return request_id;
end; $$;

create function pras_private.cash_funding_post(r pras_private.cash_funding_requests)
returns void language plpgsql set search_path='' as $$
begin
 perform pras_private.require_open_fiscal_date(r.company_id,(clock_timestamp() at time zone 'Asia/Riyadh')::date);
 perform 1 from pras_private.treasury_accounts a where a.company_id=r.company_id and a.id in (r.source_id,r.destination_id) order by a.id for update;
 if r.source_id is not null then
  update pras_private.treasury_accounts a set reserved_sar=a.reserved_sar-r.amount_sar,balance_sar=a.balance_sar-r.amount_sar
   where a.id=r.source_id and a.company_id=r.company_id and a.status='active' and a.reserved_sar>=r.amount_sar;
  if not found then raise exception 'The source account reservation requires reconciliation' using errcode='P0001'; end if;
 end if;
 update pras_private.treasury_accounts a set balance_sar=a.balance_sar+r.amount_sar
  where a.id=r.destination_id and a.company_id=r.company_id and a.status='active' and a.account_type='cash';
 if not found then raise exception 'The destination cash box is not active' using errcode='P0001'; end if;
end; $$;
revoke all on function pras_private.cash_funding_post(pras_private.cash_funding_requests) from public,anon,authenticated;

create function public.budget_v2_pras_native_cash_funding_action(p_id uuid,p_version integer,p_action text,p_bank_ref text,
 p_note text,p_proof_name text,p_proof_mime text,p_proof_base64 text,p_beneficiary text)
returns void language plpgsql security definer set search_path='' as $$
declare r pras_private.cash_funding_requests%rowtype; actor uuid:=auth.uid(); next_stage text;
 note_text text:=nullif(btrim(coalesce(p_note,'')),''); ref text:=nullif(btrim(coalesce(p_bank_ref,'')),'');
 name_text text:=nullif(btrim(coalesce(p_proof_name,'')),''); payee text:=nullif(btrim(coalesce(p_beneficiary,'')),''); proof bytea;
begin
 perform pras_private.cash_funding_verified(true);
 if p_version is null or p_version<1 or p_action is null or p_action not in
   ('manager_review','accounting_check','finance_initial','bank_instruction','finance_match','final_approve','bank_proof','bank_void','finance_receipt','accounting_post','return')
  or length(note_text)>1000 or (p_action='return' and note_text is null) then
   raise exception 'Choose a valid decision. A return requires a reason.' using errcode='22023'; end if;
 perform 1 from pras_private.companies c where c.id=(select company_id from pras_private.cash_funding_requests where id=p_id) for update;
 select * into r from pras_private.cash_funding_requests where id=p_id for update;
 if not found then raise exception 'Funding request unavailable' using errcode='42501'; end if;
 if r.version is distinct from p_version then raise exception 'This funding request changed. Refresh the list.' using errcode='P0001'; end if;
 if not p_action=any(pras_private.cash_funding_actions(r)) then
  raise exception 'This action is not assigned to your role at this stage' using errcode='42501'; end if;
 if p_action='accounting_check' and note_text is null then
   raise exception 'Document the balance and previous advances checked before forwarding' using errcode='22023'; end if;
 if p_action in ('bank_instruction','bank_proof','bank_void','accounting_post') and (ref is null or length(ref)>120 or ref~'[[:cntrl:]]') then
   raise exception 'Enter the bank or external posting reference for this action' using errcode='22023'; end if;
 if p_action='bank_instruction' and (payee is null or length(payee)>150 or payee~'[[:cntrl:]]') then
   raise exception 'Enter the beneficiary as entered at the bank' using errcode='22023'; end if;
 if p_action in ('bank_proof','bank_void') then
  if name_text is null or length(name_text)>160 or name_text~'[[:cntrl:]/]' or strpos(name_text,chr(92))>0 then
   raise exception 'Attach proof of the bank payment' using errcode='22023'; end if;
  proof:=pras_private.payment_execution_proof(p_proof_base64,p_proof_mime);
 end if;
 if p_action in ('finance_initial','finance_match','final_approve','finance_receipt') then
  perform pras_private.require_approval_amount(r.company_id,actor,r.amount_sar);
 end if;
 if p_action='finance_initial' then
  update pras_private.treasury_accounts set reserved_sar=reserved_sar+r.amount_sar where id=r.source_id and company_id=r.company_id
   and status='active' and account_type='bank' and balance_sar-minimum_sar-reserved_sar>=r.amount_sar;
  if not found then raise exception 'Insufficient unreserved funds in the bank account' using errcode='22023'; end if;
 end if;
 if p_action='bank_void' then
  if note_text is null then raise exception 'Explain and document how you verified that the bank instruction cannot execute' using errcode='22023'; end if;
  update pras_private.treasury_accounts set reserved_sar=reserved_sar-r.amount_sar where id=r.source_id
   and company_id=r.company_id and reserved_sar>=r.amount_sar;
  if not found then raise exception 'The bank reservation requires reconciliation' using errcode='P0001'; end if;
 end if;
 if p_action='finance_receipt' and not exists(select 1 from pras_private.cash_funding_proofs p where p.request_id=r.id and p.version=r.proof_version) then
   raise exception 'Original signed receipt missing' using errcode='22023'; end if;
 if p_action in ('bank_proof','finance_receipt') then perform pras_private.cash_funding_post(r); end if;
 next_stage:=case p_action when 'manager_review' then 'accounting_check' when 'accounting_check' then 'finance_initial'
  when 'finance_initial' then 'bank_instruction' when 'bank_instruction' then 'finance_match'
  when 'finance_match' then case when r.policy_mode='portal' then 'final_approve' else 'bank_proof' end
  when 'final_approve' then 'bank_proof' when 'bank_proof' then 'accounting_queue' when 'finance_receipt' then 'accounting_queue'
  when 'accounting_post' then 'posted' when 'bank_void' then 'returned'
  when 'return' then case when r.status in ('final_approve','finance_match') then 'bank_correction' else 'returned' end end;
 if proof is not null then insert into pras_private.cash_funding_proofs values(r.id,r.version+1,name_text,p_proof_mime,proof,actor); end if;
 update pras_private.cash_funding_requests set status=next_stage,version=r.version+1,
  manager_by=case when p_action='manager_review' then actor else r.manager_by end,
  accounting_check_by=case when p_action='accounting_check' then actor else r.accounting_check_by end,
  finance_initial_by=case when p_action='finance_initial' then actor else r.finance_initial_by end,
  bank_entered_by=case when p_action='bank_instruction' then actor else r.bank_entered_by end,
  beneficiary=case when p_action='bank_instruction' then payee else r.beneficiary end,
  bank_reference=case when p_action='bank_instruction' then ref else r.bank_reference end,
  finance_external_by=case when p_action='finance_match' then actor else r.finance_external_by end,
  final_approver_by=case when p_action='final_approve' then actor else r.final_approver_by end,
  proof_reference=case when p_action in ('bank_proof','bank_void') then ref else r.proof_reference end,
  proof_version=case when proof is not null then r.version+1 else r.proof_version end,
  finance_receipt_by=case when p_action='finance_receipt' then actor else r.finance_receipt_by end,
  accounting_reference=case when p_action='accounting_post' then ref else r.accounting_reference end,
  posted_at=case when next_stage='accounting_queue' then clock_timestamp() else r.posted_at end where id=r.id;
 insert into pras_private.cash_funding_events(request_id,version,actor_id,action,from_status,to_status,note)
 values(r.id,r.version+1,actor,p_action,r.status,next_stage,note_text);
end; $$;

-- Linked voucher is not added to expense totals or budget allocations.
-- Apply the transfer once, within the existing Finance approval transaction.
create function pras_private.cash_funding_follow_batch()
returns trigger language plpgsql security definer set search_path='' as $$
declare r pras_private.cash_funding_requests%rowtype; total numeric;
begin
 if old.status is not distinct from new.status then return new; end if;
 if not exists(select 1 from pras_private.cash_funding_requests n where n.batch_id=new.id) then return new; end if;
 perform 1 from pras_private.companies c where c.id=new.company_id for update;
 if old.status='finance' and new.status='accounting_posting' then
   select coalesce(sum(n.amount_sar),0) into total from pras_private.cash_funding_requests n where n.batch_id=new.id and n.status='batch_pending';
   if total>0 then
    perform pras_private.require_approval_amount(new.company_id,auth.uid(),new.total_sar+total);
   end if;
   for r in select * from pras_private.cash_funding_requests n where n.batch_id=new.id and n.status='batch_pending' order by n.id for update loop
    if auth.uid() in (r.created_by,r.destination_holder) or not exists(select 1 from pras_private.cash_funding_proofs x where x.request_id=r.id and x.version=r.proof_version)
     then raise exception 'Independent Finance approval and signed voucher required' using errcode='42501'; end if;
    perform pras_private.cash_funding_post(r);
    update pras_private.cash_funding_requests set status='accounting_queue',version=version+1,
      finance_receipt_by=auth.uid(),posted_at=clock_timestamp() where id=r.id;
    insert into pras_private.cash_funding_events(request_id,version,actor_id,action,from_status,to_status)
    values(r.id,r.version+1,auth.uid(),'finance_cash_transfer',r.status,'accounting_queue');
   end loop;
 elsif new.status in ('returned','deleted') then
   if old.status='accounting_posting' and exists(select 1 from pras_private.cash_funding_requests n where n.batch_id=new.id and n.status='accounting_queue') then
     raise exception 'Approved custody transfer already posted. Resolve it separately before reversing the batch.' using errcode='P0001';
   end if;
   for r in select * from pras_private.cash_funding_requests n where n.batch_id=new.id and n.status='batch_pending' order by n.id for update loop
    update pras_private.treasury_accounts set reserved_sar=reserved_sar-r.amount_sar where id=r.source_id
      and company_id=r.company_id and reserved_sar>=r.amount_sar;
    if not found then raise exception 'The cash reservation requires reconciliation' using errcode='P0001'; end if;
    update pras_private.cash_funding_requests set status='returned',version=version+1 where id=r.id;
    insert into pras_private.cash_funding_events(request_id,version,actor_id,action,from_status,to_status)
    values(r.id,r.version+1,auth.uid(),'batch_return',r.status,'returned');
   end loop;
 elsif old.status='accounting_posting' and new.status='posted' then
   for r in select * from pras_private.cash_funding_requests n where n.batch_id=new.id and n.status='accounting_queue' order by n.id for update loop
    update pras_private.cash_funding_requests set status='posted',version=version+1,accounting_reference=new.note where id=r.id;
    insert into pras_private.cash_funding_events(request_id,version,actor_id,action,from_status,to_status,note)
    values(r.id,r.version+1,auth.uid(),'accounting_post',r.status,'posted',new.note);
   end loop;
 end if;
 return new;
end; $$;
revoke all on function pras_private.cash_funding_follow_batch() from public,anon,authenticated;
create trigger pras_cash_funding_batch_state after update of status on pras_private.native_cash_requests
for each row execute function pras_private.cash_funding_follow_batch();

create function public.budget_v2_pras_native_cash_funding_workspace()
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare admin boolean;
begin
 select coalesce((select m.system_admin from budget_v2.members m where m.user_id=auth.uid() and m.active and m.removed_at is null),false) into admin;
 if admin then perform budget_v2.require_workspace_system_admin(); else perform pras_private.cash_funding_verified(false); end if;
 return jsonb_build_object('administrator',admin,'companies',coalesce((
  select jsonb_agg(jsonb_build_object('id',c.id,'name',c.name,'can_bank',x.bank,'can_finance',x.finance,'can_cash',x.cash,
   'can_accounting',x.accounting,'can_treasury',x.treasury,'can_admin',admin,'can_final',x.final,
   'can_bank_create',not admin and pras_private.cash_funding_actor_role(auth.uid(),c.id,'bank'),
   'departments',coalesce((select jsonb_agg(jsonb_build_object('id',d.id,'name',d.name) order by d.name)
    from pras_private.payment_company_departments a join pras_private.departments d on d.id=a.department_id
    where a.company_id=c.id and a.active and (x.treasury or exists(select 1 from pras_private.central_effective e
       where e.member=auth.uid() and e.company_id=c.id and e.department_id=d.id::text and e.portal='pras'
          and split_part(e.path,'/',4)='cash' and split_part(e.path,'/',5)='add'))),'[]'::jsonb),
   'projects',coalesce((select jsonb_agg(jsonb_build_object('id',p.id,'name',p.name,'department_id',a.department_id) order by p.name)
    from pras_private.payment_company_projects a join pras_private.projects p on p.id=a.project_id
    where a.company_id=c.id and p.status in ('planned','active')),'[]'::jsonb),
   'batches',case when x.cash then coalesce((select jsonb_agg(jsonb_build_object('id',b.id,'name',b.title,'department_id',b.department_id,
       'project_id',b.project_id,'status',b.status) order by b.title,b.id) from pras_private.native_cash_requests b
       where b.company_id=c.id and b.created_by=auth.uid() and b.status in ('draft','returned')),'[]'::jsonb) else '[]'::jsonb end,
   'accounts',coalesce((select jsonb_agg(jsonb_build_object('id',a.id,'label',a.label,'kind',a.account_type,
      'mine',coalesce(h.holder_id=auth.uid(),false),'holder_id',case when admin then h.holder_id end) order by a.label)
     from pras_private.treasury_accounts a left join pras_private.cash_funding_holders h on h.account_id=a.id
     where a.company_id=c.id and (admin and a.account_type='cash' or not admin and a.status='active' and
       ((a.account_type='cash' and h.holder_id is not null) or (a.account_type='bank' and (x.bank or x.cash))))),'[]'::jsonb),
   'holders',case when admin then coalesce((select jsonb_agg(jsonb_build_object('id',m.user_id,'name',coalesce(m.display_name,m.username)) order by coalesce(m.display_name,m.username))
     from budget_v2.members m where m.active and not m.system_admin and m.removed_at is null
       and pras_private.cash_funding_actor_role(m.user_id,c.id,'cash')),'[]'::jsonb) else '[]'::jsonb end,
   'rows',case when admin then '[]'::jsonb else coalesce((
    select jsonb_agg(to_jsonb(detail) order by detail.actionable desc,detail.created_at desc,detail.id) from (
     select r.id,r.route,r.status,r.version,r.amount_sar::text,r.reference,r.batch_reference,r.bank_reference,r.created_at,
       r.beneficiary,r.source_description,r.proof_reference,r.policy_mode,r.accounting_reference,
       source.label source_label,dest.label destination_label,r.proof_version is not null has_proof, a.actions, cardinality(a.actions)>0 actionable
     from pras_private.cash_funding_requests r left join pras_private.treasury_accounts source on source.id=r.source_id
     join pras_private.treasury_accounts dest on dest.id=r.destination_id
     cross join lateral (select pras_private.cash_funding_actions(r) actions) a
     where r.company_id=c.id and (cardinality(a.actions)>0 or x.finance
        or x.accounting and r.status in ('accounting_queue','posted')
        or r.created_by=auth.uid() or x.bank and r.route='bank' and r.bank_entered_by=auth.uid()
        or x.final and r.route='bank' and r.policy_mode in ('external','portal') and r.status in ('final_approve','bank_proof','accounting_queue','posted')
        or x.cash and auth.uid() in (r.source_holder,r.destination_holder))
     order by cardinality(a.actions)>0 desc,r.created_at desc,r.id limit 150) detail),'[]'::jsonb) end
   ) order by c.name,c.id)
  from pras_private.companies c cross join lateral (
   select not admin and (pras_private.cash_funding_actor_role(auth.uid(),c.id,'bank') or pras_private.cash_funding_actor_role(auth.uid(),c.id,'bank_proof')) bank,
   not admin and pras_private.cash_funding_actor_role(auth.uid(),c.id,'finance') finance,
   not admin and pras_private.cash_funding_actor_role(auth.uid(),c.id,'cash') cash,
   not admin and pras_private.cash_funding_actor_role(auth.uid(),c.id,'accounting') accounting,
   not admin and pras_private.cash_funding_actor_role(auth.uid(),c.id,'treasury') treasury,
   not admin and pras_private.cash_funding_actor_role(auth.uid(),c.id,'final') final,
   not admin and exists(select 1 from pras_private.central_effective e where e.company_id=c.id and e.member=auth.uid()
    and e.portal='pras' and split_part(e.path,'/',4) in ('manager','project') and split_part(e.path,'/',5)='review') manager
  ) x where admin or x.bank or x.finance or x.cash or x.accounting or x.treasury or x.final or x.manager
 ),'[]'::jsonb));
end; $$;

create function public.budget_v2_pras_native_cash_funding_proof(p_id uuid)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare result jsonb;
begin
 perform pras_private.cash_funding_verified(false);
 select jsonb_build_object('name',p.filename,'mime',p.mime,'content',encode(p.content,'base64')) into result
 from pras_private.cash_funding_requests r join pras_private.cash_funding_proofs p on p.request_id=r.id and p.version=r.proof_version
 where r.id=p_id and (pras_private.cash_funding_actor_role(auth.uid(),r.company_id,'finance')
  or pras_private.cash_funding_actor_role(auth.uid(),r.company_id,'accounting') and r.status in ('accounting_queue','posted')
  or r.batch_id is not null and exists(select 1 from pras_private.native_cash_requests b where b.id=r.batch_id
      and ((b.manager_id=auth.uid() and pras_private.cash_funding_manager(auth.uid(),b.company_id,b.department_id,b.project_id,
              case when b.project_id is null then 'manager' else 'project' end))
        or pras_private.cash_funding_accounting(auth.uid(),b.company_id,b.department_id)
           and b.status in ('accounting_audit','finance','accounting_posting','posted')))
  or auth.uid()=r.created_by and (pras_private.cash_funding_actor_role(auth.uid(),r.company_id,'cash')
       or pras_private.cash_funding_actor_role(auth.uid(),r.company_id,'treasury')));
 if result is null then raise exception 'Signed receipt unavailable' using errcode='42501'; end if;
 return result;
end; $$;
revoke all on function public.budget_v2_pras_native_cash_funding_assign_holder(uuid,uuid,uuid),
 public.budget_v2_pras_native_cash_funding_start(uuid,text,uuid,uuid,numeric,text,text,bigint,bigint,text,text,text,text),
 public.budget_v2_pras_native_cash_funding_action(uuid,integer,text,text,text,text,text,text,text),
 public.budget_v2_pras_native_cash_funding_workspace(),public.budget_v2_pras_native_cash_funding_proof(uuid) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_native_cash_funding_assign_holder(uuid,uuid,uuid),
 public.budget_v2_pras_native_cash_funding_start(uuid,text,uuid,uuid,numeric,text,text,bigint,bigint,text,text,text,text),
 public.budget_v2_pras_native_cash_funding_action(uuid,integer,text,text,text,text,text,text,text),
 public.budget_v2_pras_native_cash_funding_workspace(),public.budget_v2_pras_native_cash_funding_proof(uuid) to authenticated;

-- Display custody movements in Batch Closer and reconcile them in account statements.
CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pras_native_cash_detail(p_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare item pras_private.native_cash_requests:=pras_private.require_native_cash_detail(p_id);
begin
  return jsonb_build_object('company_id',item.company_id,'origin_department_id',item.origin_department_id::text,
    'department_id',item.department_id::text,'project_id',item.project_id::text,'title',item.title,
    'version',item.version,'paid_out',item.paid_at is not null,'status',item.status,
    'custody_transfers',coalesce((select jsonb_agg(jsonb_build_object('id',t.id,'status',t.status,'reference',t.reference,
      'amount_sar',t.amount_sar::text,'source',src.label,'destination',ds.label,'has_proof',t.proof_version is not null) order by t.created_at,t.id)
      from pras_private.cash_funding_requests t join pras_private.treasury_accounts src on src.id=t.source_id
      join pras_private.treasury_accounts ds on ds.id=t.destination_id where t.batch_id=p_id),'[]'::jsonb),
    'events',coalesce((select jsonb_agg(jsonb_build_object('status',e.status,'note',e.note,'at',e.recorded_at,'actor',m.display_name) order by e.version)
      from pras_private.native_cash_events e left join budget_v2.members m on m.user_id=e.actor_id where e.request_id=p_id),'[]'),
    'lines',coalesce((select jsonb_agg(jsonb_build_object(
      'line',l.line,'movement_on',l.movement_on,'beneficiary',l.beneficiary,'purpose',l.purpose,'amount_sar',l.amount_sar::text,
      'documents',coalesce((select jsonb_agg(jsonb_build_object('number',d.document_no,'filename',d.filename) order by d.document_no)
        from pras_private.native_cash_proofs d where d.request_id=p_id and d.revision=l.revision and d.line=l.line),'[]')) order by l.line)
      from pras_private.native_cash_content l where l.request_id=p_id and l.revision=item.content_version),'[]'));
end;
$function$;
CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pras_treasury_statement(p_company uuid, p_account uuid, p_from date, p_to date, p_page integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  reviewer text;
  account pras_private.treasury_accounts;
begin
  select role_code into reviewer from pras_private.beneficiary_review_roles
    where company_id=p_company and user_id=auth.uid() and role_code in ('finance','treasury','accounting');
  perform pras_private.treasury_require_role(p_company,reviewer,false);
  if p_page is null or p_page not between 0 and 100000 or p_from>p_to
    or p_from not between date '1900-01-01' and date '9999-12-31'
    or p_to not between date '1900-01-01' and date '9999-12-31' then
    raise exception 'Invalid Treasury statement filters' using errcode='22023';
  end if;
  select * into account from pras_private.treasury_accounts
    where id=p_account and company_id=p_company and status='active';
  if not found then raise exception 'The Treasury account is unavailable for this company' using errcode='42501'; end if;
  return (
    with posted as (
      select r.id,r.received_on as movement_on,r.decided_at as posted_at,case when r.intercompany_transfer_id is null then 'receipt' else 'transfer_in' end as kind,
        r.receipt_reference as reference,r.amount_sar as amount
      from pras_private.treasury_receipts r where r.account_id=account.id and r.status='approved'
      union all
      select p.draft_id,p.executed_on,p.recorded_at,'payment',p.payment_reference,-p.amount_sar
      from pras_private.payment_executions p where p.account_id=account.id
      union all
      select w.draft_id,w.paid_on,ev.created_at,'payroll',
        case when pras_private.native_payroll_full_scope(w.draft_id,w.attempt,auth.uid(),'finance/approve')
          or pras_private.native_payroll_full_scope(w.draft_id,w.attempt,auth.uid(),'bank/proof')
          or pras_private.native_payroll_full_scope(w.draft_id,w.attempt,auth.uid(),'accounting/post')
          then w.bank_reference else 'Payroll payment' end,
        -r.total_sar
      from pras_private.native_payroll_processing w join pras_private.native_payroll_reviews r
        on r.draft_id=w.draft_id and r.attempt=w.attempt
      join pras_private.native_payroll_processing_events ev on ev.draft_id=w.draft_id and ev.stage='paid'
      where w.account_id=account.id and w.company_id=p_company and w.stage in ('paid','posted')
      union all
      select t.id,t.executed_on,e.recorded_at,case when t.destination_id=account.id then 'transfer_in' else 'transfer_out' end,
        t.execution_reference,case when t.destination_id=account.id then t.amount_sar else -t.amount_sar end
      from pras_private.treasury_transfers t join pras_private.treasury_transfer_events e on e.transfer_id=t.id and e.stage='approved' and e.action='execute'
      where t.status='executed' and (t.source_id=account.id or t.destination_id=account.id)
      union all
      select f.id,(f.posted_at at time zone 'Asia/Riyadh')::date,f.posted_at,
        case when f.route='outside_receipt' then 'receipt' when f.destination_id=account.id then 'transfer_in' else 'transfer_out' end,
        coalesce(f.proof_reference,f.bank_reference,f.reference),
        case when f.destination_id=account.id then f.amount_sar else -f.amount_sar end
      from pras_private.cash_funding_requests f
      where f.company_id=p_company and f.posted_at is not null and (f.source_id=account.id or f.destination_id=account.id)
    ),
    opening as (
      select account.opening_sar+coalesce(sum(amount),0) as amount
      from posted where movement_on<p_from
    ),
    period as (
      select id,movement_on,posted_at,kind,reference,amount,
        (select amount from opening)+sum(amount) over (
          order by movement_on,posted_at,kind,id rows unbounded preceding
        ) as balance
      from posted where (p_from is null or movement_on>=p_from) and (p_to is null or movement_on<=p_to)
    ),
    period_totals as (
      select coalesce(sum(amount) filter (where kind='receipt'),0) as receipts,
        coalesce(sum(-amount) filter (where kind in ('payment','payroll')),0) as payments,
        coalesce(sum(amount) filter (where kind='transfer_in'),0) as transfers_in,
        coalesce(sum(-amount) filter (where kind='transfer_out'),0) as transfers_out from period
    ),
    page as (
      select * from period order by movement_on,posted_at,kind,id limit 26 offset p_page*25
    )
    select jsonb_build_object(
      'account_label',account.label,
      'opening_sar',opening.amount::text,
      'receipts_sar',period_totals.receipts::text,
      'payments_sar',period_totals.payments::text,
      'transfers_in_sar',period_totals.transfers_in::text,
      'transfers_out_sar',period_totals.transfers_out::text,
      'closing_sar',(opening.amount+period_totals.receipts-period_totals.payments+period_totals.transfers_in-period_totals.transfers_out)::text,
      'current_balance_sar',account.balance_sar::text,
      'reserved_sar',account.reserved_sar::text,
      'minimum_sar',account.minimum_sar::text,
      'available_sar',greatest(account.balance_sar+pras_private.overdraft_limit(account.id,(now() at time zone 'Asia/Riyadh')::date)-account.minimum_sar-account.reserved_sar,0)::text,
      'overdraft_limit_sar',pras_private.overdraft_limit(account.id,(now() at time zone 'Asia/Riyadh')::date)::text,'overdraft_used_sar',greatest(-account.balance_sar,0)::text,
      'items',coalesce((select jsonb_agg(jsonb_build_object(
        'movement_on',p.movement_on,'kind',p.kind,'reference',p.reference,
        'amount_sar',abs(p.amount)::text,'balance_sar',p.balance::text
      ) order by p.movement_on,p.posted_at,p.kind,p.id) from page p),'[]'::jsonb)
    ) from opening cross join period_totals
  );
end;
$function$;

create table pras_private.native_interbank (
 id uuid primary key, company_id uuid not null references pras_private.companies(id),
 source_id uuid not null references pras_private.treasury_accounts(id),
 destination_id uuid not null references pras_private.treasury_accounts(id),
 amount_sar numeric(14,2) not null check(amount_sar>0),
 purpose text not null, route text not null check(route in('portal','external','finance_only')),
 state text not null default 'finance' check(state in('finance','final','treasury','returned','accounting','posted')),
 bank_by uuid not null, finance_by uuid, final_by uuid, reviewer_by uuid, accounting_by uuid,
 created_at timestamptz not null default clock_timestamp(), approved_at timestamptz,
 approval_evidence text, execution_reference text, executed_on date, posting_reference text, return_reason text,
 check(source_id<>destination_id)
);
create table pras_private.native_interbank_events (
 transfer_id uuid references pras_private.native_interbank(id), stage text, action text not null,
 actor uuid not null, recorded_at timestamptz not null default clock_timestamp(), reference text,
 primary key(transfer_id,stage)
);
alter table pras_private.native_interbank enable row level security;
alter table pras_private.native_interbank_events enable row level security;
revoke all on pras_private.native_interbank,pras_private.native_interbank_events from public,anon,authenticated;

create function pras_private.native_interbank_role(c uuid,r text,a text)
returns boolean language sql stable set search_path='' as $$
 select public.budget_v2_pras_access() and pras_private.review_mfa_ok()
 and exists(select from budget_v2.members m where m.user_id=auth.uid() and m.active
   and m.removed_at is null and not m.system_admin)
 and exists(select from pras_private.central_effective e
   join pras_private.payment_company_departments d on d.company_id=e.company_id and d.department_id::text=e.department_id and d.active
   where e.company_id=c and e.member=auth.uid() and e.portal='pras'
   and e.path=c::text||'/'||e.department_id||'/pras/'||r||'/'||a)
$$;
revoke all on function pras_private.native_interbank_role(uuid,text,text) from public,anon,authenticated;

create function public.budget_v2_pras_native_interbank_submit(p_company uuid,p_id uuid,p_source uuid,p_destination uuid,p_amount numeric,p_purpose text)
returns void language plpgsql security definer set search_path='' as $$
declare description text:=btrim(p_purpose); routing text;
begin
 if not coalesce(pras_private.native_interbank_role(p_company,'bank','upload'),false) then raise exception 'Bank Officer access required' using errcode='42501'; end if;
 if p_id is null or p_source is null or p_destination is null or p_source=p_destination or p_amount is null or not(p_amount>0 and p_amount<1000000000000)
 or p_amount<>round(p_amount,2) or coalesce(length(description),0) not between 1 and 250 then raise exception 'Invalid inter-bank transfer' using errcode='22023'; end if;
 select case when executive_approval_enabled then 'unsupported'
   when portal_executive_required and single_external_bank_executive then 'portal'
   when portal_executive_required then 'unsupported'
   when single_external_bank_executive then 'external' else 'finance_only' end
 into strict routing from pras_private.companies where id=p_company;
 if routing='unsupported' then raise exception 'This company approval policy is not supported for inter-bank transfer' using errcode='22023'; end if;
 insert into pras_private.native_interbank(id,company_id,source_id,destination_id,amount_sar,purpose,route,bank_by)
 values(p_id,p_company,p_source,p_destination,p_amount,description,routing,auth.uid()) on conflict do nothing;
 if not found then
   if exists(select from pras_private.native_interbank t where (t.id,t.company_id,t.source_id,t.destination_id,t.amount_sar,t.purpose,t.bank_by)
    =(p_id,p_company,p_source,p_destination,p_amount,description,auth.uid())) then return; end if;
   raise exception 'Transfer ID already used' using errcode='22023';
 end if;
 perform 1 from pras_private.treasury_accounts where id in(p_source,p_destination) and company_id=p_company order by id for update;
 if (select count(*) from pras_private.treasury_accounts where id in(p_source,p_destination) and company_id=p_company and account_type='bank' and status='active')<>2 then
   raise exception 'Choose two active bank accounts in the same company' using errcode='22023';
 end if;
 update pras_private.treasury_accounts set reserved_sar=reserved_sar+p_amount where id=p_source
 and balance_sar-minimum_sar-reserved_sar>=p_amount;
 if not found then raise exception 'Insufficient available liquidity' using errcode='22023'; end if;
 insert into pras_private.native_interbank_events values(p_id,'submit','submit',auth.uid(),clock_timestamp(),null);
end $$;

create function public.budget_v2_pras_native_interbank_action(p_company uuid,p_id uuid,p_action text,p_reference text,p_executed_on date default null,p_approval_evidence text default null)
returns void language plpgsql security definer set search_path='' as $$
declare t pras_private.native_interbank; actor uuid:=auth.uid();
 ref text:=nullif(btrim(p_reference),''); proof text:=nullif(btrim(p_approval_evidence),''); permitted boolean;
begin
 select * into t from pras_private.native_interbank where id=p_id and company_id=p_company for update;
 if not found then raise exception 'Transfer unavailable' using errcode='42501'; end if;
 if p_action='confirm_execution' and t.state in('accounting','posted') and t.reviewer_by=actor
   and t.execution_reference=ref and t.executed_on=p_executed_on and t.approval_evidence=proof
   and pras_private.native_interbank_role(p_company,'treasury','add') then return; end if;
 if p_action='post' and t.state='posted' and t.accounting_by=actor and t.posting_reference=ref
   and pras_private.native_interbank_role(p_company,'accounting','post') then return; end if;
 permitted:=case t.state when 'finance' then pras_private.native_interbank_role(p_company,'finance','approve')
   when 'final' then pras_private.native_interbank_role(p_company,'final','approve')
   when 'treasury' then pras_private.native_interbank_role(p_company,'treasury','add')
   when 'accounting' then pras_private.native_interbank_role(p_company,'accounting','post') else false end;
 if not coalesce(permitted,false) or actor in(t.bank_by,coalesce(t.finance_by,t.bank_by),coalesce(t.final_by,t.bank_by),coalesce(t.reviewer_by,t.bank_by)) then
   raise exception 'Independent authorized operator required' using errcode='42501';
 end if;
 if ((p_action='return' and t.state in('finance','final')) or
     (p_action='confirmed_not_executed' and t.state='treasury')) and length(ref) between 1 and 500 then
   update pras_private.treasury_accounts set reserved_sar=reserved_sar-t.amount_sar where id=t.source_id and reserved_sar>=t.amount_sar;
   if not found then raise exception 'Transfer reservation is missing'; end if;
   update pras_private.native_interbank set state='returned',return_reason=ref where id=p_id;
 elsif p_action='approve' and t.state='finance' then
   perform pras_private.require_approval_amount(p_company,actor,t.amount_sar);
   update pras_private.native_interbank set state=case when route='portal' then 'final' else 'treasury' end,
     finance_by=actor,approved_at=clock_timestamp() where id=p_id;
 elsif p_action='approve' and t.state='final' then
   perform pras_private.require_approval_amount(p_company,actor,t.amount_sar);
   update pras_private.native_interbank set state='treasury',final_by=actor,approved_at=clock_timestamp() where id=p_id;
 elsif p_action='confirm_execution' and t.state='treasury' then
   if coalesce(length(ref),0) not between 1 and 120 or coalesce(length(proof),0) not between 1 and 500
     or (t.route='external' and lower(ref)=lower(proof)) or p_executed_on is null
     or p_executed_on not between (t.approved_at at time zone 'Asia/Riyadh')::date and (now() at time zone 'Asia/Riyadh')::date then
      raise exception 'Record valid independent approval evidence, execution date and bank reference' using errcode='22023'; end if;
   perform pras_private.require_open_fiscal_date(p_company,p_executed_on);
   perform 1 from pras_private.treasury_accounts where id in(t.source_id,t.destination_id) and company_id=p_company order by id for update;
   update pras_private.treasury_accounts set balance_sar=balance_sar-t.amount_sar,reserved_sar=reserved_sar-t.amount_sar
    where id=t.source_id and company_id=p_company and status='active' and account_type='bank' and reserved_sar>=t.amount_sar
    and balance_sar-minimum_sar>=reserved_sar;
   if not found then raise exception 'Source liquidity or transfer reservation unavailable' using errcode='22023'; end if;
   update pras_private.treasury_accounts set balance_sar=balance_sar+t.amount_sar
    where id=t.destination_id and company_id=p_company and status='active' and account_type='bank';
   if not found then raise exception 'Destination account unavailable' using errcode='22023'; end if;
   insert into pras_private.treasury_transfers(id,company_id,source_id,destination_id,amount_sar,purpose,created_by,status,
     finance_by,first_by,approved_at,executed_on,execution_reference)
   values(t.id,p_company,t.source_id,t.destination_id,t.amount_sar,t.purpose,t.bank_by,'executed',t.finance_by,t.final_by,t.approved_at,p_executed_on,ref);
   insert into pras_private.treasury_transfer_events(transfer_id,stage,action,actor) values(t.id,'approved','execute',actor);
   update pras_private.native_interbank set state='accounting',reviewer_by=actor,execution_reference=ref,
     executed_on=p_executed_on,approval_evidence=proof where id=p_id;
 elsif p_action='post' and t.state='accounting' and length(ref) between 1 and 120 then
   update pras_private.native_interbank set state='posted',accounting_by=actor,posting_reference=ref where id=p_id;
 else raise exception 'Action is not valid in this stage' using errcode='22023'; end if;
 insert into pras_private.native_interbank_events values(p_id,t.state,p_action,actor,clock_timestamp(),ref);
end $$;

create function public.budget_v2_pras_native_interbank_accounts(p_company uuid)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
 if not coalesce(pras_private.native_interbank_role(p_company,'bank','upload'),false) then raise exception 'Bank Officer access required' using errcode='42501'; end if;
 return coalesce((select jsonb_agg(jsonb_build_object('id',id,'label',label) order by label,id)
  from pras_private.treasury_accounts where company_id=p_company and account_type='bank' and status='active'),'[]');
end $$;

create function public.budget_v2_pras_native_interbank_queue(p_company uuid,p_page integer default 0)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare bank boolean:=pras_private.native_interbank_role(p_company,'bank','upload');
 finance boolean:=pras_private.native_interbank_role(p_company,'finance','approve');
 final boolean:=pras_private.native_interbank_role(p_company,'final','approve');
 treasury boolean:=pras_private.native_interbank_role(p_company,'treasury','add');
 accounting boolean:=pras_private.native_interbank_role(p_company,'accounting','post');
begin
 if not coalesce(bank or finance or final or treasury or accounting,false) then raise exception 'Inter-bank queue unavailable' using errcode='42501'; end if;
 if p_page is null or p_page not between 0 and 10000 then raise exception 'Invalid page' using errcode='22023'; end if;
 return coalesce((select jsonb_agg(to_jsonb(q) order by q.created_at desc,q.id desc) from (
   select t.id,t.created_at,t.state,t.route,t.amount_sar::text,t.purpose,s.label source,d.label destination,
   t.approval_evidence,t.execution_reference,t.executed_on,t.posting_reference,t.return_reason,
   case when auth.uid() in(t.bank_by,coalesce(t.finance_by,t.bank_by),coalesce(t.final_by,t.bank_by),coalesce(t.reviewer_by,t.bank_by))
      then array[]::text[]
     when finance and state='finance' then array['approve','return']
     when final and state='final' then array['approve','return']
     when treasury and state='treasury' then array['confirm_execution','confirmed_not_executed']
     when accounting and state='accounting' then array['post'] else array[]::text[] end as actions
   from pras_private.native_interbank t join pras_private.treasury_accounts s on s.id=t.source_id
    join pras_private.treasury_accounts d on d.id=t.destination_id
   where t.company_id=p_company and ((bank and t.bank_by=auth.uid()) or finance
     or ((final or treasury) and t.finance_by is not null)
     or (accounting and t.state in('accounting','posted')))
   order by t.created_at desc,t.id desc limit 50 offset 50*p_page
 ) q),'[]');
end $$;
revoke all on function public.budget_v2_pras_native_interbank_submit(uuid,uuid,uuid,uuid,numeric,text),
 public.budget_v2_pras_native_interbank_action(uuid,uuid,text,text,date,text),
 public.budget_v2_pras_native_interbank_accounts(uuid),
 public.budget_v2_pras_native_interbank_queue(uuid,integer) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_native_interbank_submit(uuid,uuid,uuid,uuid,numeric,text),
 public.budget_v2_pras_native_interbank_action(uuid,uuid,text,text,date,text),
 public.budget_v2_pras_native_interbank_accounts(uuid),
 public.budget_v2_pras_native_interbank_queue(uuid,integer) to authenticated;

create table pras_private.native_bank_collections(
 id uuid primary key, company_id uuid not null references pras_private.companies(id), account_id uuid not null references pras_private.treasury_accounts(id),
 received_on date not null, amount_sar numeric(14,2) not null check(amount_sar>0 and amount_sar<1000000000000),
 statement_ref text not null, source_ref text not null, payer text not null, submitted_by uuid not null references budget_v2.members(user_id),
 submitted_at timestamptz not null default clock_timestamp(), state text not null default 'finance' check(state in ('finance','returned','accounting','posted')),
 finance_by uuid, finance_at timestamptz, finance_note text, accounting_by uuid, posted_at timestamptz, posting_ref text
);
alter table pras_private.native_bank_collections enable row level security;
revoke all on pras_private.native_bank_collections from public,anon,authenticated;
create unique index native_bank_collection_statement_unique on pras_private.native_bank_collections(account_id,lower(statement_ref)) where state<>'returned';
create function pras_private.native_collection_role(c uuid,r text,a text) returns boolean language sql stable set search_path='' as $$
 select public.budget_v2_pras_access() and pras_private.review_mfa_ok()
 and exists(select from budget_v2.members m where m.user_id=auth.uid() and m.active and not m.system_admin and m.removed_at is null)
 and exists(select from pras_private.central_effective e join pras_private.payment_company_departments d
 on d.company_id=e.company_id and d.department_id::text=e.department_id and d.active
 where e.company_id=c and e.member=auth.uid() and e.portal='pras'
 and e.path=c::text||'/'||e.department_id||'/pras/'||r||'/'||a)
$$;
revoke all on function pras_private.native_collection_role(uuid,text,text) from public,anon,authenticated;
create function public.budget_v2_pras_native_bank_collection_submit(p_company uuid,p_id uuid,p_account uuid,p_on date,p_amount numeric,p_payer text,p_source_ref text,p_statement_ref text) returns void
language plpgsql security definer set search_path='' as $$
declare actor uuid:=auth.uid(); ref text:=btrim(p_statement_ref); payer_name text:=btrim(p_payer); v_source_ref text:=btrim(p_source_ref);
begin
 if not coalesce(pras_private.native_collection_role(p_company,'bank','upload'),false) then raise exception 'Bank Officer access required' using errcode='42501';end if;
 if p_id is null or p_on is null or p_on not between date '1900-01-01' and (now() at time zone 'Asia/Riyadh')::date
  or p_amount is null or not(p_amount>0 and p_amount<1000000000000) or p_amount<>round(p_amount,2)
  or coalesce(length(ref),0) not between 1 and 120 or coalesce(length(v_source_ref),0) not between 1 and 150
  or coalesce(length(payer_name),0) not between 1 and 150 then raise exception 'Invalid incoming bank collection' using errcode='22023';end if;
 perform 1 from pras_private.treasury_accounts a where a.id=p_account and a.company_id=p_company and a.account_type='bank' and a.status='active';
 if not found then raise exception 'Choose an active bank account in this company' using errcode='22023';end if;
 if exists(select from pras_private.native_bank_collections n where
   (n.id,n.company_id,n.account_id,n.received_on,n.amount_sar,n.payer,n.source_ref,n.statement_ref,n.submitted_by)=
   (p_id,p_company,p_account,p_on,p_amount,payer_name,v_source_ref,ref,actor)) then return;end if;
 if exists(select from pras_private.treasury_receipts r where r.account_id=p_account and lower(r.receipt_reference)=lower(ref) and r.status<>'returned') then
  raise exception 'Statement reference already recorded' using errcode='23505';end if;
 insert into pras_private.native_bank_collections(id,company_id,account_id,received_on,amount_sar,statement_ref,source_ref,payer,submitted_by)
 values(p_id,p_company,p_account,p_on,p_amount,ref,v_source_ref,payer_name,actor);
end $$;
create function public.budget_v2_pras_native_bank_collection_action(p_company uuid,p_id uuid,p_action text,p_reference text default null) returns void
language plpgsql security definer set search_path='' as $$
declare x pras_private.native_bank_collections; actor uuid:=auth.uid(); ref text:=nullif(btrim(p_reference),'');
begin
 if p_action in('approve','return') then
  if not coalesce(pras_private.native_collection_role(p_company,'finance','approve'),false) then raise exception 'Finance access required' using errcode='42501';end if;
 elsif p_action='post' then
  if not coalesce(pras_private.native_collection_role(p_company,'accounting','post'),false) then raise exception 'Accounting access required' using errcode='42501';end if;
 else raise exception 'Unknown action' using errcode='22023';end if;
 select * into x from pras_private.native_bank_collections n where n.id=p_id and n.company_id=p_company for update;
 if not found or actor=x.submitted_by then raise exception 'Independent authorized operator required' using errcode='42501';end if;
 if coalesce(length(ref),0)>150 or (p_action in('return','post') and ref is null) then raise exception 'Enter the required reference or return reason' using errcode='22023';end if;
 if p_action='approve' and x.state in('accounting','posted') and x.finance_by=actor then return;end if;
 if p_action='post' and x.state='posted' and x.accounting_by=actor and x.posting_ref=ref then return;end if;
 if p_action='post' then
  if x.state<>'accounting' or actor=x.finance_by then raise exception 'An approved collection and independent accountant are required' using errcode='42501';end if;
  update pras_private.native_bank_collections set state='posted',accounting_by=actor,posting_ref=ref,posted_at=clock_timestamp() where id=x.id;
 elsif x.state<>'finance' then raise exception 'Collection already decided' using errcode='22023';
 elsif p_action='return' then
  update pras_private.native_bank_collections set state='returned',finance_by=actor,finance_at=clock_timestamp(),finance_note=ref where id=x.id;
 else
  perform pras_private.require_approval_amount(p_company,actor,x.amount_sar);
  perform pras_private.require_open_fiscal_date(p_company,x.received_on);
  perform 1 from pras_private.treasury_accounts a where a.id=x.account_id and a.company_id=p_company and a.account_type='bank' and a.status='active' for update;
  if not found then raise exception 'Receiving bank account is not active' using errcode='22023';end if;
  insert into pras_private.treasury_receipts(id,account_id,received_on,amount_sar,receipt_reference,payer,status,submitted_by,submitted_at,decided_by,decided_at,decision_note)
  values(x.id,x.account_id,x.received_on,x.amount_sar,x.statement_ref,x.payer,'approved',x.submitted_by,x.submitted_at,actor,clock_timestamp(),ref);
  update pras_private.treasury_accounts set balance_sar=balance_sar+x.amount_sar where id=x.account_id;
  update pras_private.native_bank_collections set state='accounting',finance_by=actor,finance_at=clock_timestamp(),finance_note=ref where id=x.id;
 end if;
end $$;
create function public.budget_v2_pras_native_bank_collection_queue(p_company uuid) returns jsonb
language sql stable security definer set search_path='' as $$
 select coalesce(jsonb_agg(to_jsonb(q) order by submitted_at desc,id desc),'[]'::jsonb) from (
 select x.*, a.label account_label from pras_private.native_bank_collections x
 join pras_private.treasury_accounts a on a.id=x.account_id and a.company_id=x.company_id
 where x.company_id=p_company and (
 (x.submitted_by=auth.uid() and pras_private.native_collection_role(p_company,'bank','upload'))
 or pras_private.native_collection_role(p_company,'finance','approve')
 or (x.state in('accounting','posted') and pras_private.native_collection_role(p_company,'accounting','post')))
 order by x.submitted_at desc,x.id desc limit 100
 ) q
$$;
revoke all on function public.budget_v2_pras_native_bank_collection_submit(uuid,uuid,uuid,date,numeric,text,text,text),
public.budget_v2_pras_native_bank_collection_action(uuid,uuid,text,text),public.budget_v2_pras_native_bank_collection_queue(uuid) from public,anon;
grant execute on function public.budget_v2_pras_native_bank_collection_submit(uuid,uuid,uuid,date,numeric,text,text,text),
public.budget_v2_pras_native_bank_collection_action(uuid,uuid,text,text),public.budget_v2_pras_native_bank_collection_queue(uuid) to authenticated;
