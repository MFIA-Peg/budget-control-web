alter table pras_private.beneficiaries
  drop constraint beneficiaries_status_check,
  add constraint beneficiaries_status_check check (status in ('draft','pending_treasury','pending_finance','returned','approved')),
  add column treasury_verified_by uuid,
  add column review_note text;
create index pras_beneficiary_queue_idx on pras_private.beneficiaries (company_id, status, beneficiary_no);

create table pras_private.beneficiary_review_events (
  id bigint generated always as identity primary key,
  beneficiary_id uuid not null references pras_private.beneficiaries(id),
  from_status text not null,
  to_status text not null,
  actor_id uuid not null,
  actor_name text not null,
  note text not null,
  decided_at timestamptz not null default clock_timestamp()
);
create index pras_review_events_beneficiary_idx on pras_private.beneficiary_review_events (beneficiary_id, id desc);

create table pras_private.beneficiary_review_roles (
  company_id uuid not null references pras_private.companies(id),
  user_id uuid not null references budget_v2.members(user_id) on delete cascade,
  role_code text not null check (role_code in ('treasury','finance')),
  primary key (company_id,user_id)
);
create index pras_beneficiary_roles_user_idx on pras_private.beneficiary_review_roles (user_id);

create table pras_private.beneficiary_role_requests (
  id uuid primary key default gen_random_uuid(),
  company_id uuid not null references pras_private.companies(id),
  target_id uuid not null,
  target_name text not null,
  requested_role text not null check (requested_role in ('treasury','finance','remove')),
  requested_by uuid not null,
  requested_by_name text not null,
  requested_at timestamptz not null default clock_timestamp(),
  outcome text not null default 'pending' check (outcome in ('pending','approved','declined')),
  decided_by uuid,
  decided_at timestamptz
);
create unique index pras_pending_role_request_idx
on pras_private.beneficiary_role_requests (company_id, target_id) where outcome = 'pending';

alter table pras_private.beneficiary_review_events enable row level security;
alter table pras_private.beneficiary_review_roles enable row level security;
alter table pras_private.beneficiary_role_requests enable row level security;
revoke all on table pras_private.beneficiary_review_events, pras_private.beneficiary_review_roles, pras_private.beneficiary_role_requests from public, anon, authenticated;

create function pras_private.review_mfa_ok()
returns boolean
language sql stable
set search_path = ''
as $$
  select coalesce(auth.jwt()->>'aal' = 'aal2', false)
    and exists (
      select 1 from auth.sessions s
      where s.id = nullif(auth.jwt()->>'session_id','')::uuid and s.user_id = auth.uid()
        and (s.not_after is null or s.not_after > now())
    )
    and exists (select 1 from auth.mfa_factors f where f.user_id = auth.uid() and f.status = 'verified');
$$;

create function pras_private.recent_review_totp()
returns boolean
language sql stable
set search_path = ''
as $$
  select exists (
    select 1 from jsonb_array_elements(coalesce(auth.jwt()->'amr','[]'::jsonb)) method
    where method->>'method' in ('totp','mfa/totp')
      and (method->>'timestamp')::numeric between extract(epoch from now() - interval '5 minutes') and extract(epoch from now() + interval '5 seconds')
  );
$$;

revoke all on function pras_private.review_mfa_ok(), pras_private.recent_review_totp() from public, anon, authenticated;

create or replace function pras_private.admin_state()
returns text
language sql stable
set search_path = ''
as $$
  select case
    when not public.budget_v2_pras_access() then 'denied'
    when not exists (
      select 1 from budget_v2.members
      where user_id = auth.uid() and active and system_admin and removed_at is null
    ) then 'landing'
    when pras_private.review_mfa_ok() then 'ready'
    else 'mfa_required'
  end;
