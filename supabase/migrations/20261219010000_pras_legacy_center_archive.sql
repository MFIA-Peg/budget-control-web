-- Final PRAS cutover only, after native flows have all been rehearsed.
-- Preserve historical data and shared Budget/Pricing dependencies. Refuse
-- to archive a live legacy financial workflow instead of silently stopping it.
do $$
begin
  -- Recheck only after quiescing legacy writes within the migration transaction.
  -- Fail quickly rather than waiting indefinitely on a live request.
  perform set_config('lock_timeout','5s',true);
  lock table pras_private.payment_drafts,pras_private.payment_request_submissions,
    pras_private.payment_request_events,pras_private.payment_executions,pras_private.payment_documents,
    pras_private.bank_accounting_review,pras_private.cash_batches,pras_private.cash_batch_movements,
    pras_private.cash_batch_documents,pras_private.cash_batch_events,pras_private.cash_request_revisions
    in share row exclusive mode;
  if exists(select 1 from pras_private.payment_request_submissions s
      where not s.native_request and s.status not in ('paid','returned','withdrawn'))
    or exists(select 1
      from pras_private.payment_request_submissions s
      join pras_private.payment_drafts d on d.id=s.draft_id
      left join pras_private.bank_accounting_review a on a.draft_id=d.id
      where not s.native_request and s.status='paid' and d.payment_method='bank_transfer'
        and a.status is distinct from 'posted')
    or exists(
      select from pras_private.cash_batches cb where cb.status not in ('draft','returned','posted','deleted')
      or (cb.status='returned' and exists(
        select from pras_private.cash_batch_events e where e.batch_id=cb.id and e.status='accounting_audit'
      ))
    ) then
    raise exception 'Legacy PRAS still has open payment work. Reconcile it before native cutover.' using errcode='55006';
  end if;
end;
$$;

create function pras_private.limit_center_based_pras_to_archive()
returns trigger language plpgsql set search_path='' as $$
declare target uuid;
begin
  if tg_table_name='payment_drafts' then
    if tg_op='INSERT' and new.native_company_id is not null then return new; end if;
    if tg_op='UPDATE' and old.native_company_id is not null and new.native_company_id is not null then return new; end if;
  elsif tg_table_name in ('payment_request_submissions','payment_request_events','payment_executions','payment_documents','bank_accounting_review') then
    target:=case when tg_op='DELETE' then old.draft_id else new.draft_id end;
    if exists(select from pras_private.payment_drafts d where d.id=target and d.native_company_id is not null) then
      if tg_op='DELETE' then return old; end if;
      return new;
    end if;
  end if;
  raise exception 'Historical PRAS records are read only; create new requests by department or project' using errcode='42501';
