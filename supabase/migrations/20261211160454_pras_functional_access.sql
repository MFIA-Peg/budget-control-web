alter table pras_private.payment_drafts add column deleted_at timestamptz;
create table pras_private.functional_roles (
  id uuid primary key default gen_random_uuid(),
  name text not null check (length(btrim(name)) between 2 and 100),
  permissions jsonb not null default '{}'::jsonb,
  changed_by uuid references budget_v2.members(user_id) on delete set null,
  changed_at timestamptz not null default now()
);
create unique index pras_functional_role_name_idx on pras_private.functional_roles(lower(name));

create table pras_private.management_units (
  id uuid primary key default gen_random_uuid(),
  company_id uuid not null references pras_private.companies(id),
  name text not null check (length(btrim(name)) between 2 and 100),
  unique (company_id,id)
);
create unique index pras_management_unit_name_idx on pras_private.management_units(company_id,lower(name));

create table pras_private.management_unit_departments (
  company_id uuid not null,
  unit_id uuid not null,
  department_id bigint not null references budget_v2.departments(id),
  primary key(company_id,department_id),
  foreign key(company_id,unit_id) references pras_private.management_units(company_id,id) on delete cascade
);
create index pras_management_unit_departments_unit_idx on pras_private.management_unit_departments(unit_id);

create table pras_private.functional_access_users (
  user_id uuid primary key references budget_v2.members(user_id) on delete cascade
);

create table pras_private.functional_assignments (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references pras_private.functional_access_users(user_id) on delete cascade,
  role_id uuid not null references pras_private.functional_roles(id),
  company_id uuid not null references pras_private.companies(id),
  unit_id uuid,
  department_id bigint references budget_v2.departments(id),
  project_id bigint references budget_v2.projects(id),
  changed_by uuid references budget_v2.members(user_id) on delete set null,
  changed_at timestamptz not null default now(),
  foreign key(company_id,unit_id) references pras_private.management_units(company_id,id),
  check(project_id is null or department_id is not null),
  unique nulls not distinct(user_id,role_id,company_id,unit_id,department_id,project_id)
);
create index pras_functional_assignments_company_idx on pras_private.functional_assignments(company_id,user_id);

alter table pras_private.functional_roles enable row level security;
alter table pras_private.management_units enable row level security;
alter table pras_private.management_unit_departments enable row level security;
alter table pras_private.functional_access_users enable row level security;
alter table pras_private.functional_assignments enable row level security;
revoke all on pras_private.functional_roles,pras_private.management_units,pras_private.management_unit_departments,
  pras_private.functional_access_users,pras_private.functional_assignments from public,anon,authenticated;

insert into pras_private.functional_roles(name,permissions) values
  ('Finance Manager','{"review":["new","edit"],"initial_approval":["new","edit"]}'),
  ('Department Manager','{"review":["new","edit"]}'),
  ('Project Manager','{"review":["new","edit"]}'),
  ('Petty Cash Custodian','{"create":["new","edit","delete"]}'),
  ('Treasury Officer','{"review":["new","edit"]}'),
  ('Procurement Manager','{"review":["new","edit"]}'),
  ('Procurement Officer','{"create":["new","edit","delete"]}'),
  ('Final Approver','{"final_approval":["new","edit"]}');

create function pras_private.functional_managed()
returns boolean language sql stable set search_path='' as $$
  select exists(select 1 from pras_private.functional_access_users where user_id=auth.uid())
    and not exists(select 1 from budget_v2.members where user_id=auth.uid()
      and active and system_admin and removed_at is null);
$$;

create function pras_private.project_in_department(p_project bigint,p_department bigint)
returns boolean language sql stable set search_path='' as $$
  select exists(select 1 from budget_v2.projects p where p.id=p_project and
    (p.department_id=p_department or exists(select 1 from budget_v2.project_departments pd
      where pd.project_id=p.id and pd.department_id=p_department)));
$$;

create function pras_private.functional_allowed(
  p_company uuid,p_department bigint,p_project bigint,p_permission text,p_action text DEFAULT NULL,p_partial boolean DEFAULT false
) returns boolean language sql stable set search_path='' as $$
  select not pras_private.functional_managed() or exists (
    select 1 from pras_private.functional_assignments a join pras_private.functional_roles r on r.id=a.role_id
    where a.user_id=auth.uid() and (a.company_id=p_company or (p_partial and p_company is null))
      and r.permissions<>'{}'::jsonb and (p_permission is null or r.permissions ? p_permission)
      and (p_action is null or (r.permissions->p_permission) ? p_action)
      and (
        (p_partial and p_department is null and (a.unit_id is null or exists(
          select 1 from pras_private.management_unit_departments ud where ud.company_id=a.company_id and ud.unit_id=a.unit_id
          and (a.department_id is null or ud.department_id=a.department_id)
        )))
        or (p_department is not null and (a.department_id is null or a.department_id=p_department)
          and (a.unit_id is null or exists(select 1 from pras_private.management_unit_departments ud
            where ud.company_id=a.company_id and ud.unit_id=a.unit_id and ud.department_id=p_department))
          and (a.project_id is null or (pras_private.project_in_department(a.project_id,p_department)
            and (p_partial or a.project_id=p_project))))
      )
  );
$$;

create function pras_private.functional_center_allowed(
  p_center uuid,p_project bigint,p_permission text,p_action text DEFAULT NULL
) returns boolean language sql stable set search_path='' as $$
  select exists(select 1 from pras_private.cost_centers c where c.id=p_center
    and pras_private.functional_allowed(c.company_id,c.department_id,p_project,p_permission,p_action));
$$;

create function pras_private.functional_draft_allowed(p_draft uuid,p_permission text DEFAULT NULL,p_action text DEFAULT NULL)
returns boolean language sql stable set search_path='' as $$
  select exists(select 1 from pras_private.payment_drafts d where d.id=p_draft and d.deleted_at is null
    and pras_private.functional_center_allowed(d.cost_center_id,d.project_id,p_permission,p_action));
$$;

create function pras_private.require_functional_admin()
returns void language plpgsql stable set search_path='' as $$
begin
  perform pras_private.require_admin();
  if not pras_private.recent_review_totp() then
    raise exception 'Verify your authenticator before changing functional access' using errcode='42501';
  end if;
end;
$$;

create function public.budget_v2_pras_functional_directory()
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  perform pras_private.require_admin();
  return jsonb_build_object(
    'roles',coalesce((select jsonb_agg(to_jsonb(r)-'changed_by'-'changed_at' order by name,id) from pras_private.functional_roles r),'[]'::jsonb),
    'companies',coalesce((select jsonb_agg(jsonb_build_object('id',id,'name',name) order by name,id) from pras_private.companies),'[]'::jsonb),
    'users',coalesce((select jsonb_agg(jsonb_build_object('id',m.user_id,'name',m.display_name,'email',u.email) order by m.display_name,m.user_id)
      from budget_v2.members m join budget_v2.pras_portal_access p on p.user_id=m.user_id join auth.users u on u.id=m.user_id
      where m.active and m.removed_at is null and not m.system_admin),'[]'::jsonb),
    'departments',coalesce((select jsonb_agg(jsonb_build_object('id',id::text,'name',name) order by name,id) from budget_v2.departments),'[]'::jsonb),
    'projects',coalesce((select jsonb_agg(jsonb_build_object('id',p.id::text,'name',p.name,'departments',
      (select jsonb_agg(d.department_id::text order by d.department_id) from (
        select p.department_id union select pd.department_id from budget_v2.project_departments pd where pd.project_id=p.id
      ) d where d.department_id is not null)) order by p.name,p.id) from budget_v2.projects p),'[]'::jsonb),
    'units',coalesce((select jsonb_agg(jsonb_build_object('id',u.id,'company_id',u.company_id,'name',u.name,'departments',
      coalesce((select jsonb_agg(ud.department_id::text order by ud.department_id) from pras_private.management_unit_departments ud where ud.unit_id=u.id),'[]'::jsonb))
      order by u.name,u.id) from pras_private.management_units u),'[]'::jsonb),
    'assignments',coalesce((select jsonb_agg(to_jsonb(a)-'changed_by'-'changed_at'
      ||jsonb_build_object('department_id',a.department_id::text,'project_id',a.project_id::text,
        'user_name',m.display_name,'user_email',u.email) order by m.display_name,a.id)
      from pras_private.functional_assignments a join budget_v2.members m on m.user_id=a.user_id
      join auth.users u on u.id=a.user_id),'[]'::jsonb));
end;
$$;

