BEGIN;
CREATE OR REPLACE FUNCTION project_budget_live.amount(category text, r jsonb)
 RETURNS numeric
 LANGUAGE plpgsql
 IMMUTABLE
 SET search_path TO ''
AS $function$
DECLARE a date; b date; nd int; days_count numeric; divisor numeric; factor numeric; k numeric; mode text; workers numeric; overtime numeric:=0; construction boolean:=r->>'constructionLineVersion'='1';
BEGIN
 mode:=r->>'mode';
 IF construction THEN
  IF mode IS DISTINCT FROM 'Detailed' OR category NOT IN ('labor','equipment','assets','materials','services','supplies') THEN RAISE EXCEPTION 'Invalid construction cost element'; END IF;
  IF category='labor' AND (coalesce(r->>'laborStatus','') NOT IN ('Hired','Rental') OR coalesce(r->>'laborClass','') NOT IN ('Direct','Indirect') OR coalesce(r->>'workLocation','') NOT IN ('Workshop','Site','Mixed') OR coalesce(r->>'shift','') NOT IN ('Day','Night','Mixed') OR coalesce(r->>'laborBasis','') NOT IN ('Monthly','Daily','Hourly')) THEN RAISE EXCEPTION 'Construction manpower classifications and pay basis required'; END IF;
  IF coalesce(nullif(r->>'paymentDays',''),'0') !~ '^[0-9]{1,4}$' OR project_budget_live.num(r->>'paymentDays')>3650 OR (nullif(r->>'due','') IS NOT NULL AND project_budget_live.dt(r->>'due') IS NULL) THEN RAISE EXCEPTION 'Invalid construction payment terms'; END IF;
  IF nullif(r->>'purchaseVatRate','') IS NOT NULL AND ((r->>'purchaseVatRate') !~ '^[0-9]+(\.[0-9]+)?$' OR project_budget_live.num(r->>'purchaseVatRate')>100 OR category IN ('labor','assets') AND project_budget_live.num(r->>'purchaseVatRate')<>0) THEN RAISE EXCEPTION 'Invalid purchase VAT'; END IF;
  IF category='equipment' AND project_budget_live.num(r->>'qty')<=0 THEN RAISE EXCEPTION 'Rental quantity must be positive'; END IF;
  IF category='assets' AND (project_budget_live.num(r->>'qty')<=0 OR project_budget_live.num(r->>'qty')<>trunc(project_budget_live.num(r->>'qty')) OR project_budget_live.num(r->>'assetUnitCost')<=0 OR project_budget_live.num(r->>'assetResidualUnit')>project_budget_live.num(r->>'assetUnitCost') OR project_budget_live.num(r->>'cost')<>project_budget_live.num(r->>'qty')*project_budget_live.num(r->>'assetUnitCost') OR project_budget_live.num(r->>'residual')<>project_budget_live.num(r->>'qty')*project_budget_live.num(r->>'assetResidualUnit')) THEN RAISE EXCEPTION 'Asset cost and residual must be calculated from quantity and unit values'; END IF;
  IF category='labor' THEN
   IF project_budget_live.num(r->>'otHours')>0 AND project_budget_live.num(r->>'otRate')<=0 THEN RAISE EXCEPTION 'Overtime rate required'; END IF;
   overtime:=project_budget_live.num(r->>'otHours')*project_budget_live.num(r->>'otRate')*coalesce(nullif(r->>'workers','')::numeric,1);
  END IF;
 END IF;
 IF mode IN ('Monthly','Weekly') THEN
   IF mode='Monthly' THEN a:=project_budget_live.dt((r->>'date')||'-01'); ELSE a:=project_budget_live.dt(r->>'date'); END IF;
   IF a IS NULL THEN RAISE EXCEPTION 'Missing cost period'; END IF;
   RETURN round(project_budget_live.num(r->>'amount'),2);
 END IF;
 IF mode IS DISTINCT FROM 'Detailed' THEN RAISE EXCEPTION 'Invalid cost entry mode'; END IF;
 IF nullif(btrim(coalesce(r->>'item',r->>'job')),'') IS NULL THEN RAISE EXCEPTION 'Detailed cost description required'; END IF;
 IF category='administrative' OR category ~ '^custom_amount_[0-9a-f]{32}$' THEN
   IF project_budget_live.dt(r->>'date') IS NULL THEN RAISE EXCEPTION 'Cost date required'; END IF;
   RETURN round(project_budget_live.num(r->>'amount'),2);
 END IF;
 IF category IN ('materials','services','supplies') OR category ~ '^custom_quantity_[0-9a-f]{32}$' THEN
   IF project_budget_live.dt(r->>'date') IS NULL THEN RAISE EXCEPTION 'Cost date required'; END IF;
   RETURN round(project_budget_live.num(r->>'qty')*project_budget_live.num(r->>'rate'),2);
 END IF;
 a:=project_budget_live.dt(r->>'start'); b:=project_budget_live.dt(r->>'end'); nd:=b-a+1;
 IF nd IS NULL OR nd NOT BETWEEN 1 AND 36600 THEN RAISE EXCEPTION 'Invalid cost dates'; END IF;
 IF category='contract' THEN RETURN round(project_budget_live.num(r->>'amount'),2); END IF;
 IF category='equipment' THEN
  k:=project_budget_live.num(r->>'daily');
  IF k=0 THEN k:=project_budget_live.num(r->>'monthly')/nullif(project_budget_live.num(r->>'divisor'),0); END IF;
  RETURN round(nd*k*CASE WHEN construction THEN project_budget_live.num(r->>'qty') ELSE 1 END,2);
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
      WHEN 'Monthly' THEN RETURN round(k/30*nd*factor*workers+overtime,2);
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
        RETURN round(k*days_count*factor*workers+overtime,2);
      WHEN 'Hourly' THEN
        days_count:=project_budget_live.num(r->>'laborHours');
        IF days_count<=0 THEN RAISE EXCEPTION 'Enter positive total labor hours'; END IF;
        RETURN round(k*days_count*factor*workers+overtime,2);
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
CREATE OR REPLACE FUNCTION project_budget_live.report_raw_amount(k text, r jsonb)
 RETURNS double precision
 LANGUAGE plpgsql
 IMMUTABLE
 SET search_path TO ''
