
-- Budget only: preserve existing PRAS, Pricing and the shared grant registry.
lock table project_budget_live.budgets in access exclusive mode;
do $guard$
begin
 if exists(select from project_budget_live.budgets)
  or exists(select from pras_private.central_nodes n where split_part(n.path,'/',3)='budget') then
  raise exception 'Project Budgeting changed; review existing budgets and grants before enabling the new workflow.';
 end if;
end
$guard$;
alter table project_budget_live.budgets add column workflow_company_id uuid,
 add column workflow_owner_department_id bigint, add column procurement_reviewed_by uuid;
alter table project_budget_live.budgets drop constraint budgets_stage_check;
alter table project_budget_live.budgets add constraint budgets_stage_check
 check (stage in ('draft','submitted','reviewed','procurement_reviewed','approved','archived'));
alter table project_budget_live.budgets add constraint budgets_verified_dual_review
 check ((stage not in ('procurement_reviewed','approved') or
   (submitted_by is not null and reviewed_by is not null and procurement_reviewed_by is not null
    and submitted_by<>reviewed_by and submitted_by<>procurement_reviewed_by and reviewed_by<>procurement_reviewed_by))
 and (stage<>'approved' or (approved_by is not null and approved_by<>submitted_by and approved_by<>reviewed_by and approved_by<>procurement_reviewed_by)));
alter table project_budget_live.budgets add constraint budgets_workflow_organization
 check (workflow_company_id is not null and workflow_owner_department_id is not null
   and workflow_owner_department_id=any(department_ids));
-- Isolated proof. No production endpoint or data migration.
create function project_budget_live.next_review_transition(
 stage text, command text, actor uuid, initiator uuid, first_reviewer uuid,
 second_reviewer uuid, assigned_department_manager boolean, assigned_procurement_manager boolean,
 assigned_finance_manager boolean
) returns text language sql immutable set search_path='' as $$
 select case
  when actor is null or initiator is null or actor=initiator or actor=first_reviewer or actor=second_reviewer then null
  when stage='submitted' and command='review' and assigned_department_manager is true
    and first_reviewer is null and second_reviewer is null then 'reviewed'
  when stage='reviewed' and command='review_second' and assigned_procurement_manager is true
    and first_reviewer is not null and first_reviewer<>initiator and second_reviewer is null then 'procurement_reviewed'
  when stage='procurement_reviewed' and command='approve' and assigned_finance_manager is true
    and first_reviewer is not null and second_reviewer is not null
    and first_reviewer<>second_reviewer and first_reviewer<>initiator and second_reviewer<>initiator then 'approved'
  else null
 end
$$;
revoke all on function project_budget_live.next_review_transition(text,text,uuid,uuid,uuid,uuid,boolean,boolean,boolean) from public;

create function project_budget_live.patch_actuals_only(original jsonb,patch jsonb)
returns jsonb language plpgsql immutable set search_path='' as $$
declare output jsonb:=original; field record;
begin
 if jsonb_typeof(original->'data'->'actual') is distinct from 'object'
   or jsonb_typeof(patch) is distinct from 'object' or patch='{}'::jsonb
 then raise exception 'Send actual cost groups only' using errcode='22023';end if;
 if exists(select from jsonb_each(patch) x
   where x.key not in ('materials','labor','equipment','services','contract','assets','supplies')
     or jsonb_typeof(x.value) is distinct from 'array')
 then raise exception 'Send actual cost groups only' using errcode='22023';end if;
 for field in select * from jsonb_each(patch) loop
  output:=jsonb_set(output,array['data','actual',field.key],field.value,true);
 end loop;
 return output;