create function public.budget_v2_pras_save_functional_role(p_id uuid,p_name text,p_permissions jsonb)
returns void language plpgsql security definer set search_path='' as $$
declare item record;
begin
  perform pras_private.require_functional_admin();
  if coalesce(length(btrim(p_name)),0) not between 2 and 100 or jsonb_typeof(p_permissions) is distinct from 'object' then
    raise exception 'Enter a role name and valid permissions' using errcode='22023';
  end if;
  for item in select key,value from jsonb_each(p_permissions) loop
    if item.key not in ('create','review','initial_approval','final_approval') or jsonb_typeof(item.value)<>'array' then
      raise exception 'Invalid functional permission' using errcode='22023';
    end if;
    if jsonb_array_length(item.value)=0 or exists(select 1 from jsonb_array_elements_text(item.value) a
      where a is null or a not in ('new','edit','delete') or (a='delete' and item.key<>'create')) then
      raise exception 'Choose actions valid for the permission' using errcode='22023';
    end if;
  end loop;
  if p_id is null then
    insert into pras_private.functional_roles(name,permissions,changed_by) values(btrim(p_name),p_permissions,auth.uid());
  else
    update pras_private.functional_roles set name=btrim(p_name),permissions=p_permissions,changed_by=auth.uid(),changed_at=clock_timestamp() where id=p_id;
    if not found then raise exception 'This role is no longer available'; end if;
  end if;
exception when unique_violation then
  raise exception 'A role with this name already exists' using errcode='23505';
end;
$$;

create function public.budget_v2_pras_save_management_unit(p_id uuid,p_company uuid,p_name text,p_departments bigint[])
returns void language plpgsql security definer set search_path='' as $$
declare unit uuid;
begin
  perform pras_private.require_functional_admin();
  if p_company is null or coalesce(length(btrim(p_name)),0) not between 2 and 100
    or coalesce(cardinality(p_departments),0)=0 or array_position(p_departments,null) is not null then
    raise exception 'Choose a company and at least one department and enter a management unit name' using errcode='22023';
  end if;
  perform 1 from pras_private.companies where id=p_company for update;
  if not found then raise exception 'Select an existing company' using errcode='22023'; end if;
  if p_id is null then
    insert into pras_private.management_units(company_id,name) values(p_company,btrim(p_name)) returning id into unit;
  else
    update pras_private.management_units set name=btrim(p_name) where id=p_id and company_id=p_company returning id into unit;
    if not found then raise exception 'This management unit is unavailable for the company'; end if;
  end if;
  if exists(select 1 from pras_private.functional_assignments a where a.unit_id=unit and a.department_id is not null
    and not a.department_id=any(p_departments)) then
    raise exception 'Remove the affected user assignments before removing departments from this management unit' using errcode='23503';
  end if;
  delete from pras_private.management_unit_departments where unit_id=unit and not department_id=any(p_departments);
  insert into pras_private.management_unit_departments(company_id,unit_id,department_id)
    select distinct p_company,unit,d from unnest(p_departments) d
    on conflict(company_id,department_id) do nothing;
  if exists(select 1 from unnest(p_departments) d where not exists(select 1 from pras_private.management_unit_departments
    where company_id=p_company and unit_id=unit and department_id=d)) then
    raise exception 'A selected department already belongs to another management unit in this company' using errcode='23505';
  end if;
end;
$$;

create function public.budget_v2_pras_save_functional_assignment(
  p_id uuid,p_user uuid,p_role uuid,p_company uuid,p_unit uuid,p_department bigint,p_project bigint
) returns void language plpgsql security definer set search_path='' as $$
begin
  perform pras_private.require_functional_admin();
  if not exists(select 1 from budget_v2.members m join budget_v2.pras_portal_access p on p.user_id=m.user_id
    where m.user_id=p_user and m.active and m.removed_at is null and not m.system_admin) then
    raise exception 'Select an active user with access to PRAS' using errcode='22023';
  end if;
  perform 1 from pras_private.companies where id=p_company for update;
  if not found then raise exception 'Select an available company' using errcode='22023'; end if;
  if p_unit is not null and not exists(select 1 from pras_private.management_units u where u.id=p_unit and u.company_id=p_company)
    or p_unit is not null and p_department is not null and not exists(select 1 from pras_private.management_unit_departments d
       where d.company_id=p_company and d.unit_id=p_unit and d.department_id=p_department) then
    raise exception 'Select a department in the chosen management unit and company' using errcode='22023';
  end if;
  if p_project is not null and (p_department is null or not pras_private.project_in_department(p_project,p_department)) then
    raise exception 'Select a project belonging to the chosen department' using errcode='22023';
  end if;
  insert into pras_private.functional_access_users values(p_user) on conflict do nothing;
  if p_id is null then
    insert into pras_private.functional_assignments(user_id,role_id,company_id,unit_id,department_id,project_id,changed_by)
    values(p_user,p_role,p_company,p_unit,p_department,p_project,auth.uid());
  else
    update pras_private.functional_assignments set role_id=p_role,company_id=p_company,unit_id=p_unit,
      department_id=p_department,project_id=p_project,changed_by=auth.uid(),changed_at=clock_timestamp()
    where id=p_id and user_id=p_user;
    if not found then raise exception 'This assignment is no longer available for the user'; end if;
  end if;
exception when unique_violation then
  raise exception 'This user already has this role and scope' using errcode='23505';
end;
$$;

create function public.budget_v2_pras_remove_functional_entry(p_kind text,p_id uuid)
returns void language plpgsql security definer set search_path='' as $$
begin
  perform pras_private.require_functional_admin();
  case p_kind
    when 'assignment' then delete from pras_private.functional_assignments where id=p_id;
    when 'role' then delete from pras_private.functional_roles where id=p_id;
    when 'unit' then delete from pras_private.management_units where id=p_id;
    else raise exception 'Invalid entry type' using errcode='22023';
  end case;
  if not found then raise exception 'This entry is no longer available'; end if;
exception when foreign_key_violation then
  raise exception 'Remove linked assignments before deleting this entry' using errcode='23503';
end;
$$;

revoke all on function public.budget_v2_pras_functional_directory(),
  public.budget_v2_pras_save_functional_role(uuid,text,jsonb),public.budget_v2_pras_save_management_unit(uuid,uuid,text,bigint[]),
  public.budget_v2_pras_save_functional_assignment(uuid,uuid,uuid,uuid,uuid,bigint,bigint),
  public.budget_v2_pras_remove_functional_entry(text,uuid) from public,anon;
grant execute on function public.budget_v2_pras_functional_directory(),
  public.budget_v2_pras_save_functional_role(uuid,text,jsonb),public.budget_v2_pras_save_management_unit(uuid,uuid,text,bigint[]),
  public.budget_v2_pras_save_functional_assignment(uuid,uuid,uuid,uuid,uuid,bigint,bigint),
  public.budget_v2_pras_remove_functional_entry(text,uuid) to authenticated;

CREATE OR REPLACE FUNCTION pras_private.requester_scope(p_company uuid, p_department bigint)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  select exists (
    select 1 from budget_v2.members m where m.user_id=auth.uid() and m.active and m.removed_at is null
      and (m.system_admin
        or (pras_private.functional_managed() and public.budget_v2_pras_access()
          and pras_private.functional_allowed(p_company,p_department,null,'create',null,true))
        or (not pras_private.functional_managed() and exists (
        select 1 from pras_private.requester_departments r join budget_v2.pras_portal_access p on p.user_id=r.user_id
        where r.user_id=m.user_id and (p_company is null or r.company_id=p_company)
          and (p_department is null or r.department_id=p_department)
      )))
  );
$function$
;
create function pras_private.save_scoped_payment_draft_details(p_id uuid, p_version integer, p_cost_center_id uuid, p_purpose text, p_currency text, p_amount numeric, p_due_date date, p_beneficiary_id uuid, p_set_beneficiary boolean, p_payment_method text, p_bank_account_id uuid, p_set_payment boolean,p_scope_project bigint)
 RETURNS integer
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare
  saved_version integer;
  actor uuid := auth.uid();
  clean_purpose text := btrim(p_purpose);
  clean_currency text := upper(btrim(p_currency));
