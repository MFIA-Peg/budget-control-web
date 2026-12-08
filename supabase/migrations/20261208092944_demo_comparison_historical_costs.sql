-- Report-only simulated costs for the two catalog items in the active demo package.
CREATE OR REPLACE FUNCTION public.budget_v2_pricing_comparison_history(p_comparison_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
 c budget_v2.pricing_comparisons%rowtype;
 actor uuid := auth.uid();
begin
 select * into c from budget_v2.pricing_comparisons where id=p_comparison_id;
 if not found or actor is null or not (
  (budget_v2.can_access_pricing_department(c.department_id,'read') and exists (
   select 1 from budget_v2.members m join budget_v2.pricing_members pm using(user_id)
   where m.user_id=actor and m.active and pm.active and pm.can_read
  ))
  or (c.status='line_workflow' and exists (
   select 1 from budget_v2.pricing_line_routes r
   where r.comparison_id=c.id and r.stage in ('project','purchasing','finance')
     and budget_v2.pricing_line_can_act(actor,r.item_id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor)
  ))
 ) then
  raise exception 'This comparison is unavailable' using errcode='42501';
 end if;


 -- Simulation only: do not insert into formal purchase history. The existing
 -- authorization above also applies to this path; the live demo batch gates it.
 if exists(select 1 from training_demo.batch b
   where b.order_id=c.target_order_id and b.project_id=c.project_id and b.customer_id=c.customer_id
     and b.department_id=c.department_id and not c.is_preliminary) then
  return coalesce((
   select jsonb_agg(jsonb_build_object(
    'item_code',sample.item_code,'unit_key','piece','purchase_count',2,
    'lowest_unit_price',sample.lowest,'average_unit_price',sample.average,'is_demo',true
   ) order by sample.item_code)
   from (
    select distinct lower(btrim(i.item_code)) item_code,plan.lowest,plan.average
    from training_demo.batch b
    cross join lateral (values (b.item_codes[1],80.00,85.00),(b.item_codes[2],190.00,195.00)) plan(code,lowest,average)
    join budget_v2.pricing_items i on i.comparison_id=c.id and lower(btrim(i.item_code))=lower(btrim(plan.code))
    where b.order_id=c.target_order_id
     and regexp_replace(lower(btrim(i.unit)),'[[:space:]]+',' ','g') in ('pc','pcs','piece','pieces','piece (pc)')
   ) sample
  ),'[]'::jsonb);
 end if;
 return coalesce((
  select jsonb_agg(to_jsonb(result)) from (
   select codes.item_code,keys.unit_key,count(*) purchase_count,
    min(h.unit_price) lowest_unit_price,
    sum(h.unit_price*h.quantity)/nullif(sum(h.quantity),0) average_unit_price
   from (select distinct lower(btrim(i.item_code)) item_code
         from budget_v2.pricing_items i where i.comparison_id=c.id and nullif(btrim(i.item_code),'') is not null) codes
   join budget_v2.pricing_item_master m on lower(btrim(m.item_code))=codes.item_code
   join budget_v2.pricing_historical_purchases h on h.item_id=m.id
   cross join lateral (select regexp_replace(lower(btrim(coalesce(nullif(btrim(h.unit),''),m.unit,''))),'[[:space:]]+',' ','g') unit_text) normalized
   cross join lateral (select case when normalized.unit_text in ('pc','pcs','piece','pieces','piece (pc)')
                      then 'piece' else normalized.unit_text end as unit_key) keys
   where upper(btrim(h.currency))='SAR'
   group by codes.item_code,keys.unit_key
  ) result
 ),'[]'::jsonb);
end;
$function$;
