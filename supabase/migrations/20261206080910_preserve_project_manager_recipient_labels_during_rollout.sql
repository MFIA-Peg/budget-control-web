create or replace function public.budget_v2_pricing_line_dispatch_details(p_comparison_id bigint)
returns jsonb language sql stable security definer set search_path=''
as $$
 select jsonb_build_object('destinations',options.destinations,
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
 ),'[]'::jsonb))
 from budget_v2.pricing_comparisons c
 cross join lateral (select public.budget_v2_pricing_line_dispatch_options(c.id) destinations) options
 where c.id=p_comparison_id and c.status in ('draft','returned') and c.target_order_id is not null
  and budget_v2.pricing_line_role(auth.uid(),'creator',c.project_id,c.department_id,c.created_by)
$$;

