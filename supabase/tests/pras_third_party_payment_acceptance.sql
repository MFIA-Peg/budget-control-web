-- Run with a privileged test connection after applying the migrations.
begin;
do $qa$
declare
  maker uuid:=gen_random_uuid(); fin uuid:=gen_random_uuid(); tr uuid:=gen_random_uuid(); first_user uuid:=gen_random_uuid(); second_user uuid:=gen_random_uuid();
  acct uuid:=gen_random_uuid(); actor uuid; sid uuid; actors uuid[]:=array[maker,fin,tr,first_user,second_user,acct];
  roles text[]:=array['requester','finance','treasury','executive_first','executive_second','accounting'];
  tokens jsonb:='{}'; co uuid:=gen_random_uuid(); cc uuid:=gen_random_uuid(); fund uuid:=gen_random_uuid(); budget uuid:=gen_random_uuid();
  original uuid:=gen_random_uuid(); recipient uuid:=gen_random_uuid(); draft uuid:=gen_random_uuid(); other_draft uuid:=gen_random_uuid(); auth_doc uuid:=gen_random_uuid();
  bank_fund uuid:=gen_random_uuid(); bank_destination uuid:=gen_random_uuid();
  other_doc uuid:=gen_random_uuid(); dept bigint; i integer; v integer; result jsonb;
  today date:=(now() at time zone 'Asia/Riyadh')::date;
  amr jsonb:=jsonb_build_array(jsonb_build_object('method','totp','timestamp',floor(extract(epoch from now()))));
  evidence text:=encode(convert_to('%PDF-1.4 synthetic acceptance evidence','UTF8'),'base64');
