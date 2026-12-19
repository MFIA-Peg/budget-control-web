begin;
alter table pras_private.treasury_accounts add column if not exists bank_officer_id uuid references budget_v2.members(user_id);
create or replace function pras_private.treasury_definition_permission(p_company uuid,p_action text,p_write boolean)
returns boolean language plpgsql stable set search_path='' as $$
begin
 if p_action not in ('add','edit','view') or not coalesce(pras_private.review_mfa_ok() and (not p_write or pras_private.recent_review_totp()),false) then return false;end if;
 if pras_private.master_company_scope(auth.uid(),p_company) then return true;end if;
 return exists(select 1 from pras_private.central_effective e join pras_private.payment_company_departments d
 on d.company_id=e.company_id and d.department_id::text=e.department_id and d.active
 where e.member=auth.uid() and e.company_id=p_company and e.portal='pras'
 and split_part(e.path,'/',4)='treasury'
 and (split_part(e.path,'/',5)=p_action or p_action='view' and split_part(e.path,'/',5) in ('add','edit')));
end; $$;
revoke all on function pras_private.treasury_definition_permission(uuid,text,boolean) from public,anon,authenticated;

create or replace function public.budget_v2_pras_treasury_definition_access()
returns boolean language plpgsql stable security definer set search_path='' as $$
begin
 perform pras_private.cash_funding_verified(false);
 return exists(select 1 from pras_private.companies c where pras_private.treasury_definition_permission(c.id,'view',false));
