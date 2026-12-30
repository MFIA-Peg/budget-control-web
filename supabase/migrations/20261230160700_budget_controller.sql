BEGIN;

CREATE OR REPLACE FUNCTION project_budget_live.budget_tree_catalog()
 RETURNS jsonb
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
 select '{"title":"Project Budgeting","title_ar":"موازنة المشاريع","roles":{
 "entry":["Initiator","add","edit","submit"],
 "controller":["Budget Controller","manage_company"],
 "reviewer":["Department Manager","review","return"],
 "procurement_manager":["Procurement Manager","review_second","return"],
 "approver":["Finance Manager","approve","return"],
 "report":["Reporting permissions","request_comparison","department_comparison","customer_comparison","project_comparison","company_comparison","export"],
 "actuals":["Actual cost permissions","enter"]
 }}'::jsonb
$function$;

CREATE OR REPLACE VIEW pras_private.central_effective AS
 WITH verified_solo AS MATERIALIZED (
         SELECT g.member,
            g.company_id
           FROM workspace_org_private.finance_solo_grants g
          WHERE g.enabled AND g.member = (( SELECT auth.uid() AS uid)) AND workspace_org_private.finance_solo_allowed(g.company_id, g.member)
        ), manual AS (
         SELECT n.member,
            n.path,
            split_part(n.path, '/'::text, 1)::uuid AS company_id,
            split_part(n.path, '/'::text, 2) AS department_id,
            split_part(n.path, '/'::text, 3) AS portal
           FROM pras_private.central_nodes n
             JOIN pras_private.central_paths p USING (path)
             JOIN budget_v2.members m ON m.user_id = n.member
          WHERE p.depth = 5 AND m.active AND NOT m.system_admin AND m.removed_at IS NULL AND NOT (EXISTS ( SELECT
                   FROM generate_series(1, 4) i(i)
                  WHERE NOT (EXISTS ( SELECT
                           FROM pras_private.central_nodes b
                          WHERE b.member = n.member AND b.path = array_to_string((string_to_array(n.path, '/'::text))[1:i.i], '/'::text)))))
        ), controller_scope AS MATERIALIZED (
 SELECT DISTINCT m.member,m.company_id
 FROM manual m
 JOIN workspace_org_private.employee_home_org h ON h.user_id=m.member AND h.company_id=m.company_id
 JOIN pras_private.departments hd ON hd.id::text=m.department_id AND hd.shared_id=h.shared_department_id
 WHERE m.portal='budget' AND split_part(m.path,'/',4)='controller' AND split_part(m.path,'/',5)='manage_company'
 )
 SELECT m.member,
    m.path,
    m.company_id,
    m.department_id,
    m.portal
   FROM manual m
  WHERE (m.portal<>'budget' OR split_part(m.path,'/',4)<>'controller' OR EXISTS
  (SELECT FROM controller_scope x WHERE x.member=m.member AND x.company_id=m.company_id))
  AND NOT (m.portal = 'pras'::text AND (split_part(m.path, '/'::text, 4) = ANY (ARRAY['finance'::text, 'final'::text])) AND (EXISTS ( SELECT 1
           FROM pras_private.master_user_grants g
          WHERE g.member = m.member AND g.enabled))) AND NOT (m.portal = 'budget'::text AND split_part(m.path, '/'::text, 4) = 'approver'::text AND (EXISTS ( SELECT 1
           FROM workspace_org_private.operational_master_portal_scope x
          WHERE x.member = m.member AND x.company_id = m.company_id)))
UNION
 SELECT g.member,
    (((((c.company_id::text || '/'::text) || c.department_id::text) || '/pras/'::text) || leaf.role_code) || '/'::text) || leaf.permission_code AS path,
    c.company_id,
    c.department_id::text AS department_id,
    'pras'::text AS portal
   FROM pras_private.master_user_grants g
     JOIN budget_v2.members m ON m.user_id = g.member
     CROSS JOIN pras_private.payment_company_departments c
     CROSS JOIN ( VALUES ('creator'::text,'add'::text), ('creator'::text,'edit'::text), ('creator'::text,'delete'::text), ('manager'::text,'review'::text), ('project'::text,'review'::text), ('bank'::text,'upload'::text), ('bank'::text,'proof'::text), ('treasury'::text,'add'::text), ('treasury'::text,'edit'::text), ('cash'::text,'add'::text), ('cash'::text,'edit'::text), ('cash'::text,'delete'::text), ('accounting'::text,'post'::text), ('report'::text,'read'::text), ('report'::text,'export'::text)) leaf(role_code, permission_code)
  WHERE g.enabled AND m.active AND NOT m.system_admin AND NOT COALESCE(m.finance_admin, false) AND m.removed_at IS NULL AND c.active
UNION
 SELECT g.member,
    p.path,
    c.company_id,
    c.department_id,
    c.portal
   FROM workspace_org_private.operational_master_portal_scope g
     JOIN pras_private.central_portal_departments c ON c.company_id = g.company_id AND c.portal = 'budget'::text
     JOIN workspace_org_private.company_departments cd ON cd.company_id = c.company_id
     JOIN pras_private.departments d ON d.id::text = c.department_id AND d.shared_id = cd.shared_department_id
     CROSS JOIN ( VALUES ('entry'::text,'add'::text), ('entry'::text,'edit'::text), ('entry'::text,'submit'::text), ('reviewer'::text,'review'::text), ('reviewer'::text,'return'::text), ('procurement_manager'::text,'review_second'::text), ('procurement_manager'::text,'return'::text), ('report'::text,'read'::text), ('report'::text,'export'::text), ('actuals'::text,'enter'::text)) duty(role_code, permission_code)
     JOIN pras_private.central_paths p ON p.path = concat_ws('/'::text, c.company_id, c.department_id, 'budget', duty.role_code, duty.permission_code) AND p.depth = 5
UNION
 SELECT g.member,
    p.path,
    c.company_id,
    c.department_id,
    c.portal
   FROM verified_solo g
     JOIN pras_private.central_portal_departments c ON c.company_id = g.company_id AND (c.portal = ANY (ARRAY['budget'::text, 'pras'::text]))
     JOIN pras_private.central_paths p ON p.depth = 5 AND split_part(p.path, '/'::text, 1) = g.company_id::text AND split_part(p.path, '/'::text, 2) = c.department_id AND split_part(p.path, '/'::text, 3) = c.portal AND split_part(p.path,'/',4)<>'controller'
UNION
SELECT g.member,p.path,c.company_id,c.department_id,c.portal
FROM controller_scope g
JOIN pras_private.central_portal_departments c ON c.company_id=g.company_id AND c.portal='budget'
JOIN pras_private.departments d ON d.id::text=c.department_id
JOIN workspace_org_private.company_departments cd ON cd.company_id=g.company_id AND cd.shared_department_id=d.shared_id
CROSS JOIN (VALUES ('entry','add'),('entry','edit'),('entry','submit'),('actuals','enter'),
 ('report','request_comparison'),('report','department_comparison'),('report','customer_comparison'),('report','project_comparison'),('report','company_comparison')) duty(role_code,permission_code)
JOIN pras_private.central_paths p ON p.depth=5 AND p.path=concat_ws('/',c.company_id,c.department_id,'budget',duty.role_code,duty.permission_code);

CREATE FUNCTION project_budget_live.controller_allowed(p_company uuid)
RETURNS boolean LANGUAGE sql STABLE SET search_path TO '' AS $$
 SELECT EXISTS(SELECT FROM pras_private.central_effective e WHERE e.member=auth.uid() AND e.company_id=p_company
 AND e.portal='budget' AND split_part(e.path,'/',4)='controller' AND split_part(e.path,'/',5)='manage_company')