AS $function$
DECLARE a date:=project_budget_live.dt(r->>'start');b date:=project_budget_live.dt(r->>'end');nd int:=coalesce(b-a+1,0);
 workers double precision:=coalesce(nullif(r->>'workers','')::double precision,1);
 rate double precision;factor double precision;days double precision; fraction double precision:=0;seg record;
BEGIN
 IF r->>'constructionLineVersion'='1' THEN RETURN project_budget_live.amount(k,r)::double precision; END IF;
 IF r->>'mode' IS DISTINCT FROM 'Detailed' THEN RETURN project_budget_live.num(r->>'amount')::double precision;END IF;
 IF k='labor' THEN
  factor:=1+project_budget_live.num(r->>'benefits')::double precision/100;
  rate:=project_budget_live.num(r->>'laborRate')::double precision;
  days:=coalesce(nullif(r->>'days','')::double precision,project_budget_live.report_workdays(a,b,coalesce(nullif(r->>'pattern',''),CASE WHEN nullif(r->>'laborBasis','') IS NULL THEN 'Sun–Thu' ELSE 'All days' END)));
  CASE r->>'laborBasis'
   WHEN 'Monthly' THEN RETURN rate/30*nd*factor*workers;
   WHEN 'Daily' THEN RETURN rate*days*factor*workers;
   WHEN 'Hourly' THEN RETURN rate*project_budget_live.num(r->>'laborHours')::double precision*factor*workers;
   ELSE RETURN coalesce(project_budget_live.num(r->>'monthly')::double precision/nullif(project_budget_live.num(r->>'divisor')::double precision,0),0)*days*factor*workers;
  END CASE;
 ELSIF k='equipment' THEN
  RETURN nd*coalesce(nullif(project_budget_live.num(r->>'daily')::double precision,0),project_budget_live.num(r->>'monthly')::double precision/nullif(project_budget_live.num(r->>'divisor')::double precision,0),0);
 ELSIF k='assets' THEN
  IF nd<1 OR nd>36600 THEN RETURN 0;END IF;
  FOR seg IN SELECT m,(least(b,(m+interval '1 month -1 day')::date)-greatest(a,m::date)+1)::double precision/extract(day from m+interval '1 month -1 day')::double precision w
    FROM generate_series(date_trunc('month',a::timestamp),date_trunc('month',b::timestamp),interval '1 month') m ORDER BY m LOOP
    fraction:=fraction+seg.w;
  END LOOP;
  rate:=project_budget_live.num(r->>'life')::double precision;
  RETURN coalesce(greatest(0,project_budget_live.num(r->>'cost')::double precision-project_budget_live.num(r->>'residual')::double precision)/nullif(rate,0),0)*least(rate,fraction)*least(100,coalesce(nullif(r->>'allocation','')::double precision,100))/100;
 ELSIF k IN ('contract','administrative') OR k LIKE 'custom_amount_%' THEN RETURN project_budget_live.num(r->>'amount')::double precision;
 ELSE RETURN project_budget_live.num(r->>'qty')::double precision*project_budget_live.num(r->>'rate')::double precision;
 END IF;
