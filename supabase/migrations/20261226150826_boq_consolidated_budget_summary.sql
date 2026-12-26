-- Consolidated BOQ report from Budget Information. No data duplication or writes.
begin;
create function public.project_budget_boq_budget_summary(p_budget uuid,p_after text default null,p_limit int default 100)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare b project_budget_live.budgets;c budget_boq_private.contract;r budget_boq_private.revision;finance boolean;dep bigint;control jsonb;phase_result jsonb;begin
 perform budget_v2.require_operations_identity();perform project_budget_live.workflow_actor_session();
 b:=budget_boq_private.require_budget(p_budget);
 if p_limit is null or p_limit not between 1 and 100 then raise exception 'Invalid report page';end if;
 select * into c from budget_boq_private.contract x where x.company_id=b.workflow_company_id and x.project_id=b.reference_project_id and ((x.order_id is not null and x.order_id=coalesce(b.reference_order_id,b.source_order_id)) or (x.order_id is null and x.preliminary_budget_id=b.id));
 if not found then return jsonb_build_object('configured',false);end if;
 select * into r from budget_boq_private.revision v where v.contract_id=c.id and v.state in ('draft','approved') order by (v.state='approved') desc,v.revision_no desc limit 1;if not found then return jsonb_build_object('configured',false);end if;
 finance:=workspace_org_private.shared_data_finance(c.company_id);
 if not finance then dep:=b.workflow_owner_department_id;if dep is null then raise exception 'Department scope required' using errcode='42501';end if;end if;
 control:=public.project_budget_boq_control_summary(r.id,case when finance then null else p_budget end);
 control:=control||jsonb_build_object('rows',coalesce((select jsonb_agg(x.value||jsonb_build_object('department_name',d.name) order by x.ord) from jsonb_array_elements(coalesce(control->'rows','[]')) with ordinality x(value,ord) left join budget_v2.departments d on d.id=(x.value->>'department_id')::bigint),'[]'));
 with scoped_work as materialized (
   select w.id,w.budget_id,w.phase_code,w.quantity,w.unit,p.department_id,p.state plan_state,coalesce((select x->>'name' from jsonb_array_elements(coalesce(b2.document#>'{projectLifecycle,phases}','[]')) x where x->>'code'=w.phase_code limit 1),w.phase_code) phase_name
   from budget_boq_private.work_item w join budget_boq_private.budget_plan p on p.revision_id=w.revision_id and p.budget_id=w.budget_id join project_budget_live.budgets b2 on b2.id=w.budget_id
   where w.revision_id=r.id and (dep is null or p.department_id=dep)
 ), certified as (
   select z.work_item_id,coalesce(sum(z.accepted_qty) filter(where z.state='approved'),0) accepted_qty,coalesce(sum(z.accepted_qty) filter(where z.state='pending'),0) pending_qty
   from budget_boq_private.certificate z join scoped_work w on w.id=z.work_item_id where z.revision_id=r.id group by z.work_item_id
 ), invoices as (
   select i.entitlement_id,sum(i.amount) linked,sum(i.amount) filter(where cb.invoice_id is not null) reconciled
   from budget_boq_private.invoice_application i left join budget_boq_private.invoice_cash_basis cb on cb.invoice_id=i.invoice_id where i.revision_id=r.id group by i.entitlement_id
 ), earned as (
   select e.work_item_id,sum(e.cap) planned,sum(z.earned) earned,sum(coalesce(i.linked,0)) linked,sum(coalesce(i.reconciled,0)) reconciled
   from budget_boq_private.entitlement e join scoped_work w on w.id=e.work_item_id join budget_boq_private.earned z on z.entitlement_id=e.id left join invoices i on i.entitlement_id=e.id where e.revision_id=r.id group by e.work_item_id
 ), allocated_cash as (
   select l.application_id,a.amount_incl_vat from budget_boq_private.receipt rr join budget_boq_private.receipt_allocation a on a.receipt_id=rr.id join budget_boq_private.invoice_cash_line l on l.application_id=a.application_id where rr.revision_id=r.id and rr.receipt_date is not null and not exists(select 1 from budget_boq_private.source_invoice_sync s where s.invoice_id=rr.invoice_id)
   union all
   select a.application_id,a.amount_incl_vat from budget_boq_private.source_receipt_raw rr join budget_boq_private.source_invoice_sync s on s.invoice_id=rr.invoice_id join budget_boq_private.source_receipt_split a on a.receipt_id=rr.id where s.revision_id=r.id and rr.active and rr.receipt_date is not null
 ), work_cash as (
   select e.work_item_id,sum(z.amount_incl_vat) amount from allocated_cash z join budget_boq_private.invoice_application i on i.id=z.application_id join budget_boq_private.entitlement e on e.id=i.entitlement_id join scoped_work w on w.id=e.work_item_id group by e.work_item_id
 ), phase_financial as (
   select w.budget_id,w.department_id,w.phase_code,w.phase_name,w.plan_state,count(*) work_items,coalesce(sum(e.planned),0) planned_regular,coalesce(sum(e.earned),0) certified_earned,coalesce(sum(e.linked),0) linked_invoice,coalesce(sum(e.reconciled),0) reconciled_invoice,coalesce(sum(a.amount),0) collected_regular_retention_incl_vat
   from scoped_work w left join earned e on e.work_item_id=w.id left join work_cash a on a.work_item_id=w.id group by w.budget_id,w.department_id,w.phase_code,w.phase_name,w.plan_state
 ), quantities as (
   select w.budget_id,w.phase_code,w.unit,sum(w.quantity) planned,coalesce(sum(z.accepted_qty),0) certified,coalesce(sum(z.pending_qty),0) pending
   from scoped_work w left join certified z on z.work_item_id=w.id group by w.budget_id,w.phase_code,w.unit
 ), report_rows as materialized(
   select f.*,d.name department_name, lpad(f.department_id::text,20,'0')||':'||f.phase_code row_key,coalesce((select jsonb_agg(jsonb_build_object('unit',q.unit,'planned',q.planned,'certified',q.certified,'pending',q.pending) order by q.unit) from quantities q where q.budget_id=f.budget_id and q.phase_code=f.phase_code),'[]') quantities
   from phase_financial f join budget_v2.departments d on d.id=f.department_id
 ), page as materialized(select * from report_rows where p_after is null or row_key>p_after order by row_key limit p_limit+1)
 select jsonb_build_object('rows',coalesce((select jsonb_agg(to_jsonb(z) order by row_key) from (select * from page order by row_key limit p_limit) z),'[]'),'next_after',case when (select count(*) from page)>p_limit then (select max(row_key) from (select row_key from page order by row_key limit p_limit) z) else null end,'phase_count',(select count(*) from report_rows)) into phase_result;
 return jsonb_build_object('configured',true,'scope',case when finance then 'contract' else 'department' end,'revision_state',r.state,'contract_value',case when finance then r.value_before_vat else null end,'control',control,'phases',phase_result);
end$$;
revoke all on function public.project_budget_boq_budget_summary(uuid,text,int) from public,anon,authenticated,service_role;
grant execute on function public.project_budget_boq_budget_summary(uuid,text,int) to authenticated;
commit;
