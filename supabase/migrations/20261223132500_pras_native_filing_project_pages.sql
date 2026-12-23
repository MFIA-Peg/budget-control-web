-- Bound creator filing projects without relaxing the native origin/destination
-- checks or changing draft, returned, cash, or payroll writers.
begin;
create function pras_private.native_filing_project_directory_scope(p_company uuid,p_origin bigint,p_action text)
returns boolean language plpgsql stable set search_path='' as $$
begin
  perform budget_v2.require_operations_identity();
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then
    raise exception 'Verified Payments access is required' using errcode='42501';
  end if;
  if p_action is distinct from 'add' and p_action is distinct from 'edit' then
    raise exception 'Invalid filing action' using errcode='22023';
  end if;
  if not pras_private.may_file_department_payment_strict(p_company,p_origin,p_origin,null,p_action) then
    return null;
  end if;
  return exists(
    select from budget_v2.members m
    join workspace_org_private.pricing_effective_assignments a on a.member=m.user_id
    join workspace_org_private.pricing_assignment_grants g on g.member=a.member and g.company_id=a.company_id
      and g.shared_department_id=a.department_id and g.role_code=a.role_code and g.permission_code=a.permission_code
    where m.user_id=auth.uid() and m.active and not m.system_admin and not coalesce(m.finance_admin,false)
      and m.removed_at is null and a.company_id=p_company and a.role_code='entry' and a.permission_code='add'
  );
end;
$$;
revoke all on function pras_private.native_filing_project_directory_scope(uuid,bigint,text) from public,anon,authenticated;

