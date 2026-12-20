-- Budget planning only. Existing budgets without a commercial version preserve their recorded values.
BEGIN;
CREATE OR REPLACE FUNCTION project_budget_live.commercial_percent(v text,label text, optional boolean DEFAULT false)
RETURNS numeric LANGUAGE plpgsql IMMUTABLE SET search_path='' AS $$
BEGIN
 IF nullif(v,'') IS NULL AND optional THEN RETURN NULL; END IF;
 IF coalesce(v,'') !~ '^[0-9]{1,3}(\.[0-9]{1,2})?$' OR v::numeric>100 THEN RAISE EXCEPTION '% must be 0–100%% (two decimals)',label USING ERRCODE='22023'; END IF;
 RETURN v::numeric;
END $$;
CREATE OR REPLACE FUNCTION project_budget_live.commercial_days(v text)
RETURNS integer LANGUAGE plpgsql IMMUTABLE SET search_path='' AS $$
BEGIN
 IF nullif(v,'') IS NULL THEN RETURN 0; END IF;
 IF v !~ '^[0-9]{1,4}$' OR v::integer>3650 THEN RAISE EXCEPTION 'Payment days must be 0–3650' USING ERRCODE='22023'; END IF;
 RETURN v::integer;
END $$;
CREATE OR REPLACE FUNCTION project_budget_live.commercial_due(doc jsonb,row_data jsonb,basis text,days integer,fixed_key text)
RETURNS date LANGUAGE sql IMMUTABLE SET search_path='' AS $$
 SELECT CASE basis WHEN 'Invoice date' THEN nullif(row_data->>'date','')::date+days
 WHEN 'Milestone date' THEN nullif(row_data->>'milestone','')::date+days
 WHEN 'Customer delivery' THEN nullif(doc->>'projectDelivery','')::date+days
 WHEN 'Project closure' THEN nullif(doc->>'projectEnd','')::date+days
 WHEN 'Fixed date' THEN nullif(doc->>fixed_key,'')::date ELSE NULL END
$$;
CREATE OR REPLACE FUNCTION project_budget_live.validate_commercial_document(doc jsonb,submitted boolean DEFAULT false)
RETURNS void LANGUAGE plpgsql SET search_path='' AS $$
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
   payment_basis:=coalesce(nullif(r->>'paymentBasis',''),doc->>'paymentBasis');
   IF NOT coalesce(payment_basis=ANY(basis_values),false) THEN RAISE EXCEPTION 'Invalid invoice payment basis'; END IF;
   payment_days:=project_budget_live.commercial_days(coalesce(nullif(r->>'paymentDays',''),doc->>'paymentDays'));
   due:=coalesce(nullif(r->>'collectionOverride','')::date,project_budget_live.commercial_due(doc,r,payment_basis,payment_days,'paymentFixedDate'));
   ret_due:=CASE WHEN ret_rate>0 THEN coalesce(nullif(r->>'retentionOverride','')::date,project_budget_live.commercial_due(doc,r,doc->>'retentionBasis',project_budget_live.commercial_days(doc->>'retentionDays'),'retentionFixedDate')) ELSE NULL END;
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
 IF submitted AND regular_total>=net AND recovered<target THEN RAISE EXCEPTION 'The full invoice schedule has an unrecovered advance. Adjust the recovery percentage before submitting'; END IF;
END $$;
REVOKE ALL ON FUNCTION project_budget_live.commercial_percent(text,text,boolean),project_budget_live.commercial_days(text),project_budget_live.commercial_due(jsonb,jsonb,text,integer,text),project_budget_live.validate_commercial_document(jsonb,boolean) FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE FUNCTION project_budget_live.commercial_document_guard()
RETURNS trigger LANGUAGE plpgsql SET search_path='' AS $$
BEGIN
 IF TG_OP='UPDATE' AND OLD.document->>'commercialTermsVersion'='1' AND NEW.document->>'commercialTermsVersion' IS DISTINCT FROM '1' THEN RAISE EXCEPTION 'Commercial terms cannot be removed from an upgraded budget'; END IF;
 PERFORM project_budget_live.validate_commercial_document(NEW.document,NEW.stage IN ('submitted','reviewed','procurement_reviewed','approved'));
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION project_budget_live.commercial_document_guard() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER budget_commercial_document_guard BEFORE INSERT OR UPDATE OF document,stage ON project_budget_live.budgets FOR EACH ROW EXECUTE FUNCTION project_budget_live.commercial_document_guard();