end; $$;
revoke all on function public.budget_v2_pras_treasury_definition_access() from public,anon;
grant execute on function public.budget_v2_pras_treasury_definition_access() to authenticated;
create or replace function public.budget_v2_pras_treasury_definitions(p_kind text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
 perform pras_private.cash_funding_verified(false);
 if p_kind is null or p_kind not in ('bank','cash') then raise exception 'Select bank accounts or cash boxes' using errcode='22023';end if;
 return (with scope as materialized (
  select c.id,c.name,pras_private.treasury_definition_permission(c.id,'add',false) can_add,
   pras_private.treasury_definition_permission(c.id,'edit',false) can_edit
  from pras_private.companies c where pras_private.treasury_definition_permission(c.id,'view',false)
 )
 select jsonb_build_object('companies',coalesce((select jsonb_agg(jsonb_build_object('id',s.id,'name',s.name,'can_add',s.can_add,'can_edit',s.can_edit,
 'holders',coalesce((select jsonb_agg(jsonb_build_object('id',m.user_id,'name',coalesce(m.display_name,m.username)) order by coalesce(m.display_name,m.username))
 from budget_v2.members m where m.active and not m.system_admin and m.removed_at is null and pras_private.cash_funding_actor_role(m.user_id,s.id,case p_kind when 'cash' then 'cash' else 'bank' end)),'[]'::jsonb))
 order by s.name,s.id) from scope s),'[]'::jsonb),
 'records',coalesce((select jsonb_agg(jsonb_build_object('id',a.id,'name',a.label,'company_id',s.id,'company',s.name,
 'status',a.status,'bank_name',a.bank_name,'account_number',a.account_number,'holder_id',case p_kind when 'cash' then h.holder_id else a.bank_officer_id end,'holder_name',coalesce(m.display_name,m.username),'can_edit',s.can_edit)
 order by s.name,a.label,a.id) from scope s join pras_private.treasury_accounts a on a.company_id=s.id and a.account_type=p_kind
 left join pras_private.cash_funding_holders h on h.account_id=a.id and h.company_id=s.id left join budget_v2.members m on m.user_id=case p_kind when 'cash' then h.holder_id else a.bank_officer_id end),'[]'::jsonb)));
end; $$;

create or replace function public.budget_v2_pras_save_treasury_definition(p_kind text,p_id uuid,p_company uuid,p_name text,p_expected_name text,p_bank_name text,p_account_number text,p_holder uuid,p_expected_bank_name text,p_expected_account_number text,p_expected_holder uuid)
returns void language plpgsql security definer set search_path='' as $$
declare a pras_private.treasury_accounts%rowtype; entry_name text:=btrim(coalesce(p_name,'')); bn text:=nullif(btrim(coalesce(p_bank_name,'')),''); an text:=nullif(btrim(coalesce(p_account_number,'')),''); current_holder uuid; v_account_id uuid; expected_action text:=case when p_id is null then 'add' else 'edit' end;
begin
 perform pras_private.cash_funding_verified(true);
 if not pras_private.treasury_definition_permission(p_company,expected_action,true) then raise exception 'Verified Treasury Reviewer permission required for this company' using errcode='42501';end if;
 if p_kind is null or p_kind not in ('bank','cash') or length(entry_name) not between 1 and 120 or entry_name ~ '[[:cntrl:]]' then raise exception 'Enter an account name and type' using errcode='22023';end if;
 if p_kind='bank' and (bn is null or an is null or length(bn)>120 or length(an)>100 or bn ~ '[[:cntrl:]]' or an ~ '[[:cntrl:]]' ) then raise exception 'Enter bank name and account number' using errcode='22023';end if;
 if p_kind='cash' and (bn is not null or an is not null) then raise exception 'Cash boxes do not have bank account numbers' using errcode='22023';end if;
 if p_holder is not null and not pras_private.cash_funding_actor_role(p_holder,p_company,case p_kind when 'cash' then 'cash' else 'bank' end) then raise exception 'Select an assigned Bank Officer or Petty Cash Holder for this company' using errcode='42501';end if;
 perform 1 from pras_private.companies where id=p_company for update;
 if not found then raise exception 'Company unavailable' using errcode='42501';end if;
 if p_id is null then
  insert into pras_private.treasury_accounts(id,company_id,account_type,label,opening_sar,balance_sar,minimum_sar,evidence_reference,status,created_by,bank_name,account_number,bank_officer_id)
   values(gen_random_uuid(),p_company,p_kind,entry_name,0,0,0,null,'defined',auth.uid(),bn,an,case when p_kind='bank' then p_holder end) returning id into v_account_id;
 else
  select * into a from pras_private.treasury_accounts where id=p_id and company_id=p_company and account_type=p_kind for update;
  if not found then raise exception 'Authorized account unavailable' using errcode='42501';end if;
  if p_kind='bank' then current_holder:=a.bank_officer_id;else select h.holder_id into current_holder from pras_private.cash_funding_holders h where h.account_id=a.id;end if;
  if a.label is distinct from p_expected_name or a.bank_name is distinct from p_expected_bank_name or a.account_number is distinct from p_expected_account_number or current_holder is distinct from p_expected_holder then raise exception 'Definition changed. Refresh the list.' using errcode='40001';end if;
  if p_kind='bank' and (a.status='pending_finance' and (a.bank_name is distinct from bn or a.account_number is distinct from an) or a.status='active' and ((a.bank_name is not null and a.bank_name is distinct from bn) or (a.account_number is not null and a.account_number is distinct from an))) then raise exception 'Return a pending opening balance before changing bank identity; active accounts cannot be changed' using errcode='22023';end if;
  if p_kind='cash' and current_holder is distinct from p_holder and exists(select 1 from pras_private.cash_funding_requests r where r.company_id=p_company and (r.source_id=a.id or r.destination_id=a.id) and r.status not in ('posted','returned','accounting_queue')) then raise exception 'Complete open funding requests before reassigning' using errcode='P0001';end if;
  update pras_private.treasury_accounts set label=entry_name,bank_name=bn,account_number=an,bank_officer_id=case when p_kind='bank' then p_holder end where id=a.id;
  v_account_id:=a.id;
 end if;
 if p_kind='cash' and current_holder is distinct from p_holder then
  if p_holder is null then delete from pras_private.cash_funding_holders h where h.account_id=v_account_id;
  else insert into pras_private.cash_funding_holders(account_id,company_id,holder_id,assigned_by)
  values(v_account_id,p_company,p_holder,auth.uid()) on conflict on constraint cash_funding_holders_pkey do update set holder_id=excluded.holder_id,assigned_by=excluded.assigned_by,assigned_at=clock_timestamp();end if;
 end if;
 insert into pras_private.treasury_account_events(account_id,event,actor_id,note) values(v_account_id,'definition_changed',auth.uid(),jsonb_build_object('action',expected_action,'prior_label',a.label,'label',entry_name,'prior_bank_name',a.bank_name,'bank_name',bn,'prior_holder',current_holder,'holder',p_holder)::text);
end; $$;
revoke all on function public.budget_v2_pras_treasury_definitions(text),public.budget_v2_pras_save_treasury_definition(text,uuid,uuid,text,text,text,text,uuid,text,text,uuid) from public,anon;
grant execute on function public.budget_v2_pras_treasury_definitions(text) to authenticated;
grant execute on function public.budget_v2_pras_save_treasury_definition(text,uuid,uuid,text,text,text,text,uuid,text,text,uuid) to authenticated;
create or replace function public.budget_v2_pras_save_treasury_definition(p_kind text,p_id uuid,p_company uuid,p_name text,p_expected_name text)
returns void language plpgsql security definer set search_path='' as $$begin raise exception 'Use Treasury definitions in the updated PRAS workspace' using errcode='42501';end;$$;
create or replace function public.budget_v2_pras_delete_treasury_definition(p_kind text,p_id uuid)
returns void language plpgsql security definer set search_path='' as $$begin raise exception 'Deletion is not permitted for Treasury definitions' using errcode='42501';end;$$;
create or replace function public.budget_v2_pras_native_cash_funding_assign_holder(p_company uuid,p_account uuid,p_holder uuid)
returns void language plpgsql security definer set search_path='' as $$begin raise exception 'Manage the holder inside Treasury Cash Boxes' using errcode='42501';end;$$;
CREATE OR REPLACE FUNCTION public.budget_v2_pras_central_submit_opening(p_company uuid, p_id uuid, p_opening numeric, p_minimum numeric, p_evidence text, p_opening_on date, p_bank_name text, p_account_number text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare account pras_private.treasury_accounts%rowtype;
 company pras_private.companies%rowtype; account_limit integer;
 evidence text:=btrim(coalesce(p_evidence,''));
begin
 perform budget_v2.require_operations_identity();
 if not (pras_private.central_opening_role(p_company,'treasury',true) or pras_private.central_opening_role(p_company,'bank',true)) then
  raise exception 'A verified Bank Officer or Treasury Reviewer is required' using errcode='42501';
 end if;
 if p_opening_on is null or p_opening_on not between date '1900-01-01' and (now() at time zone 'Asia/Riyadh')::date then raise exception 'Enter the actual opening balance date' using errcode='22023'; end if;
 perform pras_private.require_open_fiscal_date(p_company,p_opening_on);
 if p_id is null or length(evidence) not between 1 and 150 or p_opening is null
   or not(p_opening>=0 and p_opening<1000000000000) or p_opening<>round(p_opening,2)
   or p_minimum is null or not(p_minimum>=0 and p_minimum<1000000000000) or p_minimum<>round(p_minimum,2) then
  raise exception 'Enter a valid opening balance, minimum balance, and evidence reference' using errcode='22023';
 end if;
 select * into company from pras_private.companies where id=p_company for update;
 select * into account from pras_private.treasury_accounts where id=p_id and company_id=p_company for update;
 if not found then raise exception 'Select an account defined for this company' using errcode='42501'; end if;
 if not coalesce(pras_private.central_opening_role(p_company,case account.account_type when 'bank' then 'bank' when 'cash' then 'treasury' end,true),false) then
  raise exception 'Bank Officer submits bank balances; Treasury Reviewer submits cash box balances' using errcode='42501';
 end if;
 if account.account_type='bank' and (length(btrim(coalesce(account.bank_name,''))) not between 1 and 120 or length(btrim(coalesce(account.account_number,''))) not between 1 and 100 or account.bank_name is distinct from btrim(coalesce(p_bank_name,'')) or account.account_number is distinct from btrim(coalesce(p_account_number,''))) then raise exception 'Complete or refresh the bank definition in Treasury before submitting opening balance' using errcode='22023'; end if;
 if account.status='pending_finance' and account.created_by=auth.uid()
  and (account.opening_sar,account.minimum_sar,account.evidence_reference,account.opening_on,coalesce(account.bank_name,''),coalesce(account.account_number,''))=(p_opening,p_minimum,evidence,p_opening_on,case when account.account_type='bank' then btrim(p_bank_name) else '' end,case when account.account_type='bank' then btrim(p_account_number) else '' end) then return; end if;
 if not (account.status in ('defined','rejected') or (account.status='returned' and account.created_by=auth.uid())) then raise exception 'This account no longer awaits its opening balance. Refresh the list.' using errcode='P0001'; end if;
 account_limit:=case account.account_type when 'bank' then company.bank_account_limit else company.cash_box_limit end;
 if account_limit is not null and (select count(*) from pras_private.treasury_accounts
   where company_id=p_company and account_type=account.account_type and status in ('pending_finance','active'))>=account_limit then
  raise exception 'The company has reached its limit for this Treasury account type' using errcode='22023';
 end if;
 update pras_private.treasury_accounts set opening_sar=p_opening,opening_on=p_opening_on,minimum_sar=p_minimum,evidence_reference=evidence,
  created_by=auth.uid(),status='pending_finance',definition_submission_id=p_id,finance_by=null,decision_note=null
  where id=p_id and company_id=p_company and (status in ('defined','rejected') or (status='returned' and created_by=auth.uid()));
 if not found then raise exception 'This account changed. Refresh the list.' using errcode='P0001'; end if;
 insert into pras_private.treasury_account_events(account_id,event,actor_id) values(p_id,'submitted',auth.uid());
end; $function$;
CREATE OR REPLACE FUNCTION public.budget_v2_pras_central_opening_worklist()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 perform budget_v2.require_operations_identity();
 return coalesce((select jsonb_agg(jsonb_build_object('id',c.id,'name',c.name,
   'can_submit',access.cash_submit or access.bank_submit,'can_approve',access.approve,'accounts',coalesce((
     select jsonb_agg(jsonb_build_object('id',a.id,'label',a.label,'type',a.account_type,'status',a.status,'opening_on',a.opening_on,'bank_name',a.bank_name,'account_number',a.account_number,
       'opening_sar',case when (a.status='pending_finance' and access.approve or a.status='returned' and a.created_by=auth.uid()) then a.opening_sar::text end,
       'minimum_sar',case when (a.status='pending_finance' and access.approve or a.status='returned' and a.created_by=auth.uid()) then a.minimum_sar::text end,
       'evidence',case when (a.status='pending_finance' and access.approve or a.status='returned' and a.created_by=auth.uid()) then a.evidence_reference end,
       'can_submit',(case a.account_type when 'bank' then access.bank_submit when 'cash' then access.cash_submit else false end) and (a.status in ('defined','rejected') or (a.status='returned' and a.created_by=auth.uid())),
       'return_reason',case when a.status='returned' and a.created_by=auth.uid() and (case a.account_type when 'bank' then access.bank_submit when 'cash' then access.cash_submit else false end) then a.decision_note end,
       'can_decide',access.approve and a.status='pending_finance' and a.created_by<>auth.uid()) order by a.account_type,a.label,a.id)
     from pras_private.treasury_accounts a where a.company_id=c.id and
        (((case a.account_type when 'bank' then access.bank_submit when 'cash' then access.cash_submit else false end) and (a.status in ('defined','rejected') or (a.status='returned' and a.created_by=auth.uid()))) or (access.approve and a.status='pending_finance'))
   ),'[]'::jsonb)) order by c.name,c.id)
 from pras_private.companies c
 cross join lateral (select pras_private.central_opening_role(c.id,'treasury',false) cash_submit,
   pras_private.central_opening_role(c.id,'bank',false) bank_submit,
   pras_private.central_opening_role(c.id,'finance',false) approve) access
 where access.cash_submit or access.bank_submit or access.approve),'[]'::jsonb);
end; $function$;
CREATE OR REPLACE FUNCTION public.budget_v2_pras_fiscal_closures(p_company uuid, p_year integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform pras_private.cash_funding_verified(false);
  if not pras_private.central_opening_role(p_company,'finance',false) then raise exception 'Finance Manager for this company is required' using errcode='42501';end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.fiscal_month) from (
    select c.fiscal_month,c.closed,
      (select e.reason from pras_private.fiscal_closure_events e where (e.company_id,e.fiscal_year,e.fiscal_month)
        =(c.company_id,c.fiscal_year,c.fiscal_month) order by e.id desc limit 1) as reason
    from pras_private.fiscal_closures c where c.company_id=p_company and c.fiscal_year=p_year
  )q),'[]'::jsonb);
