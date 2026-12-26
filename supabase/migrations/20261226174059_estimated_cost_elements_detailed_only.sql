begin;
create function project_budget_live.guard_detailed_estimated_costs() returns trigger language plpgsql set search_path='' as $$
declare item record; prior jsonb; summary jsonb; r jsonb;
begin
 if tg_op='UPDATE' and new.document#>'{data,plan}' is not distinct from old.document#>'{data,plan}' then return new;end if;
 for item in select key,value from jsonb_each(coalesce(new.document#>'{data,plan}','{}'::jsonb)) where key<>'billing' and jsonb_typeof(value)='array' loop
  prior:=case when tg_op='UPDATE' then coalesce(old.document#>array['data','plan',item.key],'[]'::jsonb) else '[]'::jsonb end;
  for summary in select distinct value from jsonb_array_elements(item.value) where value->>'mode' is distinct from 'Detailed' loop
   if (select count(*) from jsonb_array_elements(item.value) x where x.value=summary) > (select count(*) from jsonb_array_elements(prior) x where x.value=summary) then
    raise exception 'Estimated cost elements require detailed entry. New monthly and weekly summary rows are not permitted.' using errcode='22023';
   end if;
  end loop;
 end loop;
 return new;
end $$;
revoke all on function project_budget_live.guard_detailed_estimated_costs() from public,anon,authenticated,service_role;
create trigger guard_detailed_estimated_costs before insert or update of document on project_budget_live.budgets for each row execute function project_budget_live.guard_detailed_estimated_costs();
commit;