begin
  perform pras_private.require_requester();
  if not pras_private.requester_center(p_cost_center_id) then raise exception 'Requester access is required for this cost center' using errcode='42501'; end if;

  if not pras_private.functional_center_allowed(p_cost_center_id,p_scope_project,'create',
    case when p_version is null then 'new' else 'edit' end) then
    raise exception 'Your functional role does not allow this action for the selected scope' using errcode='42501';
  end if;

  if p_id is null or p_cost_center_id is null or nullif(clean_purpose, '') is null
    or length(clean_purpose) > 1000 or clean_currency is null or clean_currency !~ '^[A-Z]{3}$'
    or p_amount is null or not (p_amount > 0 and p_amount < 1000000000000)
    or p_amount <> round(p_amount, 2) or p_due_date is null or not isfinite(p_due_date) then
    raise exception 'Provide a cost center, purpose, three-letter currency, positive amount with up to two decimals, and due date' using errcode = '22023';
  end if;

  if pras_private.functional_managed() and p_scope_project is not null then
    perform pras_private.payment_project_name(p_scope_project,p_cost_center_id);
  end if;

  if not exists (
    select 1 from pras_private.cost_centers cc join budget_v2.departments d on d.id = cc.department_id
    where cc.id = p_cost_center_id
  ) then
    raise exception 'Choose a cost center linked to an available department' using errcode = '22023';
  end if;

  if p_version is null then
    insert into pras_private.payment_drafts (id, cost_center_id, created_by, purpose, currency, amount, due_date, beneficiary_id, payment_method, bank_account_id)
    values (p_id, p_cost_center_id, actor, clean_purpose, clean_currency, p_amount, p_due_date, p_beneficiary_id, p_payment_method, p_bank_account_id)
    on conflict (id) do nothing returning version into saved_version;
    if saved_version is null then
      select r.version into saved_version from pras_private.payment_drafts r
      where r.id = p_id and r.created_by = actor and r.version = 1 and r.deleted_at is null
        and (r.cost_center_id, r.purpose, r.currency, r.amount, r.due_date) =
          (p_cost_center_id, clean_purpose, clean_currency, p_amount, p_due_date)
        and (not p_set_beneficiary or r.beneficiary_id is not distinct from p_beneficiary_id)
        and (not p_set_payment or (r.payment_method,r.bank_account_id) is not distinct from (p_payment_method,p_bank_account_id));
    end if;
  else
    update pras_private.payment_drafts
    set cost_center_id = p_cost_center_id, purpose = clean_purpose, currency = clean_currency, amount = p_amount,
      due_date = p_due_date,
      beneficiary_id = case when p_set_beneficiary then p_beneficiary_id else beneficiary_id end,
      payment_method = case when p_set_payment then p_payment_method else payment_method end,
      bank_account_id = case when p_set_payment then p_bank_account_id else bank_account_id end,
      version = version + 1, updated_at = clock_timestamp()
    where id = p_id and created_by = actor and version = p_version and deleted_at is null
      and pras_private.functional_center_allowed(cost_center_id,project_id,'create','edit')
      and (pras_private.admin_state()='ready' or pras_private.requester_center(cost_center_id))
      and not exists(select 1 from pras_private.payment_request_submissions s
        where s.draft_id=p_id and (s.status not in ('withdrawn','returned') or s.company_id<>(select company_id from pras_private.cost_centers where id=p_cost_center_id)))
    returning version into saved_version;
  end if;

  if saved_version is null then
    raise exception 'This draft has changed or is unavailable. Reopen the latest version.' using errcode = 'P0001';
  end if;
  return saved_version;
exception when foreign_key_violation then
  raise exception 'Choose an available cost center' using errcode = '22023';
end;
$function$
;
CREATE OR REPLACE FUNCTION pras_private.save_payment_draft_details(p_id uuid, p_version integer, p_cost_center_id uuid, p_purpose text, p_currency text, p_amount numeric, p_due_date date, p_beneficiary_id uuid, p_set_beneficiary boolean, p_payment_method text, p_bank_account_id uuid, p_set_payment boolean)
returns integer language sql set search_path='' as $$
  select pras_private.save_scoped_payment_draft_details(p_id,p_version,p_cost_center_id,p_purpose,p_currency,p_amount,p_due_date,
    p_beneficiary_id,p_set_beneficiary,p_payment_method,p_bank_account_id,p_set_payment,
    (select project_id from pras_private.payment_drafts where id=p_id and created_by=auth.uid()));
$$;
create function pras_private.save_scoped_draft_payment(p_id uuid, p_version integer, p_cost_center_id uuid, p_purpose text, p_currency text, p_amount numeric, p_due_date date, p_beneficiary_id uuid, p_payment_method text, p_bank_account_id uuid,p_project bigint)
 RETURNS integer
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
begin
  perform pras_private.require_requester();
  if (p_payment_method is null and p_bank_account_id is not null)
    or (p_payment_method is not null and (p_beneficiary_id is null or p_payment_method not in ('cash','bank_transfer')))
    or (p_payment_method='cash' and p_bank_account_id is not null)
    or (p_payment_method='bank_transfer' and p_bank_account_id is null) then
    raise exception 'Select the beneficiary and the details required for this payment method' using errcode='22023';
  end if;
  return pras_private.save_scoped_payment_draft_details(p_id,p_version,p_cost_center_id,p_purpose,p_currency,p_amount,p_due_date,
    p_beneficiary_id,true,p_payment_method,p_bank_account_id,true,p_project);
end;
$function$
;
CREATE OR REPLACE FUNCTION public.budget_v2_pras_save_draft_payment(p_id uuid, p_version integer, p_cost_center_id uuid, p_purpose text, p_currency text, p_amount numeric, p_due_date date, p_beneficiary_id uuid, p_payment_method text, p_bank_account_id uuid)
returns integer language sql security definer set search_path='' as $$
  select pras_private.save_scoped_draft_payment(p_id,p_version,p_cost_center_id,p_purpose,p_currency,p_amount,p_due_date,
    p_beneficiary_id,p_payment_method,p_bank_account_id,
    (select project_id from pras_private.payment_drafts where id=p_id and created_by=auth.uid()));
$$;
CREATE OR REPLACE FUNCTION public.budget_v2_pras_save_project_payment_draft(p_id uuid, p_version integer, p_cost_center_id uuid, p_purpose text, p_currency text, p_amount numeric, p_due_date date, p_beneficiary_id uuid, p_payment_method text, p_bank_account_id uuid, p_project bigint)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare saved integer; label text;
begin
  perform pras_private.require_requester();
  if not pras_private.requester_center(p_cost_center_id) then
    raise exception 'Requester access is required for this cost center' using errcode='42501';
  end if;
  if p_version is null then
    perform pg_advisory_xact_lock(hashtextextended('pras_draft_project:'||p_id::text,0));
    if exists(select 1 from pras_private.payment_drafts where id=p_id and created_by=auth.uid() and project_id is distinct from p_project) then
      raise exception 'The project on this draft changed. Reopen the latest draft' using errcode='22023';
    end if;
  end if;
  saved:=pras_private.save_scoped_draft_payment(p_id,p_version,p_cost_center_id,p_purpose,p_currency,p_amount,p_due_date,
    p_beneficiary_id,p_payment_method,p_bank_account_id,p_project);
  label:=pras_private.payment_project_name(p_project,p_cost_center_id);
  update pras_private.payment_drafts set project_id=p_project,project_name=label
    where id=p_id and created_by=auth.uid() and version=saved;
  return saved;
end;
$function$
;
CREATE OR REPLACE FUNCTION public.budget_v2_pras_draft_workspace(p_page integer DEFAULT 0)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  access_state text := pras_private.admin_state();
  records jsonb;
  administrator boolean := access_state='ready';
