-- Convert existing explicitly assigned Budget report-read leaves into their equivalent five individual choices.
-- Do not create assignments for a user who did not already have a stored report-read leaf.
BEGIN;
LOCK TABLE pras_private.central_nodes IN SHARE ROW EXCLUSIVE MODE;
CREATE OR REPLACE FUNCTION project_budget_live.budget_tree_catalog()
 RETURNS jsonb
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
 select '{"title":"Project Budgeting","title_ar":"موازنة المشاريع","roles":{
 "entry":["Initiator","add","edit","submit"],
 "reviewer":["Department Manager","review","return"],
 "procurement_manager":["Procurement Manager","review_second","return"],
 "approver":["Finance Manager","approve","return"],
 "report":["Reporting permissions","request_comparison","department_comparison","customer_comparison","project_comparison","company_comparison","export"],
 "actuals":["Actual cost permissions","enter"]
 }}'::jsonb
$function$;

INSERT INTO pras_private.central_nodes(member,path,changed_by)
 SELECT n.member,regexp_replace(n.path,'/read$','/'||kind||'_comparison'),n.changed_by
 FROM pras_private.central_nodes n
 CROSS JOIN unnest(ARRAY['request','department','customer','project','company']) kind
 WHERE split_part(n.path,'/',3)='budget' AND split_part(n.path,'/',4)='report'
 AND split_part(n.path,'/',5)='read' AND array_length(string_to_array(n.path,'/'),1)=5
 ON CONFLICT DO NOTHING;
-- Old read leaves are retained for rollback but invalid in the new catalog.
-- The operational Master no longer receives the retired implicit read leaf.
CREATE OR REPLACE FUNCTION project_budget_live.report_kinds(p_company uuid,p_departments bigint[])
RETURNS text[] LANGUAGE sql STABLE SET search_path='' AS $$
 SELECT coalesce(array_agg(k.kind ORDER BY k.ord),'{}'::text[])
 FROM unnest(ARRAY['request','department','customer','project','company']::text[]) WITH ORDINALITY k(kind,ord)
 WHERE p_company IS NOT NULL AND (
   project_budget_live.workflow_role_allowed(p_company,project_budget_live.workflow_company_department(p_company,'finance'),'approver','approve')
   OR project_budget_live.workflow_role_allowed(p_company,project_budget_live.workflow_company_department(p_company,'finance'),'approver','return')
   OR project_budget_live.workflow_allowed_for_all(p_company,p_departments,'report',k.kind||'_comparison')
 )
$$;
REVOKE ALL ON FUNCTION project_budget_live.report_kinds(uuid,bigint[]) FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE FUNCTION project_budget_live.available_report_kinds()
RETURNS text[] LANGUAGE sql STABLE SET search_path='' AS $$
 SELECT coalesce(array_agg(DISTINCT k ORDER BY k),'{}'::text[])
 FROM workspace_org_private.company_departments d
 CROSS JOIN LATERAL unnest(project_budget_live.report_kinds(d.company_id,ARRAY[d.shared_department_id])) k
