create or replace function public.budget_v2_pras_beneficiary_role_settings(p_company_id uuid)
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
begin
  perform pras_private.require_admin();
  return jsonb_build_object(
    'roles',coalesce((select jsonb_agg(jsonb_build_object(
      'name',m.display_name,'role',r.role_code,'active',m.active and m.removed_at is null and (
        m.system_admin or exists(select 1 from budget_v2.pras_portal_access p where p.user_id=r.user_id)
      )
    ) order by m.display_name) from pras_private.beneficiary_review_roles r
      join budget_v2.members m on m.user_id=r.user_id where r.company_id=p_company_id),'[]'::jsonb),
    'requests','[]'::jsonb
  );
end;
$$;

create function public.budget_v2_pras_set_beneficiary_role(p_company_id uuid,p_email text,p_role text)
returns boolean
language plpgsql security definer
set search_path = ''
as $$
declare
  actor uuid:=auth.uid();
  actor_name text;
  target uuid;
  target_name text;
  existing_role text;
  desired_role text;
  decision_time timestamptz:=clock_timestamp();
begin
  perform pras_private.require_admin();
  if not pras_private.recent_review_totp() then
    raise exception 'Verify your authenticator before changing a review role' using errcode='42501';
  end if;
  if p_role is null or p_role not in ('treasury','finance','executive','remove') then
    raise exception 'Select a valid role' using errcode='22023';
  end if;
  if not exists(select 1 from pras_private.companies where id=p_company_id) then
    raise exception 'Select an available company' using errcode='22023';
  end if;

  select m.user_id,m.display_name into target,target_name
  from budget_v2.members m join auth.users u on u.id=m.user_id
  where lower(u.email)=lower(btrim(p_email)) and m.removed_at is null
    and (p_role='remove' or (m.active and (m.system_admin or exists(
      select 1 from budget_v2.pras_portal_access p where p.user_id=m.user_id
    ))))
  for no key update of m;
  if target is null then
    raise exception 'Use the email of an eligible PRAS account' using errcode='22023';
  end if;

  select role_code into existing_role from pras_private.beneficiary_review_roles
    where company_id=p_company_id and user_id=target;
  desired_role:=nullif(p_role,'remove');

  update pras_private.beneficiary_role_requests
  set outcome='declined',decided_by=actor,decided_at=decision_time
  where company_id=p_company_id and target_id=target and outcome='pending';

  if existing_role is not distinct from desired_role then return false; end if;

  if desired_role is null then
    delete from pras_private.beneficiary_review_roles where company_id=p_company_id and user_id=target;
  else
    insert into pras_private.beneficiary_review_roles(company_id,user_id,role_code)
    values(p_company_id,target,desired_role)
    on conflict(company_id,user_id) do update set role_code=excluded.role_code;
  end if;

  select display_name into actor_name from budget_v2.members where user_id=actor;
  insert into pras_private.beneficiary_role_requests
    (company_id,target_id,target_name,requested_role,requested_by,requested_by_name,requested_at,outcome,decided_by,decided_at)
  values(p_company_id,target,target_name,p_role,actor,actor_name,decision_time,'approved',actor,decision_time);
  return true;
end;
$$;

revoke all on function public.budget_v2_pras_set_beneficiary_role(uuid,text,text) from public, anon;
grant execute on function public.budget_v2_pras_set_beneficiary_role(uuid,text,text) to authenticated;

revoke execute on function public.budget_v2_pras_request_beneficiary_role(uuid,text,text),
  public.budget_v2_pras_decide_beneficiary_role(uuid,boolean) from public, anon, authenticated;
