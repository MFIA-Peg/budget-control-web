begin;
CREATE OR REPLACE FUNCTION public.project_budget_po_quantity_matrix(p_budget uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare b project_budget_live.budgets; lead_budget project_budget_live.budgets;c budget_boq_private.contract;r budget_boq_private.revision;src budget_boq_private.po_phase_source;lead_dep bigint;fin boolean;co uuid;po bigint;phase_rows jsonb;vat numeric;can_edit boolean;
begin
 perform budget_v2.require_operations_identity();perform project_budget_live.workflow_actor_session();
 if auth.uid() is null then raise exception 'Authentication required' using errcode='42501';end if;
 b:=budget_boq_private.require_budget(p_budget);co:=b.workflow_company_id;po:=coalesce(b.reference_order_id,b.source_order_id);
 fin:=workspace_org_private.shared_data_finance(co);
 if not(fin or workspace_org_private.shared_data_can(co,'customers','read')) then raise exception 'Client PO quantities require purchase order read permission' using errcode='42501';end if;
 if po is not null then select o.primary_department_id into lead_dep from budget_v2.orders o where o.id=po and o.project_id=b.reference_project_id and workspace_org_private.shared_project_order_company(o.id)=co;else lead_dep:=b.workflow_owner_department_id;end if;
 if lead_dep is null then raise exception 'Client PO primary department not found';end if;
 select * into c from budget_boq_private.contract x where x.company_id=co and x.project_id=b.reference_project_id and ((po is not null and x.order_id=po) or (po is null and x.preliminary_budget_id=p_budget));
 select * into r from budget_boq_private.revision x where x.contract_id=c.id and x.state in('draft','approved') order by (x.state='approved') desc,x.revision_no desc limit 1;
 select * into src from budget_boq_private.po_phase_source x where x.revision_id=r.id;
 if src.budget_id is not null then select * into lead_budget from project_budget_live.budgets x where x.id=src.budget_id;
 elsif b.workflow_owner_department_id=lead_dep then lead_budget:=b;
 else return jsonb_build_object('configured',false,'reason','Define the purchase order phases in the primary department budget first.');end if;
 if lead_budget.workflow_company_id is distinct from co or lead_budget.reference_project_id is distinct from b.reference_project_id or coalesce(lead_budget.reference_order_id,lead_budget.source_order_id) is distinct from po or lead_budget.workflow_owner_department_id is distinct from lead_dep or lead_budget.stage='archived' then raise exception 'PO phase definition is outside this purchase order' using errcode='42501';end if;
 phase_rows:=coalesce(lead_budget.document#>'{projectLifecycle,phases}','[]');
 if jsonb_array_length(phase_rows)=0 then return jsonb_build_object('configured',false,'reason','Define and save the execution phases first.');end if;
 vat:=nullif(lead_budget.document->>'projectVatRate','')::numeric;
 if vat is null or vat<0 or vat>100 then return jsonb_build_object('configured',false,'reason','Save the VAT rate in Budget Information first.');end if;
 can_edit:=b.document#>>'{projectLifecycle,pricingMethod}'='Unit Rate' and lead_budget.id=p_budget and lead_budget.stage='draft' and (r.id is null or r.state='draft') and (fin or workspace_org_private.shared_data_can(co,'customers','edit'));
 return jsonb_build_object('configured',true,'can_edit',can_edit,'budget_version',lead_budget.version,'revision_id',r.id,'revision_version',r.edit_version,'matrix_version',coalesce(src.edit_version,0),'vat_rate',vat,'contract_value',r.value_before_vat,
 'phases',(select jsonb_agg(jsonb_build_object('code',p->>'code','name',p->>'name') order by ord) from jsonb_array_elements(phase_rows) with ordinality as t(p,ord)),
 'rows',case when b.document#>>'{projectLifecycle,pricingMethod}'='Unit Rate' or exists(select 1 from jsonb_array_elements(coalesce(b.document#>'{data,plan,billing}','[]')) x where x->>'invoiceInputMode'='PO Details') then coalesce((select jsonb_agg(jsonb_build_object('id',l.id,'line_ref',l.po_line_no,'item_code',l.item_code,'description',l.description,'unit',coalesce(l.unit,'LS'),'method',l.method,'quantity',coalesce(l.quantity,1),'item_rate',case when l.method='unit_rate' then coalesce(l.verified_rate,l.printed_rate) else l.amount end,'amount',l.amount,'phases',coalesce((select jsonb_object_agg(q.phase_code,q.quantity) from budget_boq_private.po_phase_quantity q where q.revision_id=r.id and q.line_id=l.id),'{}'::jsonb),'linked',exists(select 1 from budget_boq_private.allocation a where a.line_id=l.id) or exists(select 1 from budget_boq_private.work_item w where w.line_id=l.id) or exists(select 1 from budget_boq_private.bucket k where k.line_id=l.id)) order by l.id) from budget_boq_private.line l where l.revision_id=r.id),'[]') else '[]'::jsonb end);
end$function$;
CREATE OR REPLACE FUNCTION budget_boq_private.guard_expected_invoice_details()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare doc jsonb:=new.document; rows jsonb; row jsonb; detail jsonb; c budget_boq_private.contract; r budget_boq_private.revision; src budget_boq_private.po_phase_source; sb project_budget_live.budgets;l budget_boq_private.line; ph jsonb; po bigint; q numeric; gross numeric; total numeric:=0; adv numeric; cap numeric; stage_limit numeric; used numeric; qty_map jsonb:='{}'; stage_map jsonb:='{}'; k text;sk text; seen text[]; eid bigint; other_line record; owner_dep bigint;mode text;ph_code text;phase_pct numeric;phase_amounts jsonb;line_value numeric;
begin
 if doc#>>'{projectLifecycle,billingTiming}' is not null and doc#>>'{projectLifecycle,billingTiming}' not in ('Monthly / Periodic','Milestone / Progress') then raise exception 'Choose Monthly / Periodic or Milestone / Progress billing schedule';end if;
 if doc#>>'{projectLifecycle,pricingMethod}' is distinct from 'Unit Rate' then
  if exists(select 1 from jsonb_array_elements(coalesce(doc#>'{data,plan,billing}','[]')) x where x->>'invoiceInputMode'='PO Details' and (tg_op='INSERT' or not exists(select 1 from jsonb_array_elements(coalesce(case when tg_op='UPDATE' then old.document#>'{data,plan,billing}' end,'[]')) prior where prior=x))) then raise exception 'Contract item quantities in expected invoices require Unit Rate pricing';end if;
 end if;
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
   if phase_pct<0 or sk=any(seen) or q<=0 then raise exception 'Duplicate invoice item, invalid quantity or missing phase billing percentage';end if;seen:=array_append(seen,sk);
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
end$function$;
commit;