end
$$;
revoke all on function project_budget_live.patch_actuals_only(jsonb,jsonb) from public;
-- Draft: exact-company Budget grants; Procurement and Finance are resolved
-- from the existing company register, never from a different company's department.
create function project_budget_live.workflow_role_allowed(p_company uuid,p_shared_department bigint,p_role text,p_permission text)
returns boolean language sql stable set search_path='' as $$
 select exists (
  select 1 from pras_private.central_effective e
  join pras_private.departments d on d.id::text=e.department_id
  join workspace_org_private.company_departments s on s.company_id=e.company_id and s.shared_department_id=d.shared_id
  where e.member=auth.uid() and e.company_id=p_company and e.portal='budget'
    and d.shared_id=p_shared_department
    and split_part(e.path,'/',4)=p_role and split_part(e.path,'/',5)=p_permission
 )
$$;
revoke all on function project_budget_live.workflow_role_allowed(uuid,bigint,text,text) from public;

create function project_budget_live.workflow_company_department(p_company uuid,p_purpose text)
returns bigint language sql stable set search_path='' as $$
 select case when count(*)=1 then min(s.shared_department_id) end
 from workspace_org_private.company_departments s
 join budget_v2.departments d on d.id=s.shared_department_id
 where s.company_id=p_company and ((p_purpose='procurement' and lower(btrim(d.name))='procurement') or
   (p_purpose='finance' and lower(btrim(d.name)) in ('finance','financial')))
$$;
revoke all on function project_budget_live.workflow_company_department(uuid,text) from public;

create function project_budget_live.workflow_allowed_for_all(p_company uuid,p_departments bigint[],p_role text,p_permission text)
returns boolean language sql stable set search_path='' as $$
 select p_company is not null and coalesce(cardinality(p_departments),0)>0
  and not exists(select from unnest(p_departments) d where
   d is null or not project_budget_live.workflow_role_allowed(p_company,d,p_role,p_permission))
$$;
revoke all on function project_budget_live.workflow_allowed_for_all(uuid,bigint[],text,text) from public;

create or replace function project_budget_live.budget_tree_catalog()
returns jsonb language sql immutable set search_path='' as $$
 select '{"title":"Project Budgeting","title_ar":"موازنة المشاريع","roles":{
 "entry":["Initiator","add","edit","submit"],
 "reviewer":["Department Manager","review","return"],
 "procurement_manager":["Procurement Manager","review_second","return"],
 "approver":["Finance Manager","approve","return"],
 "report":["Reporting permissions","read","export"],
 "actuals":["Actual cost permissions","enter"]
 }}'::jsonb
$$;
create function project_budget_live.workflow_actor_session() returns void language plpgsql stable set search_path='' as $$
begin
 if auth.uid() is null or exists(select 1 from auth.users u where u.id=auth.uid() and u.raw_app_meta_data->>'workspace_first_login_pending'='true')
  or not exists(select 1 from budget_v2.members m where m.user_id=auth.uid() and m.active and m.removed_at is null and
      (m.system_admin or exists(select from pras_private.central_effective e where e.member=m.user_id and e.portal='budget')))
 then raise exception 'Verified Project Budgeting access is required' using errcode='42501';
 end if;
end
$$;
revoke all on function project_budget_live.workflow_actor_session() from public;
create function project_budget_live.workflow_assignment_state(b project_budget_live.budgets) returns jsonb
language sql stable set search_path='' as $$
 with roles as (
  select
   project_budget_live.workflow_allowed_for_all(b.workflow_company_id,b.department_ids,'entry','edit') as entry_edit,
   project_budget_live.workflow_allowed_for_all(b.workflow_company_id,b.department_ids,'entry','submit') as entry_submit,
   project_budget_live.workflow_allowed_for_all(b.workflow_company_id,b.department_ids,'actuals','enter') as actual_entry,
   project_budget_live.workflow_allowed_for_all(b.workflow_company_id,b.department_ids,'report','read') as report_read,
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
  'mayView', project_budget_live.is_system_admin() or entry_edit or entry_submit or (actual_entry and b.stage='approved') or report_read or report_export or
    (b.stage='approved' and final_review) or
    (b.stage='submitted' and (first_review or first_return)) or
    (b.stage='reviewed' and (second_review or second_return)) or
    (b.stage='procurement_reviewed' and (final_review or final_return)),
  'mayEdit',b.stage='draft' and entry_edit,'maySubmit',b.stage='draft' and entry_submit,
  'mayReview',may_review,'mayReviewSecond',may_second,'mayApprove',may_approve,'mayReturn',may_return,
  'mayEnterActualCosts',b.stage='approved' and actual_entry,
  'mayEditOtherActuals',b.stage<>'archived' and entry_edit,
  'mayViewReports',report_read,'mayExportReports',report_export,
  'mayArchive',b.stage='draft' and project_budget_live.is_system_admin(),
  'mayReopen',b.stage='approved' and final_review
 ) from rights