begin
  if access_state='landing' and pras_private.requester_scope(null,null) then
    access_state := case when pras_private.review_mfa_ok() then 'ready' else 'mfa_required' end;
  end if;
  if access_state <> 'ready' then
    return jsonb_build_object('state', access_state);
  end if;
  if p_page is null or p_page < 0 or p_page > 100000 then
    raise exception 'Invalid page' using errcode = '22023';
  end if;

  select coalesce(jsonb_agg(to_jsonb(q) order by q.updated_at desc, q.id desc), '[]'::jsonb)
  into records from (
    select r.id, pras_private.payment_document_access(r.id) is not null as can_view_documents,r.cost_center_id,
      case when r.created_by=auth.uid() then r.third_party_original_id end as third_party_original_id,
      case when r.created_by=auth.uid() then r.third_party_reason end as third_party_reason,
      case when r.created_by=auth.uid() then (select name from pras_private.beneficiaries where id=r.third_party_original_id) end as third_party_original_name,
      r.project_id::text,r.project_name,r.purpose, r.amount::text as amount, r.currency, r.due_date,
      r.updated_at, r.version, r.created_by = auth.uid() and pras_private.functional_center_allowed(r.cost_center_id,r.project_id,'create','edit')
        and (s.status is null or s.status in ('withdrawn','returned')) as editable,
      r.created_by=auth.uid() and (s.status is null or s.status in ('withdrawn','returned'))
        and pras_private.functional_center_allowed(r.cost_center_id,r.project_id,'create',
          case when s.draft_id is null then 'new' else 'edit' end) as can_submit,
      r.created_by=auth.uid() and s.draft_id is null and (administrator or pras_private.functional_managed()) and pras_private.functional_center_allowed(r.cost_center_id,r.project_id,'create','delete') as can_delete,
      coalesce(s.status,'draft') as request_status, s.reference as request_reference,
      case when administrator or r.created_by=auth.uid() then s.review_note end as request_note, s.executive_approval_required,s.fx_total_sar::text,
      case when administrator or r.created_by=auth.uid() then e.executed_on end as executed_on,
      case when administrator or r.created_by=auth.uid() then e.payment_reference end as execution_reference,
      case when administrator or r.created_by=auth.uid() then e.amount_sar::text end as paid_sar,
      s.status='paid' and r.created_by=auth.uid() as can_view_proof, s.covered_liquidity_sar::text as covered_liquidity_sar, r.created_by = auth.uid() and s.status='pending_finance' and pras_private.functional_center_allowed(r.cost_center_id,r.project_id,'create','edit') as can_withdraw,
      c.id as company_id, c.code as company_code, cc.code as cost_center_code,
      r.beneficiary_id, b.name as beneficiary_name, b.beneficiary_no::text as beneficiary_no,
      r.payment_method, r.bank_account_id, a.bank_name as payment_bank_name, case when administrator or r.created_by=auth.uid() then a.last_four end as payment_bank_last_four,
      case
        when s.status='paid' or r.payment_method is null then null
        when b.payment_hold then 'This beneficiary is on payment hold.'
        when b.status is distinct from 'approved' or b.document_expiry < (now() at time zone 'Asia/Riyadh')::date
          then 'Beneficiary approval or documents must be renewed.'
        when r.payment_method='bank_transfer' and (a.status is distinct from 'approved' or a.currency is distinct from r.currency)
          then 'Select an approved account for the payment currency.'
      end as payment_warning
    from pras_private.payment_drafts r
    join pras_private.cost_centers cc on cc.id = r.cost_center_id
    join pras_private.companies c on c.id = cc.company_id
    left join pras_private.beneficiaries b on b.id = r.beneficiary_id
    left join pras_private.beneficiary_bank_accounts a on a.id = r.bank_account_id
    left join pras_private.payment_request_submissions s on s.draft_id=r.id
    left join pras_private.payment_executions e on e.draft_id=r.id
    where r.deleted_at is null and (administrator or (pras_private.requester_scope(cc.company_id,cc.department_id)
      and pras_private.functional_allowed(cc.company_id,cc.department_id,r.project_id,'create')
      and (r.created_by=auth.uid() or s.draft_id is not null)))
    order by r.updated_at desc, r.id desc
    limit 26 offset p_page * 25
  ) q;

  return jsonb_build_object(
    'state', access_state,
    'administrator', administrator,
    'scoped_roles', pras_private.functional_managed(),
    'drafts', records,
    'companies', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'code', code, 'name', name, 'executive_approval_enabled', executive_approval_enabled) order by name), '[]'::jsonb) from pras_private.companies where administrator or pras_private.requester_scope(id,null)),
    'departments', (select coalesce(jsonb_agg(jsonb_build_object('id', id::text, 'name', name) order by name), '[]'::jsonb) from budget_v2.departments where administrator),
    'project_options',(select coalesce(jsonb_agg(jsonb_build_object('center',l.cost_center_id,'id',p.id::text,'name',p.name,
        'can_create',pras_private.functional_center_allowed(l.cost_center_id,p.id,'create','new'),
        'can_edit',pras_private.functional_center_allowed(l.cost_center_id,p.id,'create','edit'))
      order by p.name,p.id),'[]'::jsonb) from pras_private.project_cost_centers l join budget_v2.projects p on p.id=l.project_id
      where l.active and pras_private.requester_center(l.cost_center_id)
        and pras_private.functional_center_allowed(l.cost_center_id,p.id,'create')),
    'cost_centers', (select coalesce(jsonb_agg(jsonb_build_object(
      'id', cc.id, 'company_id', cc.company_id, 'code', cc.code, 'name', cc.name, 'department_id', d.id::text, 'department', coalesce(d.name, cc.department_name), 'available', d.id is not null,
      'without_project',pras_private.functional_allowed(cc.company_id,cc.department_id,null,'create'),
      'can_create_without_project',pras_private.functional_allowed(cc.company_id,cc.department_id,null,'create','new'),
      'can_edit_without_project',pras_private.functional_allowed(cc.company_id,cc.department_id,null,'create','edit')
    ) order by cc.code), '[]'::jsonb) from pras_private.cost_centers cc left join budget_v2.departments d on d.id = cc.department_id
      where administrator or (d.id is not null and pras_private.requester_scope(cc.company_id,cc.department_id)))
  );
end;
$function$
;
CREATE OR REPLACE FUNCTION pras_private.payment_document_access(p_draft uuid)
 RETURNS text
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  select case
    when not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then null
    when d.deleted_at is not null or not pras_private.functional_draft_allowed(d.id) then null
    when d.created_by=auth.uid() and (pras_private.admin_state()='ready' or pras_private.requester_center(d.cost_center_id))
      then case when (s.status is null or s.status in ('returned','withdrawn'))
        and (pras_private.functional_draft_allowed(d.id,'create','edit')
          or (d.version=1 and s.draft_id is null and pras_private.functional_draft_allowed(d.id,'create','new'))) then 'edit' else 'view' end
    when s.status is not null and exists (
      select 1 from pras_private.beneficiary_review_roles r where r.company_id=s.company_id and r.user_id=auth.uid() and (
        r.role_code='finance'
        or (r.role_code='accounting' and s.status='paid')
        or (r.role_code='treasury' and s.status in ('pending_treasury','pending_executive','pending_executive_second','approved','paid'))
        or (s.executive_approval_required and r.role_code='executive_first'
          and s.status in ('pending_executive','pending_executive_second','approved','paid'))
        or (s.executive_approval_required and r.role_code='executive_second'
          and s.status in ('pending_executive_second','approved','paid'))
      )
    ) then 'view'
    when d.created_by<>auth.uid() and not pras_private.payment_backup_submitter(d.id)
      and s.company_id=(select cc.company_id from pras_private.cost_centers cc where cc.id=d.cost_center_id)
      and pras_private.payment_backup_company(s.company_id) and case s.status
        when 'pending_finance' then true
        when 'pending_treasury' then s.treasury_account_id is null
          or not coalesce(auth.uid() in (s.finance_by,s.funding_selected_by),false)
        when 'approved' then pras_private.payment_execution_actor(auth.uid(),d.created_by,s)
        when 'pending_executive' then pras_private.payment_executive_independent(auth.uid(),d.created_by,s)
        when 'pending_executive_second' then pras_private.payment_executive_independent(auth.uid(),d.created_by,s)
        else false end then 'view'
  end
  from pras_private.payment_drafts d left join pras_private.payment_request_submissions s on s.draft_id=d.id where d.id=p_draft;
$function$
;

create function public.budget_v2_pras_delete_unused_draft(p_id uuid,p_version integer)
returns void language plpgsql security definer set search_path='' as $$
declare item pras_private.payment_drafts%rowtype;
begin
  perform pras_private.require_requester();
  select * into item from pras_private.payment_drafts where id=p_id and created_by=auth.uid()
    and deleted_at is null and version=p_version for update;
  if not found or not (pras_private.admin_state()='ready' or pras_private.functional_managed())
    or not pras_private.functional_center_allowed(item.cost_center_id,item.project_id,'create','delete')
    or exists(select 1 from pras_private.payment_request_submissions where draft_id=p_id) then
    raise exception 'Only an unsubmitted draft you have permission to delete can be removed' using errcode='42501';
  end if;
  update pras_private.payment_drafts set deleted_at=clock_timestamp(),updated_at=clock_timestamp(),version=version+1 where id=p_id;
end;
$$;
revoke all on function public.budget_v2_pras_delete_unused_draft(uuid,integer) from public,anon;
grant execute on function public.budget_v2_pras_delete_unused_draft(uuid,integer) to authenticated;

create function pras_private.guard_functional_payment_stage()
returns trigger language plpgsql set search_path='' as $$
declare
  phase text;
  action text;
begin
  if exists(select 1 from pras_private.payment_drafts where id=new.draft_id and deleted_at is not null) then
    raise exception 'The draft has been deleted' using errcode='42501';
  end if;
  if not pras_private.functional_managed() then return new; end if;
  if tg_op='INSERT' then
    -- The existing submission RPC uses INSERT ON CONFLICT for resubmission.
    action:=case when exists(select 1 from pras_private.payment_request_submissions where draft_id=new.draft_id)
      then 'edit' else 'new' end;
    if not pras_private.functional_draft_allowed(new.draft_id,'create',action) then
      raise exception 'This request is outside your functional scope' using errcode='42501';
    end if;
    return new;
  end if;

  if new.status is distinct from old.status then
    case
      when old.status in ('returned','withdrawn') and new.status='pending_finance' then
        phase:='create'; action:='edit';
      when new.status='withdrawn' then phase:='create'; action:='edit';
      when old.status='pending_finance' then phase:='initial_approval'; action:=case when new.status='pending_treasury' then 'new' else 'edit' end;
      when old.status='pending_treasury' then phase:='review'; action:=case when new.status in ('pending_executive','approved') then 'new' else 'edit' end;
      when old.status in ('pending_executive','pending_executive_second') then
        phase:='final_approval'; action:=case when new.status in ('pending_executive_second','approved') then 'new' else 'edit' end;
      when old.status='approved' then phase:='review'; action:=case when new.status='paid' then 'new' else 'edit' end;
      else phase:='review'; action:='edit';
    end case;
  elsif (new.funding_selected_by is distinct from old.funding_selected_by and new.funding_selected_by is not null)
    or (new.scheduled_payment_on is distinct from old.scheduled_payment_on and new.scheduled_payment_on is not null)
    then phase:='initial_approval'; action:='new';
  elsif new.bank_confirmed_at is distinct from old.bank_confirmed_at and new.bank_confirmed_at is not null then phase:='initial_approval'; action:='new';
  elsif new.treasury_handoff_at is distinct from old.treasury_handoff_at and new.treasury_handoff_at is not null then phase:='review'; action:='new';
  else return new;
  end if;
  if not pras_private.functional_draft_allowed(new.draft_id,phase,action) then
    raise exception 'Your functional role does not allow this workflow action in the request scope' using errcode='42501';
  end if;
  return new;
