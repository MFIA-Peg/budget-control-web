-- Run in a transaction on a privileged connection. All fixtures are rolled back.
begin;
do $qa$
declare
  administrator uuid:=gen_random_uuid(); requester uuid:=gen_random_uuid(); session_id uuid:=gen_random_uuid();
  ctl_session uuid:=gen_random_uuid(); tag text:=left(replace(gen_random_uuid()::text,'-',''),8);
  company uuid; other_company uuid; center uuid; department bigint; customer bigint; project bigint;
  company_code text:='QA-'||upper(tag); directory jsonb; snapshot jsonb;
  claims jsonb; requester_claims jsonb;
begin
  assert not has_function_privilege('anon','public.budget_v2_pras_admin_records(text)','execute');
  assert not has_function_privilege('anon','public.budget_v2_pras_save_admin_record(text,text,jsonb,jsonb)','execute');
  insert into auth.users(id,email) values(administrator,administrator||'@example.test'),(requester,requester||'@example.test');
  insert into budget_v2.members(user_id,display_name,system_admin)
    values(administrator,'QA master admin',true),(requester,'QA scoped requester',false);
  insert into budget_v2.pras_portal_access values(requester);
  insert into auth.sessions(id,user_id) values(session_id,administrator),(ctl_session,requester);
  insert into auth.mfa_factors(id,user_id,factor_type,status,created_at,updated_at)
    values(gen_random_uuid(),administrator,'totp','verified',now(),now()),(gen_random_uuid(),requester,'totp','verified',now(),now());
  claims:=jsonb_build_object('sub',administrator,'session_id',session_id,'aal','aal2','amr',
    jsonb_build_array(jsonb_build_object('method','totp','timestamp',floor(extract(epoch from now())))));
  requester_claims:=claims||jsonb_build_object('sub',requester,'session_id',ctl_session);

  perform set_config('request.jwt.claims',requester_claims::text,true);
  assert public.budget_v2_pras_touch_session()->>'state'='ready';
  begin
    perform public.budget_v2_pras_admin_records('companies');
    raise exception 'Requester could see administration directory';
  exception when insufficient_privilege then null;
  end;
  begin
    perform public.budget_v2_pras_save_admin_record('companies',null,'{}',null);
    raise exception 'Requester could mutate administration records';
  exception when insufficient_privilege then null;
  end;

  perform set_config('request.jwt.claims',claims::text,true);
  assert public.budget_v2_pras_touch_session()->>'state'='ready';
  perform public.budget_v2_pras_save_admin_record('companies',null,jsonb_build_object('name','QA Company '||tag,'code',company_code),null);
  select id into strict company from pras_private.companies where code=company_code;
  perform public.budget_v2_pras_save_admin_record('companies',null,jsonb_build_object('name','QA Extra '||tag,'code',company_code||'-X'),null);
  select id into strict other_company from pras_private.companies where code=company_code||'-X';
  directory:=public.budget_v2_pras_admin_records('companies');
  select item into strict snapshot from jsonb_array_elements(directory->'records') item where item->>'id'=company::text;
  perform public.budget_v2_pras_save_admin_record('companies',company::text,jsonb_build_object('name','QA Updated '||tag,'code',company_code),snapshot);
  assert (select name='QA Updated '||tag from pras_private.companies where id=company);
  begin
    perform public.budget_v2_pras_save_admin_record('companies',company::text,jsonb_build_object('name','QA Stale '||tag,'code',company_code),snapshot);
    raise exception 'A stale company change was accepted';
  exception when raise_exception then
    if sqlerrm not like 'This company changed%' then raise; end if;
  end;

  perform public.budget_v2_pras_save_admin_record('departments',null,jsonb_build_object('name','QA Department '||tag,'code',company_code),null);
  select id into strict department from budget_v2.departments where name='QA Department '||tag;
  perform public.budget_v2_pras_save_admin_record('departments',department::text,jsonb_build_object('name','QA Department Updated '||tag,'code',company_code),null);
  perform public.budget_v2_pras_save_admin_record('centers',null,
    jsonb_build_object('name','QA Cost Center','code','QA-CC','company_id',company,'department_id',department),null);
  select id into strict center from pras_private.cost_centers where company_id=company and code='QA-CC';
  select item into strict snapshot from jsonb_array_elements(public.budget_v2_pras_admin_records('centers')->'records') item where item->>'id'=center::text;
  perform public.budget_v2_pras_save_admin_record('centers',center::text,
    jsonb_build_object('name','QA Cost Center Updated','code','QA-CC','company_id',company,'department_id',department),snapshot);
  assert (select name='QA Cost Center Updated' from pras_private.cost_centers where id=center);
  begin
    perform public.budget_v2_pras_delete_admin_record('companies',company::text);
    raise exception 'A company with a cost center was deleted';
  exception when foreign_key_violation then null;
  end;
  begin
    perform public.budget_v2_pras_delete_admin_record('departments',department::text);
    raise exception 'A department used by PRAS was deleted';
  exception when foreign_key_violation then null;
  end;

  customer:=public.budget_v2_shared_save_record('customers',null,jsonb_build_object('name','QA Customer '||tag));
  perform public.budget_v2_pras_save_admin_record('projects',null,
    jsonb_build_object('name','QA Project '||tag,'customer_id',customer,'department_id',department,'status','planned'),null);
  select id into strict project from budget_v2.projects where name='QA Project '||tag;
  perform public.budget_v2_pras_save_admin_record('projects',project::text,
    jsonb_build_object('name','QA Project Updated '||tag,'status','active'),null);
  assert (select name='QA Project Updated '||tag and status='active' from budget_v2.projects where id=project);
  insert into pras_private.project_cost_centers(project_id,cost_center_id,active,changed_by) values(project,center,true,administrator);
  begin
    perform public.budget_v2_pras_delete_admin_record('projects',project::text);
    raise exception 'A project linked to a cost center was deleted';
  exception when foreign_key_violation then null;
  end;
  begin
    perform public.budget_v2_pras_delete_admin_record('centers',center::text);
    raise exception 'A cost center linked to a project was deleted';
  exception when foreign_key_violation then null;
  end;
  delete from pras_private.project_cost_centers where project_id=project and cost_center_id=center;
  perform public.budget_v2_pras_delete_admin_record('projects',project::text);
  perform public.budget_v2_pras_delete_admin_record('centers',center::text);
  perform public.budget_v2_pras_delete_admin_record('departments',department::text);
  perform public.budget_v2_pras_delete_admin_record('companies',company::text);
  perform public.budget_v2_pras_delete_admin_record('companies',other_company::text);
  assert not exists(select 1 from pras_private.companies where id in (company,other_company));
end;
$qa$;
rollback;