$$;
create or replace function pras_private.check_payment_beneficiary()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.beneficiary_id is not null and not exists (
    select 1 from pras_private.beneficiaries b
    join pras_private.cost_centers cc on cc.company_id = b.company_id
    where b.id = new.beneficiary_id and cc.id = new.cost_center_id
      and (b.status in ('pending_treasury', 'pending_finance', 'approved')
        or (b.status = 'returned' and tg_op = 'UPDATE' and old.beneficiary_id = new.beneficiary_id))
      and (b.document_expiry is null or b.document_expiry >= (now() at time zone 'Asia/Riyadh')::date)
  ) then
    raise exception 'Choose a beneficiary from the selected company with current documents and a submitted registration, or leave the draft unlinked' using errcode = '22023';
  end if;
  return new;
end;
$$;
create or replace function public.budget_v2_pras_beneficiaries(p_company_id uuid, p_query text, p_page integer, p_for_draft boolean)
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
declare
  term text := lower(btrim(coalesce(p_query, '')));
begin
  perform pras_private.require_admin();
  if p_page is null or p_page not between 0 and 100000 or length(term) > 150 or p_for_draft is null then
    raise exception 'Invalid registry search' using errcode = '22023';
  end if;

  return coalesce((
    select jsonb_agg(to_jsonb(q) order by q.number desc) from (
      select b.id, b.beneficiary_no as number, 'BEN-' || b.beneficiary_no as reference,
        b.name, b.beneficiary_type, b.status, b.document_expiry, b.version,
        b.created_by = auth.uid() and b.status in ('draft', 'returned') as editable,
        b.review_note,
        b.document_expiry < (now() at time zone 'Asia/Riyadh')::date as expired
      from pras_private.beneficiaries b
      where b.company_id = p_company_id
        and (not p_for_draft or (b.status in ('pending_treasury', 'pending_finance', 'approved')
          and (b.document_expiry is null or b.document_expiry >= (now() at time zone 'Asia/Riyadh')::date)))
        and (term = '' or strpos(lower(b.name), term) > 0 or term in (b.beneficiary_no::text, 'ben-' || b.beneficiary_no))
      order by b.beneficiary_no desc
      limit 26 offset 25 * p_page
    ) q
  ), '[]'::jsonb);
end;
$$;

create or replace function public.budget_v2_pras_save_beneficiary(
  p_id uuid, p_version integer, p_company_id uuid, p_name text, p_type text, p_document_expiry date
)
returns integer
language plpgsql security definer
set search_path = ''
as $$
declare
  result integer;
  actor uuid := auth.uid();
  clean_name text := btrim(p_name);
begin
  perform pras_private.require_admin();

  if p_id is null or p_company_id is null or clean_name is null or length(clean_name) not between 1 and 150
    or p_type is null or p_type not in ('company','individual')
    or (p_document_expiry is not null and not isfinite(p_document_expiry)) then
    raise exception 'Provide a company, beneficiary name, valid type and optional document expiry date' using errcode = '22023';
  end if;

  if p_version is null then
    insert into pras_private.beneficiaries (id, company_id, name, beneficiary_type, document_expiry, created_by)
    values (p_id, p_company_id, clean_name, p_type, p_document_expiry, actor)
    on conflict (id) do nothing returning version into result;
    if result is null then
      select version into result from pras_private.beneficiaries
      where id = p_id and created_by = actor and status = 'draft' and version = 1
        and (company_id, name, beneficiary_type) = (p_company_id, clean_name, p_type)
        and document_expiry is not distinct from p_document_expiry;
    end if;
  else
    update pras_private.beneficiaries set name = clean_name, beneficiary_type = p_type,
      document_expiry = p_document_expiry, updated_at = clock_timestamp(), version = version + 1
    where id = p_id and company_id = p_company_id and created_by = actor and status in ('draft', 'returned') and version = p_version
    returning version into result;
  end if;

  if result is null then
    raise exception 'This registration changed or is unavailable. Refresh the registry.' using errcode = 'P0001';
  end if;
  return result;
exception when foreign_key_violation then
  raise exception 'Choose an available company' using errcode = '22023';
end;
$$;

