do $test$
declare
  sys uuid:=gen_random_uuid(); maker uuid:=gen_random_uuid(); finance uuid:=gen_random_uuid(); legacy uuid:=gen_random_uuid();
  co uuid:=gen_random_uuid(); other uuid:=gen_random_uuid(); a uuid:=gen_random_uuid(); b uuid:=gen_random_uuid();
  r uuid:=gen_random_uuid(); victim uuid:=gen_random_uuid(); deleted uuid:=gen_random_uuid();
  peer uuid:=gen_random_uuid(); other_department uuid:=gen_random_uuid(); other_company uuid:=gen_random_uuid();
  c uuid:=gen_random_uuid(); shared uuid:=gen_random_uuid(); editor uuid:=gen_random_uuid(); edited uuid:=gen_random_uuid();
  role_maker uuid; role_finance uuid; role_full uuid; unit uuid; assignment uuid; result jsonb;
  permission text; action text; draft uuid; allowed boolean; attempt record;
begin
  insert into auth.users values(sys,'sys@test.org'),(maker,'maker@test.org'),(finance,'finance@test.org'),(legacy,'legacy@test.org'),(editor,'editor@test.org');
  insert into budget_v2.members(user_id,display_name,system_admin) values(sys,'System',true),(maker,'Maker',false),(finance,'Finance',false),(legacy,'Legacy',false),(editor,'Editor',false);
  insert into budget_v2.pras_portal_access values(maker),(finance),(legacy),(editor);
  insert into budget_v2.departments values(1,'Department A'),(2,'Department B');
  insert into budget_v2.projects values(10,1,'Project R'),(11,1,'Project S'),(12,2,'Project T');
  insert into pras_private.companies values(co,'QA','First Company'),(other,'QA2','Second Company');
  insert into pras_private.cost_centers values(a,co,1,'Department A','A01','A Center'),(b,other,2,'Department B','B01','B Center'),
    (c,co,2,'Department B','B02','Same company, different department'),(shared,other,1,'Department A','A02','Other company, shared department');
  insert into pras_private.project_cost_centers values(10,a,true),(11,a,true),(12,b,true),(12,c,true),(10,shared,true);
  insert into pras_private.requester_departments values(maker,other,2),(legacy,other,2);

  perform set_config('request.jwt.claim.sub',sys::text,true);
  perform public.budget_v2_pras_save_management_unit(null,co,'Projects Division',array[1]::bigint[]);
  select id into unit from pras_private.management_units where company_id=co;
  perform public.budget_v2_pras_save_functional_role(null,'Test scoped creator','{"create":["new","delete"]}');
  select id into role_maker from pras_private.functional_roles where name='Test scoped creator';
  select id into role_finance from pras_private.functional_roles where name='Finance Manager';
  perform public.budget_v2_pras_save_functional_assignment(null,maker,role_maker,co,unit,1,10);
  perform public.budget_v2_pras_save_functional_assignment(null,finance,role_finance,co,unit,1,10);
  select id into assignment from pras_private.functional_assignments where user_id=maker;
  result:=public.budget_v2_pras_functional_directory();
  assert jsonb_array_length(result->'roles')=9 and (result->'units'->0->'departments'->>0)='1';
  perform public.budget_v2_pras_save_functional_role(null,'Test full scoped role',
    '{"create":["new","edit","delete"],"review":["new","edit"],"initial_approval":["new","edit"],"final_approval":["new","edit"]}');
  select id into role_full from pras_private.functional_roles where name='Test full scoped role';
  perform public.budget_v2_pras_save_functional_assignment(null,editor,role_full,co,unit,1,10);
  begin
    perform public.budget_v2_pras_save_functional_assignment(null,maker,role_maker,co,unit,1,12);
    raise exception 'Accepted a project outside the selected department';
  exception when invalid_parameter_value then null;
  end;
  begin
    perform public.budget_v2_pras_save_functional_role(null,'Bad delete','{"review":["delete"]}');
    raise exception 'Accepted deletion under a workflow decision';
  exception when invalid_parameter_value then null;
  end;

  perform set_config('request.jwt.claim.sub',maker::text,true);
  assert pras_private.requester_scope(co,1) and not pras_private.requester_scope(other,2);
  assert pras_private.functional_center_allowed(a,10,'create','new') and not pras_private.functional_center_allowed(a,11,'create','new');
  begin
    perform public.budget_v2_pras_functional_directory();
    raise exception 'Requester obtained the Functional Roles administration directory';
  exception when insufficient_privilege then null;
  end;
  assert public.budget_v2_pras_save_project_payment_draft(r,null,a,'Authorized draft','SAR',50,current_date,null,null,null,10)=1;
  begin
    perform public.budget_v2_pras_save_project_payment_draft(victim,null,a,'Outside project','SAR',50,current_date,null,null,null,11);
    raise exception 'Requester created an out-of-scope project draft';
  exception when insufficient_privilege then null;
  end;
  begin
    perform public.budget_v2_pras_save_project_payment_draft(victim,null,c,'Outside department','SAR',50,current_date,null,null,null,12);
    raise exception 'Requester created an out-of-scope department draft';
  exception when insufficient_privilege then null;
  end;
  begin
    perform public.budget_v2_pras_save_project_payment_draft(victim,null,shared,'Outside company','SAR',50,current_date,null,null,null,10);
    raise exception 'Requester created a draft in another company for the same department and project';
  exception when insufficient_privilege then null;
  end;
  begin
    perform public.budget_v2_pras_save_draft_payment(victim,null,a,'Missing project','SAR',50,current_date,null,null,null);
    raise exception 'Legacy draft RPC bypassed project scope';
  exception when insufficient_privilege then null;
  end;
  begin
    perform public.budget_v2_pras_save_project_payment_draft(r,1,a,'Edit without permission','SAR',50,current_date,null,null,null,10);
    raise exception 'Edit without action permission';
  exception when insufficient_privilege then null;
  end;
  assert public.budget_v2_pras_save_project_payment_draft(deleted,null,a,'To delete','SAR',50,current_date,null,null,null,10)=1;
  perform public.budget_v2_pras_delete_unused_draft(deleted,1);
  assert not pras_private.functional_draft_allowed(deleted);
  result:=public.budget_v2_pras_draft_workspace(0);
  assert jsonb_array_length(result->'drafts')=1 and jsonb_array_length(result->'project_options')=1;
  insert into pras_private.payment_request_submissions(draft_id,company_id,status) values(r,co,'pending_finance');
  begin
    perform public.budget_v2_pras_delete_unused_draft(r,1);
    raise exception 'Requester deleted a submitted draft';
  exception when insufficient_privilege then null;
  end;
  begin
    update pras_private.payment_request_submissions set status='pending_treasury',funding_selected_by=maker where draft_id=r;
    raise exception 'Requester initial approved a draft';
  exception when insufficient_privilege then null;
  end;

  perform set_config('request.jwt.claim.sub',sys::text,true);
  insert into pras_private.payment_drafts(id,created_by,cost_center_id,project_id) values(victim,legacy,a,11);
  insert into pras_private.payment_request_submissions(draft_id,company_id,status) values(victim,co,'pending_finance');
  perform set_config('request.jwt.claim.sub',finance::text,true);
  begin
    update pras_private.payment_request_submissions set status='pending_treasury',funding_selected_by=finance where draft_id=victim;
    raise exception 'Finance approved a project outside scope';
  exception when insufficient_privilege then null;
  end;
  update pras_private.payment_request_submissions set status='pending_treasury',funding_selected_by=finance where draft_id=r;
  assert (select status='pending_treasury' from pras_private.payment_request_submissions where draft_id=r);

  perform set_config('request.jwt.claim.sub',sys::text,true);
  insert into pras_private.payment_drafts(id,created_by,cost_center_id,project_id) values
    (peer,editor,a,10),(other_department,editor,c,12),(other_company,editor,shared,10);
  insert into pras_private.payment_request_submissions(draft_id,company_id,status) values
    (peer,co,'pending_finance'),(other_department,co,'pending_finance'),(other_company,other,'pending_finance');

  perform set_config('request.jwt.claim.sub',editor::text,true);
  for permission,action in select * from (values ('create','new'),('create','edit'),('create','delete'),
    ('review','new'),('review','edit'),('initial_approval','new'),('initial_approval','edit'),
    ('final_approval','new'),('final_approval','edit')) p(phase,operation)
  loop
    assert pras_private.functional_draft_allowed(peer,permission,action);
    assert not pras_private.functional_draft_allowed(victim,permission,action);
    assert not pras_private.functional_draft_allowed(other_department,permission,action);
    assert not pras_private.functional_draft_allowed(other_company,permission,action);
  end loop;
  assert public.budget_v2_pras_save_project_payment_draft(edited,null,a,'Draft for edit','SAR',50,current_date,null,null,null,10)=1;
  assert public.budget_v2_pras_save_project_payment_draft(edited,1,a,'Edited','SAR',55,current_date,null,null,null,10)=2;
  perform public.budget_v2_pras_delete_unused_draft(edited,2);
  assert not pras_private.functional_draft_allowed(edited);

  -- Use the real row guard with independent fixtures for each workflow transition.
  -- The action RPCs retain their separate role and workflow checks.
  for attempt in select * from (values
    ('pending_finance','pending_treasury'),('pending_finance','returned'),('pending_finance','withdrawn'),('returned','pending_finance'),
    ('pending_treasury','pending_executive'),('pending_treasury','pending_finance'),
    ('pending_executive','pending_executive_second'),('pending_executive_second','approved'),
    ('pending_executive','pending_finance'),('approved','paid'),('approved','pending_finance')
  ) v(prior,next) loop
    foreach draft in array array[peer,victim,other_department,other_company] loop
      perform set_config('request.jwt.claim.sub',sys::text,true);
      update pras_private.payment_request_submissions set status=attempt.prior where draft_id=draft;
      perform set_config('request.jwt.claim.sub',editor::text,true);
      allowed:=false;
      begin
        update pras_private.payment_request_submissions set status=attempt.next where draft_id=draft;
        allowed:=true;
      exception when insufficient_privilege then null;
      end;
      assert allowed=(draft=peer),format('Unexpected scope result for %s to %s',attempt.prior,attempt.next);
    end loop;
  end loop;
  foreach draft in array array[peer,victim,other_department,other_company] loop
    perform set_config('request.jwt.claim.sub',sys::text,true);
    update pras_private.payment_request_submissions set status='pending_treasury' where draft_id=draft;
    perform set_config('request.jwt.claim.sub',editor::text,true);
    allowed:=false;
    begin
      update pras_private.payment_request_submissions set scheduled_payment_on=current_date+1 where draft_id=draft;
      allowed:=true;
    exception when insufficient_privilege then null;
    end;
    assert allowed=(draft=peer),'Unexpected scope result for payment scheduling';
  end loop;
  perform set_config('request.jwt.claim.sub',maker::text,true);
  assert not pras_private.functional_draft_allowed(peer,'review','new');
  assert not pras_private.functional_draft_allowed(peer,'initial_approval','new');
  assert not pras_private.functional_draft_allowed(peer,'final_approval','new');
  begin
    update pras_private.payment_request_submissions set scheduled_payment_on=current_date+2 where draft_id=peer;
    raise exception 'Requester scheduled a payment without initial approval';
  exception when insufficient_privilege then null;
  end;
  perform set_config('request.jwt.claim.sub',sys::text,true);
  update pras_private.payment_request_submissions set status='returned' where draft_id=r;
  perform set_config('request.jwt.claim.sub',maker::text,true);
  begin
    insert into pras_private.payment_request_submissions(draft_id,company_id,status) values(r,co,'pending_finance')
    on conflict(draft_id) do update set status=excluded.status;
    raise exception 'Requester resubmitted an edited payment with only new permission';
  exception when insufficient_privilege then null;
  end;
  perform set_config('request.jwt.claim.sub',sys::text,true);
  perform public.budget_v2_pras_remove_functional_entry('assignment',assignment);
  perform set_config('request.jwt.claim.sub',maker::text,true);
  assert not pras_private.requester_scope(other,2) and not pras_private.requester_scope(co,1);
  perform set_config('request.jwt.claim.sub',legacy::text,true);
  assert pras_private.requester_scope(other,2);
end;
$test$;
