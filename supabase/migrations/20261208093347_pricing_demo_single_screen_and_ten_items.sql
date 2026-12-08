-- Demo-only expansion. Do not touch real records or change workflow permissions.
CREATE FUNCTION training_demo.low_at(pos int) RETURNS numeric LANGUAGE sql IMMUTABLE SET search_path='' AS $$
 SELECT (ARRAY[80,190,37,52,118,285,64,410,28,142]::numeric[])[pos]
$$;
REVOKE ALL ON FUNCTION training_demo.low_at(int) FROM PUBLIC,anon,authenticated;

CREATE FUNCTION training_demo.expand_to_ten(b training_demo.batch)
RETURNS void LANGUAGE plpgsql SET search_path='' AS $sim$
DECLARE po budget_v2.orders; c budget_v2.pricing_comparisons; sample_items bigint[]:=b.item_ids;
 codes text[]:=b.item_codes; item_id_new bigint; cat_id bigint; item_name text; item_code_new text;
 cs record; j int; dest text; recipient uuid;
 names text[]:=ARRAY['CPVC Pipe, 2 in','Stainless Steel Flange, 2 in','CPVC Elbow, 2 in','Pipe Coupling, 2 in',
 'Stainless Steel Reducer','Isolation Valve','Pressure Gauge','Pump Base Plate','Flange Gasket','Mounting Bracket'];
BEGIN
 SELECT * INTO po FROM budget_v2.orders WHERE id=b.order_id AND project_id=b.project_id AND customer_id=b.customer_id
   AND primary_department_id=b.department_id AND order_number LIKE 'DEMO-%' FOR UPDATE;
 IF NOT FOUND OR cardinality(codes) NOT IN (2,10) THEN RETURN; END IF;
 IF cardinality(codes)=2 THEN
  FOR j IN 3..10 LOOP
   item_name:=po.code||' · '||names[j];item_code_new:=po.code||'-I'||j;
   INSERT INTO budget_v2.pricing_item_master(item_code,description,unit,created_by,updated_by)
    VALUES(item_code_new,item_name,'Piece (PC)',b.created_by,b.created_by) RETURNING id INTO cat_id;
   codes:=array_append(codes,item_code_new);sample_items:=array_append(sample_items,cat_id);
  END LOOP;
  UPDATE training_demo.batch SET item_codes=codes,item_ids=sample_items WHERE token=b.token;
 END IF;
 FOR c IN SELECT * FROM budget_v2.pricing_comparisons q
  WHERE q.target_order_id=b.order_id AND q.project_id=b.project_id AND q.customer_id=b.customer_id
   AND q.department_id=b.department_id AND NOT q.is_preliminary
   AND (q.id=b.seed_comparison OR q.title=po.code||' · Technical review exercise')
  ORDER BY id FOR UPDATE
 LOOP
  -- Never rewrite decisions or restart progressed lines. If review has begun, leave the shared comparison alone.
  IF (SELECT count(*) FROM budget_v2.pricing_items i WHERE i.comparison_id=c.id)<>2
   OR (SELECT count(*) FROM budget_v2.pricing_comparison_suppliers s WHERE s.comparison_id=c.id AND s.supplier_id=ANY(b.supplier_ids))<>2 THEN CONTINUE; END IF;
  recipient:=NULL;dest:=NULL;
  IF c.status='line_workflow' THEN
   SELECT r.stage,r.recipient_id INTO dest,recipient FROM budget_v2.pricing_line_routes r WHERE r.comparison_id=c.id ORDER BY r.item_id LIMIT 1;
   IF dest NOT IN ('project','purchasing') OR recipient IS NULL OR
    (SELECT count(*) FROM budget_v2.pricing_line_routes r WHERE r.comparison_id=c.id)<>2 OR EXISTS(
    SELECT 1 FROM budget_v2.pricing_line_routes r WHERE r.comparison_id=c.id
    AND (r.stage IS DISTINCT FROM dest OR r.recipient_id IS DISTINCT FROM recipient OR r.position_version<>1 OR EXISTS(
     SELECT 1 FROM budget_v2.pricing_line_route_events e WHERE e.item_id=r.item_id AND e.action<>'sent'
    ))) THEN CONTINUE; END IF;
  ELSIF c.status<>'draft' THEN CONTINUE; END IF;
  FOR j IN 3..10 LOOP
   INSERT INTO budget_v2.pricing_items(comparison_id,line_no,description,quantity,unit,item_code,target_department_id)
    VALUES(c.id,j,po.code||' · '||names[j],10+j*3,'Piece (PC)',codes[j],b.department_id) RETURNING id INTO item_id_new;
   FOR cs IN SELECT id,sort_order FROM budget_v2.pricing_comparison_suppliers s WHERE s.comparison_id=c.id AND s.supplier_id=ANY(b.supplier_ids) LOOP
    INSERT INTO budget_v2.pricing_offers(comparison_id,item_id,comparison_supplier_id,gross_unit_price_sar,created_by,price_note)
     VALUES(c.id,item_id_new,cs.id,round(training_demo.low_at(j)*(1+(case when mod(j+cs.sort_order,2)=0 then 0.12 else 0.22 end)),2),b.created_by,'Training quote');
   END LOOP;
   IF dest IS NOT NULL THEN
    INSERT INTO budget_v2.pricing_line_routes(item_id,comparison_id,stage,recipient_id) VALUES(item_id_new,c.id,dest,recipient);
    INSERT INTO budget_v2.pricing_line_route_events(item_id,actor_id,action,to_stage,comment,event_data)
     VALUES(item_id_new,b.created_by,'sent',dest,'Added as part of the demo-only training exercise',jsonb_build_object('recipient_id',recipient,'demo_seed',true));
   END IF;
  END LOOP;
 END LOOP;
