begin;
CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pricing_finance_decide(p_comparison_id bigint, p_approve boolean, p_reason text DEFAULT NULL::text, p_mapping_mode text DEFAULT 'none'::text, p_awards jsonb DEFAULT '[]'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$declare u uuid:=auth.uid();creator uuid;st text;x jsonb;it bigint;si integer;ofid bigint;r record;v_revision integer;v_comparison_no text;v_department bigint;v_reviewer uuid; v_submitted_at timestamptz; v_round budget_v2.pricing_review_rounds%rowtype; v_scope bigint[]; begin if p_mapping_mode='actual' then raise exception 'Supplier Pricing and Vendor Purchase Orders do not post actual costs. Record actual costs separately in Project Budgeting.' using errcode='22023';end if; if not workspace_org_private.pricing_uses_scoped_roles() and not exists(select 1 from budget_v2.members m join budget_v2.pricing_members pm on pm.user_id=m.user_id where m.user_id=u and m.active and pm.active and pm.can_approve) then raise exception 'Assigned final approval permission required';end if;if not p_approve and length(btrim(coalesce(p_reason,'')))=0 then raise exception 'A return reason is required';end if;if p_mapping_mode is null or p_mapping_mode not in('estimated','none') then raise exception 'Select budget link';end if;select status,created_by,comparison_no,department_id,reviewed_by,submitted_at into st,creator,v_comparison_no,v_department,v_reviewer,v_submitted_at from budget_v2.pricing_comparisons where id=p_comparison_id for update;if st is distinct from 'pending_approval' then raise exception 'Only reviewer-accepted comparisons can receive a final decision';end if;if creator=u or v_reviewer=u then raise exception 'Final approver must differ from the data entry user and reviewer';end if;if workspace_org_private.pricing_uses_scoped_roles() then
  if not workspace_org_private.pricing_finance_scope(p_comparison_id,v_reviewer,p_approve and p_mapping_mode='estimated') then
    raise exception 'Assigned Finance approval is required; Budget posting also requires Budget edit access in scope' using errcode='42501';
  end if;
 elsif not budget_v2.can_access_pricing_department(v_department,'approve') then raise exception 'Department final approval permission required';end if;
 select * into v_round from budget_v2.pricing_review_rounds where comparison_id=p_comparison_id and submitted_at=v_submitted_at;
 if found then
  if p_approve is not true or v_round.finance_outcome is distinct from 'approved' or v_round.finance_id is distinct from u then
   raise exception 'Use the Finance Manager line review to decide this comparison';
  end if;
  select array_agg((candidate.line->>'item_id')::bigint) into v_scope
  from jsonb_array_elements(v_round.purchasing_decisions) candidate(line) where candidate.line->>'decision'='accepted';
  if coalesce(cardinality(v_scope),0)=0 then raise exception 'No purchasing-approved items';end if;
  delete from budget_v2.pricing_awards where comparison_id=p_comparison_id and item_id<>all(v_scope);
 end if;
 if p_approve then for x in select value from jsonb_array_elements(coalesce(p_awards,'[]'::jsonb)) loop it:=(x->>'item_id')::bigint;si:=(x->>'supplier_index')::integer;if v_scope is not null and not coalesce(it=any(v_scope),false) then raise exception 'Only purchasing-approved items may be awarded';end if;ofid:=null;select o.id into ofid from budget_v2.pricing_offers o join budget_v2.pricing_comparison_suppliers cs on cs.id=o.comparison_supplier_id where o.comparison_id=p_comparison_id and o.item_id=it and cs.sort_order=si+1;if ofid is null then raise exception 'Select an offered supplier for every item';end if;delete from budget_v2.pricing_awards where comparison_id=p_comparison_id and item_id=it;insert into budget_v2.pricing_awards(comparison_id,item_id,offer_id,selected_by,reason) values(p_comparison_id,it,ofid,u,nullif(x->>'reason',''));end loop;if exists(select 1 from budget_v2.pricing_items i where i.comparison_id=p_comparison_id and (v_scope is null or i.id=any(v_scope)) and not exists(select 1 from budget_v2.pricing_awards a where a.comparison_id=i.comparison_id and a.item_id=i.id)) then raise exception 'Select an offered supplier for every item';end if;update budget_v2.pricing_comparisons set status='approved',approved_by=u,approved_at=now(),final_decision='approved',final_decision_reason=null,final_decided_by=u,final_decided_at=now(),budget_mapping_mode=p_mapping_mode,budget_linked_at=case when p_mapping_mode='none' then null else now() end,updated_at=now() where id=p_comparison_id;delete from budget_v2.pricing_budget_links where comparison_id=p_comparison_id;
 if p_mapping_mode='estimated' then
  if not exists(select 1 from budget_v2.pricing_comparisons c where c.id=p_comparison_id and c.project_id is not null and c.target_order_id is not null and coalesce(c.department_id,(select p.department_id from budget_v2.projects p where p.id=c.project_id)) is not null) then
   raise exception 'Choose a project, department and customer purchase order before linking to Budget Control';
  end if;
  if exists(select 1 from budget_v2.pricing_comparisons c join budget_v2.pricing_items i on i.comparison_id=c.id
   where c.id=p_comparison_id and (v_scope is null or i.id=any(v_scope)) and not exists(select 1 from budget_v2.order_departments od where od.order_id=c.target_order_id and od.project_id=c.project_id and od.department_id=coalesce(i.target_department_id,c.department_id,(select p.department_id from budget_v2.projects p where p.id=c.project_id)))) then
   raise exception 'The selected purchase order, project and department are not linked in Budget Control';
  end if;
  insert into budget_v2.pricing_budget_links(comparison_id,item_id,project_id,customer_id,department_id,order_id,link_type,supplier_name,quantity,unit_price_sar,line_total_sar,category_code,budget_date,approved_by)
   select c.id,i.id,c.project_id,c.customer_id,coalesce(i.target_department_id,c.department_id,(select p.department_id from budget_v2.projects p where p.id=c.project_id)),c.target_order_id,p_mapping_mode,cs.supplier_name_snapshot,i.quantity,o.net_unit_price_sar,round(o.net_unit_price_sar*i.quantity,2),coalesce(i.category_code,'MAT'),coalesce(i.budget_date,c.comparison_date),u
   from budget_v2.pricing_comparisons c join budget_v2.pricing_items i on i.comparison_id=c.id join budget_v2.pricing_awards a on a.comparison_id=c.id and a.item_id=i.id join budget_v2.pricing_offers o on o.id=a.offer_id join budget_v2.pricing_comparison_suppliers cs on cs.id=o.comparison_supplier_id where c.id=p_comparison_id;
   for r in select l.project_id,l.order_id,l.department_id,l.category_code,l.budget_date,sum(l.line_total_sar) line_total
    from budget_v2.pricing_budget_links l where l.comparison_id=p_comparison_id
    group by l.project_id,l.order_id,l.department_id,l.category_code,l.budget_date loop
    if not coalesce(budget_v2.can_access_budget_department(r.department_id,'edit'),false)
 or workspace_org_private.pricing_company_for_record(r.project_id,v_department) is null
 or workspace_org_private.pricing_company_for_record(r.project_id,r.department_id)
  is distinct from workspace_org_private.pricing_company_for_record(r.project_id,v_department) then
 raise exception 'Budget edit permission is required for the linked department' using errcode='42501';
end if;
-- Called only inside authorized finance approval while its comparison is locked.
select coalesce(max(revision)+1,0) into v_revision
from budget_v2.budget_versions where project_id=r.project_id and approved_at is not null;
insert into budget_v2.budget_versions(project_id,revision) values(r.project_id,v_revision)
on conflict(project_id,revision) do nothing;
perform 1 from budget_v2.budget_versions
where project_id=r.project_id and revision=v_revision and approved_at is null for update;
if not found then
  raise exception 'The budget draft changed during approval; retry the decision' using errcode='40001';
end if;
insert into budget_v2.budget_changes as draft
 (project_id,revision,order_id,department_id,category_code,budget_date,change_amount)
 values(r.project_id,v_revision,r.order_id,r.department_id,r.category_code,r.budget_date,r.line_total)
 on conflict(project_id,revision,order_id,department_id,category_code,budget_date)
 do update set change_amount=draft.change_amount+excluded.change_amount;
   end loop;
 end if;else update budget_v2.pricing_comparisons set status='returned',returned_by=u,returned_at=now(),return_reason=btrim(p_reason),updated_at=now() where id=p_comparison_id;end if;insert into budget_v2.pricing_audit_log(actor,entity_type,entity_id,action,details) values(u,'comparison',p_comparison_id,case when p_approve then 'approved' else 'returned' end,jsonb_build_object('reason',nullif(btrim(coalesce(p_reason,'')),''),'budget_mapping_mode',case when p_approve then p_mapping_mode end));return jsonb_build_object('id',p_comparison_id,'status',case when p_approve then 'approved' else 'returned' end);end$function$
;
CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pricing_line_finance_submit(p_comparison_id bigint, p_submitted_at timestamp with time zone, p_decisions jsonb, p_awards jsonb DEFAULT '[]'::jsonb, p_mapping_mode text DEFAULT 'none'::text, p_note text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare c budget_v2.pricing_comparisons%rowtype; round budget_v2.pricing_review_rounds%rowtype;
 ids bigint[]; award_ids bigint[]; lines jsonb; outcome text; summary text; note text;
begin
 if p_mapping_mode='actual' then raise exception 'Supplier Pricing and Vendor Purchase Orders do not post actual costs. Record actual costs separately in Project Budgeting.' using errcode='22023';end if;
 select * into c from budget_v2.pricing_comparisons where id=p_comparison_id for update;
 if c.status is distinct from 'pending_approval' or c.submitted_at is distinct from p_submitted_at then
  raise exception 'This submission is no longer awaiting finance approval';
 end if;
 select * into round from budget_v2.pricing_review_rounds where comparison_id=c.id and submitted_at=c.submitted_at for update;
 if round.purchasing_outcome is distinct from 'forwarded' or round.preliminary_at is null or round.finance_outcome is not null then
  raise exception 'An active preliminary PO approval is required';
 end if;
 if not (case when workspace_org_private.pricing_uses_scoped_roles()
  then workspace_org_private.pricing_finance_scope(c.id,round.reviewer_id,false)
  else coalesce(budget_v2.pricing_can_finance_round(c.department_id,c.created_by,round.reviewer_id),false) end) then
  raise exception 'Finance Manager approval permission required' using errcode='42501';
 end if;
 select array_agg((x->>'item_id')::bigint order by (x->>'item_id')::bigint)
 into ids from jsonb_array_elements(round.purchasing_decisions) x where x->>'decision'='accepted';
 lines:=budget_v2.pricing_validated_line_decisions(c.id,ids,p_decisions);
 note:=nullif(btrim(coalesce(p_note,'')),'');
 if length(note)>1000 then raise exception 'Keep the overall finance comment within 1000 characters';end if;
 outcome:=case when exists(select 1 from jsonb_array_elements(lines) x where x->>'decision'='rejected') then 'rejected'
  when exists(select 1 from jsonb_array_elements(lines) x where x->>'decision'='returned') then 'returned' else 'approved' end;
 summary:=case outcome
  when 'approved' then format('Finance Manager approved %s item(s) for PO issuance; sent to Purchasing.',cardinality(ids))
  when 'rejected' then 'Finance Manager rejected the submission and returned it to the creator for a new action.'
  else 'Finance Manager returned the submission to the creator for revision.' end
  ||case when note is null then '' else ' '||note end;
 if outcome='approved' then
  
  if jsonb_typeof(p_awards) is distinct from 'array' or p_mapping_mode is null or p_mapping_mode not in ('none','estimated') then
   raise exception 'Choose the suppliers and a valid Budget Control treatment';
  end if;
  if exists(select 1 from jsonb_array_elements(p_awards) x where coalesce(x->>'item_id','')!~'^[0-9]{1,18}$'
    or coalesce(x->>'supplier_index','')!~'^[0-9]{1,8}$') then raise exception 'Select one offered supplier for every accepted item';end if;
  select array_agg((x->>'item_id')::bigint order by (x->>'item_id')::bigint) into award_ids from jsonb_array_elements(p_awards) x;
  if award_ids is distinct from ids then raise exception 'Select one offered supplier for every accepted item only';end if;
 end if;
 update budget_v2.pricing_review_rounds set finance_id=auth.uid(),finance_decisions=lines,finance_outcome=outcome,finance_note=summary,final_at=now()
 where comparison_id=c.id and submitted_at=c.submitted_at;
 if outcome='approved' then
  perform public.budget_v2_pricing_finance_decide(c.id,true,null,p_mapping_mode,p_awards);
 else
  update budget_v2.pricing_comparisons set status='returned',final_decision=outcome,final_decision_reason=summary,
   final_decided_by=auth.uid(),final_decided_at=now(),returned_by=auth.uid(),returned_at=now(),return_reason=summary,
   approved_by=null,approved_at=null,updated_at=now() where id=c.id;
 end if;
 insert into budget_v2.pricing_audit_log(actor,entity_type,entity_id,action,details)
 values(auth.uid(),'comparison',c.id,'finance_line_'||outcome,jsonb_build_object('summary',summary,'purchase_order_authorized',outcome='approved'));
 return jsonb_build_object('outcome',outcome,'summary',summary);
end
$function$
;
commit;
