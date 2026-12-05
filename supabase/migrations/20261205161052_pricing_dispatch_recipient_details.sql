create or replace function public.budget_v2_pricing_line_dispatch_details(p_comparison_id bigint)
returns jsonb
language sql stable security definer
set search_path = ''
as $function$
 select jsonb_build_object(
  'destinations', options.destinations,
  'project_managers', case when options.destinations ? 'project' then (
   select coalesce(jsonb_agg(coalesce(nullif(btrim(m.display_name), ''), 'Project Manager') order by m.display_name, m.user_id), '[]'::jsonb)
   from budget_v2.pricing_project_managers a
   join budget_v2.members m on m.user_id = a.user_id
   where a.project_id = c.project_id
    and budget_v2.pricing_line_role(m.user_id, 'project', c.project_id, c.department_id, c.created_by)
  ) else '[]'::jsonb end
 )
 from budget_v2.pricing_comparisons c
 cross join lateral (select public.budget_v2_pricing_line_dispatch_options(c.id) destinations) options
 where c.id = p_comparison_id
  and c.status in ('draft', 'returned')
  and c.target_order_id is not null
  and budget_v2.pricing_line_role(auth.uid(), 'creator', c.project_id, c.department_id, c.created_by);
$function$;

revoke all on function public.budget_v2_pricing_line_dispatch_details(bigint) from public, anon;
grant execute on function public.budget_v2_pricing_line_dispatch_details(bigint) to authenticated;