END $sim$;
REVOKE ALL ON FUNCTION training_demo.expand_to_ten(training_demo.batch) FROM PUBLIC,anon,authenticated;

CREATE FUNCTION training_demo.expand_after_create() RETURNS trigger LANGUAGE plpgsql SET search_path='' AS $sim$
BEGIN
 PERFORM training_demo.expand_to_ten(NEW);
 RETURN NULL;
END $sim$;
REVOKE ALL ON FUNCTION training_demo.expand_after_create() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER zz_expand_demo_to_ten AFTER INSERT ON training_demo.batch FOR EACH ROW EXECUTE FUNCTION training_demo.expand_after_create();

CREATE FUNCTION public.budget_v2_training_simulator() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $sim$
DECLARE b training_demo.batch; results jsonb;
BEGIN
 IF auth.uid() IS NULL OR NOT EXISTS(SELECT 1 FROM budget_v2.members m WHERE m.user_id=auth.uid() AND m.active AND m.system_admin)
 OR EXISTS(SELECT 1 FROM auth.users u WHERE u.id=auth.uid() AND u.raw_app_meta_data->>'workspace_first_login_pending'='true')
 THEN RAISE EXCEPTION 'System administrator access is required.' USING ERRCODE='42501'; END IF;
 SELECT * INTO b FROM training_demo.batch;
 IF b.token IS NULL THEN RETURN jsonb_build_object('order',null,'scenarios','[]'::jsonb); END IF;
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',c.id,'number',c.comparison_no,'title',c.title,'items',(
  SELECT coalesce(jsonb_agg(jsonb_build_object(
   'id',m.id,'line',i.pos,'description',m.description,'quantity',coalesce(picked.quantity,10+i.pos*3),'unit',m.unit,
   'history_low',training_demo.low_at(i.pos::int),'history_avg',training_demo.low_at(i.pos::int)+5,
   'offers',(SELECT jsonb_agg(jsonb_build_object('id',s.id,'name',s.name,'price',
    coalesce(offer.net_unit_price_sar,CASE i.pos WHEN 1 THEN CASE s.pos WHEN 1 THEN 105 ELSE 111 END WHEN 2 THEN CASE s.pos WHEN 1 THEN 215 ELSE 199 END
       ELSE round(training_demo.low_at(i.pos::int)*(1+(CASE WHEN mod(i.pos+s.pos,2)=0 THEN 0.12 ELSE 0.22 END)),2) END)
    ) ORDER BY s.pos)
    FROM (SELECT ps.id,ps.name,sp.pos FROM unnest(b.supplier_ids) WITH ORDINALITY sp(id,pos) JOIN budget_v2.pricing_suppliers ps ON ps.id=sp.id) s
    LEFT JOIN LATERAL (
     SELECT fo.net_unit_price_sar FROM budget_v2.pricing_offers fo JOIN budget_v2.pricing_comparison_suppliers cs ON cs.id=fo.comparison_supplier_id
      WHERE fo.comparison_id=c.id AND fo.item_id=picked.id AND cs.comparison_id=c.id AND cs.supplier_id=s.id AND fo.alternative_key IS NULL
      ORDER BY fo.id LIMIT 1
    ) offer ON true)
   ) ORDER BY i.pos),'[]'::jsonb)
  FROM unnest(b.item_ids) WITH ORDINALITY i(id,pos)
  JOIN budget_v2.pricing_item_master m ON m.id=i.id
  LEFT JOIN LATERAL (SELECT q.id,q.quantity FROM budget_v2.pricing_items q WHERE q.comparison_id=c.id AND q.item_code=m.item_code ORDER BY q.line_no LIMIT 1) picked ON true
 )) ORDER BY c.id),'[]'::jsonb) INTO results
 FROM budget_v2.pricing_comparisons c JOIN budget_v2.orders o ON o.id=b.order_id AND o.order_number LIKE 'DEMO-%'
 WHERE c.target_order_id=b.order_id AND c.project_id=b.project_id AND c.customer_id=b.customer_id AND c.department_id=b.department_id AND NOT c.is_preliminary
  AND (c.id=b.seed_comparison OR c.title=o.code||' · Technical review exercise');
 RETURN jsonb_build_object('order',(SELECT o.order_number FROM budget_v2.orders o WHERE o.id=b.order_id AND o.order_number LIKE 'DEMO-%'),'scenarios',results);
END $sim$;
REVOKE ALL ON FUNCTION public.budget_v2_training_simulator() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.budget_v2_training_simulator() TO authenticated;

DO $sim$
DECLARE b training_demo.batch;
BEGIN
 PERFORM pg_advisory_xact_lock(67096208);
 SELECT * INTO b FROM training_demo.batch;
 IF FOUND THEN PERFORM training_demo.expand_to_ten(b); END IF;
END $sim$;
-- Report-only simulated costs for the catalog items in the active demo package.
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
    select distinct lower(btrim(i.item_code)) item_code,training_demo.low_at(plan.pos::int) lowest,training_demo.low_at(plan.pos::int)+5 average
    from training_demo.batch b
    cross join lateral unnest(b.item_codes) with ordinality as plan(code,pos)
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