create or replace function public.budget_v2_pras_queue_beneficiary(p_id uuid, p_version integer)
returns void
language plpgsql security definer
set search_path = ''
as $$
begin
  perform pras_private.require_admin();
  update pras_private.beneficiaries
  set status = 'pending_treasury', submitted_at = clock_timestamp(), treasury_verified_by = null, review_note = null,
    updated_at = clock_timestamp(), version = version + 1
  where id = p_id and created_by = auth.uid() and status in ('draft', 'returned') and version = p_version
    and (document_expiry is null or document_expiry >= (now() at time zone 'Asia/Riyadh')::date);
  if not found and not exists (
    select 1 from pras_private.beneficiaries
    where id = p_id and created_by = auth.uid() and status = 'pending_treasury' and version = p_version + 1
  ) then
    raise exception 'Refresh this registration and check its document expiry date before sending it for Treasury review' using errcode = 'P0001';
  end if;
end;
$$;


create function public.budget_v2_pras_beneficiary_review_access()
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
declare
  access_state text := pras_private.admin_state();
  assignments jsonb;
begin
  if access_state in ('denied','mfa_required') then
    return jsonb_build_object('state', access_state);
  end if;
  if access_state = 'landing' and not exists (
    select 1 from pras_private.beneficiary_review_roles r where r.user_id = auth.uid()
  ) then
    return jsonb_build_object('state', 'landing');
  end if;
  if not pras_private.review_mfa_ok() then
    return jsonb_build_object('state', 'mfa_required');
  end if;
  select coalesce(jsonb_agg(jsonb_build_object('id',c.id,'label',c.code || ' · ' || c.name,'role',r.role_code) order by c.name), '[]'::jsonb)
  into assignments
  from pras_private.companies c
  left join pras_private.beneficiary_review_roles r on r.company_id = c.id and r.user_id = auth.uid()
  where r.role_code is not null or access_state = 'ready';
  return jsonb_build_object('state','ready','admin',access_state = 'ready','companies',assignments);
end;
$$;

create function public.budget_v2_pras_beneficiary_review_queue(p_company_id uuid, p_page integer)
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
declare
  actor_role text;
  queue_status text;
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then
    raise exception 'A verified PRAS session is required' using errcode = '42501';
  end if;
  select role_code into actor_role from pras_private.beneficiary_review_roles where company_id=p_company_id and user_id=auth.uid();
  if actor_role is null then raise exception 'Reviewer access is required for this company' using errcode = '42501'; end if;
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  queue_status := case actor_role when 'treasury' then 'pending_treasury' else 'pending_finance' end;
  return coalesce((
    select jsonb_agg(to_jsonb(q) order by q.submitted_at, q.id) from (
      select b.id, b.version, b.name, b.beneficiary_type, 'BEN-' || b.beneficiary_no as reference, b.document_expiry,
        b.submitted_at, actor_role as role, b.created_by<>auth.uid() and b.treasury_verified_by is distinct from auth.uid() as actionable,
        coalesce(b.document_expiry < (now() at time zone 'Asia/Riyadh')::date, false) as expired,
        b.review_note
      from pras_private.beneficiaries b where b.company_id=p_company_id and b.status=queue_status
      order by b.submitted_at, b.id limit 26 offset 25*p_page
    ) q
  ),'[]'::jsonb);
end;
$$;

