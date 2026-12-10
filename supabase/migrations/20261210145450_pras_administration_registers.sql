create function public.budget_v2_pras_admin_records(p_register text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare records jsonb;
begin
  perform pras_private.require_admin();
  if p_register in ('departments','projects') then
    return public.budget_v2_shared_admin_records(p_register);
  elsif p_register='companies' then
    select jsonb_agg(jsonb_build_object('id',c.id,'code',c.code,'name',c.name) order by c.name,c.id)
      into records from pras_private.companies c;
  elsif p_register='centers' then
    select jsonb_agg(jsonb_build_object('id',c.id,'code',c.code,'name',c.name,'company_id',c.company_id,
        'company',a.name,'department_id',c.department_id,'department',coalesce(d.name,c.department_name),
        'department_missing',d.id is null,'in_use',
        exists(select 1 from pras_private.payment_drafts r where r.cost_center_id=c.id)
          or exists(select 1 from pras_private.project_cost_centers p where p.cost_center_id=c.id)
          or exists(select 1 from pras_private.payment_monthly_limits b where b.cost_center_id=c.id)
      ) order by a.name,c.code,c.id) into records
    from pras_private.cost_centers c join pras_private.companies a on a.id=c.company_id
    left join budget_v2.departments d on d.id=c.department_id;
  else
    raise exception 'Invalid administration register' using errcode='22023';
  end if;

  return jsonb_build_object('records',coalesce(records,'[]'::jsonb),
    'companies',(select coalesce(jsonb_agg(jsonb_build_object('id',id,'name',name) order by name),'[]'::jsonb)
      from pras_private.companies),
    'departments',(select coalesce(jsonb_agg(jsonb_build_object('id',id,'name',name) order by name),'[]'::jsonb)
      from budget_v2.departments));
end;
$$;

create function public.budget_v2_pras_save_admin_record(
  p_register text,p_id text,p_data jsonb,p_expected jsonb
) returns void language plpgsql security definer set search_path='' as $$
declare
  entry_code text:=upper(btrim(coalesce(p_data->>'code','')));
  entry_name text:=btrim(coalesce(p_data->>'name',''));
  center pras_private.cost_centers%rowtype;
  company uuid;
  department bigint;
  department_label text;
begin
  perform pras_private.require_admin();
  if p_register in ('departments','projects') then
    perform public.budget_v2_shared_save_record(p_register,p_id::bigint,p_data);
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
    perform 1 from budget_v2.departments where id=department for key share;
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
    select name into department_label from budget_v2.departments where id=department for key share;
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
$$;

create function public.budget_v2_pras_delete_admin_record(p_register text,p_id text)
returns void language plpgsql security definer set search_path='' as $$
begin
  perform pras_private.require_admin();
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
      perform 1 from budget_v2.departments where id=p_id::bigint for update;
      if exists(select 1 from pras_private.cost_centers where department_id=p_id::bigint)
        or exists(select 1 from pras_private.requester_departments where department_id=p_id::bigint) then
        raise exception 'This department is linked to PRAS cost centers or requester access' using errcode='23503';
      end if;
      perform public.budget_v2_shared_delete_record(p_register,p_id::bigint);
      return;
    when 'projects' then
      perform 1 from budget_v2.projects where id=p_id::bigint for update;
      if exists(select 1 from pras_private.project_cost_centers where project_id=p_id::bigint)
        or exists(select 1 from pras_private.payment_drafts where project_id=p_id::bigint) then
        raise exception 'This project is linked to PRAS cost centers or payment requests' using errcode='23503';
      end if;
      perform public.budget_v2_shared_delete_record(p_register,p_id::bigint);
      return;
    else raise exception 'Invalid administration register' using errcode='22023';
  end case;
  if not found then raise exception 'This record is no longer available'; end if;
exception when foreign_key_violation then
  raise exception 'This record is linked or has history and cannot be deleted' using errcode='23503';
end;
$$;

revoke all on function public.budget_v2_pras_admin_records(text),
  public.budget_v2_pras_save_admin_record(text,text,jsonb,jsonb),
  public.budget_v2_pras_delete_admin_record(text,text) from public,anon;
grant execute on function public.budget_v2_pras_admin_records(text),
  public.budget_v2_pras_save_admin_record(text,text,jsonb,jsonb),
  public.budget_v2_pras_delete_admin_record(text,text) to authenticated;
