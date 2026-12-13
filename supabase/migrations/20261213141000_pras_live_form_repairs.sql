CREATE OR REPLACE FUNCTION public.budget_v2_pras_functional_directory()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform pras_private.require_admin();
  return jsonb_build_object(
    'roles',coalesce((select jsonb_agg(to_jsonb(r)-'changed_by'-'changed_at' order by name,id) from pras_private.functional_roles r),'[]'::jsonb),
    'companies',coalesce((select jsonb_agg(jsonb_build_object('id',id,'name',name) order by name,id) from pras_private.companies),'[]'::jsonb),
    'users',coalesce((select jsonb_agg(jsonb_build_object('id',m.user_id,'name',m.display_name,'email',u.email,'pras_access',p.user_id is not null) order by m.display_name,m.user_id)
      from budget_v2.members m left join budget_v2.pras_portal_access p on p.user_id=m.user_id join auth.users u on u.id=m.user_id
      where m.active and m.removed_at is null and not m.system_admin),'[]'::jsonb),
    'departments',coalesce((select jsonb_agg(jsonb_build_object('id',id::text,'name',name) order by name,id) from budget_v2.departments),'[]'::jsonb),
    'projects',coalesce((select jsonb_agg(jsonb_build_object('id',p.id::text,'name',p.name,'departments',
      (select coalesce(jsonb_agg(d.department_id::text order by d.department_id),'[]'::jsonb) from (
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
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_beneficiaries(p_company_id uuid, p_query text, p_page integer, p_for_draft boolean)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  term text := lower(regexp_replace(btrim(coalesce(p_query,'')), '[[:space:]]+', ' ', 'g'));
  reference_query text := regexp_replace(translate(term,'٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹','01234567890123456789'),
    '^(ben[[:space:]#-]*)?0*','');
begin
  perform pras_private.require_requester();
  if p_company_id is null or not pras_private.requester_scope(p_company_id,null) then raise exception 'Requester access is required for this company' using errcode='42501'; end if;
  if p_page is null or p_page not between 0 and 100000 or length(term) > 150 or p_for_draft is null then
    raise exception 'Invalid registry search' using errcode = '22023';
  end if;

  return coalesce((
    select jsonb_agg(to_jsonb(q) order by q.number desc) from (
      select b.id, b.beneficiary_no as number, 'BEN-' || b.beneficiary_no as reference,
        b.name, b.beneficiary_type, b.status, b.payment_hold, b.document_expiry, b.version,
        case when not p_for_draft and (b.created_by=auth.uid() or pras_private.admin_state()='ready')
          then jsonb_build_object('phone',b.contact_phone,'alternate',b.alternate_phone,'email',b.contact_email) end as contact,
        b.created_by = auth.uid() and b.status in ('draft', 'returned') as editable,
        case when b.created_by=auth.uid() or pras_private.admin_state()='ready' then b.review_note end as review_note,
        b.document_expiry < (now() at time zone 'Asia/Riyadh')::date as expired
      from pras_private.beneficiaries b
      where b.company_id = p_company_id and b.status<>'removed'
        and (pras_private.admin_state()='ready' or b.created_by=auth.uid() or b.status in ('pending_treasury','pending_finance','approved'))
        and (not p_for_draft or (not b.payment_hold and b.status in ('pending_treasury', 'pending_finance', 'approved')
          and (b.document_expiry is null or b.document_expiry >= (now() at time zone 'Asia/Riyadh')::date)))
        and (term = '' or strpos(lower(regexp_replace(b.name,'[[:space:]]+',' ','g')),term)>0
          or reference_query=b.beneficiary_no::text)
      order by b.beneficiary_no desc
      limit 26 offset 25 * p_page
    ) q
  ), '[]'::jsonb);
end;
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_treasury_limits(p_company uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  result jsonb;
begin
  perform pras_private.require_admin();
  select jsonb_build_object('bank_limit',c.bank_account_limit,'cash_limit',c.cash_box_limit,
    'version',c.treasury_limits_version,'bank_used',usage.bank_used,'cash_used',usage.cash_used, 'accounts', coalesce((
      select jsonb_agg(jsonb_build_object('label',a.label,'type',a.account_type,'status',a.status)
        order by a.account_type,a.label,a.id)
      from pras_private.treasury_accounts a where a.company_id=c.id
    ),'[]'::jsonb))
  into result from pras_private.companies c cross join lateral (
    select count(*) filter (where account_type='bank') as bank_used,
      count(*) filter (where account_type='cash') as cash_used
    from pras_private.treasury_accounts where company_id=c.id and status in ('active','pending_finance')
  )usage where c.id=p_company;
  if not found then raise exception 'Select an existing company' using errcode='22023'; end if;
  return result;
end;
$function$;

create function public.budget_v2_pras_save_scoped_assignment(
  p_id uuid,p_user uuid,p_role uuid,p_company uuid,p_department bigint,p_project bigint,p_grant boolean
)
returns void language plpgsql security definer set search_path='' as $$
begin
  perform pras_private.require_functional_admin();
  if p_grant is true then
    perform public.budget_v2_set_pras_portal_access(p_user,true);
  end if;
  perform public.budget_v2_pras_save_functional_assignment(
    p_id,p_user,p_role,p_company,null,p_department,p_project
  );
end;
$$;

revoke all on function public.budget_v2_pras_save_scoped_assignment(uuid,uuid,uuid,uuid,bigint,bigint,boolean)
  from public,anon;
grant execute on function public.budget_v2_pras_save_scoped_assignment(uuid,uuid,uuid,uuid,bigint,bigint,boolean)
  to authenticated;
