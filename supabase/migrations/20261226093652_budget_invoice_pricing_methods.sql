-- Independent pricing rules for newly configured phased budgets.
-- Existing documents and all grants, roles, and approval workflows are unchanged.
BEGIN;
CREATE FUNCTION project_budget_live.validate_invoice_pricing(doc jsonb)
RETURNS void LANGUAGE plpgsql SET search_path='' AS $$
DECLARE l jsonb:=doc->'projectLifecycle'; method text:=l->>'pricingMethod';
  ln text; r jsonb; fixed_base numeric; total numeric; fixed_pct numeric; fixed_total numeric;
  qty numeric; rate numeric; fixed_value numeric; unit_value numeric; value_expected numeric;
  has_unit boolean;
BEGIN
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
END $$;
CREATE FUNCTION project_budget_live.guard_invoice_pricing() RETURNS trigger
LANGUAGE plpgsql SET search_path='' AS $$
DECLARE old_method text; new_method text:=NEW.document#>>'{projectLifecycle,pricingMethod}';
BEGIN
 IF TG_OP='UPDATE' THEN
  old_method:=OLD.document#>>'{projectLifecycle,pricingMethod}';
  IF coalesce(old_method,'')<>'' AND coalesce(new_method,'')='' AND NEW.document->>'type'<>'Build & Operate / Monthly Rental' THEN
   RAISE EXCEPTION 'Invoice pricing method cannot be removed'; END IF;
  IF old_method IS DISTINCT FROM new_method AND EXISTS (
   SELECT 1 FROM jsonb_array_elements(coalesce(OLD.document#>'{data,plan,billing}','[]'::jsonb)||coalesce(OLD.document#>'{data,actual,billing}','[]'::jsonb)) x
     WHERE x->>'kind' IN ('Invoice','Issued invoice')
  ) THEN RAISE EXCEPTION 'Reconcile existing invoices before changing invoice pricing method'; END IF;
 END IF;
 IF new_method='Mixed' AND NEW.stage IN ('submitted','reviewed','procurement_reviewed','approved')
   AND nullif(NEW.document#>>'{projectLifecycle,fixedContractValue}','') IS NULL THEN RAISE EXCEPTION 'Define fixed contract portion before submission'; END IF;
 PERFORM project_budget_live.validate_invoice_pricing(NEW.document);
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION project_budget_live.validate_invoice_pricing(jsonb),project_budget_live.guard_invoice_pricing() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER budget_invoice_pricing_guard BEFORE INSERT OR UPDATE OF document,stage ON project_budget_live.budgets
 FOR EACH ROW EXECUTE FUNCTION project_budget_live.guard_invoice_pricing();
COMMIT;
