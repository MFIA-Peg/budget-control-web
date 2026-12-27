BEGIN;
CREATE OR REPLACE FUNCTION project_budget_live.amount(category text, r jsonb)
 RETURNS numeric
 LANGUAGE plpgsql
 IMMUTABLE
 SET search_path TO ''
AS $function$
DECLARE a date; b date; nd int; days_count numeric; divisor numeric; factor numeric; k numeric; mode text; workers numeric; overtime numeric:=0; construction boolean:=r->>'constructionLineVersion'='1'; simple_labor boolean:=r->>'constructionLineVersion'='1' AND r->>'constructionLaborVersion'='2';
BEGIN
 mode:=r->>'mode';
 IF construction THEN
  IF mode IS DISTINCT FROM 'Detailed' OR category NOT IN ('labor','equipment','assets','materials','services','supplies') THEN RAISE EXCEPTION 'Invalid construction cost element'; END IF;
  IF category='labor' AND (coalesce(r->>'laborStatus','') NOT IN ('Hired','Rental') OR coalesce(r->>'laborClass','') NOT IN ('Direct','Indirect') OR coalesce(r->>'workLocation','') NOT IN ('Workshop','Site','Mixed') OR coalesce(r->>'shift','') NOT IN ('Day','Night','Mixed') OR coalesce(r->>'laborBasis','') NOT IN ('Monthly','Daily','Hourly')) THEN RAISE EXCEPTION 'Construction manpower classifications and pay basis required'; END IF;
  IF coalesce(nullif(r->>'paymentDays',''),'0') !~ '^[0-9]{1,4}$' OR project_budget_live.num(r->>'paymentDays')>3650 OR (nullif(r->>'due','') IS NOT NULL AND project_budget_live.dt(r->>'due') IS NULL) THEN RAISE EXCEPTION 'Invalid construction payment terms'; END IF;
  IF nullif(r->>'purchaseVatRate','') IS NOT NULL AND ((r->>'purchaseVatRate') !~ '^[0-9]+(\.[0-9]+)?$' OR project_budget_live.num(r->>'purchaseVatRate')>100 OR category IN ('labor','assets') AND project_budget_live.num(r->>'purchaseVatRate')<>0) THEN RAISE EXCEPTION 'Invalid purchase VAT'; END IF;
  IF category='equipment' AND project_budget_live.num(r->>'qty')<=0 THEN RAISE EXCEPTION 'Rental quantity must be positive'; END IF;
  IF category='assets' AND (project_budget_live.num(r->>'qty')<=0 OR project_budget_live.num(r->>'qty')<>trunc(project_budget_live.num(r->>'qty')) OR project_budget_live.num(r->>'assetUnitCost')<=0 OR project_budget_live.num(r->>'assetResidualUnit')>project_budget_live.num(r->>'assetUnitCost') OR project_budget_live.num(r->>'cost')<>project_budget_live.num(r->>'qty')*project_budget_live.num(r->>'assetUnitCost') OR project_budget_live.num(r->>'residual')<>project_budget_live.num(r->>'qty')*project_budget_live.num(r->>'assetResidualUnit')) THEN RAISE EXCEPTION 'Asset cost and residual must be calculated from quantity and unit values'; END IF;
  IF simple_labor THEN
   IF category<>'labor' OR r->>'laborBasis' NOT IN ('Monthly','Daily') OR project_budget_live.num(r->>'benefits')>100 OR project_budget_live.num(r->>'benefits')<0 THEN RAISE EXCEPTION 'Invalid simplified labor input'; END IF;
   IF EXISTS(SELECT 1 FROM unnest(ARRAY['days','laborHours','otHours','otRate','paymentDays','due']) AS removed(field_name) WHERE nullif(r->>removed.field_name,'') IS NOT NULL) THEN RAISE EXCEPTION 'Removed labor fields are not accepted; reload the template'; END IF;
  END IF;
  IF category='labor' AND NOT coalesce(simple_labor,false) THEN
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
        IF NOT coalesce(simple_labor,false) AND nullif(r->>'days','') IS NOT NULL THEN days_count:=project_budget_live.num(r->>'days');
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
CREATE OR REPLACE FUNCTION project_budget_live.validate_commercial_document(doc jsonb, submitted boolean DEFAULT false)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE net numeric; rate numeric; vat numeric; adv_rate numeric; rec_rate numeric; ret_rate numeric;
 target numeric; treatment text; boq jsonb:=doc->'boqPlan'; advance_dt date; advance_due date; rs jsonb; r jsonb; amt numeric; h numeric; a numeric;
 vat_line numeric; regular_total numeric:=0; recovered numeric:=0; tax_rec numeric:=0; next_tax numeric; adv_vat numeric; total numeric;
 due date; ret_due date; payment_basis text; payment_days int; count_advance int:=0; basis_values text[]:=ARRAY['Invoice date','Milestone date','Customer delivery','Project closure','Fixed date'];
