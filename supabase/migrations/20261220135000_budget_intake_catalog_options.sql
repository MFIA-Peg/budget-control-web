-- Add identifiers to the existing independently authorized Budget selectors.
-- No approval, grants, source records or financial balances change.
create or replace function public.project_budget_master_workspace() returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare co uuid; dept bigint; can_start boolean; can_edit boolean; actor uuid:=auth.uid();
begin
 perform budget_v2.require_operations_identity();perform project_budget_live.workflow_actor_session();
 select company_id,shared_department_id into co,dept from workspace_org_private.employee_home_org where user_id=actor;
 can_start:=project_budget_live.master_scope(co,dept) and project_budget_live.workflow_role_allowed(co,dept,'entry','add') and project_budget_live.workflow_role_allowed(co,dept,'entry','submit');
 can_edit:=project_budget_live.master_scope(co,dept) and project_budget_live.workflow_role_allowed(co,dept,'entry','edit') and project_budget_live.workflow_role_allowed(co,dept,'entry','submit');
 return jsonb_build_object('can_start',can_start,'can_edit',can_edit,
 'department',case when can_start or can_edit then (select name from budget_v2.departments where id=dept) end,
 'department_id',case when can_start or can_edit then dept end,
 'revisable_projects',case when can_edit then (select coalesce(jsonb_agg(jsonb_build_object('id',p.id,'name',p.name,'start_date',p.start_date,'end_date',p.end_date) order by p.name),'[]') from budget_v2.projects p where p.department_id=dept and exists(select from budget_v2.department_customers m where m.customer_id=p.customer_id and m.department_id=dept) and not exists(select from budget_v2.orders o where o.project_id=p.id)) else '[]'::jsonb end,
 'revisable_cprs',case when can_edit then (select coalesce(jsonb_agg(jsonb_build_object('id',o.id,'name',o.order_number,'start_date',o.start_date,'end_date',o.end_date) order by o.order_number),'[]') from budget_v2.orders o where o.primary_department_id=dept and exists(select from budget_v2.department_customers m where m.customer_id=o.customer_id and m.department_id=dept) and not exists(select from project_budget_live.budgets q where q.source_order_id=o.id)) else '[]'::jsonb end,
 'customers',case when can_start then (select coalesce(jsonb_agg(jsonb_build_object('id',c.id,'name',c.name) order by c.name),'[]') from budget_v2.customers c where exists(select from budget_v2.department_customers m where m.customer_id=c.id and m.department_id=dept)) else '[]'::jsonb end,
 'projects',case when can_start then (select coalesce(jsonb_agg(jsonb_build_object('id',p.id,'name',p.name,'customer_id',p.customer_id,'start_date',p.start_date,'end_date',p.end_date) order by p.name,p.id),'[]') from budget_v2.projects p where p.department_id=dept and exists(select from budget_v2.department_customers m where m.customer_id=p.customer_id and m.department_id=dept)) else '[]'::jsonb end,
 'requests',(select coalesce(jsonb_agg(to_jsonb(x)-'expected_snapshot' order by x.created_at desc),'[]') from (
 select r.*, (r.state='returned' and r.created_by=actor and co=r.company_id and dept=r.department_id) as can_resubmit,
  (actor<>r.created_by and r.state='department' and project_budget_live.workflow_role_allowed(r.company_id,r.department_id,'reviewer','review')) as can_review,
  (actor<>r.created_by and actor is distinct from r.department_reviewer and r.state='finance' and project_budget_live.workflow_role_allowed(r.company_id,project_budget_live.workflow_company_department(r.company_id,'finance'),'approver','approve')) as can_approve,
  (actor<>r.created_by and case r.state when 'department' then project_budget_live.workflow_role_allowed(r.company_id,r.department_id,'reviewer','return')
     when 'finance' then actor is distinct from r.department_reviewer and project_budget_live.workflow_role_allowed(r.company_id,project_budget_live.workflow_company_department(r.company_id,'finance'),'approver','return') else false end) as can_return
 from project_budget_live.master_requests r where project_budget_live.master_scope(r.company_id,r.department_id) and
 ((r.created_by=actor and co=r.company_id and dept=r.department_id and project_budget_live.workflow_role_allowed(r.company_id,r.department_id,'entry','submit'))
  or (r.state='department' and (project_budget_live.workflow_role_allowed(r.company_id,r.department_id,'reviewer','review') or project_budget_live.workflow_role_allowed(r.company_id,r.department_id,'reviewer','return')))
  or (r.state='finance' and (project_budget_live.workflow_role_allowed(r.company_id,project_budget_live.workflow_company_department(r.company_id,'finance'),'approver','approve') or project_budget_live.workflow_role_allowed(r.company_id,project_budget_live.workflow_company_department(r.company_id,'finance'),'approver','return'))))
 order by r.created_at desc limit 100) x));
end;
$$;

-- Return the persistent department ID with already-authorized CPR options.
CREATE OR REPLACE FUNCTION workspace_operations_impl.project_budget_catalog()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare depts jsonb; orders jsonb; caps jsonb; co_id uuid; home_department bigint;
begin
 perform project_budget_live.workflow_actor_session();
 select h.company_id,h.shared_department_id into co_id,home_department
 from workspace_org_private.employee_home_org h where h.user_id=auth.uid();
 caps:=coalesce(public.budget_v2_access(),'{}'::jsonb)||jsonb_build_object('can_view',true,'can_input',
   project_budget_live.workflow_role_allowed(co_id,home_department,'entry','add'));
 select coalesce(jsonb_agg(jsonb_build_object('name',d.name) order by d.name),'[]'::jsonb) into depts
 from budget_v2.departments d
 where project_budget_live.workflow_role_allowed(co_id,d.id,'entry','add') or project_budget_live.workflow_role_allowed(co_id,d.id,'entry','edit');
 select coalesce(jsonb_agg(to_jsonb(x) order by x.po),'[]'::jsonb) into orders from (
  select o.id,o.order_number po,coalesce(c.name,'') customer,p.name project,d.name department,d.id department_id,
  p.id project_id,c.id customer_id,o.code erp_code,
  to_char(o.start_date,'YYYY-MM-DD') project_start,to_char(o.end_date,'YYYY-MM-DD') project_end
  from budget_v2.orders o join budget_v2.projects p on p.id=o.project_id
  join budget_v2.departments d on d.id=coalesce(o.primary_department_id,p.department_id)
  left join budget_v2.customers c on c.id=coalesce(o.customer_id,p.customer_id)
  where d.id=home_department and nullif(btrim(o.order_number),'') is not null
   and (select count(*) from workspace_org_private.company_departments l where l.shared_department_id=d.id)=1
   and project_budget_live.workflow_allowed_for_all(co_id,project_budget_live.shared_depts(o.id),'entry','add')
 ) x;
 return jsonb_build_object('access',caps,'departments',depts,'orders',orders);
end
$function$
;