END $function$;
CREATE OR REPLACE FUNCTION project_budget_live.validate_phase_document(doc jsonb, strict boolean)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE l jsonb:=doc->'projectLifecycle'; a jsonb:=coalesce(doc->'projectLifecycleActual','{}'); p jsonb; r jsonb; j record; ln text; kind text; typ text:=doc->>'type'; kinds text[]; models text[]; codes text[]:='{}'; names text[]:='{}'; used_kinds text[]:='{}'; ref text; nm text; st date; en date; ps date; pe date; pct numeric:=0; q numeric; next_phase integer; start_mode text; revenue_mode text;
BEGIN
 IF l IS NULL THEN
  IF a<>'{}'::jsonb THEN RAISE EXCEPTION 'Actual phase activity requires a project definition'; END IF;
  RETURN;
 END IF;
 IF jsonb_typeof(l) IS DISTINCT FROM 'object' OR l->>'version' IS DISTINCT FROM '1' OR l->>'type' IS DISTINCT FROM typ OR jsonb_typeof(l->'phases') IS DISTINCT FROM 'array' OR jsonb_array_length(l->'phases')>50 THEN RAISE EXCEPTION 'Invalid project phase definition'; END IF;
 IF coalesce(l->>'nextPhase','') !~ '^[0-9]{1,4}$' THEN RAISE EXCEPTION 'Invalid phase sequence'; END IF;
 next_phase:=(l->>'nextPhase')::integer;IF next_phase NOT BETWEEN 1 AND 1000 THEN RAISE EXCEPTION 'Invalid phase sequence'; END IF;
 CASE typ
 WHEN 'Build & Operate / Monthly Rental' THEN kinds:=ARRAY['Foundation / construction','Operating','Handover'];models:=ARRAY['Monthly rental','Production quantity','Fixed + production','Milestone / mixed'];
 WHEN 'Industrial Construction & Fabrication' THEN kinds:=ARRAY['Construction / fabrication','Testing / acceptance','Handover'];models:=ARRAY['Milestones','Progress billing','Fixed lump sum','Mixed'];
 WHEN 'Local or Imported Supply' THEN kinds:=ARRAY['Procurement','Logistics / import','Delivery / acceptance'];models:=ARRAY['Delivery batches','Single delivery','Milestones','Mixed'];
 WHEN 'Technical Services' THEN kinds:=ARRAY['Mobilization','One-time service','Recurring service','Acceptance'];models:=ARRAY['One-time service','Recurring service','Milestones','Mixed'];
 ELSE RAISE EXCEPTION 'Unknown project type';
 END CASE;
 IF NOT coalesce((l->>'billingModel')=ANY(models),false) THEN RAISE EXCEPTION 'Invalid project billing structure'; END IF;
 IF typ='Local or Imported Supply' AND coalesce(l->>'mode','') NOT IN ('Local supply','Imported supply','Mixed supply') OR typ='Technical Services' AND coalesce(l->>'mode','') NOT IN ('One-time','Periodic') THEN RAISE EXCEPTION 'Select the project delivery or service mode'; END IF;
 IF length(coalesce(l->>'deliveryTerms',''))>1000 OR length(coalesce(l->>'acceptanceCriteria',''))>1000 OR octet_length(l::text)>200000 THEN RAISE EXCEPTION 'Project definition too large'; END IF;
 ps:=project_budget_live.dt(doc->>'projectStart');pe:=project_budget_live.dt(doc->>'projectEnd');
 FOR p IN SELECT value FROM jsonb_array_elements(l->'phases') LOOP
  ref:=p->>'code';nm:=lower(btrim(coalesce(p->>'name','')));kind:=p->>'kind';
  IF coalesce(ref,'') !~ '^P[0-9]{3}$' OR substring(ref,2)::integer>=next_phase OR ref=ANY(codes) OR nm='' OR length(nm)>100 OR nm=ANY(names) OR NOT coalesce(kind=ANY(kinds),false) THEN RAISE EXCEPTION 'Each phase needs a distinct code, name and type'; END IF;
  codes:=array_append(codes,ref);names:=array_append(names,nm);used_kinds:=array_append(used_kinds,kind);
  st:=project_budget_live.dt(p->>'start');en:=project_budget_live.dt(p->>'end');
  IF st>en OR st<ps OR en>pe OR strict AND (st IS NULL OR en IS NULL) THEN RAISE EXCEPTION 'Phase dates must be ordered and within project dates'; END IF;
  q:=project_budget_live.num(p->>'billingPct');IF q>100 THEN RAISE EXCEPTION 'Invalid phase invoice percentage'; END IF;pct:=pct+q;
  PERFORM project_budget_live.dt(p->>'invoiceDate');
  IF length(coalesce(p->>'deliverable',''))>1000 THEN RAISE EXCEPTION 'Phase deliverable too long'; END IF;
  IF strict AND typ='Build & Operate / Monthly Rental' THEN
   IF kind='Operating' AND (st<project_budget_live.dt(doc#>>'{rentalPlan,plannedStart}') OR en>project_budget_live.dt(doc#>>'{rentalPlan,end}')) THEN RAISE EXCEPTION 'Operating phase outside rental period'; END IF;
   IF kind='Foundation / construction' AND (doc#>>'{rentalPlan,startMode}'='Operate from start' OR st<project_budget_live.dt(doc#>>'{rentalPlan,setupStart}') OR en>=project_budget_live.dt(doc#>>'{rentalPlan,plannedStart}')) THEN RAISE EXCEPTION 'Setup must precede commissioning'; END IF;
  END IF;
 END LOOP;
 IF coalesce(l->>'retentionEnabled','') NOT IN ('Yes','No') OR l->>'retentionEnabled'='No' AND project_budget_live.num(doc->>'retentionPct')>0 OR strict AND l->>'retentionEnabled'='Yes' AND project_budget_live.num(doc->>'retentionPct')<=0 THEN RAISE EXCEPTION 'Complete retention percentage or select No'; END IF;
 IF pct>100 THEN RAISE EXCEPTION 'Phase billing percentages cannot exceed 100 percent'; END IF;
 IF nullif(l->>'contractQuantity','') IS NOT NULL AND project_budget_live.num(l->>'contractQuantity')<=0 THEN RAISE EXCEPTION 'Contracted quantity must be positive'; END IF;
 IF strict THEN
  IF ps IS NULL OR pe IS NULL OR project_budget_live.dt(doc->>'projectDelivery') IS NULL OR cardinality(codes)=0 OR btrim(coalesce(l->>'deliveryTerms',''))='' OR btrim(coalesce(l->>'acceptanceCriteria',''))='' THEN RAISE EXCEPTION 'Complete project dates, phases, delivery and acceptance before submission'; END IF;
  IF typ='Build & Operate / Monthly Rental' THEN
   start_mode:=doc#>>'{rentalPlan,startMode}';revenue_mode:=doc#>>'{rentalPlan,revenueMode}';
   IF start_mode IS NULL OR revenue_mode IS NULL OR NOT ('Operating'=ANY(used_kinds)) OR start_mode='Set up then operate' AND NOT ('Foundation / construction'=ANY(used_kinds)) THEN RAISE EXCEPTION 'Complete the rental operation and setup phases'; END IF;
   IF revenue_mode<>'Fixed monthly' AND (project_budget_live.num(l->>'contractQuantity')<=0 OR btrim(coalesce(l->>'unit',''))='' OR project_budget_live.num(doc#>>'{rentalPlan,forecast}')<=0) THEN RAISE EXCEPTION 'Contracted production quantity, unit and monthly forecast are required'; END IF;
  ELSIF typ='Industrial Construction & Fabrication' AND NOT ('Construction / fabrication'=ANY(used_kinds)) THEN RAISE EXCEPTION 'Define construction work phases';
  ELSIF typ='Local or Imported Supply' AND (NOT ('Procurement'=ANY(used_kinds)) OR NOT ('Delivery / acceptance'=ANY(used_kinds)) OR l->>'mode'<>'Local supply' AND (btrim(coalesce(l->>'origin',''))='' OR btrim(coalesce(l->>'incoterm',''))='')) THEN RAISE EXCEPTION 'Complete procurement, delivery, origin and import terms';
  ELSIF typ='Technical Services' AND (NOT ((CASE WHEN l->>'mode'='Periodic' THEN 'Recurring service' ELSE 'One-time service' END)=ANY(used_kinds)) OR l->>'mode'='Periodic' AND btrim(coalesce(l->>'frequency',''))='') THEN RAISE EXCEPTION 'Complete service phases and recurrence'; END IF;
 END IF;
 FOREACH ln IN ARRAY ARRAY['plan','actual'] LOOP
  FOR j IN SELECT key,value FROM jsonb_each(coalesce(doc->'data'->ln,'{}')) LOOP
   FOR r IN SELECT value FROM jsonb_array_elements(j.value) LOOP
    IF j.key='billing' AND coalesce(r->>'kind','') NOT IN ('Invoice','Issued invoice') THEN CONTINUE; END IF;
    IF typ='Industrial Construction & Fabrication' AND doc->>'constructionBudgetVersion'='1' AND nullif(r->>'phaseId','') IS NULL AND (j.key<>'billing' OR ln='plan' AND r->>'constructionForecast'='true' AND r->>'invoiceInputMode' IN ('Percentage','Fixed Amount')) THEN CONTINUE; END IF;
    IF NOT coalesce((r->>'phaseId')=ANY(codes),false) THEN RAISE EXCEPTION 'Each cost and regular invoice requires an existing execution phase'; END IF;
    IF j.key<>'billing' AND typ='Build & Operate / Monthly Rental' AND r->>'rentalPhase' IS DISTINCT FROM (SELECT CASE WHEN v->>'kind'='Foundation / construction' THEN 'Setup' ELSE 'Operations' END FROM jsonb_array_elements(l->'phases') v WHERE v->>'code'=r->>'phaseId') THEN RAISE EXCEPTION 'Rental stage does not match the execution phase'; END IF;
   END LOOP;
  END LOOP;
 END LOOP;
 PERFORM project_budget_live.validate_phase_payments(codes,coalesce(l->'payments','[]'));
 IF jsonb_typeof(a) IS DISTINCT FROM 'object' OR a-'payments'-'progress'<>'{}'::jsonb OR jsonb_typeof(coalesce(a->'progress','{}')) IS DISTINCT FROM 'object' THEN RAISE EXCEPTION 'Invalid actual project activity'; END IF;
 PERFORM project_budget_live.validate_phase_payments(codes,coalesce(a->'payments','[]'));
 FOR j IN SELECT key,value FROM jsonb_each(coalesce(a->'progress','{}')) LOOP
  r:=j.value;st:=project_budget_live.dt(r->>'start');en:=project_budget_live.dt(r->>'end');q:=project_budget_live.num(r->>'percent');
  IF NOT j.key=ANY(codes) OR jsonb_typeof(r) IS DISTINCT FROM 'object' OR r-'start'-'end'-'percent'<>'{}'::jsonb OR q>100 OR en IS NOT NULL AND (st IS NULL OR en<st OR q<>100) OR q>0 AND st IS NULL THEN RAISE EXCEPTION 'Invalid actual phase start, completion or progress'; END IF;
 END LOOP;
END $function$;
CREATE OR REPLACE FUNCTION project_budget_live.validate_invoice_pricing(doc jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE l jsonb:=doc->'projectLifecycle'; method text:=l->>'pricingMethod';
  ln text; r jsonb; fixed_base numeric; total numeric; fixed_pct numeric; fixed_total numeric;
  qty numeric; rate numeric; fixed_value numeric; unit_value numeric; value_expected numeric;
  has_unit boolean;
BEGIN
 IF doc ? 'boqPlan' THEN RETURN; END IF;
 IF method IS NULL OR method='' THEN RETURN; END IF;
 IF method NOT IN ('Lump Sum','Unit Rate','Mixed') OR doc->>'type'='Build & Operate / Monthly Rental'
  OR doc->>'commercialTermsVersion' IS DISTINCT FROM '1' THEN RAISE EXCEPTION 'Invalid invoice pricing method'; END IF;
 IF method='Lump Sum' THEN RETURN; END IF;
 total:=nullif(doc->>'projectValueBeforeVat','')::numeric;
 IF method='Mixed' AND nullif(l->>'fixedContractValue','') IS NOT NULL THEN
  fixed_base:=nullif(l->>'fixedContractValue','')::numeric;
  IF total IS NULL OR fixed_base<=0 OR fixed_base>=total OR round(fixed_base,2)<>fixed_base THEN
   RAISE EXCEPTION 'Fixed contract portion must be positive and less than total project value'; END IF;
 END IF;
 FOREACH ln IN ARRAY ARRAY['plan','actual'] LOOP
  fixed_total:=0;
  FOR r IN SELECT value FROM jsonb_array_elements(coalesce(doc->'data'->ln->'billing','[]'::jsonb))
    WHERE value->>'kind' IN ('Invoice','Issued invoice') LOOP
   IF ln='plan' AND r->>'invoiceInputMode'='PO Details' THEN CONTINUE; END IF;
   IF ln='plan' AND r->>'kind'='Invoice' AND doc->>'type'='Industrial Construction & Fabrication' AND doc->>'constructionBudgetVersion'='1' AND r->>'constructionForecast'='true' AND r->>'invoiceInputMode' IN ('Percentage','Fixed Amount') THEN
    IF coalesce(nullif(r->>'gross',''),'0')::numeric<=0 OR r ? 'poInvoiceItems' OR r ? 'poRevisionId' THEN RAISE EXCEPTION 'Invalid project-level forecast billing'; END IF;
    CONTINUE;
   END IF;
   IF r->>'invoiceInputMode' IS DISTINCT FROM 'Measured' THEN RAISE EXCEPTION 'Measured invoice pricing inputs are required'; END IF;
   fixed_pct:=coalesce(project_budget_live.commercial_percent(nullif(r->>'fixedBillingPct',''),'Fixed component progress',true),0);
   IF method='Unit Rate' AND fixed_pct<>0 THEN RAISE EXCEPTION 'Fixed component only applies to Mixed billing'; END IF;
   IF method='Mixed' AND fixed_base IS NULL THEN RAISE EXCEPTION 'Define fixed contract portion before billing'; END IF;
   fixed_total:=fixed_total+fixed_pct;
   fixed_value:=round(coalesce(fixed_base,0)*fixed_pct/100,2);
   has_unit:=nullif(btrim(r->>'invoiceQty'),'') IS NOT NULL OR nullif(btrim(r->>'invoiceRate'),'') IS NOT NULL OR nullif(btrim(r->>'invoiceUnit'),'') IS NOT NULL;
   unit_value:=0;
   IF has_unit OR method='Unit Rate' THEN
    IF coalesce(r->>'invoiceQty','') !~ '^[0-9]{1,12}(\.[0-9]{1,4})?$' OR coalesce(r->>'invoiceRate','') !~ '^[0-9]{1,12}(\.[0-9]{1,4})?$'
      OR coalesce(length(btrim(r->>'invoiceUnit')),0) NOT BETWEEN 1 AND 60 THEN
     RAISE EXCEPTION 'Enter valid invoice quantity, unit and agreed rate'; END IF;
    qty:=(r->>'invoiceQty')::numeric; rate:=(r->>'invoiceRate')::numeric;
    IF qty<=0 OR rate<=0 THEN RAISE EXCEPTION 'Invoice quantity and agreed rate must be positive'; END IF;
    unit_value:=round(qty*rate,2);
   END IF;
   value_expected:=fixed_value+unit_value;
   IF value_expected<=0 OR value_expected>999999999999.99 OR nullif(r->>'gross','')::numeric IS DISTINCT FROM value_expected THEN
    RAISE EXCEPTION 'Invoice amount does not match pricing inputs'; END IF;
  END LOOP;
  IF fixed_total>100 THEN RAISE EXCEPTION 'Total fixed component billing cannot exceed 100 percent'; END IF;
 END LOOP;
END $function$;
CREATE FUNCTION project_budget_live.guard_construction_budget() RETURNS trigger LANGUAGE plpgsql SET search_path='' AS $$
DECLARE doc jsonb:=new.document; p jsonb; a jsonb; refs text[]:='{}'; ref text; qty numeric; v numeric; ln text; k record;
BEGIN
 IF doc->>'constructionBudgetVersion' IS DISTINCT FROM '1' THEN
   IF doc ? 'constructionPurchases' THEN RAISE EXCEPTION 'Asset purchases require the construction budget model'; END IF;
   IF EXISTS(SELECT FROM unnest(ARRAY['plan','actual']) l CROSS JOIN LATERAL jsonb_each(coalesce(doc->'data'->l,'{}')) t CROSS JOIN LATERAL jsonb_array_elements(t.value) r WHERE r->>'constructionLineVersion'='1' OR r->>'constructionForecast'='true') THEN RAISE EXCEPTION 'Construction input requires the construction budget model'; END IF;
   RETURN new;
 END IF;
 IF EXISTS(SELECT FROM jsonb_array_elements(coalesce(doc#>'{data,actual,billing}','[]')) r WHERE r->>'constructionForecast'='true') THEN RAISE EXCEPTION 'Construction forecast rows cannot be posted as actual invoices'; END IF;
 IF doc->>'type' IS DISTINCT FROM 'Industrial Construction & Fabrication' THEN RAISE EXCEPTION 'Construction workbook is restricted to Construction & Fabrication'; END IF;
 IF TG_OP='UPDATE' AND old.stage<>'draft' AND (old.document->'constructionPurchases' IS DISTINCT FROM doc->'constructionPurchases' OR old.document->'constructionPricingReference' IS DISTINCT FROM doc->'constructionPricingReference' OR old.document->'constructionBudgetVersion' IS DISTINCT FROM doc->'constructionBudgetVersion') THEN RAISE EXCEPTION 'Approved construction purchase plan cannot be edited'; END IF;
 IF jsonb_typeof(coalesce(doc->'constructionPurchases','[]'))<>'array' OR jsonb_array_length(coalesce(doc->'constructionPurchases','[]'))>500 THEN RAISE EXCEPTION 'Invalid asset purchases'; END IF;
 FOR p IN SELECT value FROM jsonb_array_elements(coalesce(doc->'constructionPurchases','[]')) LOOP
   ref:=lower(btrim(coalesce(p->>'ref','')));qty:=project_budget_live.num(p->>'qty');v:=project_budget_live.num(p->>'rate');
   IF length(ref) NOT BETWEEN 1 AND 120 OR ref=ANY(refs) OR length(btrim(coalesce(p->>'item',''))) NOT BETWEEN 1 AND 1000 OR qty<=0 OR qty<>trunc(qty) OR v<=0 OR project_budget_live.dt(p->>'date') IS NULL OR coalesce(nullif(p->>'paymentDays',''),'0') !~ '^[0-9]{1,4}$' OR project_budget_live.num(p->>'paymentDays')>3650 OR nullif(p->>'due','') IS NOT NULL AND project_budget_live.dt(p->>'due') IS NULL THEN RAISE EXCEPTION 'Invalid or duplicate asset purchase'; END IF;
   IF nullif(p->>'purchaseVatRate','') IS NOT NULL AND ((p->>'purchaseVatRate') !~ '^[0-9]+(\.[0-9]+)?$' OR project_budget_live.num(p->>'purchaseVatRate')>100) THEN RAISE EXCEPTION 'Invalid asset purchase VAT'; END IF;
   refs:=array_append(refs,ref);
 END LOOP;
 FOR a IN SELECT value FROM jsonb_array_elements(coalesce(doc#>'{data,plan,assets}','[]')) WHERE value->>'constructionLineVersion'='1' AND nullif(btrim(value->>'assetPurchaseRef'),'') IS NOT NULL LOOP
   SELECT value INTO p FROM jsonb_array_elements(coalesce(doc->'constructionPurchases','[]')) WHERE lower(btrim(value->>'ref'))=lower(btrim(a->>'assetPurchaseRef'));
   IF p IS NULL OR project_budget_live.dt(a->>'start')<project_budget_live.dt(p->>'date') OR project_budget_live.num(a->>'assetUnitCost')<>project_budget_live.num(p->>'rate') OR project_budget_live.num(a->>'qty')>project_budget_live.num(p->>'qty') THEN RAISE EXCEPTION 'Asset usage does not reconcile to referenced purchase'; END IF;
 END LOOP;
 IF EXISTS(SELECT 1 FROM jsonb_array_elements(coalesce(doc->'constructionPurchases','[]')) px(v) WHERE project_budget_live.num(px.v->>'qty')<(SELECT coalesce(sum(project_budget_live.num(ax.v->>'qty')),0) FROM jsonb_array_elements(coalesce(doc#>'{data,plan,assets}','[]')) ax(v) WHERE lower(btrim(ax.v->>'assetPurchaseRef'))=lower(btrim(px.v->>'ref')) AND ax.v->>'constructionLineVersion'='1')) THEN RAISE EXCEPTION 'Asset usage quantities exceed purchased quantity'; END IF;
 RETURN new;
END$$;
REVOKE ALL ON FUNCTION project_budget_live.guard_construction_budget() FROM PUBLIC,anon,authenticated,service_role;
CREATE TRIGGER construction_document_guard BEFORE INSERT OR UPDATE OF document,stage ON project_budget_live.budgets FOR EACH ROW EXECUTE FUNCTION project_budget_live.guard_construction_budget();

COMMIT;