$$;
revoke all on function project_budget_live.workflow_assignment_state(project_budget_live.budgets) from public;

create or replace function project_budget_live.pack(b project_budget_live.budgets)
returns jsonb language sql stable set search_path='' as $$
 select b.document||jsonb_build_object('id',b.id,'ref',b.temporary_ref,'sharedOrderId',b.source_order_id,
 'version',b.version,'workflow',b.stage,'updatedAt',b.updated_at)||project_budget_live.workflow_assignment_state(b)
$$;

create or replace function workspace_operations_impl.project_budget_list(p_after uuid default null::uuid,p_limit integer default 25)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare output jsonb; lim int:=least(50,greatest(1,coalesce(p_limit,25)));
begin
 perform project_budget_live.workflow_actor_session();
 select coalesce(jsonb_agg(project_budget_live.pack(q) order by q.id),'[]'::jsonb) into output from (
  select b.* from project_budget_live.budgets b
  where b.stage<>'archived' and (p_after is null or b.id>p_after)
    and (project_budget_live.workflow_assignment_state(b)->'mayView')='true'::jsonb order by b.id limit lim
 ) q;
 return jsonb_build_object('records',output,'after',case when jsonb_array_length(output)=lim then output->(lim-1)->>'id' end);
end
$$;

create or replace function workspace_operations_impl.project_budget_catalog()
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare depts jsonb; orders jsonb; caps jsonb; co_id uuid; home_department bigint;
begin
 perform project_budget_live.workflow_actor_session();
 select h.company_id,h.shared_department_id into co_id,home_department
 from workspace_org_private.employee_home_org h where h.user_id=auth.uid();
 caps:=coalesce(public.budget_v2_access(),'{}'::jsonb)||jsonb_build_object('can_view',true,'can_input',
   project_budget_live.workflow_role_allowed(co_id,home_department,'entry','add'));
 select coalesce(jsonb_agg(jsonb_build_object('name',d.name) order by d.name),'[]'::jsonb) into depts
 from budget_v2.departments d
 where project_budget_live.workflow_role_allowed(co_id,d.id,'entry','add') or project_budget_live.workflow_role_allowed(co_id,d.id,'entry','edit');
 select coalesce(jsonb_agg(to_jsonb(x) order by x.po),'[]'::jsonb) into orders from (
  select o.id,o.order_number po,coalesce(c.name,'') customer,p.name project,d.name department,
  to_char(o.start_date,'YYYY-MM-DD') project_start,to_char(o.end_date,'YYYY-MM-DD') project_end
  from budget_v2.orders o join budget_v2.projects p on p.id=o.project_id
  join budget_v2.departments d on d.id=coalesce(o.primary_department_id,p.department_id)
  left join budget_v2.customers c on c.id=coalesce(o.customer_id,p.customer_id)
  where d.id=home_department and nullif(btrim(o.order_number),'') is not null
   and (select count(*) from workspace_org_private.company_departments l where l.shared_department_id=d.id)=1
   and project_budget_live.workflow_allowed_for_all(co_id,project_budget_live.shared_depts(o.id),'entry','add')
 ) x;
 return jsonb_build_object('access',caps,'departments',depts,'orders',orders);