end;
$$;
create trigger pras_functional_payment_scope before insert or update on pras_private.payment_request_submissions
  for each row execute function pras_private.guard_functional_payment_stage();

CREATE OR REPLACE FUNCTION public.budget_v2_pras_payment_finance_queue(p_company_id uuid, p_page integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() or not exists (
    select 1 from pras_private.beneficiary_review_roles where company_id=p_company_id and user_id=auth.uid() and role_code='finance'
  ) then raise exception 'Finance approval access is required for this company' using errcode='42501'; end if;
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.submitted_at,q.id) from (
    select d.id,d.version,(select b.name from pras_private.beneficiaries b where b.id=d.third_party_original_id) as third_party_original,
      d.third_party_reason,(select filename from pras_private.payment_documents where id=d.third_party_document_id) as third_party_authorization,s.reference,s.submitted_at,d.purpose,d.due_date,d.payment_method,coalesce(s.fx_total_sar,d.amount)::text as amount_sar,d.currency,d.amount::text as original_amount,s.fx_estimated_fee::text,
      c.code as cost_center,b.name as beneficiary,a.bank_name,a.last_four,d.created_by<>auth.uid() as actionable,
      pras_private.functional_draft_allowed(d.id,'initial_approval','new') as can_approve,
      pras_private.functional_draft_allowed(d.id,'initial_approval','edit') as can_return,
      s.status as finance_status, s.review_note as funding_note,
      case when s.status='pending_finance' then (co.executive_approval_enabled or d.third_party_original_id is not null) else s.executive_approval_required end as executive_approval_required
    from pras_private.payment_request_submissions s join pras_private.payment_drafts d on d.id=s.draft_id
    join pras_private.companies co on co.id=s.company_id
    join pras_private.cost_centers c on c.id=d.cost_center_id join pras_private.beneficiaries b on b.id=d.beneficiary_id
    left join pras_private.beneficiary_bank_accounts a on a.id=d.bank_account_id
    where s.company_id=p_company_id and (pras_private.functional_draft_allowed(d.id,'initial_approval') or pras_private.functional_draft_allowed(d.id,'review')) and (s.status='pending_finance' or (s.status='pending_treasury' and s.treasury_account_id is null))
    order by s.submitted_at,d.id limit 26 offset 25*p_page
  )q),'[]'::jsonb);
end;
$function$
;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_payment_executive_queue(p_company uuid, p_page integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  stage text:=pras_private.payment_executive_stage(p_company,false);
begin
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.submitted_at,q.id) from (
    select d.id,d.version,(select b.name from pras_private.beneficiaries b where b.id=d.third_party_original_id) as third_party_original,
      d.third_party_reason,(select filename from pras_private.payment_documents where id=d.third_party_document_id) as third_party_authorization,d.purpose,d.due_date,coalesce(s.fx_total_sar,d.amount)::text as amount_sar,d.currency,d.amount::text as original_amount,s.fx_estimated_fee::text,s.reference,s.submitted_at,
      s.covered_liquidity_sar::text as covered_sar,
      (s.reserved_sar-s.covered_liquidity_sar)::text as shortfall_sar,
      b.name as beneficiary,c.code as cost_center,a.label as funding_account,s.movement_type,
      s.status,s.review_note,prior.display_name as first_approver,
      pras_private.payment_executive_independent(auth.uid(),d.created_by,s) as actionable,
      pras_private.functional_draft_allowed(d.id,'final_approval','new') as can_approve,
      pras_private.functional_draft_allowed(d.id,'final_approval','edit') as can_return,
      (b.status is distinct from 'approved' or coalesce(b.document_expiry < (now() at time zone 'Asia/Riyadh')::date,false)
        or a.status is distinct from 'active'
        or (d.payment_method='bank_transfer' and dest.status is distinct from 'approved')) as destination_blocked
    from pras_private.payment_request_submissions s
    join pras_private.payment_drafts d on d.id=s.draft_id
    join pras_private.cost_centers c on c.id=d.cost_center_id
    join pras_private.beneficiaries b on b.id=d.beneficiary_id
    join pras_private.treasury_accounts a on a.id=s.treasury_account_id
    left join pras_private.beneficiary_bank_accounts dest on dest.id=d.bank_account_id
    left join budget_v2.members prior on prior.user_id=s.executive_first_by
    where s.company_id=p_company and pras_private.functional_draft_allowed(d.id,'final_approval') and s.status=stage
    order by s.submitted_at,d.id limit 26 offset 25*p_page
  )q),'[]'::jsonb);
end;
$function$
;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_treasury_payment_queue(p_company uuid, p_page integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform pras_private.treasury_require_role(p_company,'treasury',false);
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.submitted_at,q.id) from (
    select d.id,d.version,(select b.name from pras_private.beneficiaries b where b.id=d.third_party_original_id) as third_party_original,d.purpose,d.payment_method,coalesce(s.fx_total_sar,d.amount)::text as amount_sar,d.currency,d.amount::text as original_amount,s.fx_estimated_fee::text,s.reference,s.submitted_at,a.label as account_label,s.executive_approval_required,
      greatest(a.balance_sar+pras_private.overdraft_limit(a.id,(now() at time zone 'Asia/Riyadh')::date)-a.minimum_sar-a.reserved_sar,0)::text as available_sar,
      a.status='active' and d.created_by<>auth.uid() and s.finance_by is distinct from auth.uid()
        and s.funding_selected_by is distinct from auth.uid() as actionable,
      pras_private.functional_draft_allowed(d.id,'review','new') as can_approve,
      pras_private.functional_draft_allowed(d.id,'review','edit') as can_return
    from pras_private.payment_request_submissions s join pras_private.payment_drafts d on d.id=s.draft_id
    join pras_private.treasury_accounts a on a.id=s.treasury_account_id
    where s.company_id=p_company and pras_private.functional_draft_allowed(d.id,'review') and s.status='pending_treasury'
    order by s.submitted_at,d.id limit 26 offset 25*p_page
  )q),'[]'::jsonb);
end;
$function$
;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_payment_execution_queue(p_company uuid, p_page integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform pras_private.treasury_require_role(p_company,'treasury',false);
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.paid,q.submitted_at,q.id) from (
    select d.id,d.version,(select b.name from pras_private.beneficiaries b where b.id=d.third_party_original_id) as third_party_original,
      d.third_party_reason,(select filename from pras_private.payment_documents where id=d.third_party_document_id) as third_party_authorization,d.purpose,coalesce(e.amount_sar,s.fx_total_sar,d.amount)::text as amount_sar,d.currency,d.amount::text as original_amount,s.fx_estimated_fee::text,s.fx_rate_tol::text,s.fx_fee_tol::text,q.sar_per_unit::text as approved_rate,e.actual_fx_rate::text,e.actual_fx_fee::text,s.reference,s.submitted_at,
      s.status='paid' as paid,e.executed_on,e.record_number,e.payment_reference,
      b.name as beneficiary,a.label as funding_account,s.movement_type,bank.last_four as beneficiary_last_four,
      greatest(coalesce(s.fx_total_sar,d.amount)-greatest(a.balance_sar+pras_private.overdraft_limit(a.id,(now() at time zone 'Asia/Riyadh')::date)-a.minimum_sar-a.reserved_sar+s.covered_liquidity_sar,0),0)::text as shortfall_sar,
      pras_private.payment_execution_actor(auth.uid(),d.created_by,s) as actionable,
      pras_private.functional_draft_allowed(d.id,'review','new') as can_approve,
      pras_private.functional_draft_allowed(d.id,'review','edit') as can_return,
      (b.payment_hold or b.status is distinct from 'approved' or coalesce(b.document_expiry < (now() at time zone 'Asia/Riyadh')::date,false)
       or a.status is distinct from 'active' or (d.payment_method='bank_transfer' and bank.status is distinct from 'approved')) as destination_blocked,b.payment_hold as beneficiary_on_hold
    from pras_private.payment_request_submissions s
    join pras_private.payment_drafts d on d.id=s.draft_id
    join pras_private.beneficiaries b on b.id=d.beneficiary_id
    join pras_private.treasury_accounts a on a.id=s.treasury_account_id
    left join pras_private.beneficiary_bank_accounts bank on bank.id=d.bank_account_id
    left join pras_private.payment_executions e on e.draft_id=d.id
    left join pras_private.fx_rate_quotes q on q.id=s.fx_quote_id
    where s.company_id=p_company and pras_private.functional_draft_allowed(d.id,'review') and s.status in ('approved','paid')
    order by s.status='paid',s.submitted_at,d.id limit 26 offset 25*p_page
  )q),'[]'::jsonb);