end;
$$;
revoke all on function pras_private.limit_center_based_pras_to_archive() from public,anon,authenticated;
do $$
declare table_name text;
begin
  foreach table_name in array array[
    'payment_drafts','payment_request_submissions','payment_request_events','payment_executions',
    'payment_documents','bank_accounting_review',
    'cash_batches','cash_batch_movements','cash_batch_documents','cash_batch_events','cash_request_revisions'
  ] loop
    execute format('create trigger a_pras_legacy_archive before insert or update or delete on pras_private.%I
      for each row execute function pras_private.limit_center_based_pras_to_archive()',table_name);
  end loop;
end;
$$;

-- Remove only existing PRAS legacy mutation entry points. Their historical
-- readers, central access context, and Budget/Pricing functions remain intact.
do $$
declare f text; existing regprocedure;
begin
  foreach f in array array[
    'public.budget_v2_pras_save_payment_draft(uuid,integer,uuid,text,text,numeric,date)',
    'public.budget_v2_pras_save_draft_payment(uuid,integer,uuid,text,text,numeric,date,uuid,text,uuid)',
    'public.budget_v2_pras_save_project_payment_draft(uuid,integer,uuid,text,text,numeric,date,uuid,text,uuid,bigint)',
    'public.budget_v2_pras_save_creator_bank_draft(uuid,integer,uuid,text,text,numeric,date,uuid,text,uuid,bigint,jsonb)',
    'public.budget_v2_pras_submit_payment(uuid,integer)',
    'public.budget_v2_pras_submit_fx_payment(uuid,integer,uuid,numeric)',
    'public.budget_v2_pras_submit_third_party_payment(uuid,integer,uuid,uuid,numeric)',
    'public.budget_v2_pras_save_cash_request(uuid,uuid,bigint,text,jsonb,integer,boolean)',
    'public.budget_v2_pras_submit_cash_batch(uuid,uuid,bigint,text,jsonb)',
    'public.budget_v2_pras_delete_cash_request(uuid,integer)',
    'public.budget_v2_pras_decide_cash_batch(uuid,integer,boolean,text)',
    'public.budget_v2_pras_set_payment_limit(uuid,date,numeric,text,integer)',
    'public.budget_v2_pras_set_project_link(uuid,uuid,bigint,boolean)',
    'public.budget_v2_pras_set_requester_grant(uuid,bigint,text,boolean)',
    'public.budget_v2_pras_set_line_manager(uuid,text,text)',
    'public.budget_v2_pras_create_cost_center(uuid,bigint,text,text)'
  ] loop
    existing:=to_regprocedure(f);
    if existing is not null then execute format('revoke execute on function %s from public,anon,authenticated',existing); end if;
  end loop;
end;
$$;


CREATE OR REPLACE FUNCTION public.budget_v2_pras_save_admin_record(p_register text, p_id text, p_data jsonb, p_expected jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  entry_code text:=upper(btrim(coalesce(p_data->>'code','')));
  entry_name text:=btrim(coalesce(p_data->>'name',''));
  center pras_private.cost_centers%rowtype;
  company uuid;
  department bigint;
  department_label text;
  project_status text:=coalesce(nullif(p_data->>'status',''),'planned');
  project_start date:=nullif(p_data->>'start_date','')::date;
  project_end date:=nullif(p_data->>'end_date','')::date;
begin
  perform pras_private.require_admin();
  if p_register='centers' then
    raise exception 'Historical PRAS dimensions are read only. Use Company Departments and Projects.' using errcode='42501';
  end if;
  if p_register in ('departments','projects') and length(entry_name) not between 1 and 150 then
    raise exception 'Enter a name between 1 and 150 characters' using errcode='22023';
  end if;
  if p_register='departments' then
    if p_id is null then
      insert into pras_private.departments(name,code) values(entry_name,nullif(entry_code,''));
    else
      update pras_private.departments set name=entry_name,code=nullif(entry_code,'') where id=p_id::bigint;
      if not found then raise exception 'This department is no longer available' using errcode='P0001'; end if;
    end if;
    return;
  end if;
  if p_register='projects' then
    if project_status not in ('planned','active','on_hold','completed','cancelled') or project_end<project_start then
      raise exception 'Check the project status and dates' using errcode='22023';
    end if;
    if p_id is null then
      department:=nullif(p_data->>'department_id','')::bigint;
      if department is null then raise exception 'Select a department' using errcode='22023'; end if;
      insert into pras_private.projects(name,department_id,customer,status,start_date,end_date)
        values(entry_name,department,nullif(btrim(p_data->>'customer'),''),project_status,project_start,project_end);
    else
      update pras_private.projects set name=entry_name,customer=nullif(btrim(p_data->>'customer'),''),status=project_status,
        start_date=project_start,end_date=project_end where id=p_id::bigint;
      if not found then raise exception 'This project is no longer available' using errcode='P0001'; end if;
    end if;
    return;
  end if;

  if p_register not in ('companies','centers') or p_register is null
    or entry_code !~ '^[A-Z0-9][A-Z0-9-]{1,15}$' or length(entry_name) not between 1 and 150 then
    raise exception 'Enter a valid code and name' using errcode='22023';
  end if;
  if p_register='companies' then
    if p_id is null then
      perform public.budget_v2_pras_create_company(entry_code,entry_name);
    else
      update pras_private.companies set code=entry_code,name=entry_name
        where id=p_id::uuid and code=p_expected->>'code' and name=p_expected->>'name';
      if not found then raise exception 'This company changed. Refresh the list and try again.'; end if;
    end if;
    return;
  end if;

  company:=nullif(p_data->>'company_id','')::uuid;
  department:=nullif(p_data->>'department_id','')::bigint;
  if company is null or department is null then raise exception 'Select a company and department' using errcode='22023'; end if;
  if p_id is null then
    perform 1 from pras_private.departments where id=department for key share;
    if not found then raise exception 'Select an available department' using errcode='22023'; end if;
    perform public.budget_v2_pras_create_cost_center(company,department,entry_code,entry_name);
    return;
  end if;

  select * into center from pras_private.cost_centers where id=p_id::uuid for update;
  if not found or center.code is distinct from p_expected->>'code' or center.name is distinct from p_expected->>'name'
    or center.company_id::text is distinct from p_expected->>'company_id'
    or center.department_id::text is distinct from p_expected->>'department_id' then
    raise exception 'This cost center changed. Refresh the list and try again.';
  end if;

  if company<>center.company_id or department<>center.department_id then
    if exists(select 1 from pras_private.payment_drafts where cost_center_id=center.id)
      or exists(select 1 from pras_private.project_cost_centers where cost_center_id=center.id)
      or exists(select 1 from pras_private.payment_monthly_limits where cost_center_id=center.id) then
      raise exception 'A cost center linked to a request, project or budget cannot change its company or department' using errcode='23503';
    end if;
    select name into department_label from pras_private.departments where id=department for key share;
    if not found then raise exception 'Select an available department' using errcode='22023'; end if;
  else
    department_label:=center.department_name;
  end if;
  update pras_private.cost_centers set company_id=company,department_id=department,
    department_name=department_label,code=entry_code,name=entry_name where id=center.id;
exception when unique_violation then
  raise exception 'This code or name is already in use' using errcode='23505';
when foreign_key_violation then
  raise exception 'The company, department or record is linked or unavailable' using errcode='23503';
end;
$function$;

create or replace function pras_private.require_payee_company(p_company uuid)
returns void language plpgsql stable set search_path='' as $$
begin
  if p_company is null or not public.budget_v2_pras_access() or not pras_private.review_mfa_ok()
    or not (pras_private.payee_bank_officer(p_company) or exists(
      select from pras_private.payment_company_departments cd
      where cd.company_id=p_company and cd.active and (
        pras_private.may_file_department_payment(p_company,cd.department_id,cd.department_id,null,'add')
        or pras_private.may_file_department_payment(p_company,cd.department_id,cd.department_id,null,'edit')
      )
    )) then raise exception 'Beneficiary access is required for this company' using errcode='42501'; end if;
end;
$$;


CREATE OR REPLACE FUNCTION public.budget_v2_pras_delete_admin_record(p_register text, p_id text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform pras_private.require_admin();
  if p_register='centers' then raise exception 'Historical PRAS dimensions are read only.' using errcode='42501'; end if;
  if p_id is null then raise exception 'Select a record' using errcode='22023'; end if;
  case p_register
    when 'companies' then
      perform 1 from pras_private.companies where id=p_id::uuid for update;
      if exists(select 1 from pras_private.fiscal_closure_events where company_id=p_id::uuid)
        or exists(select 1 from pras_private.approver_limit_events where company_id=p_id::uuid) then
        raise exception 'This company has financial control history and cannot be deleted' using errcode='23503';
      end if;
      delete from pras_private.companies where id=p_id::uuid;
    when 'centers' then
      delete from pras_private.cost_centers where id=p_id::uuid;
    when 'departments' then
      perform 1 from pras_private.departments where id=p_id::bigint for update;
      if exists(select 1 from pras_private.cost_centers where department_id=p_id::bigint)
        or exists(select 1 from pras_private.requester_departments where department_id=p_id::bigint) then
        raise exception 'This department is linked to PRAS cost centers or requester access' using errcode='23503';
      end if;
      delete from pras_private.departments where id=p_id::bigint;
    when 'projects' then
      perform 1 from pras_private.projects where id=p_id::bigint for update;
      if exists(select 1 from pras_private.project_cost_centers where project_id=p_id::bigint)
        or exists(select 1 from pras_private.payment_drafts where project_id=p_id::bigint) then
        raise exception 'This project is linked to PRAS cost centers or payment requests' using errcode='23503';
      end if;
      delete from pras_private.projects where id=p_id::bigint;
    else raise exception 'Invalid administration register' using errcode='22023';
  end case;
  if not found then raise exception 'This record is no longer available'; end if;
exception when foreign_key_violation then
  raise exception 'This record is linked or has history and cannot be deleted' using errcode='23503';
end;
$function$;