end;
$function$;
CREATE OR REPLACE FUNCTION public.budget_v2_pras_set_fiscal_closure(p_company uuid, p_year integer, p_month integer, p_closed boolean, p_reason text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare start_on date; end_on date; current_state boolean; reason_text text:=btrim(p_reason);
begin
  perform pras_private.cash_funding_verified(true);
  if not pras_private.central_opening_role(p_company,'finance',true) then raise exception 'Verified Finance Manager for this company is required' using errcode='42501';end if;
  if not pras_private.recent_review_totp() then raise exception 'Confirm your authenticator before changing fiscal closure' using errcode='42501'; end if;
  if p_year is null or p_year not between 1900 and 9998 or p_month is null or p_month not between 0 and 12
    or p_closed is null or coalesce(length(reason_text),0) not between 1 and 500
    or not exists(select 1 from pras_private.companies where id=p_company) then
    raise exception 'Choose a company and fiscal period, and enter a reason' using errcode='22023';
  end if;
  start_on:=make_date(p_year,greatest(p_month,1),1);
  end_on:=case when p_month=0 then make_date(p_year+1,1,1) else (start_on+interval '1 month')::date end;
  perform pras_private.lock_fiscal_company(p_company);
  select closed into current_state from pras_private.fiscal_closures
    where company_id=p_company and fiscal_year=p_year and fiscal_month=p_month;
  if coalesce(current_state,false)=p_closed then return; end if;
  if not p_closed and p_month>0 and exists(select 1 from pras_private.fiscal_closures
    where company_id=p_company and fiscal_year=p_year and fiscal_month=0 and closed) then
    raise exception 'Reopen the fiscal year before reopening an individual month' using errcode='22023';
  end if;
  if p_closed and (
    exists(select 1 from pras_private.payment_request_submissions s
      join pras_private.payment_monthly_limits b on b.id=s.budget_id
      where s.company_id=p_company and b.period>=start_on and b.period<end_on and s.reserved_sar>0)
    or exists(select 1 from pras_private.treasury_receipts r join pras_private.treasury_accounts a on a.id=r.account_id
      where a.company_id=p_company and r.status='pending_finance' and r.received_on>=start_on and r.received_on<end_on)
  ) then
    raise exception 'Complete or return the pending payments and receipts in this period before closing it' using errcode='22023';
  end if;
  insert into pras_private.fiscal_closures(company_id,fiscal_year,fiscal_month,closed) values(p_company,p_year,p_month,p_closed)
    on conflict(company_id,fiscal_year,fiscal_month) do update set closed=excluded.closed;
  insert into pras_private.fiscal_closure_events(company_id,fiscal_year,fiscal_month,closed,reason,actor_id)
    values(p_company,p_year,p_month,p_closed,reason_text,auth.uid());
end;
$function$;
commit;