BEGIN
 IF doc->>'commercialTermsVersion' IS DISTINCT FROM '1' THEN RETURN; END IF;
 net:=nullif(doc->>'projectValueBeforeVat','')::numeric;
 rate:=project_budget_live.commercial_percent(doc->>'projectVatRate','VAT rate',true);
 IF net<0 OR (net IS NOT NULL AND round(net,2)<>net) THEN RAISE EXCEPTION 'Invalid project net value'; END IF;
 IF net IS NULL OR rate IS NULL THEN
  IF submitted OR coalesce(jsonb_array_length(doc#>'{data,plan,billing}'),0)>0 THEN RAISE EXCEPTION 'Enter project value and VAT rate before billing or submission'; END IF;
  IF nullif(doc->>'projectVatAmount','') IS NOT NULL OR nullif(doc->>'projectValueAfterVat','') IS NOT NULL THEN RAISE EXCEPTION 'Project tax requires net value and rate'; END IF;
 ELSE
  vat:=round(net*rate/100,2);
  IF nullif(doc->>'projectVatAmount','')::numeric IS DISTINCT FROM vat OR nullif(doc->>'projectValueAfterVat','')::numeric IS DISTINCT FROM net+vat THEN RAISE EXCEPTION 'Project VAT or gross value does not match the rate'; END IF;
 END IF;
 IF coalesce(doc->>'advanceEnabled','') NOT IN ('Yes','No') THEN RAISE EXCEPTION 'Choose whether advance applies'; END IF;
 adv_rate:=project_budget_live.commercial_percent(coalesce(doc->>'advancePct','0'),'Advance percentage');
 rec_rate:=project_budget_live.commercial_percent(coalesce(doc->>'advanceRecoveryPct','0'),'Advance recovery percentage');
 ret_rate:=project_budget_live.commercial_percent(coalesce(doc->>'retentionPct','0'),'Retention percentage');
 IF boq IS NULL THEN
  treatment:=coalesce(nullif(doc->>'advanceTreatment',''),'Recovered from later invoices');
  IF treatment NOT IN ('Recovered from later invoices','Part of contract billing allocation') THEN RAISE EXCEPTION 'Invalid advance treatment';END IF;
  IF doc->>'advanceEnabled'='No' AND (adv_rate<>0 OR rec_rate<>0) OR doc->>'advanceEnabled'='Yes' AND (adv_rate<=0 OR (treatment='Recovered from later invoices' AND rec_rate<=0) OR (treatment='Part of contract billing allocation' AND rec_rate<>0)) THEN RAISE EXCEPTION 'Invalid advance payment settings'; END IF;
 ELSE
  target:=nullif(boq->>'advanceAmount','')::numeric;
  IF target IS NULL OR target<0 OR round(target,2)<>target OR (target>0) IS DISTINCT FROM (doc->>'advanceEnabled'='Yes') OR target>net THEN RAISE EXCEPTION 'Invalid allocated advance';END IF;
  IF boq->>'advanceMode'='included' OR boq->>'advanceMode'='none' THEN IF rec_rate<>0 THEN RAISE EXCEPTION 'Included advance cannot be recovered again';END IF;ELSIF boq->>'advanceMode'='recoverable' THEN IF rec_rate IS DISTINCT FROM (CASE WHEN target>0 THEN nullif(boq->>'recoveryPct','')::numeric ELSE 0 END) THEN RAISE EXCEPTION 'Use approved recovery rate';END IF;ELSE RAISE EXCEPTION 'Invalid BOQ advance mode';END IF;
 END IF;
 IF NOT coalesce((doc->>'paymentBasis')=ANY(basis_values),false) OR NOT coalesce((doc->>'retentionBasis')=ANY(basis_values),false) THEN RAISE EXCEPTION 'Invalid payment or retention basis'; END IF;
 PERFORM project_budget_live.commercial_days(doc->>'paymentDays'),project_budget_live.commercial_days(doc->>'retentionDays'),project_budget_live.commercial_days(doc->>'advancePaymentDays');
 IF net IS NULL OR rate IS NULL THEN RETURN; END IF;
 IF boq IS NULL THEN target:=round(net*adv_rate/100,2);END IF;
 advance_dt:=nullif(doc->>'advanceInvoiceDate','')::date;
 advance_due:=advance_dt+project_budget_live.commercial_days(doc->>'advancePaymentDays');
 rs:=coalesce(doc#>'{data,plan,billing}','[]'::jsonb);
 IF EXISTS (SELECT FROM jsonb_array_elements(rs) x WHERE nullif(x->>'forecastCollectionDays','') IS NOT NULL) THEN
   IF doc->>'type' IS DISTINCT FROM 'Industrial Construction & Fabrication' OR doc->>'constructionBudgetVersion' IS DISTINCT FROM '1' OR boq IS NOT NULL THEN RAISE EXCEPTION 'Collection Days applies only to construction forecast invoices'; END IF;
   FOR r IN SELECT value FROM jsonb_array_elements(rs) WHERE nullif(value->>'forecastCollectionDays','') IS NOT NULL LOOP
     IF jsonb_typeof(r->'forecastCollectionDays') NOT IN ('number','string') OR r->>'forecastCollectionDays' !~ '^[0-9]{1,4}$' OR (r->>'forecastCollectionDays')::int>3650 THEN RAISE EXCEPTION 'Invalid forecast collection days'; END IF;
     IF r->>'kind'='Advance expected' THEN advance_due:=advance_dt+(r->>'forecastCollectionDays')::int; END IF;
   END LOOP;
 END IF;
 IF target>0 AND advance_dt IS NULL AND (submitted OR jsonb_array_length(rs)>0) THEN RAISE EXCEPTION 'Enter the advance invoice date'; END IF;
 FOR r IN SELECT x.value FROM jsonb_array_elements(rs) WITH ORDINALITY x(value,ord) ORDER BY CASE WHEN x.value->>'kind'='Invoice' THEN 0 ELSE 1 END,x.value->>'date',x.ord LOOP
  amt:=nullif(r->>'gross','')::numeric;
  IF amt IS NULL OR amt<=0 OR round(amt,2)<>amt THEN RAISE EXCEPTION 'Invalid planned invoice amount'; END IF;
  IF r->>'kind'='Invoice' THEN
   regular_total:=regular_total+amt;
   IF r->>'invoiceInputMode'='Percentage' THEN
    IF amt<>round(net*project_budget_live.commercial_percent(r->>'billingPercent','Invoice percentage')/100,2) THEN RAISE EXCEPTION 'Invoice percentage and amount disagree'; END IF;
   END IF;
   IF r ?| ARRAY['paymentBasis','paymentDays','collectionOverride','retentionOverride'] THEN RAISE EXCEPTION 'Invoice payment and retention conditions come only from Budget Information'; END IF;
   payment_basis:=doc->>'paymentBasis';
   payment_days:=project_budget_live.commercial_days(doc->>'paymentDays');
   due:=CASE WHEN nullif(r->>'forecastCollectionDays','') IS NOT NULL THEN nullif(r->>'date','')::date+(r->>'forecastCollectionDays')::int ELSE project_budget_live.commercial_due(doc,r,payment_basis,payment_days,'paymentFixedDate') END;
   ret_due:=CASE WHEN ret_rate>0 THEN project_budget_live.commercial_due(doc,r,doc->>'retentionBasis',project_budget_live.commercial_days(doc->>'retentionDays'),'retentionFixedDate') ELSE NULL END;
   IF due IS NULL OR due<nullif(r->>'date','')::date OR (ret_rate>0 AND (ret_due IS NULL OR ret_due<nullif(r->>'date','')::date)) OR due IS DISTINCT FROM nullif(r->>'due','')::date OR ret_due IS DISTINCT FROM nullif(r->>'retentionDue','')::date THEN RAISE EXCEPTION 'Invoice due dates do not match payment/retention conditions'; END IF;
   h:=round(amt*ret_rate/100,2);
   a:=least(target-recovered,round(amt*rec_rate/100,2),amt-h);
   IF nullif(r->>'hold','')::numeric IS DISTINCT FROM ret_rate OR nullif(r->>'advance','')::numeric IS DISTINCT FROM a OR r ? 'retentionAmount' THEN RAISE EXCEPTION 'Invoice retention or advance recovery does not match contract'; END IF;
   IF a>0 AND (advance_due IS NULL OR advance_due>due) THEN RAISE EXCEPTION 'Advance receipt must precede its recovery'; END IF;
   recovered:=recovered+a;next_tax:=round(recovered*rate/100,2);adv_vat:=next_tax-tax_rec;tax_rec:=next_tax;
  ELSIF r->>'kind'='Advance expected' THEN
   count_advance:=count_advance+1;h:=0;a:=0;adv_vat:=0;
   IF target<=0 OR amt<>target OR nullif(r->>'date','')::date IS DISTINCT FROM advance_dt OR nullif(r->>'due','')::date IS DISTINCT FROM advance_due THEN RAISE EXCEPTION 'Advance invoice does not match contract terms'; END IF;
  ELSE RAISE EXCEPTION 'Use regular or advance invoice only in commercial schedule'; END IF;
  vat_line:=round(amt*rate/100,2);
  IF r->>'kind'='Invoice' AND r->>'invoiceInputMode'='PO Details' THEN
   IF nullif(r->>'forecastRetentionVat','')::numeric IS DISTINCT FROM vat_line-adv_vat-round((amt-h-a)*rate/100,2) THEN RAISE EXCEPTION 'Forecast retention VAT must match the calculated amount'; END IF;
   vat_line:=round((amt-h-a)*rate/100,2)+adv_vat;
  END IF;
  total:=amt+vat_line;
  IF nullif(r->>'vatRate','')::numeric IS DISTINCT FROM rate OR nullif(r->>'vatAmount','')::numeric IS DISTINCT FROM vat_line
   OR nullif(r->>'totalWithVat','')::numeric IS DISTINCT FROM total OR nullif(r->>'advanceVatApplied','')::numeric IS DISTINCT FROM adv_vat
   OR nullif(r->>'netCollectibleWithVat','')::numeric IS DISTINCT FROM total-h-a-adv_vat THEN RAISE EXCEPTION 'Invoice VAT and net collectible must match the calculated values'; END IF;
 END LOOP;
 IF count_advance<>(CASE WHEN target>0 AND advance_dt IS NOT NULL THEN 1 ELSE 0 END) THEN RAISE EXCEPTION 'The schedule requires exactly one calculated advance invoice when applicable'; END IF;
 -- Actual invoices retain their recorded amount and issue date. Contract terms and rates cannot be overridden.
 FOR r IN SELECT value FROM jsonb_array_elements(coalesce(doc#>'{data,actual,billing}','[]'::jsonb)) WHERE value->>'kind' IN ('Issued invoice','Issued advance invoice') LOOP
  IF r ?| ARRAY['paymentBasis','paymentDays','collectionOverride','retentionOverride','retentionAmount','forecastCollectionDays'] THEN RAISE EXCEPTION 'Invoice payment and retention conditions come only from Budget Information'; END IF;
  IF nullif(r->>'vatRate','')::numeric IS DISTINCT FROM rate THEN RAISE EXCEPTION 'Invoice VAT rate must match Budget Information'; END IF;
  IF r->>'kind'='Issued advance invoice' THEN
   due:=nullif(r->>'date','')::date+project_budget_live.commercial_days(doc->>'advancePaymentDays');
   ret_due:=NULL;
  ELSE
   due:=project_budget_live.commercial_due(doc,r,doc->>'paymentBasis',project_budget_live.commercial_days(doc->>'paymentDays'),'paymentFixedDate');
   ret_due:=CASE WHEN ret_rate>0 THEN project_budget_live.commercial_due(doc,r,doc->>'retentionBasis',project_budget_live.commercial_days(doc->>'retentionDays'),'retentionFixedDate') ELSE NULL END;
   IF nullif(r->>'hold','')::numeric IS DISTINCT FROM ret_rate OR nullif(r->>'recoveryPct','')::numeric IS DISTINCT FROM rec_rate THEN RAISE EXCEPTION 'Invoice retention and recovery percentages must match Budget Information'; END IF;
   IF r->>'invoiceInputMode'='Percentage' THEN IF nullif(r->>'gross','')::numeric IS DISTINCT FROM round(net*project_budget_live.commercial_percent(r->>'billingPercent','Invoice progress percentage')/100,2) THEN RAISE EXCEPTION 'Actual invoice amount and progress percentage disagree'; END IF; END IF;
  END IF;
  IF due IS NULL OR due<nullif(r->>'date','')::date OR (r->>'kind'='Issued invoice' AND ret_rate>0 AND (ret_due IS NULL OR ret_due<nullif(r->>'date','')::date)) OR due IS DISTINCT FROM nullif(r->>'due','')::date OR ret_due IS DISTINCT FROM nullif(r->>'retentionDue','')::date THEN RAISE EXCEPTION 'Actual invoice due dates must follow Budget Information'; END IF;
 END LOOP;
 IF boq IS NULL AND treatment='Part of contract billing allocation' AND regular_total+target>net THEN RAISE EXCEPTION 'Regular invoices and included advance cannot exceed contract value';END IF;
 IF submitted AND regular_total>=net AND recovered<target AND ((boq IS NULL AND treatment='Recovered from later invoices') OR boq->>'advanceMode'='recoverable') THEN RAISE EXCEPTION 'The full invoice schedule has an unrecovered advance. Adjust the recovery percentage before submitting'; END IF;
END $function$;
COMMIT;
