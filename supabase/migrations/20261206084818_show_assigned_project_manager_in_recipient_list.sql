CREATE OR REPLACE FUNCTION public.budget_v2_pricing_line_dispatch_details(p_comparison_id bigint)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select jsonb_build_object('destinations',options.destinations,
  'project_assignment_status',case
   when o.project_manager_id is null then 'unassigned'
   when budget_v2.pricing_initial_recipient(c,'project',o.project_manager_id,auth.uid()) then 'ready'
   else 'ineligible' end,
  'project_managers',case when options.destinations ? 'project' then coalesce((
   select jsonb_agg(m.display_name order by m.display_name,m.user_id)
   from budget_v2.members m
   where budget_v2.project_manager_assigned_order(m.user_id,c.target_order_id,c.project_id)
     and budget_v2.pricing_initial_recipient(c,'project',m.user_id,auth.uid())
  ),'[]'::jsonb) else '[]'::jsonb end,
  'recipients',coalesce((
  select jsonb_agg(jsonb_build_object('role',stage.value,'id',m.user_id,'name',m.display_name)
                   order by stage.value,m.display_name,m.user_id)
  from jsonb_array_elements_text(options.destinations) stage(value)
  join budget_v2.members m on budget_v2.pricing_initial_recipient(c,stage.value,m.user_id,auth.uid())
   and (stage.value<>'project' or m.user_id=o.project_manager_id)
 ),'[]'::jsonb))
 from budget_v2.pricing_comparisons c
 join budget_v2.orders o on o.id=c.target_order_id and o.project_id=c.project_id
 cross join lateral (select public.budget_v2_pricing_line_dispatch_options(c.id) destinations) options
 where c.id=p_comparison_id and c.status in ('draft','returned') and c.target_order_id is not null
  and budget_v2.pricing_line_role(auth.uid(),'creator',c.project_id,c.department_id,c.created_by)
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_line_next_recipients(p_item_id bigint, p_version integer)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select coalesce(jsonb_agg(jsonb_build_object('id',m.user_id,'name',m.display_name) order by m.display_name,m.user_id),'[]')
 from budget_v2.pricing_line_routes r
 join budget_v2.pricing_comparisons c on c.id=r.comparison_id
 cross join lateral (select case r.stage when 'creator' then r.resume_stage when 'project' then 'purchasing'
   when 'purchasing' then 'finance' when 'finance' then 'issue' end stage) destination
 join budget_v2.members m on budget_v2.pricing_next_recipient(c,r,destination.stage,m.user_id,auth.uid())
 where r.item_id=p_item_id and r.position_version=p_version and c.status='line_workflow'
  and destination.stage in ('project','purchasing','finance','issue')
  and (destination.stage<>'project' or budget_v2.project_manager_assigned_order(m.user_id,c.target_order_id,c.project_id))
  and budget_v2.pricing_line_can_act(auth.uid(),r.item_id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor)
$function$;
