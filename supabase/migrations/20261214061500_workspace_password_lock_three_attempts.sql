-- Requires an active Supabase Password Verification Attempt hook.
create or replace function public.pras_password_verification_attempt(event jsonb)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  actor uuid;
  verified boolean;
  state pras_private.password_attempt_locks;
  moment timestamptz;
  next_count integer;
  continue_flow constant jsonb := '{"decision":"continue"}'::jsonb;
begin
  if jsonb_typeof(event->'valid') is distinct from 'boolean' then return continue_flow; end if;
  begin
    actor:=(event->>'user_id')::uuid;
  exception when invalid_text_representation then
    return continue_flow;
  end;
  if not exists(select 1 from budget_v2.members m where m.user_id=actor and m.active and m.removed_at is null) then
    return continue_flow;
  end if;

  verified:=(event->>'valid')::boolean;
  if not verified then
    insert into pras_private.password_attempt_locks(user_id) values(actor) on conflict do nothing;
  end if;
  select * into state from pras_private.password_attempt_locks where user_id=actor for update;
  if not found then return continue_flow; end if;
  moment:=clock_timestamp();
  if state.locked_until>moment then
    if verified then
      return jsonb_build_object('decision','reject','message','Password sign-in is temporarily locked. Try again later.',
        'should_logout_user',false);
    end if;
    return continue_flow;
  end if;
  if verified then
    if state.consecutive_failures<>0 or state.locked_until is not null then
      update pras_private.password_attempt_locks set consecutive_failures=0,locked_until=null where user_id=actor;
    end if;
  else
    next_count:=case when state.locked_until is not null then 1 else least(state.consecutive_failures+1,3) end;
    update pras_private.password_attempt_locks set consecutive_failures=next_count,
      locked_until=case when next_count=3 then moment+interval '30 minutes' end where user_id=actor;
  end if;
  return continue_flow;
end;
$$;
