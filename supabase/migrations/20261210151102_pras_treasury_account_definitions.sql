-- Account definitions carry no opening balance. The established Treasury and Finance workflow activates them.
alter table pras_private.treasury_accounts
  alter column evidence_reference drop not null,
  add column definition_submission_id uuid,
  drop constraint treasury_accounts_status_check,
  add constraint treasury_accounts_status_check
    check (status in ('defined','pending_finance','active','returned')),
  add constraint treasury_account_definition_balance_check check (
    (status='defined' and evidence_reference is null and finance_by is null
      and opening_sar=0 and balance_sar=0 and minimum_sar=0 and reserved_sar=0)
    or (status<>'defined' and evidence_reference is not null)
  );

create unique index pras_treasury_definition_submission_idx
  on pras_private.treasury_accounts(definition_submission_id) where definition_submission_id is not null;

create function public.budget_v2_pras_treasury_definitions(p_kind text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  perform pras_private.require_admin();
  if p_kind is null or p_kind not in ('bank','cash') then
    raise exception 'Select bank accounts or cash boxes' using errcode='22023';
  end if;
  return jsonb_build_object(
    'records',(select coalesce(jsonb_agg(jsonb_build_object('id',a.id,'name',a.label,
      'company_id',a.company_id,'company',c.name,'status',a.status) order by c.name,a.label,a.id),'[]'::jsonb)
      from pras_private.treasury_accounts a join pras_private.companies c on c.id=a.company_id where a.account_type=p_kind),
    'companies',(select coalesce(jsonb_agg(jsonb_build_object('id',id,'name',name) order by name,id),'[]'::jsonb)
      from pras_private.companies));
end;
$$;

create function public.budget_v2_pras_save_treasury_definition(
  p_kind text,p_id uuid,p_company uuid,p_name text,p_expected_name text
) returns void language plpgsql security definer set search_path='' as $$
declare entry_name text:=btrim(coalesce(p_name,''));
begin
  perform pras_private.require_admin();
  if p_kind is null or p_kind not in ('bank','cash') or length(entry_name) not between 1 and 120
    or entry_name ~ '[[:cntrl:]]' then
    raise exception 'Enter a valid name and account type' using errcode='22023';
  end if;
  perform 1 from pras_private.companies where id=p_company for update;
  if not found then raise exception 'Select an available company' using errcode='22023'; end if;
  if p_id is null then
    insert into pras_private.treasury_accounts(id,company_id,account_type,label,opening_sar,balance_sar,minimum_sar,
      evidence_reference,status,created_by)
    values(gen_random_uuid(),p_company,p_kind,entry_name,0,0,0,null,'defined',auth.uid());
  else
    update pras_private.treasury_accounts set label=entry_name
    where id=p_id and company_id=p_company and account_type=p_kind and label=p_expected_name;
    if not found then raise exception 'This record changed. Refresh the list and try again.'; end if;
  end if;
exception when unique_violation then
  raise exception 'This account name is already in use for the company' using errcode='23505';
end;
$$;

create function public.budget_v2_pras_delete_treasury_definition(p_kind text,p_id uuid)
returns void language plpgsql security definer set search_path='' as $$
begin
  perform pras_private.require_admin();
  delete from pras_private.treasury_accounts where id=p_id and account_type=p_kind and status='defined';
  if not found then
    raise exception 'Only a definition that has not entered the approval process can be deleted' using errcode='23503';
  end if;
exception when foreign_key_violation then
  raise exception 'This account is linked to other records and cannot be deleted' using errcode='23503';
end;
$$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_treasury_accounts(p_company uuid, p_page integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() or not exists(
    select 1 from pras_private.beneficiary_review_roles where company_id=p_company and user_id=auth.uid()
      and role_code in ('finance','treasury','accounting')
  ) then raise exception 'Treasury, Finance or Accounting access is required for this company' using errcode='42501'; end if;
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.created_at desc,q.id) from (
    select id,account_type,label,opening_sar::text as opening_sar,balance_sar::text as balance_sar,minimum_sar::text as minimum_sar,
      reserved_sar::text as reserved_sar,greatest(balance_sar+pras_private.overdraft_limit(id,(now() at time zone 'Asia/Riyadh')::date)-minimum_sar-reserved_sar,0)::text as available_sar,
      pras_private.overdraft_limit(id,(now() at time zone 'Asia/Riyadh')::date)::text as overdraft_limit_sar,greatest(-balance_sar,0)::text as overdraft_used_sar,
      evidence_reference,status,decision_note,created_at,created_by<>auth.uid() as independent
    from pras_private.treasury_accounts where company_id=p_company and status<>'defined' order by created_at desc,id limit 26 offset p_page*25
  )q),'[]'::jsonb);
