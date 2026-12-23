begin;
-- No grants or write/approval rules change. Authorization is recomputed on
-- every read. Materialize scoped leaves once within each statement, not in a
-- session/global cache. Existing mutation predicates remain the source of truth.

create or replace function workspace_operations_impl.budget_v2_pras_native_filing_choices(p_company uuid,p_origin bigint,p_action text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare cross_department boolean:=false;
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then
    raise exception 'Verified Payments access is required' using errcode='42501';
  end if;
  if p_action is distinct from 'add' and p_action is distinct from 'edit' then
    raise exception 'Invalid filing action' using errcode='22023';
  end if;
  -- Every eligible target required this exact origin creator leaf, independent
  -- of the selected destination. Evaluate it once; the write RPC still checks
  -- the original predicate against the chosen department/project.
  if not pras_private.may_file_department_payment_strict(p_company,p_origin,p_origin,null,p_action) then
    return '[]'::jsonb;
  end if;
  select exists(
    select from budget_v2.members m
    join workspace_org_private.pricing_effective_assignments a on a.member=m.user_id
    join workspace_org_private.pricing_assignment_grants g on g.member=a.member and g.company_id=a.company_id
      and g.shared_department_id=a.department_id and g.role_code=a.role_code and g.permission_code=a.permission_code
    where m.user_id=auth.uid() and m.active and not m.system_admin and not coalesce(m.finance_admin,false)
    and m.removed_at is null and a.company_id=p_company and a.role_code='entry' and a.permission_code='add'
  ) into cross_department;
  return (
    with delegations as materialized (
      select g.charged_department_id,g.project_id from pras_private.payment_filing_delegations g
      where g.member=auth.uid() and g.company_id=p_company and g.origin_department_id=p_origin
    ), choices as (
      select t.department_id,d.name,
        (t.department_id=p_origin or cross_department or exists(
          select from delegations g where g.charged_department_id=t.department_id and g.project_id is null)) can_operating,
        coalesce((select jsonb_agg(jsonb_build_object('id',x.project_id::text,'name',p.name) order by p.name,x.project_id)
          from pras_private.payment_company_projects x join pras_private.projects p on p.id=x.project_id
          where x.company_id=t.company_id and x.department_id=t.department_id and p.status in ('planned','active')
            and (t.department_id=p_origin or cross_department or exists(
              select from delegations g where g.charged_department_id=t.department_id and g.project_id=x.project_id))
        ),'[]'::jsonb) projects
      from pras_private.payment_company_departments t join pras_private.departments d on d.id=t.department_id
      where t.company_id=p_company and t.active
    )
    select coalesce(jsonb_agg(jsonb_build_object('department_id',q.department_id::text,'department_name',q.name,
      'can_file_without_project',q.can_operating,'projects',q.projects) order by q.name,q.department_id),'[]'::jsonb)
    from choices q where q.can_operating or jsonb_array_length(q.projects)>0
  );
end;
$$;

create or replace function workspace_operations_impl.budget_v2_pras_native_filing_origins()
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then
    raise exception 'Verified Payments access is required' using errcode='42501';
  end if;
  return (
   with leaves as materialized (
     select e.company_id,e.department_id,e.path
     from pras_private.central_effective e join budget_v2.members m
       on m.user_id=e.member and m.active and m.removed_at is null
     where e.member=auth.uid() and e.portal='pras'
   ), choices as (
     select a.company_id,c.code company_code,c.name company_name,a.department_id::text,d.name department_name,
       exists(select from leaves e where e.company_id=a.company_id and e.department_id=a.department_id::text
         and e.path=a.company_id::text||'/'||a.department_id::text||'/pras/creator/add') can_add,
       exists(select from leaves e where e.company_id=a.company_id and e.department_id=a.department_id::text
         and e.path=a.company_id::text||'/'||a.department_id::text||'/pras/creator/edit') can_edit
     from pras_private.payment_company_departments a
     join pras_private.companies c on c.id=a.company_id
     join pras_private.departments d on d.id=a.department_id where a.active
   )
   select coalesce(jsonb_agg(to_jsonb(q) order by q.company_name,q.department_name,q.department_id),'[]'::jsonb)
   from choices q where q.can_add or q.can_edit
  );
end;
$$;

-- Consolidate the three navigation-only gates and the native role directory;
-- the legacy beneficiary-review RPC retains its original identity policy.
-- These fields are UI discovery, NOT authority to perform mutations.
create function public.budget_v2_pras_navigation_discovery()
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  perform budget_v2.require_operations_identity();
  if not public.budget_v2_pras_access() then
    return jsonb_build_object('finance_overview',false,'roles','[]'::jsonb,
      'native_operating',jsonb_build_object('state','denied'));
  end if;
  if not pras_private.review_mfa_ok() then
    return jsonb_build_object('finance_overview',false,'roles','[]'::jsonb,
      'native_operating',jsonb_build_object('state','mfa_required'));
  end if;
  return (
    with leaves as materialized (
      select e.member,e.company_id,e.department_id,e.path,
        split_part(e.path,'/',4) role_code,split_part(e.path,'/',5) permission_code
      from pras_private.central_effective e where e.member=auth.uid() and e.portal='pras'
    ), roles as (
      select 'requests' tab where pras_private.requester_scope(null,null) or pras_private.admin_state()='ready'
      union select 'reports'
      union select case role_code when 'finance' then 'initial' when 'accounting' then 'accounting' else 'cash' end
         from pras_private.beneficiary_review_roles where user_id=auth.uid() and role_code in ('finance','treasury','accounting')
      union select 'department' where exists(select from pras_private.payment_line_managers where manager_id=auth.uid())
      union select 'department' where exists(select from pras_private.cash_batches where manager_id=auth.uid() and status='manager' and project_id is null)
      union select 'project' where exists(select from pras_private.project_manager_assignments where user_id=auth.uid())
      union select 'department' where exists(select from pras_private.functional_assignments a
         join pras_private.functional_roles r on r.id=a.role_id where a.user_id=auth.uid() and r.name='Department Manager')
      union select 'project' where exists(select from pras_private.cash_batches where manager_id=auth.uid() and status='manager' and project_id is not null)
      union select case role_code when 'creator' then 'requests' when 'manager' then 'department'
        when 'project' then 'project' when 'treasury' then 'cash' when 'cash' then 'cash'
        when 'finance' then 'initial' when 'accounting' then 'accounting' when 'report' then 'reports' end
      from leaves where permission_code in ('add','edit','review','approve','post','read')
    ), operating as (
       select c.id,(c.code||' · '||c.name) label,x.role,
        jsonb_agg(distinct x.permission order by x.permission) permissions
       from leaves e join budget_v2.members m on m.user_id=e.member and m.active and m.removed_at is null
       join pras_private.payment_company_departments d on d.company_id=e.company_id and d.active
         and d.department_id::text=e.department_id
       join pras_private.companies c on c.id=d.company_id
       join (values ('finance','finance/approve'),('treasury','bank/upload'),('treasury','bank/proof'),
            ('accounting','accounting/post')) x(role,permission)
         on e.path=c.id::text||'/'||d.department_id::text||'/pras/'||x.permission
       group by c.id,c.code,c.name,x.role
    )
    select jsonb_build_object(
      'finance_overview',exists(select from budget_v2.members m where m.user_id=auth.uid() and m.active
        and m.removed_at is null and m.finance_admin) or exists(select from pras_private.beneficiary_review_roles r
        where r.user_id=auth.uid() and r.role_code='finance'),
      'roles',coalesce((select jsonb_agg(tab order by tab) from roles where tab is not null),'[]'::jsonb),
      'native_operating',jsonb_build_object('state','ready','companies',coalesce((
        select jsonb_agg(to_jsonb(q) order by q.label,q.id,q.role) from operating q),'[]'::jsonb)))
  );
end;
$$;
revoke all on function public.budget_v2_pras_navigation_discovery() from public,anon,authenticated;
grant execute on function public.budget_v2_pras_navigation_discovery() to authenticated;

-- Preserve the exact master override in cash_funding_actor_role(): master
-- gets bank/proof/cash/accounting/treasury, never finance/final. Ordinary and
-- Finance Solo leaves are evaluated once, per company. Admin's holder
-- eligibility stays on the original predicate.
create or replace function public.budget_v2_pras_native_cash_funding_directory()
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
      'projects',coalesce((select jsonb_agg(jsonb_build_object('id',p.id,'name',p.name,'department_id',a.department_id) order by p.name)
        from pras_private.payment_company_projects a join pras_private.projects p on p.id=a.project_id
        where a.company_id=c.id and p.status in ('planned','active')),'[]'::jsonb),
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
-- Retain underlying implementation grants. Explicitly prevent accidental public
-- execution of implementation functions in any schema setting.
revoke all on function workspace_operations_impl.budget_v2_pras_native_filing_choices(uuid,bigint,text),
  workspace_operations_impl.budget_v2_pras_native_filing_origins() from public,anon,authenticated;
revoke all on function public.budget_v2_pras_native_cash_funding_directory() from public,anon,authenticated;
grant execute on function public.budget_v2_pras_native_cash_funding_directory() to authenticated;

-- The legacy role-navigation checks used existence predicates but constructed
-- one row per outstanding manager batch. Support those predicates by index.
create index if not exists pras_cash_batches_manager_review_idx on pras_private.cash_batches(manager_id,project_id)
  where status='manager';
notify pgrst,'reload schema';
commit;
