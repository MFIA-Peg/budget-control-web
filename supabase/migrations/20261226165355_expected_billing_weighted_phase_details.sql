begin;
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
 IF boq IS NULL AND treatment='Part of contract billing allocation' AND regular_total+target>net THEN RAISE EXCEPTION 'Regular invoices and included advance cannot exceed contract value';END IF;
 IF submitted AND regular_total>=net AND recovered<target AND ((boq IS NULL AND treatment='Recovered from later invoices') OR boq->>'advanceMode'='recoverable') THEN RAISE EXCEPTION 'The full invoice schedule has an unrecovered advance. Adjust the recovery percentage before submitting'; END IF;
END $function$

;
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
END $function$
;
-- Planned invoice quantities reference the canonical PO lines only. Server derives
-- gross values and independently checks ceilings, phase ownership and duplicates.
create function budget_boq_private.guard_expected_invoice_details() returns trigger language plpgsql security definer set search_path='' as $$
declare doc jsonb:=new.document; rows jsonb; row jsonb; detail jsonb; c budget_boq_private.contract; r budget_boq_private.revision; src budget_boq_private.po_phase_source; sb project_budget_live.budgets;l budget_boq_private.line; ph jsonb; po bigint; q numeric; gross numeric; total numeric:=0; adv numeric; cap numeric; stage_limit numeric; used numeric; qty_map jsonb:='{}'; stage_map jsonb:='{}'; k text;sk text; seen text[]; eid bigint; other_line record; owner_dep bigint;mode text;ph_code text;phase_pct numeric;phase_amounts jsonb;line_value numeric;
begin
 if exists(select from jsonb_array_elements(coalesce(doc#>'{data,actual,billing}','[]')) x where x->>'invoiceInputMode' in ('PO Details','Contract Percentage') or x ? 'poInvoiceItems') then raise exception 'Expected PO details cannot be used as an actual invoice';end if;
 if tg_op='UPDATE' and old.document#>'{projectLifecycle,phases}' is distinct from new.document#>'{projectLifecycle,phases}' then
   if exists(select 1 from jsonb_array_elements(coalesce(old.document#>'{data,plan,billing}','[]')) rr cross join lateral jsonb_array_elements(case when jsonb_typeof(rr->'poInvoiceItems')='array' then rr->'poInvoiceItems' else '[]'::jsonb end) dd left join lateral (select x from jsonb_array_elements(coalesce(old.document#>'{projectLifecycle,phases}','[]')) x where x->>'code'=dd->>'phaseCode') op on true left join lateral (select x from jsonb_array_elements(coalesce(new.document#>'{projectLifecycle,phases}','[]')) x where x->>'code'=dd->>'phaseCode') np on true where (op.x->>'billingPct',op.x->>'executorDepartmentId',op.x->>'code') is distinct from (np.x->>'billingPct',np.x->>'executorDepartmentId',np.x->>'code')) then raise exception 'Reconcile expected invoices before changing the linked phase billing percentage or executing department';end if;
   if exists(select 1 from budget_boq_private.po_phase_source psrc join budget_boq_private.revision rv on rv.id=psrc.revision_id join budget_boq_private.contract ct on ct.id=rv.contract_id join project_budget_live.budgets b on b.workflow_company_id=ct.company_id and b.reference_project_id=ct.project_id and ((ct.order_id is not null and coalesce(b.reference_order_id,b.source_order_id)=ct.order_id) or (ct.order_id is null and b.id=ct.preliminary_budget_id)) cross join lateral jsonb_array_elements(coalesce(b.document#>'{data,plan,billing}','[]')) br cross join lateral jsonb_array_elements(case when jsonb_typeof(br->'poInvoiceItems')='array' then br->'poInvoiceItems' else '[]'::jsonb end) d
   left join lateral (select x from jsonb_array_elements(coalesce(old.document#>'{projectLifecycle,phases}','[]')) x where x->>'code'=d->>'phaseCode') oldph on true
   left join lateral (select x from jsonb_array_elements(coalesce(new.document#>'{projectLifecycle,phases}','[]')) x where x->>'code'=d->>'phaseCode') newph on true
   where psrc.budget_id=new.id and b.stage<>'archived' and br->>'poRevisionId'=rv.id::text and (oldph.x->>'billingPct',oldph.x->>'executorDepartmentId',oldph.x->>'code') is distinct from (newph.x->>'billingPct',newph.x->>'executorDepartmentId',newph.x->>'code')) then raise exception 'Reconcile expected invoices before changing the linked phase billing percentage or executing department';end if;
 end if;
 if tg_op='UPDATE' and old.document#>'{data,plan,billing}' is not distinct from new.document#>'{data,plan,billing}' and old.document->>'expectedBillingVersion' is not distinct from new.document->>'expectedBillingVersion' and old.document->>'projectValueBeforeVat' is not distinct from new.document->>'projectValueBeforeVat' and old.document->>'advanceTreatment' is not distinct from new.document->>'advanceTreatment' and old.document->>'advancePct' is not distinct from new.document->>'advancePct' and old.document->>'advanceEnabled' is not distinct from new.document->>'advanceEnabled' and old.document#>'{projectLifecycle,phases}' is not distinct from new.document#>'{projectLifecycle,phases}' then return new;end if;
 rows:=coalesce(doc#>'{data,plan,billing}','[]');
 if doc->>'expectedBillingVersion' is distinct from '1' and not exists(select from jsonb_array_elements(rows) x where x->>'invoiceInputMode' in ('PO Details','Contract Percentage') or x ? 'poInvoiceItems') then return new;end if;
 if doc ? 'boqPlan' then raise exception 'Use existing approved BOQ forecasting for a BOQ-linked budget';end if;
 if doc->>'commercialTermsVersion' is distinct from '1' or jsonb_array_length(rows)>120 then raise exception 'Expected billing requires saved contract terms and up to 120 invoices';end if;

 total:=coalesce((select sum(nullif(x->>'gross','')::numeric) from jsonb_array_elements(rows) x where x->>'kind'='Invoice'),0);
 adv:=coalesce((select sum(nullif(x->>'gross','')::numeric) from jsonb_array_elements(rows) x where x->>'kind'='Advance expected'),0);
 cap:=nullif(doc->>'projectValueBeforeVat','')::numeric;
 if cap is null or cap<0 or total>cap-(case when doc->>'advanceTreatment'='Part of contract billing allocation' then adv else 0 end) then raise exception 'Expected invoice values exceed the budget contract allocation';end if;
 po:=coalesce(new.reference_order_id,new.source_order_id);
 select * into c from budget_boq_private.contract x where x.company_id=new.workflow_company_id and x.project_id=new.reference_project_id and ((po is not null and x.order_id=po) or (po is null and x.preliminary_budget_id=new.id));
 select * into r from budget_boq_private.revision x where x.contract_id=c.id and x.state in ('draft','approved') order by (x.state='approved') desc,x.revision_no desc limit 1 for update;
 if r.id is null then
  if exists(select from jsonb_array_elements(rows) x where x->>'invoiceInputMode' in ('PO Details','Contract Percentage') or x ? 'poInvoiceItems') then raise exception 'Define contract quantities before expected invoice details';end if;return new;
 end if;
 -- Full client order ceiling applies independently of department budget allocation.
 select coalesce(sum(case when x->>'kind'='Invoice' or (x->>'kind'='Advance expected' and b.document->>'advanceTreatment'='Part of contract billing allocation') then nullif(x->>'gross','')::numeric else 0 end),0) into used from project_budget_live.budgets b cross join lateral jsonb_array_elements(coalesce(b.document#>'{data,plan,billing}','[]')) x where b.id<>new.id and b.workflow_company_id=new.workflow_company_id and b.reference_project_id=new.reference_project_id and b.stage<>'archived' and ((po is not null and coalesce(b.reference_order_id,b.source_order_id)=po) or (po is null and b.id=c.preliminary_budget_id));
 if used+total+(case when doc->>'advanceTreatment'='Part of contract billing allocation' then adv else 0 end)>r.value_before_vat then raise exception 'Expected invoices across departments exceed the value of the client PO';end if;
 for row in select value from jsonb_array_elements(rows) where value->>'invoiceInputMode'='Contract Percentage' loop
  if row->>'kind'<>'Invoice' or row->>'poRevisionId' is distinct from r.id::text or nullif(row->>'gross','')::numeric is distinct from round(r.value_before_vat*project_budget_live.commercial_percent(row->>'contractBillingPercent','Contract invoice percentage')/100,2) then raise exception 'Invoice percentage must match the full registered PO value';end if;
 end loop;
 if not exists(select from jsonb_array_elements(rows) x where x->>'invoiceInputMode'='PO Details' or x ? 'poInvoiceItems') then return new;end if;
 select * into src from budget_boq_private.po_phase_source where revision_id=r.id;
 if src.revision_id is null then raise exception 'Save planned PO phase quantities before expected billing details';end if;
 select * into sb from project_budget_live.budgets where id=src.budget_id;
 if sb.id=new.id then sb:=new;end if;
 if sb.workflow_company_id is distinct from new.workflow_company_id or sb.reference_project_id is distinct from new.reference_project_id or coalesce(sb.reference_order_id,sb.source_order_id) is distinct from po then raise exception 'PO details outside budget scope' using errcode='42501';end if;
 for row in select value from jsonb_array_elements(rows) loop
  if row->>'invoiceInputMode' is distinct from 'PO Details' then if row ? 'poInvoiceItems' then raise exception 'Remove PO invoice details before using percentage billing';end if;continue;end if;
  if row->>'kind'<>'Invoice' or row->>'poRevisionId' is distinct from r.id::text or jsonb_typeof(row->'poInvoiceItems') is distinct from 'array' or jsonb_array_length(row->'poInvoiceItems') not between 1 and 10000 or jsonb_typeof(row->'phaseIds') is distinct from 'array' then raise exception 'Invalid expected invoice detail or stale PO revision';end if;
  gross:=0;seen:='{}';phase_amounts:='{}';
  for detail in select value from jsonb_array_elements(row->'poInvoiceItems') loop
   if jsonb_typeof(detail) is distinct from 'object' or coalesce(detail->>'lineId','') !~ '^[0-9]{1,18}$' or coalesce(detail->>'quantity','') !~ '^[0-9]{1,13}(\.[0-9]{1,6})?$' then raise exception 'Invalid expected item quantity';end if;
   eid:=(detail->>'lineId')::bigint;q:=(detail->>'quantity')::numeric;k:=eid::text;ph_code:=detail->>'phaseCode';sk:=ph_code||':'||k;
   select p into ph from jsonb_array_elements(coalesce(sb.document#>'{projectLifecycle,phases}','[]')) p where p->>'code'=ph_code;
   if ph is null then raise exception 'Select a defined PO phase';end if;
   owner_dep:=budget_boq_private.po_phase_owner(ph,sb.workflow_owner_department_id);
   if owner_dep is distinct from new.workflow_owner_department_id then raise exception 'Invoice details must belong to the executing department' using errcode='42501';end if;
   phase_pct:=project_budget_live.commercial_percent(ph->>'billingPct','Phase billing percentage');
   if phase_pct<=0 or sk=any(seen) or q<=0 then raise exception 'Duplicate invoice item, invalid quantity or missing phase billing percentage';end if;seen:=array_append(seen,sk);
   if not exists(select 1 from jsonb_array_elements(coalesce(row->'phaseIds','[]')) code where code#>>'{}'=ph_code) then raise exception 'Invoice phase summary does not match invoice items';end if;
   select * into l from budget_boq_private.line x where x.id=eid and x.revision_id=r.id;
   if not found then raise exception 'Invoice item is not on the authorized PO';end if;
   if l.method<>'unit_rate' and q<>1 then raise exception 'Fixed contract item quantity must be one';end if;
   select x.quantity into stage_limit from budget_boq_private.po_phase_quantity x where x.revision_id=r.id and x.line_id=eid and x.phase_code=ph_code;
   if not found or q>stage_limit or q>coalesce(l.quantity,1) then raise exception 'Invoice item quantity exceeds planned phase quantity';end if;
   qty_map:=jsonb_set(qty_map,array[k],to_jsonb(coalesce((qty_map->>k)::numeric,0)+q));stage_map:=jsonb_set(stage_map,array[sk],to_jsonb(coalesce((stage_map->>sk)::numeric,0)+q));
   if (stage_map->>sk)::numeric>stage_limit then raise exception 'Expected quantity exceeds phase quantity across invoices';end if;
   line_value:=round(q*(case when l.method='unit_rate' then coalesce(l.verified_rate,l.printed_rate) else l.amount end)*phase_pct/100,2);gross:=gross+line_value;phase_amounts:=jsonb_set(phase_amounts,array[ph_code],to_jsonb(coalesce((phase_amounts->>ph_code)::numeric,0)+line_value));
  end loop;
  if row->>'phaseId' is distinct from (row->'phaseIds'->>0) or exists(select 1 from jsonb_array_elements(coalesce(row->'phaseIds','[]')) code where not exists(select 1 from jsonb_array_elements(row->'poInvoiceItems') d where d->>'phaseCode'=code#>>'{}')) then raise exception 'Invoice phase summary does not match invoice items';end if;
  if row->'phaseAmounts' is distinct from phase_amounts or gross<=0 or nullif(row->>'gross','')::numeric is distinct from gross then raise exception 'Invoice total must match ordered item rates and expected quantities';end if;
 end loop;
 -- Serialize by revision and include all other non-archived budgets of this exact PO.
 for detail in select d.value from project_budget_live.budgets b cross join lateral jsonb_array_elements(coalesce(b.document#>'{data,plan,billing}','[]')) x cross join lateral jsonb_array_elements(case when jsonb_typeof(x->'poInvoiceItems')='array' then x->'poInvoiceItems' else '[]'::jsonb end) d where b.id<>new.id and b.workflow_company_id=new.workflow_company_id and b.reference_project_id=new.reference_project_id and coalesce(b.reference_order_id,b.source_order_id) is not distinct from po and b.stage<>'archived' and x->>'poRevisionId'=r.id::text loop
  sk:=(detail->>'phaseCode')||':'||(detail->>'lineId');if stage_map ? sk then stage_map:=jsonb_set(stage_map,array[sk],to_jsonb((stage_map->>sk)::numeric+(detail->>'quantity')::numeric));end if;
 end loop;
 for sk,q in select key,value::numeric from jsonb_each_text(stage_map) loop
  select quantity into cap from budget_boq_private.po_phase_quantity where revision_id=r.id and line_id=split_part(sk,':',2)::bigint and phase_code=split_part(sk,':',1);
  if cap is null or q>cap then raise exception 'Total expected billable quantity exceeds the planned phase quantity';end if;
 end loop;
 return new;
end$$;
create trigger guard_expected_invoice_details before insert or update of document on project_budget_live.budgets for each row execute function budget_boq_private.guard_expected_invoice_details();
revoke all on function budget_boq_private.guard_expected_invoice_details() from public,anon,authenticated,service_role;
create function budget_boq_private.guard_expected_billing_contract_line() returns trigger language plpgsql security definer set search_path='' as $$
declare linked boolean;
begin
 if tg_op='UPDATE' and (old.method,old.quantity,old.printed_rate,old.verified_rate,old.amount,old.unit) is not distinct from (new.method,new.quantity,new.printed_rate,new.verified_rate,new.amount,new.unit) then return new;end if;
 select exists(select 1 from budget_boq_private.revision rv join budget_boq_private.contract ct on ct.id=rv.contract_id join project_budget_live.budgets b on b.workflow_company_id=ct.company_id and b.reference_project_id=ct.project_id and ((ct.order_id is not null and coalesce(b.reference_order_id,b.source_order_id)=ct.order_id) or (ct.order_id is null and b.id=ct.preliminary_budget_id)) cross join lateral jsonb_array_elements(coalesce(b.document#>'{data,plan,billing}','[]')) r cross join lateral jsonb_array_elements(case when jsonb_typeof(r->'poInvoiceItems')='array' then r->'poInvoiceItems' else '[]'::jsonb end) d where rv.id=old.revision_id and b.stage<>'archived' and r->>'poRevisionId'=old.revision_id::text and d->>'lineId'=old.id::text) into linked;
 if linked then raise exception 'Reconcile expected invoice quantities before changing the linked contract price, unit or quantity';end if;return case when tg_op='DELETE' then old else new end;
end$$;
create trigger guard_expected_billing_contract_line before update or delete on budget_boq_private.line for each row execute function budget_boq_private.guard_expected_billing_contract_line();
create function budget_boq_private.guard_expected_billing_phase_quantity() returns trigger language plpgsql security definer set search_path='' as $$
declare rid bigint;lid bigint;ph text;used numeric;planned numeric;
begin
 rid:=case when tg_op='DELETE' then old.revision_id else new.revision_id end;lid:=case when tg_op='DELETE' then old.line_id else new.line_id end;ph:=case when tg_op='DELETE' then old.phase_code else new.phase_code end;
 select coalesce(sum((d->>'quantity')::numeric),0) into used from budget_boq_private.revision rv join budget_boq_private.contract ct on ct.id=rv.contract_id join project_budget_live.budgets b on b.workflow_company_id=ct.company_id and b.reference_project_id=ct.project_id and ((ct.order_id is not null and coalesce(b.reference_order_id,b.source_order_id)=ct.order_id) or (ct.order_id is null and b.id=ct.preliminary_budget_id)) cross join lateral jsonb_array_elements(coalesce(b.document#>'{data,plan,billing}','[]')) r cross join lateral jsonb_array_elements(case when jsonb_typeof(r->'poInvoiceItems')='array' then r->'poInvoiceItems' else '[]'::jsonb end) d where rv.id=rid and b.stage<>'archived' and r->>'poRevisionId'=rid::text and d->>'phaseCode'=ph and d->>'lineId'=lid::text;
 select q.quantity into planned from budget_boq_private.po_phase_quantity q where q.revision_id=rid and q.line_id=lid and q.phase_code=ph;if used>coalesce(planned,0) then raise exception 'Reconcile expected invoice quantities before reducing this phase quantity';end if;return null;
end$$;
create constraint trigger guard_expected_billing_phase_quantity after insert or update or delete on budget_boq_private.po_phase_quantity deferrable initially deferred for each row execute function budget_boq_private.guard_expected_billing_phase_quantity();
revoke all on function budget_boq_private.guard_expected_billing_contract_line(),budget_boq_private.guard_expected_billing_phase_quantity() from public,anon,authenticated,service_role;

commit;