create function public.budget_v2_pras_decide_beneficiary(p_id uuid, p_version integer, p_decision text, p_note text)
returns void
language plpgsql security definer
set search_path = ''
as $$
declare
  item pras_private.beneficiaries%rowtype;
  actor uuid := auth.uid();
  actor_label text;
  actor_role text;
  next_status text;
  note text := btrim(coalesce(p_note,''));
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then
    raise exception 'A verified PRAS session is required' using errcode = '42501';
  end if;
  select b.* into item from pras_private.beneficiaries b where b.id = p_id and exists (
    select 1 from pras_private.beneficiary_review_roles r where r.company_id=b.company_id and r.user_id=actor
  ) for update;
  select r.role_code, m.display_name into actor_role, actor_label
  from pras_private.beneficiary_review_roles r join budget_v2.members m on m.user_id = r.user_id
  where r.company_id = item.company_id and r.user_id = actor
  for share of r, m;

  if actor_role is null or item.created_by = actor or item.treasury_verified_by = actor then
    raise exception 'An independent reviewer assigned to this company is required' using errcode='42501';
  end if;
  if p_version is distinct from item.version
    or (actor_role = 'treasury' and item.status <> 'pending_treasury')
    or (actor_role = 'finance' and (item.status <> 'pending_finance' or item.treasury_verified_by is null)) then
    raise exception 'This registration changed. Refresh the queue.' using errcode='P0001';
  end if;
  if p_decision is null or p_decision not in ('advance','return') or length(note) > 1000
    or ((actor_role = 'treasury' or p_decision = 'return') and note = '') then
    raise exception 'Add a verification note or a reason for returning the registration' using errcode='22023';
  end if;
  if p_decision = 'advance' and item.document_expiry < (now() at time zone 'Asia/Riyadh')::date then
    raise exception 'Return the registration to update its expired document' using errcode='22023';
  end if;
  if p_decision = 'advance' and actor_role='finance' and not pras_private.recent_review_totp() then
    raise exception 'Verify your authenticator again before approving' using errcode='42501';
  end if;

  next_status := case when p_decision='return' then 'returned'
    when actor_role='treasury' then 'pending_finance' else 'approved' end;
  update pras_private.beneficiaries
  set status=next_status, review_note=nullif(note,''), updated_at=clock_timestamp(), version=version+1,
    treasury_verified_by=case when next_status='pending_finance' then actor else treasury_verified_by end
  where id=p_id;
  insert into pras_private.beneficiary_review_events (beneficiary_id,from_status,to_status,actor_id,actor_name,note)
  values (p_id,item.status,next_status,actor,actor_label,note);
end;
$$;

create function public.budget_v2_pras_beneficiary_review_history(p_id uuid)
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() or not exists (
    select 1 from pras_private.beneficiaries b
    where b.id=p_id and (pras_private.admin_state()='ready' or (
      b.status<>'draft' and exists (
        select 1 from pras_private.beneficiary_review_roles r where r.company_id=b.company_id and r.user_id=auth.uid()
      )
    ))
  ) then
    raise exception 'Access to this beneficiary is required' using errcode='42501';
  end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.id desc) from (
    select id, from_status, to_status, actor_name, note, decided_at
    from pras_private.beneficiary_review_events where beneficiary_id=p_id order by id desc limit 100
  ) q),'[]'::jsonb);
end;
$$;

create function public.budget_v2_pras_beneficiary_role_settings(p_company_id uuid)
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
    'requests',coalesce((select jsonb_agg(jsonb_build_object(
      'id',q.id,'name',q.target_name,'role',q.requested_role,'requested_by',q.requested_by_name,
      'can_approve',auth.uid() not in (q.requested_by,q.target_id),'can_decline',auth.uid()<>q.target_id
    ) order by q.requested_at) from pras_private.beneficiary_role_requests q
      where q.company_id=p_company_id and q.outcome='pending'),'[]'::jsonb)
  );
end;
$$;

create function public.budget_v2_pras_request_beneficiary_role(p_company_id uuid, p_email text, p_role text)
returns void
language plpgsql security definer
set search_path = ''
as $$
declare
  target uuid;
  target_name text;
  requester text;
