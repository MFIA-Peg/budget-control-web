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
 return jsonb_build_object('configured',true,'can_edit',can_edit,'is_lead_budget',lead_budget.id=p_budget,'budget_version',lead_budget.version,'revision_id',r.id,'revision_version',r.edit_version,'matrix_version',coalesce(src.edit_version,0),'vat_rate',vat,'contract_value',r.value_before_vat,
 'phases',(select jsonb_agg(jsonb_build_object('code',p->>'code','name',p->>'name','billingPct',p->>'billingPct') order by ord) from jsonb_array_elements(phase_rows) with ordinality as t(p,ord)),
 'rows',case when b.document#>>'{projectLifecycle,pricingMethod}'='Unit Rate' or exists(select 1 from jsonb_array_elements(coalesce(b.document#>'{data,plan,billing}','[]')) x where x->>'invoiceInputMode'='PO Details') then coalesce((select jsonb_agg(jsonb_build_object('id',l.id,'line_ref',l.po_line_no,'item_code',l.item_code,'description',l.description,'unit',coalesce(l.unit,'LS'),'method',l.method,'quantity',coalesce(l.quantity,1),'item_rate',case when l.method='unit_rate' then coalesce(l.verified_rate,l.printed_rate) else l.amount end,'amount',l.amount,'phases',coalesce((select jsonb_object_agg(q.phase_code,q.quantity) from budget_boq_private.po_phase_quantity q where q.revision_id=r.id and q.line_id=l.id),'{}'::jsonb),'linked',exists(select 1 from budget_boq_private.allocation a where a.line_id=l.id) or exists(select 1 from budget_boq_private.work_item w where w.line_id=l.id) or exists(select 1 from budget_boq_private.bucket k where k.line_id=l.id)) order by l.id) from budget_boq_private.line l where l.revision_id=r.id),'[]') else '[]'::jsonb end);
end$function$;
commit;