begin
  assert not has_function_privilege('anon','public.budget_v2_pras_submit_third_party_payment(uuid,integer,uuid,uuid,numeric)','execute');
  select id into strict dept from budget_v2.departments order by id limit 1;
  insert into pras_private.companies(id,code,name,executive_approval_enabled)
    values(co,'QA-THIRD-PARTY','QA Third-Party Acceptance Company',false);
  for i in 1..6 loop
    actor:=actors[i]; sid:=gen_random_uuid();
    insert into auth.users(id,email) values(actor,actor||'@example.test');
    insert into budget_v2.members(user_id,display_name,system_admin) values(actor,'QA Third-Party '||roles[i],false);
    insert into budget_v2.pras_portal_access values(actor);
    insert into auth.sessions(id,user_id) values(sid,actor);
    insert into auth.mfa_factors(id,user_id,factor_type,status,created_at,updated_at) values(gen_random_uuid(),actor,'totp','verified',now(),now());
    if i>1 then
      insert into pras_private.beneficiary_review_roles(company_id,user_id,role_code) values(co,actor,roles[i]);
    end if;
    tokens:=tokens||jsonb_build_object(actor::text,jsonb_build_object('sub',actor,'session_id',sid,'aal','aal2','amr',amr));
    perform set_config('request.jwt.claims',(tokens->actor::text)::text,true);
    assert public.budget_v2_pras_touch_session()->>'state'='ready';
  end loop;
  insert into pras_private.requester_departments(user_id,company_id,department_id) values(maker,co,dept);
  insert into pras_private.cost_centers(id,company_id,department_id,department_name,code,name,created_by)
    values(cc,co,dept,'QA','QA-THIRD','QA Center',fin);
  insert into pras_private.treasury_accounts(id,company_id,account_type,label,opening_sar,balance_sar,minimum_sar,evidence_reference,created_by,status,finance_by)
    values(fund,co,'cash','QA Funding',500,500,20,'QA evidence',tr,'active',fin);
  insert into pras_private.treasury_accounts(id,company_id,account_type,label,opening_sar,balance_sar,minimum_sar,evidence_reference,created_by,status,finance_by)
    values(bank_fund,co,'bank','QA Bank Funding',500,500,20,'QA evidence',tr,'active',fin);
  insert into pras_private.beneficiaries(id,beneficiary_no,company_id,name,beneficiary_type,created_by,status,document_expiry,submitted_at)
    overriding system value values
    (original,-999993761,co,'QA Original Beneficiary','company',maker,'approved',today+30,now()),
    (recipient,-999993762,co,'QA Actual Recipient','company',maker,'approved',today+30,now());
  insert into pras_private.beneficiary_bank_accounts(id,beneficiary_id,bank_name,holder_name,country,currency,account_kind,last_four,secret_id,status,created_by)
    values(bank_destination,recipient,'QA Destination','QA Holder','SA','SAR','account','0123',gen_random_uuid(),'approved',maker);
  insert into pras_private.payment_monthly_limits(id,cost_center_id,period,limit_sar,source_reference)
    values(budget,cc,date_trunc('month',today::timestamp)::date,600,'QA budget');
  perform set_config('request.jwt.claims',(tokens->maker::text)::text,true);
  assert jsonb_array_length(public.budget_v2_pras_third_party_originals(co,'Original'))=1;
  begin
    perform public.budget_v2_pras_save_payment_with_third_party(draft,null,cc,'QA same entity','SAR',120,today,recipient,'cash',null,null,recipient,'QA Authorization');
    raise exception 'Identical original payee and recipient accepted';
  exception when invalid_parameter_value then null;
  end;
  assert public.budget_v2_pras_save_payment_with_third_party(draft,null,cc,'QA third-party payment','SAR',120,today,recipient,'cash',null,null,original,'QA Authorization')=1;
  assert public.budget_v2_pras_save_project_payment_draft(other_draft,null,cc,'QA direct payment','SAR',15,today,recipient,'bank_transfer',bank_destination,null)=1;
  perform public.budget_v2_pras_add_payment_document(other_draft,other_doc,'unrelated.pdf','application/pdf',evidence);
  begin
    perform public.budget_v2_pras_submit_third_party_payment(draft,1,other_doc,null,null);
    raise exception 'Authorization from another draft was accepted';
  exception when invalid_parameter_value then null;
  end;
  begin
    perform public.budget_v2_pras_submit_payment(draft,1);
    raise exception 'An ordinary submission bypassed third-party authorization';
  exception when invalid_parameter_value then null;
  end;
  perform public.budget_v2_pras_add_payment_document(draft,auth_doc,'authorized-payment.pdf','application/pdf',evidence);
  perform public.budget_v2_pras_submit_third_party_payment(draft,1,auth_doc,null,null);
  assert (select reserved_sar=120 from pras_private.payment_monthly_limits where id=budget);
  perform set_config('request.jwt.claims',(tokens->fin::text)::text,true);
  result:=public.budget_v2_pras_payment_finance_queue(co,0)->0;
  assert result->>'third_party_original'='QA Original Beneficiary' and result->>'third_party_authorization'='authorized-payment.pdf'
    and result->>'executive_approval_required'='true';
  assert public.budget_v2_pras_read_payment_document(draft,auth_doc)->>'name'='authorized-payment.pdf';
  perform public.budget_v2_pras_schedule_funded_payment(draft,2,fund,'QA Finance',today);
  perform set_config('request.jwt.claims',(tokens->tr::text)::text,true);
  assert public.budget_v2_pras_read_payment_document(draft,auth_doc)->>'name'='authorized-payment.pdf';
  perform public.budget_v2_pras_allocate_payment(co,draft,3,'cash');
  assert (select status='pending_executive' and executive_approval_required from pras_private.payment_request_submissions where draft_id=draft);
  begin
    perform public.budget_v2_pras_record_executed_payment(co,draft,4,today,'QA EARLY','qa.pdf','application/pdf',evidence);
    raise exception 'Treasury settled before executive approvals';
  exception when raise_exception then
    if sqlerrm not like 'This request is no longer awaiting execution%' then raise; end if;
  end;
  perform set_config('request.jwt.claims',(tokens->second_user::text)::text,true);
  begin
    perform public.budget_v2_pras_decide_payment_executive(co,draft,4,'approve','QA early');
    raise exception 'Executive 2 could act before Executive 1';
  exception when raise_exception then
    if sqlerrm not like 'This payment request changed%' then raise; end if;
  end;
  perform set_config('request.jwt.claims',(tokens->first_user::text)::text,true);
  assert public.budget_v2_pras_read_payment_document(draft,auth_doc)->>'name'='authorized-payment.pdf';
  perform public.budget_v2_pras_decide_payment_executive(co,draft,4,'approve','QA executive 1');
  perform set_config('request.jwt.claims',(tokens->second_user::text)::text,true);
  perform public.budget_v2_pras_decide_payment_executive(co,draft,5,'approve','QA executive 2');
  perform set_config('request.jwt.claims',(tokens->tr::text)::text,true);
  select version into v from pras_private.payment_drafts where id=draft;
  begin
    perform public.budget_v2_pras_record_executed_payment(co,draft,v,today,'QA NO HANDOFF','qa.pdf','application/pdf',evidence);
    raise exception 'Cash payment bypassed the Treasury handoff';
  exception when invalid_parameter_value then
    if sqlerrm not like 'Complete Treasury handoff%' then raise; end if;
  end;
  perform public.budget_v2_pras_confirm_payment_handoff(co,draft,v,'treasury','QA CASH RECEIPT');
  v:=v+1;
  perform set_config('request.jwt.claims',(tokens->acct::text)::text,true);
  begin
    perform public.budget_v2_pras_payment_documents(draft);
    raise exception 'Accounting could read a request that has not been paid';
  exception when insufficient_privilege then null;
  end;
  perform set_config('request.jwt.claims',(tokens->fin::text)::text,true);
  perform public.budget_v2_pras_set_beneficiary_hold(co,original,1,true,'QA hold original');
  perform set_config('request.jwt.claims',(tokens->tr::text)::text,true);
  begin
    perform public.budget_v2_pras_record_executed_payment(co,draft,v,today,'QA ON HOLD','qa.pdf','application/pdf',evidence);
    raise exception 'Payment settled while original beneficiary was on hold';
  exception when invalid_parameter_value then null;
  end;
  perform set_config('request.jwt.claims',(tokens->fin::text)::text,true);
  perform public.budget_v2_pras_set_beneficiary_hold(co,original,2,false,'QA release original');
  perform set_config('request.jwt.claims',(tokens->tr::text)::text,true);
  perform public.budget_v2_pras_record_executed_payment(co,draft,v,today,'QA THIRD RECEIPT','qa.pdf','application/pdf',evidence);
  perform public.budget_v2_pras_record_executed_payment(co,draft,v,today,'QA THIRD RECEIPT','qa.pdf','application/pdf',evidence);
  result:=public.budget_v2_pras_treasury_statement(co,fund,null,null,0);
  assert (result->>'closing_sar')::numeric=380 and (result->>'payments_sar')::numeric=120;
  assert (select spent_sar=120 and reserved_sar=0 from pras_private.payment_monthly_limits where id=budget);
  assert (select count(*)=1 from pras_private.payment_executions where draft_id=draft);
  assert jsonb_array_length(public.budget_v2_pras_payment_report_by(co,'paid',today,today,0,'department','QA'))=1;
  assert jsonb_array_length(public.budget_v2_pras_payment_report_by(co,'paid',today,today,0,'account','qa funding'))=1;
  assert jsonb_array_length(public.budget_v2_pras_payment_report_by(co,'paid',today,today,0,'beneficiary','Actual Recipient'))=1;
  assert jsonb_array_length(public.budget_v2_pras_payment_report_by(co,'paid',today,today,0,'center','missing'))=0;
  perform set_config('request.jwt.claims',(tokens->acct::text)::text,true);
  assert public.budget_v2_pras_payment_proof(draft)->>'name'='qa.pdf';
  assert public.budget_v2_pras_read_payment_document(draft,auth_doc)->>'name'='authorized-payment.pdf';
  assert jsonb_array_length(public.budget_v2_pras_payment_report_by(co,'paid',today,today,0,'center','QA-THIRD'))=1;
  result:=public.budget_v2_pras_payment_notifications(null,false);
  assert (result->>'unread')::integer=1 and result->'items'->0->>'title'='Payment recorded. Proof is available';
  perform public.budget_v2_pras_read_payment_notification((result->'items'->0->>'id')::bigint);
  assert (public.budget_v2_pras_payment_notifications(null,true)->>'unread')::integer=0;
  assert (public.budget_v2_pras_treasury_statement(co,fund,null,null,0)->>'closing_sar')::numeric=380;
  begin
    perform public.budget_v2_pras_bank_authorization_queue(co,0);
    raise exception 'Accounting was given Finance bank authorization access';
  exception when insufficient_privilege then null;
  end;
  assert exists(select 1 from pras_private.payment_request_events where draft_id=draft and event='submitted' and note like '%authorized-payment.pdf%');
  perform set_config('request.jwt.claims',(tokens->maker::text)::text,true);
  assert public.budget_v2_pras_payment_proof(draft)->>'name'='qa.pdf';
  assert (public.budget_v2_pras_payment_notifications(null,false)->'items'->0->>'title')='Payment recorded. Proof is available';
  perform public.budget_v2_pras_submit_payment(other_draft,1);
  perform set_config('request.jwt.claims',(tokens->fin::text)::text,true);
  perform public.budget_v2_pras_schedule_funded_payment(other_draft,2,bank_fund,null,today);
  perform set_config('request.jwt.claims',(tokens->tr::text)::text,true);
  perform public.budget_v2_pras_allocate_payment(co,other_draft,3,'local');
  assert (select status='approved' and not executive_approval_required from pras_private.payment_request_submissions where draft_id=other_draft);
  assert (public.budget_v2_pras_payment_execution_stage_queue(co,0,'treasury')->0->>'id')::uuid=other_draft;
  begin
    perform public.budget_v2_pras_confirm_payment_handoff(co,other_draft,4,'bank',null);
    raise exception 'Treasury could authorize its own bank submission';
  exception when insufficient_privilege then null;
  end;
  perform public.budget_v2_pras_confirm_payment_handoff(co,other_draft,4,'treasury','QA BANK UPLOAD');
  begin
    perform public.budget_v2_pras_record_executed_payment(co,other_draft,5,today,'QA EARLY BANK','qa.pdf','application/pdf',evidence);
    raise exception 'Bank transfer bypassed Finance authorization';
  exception when invalid_parameter_value then
    if sqlerrm not like 'Complete Treasury handoff%' then raise; end if;
  end;
  perform set_config('request.jwt.claims',(tokens->fin::text)::text,true);
  begin
    perform public.budget_v2_pras_payment_proof(other_draft);
    raise exception 'Proof was available before payment';
  exception when insufficient_privilege then null;
  end;
  assert (public.budget_v2_pras_bank_authorization_queue(co,0)->0->>'id')::uuid=other_draft;
  assert public.budget_v2_pras_read_payment_document(other_draft,other_doc)->>'name'='unrelated.pdf';
  perform public.budget_v2_pras_confirm_payment_handoff(co,other_draft,5,'bank',null);
  assert public.budget_v2_pras_bank_authorization_queue(co,0)='[]'::jsonb;
  perform set_config('request.jwt.claims',(tokens->tr::text)::text,true);
  assert public.budget_v2_pras_read_payment_document(other_draft,other_doc)->>'name'='unrelated.pdf';
  perform public.budget_v2_pras_record_executed_payment(co,other_draft,6,today,'QA BANK PAID','qa.pdf','application/pdf',evidence);
  result:=public.budget_v2_pras_treasury_statement(co,bank_fund,null,null,0);
  assert (result->>'closing_sar')::numeric=485 and (result->>'payments_sar')::numeric=15;
end;
$qa$;
rollback;