create function public.budget_v2_pras_native_filing_departments_page(p_company uuid,p_origin bigint,p_action text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare cross_department boolean;
begin
  cross_department:=pras_private.native_filing_project_directory_scope(p_company,p_origin,p_action);
  if cross_department is null then return '[]'::jsonb; end if;
  return (
    with delegations as materialized (
      select g.charged_department_id,g.project_id from pras_private.payment_filing_delegations g
      where g.member=auth.uid() and g.company_id=p_company and g.origin_department_id=p_origin
    ), choices as (
      select t.department_id,d.name,
        (t.department_id=p_origin or cross_department or exists(
          select from delegations g where g.charged_department_id=t.department_id and g.project_id is null)) can_operating,
        exists(select from pras_private.payment_company_projects x join pras_private.projects p on p.id=x.project_id
          where x.company_id=t.company_id and x.department_id=t.department_id and p.status in ('planned','active')
            and (t.department_id=p_origin or cross_department or exists(
              select from delegations g where g.charged_department_id=t.department_id and g.project_id=x.project_id))) has_projects
      from pras_private.payment_company_departments t join pras_private.departments d on d.id=t.department_id
      where t.company_id=p_company and t.active
    )
    select coalesce(jsonb_agg(jsonb_build_object('department_id',q.department_id::text,'department_name',q.name,
      'can_file_without_project',q.can_operating,'has_projects',q.has_projects) order by q.name,q.department_id),'[]'::jsonb)
    from choices q where q.can_operating or q.has_projects
  );
end;
$$;

create function public.budget_v2_pras_native_filing_projects_page(
  p_company uuid,p_origin bigint,p_department bigint,p_action text,
  p_search text default null,p_after_name text default null,p_after_id bigint default null,
  p_project_id bigint default null,p_limit integer default 50)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare cross_department boolean; rows jsonb; term text:=lower(btrim(coalesce(p_search,'')));
begin
  cross_department:=pras_private.native_filing_project_directory_scope(p_company,p_origin,p_action);
  if cross_department is null then return jsonb_build_object('rows','[]'::jsonb,'next',null); end if;
  if p_department is null or p_limit is null or p_limit not between 1 and 50 or length(term)>150
    or (p_after_name is null)<>(p_after_id is null) or coalesce(p_after_id,1)<=0 or coalesce(p_project_id,1)<=0
    or (p_project_id is not null and (p_after_id is not null or term<>'')) then
    raise exception 'Invalid native filing project page' using errcode='22023';
  end if;
  -- Use the original department, active/planned status, and exact delegation
  -- predicate. Department-only delegations do not give project access.
  select coalesce(jsonb_agg(jsonb_build_object('id',q.id::text,'name',q.name) order by q.name,q.id),'[]') into rows
  from (
    select p.id,p.name
    from pras_private.payment_company_departments t
    join pras_private.payment_company_projects x on x.company_id=t.company_id and x.department_id=t.department_id
    join pras_private.projects p on p.id=x.project_id
    where t.company_id=p_company and t.department_id=p_department and t.active and p.status in ('planned','active')
      and (p_project_id is null or p.id=p_project_id)
      and (p_after_id is null or (p.name,p.id)>(p_after_name,p_after_id))
      and (term='' or strpos(lower(p.name),term)>0)
      and (t.department_id=p_origin or cross_department or exists(
        select from pras_private.payment_filing_delegations g
        where g.member=auth.uid() and g.company_id=p_company and g.origin_department_id=p_origin
          and g.charged_department_id=t.department_id and g.project_id=x.project_id))
    order by p.name,p.id limit p_limit+1
  ) q;
  return jsonb_build_object('rows',case when jsonb_array_length(rows)>p_limit then rows-p_limit else rows end,
    'next',case when jsonb_array_length(rows)>p_limit then rows->(p_limit-1) else null end);
end;
$$;
revoke all on function public.budget_v2_pras_native_filing_departments_page(uuid,bigint,text),
  public.budget_v2_pras_native_filing_projects_page(uuid,bigint,bigint,text,text,text,bigint,bigint,integer) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_native_filing_departments_page(uuid,bigint,text),
  public.budget_v2_pras_native_filing_projects_page(uuid,bigint,bigint,text,text,text,bigint,bigint,integer) to authenticated;

-- The old cash-funding directory returns the complete company project catalog
-- even for review-only users and at startup. Keep all other capabilities and lists.
create function public.budget_v2_pras_native_cash_funding_directory_compact()
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare admin boolean;
begin
  select coalesce((select m.system_admin from budget_v2.members m where m.user_id=auth.uid() and m.active and m.removed_at is null),false) into admin;
  if admin then perform budget_v2.require_workspace_system_admin(); else perform pras_private.cash_funding_verified(false); end if;
  return (
    with leaves as materialized (
      select e.company_id,e.department_id,split_part(e.path,'/',4) role_code,split_part(e.path,'/',5) permission_code
      from pras_private.central_effective e where not admin and e.member=auth.uid() and e.portal='pras'
    ), caps as materialized (
      select company_id,
        bool_or(role_code='bank' and permission_code='upload') bank_create,
        bool_or(role_code='bank' and permission_code in ('upload','proof')) bank,
        bool_or(role_code='finance' and permission_code='approve') finance,
        bool_or(role_code='cash' and permission_code='add') cash,
        bool_or(role_code='accounting' and permission_code='post') accounting,
        bool_or(role_code='treasury' and permission_code='add') treasury,
        bool_or(role_code='final' and permission_code='approve') final,
        bool_or(role_code in ('manager','project') and permission_code='review') manager
      from leaves group by company_id
    ), base as materialized (
      select c.*,not admin and pras_private.master_company_scope(auth.uid(),c.id) master,
        coalesce(a.bank_create,false) leaf_bank_create,coalesce(a.bank,false) leaf_bank,
        coalesce(a.finance,false) leaf_finance,coalesce(a.cash,false) leaf_cash,
        coalesce(a.accounting,false) leaf_accounting,coalesce(a.treasury,false) leaf_treasury,
        coalesce(a.final,false) leaf_final,coalesce(a.manager,false) leaf_manager
      from pras_private.companies c left join caps a on a.company_id=c.id
    ), scoped as materialized (
      select b.id,b.name,not admin and (master or leaf_bank_create) bank_create,
        not admin and (master or leaf_bank) bank,not admin and not master and leaf_finance finance,
        not admin and (master or leaf_cash) cash,not admin and (master or leaf_accounting) accounting,
        not admin and (master or leaf_treasury) treasury,not admin and not master and leaf_final final,
        not admin and leaf_manager manager
      from base b
    )
    select jsonb_build_object('administrator',admin,'companies',coalesce(jsonb_agg(jsonb_build_object(
      'id',c.id,'name',c.name,'can_bank',c.bank,'can_finance',c.finance,'can_cash',c.cash,
      'can_accounting',c.accounting,'can_treasury',c.treasury,'can_admin',admin,'can_final',c.final,
      'can_manager',c.manager,'can_bank_create',c.bank_create,
      'departments',coalesce((select jsonb_agg(jsonb_build_object('id',d.id,'name',d.name) order by d.name)
        from pras_private.payment_company_departments a join pras_private.departments d on d.id=a.department_id
        where a.company_id=c.id and a.active and (c.treasury or exists(select from leaves e
          where e.company_id=c.id and e.department_id=d.id::text and e.role_code='cash' and e.permission_code='add'))),'[]'::jsonb),
      'batches','[]'::jsonb,
      'accounts',coalesce((select jsonb_agg(jsonb_build_object('id',a.id,'label',a.label,'kind',a.account_type,
        'mine',coalesce(h.holder_id=auth.uid(),false),'holder_id',case when admin then h.holder_id end) order by a.label)
        from pras_private.treasury_accounts a left join pras_private.cash_funding_holders h on h.account_id=a.id
        where a.company_id=c.id and (admin and a.account_type='cash' or not admin and a.status='active' and
          ((a.account_type='cash' and h.holder_id is not null) or (a.account_type='bank' and (c.bank or c.cash))))),'[]'::jsonb),
      'holders',case when admin then coalesce((select jsonb_agg(jsonb_build_object('id',m.user_id,'name',coalesce(m.display_name,m.username))
          order by coalesce(m.display_name,m.username)) from budget_v2.members m where m.active and not m.system_admin
          and m.removed_at is null and pras_private.cash_funding_actor_role(m.user_id,c.id,'cash')),'[]'::jsonb) else '[]'::jsonb end,
      'rows','[]'::jsonb
    ) order by c.name,c.id),'[]'::jsonb))
    from scoped c where admin or c.bank or c.finance or c.cash or c.accounting or c.treasury or c.final or c.manager
  );
end;
$$;
create function public.budget_v2_pras_native_cash_funding_projects_page(
  p_company uuid,p_department bigint,p_search text default null,p_after_name text default null,
  p_after_id bigint default null,p_limit integer default 50)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare rows jsonb; term text:=lower(btrim(coalesce(p_search,'')));
begin
  perform budget_v2.require_operations_identity();
  perform pras_private.cash_funding_verified(false);
  if p_company is null or p_department is null or not exists(
    select from pras_private.payment_company_departments a where a.company_id=p_company
      and a.department_id=p_department and a.active and (
        pras_private.cash_funding_actor_role(auth.uid(),p_company,'treasury')
        or exists(select from pras_private.central_effective e where e.member=auth.uid() and e.portal='pras'
          and e.company_id=a.company_id and e.department_id=a.department_id::text
          and split_part(e.path,'/',4)='cash' and split_part(e.path,'/',5)='add')
      )) then
    raise exception 'Select an assigned cash-funding department' using errcode='42501';
  end if;
  if p_limit is null or p_limit not between 1 and 50 or length(term)>150
    or (p_after_name is null)<>(p_after_id is null) or coalesce(p_after_id,1)<=0 then
    raise exception 'Invalid cash-funding project page' using errcode='22023';
  end if;
  select coalesce(jsonb_agg(jsonb_build_object('id',q.id::text,'name',q.name) order by q.name,q.id),'[]') into rows
  from (
    select p.id,p.name from pras_private.payment_company_projects a join pras_private.projects p on p.id=a.project_id
    where a.company_id=p_company and a.department_id=p_department and p.status in ('planned','active')
      and (p_after_id is null or (p.name,p.id)>(p_after_name,p_after_id))
      and (term='' or strpos(lower(p.name),term)>0)
    order by p.name,p.id limit p_limit+1
  ) q;
  return jsonb_build_object('rows',case when jsonb_array_length(rows)>p_limit then rows-p_limit else rows end,
    'next',case when jsonb_array_length(rows)>p_limit then rows->(p_limit-1) else null end);
end;
$$;
revoke all on function public.budget_v2_pras_native_cash_funding_directory_compact(),
  public.budget_v2_pras_native_cash_funding_projects_page(uuid,bigint,text,text,bigint,int) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_native_cash_funding_directory_compact(),
  public.budget_v2_pras_native_cash_funding_projects_page(uuid,bigint,text,text,bigint,int) to authenticated;
commit;
