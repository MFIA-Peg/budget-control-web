begin;
create or replace function budget_boq_private.guard_expected_invoice_details() returns trigger language plpgsql security definer set search_path='' as $$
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
end$$;

commit;