end;
$function$
;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_payment_execution_stage_queue(p_company uuid, p_page integer, p_stage text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform pras_private.treasury_require_role(p_company,'treasury',false);
  if p_stage is null or p_stage not in ('treasury','proof') or p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.paid,q.submitted_at,q.id) from (
    select d.id,d.version,(select b.name from pras_private.beneficiaries b where b.id=d.third_party_original_id) as third_party_original,
      d.third_party_reason,(select filename from pras_private.payment_documents where id=d.third_party_document_id) as third_party_authorization,d.purpose,coalesce(e.amount_sar,s.fx_total_sar,d.amount)::text as amount_sar,d.currency,d.amount::text as original_amount,s.fx_estimated_fee::text,s.fx_rate_tol::text,s.fx_fee_tol::text,q.sar_per_unit::text as approved_rate,e.actual_fx_rate::text,e.actual_fx_fee::text,s.reference,s.submitted_at,s.scheduled_payment_on,s.treasury_handoff_reference,s.treasury_handoff_at,s.bank_confirmed_at,d.payment_method,
      s.status='paid' as paid,e.executed_on,e.record_number,e.payment_reference,
      b.name as beneficiary,a.label as funding_account,s.movement_type,bank.last_four as beneficiary_last_four,
      greatest(coalesce(s.fx_total_sar,d.amount)-greatest(a.balance_sar+pras_private.overdraft_limit(a.id,(now() at time zone 'Asia/Riyadh')::date)-a.minimum_sar-a.reserved_sar+s.covered_liquidity_sar,0),0)::text as shortfall_sar,
      pras_private.payment_execution_actor(auth.uid(),d.created_by,s) as actionable,
      pras_private.functional_draft_allowed(d.id,'review','new') as can_approve,
      pras_private.functional_draft_allowed(d.id,'review','edit') as can_return,
      (b.payment_hold or b.status is distinct from 'approved' or coalesce(b.document_expiry < (now() at time zone 'Asia/Riyadh')::date,false)
       or a.status is distinct from 'active' or (d.payment_method='bank_transfer' and bank.status is distinct from 'approved')) as destination_blocked,b.payment_hold as beneficiary_on_hold
    from pras_private.payment_request_submissions s
    join pras_private.payment_drafts d on d.id=s.draft_id
    join pras_private.beneficiaries b on b.id=d.beneficiary_id
    join pras_private.treasury_accounts a on a.id=s.treasury_account_id
    left join pras_private.beneficiary_bank_accounts bank on bank.id=d.bank_account_id
    left join pras_private.payment_executions e on e.draft_id=d.id
    left join pras_private.fx_rate_quotes q on q.id=s.fx_quote_id
    where s.company_id=p_company and pras_private.functional_draft_allowed(d.id,'review') and s.status in ('approved','paid')
    and ((p_stage='treasury' and s.status='approved' and s.treasury_handoff_at is null)
      or (p_stage='proof' and (s.status='paid' or (s.treasury_handoff_at is not null
        and (d.payment_method='cash' or s.bank_confirmed_at is not null)))))
    order by s.status='paid',s.submitted_at,d.id limit 26 offset 25*p_page
  )q),'[]'::jsonb);
end;
$function$
;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_bank_authorization_queue(p_company uuid, p_page integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform pras_private.treasury_require_role(p_company,'finance',false);
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.submitted_at,q.id) from (
    select d.id,d.version,s.reference,d.purpose,b.name as beneficiary,a.label as funding_account,
      s.treasury_handoff_reference,s.scheduled_payment_on,s.submitted_at,coalesce(s.fx_total_sar,d.amount) as amount_sar
    from pras_private.payment_request_submissions s join pras_private.payment_drafts d on d.id=s.draft_id
    join pras_private.beneficiaries b on b.id=d.beneficiary_id
    join pras_private.treasury_accounts a on a.id=s.treasury_account_id
    where s.company_id=p_company and pras_private.functional_draft_allowed(d.id,'initial_approval','new') and s.status='approved' and d.payment_method='bank_transfer'
      and s.treasury_handoff_at is not null and s.bank_confirmed_at is null
    order by s.submitted_at,d.id limit 26 offset 25*p_page
  )q),'[]'::jsonb);
end;
$function$
;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_payment_report(p_company uuid, p_view text, p_from date, p_to date, p_page integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  from_at timestamptz;
  until_at timestamptz;
begin
  perform pras_private.require_payment_report_access(p_company);
  if p_view is null or p_view not in ('outstanding','paid')
    or p_page is null or p_page not between 0 and 100000 or p_from>p_to
    or p_from not between date '1900-01-01' and date '9999-12-31'
    or p_to not between date '1900-01-01' and date '9999-12-31' then
    raise exception 'Invalid payment report filters' using errcode='22023';
  end if;

  from_at := p_from::timestamp at time zone 'Asia/Riyadh';
  until_at := (p_to+1)::timestamp at time zone 'Asia/Riyadh';
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.report_date desc,q.id desc) from (
    select s.draft_id as id,s.reference,s.status,d.due_date,coalesce(e.amount_sar,s.fx_total_sar,d.amount)::text as amount_sar,
      c.code as cost_center,b.name as beneficiary,e.payment_reference,
      case when p_view='paid' then e.executed_on else (s.submitted_at at time zone 'Asia/Riyadh')::date end as report_date
    from pras_private.payment_request_submissions s
    join pras_private.payment_drafts d on d.id=s.draft_id
    join pras_private.cost_centers c on c.id=d.cost_center_id
    left join pras_private.beneficiaries b on b.id=d.beneficiary_id
    left join pras_private.payment_executions e on e.draft_id=s.draft_id
    where s.company_id=p_company and pras_private.functional_draft_allowed(d.id) and (
      (p_view='paid' and s.status='paid' and e.executed_on is not null
        and (p_from is null or e.executed_on>=p_from) and (p_to is null or e.executed_on<=p_to))
      or (p_view='outstanding' and s.status in ('pending_finance','pending_treasury',
        'pending_executive','pending_executive_second','approved','returned')
        and (p_from is null or s.submitted_at>=from_at) and (p_to is null or s.submitted_at<until_at))
    )
    order by report_date desc,s.draft_id desc limit 26 offset 25*p_page
  )q),'[]'::jsonb);
end;
$function$
;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_payment_report_by(p_company uuid, p_view text, p_from date, p_to date, p_page integer, p_dimension text, p_term text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  from_at timestamptz;
  until_at timestamptz;
begin
  perform pras_private.require_payment_report_access(p_company);
  if p_view is null or p_view not in ('outstanding','paid')
    or p_dimension is null or p_dimension not in ('all','account','beneficiary','department','center')
    or length(coalesce(p_term,''))>150 or p_page is null or p_page not between 0 and 100000 or p_from>p_to
    or p_from not between date '1900-01-01' and date '9999-12-31'
    or p_to not between date '1900-01-01' and date '9999-12-31' then
    raise exception 'Invalid payment report filters' using errcode='22023';
  end if;

  from_at := p_from::timestamp at time zone 'Asia/Riyadh';
  until_at := (p_to+1)::timestamp at time zone 'Asia/Riyadh';
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.report_date desc,q.id desc) from (
    select s.draft_id as id,s.reference,s.status,d.due_date,coalesce(e.amount_sar,s.fx_total_sar,d.amount)::text as amount_sar,
      c.code as cost_center,c.department_name as department,b.name as beneficiary,a.label as funding_account,e.payment_reference,
      case when p_view='paid' then e.executed_on else (s.submitted_at at time zone 'Asia/Riyadh')::date end as report_date
    from pras_private.payment_request_submissions s
    join pras_private.payment_drafts d on d.id=s.draft_id
    join pras_private.cost_centers c on c.id=d.cost_center_id
    left join pras_private.beneficiaries b on b.id=d.beneficiary_id
    left join pras_private.payment_executions e on e.draft_id=s.draft_id
    left join pras_private.treasury_accounts a on a.id=s.treasury_account_id
    where s.company_id=p_company and pras_private.functional_draft_allowed(d.id)
      and (p_dimension='all' or coalesce(btrim(p_term),'')='' or strpos(lower(coalesce(case p_dimension
        when 'account' then a.label when 'beneficiary' then b.name when 'department' then c.department_name
        when 'center' then c.code||' '||c.name end,'')),lower(btrim(p_term)))>0)
      and (
      (p_view='paid' and s.status='paid' and e.executed_on is not null
        and (p_from is null or e.executed_on>=p_from) and (p_to is null or e.executed_on<=p_to))
      or (p_view='outstanding' and s.status in ('pending_finance','pending_treasury',
        'pending_executive','pending_executive_second','approved','returned')
        and (p_from is null or s.submitted_at>=from_at) and (p_to is null or s.submitted_at<until_at))
    )
    order by report_date desc,s.draft_id desc limit 26 offset 25*p_page
  )q),'[]'::jsonb);