begin
  perform pras_private.require_admin();
  if p_role is null or p_role not in ('treasury','finance','remove') then raise exception 'Select a valid role' using errcode='22023'; end if;
  select m.user_id,m.display_name into target,target_name
  from budget_v2.members m join auth.users u on u.id=m.user_id
  where lower(u.email)=lower(btrim(p_email)) and m.removed_at is null
    and (p_role='remove' or (m.active and (m.system_admin or exists(
      select 1 from budget_v2.pras_portal_access p where p.user_id=m.user_id
    ))));
  if target is null then raise exception 'Use the email of an eligible PRAS account' using errcode='22023'; end if;
  if p_role='remove' and not exists (
    select 1 from pras_private.beneficiary_review_roles where user_id=target and company_id=p_company_id
  ) then raise exception 'This user has no review role for the company' using errcode='22023'; end if;
  select display_name into requester from budget_v2.members where user_id=auth.uid();
  insert into pras_private.beneficiary_role_requests (company_id,target_id,target_name,requested_role,requested_by,requested_by_name)
  values (p_company_id,target,target_name,p_role,auth.uid(),requester);
exception when unique_violation then
  raise exception 'There is already a pending role change for this user and company' using errcode='23505';
when foreign_key_violation then
  raise exception 'Choose an available company' using errcode='22023';
end;
$$;

create function public.budget_v2_pras_decide_beneficiary_role(p_id uuid, p_approve boolean)
returns void
language plpgsql security definer
set search_path = ''
as $$
declare
  request pras_private.beneficiary_role_requests%rowtype;
  actor uuid := auth.uid();
begin
  perform pras_private.require_admin();
  select * into request from pras_private.beneficiary_role_requests where id=p_id and outcome='pending' for update;
  if not found or p_approve is null then raise exception 'This role request is unavailable' using errcode='22023'; end if;
  if request.target_id=actor or (p_approve and request.requested_by=actor) then
    raise exception 'A different System Administrator must approve this role change' using errcode='42501';
  end if;
  if p_approve and not pras_private.recent_review_totp() then
    raise exception 'Verify your authenticator again before approving' using errcode='42501';
  end if;
  if p_approve and request.requested_role='remove' then
    delete from pras_private.beneficiary_review_roles where company_id=request.company_id and user_id=request.target_id;
  elsif p_approve then
    perform 1 from budget_v2.members m where m.user_id=request.target_id and m.active and m.removed_at is null
      and (m.system_admin or exists(select 1 from budget_v2.pras_portal_access p where p.user_id=m.user_id)) for share;
    if not found then raise exception 'The user no longer has active PRAS access' using errcode='22023'; end if;
    insert into pras_private.beneficiary_review_roles (company_id,user_id,role_code)
    values (request.company_id,request.target_id,request.requested_role)
    on conflict (company_id,user_id) do update set role_code=excluded.role_code;
  end if;
  update pras_private.beneficiary_role_requests set outcome=case when p_approve then 'approved' else 'declined' end,
    decided_by=actor,decided_at=clock_timestamp() where id=p_id;
end;
$$;

revoke all on function public.budget_v2_pras_beneficiary_review_access() from public, anon;
grant execute on function public.budget_v2_pras_beneficiary_review_access() to authenticated;
revoke all on function public.budget_v2_pras_beneficiary_review_queue(uuid,integer) from public, anon;
grant execute on function public.budget_v2_pras_beneficiary_review_queue(uuid,integer) to authenticated;
revoke all on function public.budget_v2_pras_decide_beneficiary(uuid,integer,text,text) from public, anon;
grant execute on function public.budget_v2_pras_decide_beneficiary(uuid,integer,text,text) to authenticated;
revoke all on function public.budget_v2_pras_beneficiary_review_history(uuid) from public, anon;
grant execute on function public.budget_v2_pras_beneficiary_review_history(uuid) to authenticated;
revoke all on function public.budget_v2_pras_beneficiary_role_settings(uuid) from public, anon;
grant execute on function public.budget_v2_pras_beneficiary_role_settings(uuid) to authenticated;
revoke all on function public.budget_v2_pras_request_beneficiary_role(uuid,text,text) from public, anon;
grant execute on function public.budget_v2_pras_request_beneficiary_role(uuid,text,text) to authenticated;
revoke all on function public.budget_v2_pras_decide_beneficiary_role(uuid,boolean) from public, anon;
grant execute on function public.budget_v2_pras_decide_beneficiary_role(uuid,boolean) to authenticated;
