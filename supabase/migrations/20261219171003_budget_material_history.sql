-- Budget-only read access to aggregate material price history.
create function public.project_budget_material_history(
 p_order bigint,p_department bigint,p_query text,p_unit text default null,p_currency text default null
) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
 company uuid; home_department bigint; owner_department bigint; deps bigint[];
 needle text:=lower(btrim(coalesce(p_query,'')));
 unit_filter text:=nullif(regexp_replace(lower(btrim(coalesce(p_unit,''))),'[[:space:]]+',' ','g'),'');
 currency_filter text:=nullif(upper(btrim(coalesce(p_currency,''))),'');
begin
 perform project_budget_live.workflow_actor_session();
 select h.company_id,h.shared_department_id into company,home_department
 from workspace_org_private.employee_home_org h where h.user_id=auth.uid();
 select coalesce(o.primary_department_id,p.department_id) into owner_department
 from budget_v2.orders o join budget_v2.projects p on p.id=o.project_id
 join budget_v2.departments d on d.id=coalesce(o.primary_department_id,p.department_id)
 where o.id=p_order and nullif(btrim(o.order_number),'') is not null;
 deps:=project_budget_live.shared_depts(p_order);
 if company is null or home_department is null or p_department is distinct from home_department
    or owner_department is distinct from home_department or not coalesce(home_department=any(deps),false)
    or not project_budget_live.workflow_role_allowed(company,home_department,'entry','add')
    or not project_budget_live.workflow_allowed_for_all(company,deps,'entry','add')
    or exists(select 1 from unnest(deps) x(dept) where
      (select count(*) from workspace_org_private.company_departments l where l.shared_department_id=x.dept)<>1
      or not exists(select 1 from workspace_org_private.company_departments l where l.shared_department_id=x.dept and l.company_id=company))
 then raise exception 'Budget initiation access is required for this purchase request' using errcode='42501'; end if;
 if char_length(needle) not between 2 and 120 or char_length(coalesce(unit_filter,''))>50
      or (currency_filter is not null and currency_filter !~ '^[A-Z]{3}$') then
   raise exception 'Enter a material code or at least two characters, and valid optional unit/currency' using errcode='22023';
 end if;
 if unit_filter in ('pc','pcs','piece','pieces','piece (pc)') then unit_filter:='piece'; end if;
 return (with materials as (
   select m.id,m.item_code,m.description from budget_v2.pricing_item_master m
   where strpos(lower(m.item_code),needle)>0 or strpos(lower(m.description),needle)>0
   order by (lower(m.item_code)=needle) desc,m.item_code,m.id limit 20
 ), normalized as (
   select h.item_id,h.unit_price,h.quantity,upper(btrim(h.currency)) currency,
          nullif(regexp_replace(lower(btrim(h.unit)),'[[:space:]]+',' ','g'),'') u
   from budget_v2.pricing_historical_purchases h join materials m on m.id=h.item_id
   where h.department_id=p_department and h.quantity>0 and h.unit_price>0
     and h.quantity<'Infinity'::numeric and h.unit_price<'Infinity'::numeric
 ), keyed as (
   select item_id,unit_price,quantity,currency,case when u in ('pc','pcs','piece','pieces','piece (pc)') then 'piece' else u end unit
   from normalized where u is not null and currency ~ '^[A-Z]{3}$'
 ), rates as (
   select item_id,unit,currency,round(sum(unit_price*quantity)/sum(quantity),6) weighted_average,
          round(min(unit_price),6) lowest
   from keyed where (unit_filter is null or unit=unit_filter) and (currency_filter is null or currency=currency_filter)
   group by item_id,unit,currency
 )
 select coalesce(jsonb_agg(jsonb_build_object('id',m.id,'code',m.item_code,'description',m.description,
   'rates',coalesce((select jsonb_agg(jsonb_build_object('unit',r.unit,'currency',r.currency,
    'weighted_average',r.weighted_average::text,'lowest',r.lowest::text) order by r.unit,r.currency) from rates r where r.item_id=m.id),'[]'))
   order by (lower(m.item_code)=needle) desc,m.item_code,m.id),'[]') from materials m);
end;
$$;
revoke all on function public.project_budget_material_history(bigint,bigint,text,text,text) from public,anon,authenticated;
grant execute on function public.project_budget_material_history(bigint,bigint,text,text,text) to authenticated;