end;
$function$
;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_submit_treasury_account(p_id uuid, p_company uuid, p_kind text, p_label text, p_opening numeric, p_minimum numeric, p_evidence text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  account_label text:=btrim(coalesce(p_label,''));
  evidence text:=btrim(coalesce(p_evidence,''));
  account_limit integer;
  existing_definition uuid;
begin
  perform pras_private.treasury_require_role(p_company,'treasury',true);
  if p_id is null or p_kind is null or p_kind not in ('bank','cash') or length(account_label) not between 1 and 120
    or length(evidence) not between 1 and 150 or p_opening is null or not(p_opening>=0 and p_opening<1000000000000)
    or p_opening<>round(p_opening,2) or p_minimum is null or not(p_minimum>=0 and p_minimum<1000000000000)
    or p_minimum<>round(p_minimum,2) then
    raise exception 'Provide a label, type, opening balance, minimum balance and evidence reference' using errcode='22023';
  end if;
  select case when p_kind='bank' then bank_account_limit else cash_box_limit end into account_limit
    from pras_private.companies where id=p_company for update;
  if exists(select 1 from pras_private.treasury_accounts where definition_submission_id=p_id) then
    if exists(select 1 from pras_private.treasury_accounts where definition_submission_id=p_id and company_id=p_company
      and created_by=auth.uid() and (account_type,opening_sar,minimum_sar,evidence_reference)=(p_kind,p_opening,p_minimum,evidence)) then
      return;
    end if;
    raise exception 'This account submission changed. Reopen the account form.' using errcode='P0001';
  end if;
  if exists(select 1 from pras_private.treasury_accounts where id=p_id and company_id=p_company and created_by=auth.uid()
    and(account_type,lower(label),opening_sar,minimum_sar,evidence_reference)=(p_kind,lower(account_label),p_opening,p_minimum,evidence)) then
    return;
  end if;
  if account_limit is not null and (select count(*) from pras_private.treasury_accounts
    where company_id=p_company and account_type=p_kind and status in ('pending_finance','active'))>=account_limit then
    raise exception 'The company has reached its limit for this Treasury account type' using errcode='22023';
  end if;
  update pras_private.treasury_accounts set opening_sar=p_opening,minimum_sar=p_minimum,evidence_reference=evidence,
    created_by=auth.uid(),status='pending_finance',definition_submission_id=p_id
  where company_id=p_company and account_type=p_kind and lower(label)=lower(account_label) and status='defined'
  returning id into existing_definition;
  if found then
    insert into pras_private.treasury_account_events(account_id,event,actor_id) values(existing_definition,'submitted',auth.uid());
    return;
  end if;
  insert into pras_private.treasury_accounts (id,company_id,account_type,label,opening_sar,balance_sar,minimum_sar,evidence_reference,created_by)
  values(p_id,p_company,p_kind,account_label,p_opening,0,p_minimum,evidence,auth.uid())
  on conflict (id) do nothing;
  if found then
    insert into pras_private.treasury_account_events(account_id,event,actor_id) values(p_id,'submitted',auth.uid());
  elsif not exists(select 1 from pras_private.treasury_accounts where (id=p_id or definition_submission_id=p_id) and company_id=p_company and created_by=auth.uid()
    and(account_type,lower(label),opening_sar,minimum_sar,evidence_reference)=(p_kind,lower(account_label),p_opening,p_minimum,evidence)) then
    raise exception 'This account submission changed. Reopen the account form.' using errcode='P0001';
  end if;
exception when unique_violation then
  raise exception 'This account label is already in use for the company' using errcode='23505';
end;
$function$
;

revoke all on function public.budget_v2_pras_treasury_definitions(text),
  public.budget_v2_pras_save_treasury_definition(text,uuid,uuid,text,text),
  public.budget_v2_pras_delete_treasury_definition(text,uuid) from public,anon;
grant execute on function public.budget_v2_pras_treasury_definitions(text),
  public.budget_v2_pras_save_treasury_definition(text,uuid,uuid,text,text),
  public.budget_v2_pras_delete_treasury_definition(text,uuid) to authenticated;

create function public.budget_v2_pras_pending_opening_accounts(p_company uuid)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  perform pras_private.treasury_require_role(p_company,'treasury',false);
  return coalesce((select jsonb_agg(jsonb_build_object('id',id,'label',label,'account_type',account_type)
    order by account_type,label,id) from pras_private.treasury_accounts
    where company_id=p_company and status='defined'),'[]'::jsonb);
end;
$$;

create function public.budget_v2_pras_submit_treasury_opening_balance(
  p_id uuid,p_company uuid,p_opening numeric,p_minimum numeric,p_evidence text
) returns void language plpgsql security definer set search_path='' as $$
declare account pras_private.treasury_accounts%rowtype;
begin
  perform pras_private.treasury_require_role(p_company,'treasury',true);
  perform 1 from pras_private.companies where id=p_company for update;
  select * into account from pras_private.treasury_accounts where id=p_id and company_id=p_company for update;
  if not found or (account.status<>'defined' and (account.definition_submission_id is distinct from p_id or account.created_by<>auth.uid())) then
    raise exception 'Select a defined account that is waiting for its opening balance' using errcode='22023';
  end if;
  perform public.budget_v2_pras_submit_treasury_account(account.id,p_company,account.account_type,account.label,p_opening,p_minimum,p_evidence);
end;
$$;

revoke all on function public.budget_v2_pras_pending_opening_accounts(uuid),
  public.budget_v2_pras_submit_treasury_opening_balance(uuid,uuid,numeric,numeric,text) from public,anon;
grant execute on function public.budget_v2_pras_pending_opening_accounts(uuid),
  public.budget_v2_pras_submit_treasury_opening_balance(uuid,uuid,numeric,numeric,text) to authenticated;