end;
$function$
;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_payment_report_history(p_company uuid, p_id uuid, p_before bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform pras_private.require_payment_report_access(p_company);
  return coalesce((select jsonb_agg(to_jsonb(q)-'sort_id' order by q.sort_id desc) from (
    select e.id as sort_id,e.id::text as cursor,e.event,e.recorded_at,e.note
    from pras_private.payment_request_events e
    join pras_private.payment_request_submissions s on s.draft_id=e.draft_id
    where s.company_id=p_company and e.draft_id=p_id and pras_private.functional_draft_allowed(p_id) and (p_before is null or e.id<p_before)
    order by e.id desc limit 26
  )q),'[]'::jsonb);
end;
$function$
;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_payment_proof(p_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  result jsonb;
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then
    raise exception 'A verified PRAS session is required' using errcode='42501';
  end if;
  select jsonb_build_object('name',e.proof_name,'mime',e.proof_mime,'content',encode(e.proof_bytes,'base64')) into result
  from pras_private.payment_executions e join pras_private.payment_request_submissions s on s.draft_id=e.draft_id
  join pras_private.payment_drafts d on d.id=e.draft_id
  where e.draft_id=p_id and pras_private.functional_draft_allowed(d.id) and ((d.created_by=auth.uid() and (pras_private.admin_state()='ready' or pras_private.requester_center(d.cost_center_id))) or exists (
    select 1 from pras_private.beneficiary_review_roles r where r.company_id=s.company_id and r.user_id=auth.uid()
      and r.role_code in ('finance','treasury','accounting')
  ));
  if not found then raise exception 'Payment proof is unavailable for this user' using errcode='42501'; end if;
  return result;
end;
$function$
;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_read_payment_notification(p_event bigint)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  caller uuid := auth.uid();
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then
    raise exception 'A verified PRAS session is required' using errcode='42501';
  end if;
  if not exists (
    select 1 from pras_private.payment_request_events e
    join pras_private.payment_drafts d on d.id=e.draft_id
    join pras_private.payment_request_submissions s on s.draft_id=d.id
    where e.id=p_event and pras_private.functional_draft_allowed(d.id) and ((d.created_by=caller and (pras_private.admin_state()='ready' or pras_private.requester_center(d.cost_center_id)))
      or (e.event='payment_recorded' and exists (select 1 from pras_private.beneficiary_review_roles ar
        where ar.company_id=s.company_id and ar.user_id=caller and ar.role_code='accounting'))) and e.actor_id<>caller
      and pras_private.payment_notification_title(e.event) is not null
  ) then
    raise exception 'Payment notification is unavailable for this user' using errcode='42501';
  end if;
  insert into pras_private.payment_notification_reads(user_id,event_id)
    values(caller,p_event) on conflict do nothing;
end;
$function$
;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_payment_backup_queue(p_company uuid, p_page integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if not pras_private.payment_backup_company(p_company) then raise exception 'Verified backup access is required in this company' using errcode='42501'; end if;
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.updated_at desc,q.id) from (
    select d.id,d.version,d.purpose,d.amount::text as amount,d.currency,d.payment_method,d.updated_at,
      case when s.status='pending_treasury' and s.treasury_account_id is null then 'finance_funding'
        else coalesce(s.status,'draft') end as stage,s.reference, m.display_name as requester,
      d.due_date,c.code as cost_center,b.name as beneficiary,a.label as current_funding_account,
      dest.bank_name as destination_bank,dest.last_four as destination_last_four,
      case when s.status='pending_finance' or (s.status='pending_treasury' and s.treasury_account_id is null) then coalesce((
        select jsonb_agg(jsonb_build_object('id',a.id,'label',a.label) order by a.label,a.id)
        from pras_private.treasury_accounts a where a.company_id=p_company and a.status='active'
          and a.account_type=case d.payment_method when 'cash' then 'cash' when 'bank_transfer' then 'bank' end
      ),'[]'::jsonb) else '[]'::jsonb end as funding_accounts
    from pras_private.payment_drafts d join pras_private.cost_centers c on c.id=d.cost_center_id
    left join pras_private.payment_request_submissions s on s.draft_id=d.id
    left join budget_v2.members m on m.user_id=d.created_by
    left join pras_private.beneficiaries b on b.id=d.beneficiary_id and b.company_id=c.company_id
    left join pras_private.treasury_accounts a on a.id=s.treasury_account_id and a.company_id=c.company_id
    left join pras_private.beneficiary_bank_accounts dest on dest.id=d.bank_account_id and dest.beneficiary_id=b.id
    where d.deleted_at is null and c.company_id=p_company and pras_private.functional_draft_allowed(d.id) and (s.company_id=p_company or s.draft_id is null)
      and coalesce(s.status,'draft') in ('draft','withdrawn','returned','pending_finance','pending_treasury','pending_executive','pending_executive_second','approved')
      and case coalesce(s.status,'draft')
        when 'draft' then d.created_by<>auth.uid()
        when 'returned' then d.created_by<>auth.uid()
        when 'withdrawn' then d.created_by<>auth.uid()
        when 'pending_finance' then d.created_by<>auth.uid() and not pras_private.payment_backup_submitter(d.id)
        when 'pending_treasury' then (case when s.treasury_account_id is null then d.created_by<>auth.uid()
          else not coalesce(auth.uid() in (d.created_by,s.finance_by,s.funding_selected_by),false) end)
          and not pras_private.payment_backup_submitter(d.id)
        when 'approved' then pras_private.payment_execution_actor(auth.uid(),d.created_by,s) and not pras_private.payment_backup_submitter(d.id)
        else pras_private.payment_executive_independent(auth.uid(),d.created_by,s) and not pras_private.payment_backup_submitter(d.id)
      end
    order by d.updated_at desc,d.id limit 26 offset 25*p_page
  ) q),'[]'::jsonb);
end;
$function$
;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_payment_notifications(p_before bigint, p_count_only boolean)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  caller uuid := auth.uid();
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then
    raise exception 'A verified PRAS session is required' using errcode='42501';
  end if;
  return (
    with notifications as not materialized (
      select e.id,e.recorded_at,s.reference,pras_private.payment_notification_title(e.event) as title,
        r.event_id is null as unread
      from pras_private.payment_drafts d
      join pras_private.payment_request_events e on e.draft_id=d.id
      join pras_private.payment_request_submissions s on s.draft_id=d.id
      left join pras_private.payment_notification_reads r on r.user_id=caller and r.event_id=e.id
      where pras_private.functional_draft_allowed(d.id) and ((d.created_by=caller and (pras_private.admin_state()='ready' or pras_private.requester_center(d.cost_center_id)))
        or (e.event='payment_recorded' and exists (select 1 from pras_private.beneficiary_review_roles ar
          where ar.company_id=s.company_id and ar.user_id=caller and ar.role_code='accounting'))) and e.actor_id<>caller
        and pras_private.payment_notification_title(e.event) is not null
    )
    select jsonb_build_object(
      'unread',(select count(*) from (select 1 from notifications where unread limit 100) counted),
      'items',coalesce((
        select jsonb_agg(jsonb_build_object('id',q.id::text,'reference',q.reference,
          'title',q.title,'recorded_at',q.recorded_at,'unread',q.unread) order by q.id desc)
        from (
          select * from notifications where p_count_only is false and (p_before is null or id<p_before)
          order by id desc limit 21
        )q
      ),'[]'::jsonb)
    )
  );
end;
$function$
;

CREATE OR REPLACE FUNCTION pras_private.record_payment_amount(p_company uuid, p_id uuid, p_version integer, p_executed_on date, p_reference text, p_proof_name text, p_proof_mime text, p_proof_base64 text, p_rate numeric, p_fee numeric, p_check boolean)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  draft pras_private.payment_drafts%rowtype;
  item pras_private.payment_request_submissions%rowtype;
  today date:=(now() at time zone 'Asia/Riyadh')::date;
  proof_name text:=btrim(coalesce(p_proof_name,''));
  pay_ref text:=btrim(coalesce(p_reference,''));
  proof bytea;
  final_on date;
  approved_sar numeric;
  debit_sar numeric;
  approved_rate numeric;
  budget_period date;