$$;
REVOKE ALL ON FUNCTION project_budget_live.available_report_kinds() FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE FUNCTION project_budget_live.workflow_assignment_state(b project_budget_live.budgets)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 with roles as (
  select
   project_budget_live.workflow_allowed_for_all(b.workflow_company_id,b.department_ids,'entry','edit') as entry_edit,
   project_budget_live.workflow_allowed_for_all(b.workflow_company_id,b.department_ids,'entry','submit') as entry_submit,
   project_budget_live.workflow_allowed_for_all(b.workflow_company_id,b.department_ids,'actuals','enter') as actual_entry,
   project_budget_live.report_kinds(b.workflow_company_id,b.department_ids) as report_kinds,
   project_budget_live.workflow_allowed_for_all(b.workflow_company_id,b.department_ids,'report','export') as report_export,
   project_budget_live.workflow_role_allowed(b.workflow_company_id,b.workflow_owner_department_id,'reviewer','review') as first_review,
   project_budget_live.workflow_role_allowed(b.workflow_company_id,project_budget_live.workflow_company_department(b.workflow_company_id,'procurement'),'procurement_manager','review_second') as second_review,
   project_budget_live.workflow_role_allowed(b.workflow_company_id,project_budget_live.workflow_company_department(b.workflow_company_id,'finance'),'approver','approve') as final_review,
   project_budget_live.workflow_role_allowed(b.workflow_company_id,b.workflow_owner_department_id,'reviewer','return') as first_return,
   project_budget_live.workflow_role_allowed(b.workflow_company_id,project_budget_live.workflow_company_department(b.workflow_company_id,'procurement'),'procurement_manager','return') as second_return,
   project_budget_live.workflow_role_allowed(b.workflow_company_id,project_budget_live.workflow_company_department(b.workflow_company_id,'finance'),'approver','return') as final_return
 ), rights as (
  select *,
   project_budget_live.next_review_transition(b.stage,'review',auth.uid(),b.submitted_by,b.reviewed_by,b.procurement_reviewed_by,first_review,second_review,final_review) is not null as may_review,
   project_budget_live.next_review_transition(b.stage,'review_second',auth.uid(),b.submitted_by,b.reviewed_by,b.procurement_reviewed_by,first_review,second_review,final_review) is not null as may_second,
   project_budget_live.next_review_transition(b.stage,'approve',auth.uid(),b.submitted_by,b.reviewed_by,b.procurement_reviewed_by,first_review,second_review,final_review) is not null as may_approve,
   (auth.uid() is distinct from b.submitted_by and auth.uid() is distinct from b.reviewed_by and auth.uid() is distinct from b.procurement_reviewed_by
      and case b.stage when 'submitted' then first_return when 'reviewed' then second_return when 'procurement_reviewed' then final_return else false end) as may_return
  from roles
 )
 select jsonb_build_object(
  'mayView', project_budget_live.is_system_admin() or entry_edit or entry_submit or (actual_entry and b.stage='approved') or cardinality(report_kinds)>0 or
    (b.stage='approved' and final_review) or
    (b.stage='submitted' and (first_review or first_return)) or
    (b.stage='reviewed' and (second_review or second_return)) or
    (b.stage='procurement_reviewed' and (final_review or final_return)),
  'mayEdit',b.stage='draft' and entry_edit,'maySubmit',b.stage='draft' and entry_submit,
  'mayReview',may_review,'mayReviewSecond',may_second,'mayApprove',may_approve,'mayReturn',may_return,
  'mayEnterActualCosts',b.stage='approved' and actual_entry,
  'mayEditOtherActuals',b.stage<>'archived' and entry_edit,
  'mayViewReports',cardinality(report_kinds)>0,'mayViewReportKinds',to_jsonb(report_kinds),'mayExportReports',report_export,
  'mayArchive',b.stage='draft' and project_budget_live.is_system_admin(),
  'mayReopen',b.stage='approved' and final_review
 ) from rights
$function$;

