create or replace function public.budget_v2_pricing_comparison_history(p_comparison_id bigint)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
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
$$;

revoke all on function public.budget_v2_pricing_comparison_history(bigint) from public, anon;
grant execute on function public.budget_v2_pricing_comparison_history(bigint) to authenticated;
