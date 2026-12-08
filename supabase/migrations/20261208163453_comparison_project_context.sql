-- Comparison header context only. This endpoint does not return supplier,
-- quotation, attachment or price data, including to technical reviewers.
create function public.budget_v2_pricing_comparison_project_context(p_comparison_id bigint)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $project_context$
declare
 actor uuid:=auth.uid();
 result jsonb;
begin
 if actor is null or not exists (
  select 1 from budget_v2.members m where m.user_id=actor and m.active
 ) then
  raise exception 'Comparison context is unavailable' using errcode='42501';
 end if;

 select jsonb_strip_nulls(jsonb_build_object(
  'project',p.name,'project_code',nullif(btrim(coalesce(to_jsonb(p)->>'project_code',to_jsonb(p)->>'code')),''),
  'customer',cu.name,'department',d.name,
  'client_request',coalesce(nullif(btrim(o.order_number),''),o.code)
 )) into result
 from budget_v2.pricing_comparisons c
 left join budget_v2.projects p on p.id=c.project_id
 left join budget_v2.customers cu on cu.id=c.customer_id
 left join budget_v2.departments d on d.id=c.department_id
 left join budget_v2.orders o on o.id=c.target_order_id
 where c.id=p_comparison_id
 and (
  budget_v2.pricing_workflow_supervisor(actor)
  or (
   exists (select 1 from budget_v2.pricing_members pm where pm.user_id=actor and pm.active)
   and (c.created_by=actor or (
    exists (select 1 from budget_v2.pricing_members pm where pm.user_id=actor and pm.active and pm.can_read)
    and budget_v2.can_access_pricing_department(c.department_id,'read')
   ))
  )
  or exists (
   select 1 from budget_v2.pricing_line_routes r
   where r.comparison_id=c.id and r.stage in ('project','purchasing','finance','issue','creator')
     and budget_v2.pricing_line_can_act(actor,r.item_id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor)
  )
  or (
   c.status in ('submitted','pending_approval')
   and budget_v2.pricing_project_manager_eligible(actor)
   and budget_v2.project_manager_assigned_order(actor,c.target_order_id,c.project_id)
  )
 );
 if result is null then raise exception 'Comparison context is unavailable' using errcode='42501'; end if;
 return result;
end;
$project_context$;
revoke all on function public.budget_v2_pricing_comparison_project_context(bigint) from public,anon;
grant execute on function public.budget_v2_pricing_comparison_project_context(bigint) to authenticated;
