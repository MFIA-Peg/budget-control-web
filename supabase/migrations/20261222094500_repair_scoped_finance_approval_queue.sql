-- Repair the scoped Financial Manager queue. Keep old accounts and line-workflow guards unchanged.
-- Limit the pre-line-workflow finance lane to the already granted company.
create or replace function workspace_org_private.finance_solo_legacy_pricing_comparison(p_id bigint,p_needs_budget boolean default false)
returns boolean language sql stable set search_path='' as $$
 with record as (
  select c.*,workspace_org_private.pricing_company_for_record(c.project_id,c.department_id) company
  from budget_v2.pricing_comparisons c where c.id=p_id
 ), departments as (
  select c.company,c.project_id,d.id from record c cross join lateral unnest(
    array[c.department_id]
    ||array(select i.target_department_id from budget_v2.pricing_items i where i.comparison_id=c.id and i.target_department_id is not null)
    ||case when c.target_order_id is null then array[]::bigint[] else coalesce(project_budget_live.shared_depts(c.target_order_id),array[null]::bigint[]) end
  ) d(id)
 )
 select exists(select from record c where c.status='pending_approval'
    and workspace_org_private.finance_solo_allowed(c.company,auth.uid()))
 and not exists(select from departments d
   where d.id is null or workspace_org_private.pricing_company_for_record(d.project_id,d.id) is distinct from d.company
     or not exists(select from pras_private.departments m where m.shared_id=d.id)
     or (p_needs_budget and not coalesce(budget_v2.can_access_budget_department(d.id,'edit'),false)))
$$;
revoke all on function workspace_org_private.finance_solo_legacy_pricing_comparison(bigint,boolean) from public,anon,authenticated;

CREATE OR REPLACE FUNCTION workspace_org_private.pricing_finance_scope(p_id bigint, p_reviewer uuid, p_needs_budget boolean DEFAULT false)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 with record as (
  select c.*,workspace_org_private.pricing_company_for_record(c.project_id,c.department_id) company
  from budget_v2.pricing_comparisons c where c.id=p_id
 ), department_ids as (
  select c.company,c.project_id,d.id from record c cross join lateral unnest(
   array[c.department_id] || array(select i.target_department_id from budget_v2.pricing_items i where i.comparison_id=c.id and i.target_department_id is not null)
   || case when c.target_order_id is null then array[]::bigint[] else coalesce(project_budget_live.shared_depts(c.target_order_id),array[null]::bigint[]) end
  ) d(id)
 )
 select (p_reviewer is not null and workspace_org_private.finance_solo_legacy_pricing_comparison(p_id,p_needs_budget)) or coalesce(
 public.budget_v2_my_pricing_assignments() @> '[{"portal":"pricing"}]'::jsonb

 and exists(select from record c where c.company is not null and c.created_by<>auth.uid() and p_reviewer is not null and p_reviewer<>auth.uid())
 and not exists(
  select from department_ids d left join pras_private.departments m on m.shared_id=d.id
  where d.id is null or m.id is null or workspace_org_private.pricing_company_for_record(d.project_id,d.id) is distinct from d.company
   or not exists(select from workspace_org_private.pricing_workflow_leaves e
    where e.member=auth.uid() and e.company_id=d.company and e.department_id=m.id::text and e.portal='pricing'
      and split_part(e.path,'/',4)='approver' and split_part(e.path,'/',5)='approve')
   or p_needs_budget and not coalesce(budget_v2.can_access_budget_department(d.id,'edit'),false)
 ),false);
$function$;

CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pricing_pending()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$ declare j jsonb;begin
 -- Scoped users have central assignments, not legacy pricing_members rows.
 if workspace_org_private.pricing_uses_scoped_roles() then
  if not coalesce((public.budget_v2_pricing_access()->>'can_approve')::boolean,false) then
   raise exception 'Final approval permission required' using errcode='42501';
  end if;
  select coalesce(jsonb_agg(jsonb_build_object('id',c.id,'title',c.title,
    'comparison_no',c.comparison_no,'department_id',c.department_id) order by c.submitted_at),'[]'::jsonb) into j
  from budget_v2.pricing_comparisons c
  join budget_v2.pricing_review_rounds r on r.comparison_id=c.id and r.submitted_at=c.submitted_at
  where c.status='pending_approval' and r.purchasing_outcome='forwarded'
    and r.preliminary_at is not null and r.finance_outcome is null
    and workspace_org_private.pricing_finance_scope(c.id,r.reviewer_id,false);
  return j;
 end if;
 if not exists(select 1 from budget_v2.members m join budget_v2.pricing_members p using(user_id)
  where m.user_id=auth.uid() and m.active and p.active and p.can_approve
  and ((m.finance_admin and m.system_admin) or exists(select 1 from budget_v2.member_department_access a where a.user_id=m.user_id and a.can_final_approve))) then
  raise exception 'Final approval permission required';end if;
 select coalesce(jsonb_agg(x.value||jsonb_build_object('department_id',c.department_id,'review_recommendation',c.review_recommendation) order by c.submitted_at),'[]'::jsonb) into j
 from jsonb_array_elements(public.budget_v2_pricing_final_pending_unscoped()) x(value)
 join central_read.pricing_comparisons() c on c.id=(x.value->>'id')::bigint
 where c.status='pending_approval' and budget_v2.can_access_pricing_department(c.department_id,'approve');
 return j;
end $function$;

CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pricing_finance_decide(p_comparison_id bigint, p_approve boolean, p_reason text DEFAULT NULL::text, p_mapping_mode text DEFAULT 'none'::text, p_awards jsonb DEFAULT '[]'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$declare u uuid:=auth.uid();creator uuid;st text;x jsonb;it bigint;si integer;ofid bigint;r record;v_revision integer;v_comparison_no text;v_department bigint;v_reviewer uuid; v_submitted_at timestamptz; v_round budget_v2.pricing_review_rounds%rowtype; v_scope bigint[]; begin if p_mapping_mode='actual' then raise exception 'Supplier Pricing and Vendor Purchase Orders do not post actual costs. Record actual costs separately in Project Budgeting.' using errcode='22023';end if; if not workspace_org_private.pricing_uses_scoped_roles() and not exists(select 1 from budget_v2.members m join budget_v2.pricing_members pm on pm.user_id=m.user_id where m.user_id=u and m.active and pm.active and pm.can_approve) then raise exception 'Assigned final approval permission required';end if;if not p_approve and length(btrim(coalesce(p_reason,'')))=0 then raise exception 'A return reason is required';end if;if p_mapping_mode is null or p_mapping_mode not in('estimated','none') then raise exception 'Select budget link';end if;select status,created_by,comparison_no,department_id,reviewed_by,submitted_at into st,creator,v_comparison_no,v_department,v_reviewer,v_submitted_at from budget_v2.pricing_comparisons where id=p_comparison_id for update;if st is distinct from 'pending_approval' then raise exception 'Only reviewer-accepted comparisons can receive a final decision';end if;if (creator=u or v_reviewer=u) and not workspace_org_private.finance_solo_legacy_pricing_comparison(p_comparison_id,p_approve and p_mapping_mode='estimated') then raise exception 'Final approver must differ from the data entry user and reviewer';end if;if workspace_org_private.pricing_uses_scoped_roles() then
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
 end if;else update budget_v2.pricing_comparisons set status='returned',returned_by=u,returned_at=now(),return_reason=btrim(p_reason),updated_at=now() where id=p_comparison_id;end if;insert into budget_v2.pricing_audit_log(actor,entity_type,entity_id,action,details) values(u,'comparison',p_comparison_id,case when p_approve then 'approved' else 'returned' end,jsonb_build_object('reason',nullif(btrim(coalesce(p_reason,'')),''),'budget_mapping_mode',case when p_approve then p_mapping_mode end));return jsonb_build_object('id',p_comparison_id,'status',case when p_approve then 'approved' else 'returned' end);end$function$;