begin
  perform pras_private.treasury_require_role(p_company,'treasury',not p_check);
  select d.* into draft from pras_private.payment_drafts d join pras_private.payment_request_submissions s
    on s.draft_id=d.id and s.company_id=p_company where d.id=p_id for update of d;
  if not found then raise exception 'This request is unavailable in the company' using errcode='42501'; end if;
  select * into item from pras_private.payment_request_submissions where draft_id=p_id;
  if not pras_private.payment_execution_actor(auth.uid(),draft.created_by,item) or pras_private.payment_backup_submitter(p_id) then
    raise exception 'An independent Treasury operator is required' using errcode='42501';
  end if;
  if not pras_private.functional_draft_allowed(p_id,'review','new') then
    raise exception 'Your functional role does not allow this payment action' using errcode='42501';
  end if;
  if not p_check and item.status='paid' and draft.version=p_version+1 and exists (
    select 1 from pras_private.payment_executions e where e.draft_id=p_id and e.recorded_by=auth.uid()
      and e.payment_reference=pay_ref and e.executed_on=p_executed_on
      and e.actual_fx_rate is not distinct from p_rate and e.actual_fx_fee is not distinct from p_fee
  ) then return; end if;
  if item.status is distinct from 'approved' or draft.version is distinct from p_version then
    raise exception 'This request is no longer awaiting execution. Refresh the queue.' using errcode='P0001';
  end if;
  if not p_check and (item.treasury_handoff_at is null or (draft.payment_method='bank_transfer' and item.bank_confirmed_at is null)) then
    raise exception 'Complete Treasury handoff and any bank authorization before recording payment' using errcode='22023';
  end if;
  if item.scheduled_payment_on is not null and p_executed_on<item.scheduled_payment_on then
    raise exception 'Execution cannot precede the scheduled payment date' using errcode='22023';
  end if;
  select (recorded_at at time zone 'Asia/Riyadh')::date into final_on
    from pras_private.payment_request_events where draft_id=p_id
      and event=case when item.executive_approval_required then 'executive_second_approved' else 'treasury_allocated' end
    order by id desc limit 1;
  final_on:=coalesce(final_on,(item.submitted_at at time zone 'Asia/Riyadh')::date);
  if p_executed_on is null or not isfinite(p_executed_on) or p_executed_on not between final_on and today
    or (not p_check and (length(pay_ref) not between 1 and 120 or length(proof_name) not between 1 and 160
      or proof_name ~ '[[:cntrl:]/]' or strpos(proof_name,chr(92))>0)) then
    raise exception 'Enter a valid execution date, bank or cash receipt reference and proof name' using errcode='22023';
  end if;
  if not p_check then proof:=pras_private.payment_execution_proof(p_proof_base64,p_proof_mime); end if;
  perform pras_private.verify_payment_submission(draft,p_company);
  approved_sar:=coalesce(item.fx_total_sar,draft.amount);
  if item.reserved_sar<>approved_sar then raise exception 'The reserved budget differs from the approved amount' using errcode='P0001'; end if;
  if draft.currency='SAR' then
    if p_rate is not null or p_fee is not null then raise exception 'SAR payments do not use FX fields' using errcode='22023'; end if;
    debit_sar:=draft.amount;
  else
    select sar_per_unit into approved_rate from pras_private.fx_rate_quotes where id=item.fx_quote_id;
    if approved_rate is null or p_rate is null or not(p_rate>0 and p_rate<100000000) or round(p_rate,8)<>p_rate
      or p_fee is null or not(p_fee>=0 and p_fee<1000000000000) or round(p_fee,2)<>p_fee then
      raise exception 'Enter the bank rate and fees in SAR' using errcode='22023';
    end if;
    if abs(p_rate-approved_rate)>approved_rate*item.fx_rate_tol/100 or p_fee>item.fx_estimated_fee+item.fx_fee_tol then
      raise exception 'The rate or fees exceed the approved tolerance' using errcode='22023';
    end if;
    debit_sar:=round(draft.amount*p_rate,2)+p_fee;
    if debit_sar<=p_fee or debit_sar>=1000000000000 then raise exception 'The executed amount is outside the supported range' using errcode='22023'; end if;
  end if;

  perform 1 from pras_private.treasury_accounts where id=item.treasury_account_id and company_id=p_company and status='active'
    and account_type=case draft.payment_method when 'cash' then 'cash' else 'bank' end
    and reserved_sar>=item.covered_liquidity_sar and balance_sar+pras_private.payment_overdraft_limit(id,p_executed_on)-minimum_sar-reserved_sar+item.covered_liquidity_sar>=debit_sar
    for update;
  if not found then raise exception 'Full liquidity from the approved funding account is required' using errcode='22023'; end if;
  select period into budget_period from pras_private.payment_monthly_limits where id=item.budget_id and reserved_sar>=approved_sar
    and spent_sar+reserved_sar-approved_sar+debit_sar<=limit_sar for update;
  if not found then raise exception 'The available budget does not cover the actual SAR debit' using errcode='22023'; end if;
  perform pras_private.require_open_fiscal_date(p_company,budget_period);
  perform pras_private.require_open_fiscal_date(p_company,p_executed_on);
  if debit_sar>approved_sar then
    perform pras_private.require_approval_amount(p_company,item.finance_by,debit_sar);
    perform pras_private.require_approval_amount(p_company,item.funding_selected_by,debit_sar);
    perform pras_private.require_approval_amount(p_company,item.executive_first_by,debit_sar);
    perform pras_private.require_approval_amount(p_company,item.executive_second_by,debit_sar);
  end if;
  if p_check then return; end if;
  update pras_private.treasury_accounts set balance_sar=balance_sar-debit_sar,reserved_sar=reserved_sar-item.covered_liquidity_sar
    where id=item.treasury_account_id;
  update pras_private.payment_monthly_limits set reserved_sar=reserved_sar-approved_sar,spent_sar=spent_sar+debit_sar where id=item.budget_id;
  insert into pras_private.payment_executions(draft_id,account_id,executed_on,amount_sar,payment_reference,proof_name,proof_mime,proof_bytes,recorded_by,actual_fx_rate,actual_fx_fee)
  values(p_id,item.treasury_account_id,p_executed_on,debit_sar,pay_ref,proof_name,p_proof_mime,proof,auth.uid(),p_rate,p_fee);
  update pras_private.payment_request_submissions set status='paid',reserved_sar=0,covered_liquidity_sar=debit_sar where draft_id=p_id;
  update pras_private.payment_drafts set version=version+1,updated_at=clock_timestamp() where id=p_id;
  insert into pras_private.payment_request_events(draft_id,event,actor_id,budget_id,amount_sar)
  values(p_id,'payment_recorded',auth.uid(),item.budget_id,debit_sar);
exception when unique_violation then
  raise exception 'This bank or cash receipt reference is already recorded for the account' using errcode='23505';
end;
$function$
;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_reviewer_work(p_company uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare assigned text; actor uuid:=auth.uid();
begin
  select role_code into assigned from pras_private.beneficiary_review_roles where company_id=p_company and user_id=actor;
  perform pras_private.treasury_require_role(p_company,assigned,false);
  return jsonb_build_object(
    'payments',(select count(*) from pras_private.payment_request_submissions s join pras_private.payment_drafts d on d.id=s.draft_id
      where s.company_id=p_company and d.created_by<>actor
        and (case assigned
          when 'finance' then pras_private.functional_draft_allowed(d.id,'initial_approval') or pras_private.functional_draft_allowed(d.id,'review')
          when 'treasury' then pras_private.functional_draft_allowed(d.id,'review')
          else pras_private.functional_draft_allowed(d.id,'final_approval') end)
        and (
        (assigned='finance' and (s.status='pending_finance' or (s.status='pending_treasury' and s.treasury_account_id is null)))
        or (assigned='treasury' and s.status='pending_treasury' and s.treasury_account_id is not null and s.finance_by is distinct from actor)
        or (assigned='executive_first' and s.status='pending_executive' and s.finance_by is distinct from actor and s.treasury_by is distinct from actor)
        or (assigned='executive_second' and s.status='pending_executive_second' and s.finance_by is distinct from actor
          and s.treasury_by is distinct from actor and s.executive_first_by is distinct from actor)
      )),
    'execution',(select count(*) from pras_private.payment_request_submissions s join pras_private.payment_drafts d on d.id=s.draft_id
      where assigned='treasury' and s.company_id=p_company and s.status='approved'
        and pras_private.payment_execution_actor(actor,d.created_by,s) and pras_private.functional_draft_allowed(d.id,'review')),
    'transfers',(select count(*) from pras_private.treasury_transfers t where t.company_id=p_company
      and t.status=case assigned when 'finance' then 'pending_finance' when 'executive_first' then 'pending_executive_first'
        when 'executive_second' then 'pending_executive_second' when 'treasury' then 'approved' end
      and (assigned='treasury' or t.created_by<>actor)
      and t.finance_by is distinct from actor and t.first_by is distinct from actor and t.second_by is distinct from actor),
    'fx_rates',(select count(*) from pras_private.fx_rate_quotes f where assigned='finance' and f.company_id=p_company
      and f.status='pending_finance' and f.submitted_by<>actor),
    'incoming_transfers',(select count(*) from pras_private.treasury_transfers t where assigned='treasury'
      and t.destination_company_id=p_company and t.status='executed' and not exists(select 1 from pras_private.treasury_receipts r
        where r.intercompany_transfer_id=t.id and r.status<>'returned')),
    'cash_receipts',(select count(*) from pras_private.treasury_receipts r join pras_private.treasury_accounts a on a.id=r.account_id
      where assigned='finance' and a.company_id=p_company and r.status='pending_finance' and r.submitted_by<>actor),
    'overdrafts',(select count(*) from pras_private.treasury_overdraft_facilities f join pras_private.treasury_accounts a on a.id=f.account_id
      where assigned='finance' and a.company_id=p_company and f.status='pending_finance' and f.submitted_by<>actor),
    'opening_balances',(select count(*) from pras_private.treasury_accounts a
      where assigned='finance' and a.company_id=p_company and a.status='pending_finance' and a.created_by<>actor),
    'beneficiaries',(select count(*) from pras_private.beneficiaries b where b.company_id=p_company and b.created_by<>actor
      and ((assigned='treasury' and b.status='pending_treasury') or
        (assigned='finance' and b.status='pending_finance' and b.treasury_verified_by is distinct from actor))),
    'bank_accounts',(select count(*) from pras_private.beneficiary_bank_accounts a join pras_private.beneficiaries b on b.id=a.beneficiary_id
      where b.company_id=p_company and a.status=pras_private.bank_stage(assigned) and a.created_by<>actor
        and a.treasury_by is distinct from actor and a.finance_by is distinct from actor)
  );
end;
$function$
;