end
$$;
CREATE OR REPLACE FUNCTION workspace_operations_impl.project_budget_action(p_id uuid, p_version integer, p_action text, p_payload jsonb DEFAULT NULL::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE old project_budget_live.budgets; saved project_budget_live.budgets; doc jsonb; o record; ids bigint[]; current_ids bigint[]; source_id bigint; po_key text; ref text;
 has_record boolean; rights jsonb; co_id uuid; owner_id bigint;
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
 IF p_action='save_actual_costs' THEN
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
   IF NOT project_budget_live.workflow_role_allowed(co_id,owner_id,'entry','add') THEN
    RAISE EXCEPTION 'Initiator permission required in the primary department' USING ERRCODE='42501';
   END IF;
  END IF;
  IF p_id IS NULL OR jsonb_typeof(p_payload) IS DISTINCT FROM 'object' OR octet_length(p_payload::text)>1500000 THEN RAISE EXCEPTION 'Invalid budget payload'; END IF;
  ref:=CASE WHEN has_record THEN old.temporary_ref ELSE upper(p_payload->>'ref') END;
  doc:=p_payload - ARRAY['id','ref','sharedOrderId','version','workflow','updatedAt','mayEdit','maySubmit','mayView','mayReview','mayReviewSecond','mayApprove','mayReturn','mayEnterActualCosts','mayEditOtherActuals','mayViewReports','mayExportReports','mayReopen','mayArchive','createdBy','sample','approvedBudget'];
  IF coalesce(doc->>'type','') NOT IN ('Build & Operate / Monthly Rental','Industrial Construction & Fabrication','Local or Imported Supply','Technical Services') THEN RAISE EXCEPTION 'Choose a project type'; END IF;
  IF length(coalesce(doc->>'customer',''))>300 OR length(coalesce(doc->>'project',''))>300 THEN RAISE EXCEPTION 'Project and customer names are too long'; END IF;
  IF doc->>'orderStatus'='Purchase order received' THEN
   source_id:=nullif(p_payload->>'sharedOrderId','')::bigint;
   SELECT a.order_number,p.name project,coalesce(c.name,'') customer,d.name department,d.id shared_department INTO o
   FROM budget_v2.orders a JOIN budget_v2.projects p ON p.id=a.project_id JOIN budget_v2.departments d ON d.id=coalesce(a.primary_department_id,p.department_id)
   LEFT JOIN budget_v2.customers c ON c.id=coalesce(a.customer_id,p.customer_id) WHERE a.id=source_id;
   IF NOT FOUND OR project_budget_live.norm(o.order_number)='' OR o.shared_department IS DISTINCT FROM owner_id
     OR EXISTS(select 1 from unnest(project_budget_live.shared_depts(source_id)) q(id)
       where (select count(*) from workspace_org_private.company_departments d where d.shared_department_id=q.id)<>1
          or not exists(select 1 from workspace_org_private.company_departments d where d.shared_department_id=q.id and d.company_id=co_id)) THEN RAISE EXCEPTION 'Choose an accessible client purchase order from Shared Data' USING ERRCODE='42501'; END IF;
   IF project_budget_live.dt(doc->>'poDate') IS NULL THEN RAISE EXCEPTION 'Client purchase order date is required'; END IF;
   po_key:=project_budget_live.norm(o.order_number);
   doc:=doc||jsonb_build_object('po',o.order_number,'customer',o.customer,'project',o.project,'department',o.department);
  ELSIF doc->>'orderStatus'='Preliminary — awaiting purchase order' THEN
   IF has_record AND old.source_order_id IS NOT NULL THEN RAISE EXCEPTION 'A linked client purchase order cannot be removed from this budget'; END IF;
   doc:=doc||jsonb_build_object('po','','poDate','');
  ELSE RAISE EXCEPTION 'Choose a valid purchase order status'; END IF;
  IF btrim(coalesce(doc->>'customer',''))='' OR btrim(coalesce(doc->>'project',''))='' THEN RAISE EXCEPTION 'Customer and project are required'; END IF;
  IF project_budget_live.dt(doc->>'projectEnd')<project_budget_live.dt(doc->>'projectStart') OR project_budget_live.num(doc->>'advancePct')+project_budget_live.num(doc->>'retentionPct')>100 THEN RAISE EXCEPTION 'Project dates or budget rates are invalid'; END IF;
  ids:=project_budget_live.validate_document(doc,project_budget_live.shared_depts(source_id));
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
   UPDATE project_budget_live.budgets SET document=doc,source_order_id=source_id,order_key=po_key,department_ids=ids,version=version+1,updated_at=clock_timestamp() WHERE id=p_id RETURNING * INTO saved;
  ELSE
   IF EXISTS(select from jsonb_each(coalesce(doc->'data'->'actual','{}'::jsonb)) e
     where jsonb_typeof(e.value)<>'array' or case when jsonb_typeof(e.value)='array' then jsonb_array_length(e.value) else 0 end>0)
    OR EXISTS(select from jsonb_each_text(coalesce(doc->'rates'->'actual','{}'::jsonb)) e where coalesce(e.value,'') not in ('','0','0.0','0.00'))
    OR (doc ? 'rentalActual' AND doc->'rentalActual' NOT IN ('{}'::jsonb,'null'::jsonb)) THEN
    RAISE EXCEPTION 'Create the plan without actual costs or billing' USING ERRCODE='42501';
   END IF;
   INSERT INTO project_budget_live.budgets(id,temporary_ref,source_order_id,order_key,department_ids,document,workflow_company_id,workflow_owner_department_id)
    VALUES(p_id,ref,source_id,po_key,ids,doc,co_id,owner_id) RETURNING * INTO saved;
  END IF;
  PERFORM project_budget_live.replace_keys(p_id,doc);
 ELSE
  IF p_action='submit' AND rights->'maySubmit'='true'::jsonb THEN
    IF NOT EXISTS(SELECT 1 FROM jsonb_each(old.document->'data'->'plan') j WHERE j.key<>'billing' AND jsonb_array_length(j.value)>0) THEN RAISE EXCEPTION 'Save planned costs before submitting'; END IF;
    UPDATE project_budget_live.budgets SET stage='submitted',submitted_by=auth.uid(),reviewed_by=NULL,procurement_reviewed_by=NULL,approved_by=NULL WHERE id=p_id;
   ELSIF p_action='review' AND rights->'mayReview'='true'::jsonb THEN
    UPDATE project_budget_live.budgets SET stage='reviewed',reviewed_by=auth.uid() WHERE id=p_id;
   ELSIF p_action='review_second' AND rights->'mayReviewSecond'='true'::jsonb THEN
    UPDATE project_budget_live.budgets SET stage='procurement_reviewed',procurement_reviewed_by=auth.uid() WHERE id=p_id;
   ELSIF p_action='approve' AND rights->'mayApprove'='true'::jsonb THEN
    UPDATE project_budget_live.budgets SET stage='approved',approved_by=auth.uid() WHERE id=p_id;
   ELSIF p_action='return' AND rights->'mayReturn'='true'::jsonb THEN
    UPDATE project_budget_live.budgets SET
     stage=CASE old.stage WHEN 'procurement_reviewed' THEN 'reviewed' WHEN 'reviewed' THEN 'submitted' ELSE 'draft' END,
     submitted_by=CASE WHEN old.stage='submitted' THEN NULL ELSE old.submitted_by END,
     reviewed_by=CASE WHEN old.stage='procurement_reviewed' THEN old.reviewed_by ELSE NULL END,
     procurement_reviewed_by=NULL,approved_by=NULL WHERE id=p_id;
   ELSIF p_action='reopen' AND rights->'mayReopen'='true'::jsonb THEN
    UPDATE project_budget_live.budgets SET stage='draft',submitted_by=NULL,reviewed_by=NULL,procurement_reviewed_by=NULL,approved_by=NULL WHERE id=p_id;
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