CREATE OR REPLACE FUNCTION workspace_operations_impl.project_budget_catalog()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare depts jsonb; orders jsonb; caps jsonb; co_id uuid; home_department bigint;
begin
 perform project_budget_live.workflow_actor_session();
 select h.company_id,h.shared_department_id into co_id,home_department
 from workspace_org_private.employee_home_org h where h.user_id=auth.uid();
 caps:=coalesce(public.budget_v2_access(),'{}'::jsonb)||jsonb_build_object('can_view',true,'can_input',
   exists(select from workspace_org_private.company_departments d where project_budget_live.master_scope(d.company_id,d.shared_department_id) and project_budget_live.workflow_role_allowed(d.company_id,d.shared_department_id,'entry','add')));
 caps:=caps||jsonb_build_object('report_scopes',to_jsonb(project_budget_live.available_report_kinds()));
 select coalesce(jsonb_agg(jsonb_build_object('name',d.name,'id',d.id,'company_id',l.company_id) order by d.name),'[]'::jsonb) into depts
 from budget_v2.departments d join workspace_org_private.company_departments l on l.shared_department_id=d.id
 where project_budget_live.master_scope(l.company_id,d.id) and (project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','add') or project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','edit'));
 select coalesce(jsonb_agg(to_jsonb(x) order by x.po),'[]'::jsonb) into orders from (
  select o.id,o.order_number po,coalesce(c.name,'') customer,p.name project,d.name department,d.id department_id,l.company_id,
  p.id project_id,c.id customer_id,o.code erp_code,o.client_po_date,o.contract_value,NULL::numeric gross_value,p.billing_type project_billing_type,p.cost_category project_category,o.billing_type billing_type, p.start_date project_definition_start,p.end_date project_definition_end,p.delivery_date,p.final_payment_date,
  to_char(o.start_date,'YYYY-MM-DD') project_start,to_char(o.end_date,'YYYY-MM-DD') project_end
  from budget_v2.orders o join budget_v2.projects p on p.id=o.project_id
  join budget_v2.departments d on d.id=coalesce(o.primary_department_id,p.department_id)
  join workspace_org_private.company_departments l on l.shared_department_id=d.id
  left join budget_v2.customers c on c.id=coalesce(o.customer_id,p.customer_id)
  where project_budget_live.master_scope(l.company_id,d.id) and nullif(btrim(o.order_number),'') is not null
   and (select count(*) from workspace_org_private.company_departments l where l.shared_department_id=d.id)=1
   and not exists(select from unnest(project_budget_live.shared_depts(o.id)) x(dep) where not project_budget_live.master_scope(l.company_id,x.dep))
   and project_budget_live.workflow_allowed_for_all(l.company_id,project_budget_live.shared_depts(o.id),'entry','add')
 ) x;
 return jsonb_build_object('access',caps,'departments',depts,'orders',orders,'companies',project_budget_live.editor_companies(),'company_id',co_id,'company',(select c.name from pras_private.companies c where c.id=co_id),'shared_orders',project_budget_live.shared_reference_directory()->'shared_orders');
end
$function$;

CREATE OR REPLACE FUNCTION public.project_budget_merge_preview(p_ids uuid[], p_approved_only boolean DEFAULT true)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE selected_count integer; reference_count integer; result jsonb;
BEGIN
 PERFORM project_budget_live.workflow_actor_session();
 IF p_approved_only IS NULL OR cardinality(p_ids) IS NULL OR cardinality(p_ids) NOT BETWEEN 2 AND 50
  OR (SELECT count(DISTINCT id) FROM unnest(p_ids) id)<>cardinality(p_ids) THEN
  RAISE EXCEPTION 'Select 2 to 50 distinct budgets' USING ERRCODE='22023';
 END IF;
 SELECT count(*),count(DISTINCT x.reference_key),coalesce(jsonb_agg(project_budget_live.pack(x.b) ORDER BY (x.b).id),'[]'::jsonb)
 INTO selected_count,reference_count,result
 FROM (
  SELECT b,
   CASE WHEN coalesce(b.reference_order_id,b.source_order_id) IS NOT NULL THEN 'po:'||coalesce(b.reference_order_id,b.source_order_id)::text
    WHEN b.reference_customer_id IS NOT NULL AND b.reference_project_id IS NOT NULL THEN 'estimate:'||b.reference_customer_id::text||':'||b.reference_project_id::text END reference_key
  FROM project_budget_live.budgets b WHERE b.id=ANY(p_ids) AND b.stage<>'archived' AND (NOT p_approved_only OR b.stage='approved')
   AND 'project'=ANY(project_budget_live.report_kinds(b.workflow_company_id,b.department_ids))
 ) x WHERE x.reference_key IS NOT NULL;
 IF selected_count<>cardinality(p_ids) THEN
  RAISE EXCEPTION 'Every selected budget must be report-authorized and, for approved consolidation, separately approved' USING ERRCODE='42501';
 END IF;
 IF reference_count<>1 THEN RAISE EXCEPTION 'Select budgets sharing the same client order or preliminary project' USING ERRCODE='22023'; END IF;
 RETURN jsonb_build_object('records',result);
END
$function$;

NOTIFY pgrst, 'reload schema';
COMMIT;