CREATE OR REPLACE FUNCTION project_budget_live.validate_billing(lane text, rs jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE r jsonb; tx_date date; due date; effective_due date; k text; ref text; link text; states jsonb:='{}'::jsonb; st jsonb;
 gross numeric; held numeric; recovering numeric; credit numeric; cash numeric; open_amount numeric; pool numeric:=0; inc numeric;
BEGIN
 IF jsonb_array_length(rs)>500 THEN RAISE EXCEPTION 'A billing register is limited to 500 entries'; END IF;
 IF EXISTS(SELECT 1 FROM jsonb_array_elements(rs) x GROUP BY project_budget_live.norm(x->>'invoice') HAVING count(*)>1) THEN RAISE EXCEPTION 'Invoice and receipt references must be unique'; END IF;
 FOR r IN SELECT value FROM jsonb_array_elements(rs) LOOP
   k:=coalesce(r->>'kind','');ref:=project_budget_live.norm(r->>'invoice');gross:=round(project_budget_live.num(r->>'gross'),2);
   tx_date:=project_budget_live.dt(r->>'date');
   IF ref='' OR length(ref)>300 OR (k<>'Apply advance' AND gross<=0) THEN RAISE EXCEPTION 'Enter a valid billing reference and amount'; END IF;
   IF lane='plan' THEN
     IF k NOT IN ('Invoice','Advance expected','Retention release') THEN RAISE EXCEPTION 'Invalid planned billing type'; END IF;
     IF k='Invoice' THEN
       held:=round(gross*project_budget_live.num(r->>'hold')/100,2);
       recovering:=round(project_budget_live.num(r->>'advance'),2);
       due:=project_budget_live.dt(r->>'retentionDue');
       effective_due:=project_budget_live.dt(r->>'due');
       IF effective_due IS NULL AND r->>'basis'='After invoice' THEN effective_due:=tx_date+project_budget_live.num(r->>'creditDays')::int;
       ELSIF effective_due IS NULL AND r->>'basis'='After milestone' THEN effective_due:=project_budget_live.dt(r->>'milestone')+project_budget_live.num(r->>'creditDays')::int; END IF;
       IF tx_date IS NULL OR held+recovering>gross OR due<tx_date OR effective_due<tx_date THEN RAISE EXCEPTION 'Invalid planned invoice dates, retention or advance recovery'; END IF;
     ELSIF k='Advance expected' THEN
       due:=project_budget_live.dt(r->>'due');
       IF coalesce(due,tx_date) IS NULL OR due<tx_date THEN RAISE EXCEPTION 'Invalid advance date'; END IF;
     ELSIF r ? 'due' THEN PERFORM project_budget_live.dt(r->>'due'); END IF;
     CONTINUE;
   END IF;
   IF tx_date IS NULL OR k NOT IN ('Issued invoice','Issued advance invoice','Actual receipt','Advance received','Retention collected','Apply advance') THEN RAISE EXCEPTION 'Invalid actual billing type or date'; END IF;
   IF k IN ('Issued invoice','Issued advance invoice') THEN
     held:=CASE WHEN k='Issued advance invoice' THEN 0 WHEN nullif(r->>'retentionAmount','') IS NOT NULL THEN project_budget_live.num(r->>'retentionAmount') ELSE gross*project_budget_live.num(r->>'hold')/100 END;
     held:=round(held,2);due:=project_budget_live.dt(r->>'retentionDue');
     IF held>gross OR due<tx_date THEN RAISE EXCEPTION 'Invalid actual invoice retention'; END IF;
     IF r ? 'recoveryPct' AND (coalesce(r->>'recoveryPct','') !~ '^[0-9]{1,3}(\.[0-9]{1,2})?$' OR project_budget_live.num(r->>'recoveryPct')>100) THEN RAISE EXCEPTION 'Invalid advance recovery percentage'; END IF;
     IF r ? 'vatRate' AND (coalesce(r->>'vatRate','') !~ '^[0-9]{1,3}(\.[0-9]{1,2})?$' OR project_budget_live.num(r->>'vatRate')>100) THEN RAISE EXCEPTION 'Invalid invoice VAT rate'; END IF;
     states:=jsonb_set(states,ARRAY[ref],jsonb_build_object('kind',k,'date',tx_date,'gross',gross,'held',held,'cash',0,'applied',0,'retention_paid',0,'recovery_cap',CASE WHEN r ? 'recoveryPct' THEN round(gross*project_budget_live.num(r->>'recoveryPct')/100,2) ELSE gross END));
   END IF;
 END LOOP;
 IF lane='plan' THEN RETURN; END IF;
 FOR r IN SELECT x.value FROM jsonb_array_elements(rs) WITH ORDINALITY x(value,ord)
   WHERE x.value->>'kind' NOT IN ('Issued invoice','Issued advance invoice')
   ORDER BY x.value->>'date',CASE WHEN (states->project_budget_live.norm(x.value->>'link')->>'kind')='Issued advance invoice' AND x.value->>'kind' IN ('Actual receipt','Advance received') THEN 0 ELSE 1 END,x.ord
 LOOP
   k:=r->>'kind';link:=project_budget_live.norm(r->>'link');st:=states->link;
   IF st IS NULL OR project_budget_live.dt(r->>'date') < project_budget_live.dt(st->>'date') THEN RAISE EXCEPTION 'Each collection must link to a valid invoice dated on or before the collection'; END IF;
   cash:=round(project_budget_live.num(r->>'gross'),2);
   gross:=(st->>'gross')::numeric;held:=(st->>'held')::numeric;
   IF st->>'kind'='Issued advance invoice' THEN
     inc:=(st->>'cash')::numeric+cash;
     IF k NOT IN ('Actual receipt','Advance received') OR inc>gross THEN RAISE EXCEPTION 'Advance collection exceeds or does not match its invoice'; END IF;
     pool:=pool+cash;st:=jsonb_set(st,'{cash}',to_jsonb(inc));
   ELSIF k='Retention collected' THEN
     inc:=(st->>'retention_paid')::numeric+cash;
     IF inc>held THEN RAISE EXCEPTION 'Retention collection exceeds retained amount'; END IF;
     st:=jsonb_set(st,'{retention_paid}',to_jsonb(inc));
   ELSE
     IF k='Advance received' THEN RAISE EXCEPTION 'Link advance receipts to an advance invoice'; END IF;
     IF k='Apply advance' THEN cash:=0; END IF;
     open_amount:=gross-held-(st->>'cash')::numeric-(st->>'applied')::numeric;
     IF cash>open_amount THEN RAISE EXCEPTION 'Collection exceeds the remaining invoice balance'; END IF;
     credit:=least(pool,open_amount-cash,greatest(0,(st->>'recovery_cap')::numeric-(st->>'applied')::numeric));
     IF k='Apply advance' AND credit<=0 THEN RAISE EXCEPTION 'No collected advance is available'; END IF;
     pool:=pool-credit;
     st:=jsonb_set(jsonb_set(st,'{cash}',to_jsonb((st->>'cash')::numeric+cash)),'{applied}',to_jsonb((st->>'applied')::numeric+credit));
   END IF;
   states:=jsonb_set(states,ARRAY[link],st);
 END LOOP;
END $function$;
NOTIFY pgrst,'reload schema';
COMMIT;