$$;
REVOKE ALL ON FUNCTION project_budget_live.controller_allowed(uuid) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION project_budget_live.workflow_role_allowed(p_company uuid, p_shared_department bigint, p_role text, p_permission text)
 RETURNS boolean
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
begin
 if p_role in ('reviewer','procurement_manager','approver') and project_budget_live.controller_allowed(p_company) then return false; end if;
 -- The enabled Finance scope grants only the leaves present in the same mapped company/department.
 if workspace_org_private.finance_solo_allowed(p_company,auth.uid()) and exists(
  select from pras_private.central_portal_departments c
  join pras_private.departments d on d.id::text=c.department_id
  join workspace_org_private.company_departments s on s.company_id=c.company_id and s.shared_department_id=d.shared_id
  join pras_private.central_paths p on p.depth=5 and p.path=concat_ws('/',c.company_id,c.department_id,'budget',p_role,p_permission)
  where c.company_id=p_company and c.portal='budget' and d.shared_id=p_shared_department
 ) then return true; end if;
 return exists (
  select 1 from pras_private.central_effective e
  join pras_private.departments d on d.id::text=e.department_id
  join workspace_org_private.company_departments s on s.company_id=e.company_id and s.shared_department_id=d.shared_id
  where e.member=auth.uid() and e.company_id=p_company and e.portal='budget'
    and d.shared_id=p_shared_department
    and split_part(e.path,'/',4)=p_role and split_part(e.path,'/',5)=p_permission
 );
