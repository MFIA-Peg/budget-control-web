-- Central project terms are the only source for regular/advance invoice calculations.
-- Existing budget records are not rewritten by this migration.
BEGIN;
CREATE OR REPLACE FUNCTION project_budget_live.validate_commercial_document(doc jsonb, submitted boolean DEFAULT false)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE net numeric; rate numeric; vat numeric; adv_rate numeric; rec_rate numeric; ret_rate numeric;
 target numeric; advance_dt date; advance_due date; rs jsonb; r jsonb; amt numeric; h numeric; a numeric;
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
 IF doc->>'advanceEnabled'='No' AND (adv_rate<>0 OR rec_rate<>0) OR doc->>'advanceEnabled'='Yes' AND (adv_rate<=0 OR rec_rate<=0) THEN RAISE EXCEPTION 'Invalid advance payment settings'; END IF;
 IF NOT coalesce((doc->>'paymentBasis')=ANY(basis_values),false) OR NOT coalesce((doc->>'retentionBasis')=ANY(basis_values),false) THEN RAISE EXCEPTION 'Invalid payment or retention basis'; END IF;
 PERFORM project_budget_live.commercial_days(doc->>'paymentDays'),project_budget_live.commercial_days(doc->>'retentionDays'),project_budget_live.commercial_days(doc->>'advancePaymentDays');
 IF net IS NULL OR rate IS NULL THEN RETURN; END IF;
 target:=round(net*adv_rate/100,2);
 advance_dt:=nullif(doc->>'advanceInvoiceDate','')::date;
 advance_due:=advance_dt+project_budget_live.commercial_days(doc->>'advancePaymentDays');
 rs:=coalesce(doc#>'{data,plan,billing}','[]'::jsonb);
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
   due:=project_budget_live.commercial_due(doc,r,payment_basis,payment_days,'paymentFixedDate');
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
  vat_line:=round(amt*rate/100,2);total:=amt+vat_line;
  IF nullif(r->>'vatRate','')::numeric IS DISTINCT FROM rate OR nullif(r->>'vatAmount','')::numeric IS DISTINCT FROM vat_line
   OR nullif(r->>'totalWithVat','')::numeric IS DISTINCT FROM total OR nullif(r->>'advanceVatApplied','')::numeric IS DISTINCT FROM adv_vat
   OR nullif(r->>'netCollectibleWithVat','')::numeric IS DISTINCT FROM total-h-a-adv_vat THEN RAISE EXCEPTION 'Invoice VAT and net collectible must match the calculated values'; END IF;
 END LOOP;
 IF count_advance<>(CASE WHEN target>0 AND advance_dt IS NOT NULL THEN 1 ELSE 0 END) THEN RAISE EXCEPTION 'The schedule requires exactly one calculated advance invoice when applicable'; END IF;
 -- Actual invoices retain their recorded amount and issue date. Contract terms and rates cannot be overridden.
 FOR r IN SELECT value FROM jsonb_array_elements(coalesce(doc#>'{data,actual,billing}','[]'::jsonb)) WHERE value->>'kind' IN ('Issued invoice','Issued advance invoice') LOOP
  IF r ?| ARRAY['paymentBasis','paymentDays','collectionOverride','retentionOverride','retentionAmount'] THEN RAISE EXCEPTION 'Invoice payment and retention conditions come only from Budget Information'; END IF;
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
 IF submitted AND regular_total>=net AND recovered<target THEN RAISE EXCEPTION 'The full invoice schedule has an unrecovered advance. Adjust the recovery percentage before submitting'; END IF;
END $function$;
NOTIFY pgrst,'reload schema';
COMMIT;

