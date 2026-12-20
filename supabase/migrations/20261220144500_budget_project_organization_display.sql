-- Display authoritative company and department on the existing scoped master requests.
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
 'company',case when can_start or can_edit then (select c.name from pras_private.companies c where c.id=co) end,
 'revisable_projects',case when can_edit then (select coalesce(jsonb_agg(jsonb_build_object('id',p.id,'name',p.name,'start_date',p.start_date,'end_date',p.end_date) order by p.name),'[]') from budget_v2.projects p where p.department_id=dept and exists(select from budget_v2.department_customers m where m.customer_id=p.customer_id and m.department_id=dept) and not exists(select from budget_v2.orders o where o.project_id=p.id)) else '[]'::jsonb end,
 'revisable_cprs',case when can_edit then (select coalesce(jsonb_agg(jsonb_build_object('id',o.id,'name',o.order_number,'start_date',o.start_date,'end_date',o.end_date) order by o.order_number),'[]') from budget_v2.orders o where o.primary_department_id=dept and exists(select from budget_v2.department_customers m where m.customer_id=o.customer_id and m.department_id=dept) and not exists(select from project_budget_live.budgets q where q.source_order_id=o.id)) else '[]'::jsonb end,
 'customers',case when can_start then (select coalesce(jsonb_agg(jsonb_build_object('id',c.id,'name',c.name) order by c.name),'[]') from budget_v2.customers c where exists(select from budget_v2.department_customers m where m.customer_id=c.id and m.department_id=dept)) else '[]'::jsonb end,
 'projects',case when can_start then (select coalesce(jsonb_agg(jsonb_build_object('id',p.id,'name',p.name,'customer_id',p.customer_id,'billing_type',p.billing_type,'start_date',p.start_date,'end_date',p.end_date) order by p.name,p.id),'[]') from budget_v2.projects p where p.department_id=dept and exists(select from budget_v2.department_customers m where m.customer_id=p.customer_id and m.department_id=dept)) else '[]'::jsonb end,
 'requests',(select coalesce(jsonb_agg(to_jsonb(x)-'expected_snapshot' order by x.created_at desc),'[]') from (
 select r.*, (select c.name from pras_private.companies c where c.id=r.company_id) as company_name,
  (select d.name from budget_v2.departments d where d.id=r.department_id) as department_name,
  (r.state='returned' and r.created_by=actor and co=r.company_id and dept=r.department_id) as can_resubmit,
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