end
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_primary_portal_assignment_save(p_user uuid, p_portal text, p_version text, p_edits jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare snapshot jsonb; b text; co uuid; dp text;
begin
 perform budget_v2.require_workspace_system_admin();
 if p_portal is null or p_portal not in ('budget','pras') then raise exception 'Invalid assignment portal' using errcode='22023'; end if;
 if p_portal='pras' then perform pras_private.require_functional_admin(); end if;
 perform 1 from budget_v2.members where user_id=p_user and user_id<>auth.uid() and active and not system_admin and removed_at is null for update;
 if not found then raise exception 'Invalid employee' using errcode='42501'; end if;
 snapshot:=public.budget_v2_primary_portal_assignment_read(p_user,p_portal);
 b:=snapshot->>'prefix';
 if b is null or snapshot->'editable' is distinct from 'true'::jsonb then raise exception 'No eligible primary department' using errcode='42501'; end if;
 if p_version is distinct from snapshot->>'version' then raise exception 'Reload changed assignments' using errcode='40001'; end if;
 if jsonb_typeof(p_edits) is distinct from 'array' then raise exception 'Invalid edits' using errcode='22023'; end if;
 if jsonb_array_length(p_edits) not between 1 and 160
  or jsonb_array_length(p_edits)<>(select count(distinct e->>'path') from jsonb_array_elements(p_edits) e)
  or exists(select 1 from jsonb_array_elements(p_edits) e left join pras_private.central_paths p on p.path=e->>'path'
    where p.path is null or jsonb_typeof(e->'checked') is distinct from 'boolean' or not (
     (p.path=b and e->'checked'='true'::jsonb) or (p.depth in (4,5) and starts_with(p.path,b||'/'))))
 then raise exception 'Edit outside this portal or department' using errcode='22023'; end if;
 co:=split_part(b,'/',1)::uuid; dp:=split_part(b,'/',2);
 delete from pras_private.central_nodes n using jsonb_array_elements(p_edits) e
 where n.member=p_user and n.path=e->>'path' and e->'checked'='false'::jsonb;
 if exists(select 1 from jsonb_array_elements(p_edits) e where e->'checked'='true'::jsonb and e->>'path'<>b) then
  insert into pras_private.central_nodes(member,path,changed_by)
  select p_user,p.path,auth.uid() from pras_private.central_paths p
  where p.path in (co::text,co::text||'/'||dp,b) on conflict do nothing;
 end if;
 insert into pras_private.central_nodes(member,path,changed_by)
 select p_user,e->>'path',auth.uid() from jsonb_array_elements(p_edits) e
 where e->'checked'='true'::jsonb and e->>'path'<>b on conflict do nothing;
 if p_portal='budget' AND EXISTS(SELECT FROM pras_private.central_effective e WHERE e.member=p_user AND e.company_id=co AND e.portal='budget' AND split_part(e.path,'/',4)='controller')
  AND (EXISTS(SELECT FROM pras_private.central_effective e WHERE e.member=p_user AND e.company_id=co AND e.portal='budget'
   AND split_part(e.path,'/',4) IN ('reviewer','procurement_manager','approver'))
   OR EXISTS(SELECT FROM workspace_org_private.finance_solo_grants g WHERE g.member=p_user AND g.company_id=co AND g.enabled)
   OR EXISTS(SELECT FROM workspace_org_private.operational_master_portal_scope g WHERE g.member=p_user AND g.company_id=co))
 THEN RAISE EXCEPTION 'Budget Controller cannot be combined with budget review or approval in the same company' USING ERRCODE='23514'; END IF;
 if exists(select 1 from pras_private.central_effective e where e.member=p_user and e.company_id=co and e.department_id=dp and e.portal=p_portal
  group by e.company_id,e.department_id,e.portal
  having count(distinct case
   when p_portal='budget' and split_part(e.path,'/',4)='approver' and split_part(e.path,'/',5) in ('approve','return') then 'approve'
   when p_portal='budget' and split_part(e.path,'/',4)='procurement_manager' and split_part(e.path,'/',5) in ('review_second','return') then 'review'
   when split_part(e.path,'/',4) in ('creator','entry','cash','treasury') then 'entry'
   when split_part(e.path,'/',5) in ('review','return') then 'review'
   when split_part(e.path,'/',5)='approve' then 'approve'
   when split_part(e.path,'/',4) in ('issuer','bank') then 'execution'
   when split_part(e.path,'/',4)='accounting' then 'posting' end)>1)
 then raise exception 'Conflicting duties' using errcode='23514'; end if;
 return public.budget_v2_primary_portal_assignment_read(p_user,p_portal);
end
$function$;

ALTER TABLE project_budget_live.budgets ADD COLUMN direct_finance boolean NOT NULL DEFAULT false;
ALTER TABLE project_budget_live.budgets DROP CONSTRAINT budgets_stage_check;
ALTER TABLE project_budget_live.budgets ADD CONSTRAINT budgets_stage_check CHECK(stage IN ('draft','submitted','reviewed','procurement_reviewed','finance_submitted','approved','archived'));
ALTER TABLE project_budget_live.budgets DROP CONSTRAINT budgets_verified_dual_review;
ALTER TABLE project_budget_live.budgets ADD CONSTRAINT budgets_verified_dual_review CHECK (
 (NOT direct_finance AND stage<>'finance_submitted' AND (
  (stage NOT IN ('procurement_reviewed','approved') OR
   (submitted_by IS NOT NULL AND reviewed_by IS NOT NULL AND procurement_reviewed_by IS NOT NULL
    AND (submitted_by<>reviewed_by OR (submitted_by=solo_finance_actor AND solo_finance_actor IS NOT NULL))
    AND (submitted_by<>procurement_reviewed_by OR (submitted_by=solo_finance_actor AND solo_finance_actor IS NOT NULL))
    AND (reviewed_by<>procurement_reviewed_by OR (reviewed_by=solo_finance_actor AND solo_finance_actor IS NOT NULL))))
  AND (stage<>'approved' OR (approved_by IS NOT NULL
    AND (approved_by<>submitted_by OR (approved_by=solo_finance_actor AND solo_finance_actor IS NOT NULL))
    AND (approved_by<>reviewed_by OR (approved_by=solo_finance_actor AND solo_finance_actor IS NOT NULL))
    AND (approved_by<>procurement_reviewed_by OR (approved_by=solo_finance_actor AND solo_finance_actor IS NOT NULL))))))
 OR
 (direct_finance AND stage IN ('finance_submitted','approved','archived') AND submitted_by IS NOT NULL
  AND reviewed_by IS NULL AND procurement_reviewed_by IS NULL
  AND ((stage='finance_submitted' AND approved_by IS NULL) OR
       (stage='approved' AND approved_by IS NOT NULL AND approved_by<>submitted_by) OR stage='archived'))
);

CREATE OR REPLACE FUNCTION project_budget_live.workflow_assignment_state(b project_budget_live.budgets)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 with roles as (
  select
   project_budget_live.controller_allowed(b.workflow_company_id) as controller,
   workspace_org_private.finance_solo_allowed(b.workflow_company_id,auth.uid()) as solo,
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
   project_budget_live.next_review_transition(b.stage,'review',auth.uid(),b.submitted_by,b.reviewed_by,b.procurement_reviewed_by,first_review,second_review,final_review) is not null or (solo and b.stage='submitted' and first_review and b.submitted_by is not null and b.reviewed_by is null and b.procurement_reviewed_by is null) as may_review,
   project_budget_live.next_review_transition(b.stage,'review_second',auth.uid(),b.submitted_by,b.reviewed_by,b.procurement_reviewed_by,first_review,second_review,final_review) is not null or ((solo or (b.solo_finance_actor is not null and auth.uid() is distinct from b.submitted_by and auth.uid() is distinct from b.reviewed_by)) and b.stage='reviewed' and second_review and b.submitted_by is not null and b.reviewed_by is not null and b.procurement_reviewed_by is null) as may_second,
   project_budget_live.next_review_transition(b.stage,'approve',auth.uid(),b.submitted_by,b.reviewed_by,b.procurement_reviewed_by,first_review,second_review,final_review) is not null or ((solo or (b.solo_finance_actor is not null and auth.uid() is distinct from b.submitted_by and auth.uid() is distinct from b.reviewed_by and auth.uid() is distinct from b.procurement_reviewed_by)) and b.stage='procurement_reviewed' and final_review and b.submitted_by is not null and b.reviewed_by is not null and b.procurement_reviewed_by is not null) OR (b.stage='finance_submitted' AND b.direct_finance AND final_review AND b.submitted_by IS NOT NULL AND auth.uid() IS DISTINCT FROM b.submitted_by AND b.reviewed_by IS NULL AND b.procurement_reviewed_by IS NULL) as may_approve,
   ((solo or (auth.uid() is distinct from b.submitted_by and auth.uid() is distinct from b.reviewed_by and auth.uid() is distinct from b.procurement_reviewed_by))
      and case b.stage when 'submitted' then first_return when 'reviewed' then second_return when 'procurement_reviewed' then final_return when 'finance_submitted' then final_return AND b.direct_finance AND auth.uid() IS DISTINCT FROM b.submitted_by else false end) as may_return
  from roles
 )
 select jsonb_build_object(
  'mayView', project_budget_live.is_system_admin() or entry_edit or entry_submit or (actual_entry and b.stage='approved') or cardinality(report_kinds)>0 or
    (b.stage='approved' and final_review) or
    (b.stage='submitted' and (first_review or first_return)) or
    (b.stage='reviewed' and (second_review or second_return)) or
    (b.stage IN ('procurement_reviewed','finance_submitted') and (final_review or final_return)),
  'mayEdit',b.stage='draft' and entry_edit,'maySubmit',b.stage='draft' and entry_submit, 'maySubmitDirect',b.stage='draft' and entry_submit and controller,
  'mayReview',may_review,'mayReviewSecond',may_second,'mayApprove',may_approve,'mayReturn',may_return,
  'mayEnterActualCosts',b.stage='approved' and actual_entry,
  'mayEditOtherActuals',b.stage<>'archived' and entry_edit and not controller,
  'mayViewOwnBudgetSummary',coalesce(auth.uid() is not null and auth.uid()=b.created_by and b.stage<>'archived' and (entry_edit or entry_submit),false),
  'mayViewReports',cardinality(report_kinds)>0,'mayViewReportKinds',to_jsonb(report_kinds),'mayExportReports',report_export,
  'mayArchive',b.stage='draft' and project_budget_live.is_system_admin(),
  'mayReopen',b.stage='approved' and final_review
 ) from rights
$function$;

CREATE OR REPLACE FUNCTION workspace_operations_impl.project_budget_action(p_id uuid, p_version integer, p_action text, p_payload jsonb DEFAULT NULL::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE old project_budget_live.budgets; saved project_budget_live.budgets; doc jsonb; o record; ids bigint[]; current_ids bigint[]; source_id bigint; po_key text; ref text;
 has_record boolean; rights jsonb; co_id uuid; owner_id bigint; independent boolean; reference_customer bigint; reference_project bigint; reference_order bigint; project_ref record; order_ref record;
BEGIN
 PERFORM project_budget_live.workflow_actor_session();
 SELECT * INTO old FROM project_budget_live.budgets b WHERE b.id=p_id FOR UPDATE;has_record:=FOUND;
 IF has_record THEN
  current_ids:=project_budget_live.effective(old.department_ids,old.source_order_id);
  rights:=project_budget_live.workflow_assignment_state(old);
  co_id:=old.workflow_company_id;owner_id:=old.workflow_owner_department_id;
  IF old.stage='archived' OR rights->'mayView' IS DISTINCT FROM 'true'::jsonb THEN RAISE EXCEPTION 'Budget is not available' USING ERRCODE='42501'; END IF;
  IF p_version IS DISTINCT FROM old.version THEN RAISE EXCEPTION 'This budget changed in another session. Reload before saving.' USING ERRCODE='40001'; END IF;
 ELSIF p_action IS DISTINCT FROM 'save' OR p_version IS DISTINCT FROM 0 THEN RAISE EXCEPTION 'Budget is not available' USING ERRCODE='42501';
 END IF;
 IF p_action='save_project_payments' THEN
  IF NOT has_record OR old.stage<>'approved' OR rights->'mayEditOtherActuals' IS DISTINCT FROM 'true'::jsonb OR old.document#>>'{projectLifecycle,version}' IS DISTINCT FROM '1' THEN
   RAISE EXCEPTION 'Actual payment entry is not assigned for this approved budget' USING ERRCODE='42501';
  END IF;
  IF jsonb_typeof(p_payload) IS DISTINCT FROM 'object' OR p_payload-'payments'<>'{}'::jsonb OR octet_length(p_payload::text)>300000 THEN
   RAISE EXCEPTION 'Only actual payment entries are accepted' USING ERRCODE='22023';
  END IF;
  doc:=jsonb_set(old.document,'{projectLifecycleActual}',p_payload,true);
  PERFORM project_budget_live.validate_project_definition(doc,true);
  UPDATE project_budget_live.budgets SET document=doc,version=version+1,updated_at=clock_timestamp() WHERE id=p_id RETURNING * INTO saved;
 ELSIF p_action='save_actual_excel' THEN
  IF NOT has_record OR rights->'mayEnterActualCosts' IS DISTINCT FROM 'true'::jsonb OR rights->'mayEditOtherActuals' IS DISTINCT FROM 'true'::jsonb THEN
   RAISE EXCEPTION 'Both actual cost and billing entry permissions are required for combined Excel import' USING ERRCODE='42501';
  END IF;
  IF jsonb_typeof(p_payload) IS DISTINCT FROM 'object' OR jsonb_typeof(p_payload->'costs') IS DISTINCT FROM 'object' OR jsonb_typeof(p_payload->'billing') IS DISTINCT FROM 'array'
     OR p_payload-'costs'-'billing'<>'{}'::jsonb OR octet_length(p_payload::text)>1500000 THEN
   RAISE EXCEPTION 'Combined Excel import accepts cost groups and billing entries only' USING ERRCODE='22023';
  END IF;
  doc:=project_budget_live.patch_actuals_only(old.document,p_payload->'costs');
  doc:=jsonb_set(doc,'{data,actual,billing}',p_payload->'billing',true);
  ids:=project_budget_live.validate_document(doc,project_budget_live.shared_depts(old.source_order_id));
  IF NOT (ids <@ current_ids AND current_ids <@ ids) THEN RAISE EXCEPTION 'Actual Excel import cannot change the budget department scope' USING ERRCODE='42501'; END IF;
  PERFORM project_budget_live.replace_keys(p_id,doc);
  UPDATE project_budget_live.budgets SET document=doc,version=version+1,updated_at=clock_timestamp() WHERE id=p_id RETURNING * INTO saved;
 ELSIF p_action='save_actual_costs' THEN
  IF NOT has_record OR rights->'mayEnterActualCosts' IS DISTINCT FROM 'true'::jsonb THEN
   RAISE EXCEPTION 'Actual cost entry is not assigned for this approved budget' USING ERRCODE='42501';
  END IF;
  IF octet_length(p_payload::text)>1500000 THEN RAISE EXCEPTION 'Actual cost payload too large' USING ERRCODE='22023'; END IF;
  doc:=project_budget_live.patch_actuals_only(old.document,p_payload);
  ids:=project_budget_live.validate_document(doc,project_budget_live.shared_depts(old.source_order_id));
  IF NOT (ids <@ current_ids AND current_ids <@ ids) THEN RAISE EXCEPTION 'Actual costs cannot change the budget department scope' USING ERRCODE='42501'; END IF;
  PERFORM project_budget_live.replace_keys(p_id,doc);
  UPDATE project_budget_live.budgets SET document=doc,version=version+1,updated_at=clock_timestamp() WHERE id=p_id RETURNING * INTO saved;
 ELSIF p_action IN ('save_billing_actuals','save_rental_actuals','save_overhead_actuals') THEN
  IF NOT has_record OR rights->'mayEditOtherActuals' IS DISTINCT FROM 'true'::jsonb THEN
   RAISE EXCEPTION 'This actual entry section is not assigned for this budget' USING ERRCODE='42501';
  END IF;
  IF octet_length(p_payload::text)>1500000 THEN RAISE EXCEPTION 'Actuals payload too large' USING ERRCODE='22023'; END IF;
  IF p_action='save_billing_actuals' AND jsonb_typeof(p_payload)='array' THEN
   doc:=jsonb_set(old.document,'{data,actual,billing}',p_payload,true);
  ELSIF p_action='save_rental_actuals' AND jsonb_typeof(p_payload)='object'
    AND old.document->>'type'='Build & Operate / Monthly Rental' THEN
   doc:=jsonb_set(old.document,'{rentalActual}',p_payload,true);
  ELSIF p_action='save_overhead_actuals' AND jsonb_typeof(p_payload)='object'
    AND NOT EXISTS(select from jsonb_each_text(p_payload) x where
     x.key NOT IN ('admin','finance','reserve') OR coalesce(x.value,'!') !~ '^(|[0-9]{1,3}(\.[0-9]{1,4})?)$'
     OR CASE WHEN coalesce(x.value,'') ~ '^[0-9]{1,3}(\.[0-9]{1,4})?$' THEN x.value::numeric>100 ELSE false END)
  THEN
   doc:=jsonb_set(old.document,'{rates}',coalesce(old.document->'rates','{}'::jsonb)||jsonb_build_object('actual',p_payload),true);
  ELSE RAISE EXCEPTION 'This section only accepts its own actual fields' USING ERRCODE='22023';END IF;
  ids:=project_budget_live.validate_document(doc,project_budget_live.shared_depts(old.source_order_id));
  IF NOT (ids <@ current_ids AND current_ids <@ ids) THEN RAISE EXCEPTION 'Actuals cannot change the budget department scope' USING ERRCODE='42501'; END IF;
  PERFORM project_budget_live.replace_keys(p_id,doc);
  UPDATE project_budget_live.budgets SET document=doc,version=version+1,updated_at=clock_timestamp() WHERE id=p_id RETURNING * INTO saved;
 ELSIF p_action='save' THEN
  IF has_record AND (old.stage<>'draft' OR rights->'mayEdit' IS DISTINCT FROM 'true'::jsonb) THEN
   RAISE EXCEPTION 'Only the assigned initiator may edit a draft plan' USING ERRCODE='42501';
  END IF;
  IF NOT has_record THEN
   SELECT h.company_id,h.shared_department_id INTO co_id,owner_id FROM workspace_org_private.employee_home_org h WHERE h.user_id=auth.uid();
   co_id:=coalesce(nullif(p_payload->>'companyId','')::uuid,co_id);
   owner_id:=coalesce(nullif(p_payload->>'departmentId','')::bigint,project_budget_live.dept(p_payload->>'department'));
   IF NOT project_budget_live.master_scope(co_id,owner_id) OR NOT project_budget_live.workflow_role_allowed(co_id,owner_id,'entry','add') THEN
    RAISE EXCEPTION 'Initiator permission required in the primary department' USING ERRCODE='42501';
   END IF;
  END IF;
  IF p_id IS NULL OR jsonb_typeof(p_payload) IS DISTINCT FROM 'object' OR octet_length(p_payload::text)>1500000 THEN RAISE EXCEPTION 'Invalid budget payload'; END IF;
  ref:=CASE WHEN has_record THEN old.temporary_ref ELSE upper(p_payload->>'ref') END;
  doc:=p_payload - ARRAY['id','ref','sharedOrderId','version','workflow','updatedAt','mayEdit','maySubmit','maySubmitDirect','mayView','mayReview','mayReviewSecond','mayApprove','mayReturn','mayEnterActualCosts','mayEditOtherActuals','mayViewReports','mayExportReports','mayReopen','mayArchive','createdBy','sample','approvedBudget','projectValueHeaderVersion','companyName','company','sourceCustomerId','sourceProjectId','sharedReferenceOrderId','independentReference','referenceCompanyName','referenceDepartmentName'];
  IF has_record AND (nullif(p_payload->>'companyId','')::uuid IS NOT NULL AND (p_payload->>'companyId')::uuid IS DISTINCT FROM co_id OR nullif(p_payload->>'departmentId','')::bigint IS NOT NULL AND (p_payload->>'departmentId')::bigint IS DISTINCT FROM owner_id) THEN
   RAISE EXCEPTION 'A saved budget cannot change its company or owner department' USING ERRCODE='42501';
  END IF;
  doc:=doc||jsonb_build_object('companyName',(select c.name from pras_private.companies c where c.id=co_id),'companyId',co_id,'departmentId',owner_id,'department',(select d.name from budget_v2.departments d where d.id=owner_id));
  IF NOT has_record OR old.document->>'projectValueHeaderVersion'='1' THEN
   doc:=doc||jsonb_build_object('projectValueHeaderVersion',1);
  END IF;
  IF coalesce(doc->>'type','') NOT IN ('Build & Operate / Monthly Rental','Industrial Construction & Fabrication','Local or Imported Supply','Technical Services') THEN RAISE EXCEPTION 'Choose a project type'; END IF;
  IF length(coalesce(doc->>'customer',''))>300 OR length(coalesce(doc->>'project',''))>300 THEN RAISE EXCEPTION 'Project and customer names are too long'; END IF;
  independent:=CASE WHEN has_record THEN old.reference_project_id IS NOT NULL ELSE
   nullif(p_payload->>'sourceProjectId','') IS NOT NULL OR nullif(p_payload->>'sourceCustomerId','') IS NOT NULL OR coalesce(p_payload->>'independentReference','false')='true' END;
  IF independent THEN
   reference_customer:=nullif(p_payload->>'sourceCustomerId','')::bigint;
   reference_project:=nullif(p_payload->>'sourceProjectId','')::bigint;
   IF has_record AND (reference_customer IS DISTINCT FROM old.reference_customer_id OR reference_project IS DISTINCT FROM old.reference_project_id) THEN
    RAISE EXCEPTION 'A saved independent budget retains its original shared project and customer' USING ERRCODE='42501';
   END IF;
   SELECT p.name project,c.name customer,d.name department,co.name company INTO project_ref
   FROM budget_v2.projects p JOIN budget_v2.customers c ON c.id=p.customer_id
   LEFT JOIN budget_v2.departments d ON d.id=p.department_id LEFT JOIN workspace_org_private.company_departments l ON l.shared_department_id=d.id
   LEFT JOIN pras_private.companies co ON co.id=l.company_id
   WHERE p.id=reference_project AND c.id=reference_customer AND (p.budget_shared_global OR
    (project_budget_live.master_scope(l.company_id,d.id) AND EXISTS(SELECT FROM budget_v2.department_customers dc WHERE dc.customer_id=c.id AND dc.department_id=d.id)))
   FOR SHARE OF p,c;
   IF NOT FOUND THEN RAISE EXCEPTION 'Choose a registered shared customer and project' USING ERRCODE='42501'; END IF;
   doc:=doc||jsonb_build_object('customer',project_ref.customer,'project',project_ref.project,
     'referenceCompanyName',project_ref.company,'referenceDepartmentName',project_ref.department);
   IF doc->>'orderStatus'='Purchase order received' THEN
    reference_order:=coalesce(nullif(p_payload->>'sharedReferenceOrderId','')::bigint,nullif(p_payload->>'sharedOrderId','')::bigint);
    IF nullif(p_payload->>'sharedReferenceOrderId','') IS NOT NULL AND nullif(p_payload->>'sharedOrderId','') IS NOT NULL
      AND (p_payload->>'sharedReferenceOrderId')::bigint IS DISTINCT FROM (p_payload->>'sharedOrderId')::bigint THEN
       RAISE EXCEPTION 'Conflicting shared purchase order references';
    END IF;
    SELECT ord.order_number,ord.code erp_code,d.name department,co.name company INTO order_ref
    FROM budget_v2.orders ord JOIN budget_v2.projects p ON p.id=ord.project_id
    JOIN budget_v2.departments d ON d.id=coalesce(ord.primary_department_id,p.department_id)
    JOIN workspace_org_private.company_departments l ON l.shared_department_id=d.id JOIN pras_private.companies co ON co.id=l.company_id
    WHERE ord.id=reference_order AND ord.project_id=reference_project AND coalesce(ord.customer_id,p.customer_id)=reference_customer
     AND project_budget_live.master_scope(l.company_id,d.id) AND nullif(btrim(ord.order_number),'') IS NOT NULL
    FOR SHARE OF ord;
    IF NOT FOUND THEN RAISE EXCEPTION 'Choose the shared purchase order belonging to the selected project and customer' USING ERRCODE='42501'; END IF;
    PERFORM project_budget_live.dt(doc->>'poDate');
    doc:=doc||jsonb_build_object('po',order_ref.order_number,'clientPurchaseRequestNumber',order_ref.erp_code,
     'referenceCompanyName',order_ref.company,'referenceDepartmentName',order_ref.department);
   ELSIF doc->>'orderStatus'='Preliminary — awaiting purchase order' THEN
    doc:=doc||jsonb_build_object('po','','poDate','','clientPurchaseRequestNumber',ref);
   ELSE RAISE EXCEPTION 'Choose a valid purchase order status'; END IF;
   IF has_record AND old.reference_order_id IS NOT NULL AND old.reference_order_id IS DISTINCT FROM reference_order THEN
    RAISE EXCEPTION 'The linked shared client purchase order cannot be changed';
   END IF;
  ELSIF doc->>'orderStatus'='Purchase order received' THEN
   source_id:=nullif(p_payload->>'sharedOrderId','')::bigint;
   SELECT a.order_number,p.name project,coalesce(c.name,'') customer,d.name department,d.id shared_department,a.contract_value,a.code erp_code INTO o
   FROM budget_v2.orders a JOIN budget_v2.projects p ON p.id=a.project_id JOIN budget_v2.departments d ON d.id=coalesce(a.primary_department_id,p.department_id)
   LEFT JOIN budget_v2.customers c ON c.id=coalesce(a.customer_id,p.customer_id) WHERE a.id=source_id;
   IF NOT FOUND OR project_budget_live.norm(o.order_number)='' OR o.shared_department IS DISTINCT FROM owner_id
     OR EXISTS(select 1 from unnest(project_budget_live.shared_depts(source_id)) q(id)
       where (select count(*) from workspace_org_private.company_departments d where d.shared_department_id=q.id)<>1
          or not exists(select 1 from workspace_org_private.company_departments d where d.shared_department_id=q.id and d.company_id=co_id)) THEN RAISE EXCEPTION 'Choose an accessible client purchase order from Shared Data' USING ERRCODE='42501'; END IF;
   PERFORM project_budget_live.dt(doc->>'poDate');
   IF o.contract_value IS NOT NULL AND o.contract_value>0 AND nullif(btrim(doc->>'projectValueBeforeVat'),'') IS NOT NULL THEN
    IF (doc->>'projectValueBeforeVat') !~ '^[0-9]{1,15}(\.[0-9]{1,2})?$' THEN
      RAISE EXCEPTION 'Invalid project value excluding VAT' USING ERRCODE='22023';
    ELSIF (doc->>'projectValueBeforeVat')::numeric<>o.contract_value THEN
      RAISE EXCEPTION 'Value excluding VAT must match the registered client purchase order';
    END IF;
   END IF;
   po_key:=project_budget_live.norm(o.order_number);
   doc:=doc||jsonb_build_object('po',o.order_number,'customer',o.customer,'project',o.project,'department',o.department,'clientPurchaseRequestNumber',o.erp_code);
  ELSIF doc->>'orderStatus'='Preliminary — awaiting purchase order' THEN
   IF has_record AND old.source_order_id IS NOT NULL THEN RAISE EXCEPTION 'A linked client purchase order cannot be removed from this budget'; END IF;
   doc:=doc||jsonb_build_object('po','','poDate','','clientPurchaseRequestNumber',ref);
  ELSE RAISE EXCEPTION 'Choose a valid purchase order status'; END IF;
  IF btrim(coalesce(doc->>'customer',''))='' OR btrim(coalesce(doc->>'project',''))='' THEN RAISE EXCEPTION 'Customer and project are required'; END IF;
  IF project_budget_live.dt(doc->>'projectEnd')<project_budget_live.dt(doc->>'projectStart') OR project_budget_live.num(doc->>'advancePct')+project_budget_live.num(doc->>'retentionPct')>100 THEN RAISE EXCEPTION 'Project dates or budget rates are invalid'; END IF;
  ids:=project_budget_live.validate_document(doc,CASE WHEN independent THEN ARRAY[owner_id] ELSE project_budget_live.shared_depts(source_id) END);
  IF independent AND ids IS DISTINCT FROM ARRAY[owner_id] THEN
    RAISE EXCEPTION 'Enter costs only for this budget owner department; use separate budgets for the other departments' USING ERRCODE='42501';
  END IF;
  IF project_budget_live.dept(doc->>'department') IS DISTINCT FROM owner_id
   OR (owner_id=any(ids)) IS DISTINCT FROM true
   OR NOT project_budget_live.workflow_allowed_for_all(co_id,ids,'entry',CASE WHEN has_record THEN 'edit' ELSE 'add' END) THEN
    RAISE EXCEPTION 'Initiator access is required in every department on this budget' USING ERRCODE='42501';
  END IF;
  IF has_record AND old.source_order_id IS NOT NULL AND old.source_order_id IS DISTINCT FROM source_id THEN RAISE EXCEPTION 'The linked client purchase order cannot be changed'; END IF;
  IF has_record THEN
   IF doc->'data'->'actual' IS DISTINCT FROM old.document->'data'->'actual'
     OR doc->'rates'->'actual' IS DISTINCT FROM old.document->'rates'->'actual'
     OR doc->'rentalActual' IS DISTINCT FROM old.document->'rentalActual' THEN
    RAISE EXCEPTION 'Use the separately assigned Actual Costs action' USING ERRCODE='42501';
   END IF;
   UPDATE project_budget_live.budgets SET document=doc,source_order_id=source_id,order_key=po_key,reference_customer_id=reference_customer,reference_project_id=reference_project,reference_order_id=reference_order,department_ids=ids,version=version+1,updated_at=clock_timestamp() WHERE id=p_id RETURNING * INTO saved;
  ELSE
   IF EXISTS(select from jsonb_each(coalesce(doc->'data'->'actual','{}'::jsonb)) e
     where jsonb_typeof(e.value)<>'array' or case when jsonb_typeof(e.value)='array' then jsonb_array_length(e.value) else 0 end>0)
    OR EXISTS(select from jsonb_each_text(coalesce(doc->'rates'->'actual','{}'::jsonb)) e where coalesce(e.value,'') not in ('','0','0.0','0.00'))
    OR (doc ? 'rentalActual' AND doc->'rentalActual' NOT IN ('{}'::jsonb,'null'::jsonb)) THEN
    RAISE EXCEPTION 'Create the plan without actual costs or billing' USING ERRCODE='42501';
   END IF;
   INSERT INTO project_budget_live.budgets(id,temporary_ref,source_order_id,order_key,department_ids,document,workflow_company_id,workflow_owner_department_id,reference_customer_id,reference_project_id,reference_order_id)
    VALUES(p_id,ref,source_id,po_key,ids,doc,co_id,owner_id,reference_customer,reference_project,reference_order) RETURNING * INTO saved;
  END IF;
  PERFORM project_budget_live.replace_keys(p_id,doc);
 ELSE
  IF (p_action='submit' AND rights->'maySubmit'='true'::jsonb) OR (p_action='submit_direct_finance' AND rights->'maySubmitDirect'='true'::jsonb) THEN
    IF old.document->>'orderStatus'='Purchase order received' AND project_budget_live.dt(old.document->>'poDate') IS NULL THEN
      RAISE EXCEPTION 'Enter the client purchase order date before submitting for review';
    END IF;
    IF old.document->>'projectValueHeaderVersion'='1' AND
      (nullif(btrim(old.document->>'projectValueBeforeVat'),'') IS NULL OR nullif(btrim(old.document->>'projectValueAfterVat'),'') IS NULL) THEN
      RAISE EXCEPTION 'Enter both project values (excluding and including VAT) before submitting';
    END IF;
    IF NOT EXISTS(SELECT 1 FROM jsonb_each(old.document->'data'->'plan') j WHERE j.key<>'billing' AND jsonb_array_length(j.value)>0) THEN RAISE EXCEPTION 'Save planned costs before submitting'; END IF;
    UPDATE project_budget_live.budgets SET stage=CASE WHEN p_action='submit_direct_finance' THEN 'finance_submitted' ELSE 'submitted' END, direct_finance=(p_action='submit_direct_finance'),submitted_by=auth.uid(),reviewed_by=NULL,procurement_reviewed_by=NULL,approved_by=NULL WHERE id=p_id;
   ELSIF p_action='review' AND rights->'mayReview'='true'::jsonb THEN
    UPDATE project_budget_live.budgets SET stage='reviewed',reviewed_by=auth.uid() WHERE id=p_id;
   ELSIF p_action='review_second' AND rights->'mayReviewSecond'='true'::jsonb THEN
    UPDATE project_budget_live.budgets SET stage='procurement_reviewed',procurement_reviewed_by=auth.uid() WHERE id=p_id;
   ELSIF p_action='approve' AND rights->'mayApprove'='true'::jsonb THEN
    UPDATE project_budget_live.budgets SET stage='approved',approved_by=auth.uid() WHERE id=p_id;
   ELSIF p_action='return' AND rights->'mayReturn'='true'::jsonb THEN
    UPDATE project_budget_live.budgets SET
     stage=CASE old.stage WHEN 'procurement_reviewed' THEN 'reviewed' WHEN 'reviewed' THEN 'submitted' ELSE 'draft' END,
     direct_finance=false, submitted_by=CASE WHEN old.stage IN ('submitted','finance_submitted') THEN NULL ELSE old.submitted_by END,
     reviewed_by=CASE WHEN old.stage='procurement_reviewed' THEN old.reviewed_by ELSE NULL END,
     procurement_reviewed_by=NULL,approved_by=NULL WHERE id=p_id;
   ELSIF p_action='reopen' AND rights->'mayReopen'='true'::jsonb THEN
    UPDATE project_budget_live.budgets SET stage='draft',direct_finance=false,submitted_by=NULL,reviewed_by=NULL,procurement_reviewed_by=NULL,approved_by=NULL WHERE id=p_id;
   ELSIF p_action='archive' AND rights->'mayArchive'='true'::jsonb THEN
    UPDATE project_budget_live.budgets SET stage='archived',source_order_id=NULL,order_key=NULL WHERE id=p_id;
    DELETE FROM project_budget_live.detail_keys WHERE budget_id=p_id;
  ELSE RAISE EXCEPTION 'This workflow action is not available to this user' USING ERRCODE='42501';
  END IF;
  UPDATE project_budget_live.budgets SET version=version+1,updated_at=clock_timestamp() WHERE id=p_id RETURNING * INTO saved;
 END IF;
 INSERT INTO project_budget_live.events(budget_id,version,action,snapshot) VALUES(p_id,saved.version,p_action,CASE WHEN p_action IN ('approve','archive') THEN saved.document END);
 RETURN project_budget_live.pack(saved);
END $function$;

CREATE OR REPLACE FUNCTION project_budget_live.guard_invoice_pricing()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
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
 IF NOT (NEW.document ? 'boqPlan') AND new_method='Mixed' AND NEW.stage IN ('submitted','reviewed','procurement_reviewed','finance_submitted','approved')
   AND nullif(NEW.document#>>'{projectLifecycle,fixedContractValue}','') IS NULL THEN RAISE EXCEPTION 'Define fixed contract portion before submission'; END IF;
 PERFORM project_budget_live.validate_invoice_pricing(NEW.document);
 RETURN NEW;
END $function$;

CREATE OR REPLACE FUNCTION project_budget_live.guard_project_definition()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
 IF TG_OP='INSERT' THEN
  IF coalesce(NEW.document->'projectLifecycleActual','{}')<>'{}'::jsonb THEN RAISE EXCEPTION 'Create a plan without actual payment activity' USING ERRCODE='42501'; END IF;
 ELSE
  IF OLD.document ? 'projectLifecycle' AND NOT (NEW.document ? 'projectLifecycle') THEN RAISE EXCEPTION 'A saved project definition cannot be removed'; END IF;
  IF OLD.stage='draft' AND NEW.document->'projectLifecycleActual' IS DISTINCT FROM OLD.document->'projectLifecycleActual' THEN RAISE EXCEPTION 'Use the separately assigned Actual Payments action' USING ERRCODE='42501'; END IF;
  IF OLD.stage<>'draft' AND NEW.document->'projectLifecycle' IS DISTINCT FROM OLD.document->'projectLifecycle' THEN RAISE EXCEPTION 'Approved project definition and payment plan are locked' USING ERRCODE='42501'; END IF;
 END IF;
 PERFORM project_budget_live.validate_project_definition(NEW.document,NEW.stage IN ('submitted','reviewed','procurement_reviewed','finance_submitted','approved'));
 RETURN NEW;
END $function$;

CREATE OR REPLACE FUNCTION project_budget_live.commercial_document_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
 IF TG_OP='UPDATE' AND OLD.document->>'commercialTermsVersion'='1' AND NEW.document->>'commercialTermsVersion' IS DISTINCT FROM '1' THEN RAISE EXCEPTION 'Commercial terms cannot be removed from an upgraded budget'; END IF;
 PERFORM project_budget_live.validate_commercial_document(NEW.document,NEW.stage IN ('submitted','reviewed','procurement_reviewed','finance_submitted','approved'));
 RETURN NEW;
END $function$;

CREATE OR REPLACE FUNCTION public.project_budget_register_page(p_after uuid DEFAULT NULL::uuid, p_limit integer DEFAULT 50, p_search text DEFAULT NULL::text, p_stage text DEFAULT NULL::text, p_company uuid DEFAULT NULL::uuid, p_department bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE lim int:=least(50,greatest(1,coalesce(p_limit,50))); terms tsquery; found_rows jsonb;
BEGIN
 PERFORM budget_v2.require_operations_identity();
 PERFORM project_budget_live.workflow_actor_session();
 IF length(coalesce(p_search,''))>240 THEN RAISE EXCEPTION 'Search is limited to 240 characters' USING ERRCODE='22023'; END IF;
 IF p_stage IS NOT NULL AND p_stage NOT IN ('draft','submitted','reviewed','procurement_reviewed','finance_submitted','approved') THEN
  RAISE EXCEPTION 'Invalid Budget status' USING ERRCODE='22023'; END IF;
 IF nullif(btrim(p_search),'') IS NOT NULL THEN
  -- Prefix tokens permit typing the start of a reference or name. quote_literal
  -- makes arbitrary punctuation safe; no dynamic SQL or wildcard interpolation.
  SELECT (string_agg(quote_literal(tok)||':*',' & '))::tsquery INTO terms
  FROM unnest(tsvector_to_array(to_tsvector('pg_catalog.simple'::regconfig,p_search))) tok;
  IF terms IS NULL THEN RETURN jsonb_build_object('records','[]'::jsonb,'after',NULL); END IF;
 END IF;
 SELECT coalesce(jsonb_agg(project_budget_live.register_header(q.b,q.rights) ORDER BY (q.b).id),'[]'::jsonb) INTO found_rows
 FROM (
   SELECT b AS b,rights.v rights FROM project_budget_live.budgets b
   CROSS JOIN LATERAL (SELECT project_budget_live.workflow_assignment_state(b) v OFFSET 0) rights
   WHERE b.stage<>'archived' AND (p_after IS NULL OR b.id>p_after)
    AND (p_stage IS NULL OR b.stage=p_stage)
    AND (p_company IS NULL OR b.workflow_company_id=p_company)
    AND (p_department IS NULL OR b.workflow_owner_department_id=p_department)
    AND (terms IS NULL OR project_budget_live.register_search_vector(b.temporary_ref,b.stage,b.document)@@terms)
    AND rights.v->'mayView'='true'::jsonb
   ORDER BY b.id LIMIT lim+1
 ) q;
 IF jsonb_array_length(found_rows)>lim THEN RETURN jsonb_build_object('records',found_rows-lim,'after',found_rows->(lim-1)->>'id'); END IF;
 RETURN jsonb_build_object('records',found_rows,'after',NULL);
END $function$;

CREATE OR REPLACE FUNCTION project_budget_live.finance_monitor_budget_rows()
 RETURNS TABLE(company_id uuid, company text, department text, reference text, work_type text, stage text, owner text, waiting_since timestamp with time zone, due_date date)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
  PERFORM budget_v2.require_operations_identity();
  RETURN QUERY
  WITH masters AS (
    SELECT r.company_id AS co,r.department_id AS dep,r.id::text AS ref,
           CASE r.kind WHEN 'customer' THEN 'Customer' WHEN 'project' THEN 'Project'
                       WHEN 'cpr' THEN 'Client Purchase Request' END AS typ,
           CASE r.state WHEN 'department' THEN 'Department Review' WHEN 'finance' THEN 'Finance Approval'
                        ELSE 'Returned' END AS st,
           CASE r.state WHEN 'department' THEN 'Department Manager (role)' WHEN 'finance' THEN 'Finance Manager (role)'
                        ELSE COALESCE(NULLIF(btrim(m.display_name),''),'Initiator (role)') END AS own,
           r.stage_entered_at AS since
    FROM project_budget_live.master_requests r
    LEFT JOIN budget_v2.members m ON m.user_id=r.created_by AND m.active AND m.removed_at IS NULL
    WHERE r.state IN ('department','finance','returned') AND r.kind IN ('customer','project','cpr')
      AND project_budget_live.master_scope(r.company_id,r.department_id)
  ), budgets AS (
    SELECT b.workflow_company_id AS co,b.workflow_owner_department_id AS dep,
           COALESCE(NULLIF(b.temporary_ref,''),b.id::text) AS ref,'Project Budget'::text AS typ,
           (CASE b.stage WHEN 'submitted' THEN 'Department Review' WHEN 'reviewed' THEN 'Procurement Review'
                         WHEN 'finance_submitted' THEN 'Direct Finance Approval' WHEN 'procurement_reviewed' THEN 'Finance Approval' ELSE 'Initiator Correction' END) ||
             CASE WHEN ev.action='return' THEN ' (Returned)' ELSE '' END AS st,
           CASE b.stage WHEN 'submitted' THEN 'Department Manager (role)' WHEN 'reviewed' THEN 'Procurement Manager (role)'
                        WHEN 'finance_submitted' THEN 'Finance Manager (role)' WHEN 'procurement_reviewed' THEN 'Finance Manager (role)'
                        ELSE COALESCE(NULLIF(btrim(m.display_name),''),'Initiator (role)') END AS own,
           ev.at AS since
    FROM project_budget_live.budgets b
    LEFT JOIN LATERAL (
      SELECT e.action,e.at
      FROM project_budget_live.events e
      WHERE e.budget_id=b.id AND e.version<=b.version
        AND e.action IN ('submit','submit_direct_finance','review','review_second','approve','return','reopen','archive')
      ORDER BY e.version DESC,e.id DESC LIMIT 1
    ) ev ON TRUE
    LEFT JOIN budget_v2.members m ON m.user_id=b.created_by AND m.active AND m.removed_at IS NULL
    WHERE b.stage IN ('submitted','reviewed','procurement_reviewed','finance_submitted') OR (b.stage='draft' AND ev.action='return')
  ), flow AS (SELECT * FROM masters UNION ALL SELECT * FROM budgets)
  SELECT f.co,c.name::text,d.name::text,f.ref,f.typ,f.st,f.own,f.since,NULL::date
  FROM flow f
  JOIN workspace_org_private.company_departments cd ON cd.company_id=f.co AND cd.shared_department_id=f.dep
  JOIN budget_v2.departments d ON d.id=cd.shared_department_id
  JOIN pras_private.companies c ON c.id=f.co
  WHERE project_budget_live.workflow_role_allowed(f.co,project_budget_live.workflow_company_department(f.co,'finance'),'approver','approve');
END;
$function$;

CREATE OR REPLACE FUNCTION project_budget_live.personal_budget_pending_count()
 RETURNS bigint
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
declare n bigint; master_count bigint; j jsonb; v_actor uuid:=auth.uid();
begin
 perform project_budget_live.workflow_actor_session();
 select count(*) into n from project_budget_live.budgets b
 cross join lateral (select project_budget_live.workflow_assignment_state(b) as rights) a
 left join lateral (select e.action from project_budget_live.events e where e.budget_id=b.id
  and e.version<=b.version and e.action in('submit','submit_direct_finance','review','review_second','approve','return','reopen','archive') order by e.version desc,e.id desc limit 1) ev on true
 where (a.rights->'mayView')='true'::jsonb and
  ((b.stage='submitted' and (a.rights->'mayReview')='true'::jsonb)
   or (b.stage='reviewed' and (a.rights->'mayReviewSecond')='true'::jsonb)
   or (b.stage in('reviewed','procurement_reviewed','finance_submitted') and (a.rights->'mayApprove')='true'::jsonb)
   or (b.stage in('submitted','reviewed','procurement_reviewed','finance_submitted') and (a.rights->'mayReturn')='true'::jsonb)
   or (b.stage='draft' and ev.action='return' and b.created_by=v_actor and ((a.rights->'mayEdit')='true'::jsonb or (a.rights->'maySubmit')='true'::jsonb)));
 j:=public.project_budget_master_workspace();
 select count(distinct x->>'id') into master_count from jsonb_array_elements(j->'requests') x
 where x->'can_review'='true'::jsonb or x->'can_approve'='true'::jsonb or x->'can_return'='true'::jsonb
 or (x->>'state'='returned' and x->>'created_by'=v_actor::text and (j->'can_start'='true'::jsonb or j->'can_edit'='true'::jsonb));
 return n+master_count;
end $function$;

CREATE OR REPLACE FUNCTION public.project_budget_recycle_bin_action(p_id uuid, p_token uuid, p_action text, p_confirm_ref text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE t project_budget_live.budget_recycle_bin%ROWTYPE;
        b project_budget_live.budgets%ROWTYPE;
        restored project_budget_live.budgets%ROWTYPE;
BEGIN
  PERFORM budget_v2.require_operations_identity();
  PERFORM project_budget_live.workflow_actor_session();
  SELECT * INTO t FROM project_budget_live.budget_recycle_bin WHERE budget_id=p_id AND project_budget_live.master_finance_access(company_id) FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Budget not available in recycle bin' USING ERRCODE='42501';END IF;
  PERFORM project_budget_live.require_recycle_finance(t.company_id);
  IF t.deletion_token IS DISTINCT FROM p_token THEN RAISE EXCEPTION 'Recycle bin entry changed; reload' USING ERRCODE='40001';END IF;
  IF p_action='purge' THEN
    IF p_confirm_ref IS DISTINCT FROM t.budget_snapshot->>'temporary_ref' THEN
      RAISE EXCEPTION 'Type the exact budget reference to permanently delete it' USING ERRCODE='22023';
    END IF;
    DELETE FROM project_budget_live.budget_recycle_bin WHERE budget_id=p_id;
    RETURN jsonb_build_object('id',p_id,'purged',true);
  ELSIF p_action='restore' THEN
    b:=jsonb_populate_record(NULL::project_budget_live.budgets,t.budget_snapshot);
    b.direct_finance:=coalesce(b.direct_finance,false);
    -- A new budget may have been created against this order while the original was in the bin.
    -- Avoid conflicting approved or ambiguous pricing bases; keep the bin entry on failure.
    LOCK TABLE project_budget_live.budgets IN SHARE ROW EXCLUSIVE MODE;
    IF b.reference_order_id IS NOT NULL AND EXISTS(
      SELECT 1 FROM project_budget_live.budgets a
      WHERE a.workflow_company_id=b.workflow_company_id AND a.workflow_owner_department_id=b.workflow_owner_department_id
        AND a.reference_order_id=b.reference_order_id AND a.stage<>'archived'
        AND (a.stage='approved')=(b.stage='approved')
    ) THEN RAISE EXCEPTION 'A conflicting budget now exists for this client order and department; the original remains in Recycle Bin' USING ERRCODE='23505'; END IF;
    -- Restore the original identity, complete document, workflow/approval actors, and
    -- original event history. Increment the version so stale editors cannot overwrite.
    b.version:=b.version+1;
    b.updated_at:=clock_timestamp();
    INSERT INTO project_budget_live.budgets SELECT (b).* RETURNING * INTO restored;
    IF to_jsonb(restored) IS DISTINCT FROM to_jsonb(b) THEN
      RAISE EXCEPTION 'Current budget validation would change the archived record; restore cancelled' USING ERRCODE='23514';
    END IF;
    INSERT INTO project_budget_live.detail_keys SELECT * FROM jsonb_populate_recordset(NULL::project_budget_live.detail_keys,t.detail_keys_snapshot);
    INSERT INTO project_budget_live.events OVERRIDING SYSTEM VALUE SELECT * FROM jsonb_populate_recordset(NULL::project_budget_live.events,t.events_snapshot);
    INSERT INTO project_budget_live.on_behalf_events SELECT * FROM jsonb_populate_recordset(NULL::project_budget_live.on_behalf_events,t.behalf_snapshot);
    -- INSERT fires the existing projection trigger. Keep all historical events intact.
    INSERT INTO project_budget_live.events(budget_id,version,action,actor,snapshot)
      VALUES(p_id,b.version,'restore',auth.uid(),restored.document);
    DELETE FROM project_budget_live.budget_recycle_bin WHERE budget_id=p_id;
    RETURN jsonb_build_object('id',p_id,'restored',true,'version',restored.version);
  END IF;
  RAISE EXCEPTION 'Invalid recycle bin action' USING ERRCODE='22023';
END $function$;

COMMIT;
