-- Extend the existing budget JSON and keep current RPC permissions, dates and audit.
CREATE FUNCTION project_budget_live.valid_rental_lifecycle(doc jsonb)
RETURNS boolean LANGUAGE plpgsql IMMUTABLE SET search_path='' AS $$
DECLARE
 p jsonb:=doc->'rentalPlan'; a jsonb:=doc->'rentalActual';
 output jsonb; payments jsonb; row jsonb; entry record; start_on date; end_on date; setup_on date; commissioned date; bound_on date;
BEGIN
 IF p IS NULL AND a IS NULL THEN RETURN true; END IF;
 IF doc->>'type' IS DISTINCT FROM 'Build & Operate / Monthly Rental'
 OR jsonb_typeof(p) IS DISTINCT FROM 'object'
 OR coalesce(p->>'startMode','') NOT IN ('Operate from start','Set up then operate')
 OR coalesce(p->>'revenueMode','') NOT IN ('Fixed monthly','Production quantity','Fixed + production')
 THEN RETURN false; END IF;
 start_on:=nullif(p->>'plannedStart','')::date;
 end_on:=nullif(p->>'end','')::date;
 bound_on:=nullif(doc->>'projectStart','')::date;
 IF start_on IS NULL OR end_on IS NULL OR start_on<date '1900-01-01' OR end_on>date '2199-12-31'
 OR start_on>end_on OR start_on<bound_on OR end_on>nullif(doc->>'projectEnd','')::date
 OR (extract(year FROM end_on)-extract(year FROM start_on))*12+extract(month FROM end_on)-extract(month FROM start_on)>=120
 THEN RETURN false; END IF;
 IF p->>'startMode'='Set up then operate' THEN
  setup_on:=nullif(p->>'setupStart','')::date;
  IF setup_on IS NULL OR setup_on>=start_on OR setup_on<bound_on OR setup_on<date '1900-01-01' THEN RETURN false; END IF;
 END IF;
 IF NOT coalesce(p->>'days','') ~ '^[0-9]{1,4}$' OR (p->>'days')::int>3650 THEN RETURN false; END IF;
 IF p->>'revenueMode'<>'Production quantity' AND (NOT coalesce(p->>'fixed','') ~ '^[0-9]*[.]?[0-9]+$' OR round((p->>'fixed')::numeric,2) NOT BETWEEN .01 AND 1000000000) THEN RETURN false; END IF;
 IF p->>'revenueMode'<>'Fixed monthly' AND (NOT coalesce(p->>'rate','') ~ '^[0-9]*[.]?[0-9]+$' OR (p->>'rate')::numeric NOT BETWEEN .00000001 AND 1000000000) THEN RETURN false; END IF;
 IF NOT coalesce(nullif(p->>'forecast',''),'0') ~ '^[0-9]*[.]?[0-9]+$' OR coalesce(nullif(p->>'forecast',''),'0')::numeric>1000000000 THEN RETURN false; END IF;
 IF a IS NULL THEN RETURN true; END IF;
 IF jsonb_typeof(a) IS DISTINCT FROM 'object' THEN RETURN false; END IF;
 commissioned:=nullif(a->>'commissioned','')::date;
 IF commissioned<coalesce(bound_on,setup_on,start_on) OR commissioned>end_on THEN RETURN false; END IF;
 output:=coalesce(a->'output','{}'::jsonb); payments:=coalesce(a->'payments','[]'::jsonb);
 IF jsonb_typeof(output) IS DISTINCT FROM 'object' OR jsonb_typeof(payments) IS DISTINCT FROM 'array' OR jsonb_array_length(payments)>300 THEN RETURN false; END IF;
 FOR entry IN SELECT key,value FROM jsonb_each_text(output) LOOP
  IF commissioned IS NULL OR entry.key !~ '^[0-9]{4}-(0[1-9]|1[0-2])$'
   OR entry.key<to_char(commissioned,'YYYY-MM') OR entry.key>to_char(end_on,'YYYY-MM')
   OR NOT coalesce(entry.value,'') ~ '^[0-9]*[.]?[0-9]+$' OR entry.value::numeric>1000000000 THEN RETURN false; END IF;
 END LOOP;
 FOR row IN SELECT value FROM jsonb_array_elements(payments) LOOP
  IF jsonb_typeof(row) IS DISTINCT FROM 'object'
   OR length(btrim(coalesce(row->>'ref',''))) NOT BETWEEN 1 AND 120
   OR nullif(row->>'date','')::date IS NULL OR nullif(row->>'date','')::date<coalesce(bound_on,setup_on,start_on)
   OR nullif(row->>'date','')::date>date '2199-12-31'
   OR coalesce(row->>'phase','') NOT IN ('Setup','Operations')
   OR (row->>'phase'='Setup' AND setup_on IS NULL)
   OR NOT coalesce(row->>'amount','') ~ '^[0-9]*[.]?[0-9]+$'
   OR round((row->>'amount')::numeric,2) NOT BETWEEN .01 AND 1000000000 THEN RETURN false; END IF;
 END LOOP;
 RETURN NOT EXISTS(SELECT 1 FROM jsonb_array_elements(payments) r GROUP BY lower(regexp_replace(btrim(r->>'ref'),'\s+',' ','g')) HAVING count(*)>1);
EXCEPTION WHEN data_exception THEN RETURN false;
END $$;
REVOKE ALL ON FUNCTION project_budget_live.valid_rental_lifecycle(jsonb) FROM PUBLIC, anon, authenticated;
ALTER TABLE project_budget_live.budgets ADD CONSTRAINT project_budget_rental_lifecycle_valid
 CHECK (project_budget_live.valid_rental_lifecycle(document)) NOT VALID;

-- Guard against replacing a newer RPC body. Actual metadata is editable through
-- the same budget save permission after approval; the rental plan stays locked.
DO $$
DECLARE
 definition text:=pg_get_functiondef('public.project_budget_action(uuid,integer,text,jsonb)'::regprocedure);
 original text:=$needle$((doc #- '{data,actual}') - 'rates') IS DISTINCT FROM ((old.document #- '{data,actual}') - 'rates')$needle$;
 replacement text:=$needle$((doc #- '{data,actual}') - ARRAY['rates','rentalActual']) IS DISTINCT FROM ((old.document #- '{data,actual}') - ARRAY['rates','rentalActual'])$needle$;
BEGIN
 IF length(definition)-length(replace(definition,original,''))<>length(original) THEN
  RAISE EXCEPTION 'Unexpected Project Budget workflow definition; rental migration not applied';
 END IF;
 EXECUTE replace(definition,original,replacement);
END $$;
NOTIFY pgrst, 'reload schema';
