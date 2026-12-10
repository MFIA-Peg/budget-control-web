-- Run with a privileged test connection after applying the migrations.
begin;
do $qa$
declare
  actor uuid:=gen_random_uuid(); out_of_scope uuid:=gen_random_uuid(); failure jsonb; success jsonb; end_at timestamptz; i integer;
begin
  assert not has_function_privilege('authenticated','public.pras_password_verification_attempt(jsonb)','execute');
  assert has_function_privilege('supabase_auth_admin','public.pras_password_verification_attempt(jsonb)','execute');
  assert not has_table_privilege('authenticated','pras_private.password_attempt_locks','select');
  insert into auth.users(id,email) values(actor,actor||'@example.test'),(out_of_scope,out_of_scope||'@example.test');
  insert into budget_v2.members(user_id,display_name,system_admin) values(actor,'QA PRAS Password Lock',true),(out_of_scope,'QA Other Portal',false);
  failure:=jsonb_build_object('user_id',actor,'valid',false);
  success:=jsonb_build_object('user_id',actor,'valid',true);
  for i in 1..4 loop
    assert public.pras_password_verification_attempt(failure)->>'decision'='continue';
  end loop;
  assert public.pras_password_verification_attempt(success)->>'decision'='continue';
  assert (select consecutive_failures=0 from pras_private.password_attempt_locks where user_id=actor);
  for i in 1..5 loop
    assert public.pras_password_verification_attempt(failure)->>'decision'='continue';
  end loop;
  select locked_until into end_at from pras_private.password_attempt_locks where user_id=actor;
  assert end_at between clock_timestamp()+interval '29 minutes 55 seconds' and clock_timestamp()+interval '30 minutes';
  assert public.pras_password_verification_attempt(success) @> '{"decision":"reject","should_logout_user":false}'::jsonb;
  perform public.pras_password_verification_attempt(failure);
  assert (select locked_until=end_at from pras_private.password_attempt_locks where user_id=actor);
  update pras_private.password_attempt_locks set locked_until=clock_timestamp()-interval '1 second' where user_id=actor;
  assert public.pras_password_verification_attempt(success)->>'decision'='continue';
  assert (select consecutive_failures=0 and locked_until is null from pras_private.password_attempt_locks where user_id=actor);
  perform public.pras_password_verification_attempt(jsonb_build_object('user_id',out_of_scope,'valid',false));
  assert not exists(select 1 from pras_private.password_attempt_locks where user_id=out_of_scope);
end;
$qa$;
rollback;
