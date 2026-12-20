-- Number of workers per job title; missing headcount preserves legacy calculations.
CREATE OR REPLACE FUNCTION project_budget_live.amount(category text, r jsonb)
 RETURNS numeric
 LANGUAGE plpgsql
 IMMUTABLE
 SET search_path TO ''
AS $function$
DECLARE a date; b date; nd int; days_count numeric; divisor numeric; factor numeric; k numeric; mode text; workers numeric;
BEGIN
 mode:=r->>'mode';
 IF mode IN ('Monthly','Weekly') THEN
   IF mode='Monthly' THEN a:=project_budget_live.dt((r->>'date')||'-01'); ELSE a:=project_budget_live.dt(r->>'date'); END IF;
   IF a IS NULL THEN RAISE EXCEPTION 'Missing cost period'; END IF;
   RETURN round(project_budget_live.num(r->>'amount'),2);
 END IF;
 IF mode IS DISTINCT FROM 'Detailed' THEN RAISE EXCEPTION 'Invalid cost entry mode'; END IF;
 IF nullif(btrim(coalesce(r->>'item',r->>'job')),'') IS NULL THEN RAISE EXCEPTION 'Detailed cost description required'; END IF;
 IF category='administrative' THEN
   IF project_budget_live.dt(r->>'date') IS NULL THEN RAISE EXCEPTION 'Cost date required'; END IF;
   RETURN round(project_budget_live.num(r->>'amount'),2);
 END IF;
 IF category IN ('materials','services','supplies') THEN
   IF project_budget_live.dt(r->>'date') IS NULL THEN RAISE EXCEPTION 'Cost date required'; END IF;
   RETURN round(project_budget_live.num(r->>'qty')*project_budget_live.num(r->>'rate'),2);
 END IF;
 a:=project_budget_live.dt(r->>'start'); b:=project_budget_live.dt(r->>'end'); nd:=b-a+1;
 IF nd IS NULL OR nd NOT BETWEEN 1 AND 36600 THEN RAISE EXCEPTION 'Invalid cost dates'; END IF;
 IF category='contract' THEN RETURN round(project_budget_live.num(r->>'amount'),2); END IF;
 IF category='equipment' THEN
  k:=project_budget_live.num(r->>'daily');
  IF k=0 THEN k:=project_budget_live.num(r->>'monthly')/nullif(project_budget_live.num(r->>'divisor'),0); END IF;
  RETURN round(nd*k,2);
 END IF;
 IF category='labor' THEN
  IF r->>'workers' IS NULL THEN workers:=1;
  ELSE
    IF (r->>'workers') !~ '^[0-9]+([.]0+)?$' THEN RAISE EXCEPTION 'Number of Workers must be a positive whole number'; END IF;
    workers:=(r->>'workers')::numeric;
    IF workers<1 OR workers>1000000000000 THEN RAISE EXCEPTION 'Number of Workers must be a positive whole number'; END IF;
  END IF;
  -- Newly selected labor basis is explicit. Historical records with no basis keep their saved calculation.
  IF nullif(r->>'laborBasis','') IS NOT NULL THEN
    k:=project_budget_live.num(r->>'laborRate');
    IF k<=0 THEN RAISE EXCEPTION 'Enter a positive labor rate'; END IF;
    factor:=1+project_budget_live.num(r->>'benefits')/100;
    CASE r->>'laborBasis'
      WHEN 'Monthly' THEN RETURN round(k/30*nd*factor*workers,2);
      WHEN 'Daily' THEN
        IF nullif(r->>'days','') IS NOT NULL THEN days_count:=project_budget_live.num(r->>'days');
        ELSE
          SELECT count(*) INTO days_count FROM generate_series(0,nd-1) g
          WHERE CASE coalesce(nullif(r->>'pattern',''),'All days')
            WHEN 'Sun–Thu' THEN extract(dow from a+g) NOT IN (5,6)
            WHEN 'Mon–Fri' THEN extract(dow from a+g) NOT IN (0,6)
            ELSE true END;
        END IF;
        IF days_count>nd THEN RAISE EXCEPTION 'Workday override exceeds date range'; END IF;
        RETURN round(k*days_count*factor*workers,2);
      WHEN 'Hourly' THEN
        days_count:=project_budget_live.num(r->>'laborHours');
        IF days_count<=0 THEN RAISE EXCEPTION 'Enter positive total labor hours'; END IF;
        RETURN round(k*days_count*factor*workers,2);
      ELSE RAISE EXCEPTION 'Choose Monthly, Daily or Hourly labor basis';
    END CASE;
  END IF;
  divisor:=project_budget_live.num(r->>'divisor');
  IF nullif(r->>'days','') IS NOT NULL THEN days_count:=project_budget_live.num(r->>'days');
  ELSE SELECT count(*) INTO days_count FROM generate_series(0,nd-1) g WHERE CASE coalesce(nullif(r->>'pattern',''),'Sun–Thu')
    WHEN 'Sun–Thu' THEN extract(dow from a+g) NOT IN (5,6) WHEN 'Mon–Fri' THEN extract(dow from a+g) NOT IN (0,6) ELSE true END; END IF;
  IF days_count>nd THEN RAISE EXCEPTION 'Workday override exceeds date range'; END IF;
  RETURN round((project_budget_live.num(r->>'monthly')/nullif(divisor,0))*days_count*(1+project_budget_live.num(r->>'benefits')/100)*workers,2);
 END IF;
 IF category='assets' THEN
  divisor:=project_budget_live.num(r->>'life');
  IF divisor=0 OR project_budget_live.num(r->>'residual')>project_budget_live.num(r->>'cost') OR project_budget_live.num(r->>'allocation')>100 THEN RAISE EXCEPTION 'Invalid depreciation inputs'; END IF;
  SELECT sum((least(b,(s+interval '1 month - 1 day')::date)-greatest(a,s::date)+1)::numeric / extract(day from s+interval '1 month - 1 day')) INTO factor
  FROM generate_series(date_trunc('month',a::timestamp),date_trunc('month',b::timestamp),interval '1 month') s;
  RETURN round((project_budget_live.num(r->>'cost')-project_budget_live.num(r->>'residual'))/divisor * least(divisor,factor) * coalesce(nullif(r->>'allocation','')::numeric,100)/100,2);
 END IF;
 RAISE EXCEPTION 'Unsupported cost category';
END $function$;
