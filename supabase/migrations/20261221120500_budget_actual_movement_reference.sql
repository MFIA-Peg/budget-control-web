-- ERP movement type + number identify a document, not an individual cost row.
-- An exact duplicate selected in review receives a separate internal review ID, never an invented ERP line ID.
create function project_budget_live.valid_movement_review(r jsonb)
returns boolean language sql immutable set search_path='' as $$
 select coalesce(r->'movementReviewed'='true'::jsonb and jsonb_typeof(r->'duplicateReviewId')='string'
 and r->>'duplicateReviewId' ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',false)
$$;
revoke all on function project_budget_live.valid_movement_review(jsonb) from public,anon,authenticated;
create or replace function project_budget_live.detail_key(l text,k text,r jsonb,a numeric)
returns text language sql immutable set search_path='' as $$
 select (jsonb_build_array(l,project_budget_live.norm(case l when 'actual' then r->>'source' else r->>'lineRef' end),
 coalesce(nullif(r->>'date',''),r->>'start'),project_budget_live.norm(coalesce(r->>'item',r->>'job')),k,round(a,2))
 || case when l='actual' and project_budget_live.norm(r->>'movementType')<>'' then jsonb_build_array(project_budget_live.norm(r->>'movementType')) else '[]'::jsonb end
 || case when l='actual' and project_budget_live.valid_movement_review(r) then jsonb_build_array(jsonb_build_object('reviewed',r->>'duplicateReviewId')) else '[]'::jsonb end)::text
$$;
create or replace function project_budget_live.replace_keys(p_id uuid,doc jsonb)
returns void language plpgsql set search_path='' as $$
declare l text; k text; r jsonb; rows jsonb; amount numeric; key_value text; base_key text; legacy_key text; independent boolean;
begin
 select (b.reference_project_id is not null) into independent from project_budget_live.budgets b where b.id=p_id;
 if exists(select 1 from jsonb_each(doc->'data'->'actual') g cross join lateral jsonb_array_elements(case when g.key='billing' then '[]'::jsonb else g.value end) a(row)
   where a.row?'movementType' and (jsonb_typeof(a.row->'movementType') is distinct from 'string' or project_budget_live.norm(a.row->>'movementType')='' or length(a.row->>'movementType')>300))
 then raise exception 'Enter a valid Movement Type' using errcode='22023';end if;
 if exists(select 1 from jsonb_each(doc->'data'->'actual') g cross join lateral jsonb_array_elements(case when g.key='billing' then '[]'::jsonb else g.value end) a(row)
   where a.row?'duplicateReviewId' and not project_budget_live.valid_movement_review(a.row))
 then raise exception 'An additional matching movement must be explicitly accepted during duplicate review' using errcode='22023';end if;
 if exists(select 1 from jsonb_each(doc->'data'->'actual') g cross join lateral jsonb_array_elements(case when g.key='billing' then '[]'::jsonb else g.value end) a(row)
   where project_budget_live.valid_movement_review(a.row) group by a.row->>'duplicateReviewId' having count(*)>1)
 then raise exception 'The movement review ID cannot be reused' using errcode='23505';end if;
 -- Same item and same ERP movement but changed amount is a correction, not an additional line.
 -- Different equal-value items remain valid when explicitly selected; exact repeats need distinct review IDs.
 if exists(
   select 1 from jsonb_each(doc->'data'->'actual') g
   cross join lateral jsonb_array_elements(case when g.key='billing' then '[]'::jsonb else g.value end) a(row)
   where a.row->>'mode'='Detailed' and project_budget_live.norm(a.row->>'source')<>''
   group by g.key,project_budget_live.norm(a.row->>'source'),coalesce(nullif(a.row->>'date',''),a.row->>'start'),project_budget_live.norm(coalesce(a.row->>'item',a.row->>'job'))
   having bool_or(project_budget_live.norm(a.row->>'movementType')='') and count(distinct project_budget_live.norm(a.row->>'movementType'))>1
 ) or exists(
   select 1 from jsonb_each(doc->'data'->'actual') g
   cross join lateral jsonb_array_elements(case when g.key='billing' then '[]'::jsonb else g.value end) a(row)
   where a.row->>'mode'='Detailed' and project_budget_live.norm(a.row->>'source')<>''
   group by g.key,project_budget_live.norm(a.row->>'source'),coalesce(nullif(a.row->>'date',''),a.row->>'start'),project_budget_live.norm(coalesce(a.row->>'item',a.row->>'job')),project_budget_live.norm(a.row->>'movementType')
   having count(distinct project_budget_live.amount(g.key,a.row))>1
 ) then raise exception 'Movement number, type, date, description and category match another cost with a changed amount or missing type. Correct the saved line instead.' using errcode='23505';end if;

 -- Serialize actual key replacement across budgets to preserve legacy exact duplicate safeguards
 -- even when one file uses a movement type. The original unique detail_keys constraint remains.
 if exists(select from jsonb_each(doc->'data'->'actual') g where g.key<>'billing' and jsonb_array_length(g.value)>0)
 then perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('project-budget-actual-movement-keys',0));end if;
 delete from project_budget_live.detail_keys where budget_id=p_id;
 for l in select unnest(array['plan','actual']) loop
  for k,rows in select key,value from jsonb_each(doc->'data'->l) where key<>'billing' loop
   for r in select value from jsonb_array_elements(rows) where value->>'mode'='Detailed' loop
    if project_budget_live.norm(case l when 'actual' then r->>'source' else r->>'lineRef' end)<>'' then
     amount:=project_budget_live.amount(k,r);
     key_value:=project_budget_live.detail_key(l,k,r,amount);
     if l='actual' then
      base_key:=project_budget_live.detail_key(l,k,r-'duplicateReviewId',amount);
      legacy_key:=project_budget_live.detail_key(l,k,r-array['movementType','duplicateReviewId'],amount);
      -- Explicit review permits additional rows only within the same budget. Do not introduce
      -- an identical cost in another budget, whether it was typed, untyped or reviewed there.
      if exists(select from project_budget_live.detail_keys d where d.budget_id<>p_id and (
       d.key=base_key or d.key=legacy_key
       or starts_with(d.key,left(base_key,length(base_key)-1)||', {"reviewed":')
       or starts_with(d.key,left(legacy_key,length(legacy_key)-1)||', {"reviewed":')
       or (base_key=legacy_key and starts_with(d.key,left(legacy_key,length(legacy_key)-1)||',')))) then
       raise exception 'This exact movement is already recorded in another budget' using errcode='23505';
      end if;
     end if;
     if independent and l='plan' then key_value:=p_id::text||':'||key_value;end if;
     insert into project_budget_live.detail_keys values(p_id,key_value);
    end if;
   end loop;
  end loop;
 end loop;
exception when unique_violation then
 raise exception 'Duplicate or conflicting movement: check movement type, movement number, date, description, category and amount. Accept matching incoming rows explicitly in Excel review or correct the existing actual cost.' using errcode='23505';
end $$;
