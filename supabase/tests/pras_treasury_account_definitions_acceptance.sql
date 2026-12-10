-- Run on a privileged connection after the migration. Fixtures are rolled back.
begin;
do $qa$
declare
  sys uuid:=gen_random_uuid(); treasury uuid:=gen_random_uuid(); finance uuid:=gen_random_uuid();
  actors uuid[]:=array[sys,treasury,finance]; roles text[]:=array['admin','treasury','finance'];
  company uuid:=gen_random_uuid(); claims jsonb:='{}'; actor uuid; session_id uuid;
  suffix text:=upper(left(replace(gen_random_uuid()::text,'-',''),8));
  bank uuid; cash uuid; rows jsonb; i integer;
begin
  assert not has_function_privilege('anon','public.budget_v2_pras_treasury_definitions(text)','execute');
  insert into pras_private.companies(id,code,name,bank_account_limit) values(company,'QA-'||suffix,'QA Treasury Definitions '||suffix,1);
  for i in 1..3 loop
    actor:=actors[i]; session_id:=gen_random_uuid();
    insert into auth.users(id,email) values(actor,actor||'@example.test');
    insert into budget_v2.members(user_id,display_name,system_admin) values(actor,'QA Treasury '||roles[i],i=1);
    if i>1 then
      insert into budget_v2.pras_portal_access values(actor);
      insert into pras_private.beneficiary_review_roles(company_id,user_id,role_code) values(company,actor,roles[i]);
    end if;
    insert into auth.sessions(id,user_id) values(session_id,actor);
    insert into auth.mfa_factors(id,user_id,factor_type,status,created_at,updated_at)
      values(gen_random_uuid(),actor,'totp','verified',now(),now());
    claims:=claims||jsonb_build_object(actor::text,jsonb_build_object('sub',actor,'session_id',session_id,'aal','aal2','amr',
      jsonb_build_array(jsonb_build_object('method','totp','timestamp',floor(extract(epoch from now()))))));
    perform set_config('request.jwt.claims',(claims->actor::text)::text,true);
    assert public.budget_v2_pras_touch_session()->>'state'='ready';
  end loop;

  perform set_config('request.jwt.claims',(claims->sys::text)::text,true);
  perform public.budget_v2_pras_save_treasury_definition('bank',null,company,'QA bank',null);
  perform public.budget_v2_pras_save_treasury_definition('cash',null,company,'QA cash',null);
  select id into strict bank from pras_private.treasury_accounts where company_id=company and label='QA bank';
  select id into strict cash from pras_private.treasury_accounts where company_id=company and label='QA cash';
  assert (select status='defined' and balance_sar=0 and evidence_reference is null from pras_private.treasury_accounts where id=bank);
  rows:=public.budget_v2_pras_treasury_definitions('bank')->'records';
  assert exists(select 1 from jsonb_array_elements(rows) a where a->>'id'=bank::text);
  assert not exists(select 1 from jsonb_array_elements(rows) a where a->>'id'=cash::text);
  perform public.budget_v2_pras_save_treasury_definition('bank',bank,company,'QA renamed bank','QA bank');
  perform public.budget_v2_pras_delete_treasury_definition('cash',cash);
  assert not exists(select 1 from pras_private.treasury_accounts where id=cash);
  begin
    perform public.budget_v2_pras_save_treasury_definition('bank',bank,company,'QA stale bank','QA bank');
    raise exception 'Stale bank edit accepted';
  exception when raise_exception then
    if sqlerrm not like 'This record changed%' then raise; end if;
  end;

  perform set_config('request.jwt.claims',(claims->finance::text)::text,true);
  begin
    perform public.budget_v2_pras_decide_treasury_account(company,bank,true,null);
    raise exception 'Finance approved an unsubmitted definition';
  exception when insufficient_privilege then null;
  end;

  perform set_config('request.jwt.claims',(claims->treasury::text)::text,true);
  assert public.budget_v2_pras_treasury_accounts(company,0)='[]'::jsonb;
  assert public.budget_v2_pras_pending_opening_accounts(company)->0->>'id'=bank::text;
  begin
    perform public.budget_v2_pras_treasury_definitions('bank');
    raise exception 'Treasury could access System Administration';
  exception when insufficient_privilege then null;
  end;
  perform public.budget_v2_pras_submit_treasury_opening_balance(bank,company,120,10,'QA opening evidence');
  assert (select id=bank and status='pending_finance' and opening_sar=120 and balance_sar=0 and created_by=treasury
    from pras_private.treasury_accounts where company_id=company);
  assert public.budget_v2_pras_treasury_accounts(company,0)->0->>'id'=bank::text;
  assert public.budget_v2_pras_pending_opening_accounts(company)='[]'::jsonb;

  perform set_config('request.jwt.claims',(claims->sys::text)::text,true);
  begin
    perform public.budget_v2_pras_delete_treasury_definition('bank',bank);
    raise exception 'An account pending approval could be deleted';
  exception when foreign_key_violation then null;
  end;
  perform public.budget_v2_pras_save_treasury_definition('bank',bank,company,'QA final label','QA renamed bank');
  perform set_config('request.jwt.claims',(claims->treasury::text)::text,true);
  perform public.budget_v2_pras_submit_treasury_opening_balance(bank,company,120,10,'QA opening evidence');
  assert (select count(*)=1 from pras_private.treasury_accounts where company_id=company);
  assert (select count(*)=1 from pras_private.treasury_account_events where account_id=bank and event='submitted');
  perform set_config('request.jwt.claims',(claims->finance::text)::text,true);
  perform public.budget_v2_pras_decide_treasury_account(company,bank,true,null);
  assert (select status='active' and balance_sar=120 from pras_private.treasury_accounts where id=bank);
end;
$qa$;
rollback;
