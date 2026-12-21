-- Explicit company-scoped Finance operational coverage; installed disabled.
-- No user assignments, records or financial balances are changed upon installation.
set local lock_timeout = '5s';

-- Section: 01-scoped-mode.sql
-- Candidate only: explicit company-scoped activation, never automatic.
-- The grant remains ineffective if any of the original Finance assignments is revoked.
create table workspace_org_private.finance_solo_grants (
 member uuid not null references budget_v2.members(user_id) on delete cascade,
 company_id uuid not null references pras_private.companies(id),
 enabled boolean not null default false,
 changed_at timestamptz not null default clock_timestamp(),
 changed_by uuid not null,
 primary key(member,company_id)
);
alter table workspace_org_private.finance_solo_grants enable row level security;
revoke all on workspace_org_private.finance_solo_grants from public,anon,authenticated;
create table workspace_org_private.finance_solo_grant_events(
 id bigint generated always as identity primary key,
 member uuid not null,company_id uuid not null,enabled boolean not null,
 actor uuid not null,changed_at timestamptz not null default clock_timestamp()
);
alter table workspace_org_private.finance_solo_grant_events enable row level security;
revoke all on workspace_org_private.finance_solo_grant_events from public,anon,authenticated;

create view workspace_org_private.finance_solo_eligible as
select distinct g.member,g.company_id from (select h.user_id member,h.company_id from workspace_org_private.employee_home_org h) g
join budget_v2.members m on m.user_id=g.member
where m.active and not m.system_admin and m.removed_at is null
 and exists(select 1 from workspace_org_private.employee_home_org h where h.user_id=g.member and h.company_id=g.company_id)
 and not exists(select 1 from pras_private.master_user_grants p where p.member=g.member and p.enabled)
 and exists(select 1 from workspace_org_private.pricing_assignment_grants a
  join workspace_org_private.pricing_assignment_choices c using(company_id,shared_department_id,role_code,permission_code)
  where a.member=g.member and a.company_id=g.company_id and a.role_code='approver' and a.permission_code='approve')
 and not exists(select 1 from (values ('budget','approver'),('pras','finance')) x(portal,role)
 where not exists(
  select 1 from pras_private.central_nodes n join pras_private.central_paths p using(path)
  where n.member=g.member and p.depth=5 and split_part(n.path,'/',1)=g.company_id::text
  and split_part(n.path,'/',3)=x.portal and split_part(n.path,'/',4)=x.role and split_part(n.path,'/',5)='approve'
  and not exists(select 1 from generate_series(1,4) i
   where not exists(select 1 from pras_private.central_nodes parent
    where parent.member=n.member and parent.path=array_to_string((string_to_array(n.path,'/'))[1:i],'/')))
 ));
revoke all on workspace_org_private.finance_solo_eligible from public,anon,authenticated;
create view workspace_org_private.finance_solo_scope as
select g.member,g.company_id from workspace_org_private.finance_solo_grants g
join workspace_org_private.finance_solo_eligible e using(member,company_id)
where g.enabled;
revoke all on workspace_org_private.finance_solo_scope from public,anon,authenticated;
create function workspace_org_private.finance_solo_allowed(p_company uuid,p_actor uuid)
returns boolean language sql stable set search_path='' as $$
select coalesce(p_actor=auth.uid() and auth.jwt()->>'aal'='aal2'
 and exists(select 1 from jsonb_array_elements(case when jsonb_typeof(auth.jwt()->'amr')='array' then auth.jwt()->'amr' else '[]'::jsonb end) a where a->>'method' in ('totp','mfa/totp'))
 and exists(select 1 from auth.sessions s join auth.users u on u.id=s.user_id where s.id::text=lower(coalesce(auth.jwt()->>'session_id','')) and s.user_id=p_actor
 and (s.not_after is null or s.not_after>now()) and u.raw_app_meta_data->>'workspace_first_login_pending' is distinct from 'true')
 and exists(select 1 from workspace_org_private.finance_solo_scope x where x.member=p_actor and x.company_id=p_company),false)
$$;
revoke all on function workspace_org_private.finance_solo_allowed(uuid,uuid) from public,anon,authenticated;

create or replace view pras_private.central_effective as
WITH manual AS (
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
        )
 SELECT m.member,
    m.path,
    m.company_id,
    m.department_id,
    m.portal
   FROM manual m
  WHERE NOT (m.portal = 'pras'::text AND (split_part(m.path, '/'::text, 4) = ANY (ARRAY['finance'::text, 'final'::text])) AND (EXISTS ( SELECT 1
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
 SELECT g.member,p.path,c.company_id,c.department_id,c.portal
 FROM workspace_org_private.finance_solo_scope g
 JOIN pras_private.central_portal_departments c ON c.company_id=g.company_id AND c.portal IN ('budget','pras')
 JOIN pras_private.central_paths p ON p.depth=5 AND split_part(p.path,'/',1)=g.company_id::text
 AND split_part(p.path,'/',2)=c.department_id AND split_part(p.path,'/',3)=c.portal
 WHERE workspace_org_private.finance_solo_allowed(g.company_id,g.member);

create or replace view workspace_org_private.pricing_effective_assignments as
SELECT g.member,
    g.company_id,
    g.shared_department_id AS department_id,
    c.path,
    c.role_code,
    c.permission_code,
    c.company,
    c.department
   FROM workspace_org_private.pricing_assignment_grants g
     JOIN workspace_org_private.pricing_assignment_choices c USING (company_id, shared_department_id, role_code, permission_code)
     JOIN budget_v2.members m ON m.user_id = g.member AND m.active AND NOT m.system_admin AND m.removed_at IS NULL
  WHERE NOT (g.role_code = 'approver'::text AND (EXISTS ( SELECT 1
           FROM workspace_org_private.operational_master_portal_scope x
          WHERE x.member = g.member AND x.company_id = g.company_id)))
UNION
 SELECT g.member,
    c.company_id,
    c.shared_department_id AS department_id,
    c.path,
    c.role_code,
    c.permission_code,
    c.company,
    c.department
   FROM workspace_org_private.operational_master_portal_scope g
     JOIN workspace_org_private.pricing_assignment_choices c ON c.company_id = g.company_id
     JOIN workspace_org_private.company_departments cd ON cd.company_id = c.company_id AND cd.shared_department_id = c.shared_department_id
  WHERE c.role_code = 'entry'::text AND c.permission_code = 'add'::text OR c.role_code = 'entry'::text AND c.permission_code = 'edit'::text OR c.role_code = 'entry'::text AND c.permission_code = 'delete'::text OR c.role_code = 'entry'::text AND c.permission_code = 'submit'::text OR c.role_code = 'entry'::text AND c.permission_code = 'issue'::text OR c.role_code = 'entry'::text AND c.permission_code = 'read'::text OR c.role_code = 'entry'::text AND c.permission_code = 'export'::text OR c.role_code = 'reviewer'::text AND c.permission_code = 'review'::text OR c.role_code = 'reviewer'::text AND c.permission_code = 'return'::text OR c.role_code = 'reviewer'::text AND c.permission_code = 'technical_review'::text OR c.role_code = 'reviewer'::text AND c.permission_code = 'read'::text OR c.role_code = 'reviewer'::text AND c.permission_code = 'export'::text OR c.role_code = 'project_manager'::text AND c.permission_code = 'technical_review'::text
UNION
 SELECT g.member,c.company_id,c.shared_department_id,c.path,c.role_code,c.permission_code,c.company,c.department
 FROM workspace_org_private.finance_solo_scope g
 JOIN workspace_org_private.pricing_assignment_choices c ON c.company_id=g.company_id
 JOIN workspace_org_private.company_departments d ON d.company_id=c.company_id AND d.shared_department_id=c.shared_department_id
 WHERE workspace_org_private.finance_solo_allowed(g.company_id,g.member);

-- Separate admin action, deliberately not connected to the normal assignment tree.
-- Existing workspace admin authentication remains mandatory. Activation is valid only
-- for a pre-existing finance manager in all three portals of the same company.
alter table workspace_org_private.finance_solo_grant_events add column reason text not null check(length(btrim(reason)) between 1 and 500);
create function public.budget_v2_finance_solo_set(p_member uuid,p_company uuid,p_enabled boolean,p_reason text)
returns boolean language plpgsql security definer set search_path='' as $$
declare a uuid:=auth.uid(); old_enabled boolean;
begin
 perform budget_v2.require_workspace_system_admin();
 if p_member is null or p_company is null or p_enabled is null or a is null or p_member=a or nullif(btrim(p_reason),'') is null or length(btrim(p_reason))>500 then
  raise exception 'Select a separate Finance Manager, company, and activation reason' using errcode='22023';
 end if;
 select coalesce(g.enabled,false) into old_enabled from workspace_org_private.finance_solo_grants g where g.member=p_member and g.company_id=p_company for update;
 if not p_enabled and not found then return false;end if;
 insert into workspace_org_private.finance_solo_grants(member,company_id,enabled,changed_by) values(p_member,p_company,p_enabled,a)
 on conflict(member,company_id) do update set enabled=excluded.enabled,changed_by=a,changed_at=clock_timestamp();
 if p_enabled and not exists(select 1 from workspace_org_private.finance_solo_scope s where s.member=p_member and s.company_id=p_company) then
  raise exception 'The member must already have Finance approval in all three portals in this company' using errcode='42501';
 end if;
 if old_enabled is distinct from p_enabled then
  insert into workspace_org_private.finance_solo_grant_events(member,company_id,enabled,actor,reason) values(p_member,p_company,p_enabled,a,btrim(p_reason));
 end if;
 return p_enabled;
end $$;
revoke all on function public.budget_v2_finance_solo_set(uuid,uuid,boolean,text) from public,anon,authenticated;
grant execute on function public.budget_v2_finance_solo_set(uuid,uuid,boolean,text) to authenticated;

create function public.budget_v2_finance_solo_read(p_member uuid)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare company uuid; eligible boolean; enabled boolean;
begin
 perform budget_v2.require_workspace_system_admin();
 select h.company_id into company from workspace_org_private.employee_home_org h where h.user_id=p_member;
 if not found then return jsonb_build_object('available',false,'enabled',false);end if;
 eligible:=exists(select 1 from workspace_org_private.finance_solo_eligible e where e.member=p_member and e.company_id=company);
 enabled:=exists(select 1 from workspace_org_private.finance_solo_grants g where g.member=p_member and g.company_id=company and g.enabled);
 return jsonb_build_object('available',eligible or enabled,'eligible',eligible,'enabled',enabled,'effective',eligible and enabled,'company_id',company);
end $$;
revoke all on function public.budget_v2_finance_solo_read(uuid) from public,anon,authenticated;
grant execute on function public.budget_v2_finance_solo_read(uuid) to authenticated;


-- Section: 02-budget.sql
-- Preserve exact workflow stages; a duplicate actor is valid only if it is the explicitly
-- qualified Finance operator recorded for the budget. Existing rows remain valid.
alter table project_budget_live.budgets add column solo_finance_actor uuid;
alter table project_budget_live.budgets drop constraint budgets_verified_dual_review;
alter table project_budget_live.budgets add constraint budgets_verified_dual_review
 check ((stage not in ('procurement_reviewed','approved') or
   (submitted_by is not null and reviewed_by is not null and procurement_reviewed_by is not null
    and (submitted_by<>reviewed_by or submitted_by=solo_finance_actor and solo_finance_actor is not null)
    and (submitted_by<>procurement_reviewed_by or submitted_by=solo_finance_actor and solo_finance_actor is not null)
    and (reviewed_by<>procurement_reviewed_by or reviewed_by=solo_finance_actor and solo_finance_actor is not null)))
 and (stage<>'approved' or (approved_by is not null
    and (approved_by<>submitted_by or approved_by=solo_finance_actor and solo_finance_actor is not null)
    and (approved_by<>reviewed_by or approved_by=solo_finance_actor and solo_finance_actor is not null)
    and (approved_by<>procurement_reviewed_by or approved_by=solo_finance_actor and solo_finance_actor is not null))));
create function project_budget_live.stamp_solo_finance_actor()
returns trigger language plpgsql set search_path='' as $$
declare a uuid:=auth.uid(); r boolean;
begin
 if new.stage='draft' then new.solo_finance_actor:=null;
 elsif new.stage is distinct from old.stage and new.stage in ('reviewed','procurement_reviewed','approved') then
   r:=workspace_org_private.finance_solo_allowed(new.workflow_company_id,a);
   if r and a is not null and
     (a=new.submitted_by or a=new.reviewed_by or a=new.procurement_reviewed_by or a=new.approved_by) then
      if old.solo_finance_actor is not null and old.solo_finance_actor<>a then
        raise exception 'A different Finance solo operator is already recorded on this workflow' using errcode='42501';
      end if;
      new.solo_finance_actor:=a;
   else new.solo_finance_actor:=old.solo_finance_actor;end if;
 else new.solo_finance_actor:=old.solo_finance_actor;end if;
 return new;
end $$;
revoke all on function project_budget_live.stamp_solo_finance_actor() from public,anon,authenticated;
create trigger stamp_solo_finance_actor before update on project_budget_live.budgets for each row execute function project_budget_live.stamp_solo_finance_actor();
CREATE OR REPLACE FUNCTION project_budget_live.workflow_assignment_state(b project_budget_live.budgets)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 with roles as (
  select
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
   project_budget_live.next_review_transition(b.stage,'approve',auth.uid(),b.submitted_by,b.reviewed_by,b.procurement_reviewed_by,first_review,second_review,final_review) is not null or ((solo or (b.solo_finance_actor is not null and auth.uid() is distinct from b.submitted_by and auth.uid() is distinct from b.reviewed_by and auth.uid() is distinct from b.procurement_reviewed_by)) and b.stage='procurement_reviewed' and final_review and b.submitted_by is not null and b.reviewed_by is not null and b.procurement_reviewed_by is not null) as may_approve,
   ((solo or (auth.uid() is distinct from b.submitted_by and auth.uid() is distinct from b.reviewed_by and auth.uid() is distinct from b.procurement_reviewed_by))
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
  'mayViewOwnBudgetSummary',coalesce(auth.uid() is not null and auth.uid()=b.created_by and b.stage<>'archived' and (entry_edit or entry_submit),false),
  'mayViewReports',cardinality(report_kinds)>0,'mayViewReportKinds',to_jsonb(report_kinds),'mayExportReports',report_export,
  'mayArchive',b.stage='draft' and project_budget_live.is_system_admin(),
  'mayReopen',b.stage='approved' and final_review
 ) from rights
$function$

;


-- Section: 03-pricing.sql
-- Draft: scope the exception to the actual comparison and item company.
create function workspace_org_private.finance_solo_pricing_item(p_item bigint,p_actor uuid)
returns boolean language sql stable set search_path='' as $$
select exists(
 select 1 from budget_v2.pricing_items i
 join budget_v2.pricing_comparisons c on c.id=i.comparison_id
 where i.id=p_item and c.status='line_workflow'
 and workspace_org_private.finance_solo_allowed(workspace_org_private.pricing_company_for_record(c.project_id,c.department_id),p_actor)
 and workspace_org_private.pricing_company_for_record(c.project_id,coalesce(i.target_department_id,c.department_id))
       =workspace_org_private.pricing_company_for_record(c.project_id,c.department_id))
$$;
revoke all on function workspace_org_private.finance_solo_pricing_item(bigint,uuid) from public,anon,authenticated;

CREATE OR REPLACE FUNCTION workspace_org_private.pricing_assigned_review_action(p_item bigint, p_actor uuid, p_project bigint, p_department bigint, p_creator uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 select exists (
  select 1 from budget_v2.pricing_line_routes r join budget_v2.pricing_items i on i.id=r.item_id
  join budget_v2.pricing_comparisons c on c.id=i.comparison_id and c.id=r.comparison_id
  cross join lateral (select workspace_org_private.pricing_company_for_record(c.project_id,c.department_id) company_id) loc
  join workspace_org_private.company_departments m on m.company_id=loc.company_id
  join budget_v2.departments d on d.id=m.shared_department_id and lower(btrim(d.name))='procurement'
  where r.item_id=p_item and r.stage='purchasing' and (r.recipient_id=p_actor or workspace_org_private.finance_solo_pricing_item(p_item,p_actor))
    and c.status='line_workflow' and p_actor=auth.uid() and (p_actor<>c.created_by or workspace_org_private.finance_solo_pricing_item(p_item,p_actor))
    and c.created_by=p_creator and c.project_id is not distinct from p_project and c.department_id=p_department
    and workspace_org_private.pricing_company_for_record(c.project_id,coalesce(i.target_department_id,c.department_id))=loc.company_id
    and not exists (select 1 from workspace_org_private.company_departments other
      join budget_v2.departments alt on alt.id=other.shared_department_id and lower(btrim(alt.name))='procurement'
      where other.company_id=loc.company_id and other.shared_department_id<>m.shared_department_id)
    and workspace_org_private.pricing_has_scoped_action(p_actor,loc.company_id,m.shared_department_id,'pricing','reviewer','review')
 )
$function$;

CREATE OR REPLACE FUNCTION workspace_org_private.pricing_assigned_technical_action(p_item bigint, p_actor uuid, p_project bigint, p_department bigint, p_creator uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 select exists (
  select 1 from budget_v2.pricing_line_routes r join budget_v2.pricing_items i on i.id=r.item_id
  join budget_v2.pricing_comparisons c on c.id=i.comparison_id and c.id=r.comparison_id
  cross join lateral (select workspace_org_private.pricing_company_for_record(c.project_id,c.department_id) company_id) loc
  where r.item_id=p_item and r.stage='project' and (r.recipient_id=p_actor or workspace_org_private.finance_solo_pricing_item(p_item,p_actor)) and c.status='line_workflow'
    and p_actor=auth.uid() and (p_actor<>c.created_by or workspace_org_private.finance_solo_pricing_item(p_item,p_actor)) and c.created_by=p_creator
    and c.project_id is not distinct from p_project and c.department_id=p_department
    and workspace_org_private.pricing_company_for_record(c.project_id,coalesce(i.target_department_id,c.department_id))=loc.company_id
    and workspace_org_private.pricing_has_scoped_action(p_actor,loc.company_id,c.department_id,'pricing','reviewer','technical_review')
 )
$function$;

CREATE OR REPLACE FUNCTION workspace_org_private.pricing_scoped_finance_line_action(p_item bigint, p_permission text)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 select exists (
  select 1 from budget_v2.pricing_line_routes r
  join budget_v2.pricing_items i on i.id=r.item_id and i.comparison_id=r.comparison_id
  join budget_v2.pricing_comparisons c on c.id=r.comparison_id
  cross join lateral (select workspace_org_private.pricing_company_for_record(c.project_id,c.department_id) company_id) org
  where r.item_id=p_item and (r.recipient_id=auth.uid() or workspace_org_private.finance_solo_pricing_item(p_item,auth.uid())) and r.stage='finance' and c.status='line_workflow'
   and (c.created_by<>auth.uid() or workspace_org_private.finance_solo_pricing_item(p_item,auth.uid())) and p_permission in('approve','return')
   and workspace_org_private.pricing_company_for_record(c.project_id,coalesce(i.target_department_id,c.department_id))=org.company_id
   and workspace_org_private.pricing_has_scoped_action(auth.uid(),org.company_id,c.department_id,'pricing','approver',p_permission)
   and workspace_org_private.pricing_has_scoped_action(auth.uid(),org.company_id,coalesce(i.target_department_id,c.department_id),'pricing','approver',p_permission)
 )
$function$;

CREATE OR REPLACE FUNCTION workspace_org_private.pricing_may_return_assigned_line(p_item bigint)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 select exists (
  select 1 from budget_v2.pricing_line_routes r
  join budget_v2.pricing_comparisons c on c.id=r.comparison_id
  cross join lateral (select workspace_org_private.pricing_company_for_record(c.project_id,c.department_id) company_id) org
  where r.item_id=p_item and (r.recipient_id=auth.uid() or workspace_org_private.finance_solo_pricing_item(p_item,auth.uid()))
  and case r.stage
    when 'finance' then workspace_org_private.pricing_scoped_finance_line_action(p_item,'return')
    when 'project' then workspace_org_private.pricing_assigned_technical_action(p_item,auth.uid(),c.project_id,c.department_id,c.created_by)
    when 'purchasing' then workspace_org_private.pricing_assigned_review_action(p_item,auth.uid(),c.project_id,c.department_id,c.created_by)
      and exists(select 1 from workspace_org_private.company_departments cd join budget_v2.departments d on d.id=cd.shared_department_id
         where cd.company_id=org.company_id and lower(btrim(d.name))='procurement'
         and workspace_org_private.pricing_has_scoped_action(auth.uid(),org.company_id,cd.shared_department_id,'pricing','reviewer','return'))
    else false end
 )
$function$;

CREATE OR REPLACE FUNCTION budget_v2.pricing_line_can_act(p_user uuid, p_item bigint, p_stage text, p_project bigint, p_department bigint, p_creator uuid, p_finance_actor uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select case when p_stage='issue' and workspace_org_private.pricing_po_hold_active(p_item) then false
 when p_stage in ('project','purchasing','finance','issue') and workspace_org_private.finance_solo_pricing_item(p_item,p_user)
 and exists(select from budget_v2.pricing_line_routes r join budget_v2.pricing_comparisons c on c.id=r.comparison_id
 where r.item_id=p_item and r.stage=p_stage and c.created_by=p_creator and c.department_id=p_department and c.project_id is not distinct from p_project)
 then case p_stage
  when 'project' then workspace_org_private.pricing_assigned_technical_action(p_item,p_user,p_project,p_department,p_creator)
  when 'purchasing' then workspace_org_private.pricing_assigned_review_action(p_item,p_user,p_project,p_department,p_creator)
  when 'finance' then workspace_org_private.pricing_scoped_finance_line_action(p_item,'approve') or workspace_org_private.pricing_scoped_finance_line_action(p_item,'return')
  when 'issue' then p_finance_actor is not null and exists(select from budget_v2.pricing_line_routes r where r.item_id=p_item and r.finance_actor=p_finance_actor and r.selected_offer_id is not null)
   and workspace_org_private.pricing_has_scoped_action(p_user,workspace_org_private.pricing_company_for_record(p_project,p_department),p_department,'pricing','entry','issue')
  else false end
 when p_user=auth.uid() and p_stage='issue' and workspace_org_private.pricing_uses_scoped_roles() and
  (p_finance_actor is null or p_finance_actor=p_user or not coalesce(workspace_org_private.pricing_scope_matches(
  p_project,p_department,'issue','approved',p_creator,'approved',false),false)
  or exists(select from budget_v2.pricing_items i where i.id=p_item and i.target_department_id is not null
    and not coalesce(workspace_org_private.pricing_scope_matches(p_project,i.target_department_id,'issue','approved',p_creator,'approved',false),false))
  or not exists(select from budget_v2.pricing_line_routes route where route.item_id=p_item and route.stage='issue'
    and route.finance_actor=p_finance_actor and (route.recipient_id is null or route.recipient_id=p_user))) then false
 when budget_v2.pricing_finance_in_role(p_item,p_stage,p_user) then true
 when exists (
  select 1 from budget_v2.pricing_line_routes tr
  join budget_v2.pricing_line_takeovers tk on tk.item_id=tr.item_id and tk.route_version=tr.position_version
  where tr.item_id=p_item and tr.stage=p_stage and tk.stage=p_stage
    and tr.recipient_id=p_user and tk.actor_id=p_user and tk.operation='takeover'
 ) then budget_v2.pricing_takeover_scope(p_user,p_department)
  and budget_v2.pricing_takeover_independent(p_user,p_item,p_stage,p_creator,p_finance_actor)
 else ((case
  when p_user=auth.uid() and p_stage='project' and workspace_org_private.pricing_uses_scoped_roles()
    then workspace_org_private.pricing_assigned_technical_action(p_item,p_user,p_project,p_department,p_creator)
  when p_user=auth.uid() and p_stage='finance' and workspace_org_private.pricing_uses_scoped_roles()
    then workspace_org_private.pricing_scoped_finance_line_action(p_item,'approve')
      or workspace_org_private.pricing_scoped_finance_line_action(p_item,'return')
  when p_user=auth.uid() and p_stage='purchasing' and workspace_org_private.pricing_uses_scoped_roles()
    then workspace_org_private.pricing_assigned_review_action(p_item,p_user,p_project,p_department,p_creator)
  when p_user=auth.uid() and p_stage='issue' and workspace_org_private.pricing_uses_scoped_roles() then true
  else budget_v2.pricing_line_role(p_user,p_stage,p_project,p_department,p_creator) end)
 and (p_stage<>'finance' or p_user<>p_creator or overlap.allowed)
 and (p_stage<>'project' or budget_v2.pricing_workflow_supervisor(p_user)
 or (p_user=auth.uid() and workspace_org_private.pricing_uses_scoped_roles() and workspace_org_private.pricing_assigned_technical_action(p_item,p_user,p_project,p_department,p_creator)) or exists(
  select 1 from budget_v2.pricing_items i join budget_v2.pricing_comparisons c on c.id=i.comparison_id
  where i.id=p_item and budget_v2.project_manager_assigned_order(p_user,c.target_order_id,c.project_id)
 ))
 and not exists (
  select 1 from budget_v2.pricing_line_routes route
  where route.item_id=p_item and route.stage=p_stage and route.recipient_id is not null
    and route.recipient_id is distinct from p_user
 )
 and (p_stage<>'issue' or p_finance_actor is distinct from p_user)
 and not exists (select 1 from budget_v2.pricing_line_route_events e
  where p_stage in ('project','purchasing','finance','issue') and e.id=(
   select max(last_cycle.id) from budget_v2.pricing_line_route_events last_cycle
   where last_cycle.item_id=p_item and last_cycle.from_stage='creator' and last_cycle.action='resubmit'
  ) and e.actor_id=p_user and e.event_data->>'acted_on_behalf_of' is not null)
 and not exists (
  select 1 from budget_v2.pricing_line_takeovers tk
    join budget_v2.pricing_line_route_events e on e.item_id=tk.item_id and e.actor_id=tk.actor_id
      and e.from_stage=tk.stage and e.id>tk.last_event_id
  where tk.item_id=p_item and tk.actor_id=p_user and tk.operation='takeover'
   and p_stage in ('project','purchasing','finance','issue') and p_stage<>tk.stage
   and e.id>coalesce((select max(last_cycle.id) from budget_v2.pricing_line_route_events last_cycle
    where last_cycle.item_id=p_item and last_cycle.from_stage='creator' and last_cycle.action='resubmit'),0)
 )
 and not exists (
  select 1 from budget_v2.pricing_line_route_events e
  where e.item_id=p_item and e.actor_id=p_user
   and (p_stage='creator' or e.id>coalesce((select max(restart.id) from budget_v2.pricing_line_route_events restart
    where restart.item_id=p_item and restart.from_stage='creator' and restart.action='resubmit'),0))
   and (
   (p_stage='finance' and not overlap.allowed and e.from_stage in ('project','purchasing'))
   or (budget_v2.pricing_workflow_supervisor(p_user) and case p_stage
    when 'creator' then p_user<>p_creator and e.from_stage in ('project','purchasing','finance','issue')
    when 'project' then e.action='sent' or e.from_stage in ('creator','finance','issue')
    when 'purchasing' then e.action='sent' or e.from_stage in ('creator','finance','issue')
    when 'finance' then e.from_stage='issue' or (not overlap.allowed and (e.action='sent' or e.from_stage='creator'))
    when 'issue' then e.action='sent' or e.from_stage in ('creator','project','purchasing','finance')
    else false end)
  )
 )) end
 from (select case when p_stage='finance' and budget_v2.pricing_finance_overlap_granted(p_user) then exists (
  select 1 from budget_v2.pricing_items i join budget_v2.pricing_comparisons c on c.id=i.comparison_id
  where i.id=p_item and c.target_order_id is not null and not c.is_preliminary
 ) else false end as allowed) overlap;
$function$;

CREATE OR REPLACE FUNCTION workspace_org_private.pricing_submittable_reviewers(p_comparison_id bigint)
 RETURNS TABLE(user_id uuid, display_name text)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 with scope as (
  select c.*,workspace_org_private.pricing_company_for_record(c.project_id,c.department_id) company_id
  from budget_v2.pricing_comparisons c where c.id=p_comparison_id
   and workspace_org_private.pricing_can_submit_comparison(c.id)
 ), eligible_department as (
  select cd.company_id,min(cd.shared_department_id) procurement_id
  from workspace_org_private.company_departments cd join scope c on c.company_id=cd.company_id
  join budget_v2.departments d on d.id=cd.shared_department_id
  where lower(btrim(d.name))='procurement'
  group by cd.company_id having count(*)=1
 )
 select distinct m.user_id,m.display_name
 from scope c join eligible_department p using(company_id)
 join pras_private.departments d on d.shared_id=p.procurement_id
 join workspace_org_private.pricing_workflow_leaves e on e.company_id=c.company_id
   and e.department_id=d.id::text and e.portal='pricing'
   and split_part(e.path,'/',4)='reviewer' and split_part(e.path,'/',5)='review'
 join workspace_org_private.pricing_workflow_choices valid on valid.company_id=e.company_id and valid.department_id=e.department_id and valid.portal=e.portal
 join budget_v2.members m on m.user_id=e.member and m.active and not m.system_admin and m.removed_at is null
 where (m.user_id<>c.created_by or exists(select from workspace_org_private.finance_solo_scope f where f.member=m.user_id and f.company_id=c.company_id)) and workspace_org_private.pricing_company_for_record(c.project_id,p.procurement_id)=c.company_id
$function$;

CREATE OR REPLACE FUNCTION workspace_org_private.pricing_submittable_technical_reviewers(p_comparison_id bigint)
 RETURNS TABLE(user_id uuid, display_name text)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 select distinct m.user_id,m.display_name
 from budget_v2.pricing_comparisons c
 cross join lateral (select workspace_org_private.pricing_company_for_record(c.project_id,c.department_id) company_id) scope
 join pras_private.departments d on d.shared_id=c.department_id
 join workspace_org_private.pricing_workflow_leaves e on e.company_id=scope.company_id and e.department_id=d.id::text
   and e.portal='pricing' and split_part(e.path,'/',4) in ('reviewer','project_manager') and split_part(e.path,'/',5)='technical_review'
 join workspace_org_private.pricing_workflow_choices valid on valid.company_id=e.company_id and valid.department_id=e.department_id and valid.portal=e.portal
 join budget_v2.members m on m.user_id=e.member and m.active and not m.system_admin and m.removed_at is null
 where c.id=p_comparison_id and workspace_org_private.pricing_can_submit_comparison(c.id) and (m.user_id<>c.created_by or exists(select from workspace_org_private.finance_solo_scope f where f.member=m.user_id and f.company_id=scope.company_id))
 $function$;

CREATE OR REPLACE FUNCTION workspace_org_private.pricing_next_role_eligible(p_item bigint, p_stage text, p_candidate uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 with context as (
  select r.stage current_stage,r.recipient_id current_recipient,c.created_by owner,c.department_id source_department,
    c.project_id,i.target_department_id,
    workspace_org_private.pricing_company_for_record(c.project_id,c.department_id) company_id
  from budget_v2.pricing_items i join budget_v2.pricing_comparisons c on c.id=i.comparison_id
  join budget_v2.pricing_line_routes r on r.item_id=i.id and r.comparison_id=c.id
  where i.id=p_item and c.status='line_workflow' and (r.recipient_id=auth.uid() or workspace_org_private.finance_solo_pricing_item(p_item,auth.uid()))
    and ((r.stage='project' and p_stage='purchasing') or (r.stage='purchasing' and p_stage='finance') or (r.stage='finance' and p_stage='issue'))
 ), scopes as (
  select c.*,
   case when p_stage='purchasing' then array[(
     select case when count(*)=1 then min(reg.shared_department_id) end
     from workspace_org_private.company_departments reg join budget_v2.departments d on d.id=reg.shared_department_id
     where reg.company_id=c.company_id and lower(btrim(d.name))='procurement')]
    else array[c.source_department,coalesce(c.target_department_id,c.source_department)] end recipient_departments
  from context c
 )
 select exists(
  select 1 from scopes s join budget_v2.members m on m.user_id=p_candidate and m.active and not m.system_admin and m.removed_at is null
   where s.company_id is not null and ((p_stage='issue' or p_candidate<>s.owner) and p_candidate<>s.current_recipient
     or exists(select 1 from workspace_org_private.finance_solo_scope f where f.member=p_candidate and f.company_id=s.company_id))
     and workspace_org_private.pricing_company_for_record(s.project_id,coalesce(s.target_department_id,s.source_department))=s.company_id
     and not exists (select from unnest(s.recipient_departments) requested(dept) where
        workspace_org_private.pricing_company_for_record(s.project_id,requested.dept) is distinct from s.company_id
        or (not ((p_stage='issue' and workspace_org_private.pricing_cross_department_officer(p_candidate,s.company_id,requested.dept,'issue')) or (p_stage='finance' and workspace_org_private.pricing_finance_company_duty(p_candidate,s.company_id,requested.dept,'approve'))) and not exists (
         select 1 from workspace_org_private.pricing_workflow_leaves leaf
         join workspace_org_private.pricing_workflow_choices available using(company_id,department_id,portal)
         join pras_private.departments d on d.id::text=leaf.department_id and d.shared_id=requested.dept
         where leaf.member=p_candidate and leaf.company_id=s.company_id and leaf.portal='pricing'
          and split_part(leaf.path,'/',4)=case p_stage when 'finance' then 'approver' when 'issue' then 'entry' else 'reviewer' end
          and split_part(leaf.path,'/',5)=case p_stage when 'finance' then 'approve' when 'issue' then 'issue' else 'review' end
        ))))
$function$;

CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pricing_line_inbox()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 with scoped_review_items as materialized (
  select i.id as item_id,c.id as comparison_id
  from budget_v2.pricing_line_routes r join budget_v2.pricing_items i on i.id=r.item_id
  join budget_v2.pricing_comparisons c on c.id=r.comparison_id and c.id=i.comparison_id
  where workspace_org_private.pricing_uses_scoped_roles()
    and (workspace_org_private.pricing_assigned_review_action(i.id,auth.uid(),c.project_id,c.department_id,c.created_by)
     or workspace_org_private.pricing_assigned_technical_action(i.id,auth.uid(),c.project_id,c.department_id,c.created_by)
     or ((r.recipient_id=auth.uid() or workspace_org_private.finance_solo_pricing_item(i.id,auth.uid())) and r.stage in ('finance','issue')
      and budget_v2.pricing_line_can_act(auth.uid(),i.id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor)))
 ), visible_comparisons as materialized (
  select * from central_read.pricing_comparisons()
  union all select c.* from budget_v2.pricing_comparisons c
   where exists(select from scoped_review_items x where x.comparison_id=c.id)
    and not exists(select from central_read.pricing_comparisons() old where old.id=c.id)
 ), visible_items as materialized (
  select * from central_read.pricing_items()
  union all select i.* from budget_v2.pricing_items i
   where exists(select from scoped_review_items x where x.item_id=i.id)
    and not exists(select from central_read.pricing_items() old where old.id=i.id)
 ), allowed_comparisons as materialized (
  select distinct c.id from budget_v2.pricing_line_routes r
  join visible_comparisons c on c.id=r.comparison_id
  where r.stage<>'cancelled' and (budget_v2.pricing_workflow_supervisor(auth.uid()) or (r.stage='completed' and workspace_org_private.finance_solo_allowed(workspace_org_private.pricing_company_for_record(c.project_id,c.department_id),auth.uid())) or
    budget_v2.pricing_line_can_act(auth.uid(),r.item_id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor))
 ), quote_values as materialized (
  select q.* from allowed_comparisons c cross join lateral budget_v2.pricing_quote_values(c.id) q
 )
 select coalesce(jsonb_agg(jsonb_build_object(
  'item_id',i.id,'line',i.line_no,'code',i.item_code,'description',
  case when r.stage='project' and exists(
   select 1 from budget_v2.pricing_comparison_suppliers s where s.comparison_id=c.id
    and nullif(btrim(s.supplier_name_snapshot),'') is not null
    and strpos(lower(i.description),lower(btrim(s.supplier_name_snapshot)))>0
  ) then 'Description withheld for blind review' else i.description end,
  'quantity',i.quantity,'original_quantity',coalesce(first_edit.quantity,origin.quantity),'unit',i.unit,'comparison',c.comparison_no,'comparison_id',c.id,
  'revision_id',r.revision_id,'revision_no',revision.revision_no,
  'stage',r.stage,'resume_stage',r.resume_stage,'version',r.position_version,'can_act',permission.can_act,
  'po_reference',case when access.supervisor then r.po_reference end,
  'creator_comments',case when r.stage='project' and permission.can_act
   then budget_v2.pricing_blind_creator_comments(c.id,i.id) else '[]'::jsonb end,
  'offers',case when r.stage in ('purchasing','finance','issue','creator','completed') then (
   with allowed_comparisons as materialized (
  select distinct c.id from budget_v2.pricing_line_routes r
  join visible_comparisons c on c.id=r.comparison_id
  where r.stage<>'cancelled' and (budget_v2.pricing_workflow_supervisor(auth.uid()) or (r.stage='completed' and workspace_org_private.finance_solo_allowed(workspace_org_private.pricing_company_for_record(c.project_id,c.department_id),auth.uid())) or
    budget_v2.pricing_line_can_act(auth.uid(),r.item_id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor))
 ), quote_values as materialized (
  select q.* from allowed_comparisons c cross join lateral budget_v2.pricing_quote_values(c.id) q
 )
 select coalesce(jsonb_agg(jsonb_build_object('id',o.id,'supplier',s.supplier_name_snapshot,
    'unit_price',case when (case when r.stage in ('issue','completed') then qv.issued_discount else qv.quote_discount end)>0
     then round((case when r.stage in ('issue','completed') then qv.issued_total else qv.base_total-qv.quote_discount end)/i.quantity,6) else o.net_unit_price_sar end,
    'line_total',case when r.stage in ('issue','completed') then qv.issued_total else qv.base_total-qv.quote_discount end,
    'line_total_before_quote_discount',qv.base_total,'quote_discount_allocated_sar',case when r.stage in ('issue','completed') then qv.issued_discount else qv.quote_discount end,
    'quote_discount_mode',qv.mode,'quote_discount_available',qv.has_quote_discount,'requires_group_issue',coalesce(qv.full_ready,false),'gross_unit_price',o.gross_unit_price_sar,
    'payment_terms',case when terms.revision_id is not null then terms.payment_terms else s.payment_terms end,
    'supply_terms',case when terms.revision_id is not null then terms.supply_terms else s.supply_terms end,
    'delivery_notes',case when terms.revision_id is not null then terms.delivery_notes else s.delivery_notes end,
    'revision_commercial_scope',terms.revision_id,'alternative_key',o.alternative_key,'alternative_description',o.alternative_description,'price_note',o.price_note) order by (o.alternative_key is not null),case when o.alternative_key is null then s.sort_order end,o.id,s.sort_order),'[]')
   from budget_v2.pricing_offers o join budget_v2.pricing_comparison_suppliers s
    on s.id=o.comparison_supplier_id and s.comparison_id=c.id left join quote_values qv on qv.offer_id=o.id
   left join budget_v2.pricing_revision_supplier_terms terms on terms.comparison_id=o.comparison_id
    and terms.revision_id=r.revision_id and terms.comparison_supplier_id=o.comparison_supplier_id
   where o.comparison_id=c.id and o.item_id=i.id
    and (r.stage not in ('issue','completed') or o.id=r.selected_offer_id)
  ) when r.stage='project' then (
   with allowed_comparisons as materialized (
  select distinct c.id from budget_v2.pricing_line_routes r
  join visible_comparisons c on c.id=r.comparison_id
  where r.stage<>'cancelled' and (budget_v2.pricing_workflow_supervisor(auth.uid()) or (r.stage='completed' and workspace_org_private.finance_solo_allowed(workspace_org_private.pricing_company_for_record(c.project_id,c.department_id),auth.uid())) or
    budget_v2.pricing_line_can_act(auth.uid(),r.item_id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor))
 ), quote_values as materialized (
  select q.* from allowed_comparisons c cross join lateral budget_v2.pricing_quote_values(c.id) q
 )
 select coalesce(jsonb_agg(jsonb_build_object('id',o.id,'supplier','Supplier '||a.ordinal,
    'unit_price',case when qv.quote_discount>0 then round((qv.base_total-qv.quote_discount)/i.quantity,6) else o.net_unit_price_sar end,
    'line_total',qv.base_total-qv.quote_discount,'line_total_before_quote_discount',qv.base_total,'quote_discount_allocated_sar',qv.quote_discount,'quote_discount_mode',qv.mode,
    'payment_terms',budget_v2.pricing_blind_alternative(c.id,a.payment_terms),
    'alternative_key',o.alternative_key,'alternative_description',budget_v2.pricing_blind_alternative(c.id,o.alternative_description)) order by (o.alternative_key is not null),case when o.alternative_key is null then a.ordinal end,o.id,a.ordinal),'[]')
   from (select s.id,s.payment_terms,row_number() over(order by md5(c.id::text||':'||auth.uid()::text||':'||s.id::text)) as ordinal
    from budget_v2.pricing_comparison_suppliers s where s.comparison_id=c.id) a
   join budget_v2.pricing_offers o on o.comparison_supplier_id=a.id left join quote_values qv on qv.offer_id=o.id
   where o.comparison_id=c.id and o.item_id=i.id
  ) else '[]'::jsonb end,
  'history',(select coalesce(jsonb_agg(jsonb_build_object('stage',e.from_stage,'next_stage',e.to_stage,
   'action',e.action,'recommended_offer_id',case when r.stage<>'project' then e.event_data->'offer_id' end,'comment',case when r.stage='project' then
     case when e.from_stage='project' then budget_v2.pricing_blind_alternative(c.id,e.comment) end
    else e.comment end,'date',e.recorded_at,
   'actor',case when access.supervisor then m.display_name end,
   'reference',case when access.supervisor then e.event_data->>'po_reference' end) order by e.id),'[]')
   from budget_v2.pricing_line_route_events e left join budget_v2.members m on m.user_id=e.actor_id where e.item_id=i.id)
 ) order by c.comparison_no,i.line_no),'[]')
 from budget_v2.pricing_line_routes r join visible_items i on i.id=r.item_id
 join visible_comparisons c on c.id=r.comparison_id
 left join budget_v2.pricing_comparison_revisions revision on revision.id=r.revision_id
 left join lateral (
  select e.event_data->'prior_quantity' as quantity
  from budget_v2.pricing_line_route_events e
  where e.item_id=i.id and jsonb_typeof(e.event_data->'prior_quantity')='number'
  order by e.id limit 1
 ) first_edit on true
 left join lateral (
  select original.entry->'quantity' as quantity
  from budget_v2.pricing_comparison_revisions old_revision
  cross join lateral jsonb_array_elements(old_revision.original_rows) original(entry)
  where r.revision_id is not null and old_revision.comparison_id=c.id and old_revision.status='reissued'
   and original.entry->>'item_id'=i.id::text
  order by old_revision.revision_no
  limit 1
 ) origin on true
 cross join lateral (select budget_v2.pricing_workflow_supervisor(auth.uid()) or (workspace_org_private.finance_solo_allowed(workspace_org_private.pricing_company_for_record(c.project_id,c.department_id),auth.uid()) and workspace_org_private.pricing_company_for_record(c.project_id,coalesce(i.target_department_id,c.department_id))=workspace_org_private.pricing_company_for_record(c.project_id,c.department_id)) as supervisor) access
 cross join lateral (select budget_v2.pricing_line_can_act(auth.uid(),i.id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor) as can_act) permission
 where r.stage<>'cancelled' and (access.supervisor or permission.can_act or (r.stage='completed' and workspace_org_private.finance_solo_allowed(workspace_org_private.pricing_company_for_record(c.project_id,c.department_id),auth.uid())))
$function$;

CREATE OR REPLACE FUNCTION workspace_org_private.pricing_preliminary_assigned_reviewer(p_comparison bigint, p_recipient uuid, p_role text, p_state text)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 select exists (
 select 1 from budget_v2.pricing_comparisons c
 cross join lateral (select workspace_org_private.pricing_company_for_record(c.project_id,c.department_id) company_id) org
 cross join lateral (select case when p_role='project' then c.department_id else (
   select case when count(*)=1 then min(cd.shared_department_id) end
   from workspace_org_private.company_departments cd join budget_v2.departments d on d.id=cd.shared_department_id
   where cd.company_id=org.company_id and lower(btrim(d.name))='procurement'
 ) end department_id) assigned
 where c.id=p_comparison and c.is_preliminary and c.target_order_id is null and c.status='draft'
  and ((p_recipient=auth.uid() and p_recipient<>c.created_by) or workspace_org_private.finance_solo_allowed(org.company_id,auth.uid()))
  and p_role in('project','purchasing') and p_state in('in_review','awaiting_link')
  and workspace_org_private.pricing_has_scoped_action(auth.uid(),org.company_id,assigned.department_id,'pricing','reviewer',
    case p_role when 'project' then 'technical_review' else 'review' end)
 )
$function$;
CREATE OR REPLACE FUNCTION public.budget_v2_vendor_request_decide(p_company uuid, p_id uuid, p_action text, p_note text DEFAULT NULL::text)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r workspace_org_private.vendor_registration_requests; sid bigint; v int; note_value text:=nullif(btrim(p_note),''); actor uuid:=auth.uid();
begin
 perform budget_v2.require_operations_identity();
 if not (workspace_org_private.vendor_actor(p_company,null,'reviewer','review') or workspace_org_private.vendor_actor(p_company,null,'approver','approve'))
 then raise exception 'Vendor decision access required' using errcode='42501';end if;
 select * into r from workspace_org_private.vendor_registration_requests x where x.id=p_id and x.company_id=p_company for update;
 if not found or (actor=r.created_by and not workspace_org_private.finance_solo_allowed(p_company,actor)) then raise exception 'Independent vendor decision required' using errcode='42501';end if;
 if p_action is null or p_action not in ('review','approve','return') or length(note_value)>500 or (p_action='return' and note_value is null)
 then raise exception 'Invalid vendor decision' using errcode='22023';end if;
 if r.state='review' and p_action in ('review','return') and workspace_org_private.vendor_actor(p_company,r.department_id,'reviewer','review') then
  update workspace_org_private.vendor_registration_requests set state=case p_action when 'review' then 'finance' else 'returned' end,
   reviewer_by=actor,reviewed_at=clock_timestamp(),note=note_value where id=r.id;return null;
 end if;
 if r.state<>'finance' or p_action not in('approve','return') or (actor=r.reviewer_by and not workspace_org_private.finance_solo_allowed(p_company,actor)) or not workspace_org_private.vendor_actor(p_company,null,'approver','approve') then
  raise exception 'Independent Finance approval follows Procurement review' using errcode='42501';end if;
 if p_action='return' then
  update workspace_org_private.vendor_registration_requests set state='returned',finance_by=actor,decided_at=clock_timestamp(),note=note_value where id=r.id;return null;
 end if;
 if not (r.registration_policy is not null or workspace_org_private.vendor_details_complete(r.phone,r.email,r.legal_registration_country,r.commercial_registration,r.tax_registration_status,r.tax_registration)) then raise exception 'Return this request for complete supplier details before approval' using errcode='22023';end if;
 if not workspace_org_private.vendor_evidence_complete(r.id,r.request_revision,r.legal_registration_country,r.tax_registration_status) then raise exception 'Return this request for the required supplier documents before approval' using errcode='22023';end if;
 sid:=r.supplier_id;
 if sid is null then
  insert into budget_v2.pricing_suppliers(name,phone,email,created_by) values(r.vendor_name,r.phone,r.email,r.created_by) returning id into sid;
 else
  perform 1 from budget_v2.pricing_suppliers s where s.id=sid and (s.is_active or r.intake_created_supplier) and s.name=r.vendor_name for update;
  if not found then raise exception 'Vendor identity changed; submit again' using errcode='40001';end if;
  if r.intake_created_supplier then update budget_v2.pricing_suppliers set is_active=true where id=sid and not is_active; end if;
 end if;
 select version into v from workspace_org_private.vendor_company_enrollment e where e.company_id=p_company and e.supplier_id=sid for update;
 if coalesce(v,0)<>r.expected_version then raise exception 'Vendor details changed; submit again' using errcode='40001';end if;
 if v is null then
  insert into workspace_org_private.vendor_company_enrollment(company_id,supplier_id,phone,email,currency,approved_by,commercial_registration,tax_registration,legal_registration_country,tax_registration_status,documents_verified,registration_policy)
  values(p_company,sid,r.phone,r.email,r.currency,actor,r.commercial_registration,r.tax_registration,r.legal_registration_country,r.tax_registration_status,true,r.registration_policy);
 else
  update workspace_org_private.vendor_company_enrollment set phone=r.phone,email=r.email,currency=r.currency,commercial_registration=r.commercial_registration,tax_registration=r.tax_registration,legal_registration_country=r.legal_registration_country,tax_registration_status=r.tax_registration_status,documents_verified=true,registration_policy=r.registration_policy,version=v+1,
   approved_by=actor,approved_at=clock_timestamp() where company_id=p_company and supplier_id=sid;
 end if;
 update workspace_org_private.vendor_registration_requests set supplier_id=sid,state='approved',finance_by=actor,decided_at=clock_timestamp(),note=note_value where id=r.id;
 return sid;
end $function$;
CREATE OR REPLACE FUNCTION workspace_org_private.vendor_activate_verified_bank()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare stage workspace_org_private.vendor_sealed_bank; bank_data jsonb; beneficiary uuid;
begin
 if old.state=new.state or new.state not in('finance','approved') or new.expected_version<>0 then return new; end if;
 select * into stage from workspace_org_private.vendor_sealed_bank s where s.request_id=new.id and s.secret_id is not null for update;
 if not found or stage.staged_by is distinct from new.created_by then
   raise exception 'Initial vendor bank ownership evidence is missing' using errcode='22023';
 end if;
 if new.state='finance' then return new; end if;
 if old.state<>'finance' or new.finance_by is distinct from auth.uid() or new.reviewer_by is null
  or ((new.finance_by in(new.created_by,new.reviewer_by) or new.reviewer_by=new.created_by) and not (workspace_org_private.finance_solo_allowed(new.company_id,new.finance_by) and (new.reviewer_by<>new.created_by or new.reviewer_by=new.finance_by)))
  or not coalesce(workspace_org_private.vendor_actor(new.company_id,null,'approver','approve'),false) then
  raise exception 'Independent Procurement and Finance approval required' using errcode='42501';
 end if;
 if not exists(select from workspace_org_private.vendor_company_enrollment e
   where e.company_id=new.company_id and e.supplier_id=new.supplier_id and e.approved_by=new.finance_by) then
  raise exception 'Vendor company approval is not available' using errcode='42501';
 end if;
 if (new.registration_policy is null or stage.proof_bytes is not null) and not exists(select from workspace_org_private.vendor_bank_evidence_events e where e.request_id=new.id and e.actor=auth.uid()
   and e.viewed_at>=new.reviewed_at and e.stage='finance') then
   raise exception 'Open the vendor bank ownership evidence before final approval' using errcode='42501';
 end if;
 if exists(select from pras_private.beneficiaries b where b.company_id=new.company_id and b.status='approved'
   and lower(btrim(b.name))=lower(btrim(new.vendor_name))) then
   raise exception 'A verified payee with this exact name exists. An explicit verified payee link is required before provisioning.' using errcode='23505';
 end if;
 select v.decrypted_secret::jsonb into strict bank_data from vault.decrypted_secrets v where v.id=stage.secret_id;
 -- Match the same current direct verified-payee policy: company beneficiary
 -- and current official proof, not a legacy Treasury-approval bypass.
 if length(btrim(new.vendor_name)) not between 1 and 150 then raise exception 'Vendor payee name must be 1–150 characters' using errcode='22023';end if;
 bank_data:=bank_data||jsonb_build_object('proof_name',stage.proof_name,'proof_mime',stage.proof_mime,
  'proof_base64',encode(stage.proof_bytes,'base64'));
 beneficiary:=gen_random_uuid();
 insert into pras_private.beneficiaries(id,company_id,name,beneficiary_type,status,created_by,submitted_at,contact_phone,contact_email)
 values(beneficiary,new.company_id,btrim(new.vendor_name),case when new.registration_policy->>'kind'='local_individual' or new.registration_policy->>'entity_type'='individual' then 'individual' else 'company' end,'approved',new.finance_by,clock_timestamp(),new.phone,new.email);
 if new.registration_policy is not null then
    update pras_private.beneficiaries set registration_policy=workspace_org_private.vendor_policy_details(new.registration_policy,new.vendor_name,new.phone,new.email,new.currency,new.commercial_registration,new.tax_registration_status,new.tax_registration) where id=beneficiary;
 end if;
 if new.registration_policy is null then perform pras_private.insert_verified_payee_bank(gen_random_uuid(),beneficiary,null,bank_data);
 else perform pras_private.insert_registered_payee_bank(gen_random_uuid(),beneficiary,null,bank_data,new.registration_policy->>'kind');end if;
 insert into pras_private.beneficiary_review_events(beneficiary_id,from_status,to_status,actor_id,actor_name,note)
 select beneficiary,'draft','approved',m.user_id,m.display_name,'Approved canonical vendor activated with attached bank ownership evidence'
 from budget_v2.members m where m.user_id=new.finance_by;
 insert into pras_private.canonical_vendor_beneficiaries(company_id,supplier_id,beneficiary_id,linked_by)
 values(new.company_id,new.supplier_id,beneficiary,new.finance_by);
 update workspace_org_private.vendor_sealed_bank s set secret_id=null,proof_bytes=null,proof_name=null,proof_mime=null,beneficiary_id=beneficiary,consumed_at=clock_timestamp() where s.request_id=new.id;
 delete from vault.secrets v where v.id=stage.secret_id;
 return new;
end $function$;
CREATE OR REPLACE FUNCTION workspace_org_private.sync_approved_vendor_contact()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare b pras_private.beneficiaries%rowtype; v_phone text:=nullif(btrim(new.phone),''); v_email text:=nullif(btrim(new.email),'');
begin
 if old.state=new.state or new.state<>'approved' or new.expected_version<=0 then return new;end if;
 if old.state<>'finance' or new.finance_by is distinct from auth.uid() or new.reviewer_by is null
    or ((new.finance_by in(new.created_by,new.reviewer_by) or new.reviewer_by=new.created_by) and not (workspace_org_private.finance_solo_allowed(new.company_id,new.finance_by) and (new.reviewer_by<>new.created_by or new.reviewer_by=new.finance_by)))
    or not coalesce(workspace_org_private.vendor_actor(new.company_id,null,'approver','approve'),false) then
  raise exception 'Independent Finance approval is required' using errcode='42501';end if;
 if (v_phone is not null and (v_phone !~ '^[+]?[0-9() .-]{5,30}$' or v_phone !~ '[0-9]'))
  or (v_email is not null and (length(v_email)>254 or v_email !~ '^[^@[:space:]]+@[^@[:space:]]+[.][^@[:space:]]+$')) then
  raise exception 'Correct the vendor phone or email before Finance approval' using errcode='22023';end if;
 select p.* into b from pras_private.canonical_vendor_beneficiaries l
 join pras_private.beneficiaries p on p.id=l.beneficiary_id and p.company_id=l.company_id
 where l.company_id=new.company_id and l.supplier_id=new.supplier_id for update of p;
 if not found then return new;end if;
 if lower(btrim(b.name))<>lower(btrim(new.vendor_name)) then raise exception 'Vendor and linked payee legal names do not match' using errcode='42501';end if;
 if b.status<>'approved' then return new;end if;
 if (b.contact_phone,b.contact_email) is distinct from (v_phone,v_email) then
  update pras_private.beneficiaries set contact_phone=v_phone,contact_email=v_email,version=version+1,updated_at=clock_timestamp() where id=b.id;
  insert into pras_private.beneficiary_review_events(beneficiary_id,from_status,to_status,actor_id,actor_name,note)
  select b.id,b.status,b.status,m.user_id,m.display_name,'Contact metadata updated from approved canonical vendor revision' from budget_v2.members m where m.user_id=new.finance_by;
 end if;
 return new;
end; $function$;
CREATE OR REPLACE FUNCTION public.budget_v2_vendor_open_bank_evidence(p_company uuid, p_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r workspace_org_private.vendor_registration_requests; stage workspace_org_private.vendor_sealed_bank;
begin
 perform budget_v2.require_operations_identity();
 select * into r from workspace_org_private.vendor_registration_requests v where v.id=p_id and v.company_id=p_company for share;
 if not found or not ((r.state='review' and (auth.uid()<>r.created_by or workspace_org_private.finance_solo_allowed(p_company,auth.uid())) and workspace_org_private.vendor_actor(p_company,r.department_id,'reviewer','review'))
   or (r.state='finance' and (auth.uid() not in(r.created_by,r.reviewer_by) or workspace_org_private.finance_solo_allowed(p_company,auth.uid())) and workspace_org_private.vendor_actor(p_company,null,'approver','approve'))) then
   raise exception 'Scoped vendor reviewer access required' using errcode='42501';
 end if;
 select * into stage from workspace_org_private.vendor_sealed_bank s where s.request_id=p_id and s.secret_id is not null for share;
 if not found then raise exception 'Bank evidence unavailable' using errcode='42501';end if;
 insert into workspace_org_private.vendor_bank_evidence_events(request_id,actor,stage) values(p_id,auth.uid(),r.state);
 return jsonb_build_object('filename',stage.proof_name,'mime',stage.proof_mime,'content_base64',encode(stage.proof_bytes,'base64'),'last_four',stage.last_four);
end $function$;


-- Section: 04-pras-core.sql
CREATE OR REPLACE FUNCTION pras_private.native_payment_manager_candidates(p_draft pras_private.payment_drafts)
 RETURNS SETOF uuid
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  select auth.uid() where p_draft.created_by=auth.uid()
   and (p_draft.third_party_original_id is null and workspace_org_private.finance_solo_allowed(p_draft.native_company_id,auth.uid()))
 union all
 select distinct e.member
  from pras_private.central_effective e
  where e.company_id=p_draft.native_company_id and e.portal='pras' and e.member<>p_draft.created_by
    and not (p_draft.created_by=auth.uid() and (p_draft.third_party_original_id is null and workspace_org_private.finance_solo_allowed(p_draft.native_company_id,auth.uid())))
    and not (e.member=auth.uid() and (p_draft.third_party_original_id is null and workspace_org_private.finance_solo_allowed(p_draft.native_company_id,auth.uid())))
    and e.department_id=p_draft.charged_department_id::text
    and e.path=p_draft.native_company_id::text||'/'||p_draft.charged_department_id::text||'/pras/'||
      case when p_draft.project_id is null then 'manager/review' else 'project/review' end
    and (p_draft.project_id is null or exists(select from pras_private.project_manager_assignments a
      where a.company_id=p_draft.native_company_id and a.project_id=p_draft.project_id and a.user_id=e.member));
$function$;

CREATE OR REPLACE FUNCTION pras_private.native_cash_manager_candidates(p_request pras_private.native_cash_requests)
 RETURNS SETOF uuid
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  select auth.uid() where p_request.created_by=auth.uid()
   and workspace_org_private.finance_solo_allowed(p_request.company_id,auth.uid())
 union all
 select distinct e.member from pras_private.central_effective e
  where e.company_id=p_request.company_id and e.department_id=p_request.department_id::text
    and e.portal='pras' and e.member<>p_request.created_by
    and not (p_request.created_by=auth.uid() and workspace_org_private.finance_solo_allowed(p_request.company_id,auth.uid()))
    and not (e.member=auth.uid() and workspace_org_private.finance_solo_allowed(p_request.company_id,auth.uid())) and
    e.path=p_request.company_id::text||'/'||p_request.department_id||'/pras/'||
      case when p_request.project_id is null then 'manager/review' else 'project/review' end
    and (p_request.project_id is null or exists(select from pras_private.project_manager_assignments p
      where p.company_id=p_request.company_id and p.project_id=p_request.project_id and p.user_id=e.member));
$function$;

CREATE OR REPLACE FUNCTION pras_private.native_cash_actor_role(b pras_private.native_cash_requests)
 RETURNS text
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  select case
    when not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() or b.status='deleted' then null
    when workspace_org_private.finance_solo_allowed(b.company_id,auth.uid()) then case
      when b.status in ('draft','returned') and b.created_by=auth.uid() then 'creator'
      when b.status='manager' and pras_private.native_cash_has_permission(b.company_id,b.department_id,case when b.project_id is null then 'manager/review' else 'project/review' end) then 'manager'
      when b.status='treasury' and b.paid_at is null and (pras_private.native_cash_has_permission(b.company_id,b.department_id,'cash/add') or pras_private.native_cash_has_permission(b.company_id,b.department_id,'treasury/add')) then 'treasury'
      when b.status in ('accounting_audit','accounting_posting','posted') and pras_private.native_cash_has_permission(b.company_id,b.department_id,'accounting/post') then 'accounting'
      when b.status='finance' and pras_private.native_cash_has_permission(b.company_id,b.department_id,'finance/approve') then 'finance'
      else null end
    when b.created_by=auth.uid() then 'creator'
    when b.status='manager' and b.manager_id=auth.uid() and exists(
      select from pras_private.native_cash_manager_candidates(b) a where a=auth.uid()) then 'manager'
    when b.status='treasury' and b.manager_id<>auth.uid() and b.paid_at is null
      and (pras_private.native_cash_has_permission(b.company_id,b.department_id,'cash/add')
        or pras_private.native_cash_has_permission(b.company_id,b.department_id,'treasury/add')) then 'treasury'
    when b.status in ('accounting_audit','accounting_posting','posted') and b.manager_id<>auth.uid()
      and b.paid_by is distinct from auth.uid()
      and pras_private.native_cash_has_permission(b.company_id,b.department_id,'accounting/post')
      and not exists(select from pras_private.native_cash_events e where e.request_id=b.id
        and e.from_status='finance' and e.status='accounting_posting' and e.actor_id=auth.uid()) then 'accounting'
    when b.status='finance' and b.manager_id<>auth.uid() and b.paid_by is distinct from auth.uid()
      and pras_private.native_cash_has_permission(b.company_id,b.department_id,'finance/approve')
      and not exists(select from pras_private.native_cash_events e where e.request_id=b.id
        and e.from_status='accounting_audit' and e.status='finance' and e.actor_id=auth.uid()) then 'finance'
  end;
$function$;

CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pras_native_cash_workspace(p_page integer, p_scope text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok()
    or p_page is null or p_page not between 0 and 100000
    or p_scope is null or p_scope not in ('creator_drafts','creator_sent','creator_returned','department','project','cash','audit','initial','posting','history') then
    raise exception 'Verified PRAS access and valid scope required' using errcode='42501';
  end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.created_at desc,q.id) from (
    select b.id,b.title,b.status,b.version,b.total_sar::text,b.note,b.created_at,d.name as department,p.name as project,
      true as native,
      (r.name='creator' and b.status in ('draft','returned') and
        pras_private.may_file_department_payment(b.company_id,b.origin_department_id,b.department_id,b.project_id,'edit')) as editable,
      (r.name='creator' and b.status in ('draft','returned') and b.paid_at is null
        and pras_private.native_cash_has_permission(b.company_id,b.origin_department_id,'creator/delete')
        and pras_private.may_file_department_payment(b.company_id,b.origin_department_id,b.department_id,b.project_id,'edit')) as can_delete,
      pras_private.native_cash_proof_allowed(b) as can_open_documents,
      r.name as role,
      case when r.name in ('manager','finance') and not (r.name='manager' and b.project_id is not null) then (
        select coalesce(jsonb_agg(pras_private.native_payment_budget_advisory(b.company_id,b.department_id,b.project_id,
          'operating',m.period,b.ledger_id,m.amount) || jsonb_build_object('period',m.period) order by m.period),'[]')
        from (select date_trunc('month',l.movement_on::timestamp)::date period,sum(l.amount_sar) amount
          from pras_private.native_cash_content l
          where l.request_id=b.id and l.revision=b.content_version group by 1) m
      ) end as budget_advisory
    from pras_private.native_cash_requests b
    join pras_private.departments d on d.id=b.department_id
    left join pras_private.projects p on p.id=b.project_id
    cross join lateral (select pras_private.native_cash_actor_role(b) as name) r
    where (r.name is not null or (p_scope='history' and pras_private.native_cash_history_allowed(b))) and
      case p_scope
        when 'creator_drafts' then r.name='creator' and b.status='draft'
        when 'creator_sent' then b.created_by=auth.uid() and b.status not in ('draft','returned','deleted')
        when 'creator_returned' then r.name='creator' and b.status='returned'
        when 'department' then r.name='manager' and b.project_id is null
        when 'project' then r.name='manager' and b.project_id is not null
        when 'cash' then r.name='treasury'
        when 'audit' then r.name='accounting' and b.status='accounting_audit'
        when 'initial' then r.name='finance'
        when 'posting' then r.name='accounting' and b.status='accounting_posting'
        when 'history' then b.status not in ('draft','deleted')
      end
    order by b.created_at desc,b.id limit 26 offset p_page*25
  ) q),'[]');
end;
$function$;

CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pras_decide_native_manager(p_id uuid, p_version integer, p_approved boolean, p_note text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  d pras_private.payment_drafts%rowtype;
  s pras_private.payment_request_submissions%rowtype;
  note_text text:=nullif(btrim(p_note),'');
  changed integer;
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then
    raise exception 'Verified Payments access is required' using errcode='42501';
  end if;
  select * into d from pras_private.payment_drafts where id=p_id and native_company_id is not null for update;
  select * into s from pras_private.payment_request_submissions where draft_id=p_id and native_request for update;
  if d.id is null or (not ((d.third_party_original_id is null and workspace_org_private.finance_solo_allowed(d.native_company_id,auth.uid())) and pras_private.native_payment_role(d,case when d.project_id is null then 'manager' else 'project' end,array['review'])) and
    (s.manager_id is distinct from auth.uid() or not exists(select from pras_private.native_payment_manager_candidates(d) x where x=auth.uid()))) then
    raise exception 'Only the assigned independent manager can review this native payment' using errcode='42501';
  end if;
  if s.status is distinct from 'pending_manager' or d.version is distinct from p_version then
    raise exception 'This request changed. Refresh the queue.' using errcode='P0001';
  end if;
  if p_approved is null or length(note_text)>1000 or (not p_approved and note_text is null) then
    raise exception 'Enter a return reason of at most 1,000 characters' using errcode='22023';
  end if;
  if not p_approved then
    update pras_private.department_payment_budget_allocations set state='released'
    where request_id=p_id and state='reserved';
    get diagnostics changed=row_count;
    if changed<>1 then raise exception 'Native reservation could not be released' using errcode='P0001'; end if;
  end if;
  update pras_private.payment_request_submissions set
    status=case when p_approved then 'pending_finance' else 'returned' end,
    manager_approved_at=case when p_approved then clock_timestamp() end,
    reserved_sar=case when p_approved then reserved_sar else 0 end,review_note=note_text
  where draft_id=p_id;
  update pras_private.payment_drafts set version=version+1,updated_at=clock_timestamp() where id=p_id;
  insert into pras_private.payment_request_events(draft_id,event,actor_id,budget_id,amount_sar,note)
    values(p_id,case when p_approved then 'manager_approved' else 'manager_returned' end,
      auth.uid(),null,s.reserved_sar,note_text);
end;
$function$;

CREATE OR REPLACE FUNCTION pras_private.guard_native_submission_stage()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare d pras_private.payment_drafts%rowtype;
  finance_actor boolean;
  bank_upload boolean;
  bank_proof boolean;
begin
  select * into strict d from pras_private.payment_drafts where id=new.draft_id;
  if new.native_request is distinct from (d.native_company_id is not null)
    or (tg_op='UPDATE' and old.native_request is distinct from new.native_request) then
    raise exception 'A request cannot switch payment workflow generations' using errcode='42501';
  end if;
  if not new.native_request then return new; end if;
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok()
    or d.deleted_at is not null or new.company_id is distinct from d.native_company_id then
    raise exception 'Verified Payments access is required for this request' using errcode='42501';
  end if;
  if new.status='pending_manager' and (tg_op='INSERT' or old.status='returned') then
    if auth.uid()=d.created_by and exists(select from pras_private.native_payment_manager_candidates(d) x where x=new.manager_id)
      and pras_private.may_file_department_payment(d.native_company_id,d.origin_department_id,d.charged_department_id,
        d.project_id,case when tg_op='INSERT' then 'add' else 'edit' end) then return new; end if;
  elsif tg_op='UPDATE' and old.status='pending_manager' and new.status in ('pending_finance','returned')
    and new.manager_id is not distinct from old.manager_id and (auth.uid()=old.manager_id or (d.third_party_original_id is null and workspace_org_private.finance_solo_allowed(d.native_company_id,auth.uid()))) then
    if exists(select from pras_private.native_payment_manager_candidates(d) x where x=auth.uid()) or ((d.third_party_original_id is null and workspace_org_private.finance_solo_allowed(d.native_company_id,auth.uid())) and pras_private.native_payment_role(d,case when d.project_id is null then 'manager' else 'project' end,array['review'])) then return new; end if;
  end if;
  if tg_op='UPDATE' and ((auth.uid() is distinct from d.created_by and auth.uid() is distinct from old.manager_id) or (d.third_party_original_id is null and workspace_org_private.finance_solo_allowed(d.native_company_id,auth.uid()))) then
    finance_actor := pras_private.native_payment_role(d,'finance',array['approve']);
    bank_upload := (auth.uid()=old.bank_operator_id or (d.third_party_original_id is null and workspace_org_private.finance_solo_allowed(d.native_company_id,auth.uid()))) and pras_private.native_payment_role(d,'bank',array['upload']);
    bank_proof := (auth.uid()=old.bank_operator_id or (d.third_party_original_id is null and workspace_org_private.finance_solo_allowed(d.native_company_id,auth.uid()))) and pras_private.native_payment_role(d,'bank',array['proof']);

    if finance_actor and old.status='pending_finance' and new.status in ('pending_finance','pending_treasury','returned')
      and (to_jsonb(new)-array['status','finance_by','funding_selected_by','treasury_account_id','review_note','reserved_sar','portal_executive_required'])
        =(to_jsonb(old)-array['status','finance_by','funding_selected_by','treasury_account_id','review_note','reserved_sar','portal_executive_required'])
      then return new;
    elsif finance_actor and old.status='pending_treasury' and new.status='pending_treasury'
      and (to_jsonb(new)-array['scheduled_payment_on','bank_operator_id'])
        =(to_jsonb(old)-array['scheduled_payment_on','bank_operator_id']) then
      if new.bank_operator_id is distinct from old.bank_operator_id and not exists(
        select from pras_private.central_effective e
        where e.member=new.bank_operator_id and e.company_id=d.native_company_id and e.portal='pras'
          and e.path=d.native_company_id::text||'/'||d.charged_department_id::text||'/pras/bank/upload'
      ) then raise exception 'Bank officer must have upload permission for the charge department' using errcode='42501'; end if;
      return new;
    elsif bank_upload and old.status='pending_treasury' and new.status='approved'
      and old.bank_operator_id is not null and old.scheduled_payment_on is not null
      and (to_jsonb(new)-array['status','movement_type','covered_liquidity_sar','treasury_by'])
        =(to_jsonb(old)-array['status','movement_type','covered_liquidity_sar','treasury_by'])
      then return new;
    elsif bank_upload and old.status='approved' and new.status='approved' and old.treasury_handoff_at is null
      and (to_jsonb(new)-array['treasury_handoff_reference','treasury_handoff_by','treasury_handoff_at','bank_beneficiary_name','bank_operation'])
        =(to_jsonb(old)-array['treasury_handoff_reference','treasury_handoff_by','treasury_handoff_at','bank_beneficiary_name','bank_operation'])
      then return new;
    elsif finance_actor and old.status='approved' and new.status='approved' and old.bank_confirmed_at is null
      and old.treasury_handoff_at is not null
      and (to_jsonb(new)-array['bank_confirmed_by','bank_confirmed_at'])
        =(to_jsonb(old)-array['bank_confirmed_by','bank_confirmed_at']) then return new;
    elsif old.status in ('pending_treasury','approved') and new.status='returned'
      and ((old.status='pending_treasury' and bank_upload)
        or (old.status='approved' and old.treasury_handoff_at is null and bank_upload)
        or (old.status='approved' and old.treasury_handoff_at is not null and old.bank_confirmed_at is null and finance_actor)
        or (old.status='approved' and old.bank_confirmed_at is not null and bank_proof))
      and (to_jsonb(new)-array['status','reserved_sar','treasury_account_id','funding_selected_by','treasury_by',
        'movement_type','covered_liquidity_sar','finance_by','executive_first_by','executive_second_by','scheduled_payment_on',
        'manager_approved_at','treasury_handoff_reference','treasury_handoff_by','treasury_handoff_at','bank_confirmed_by',
        'bank_confirmed_at','bank_operation','bank_beneficiary_name','review_note'])
        =(to_jsonb(old)-array['status','reserved_sar','treasury_account_id','funding_selected_by','treasury_by',
        'movement_type','covered_liquidity_sar','finance_by','executive_first_by','executive_second_by','scheduled_payment_on',
        'manager_approved_at','treasury_handoff_reference','treasury_handoff_by','treasury_handoff_at','bank_confirmed_by',
        'bank_confirmed_at','bank_operation','bank_beneficiary_name','review_note'])
      then return new;
    elsif bank_proof and old.status='approved' and new.status='paid'
      and old.bank_confirmed_at is not null
      and (to_jsonb(new)-array['status','reserved_sar','covered_liquidity_sar'])
        =(to_jsonb(old)-array['status','reserved_sar','covered_liquidity_sar'])
      then return new;
    end if;
  end if;
  raise exception 'This native payment workflow action is unavailable' using errcode='42501';
end;
$function$;

CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pras_manager_payment_queue(p_page integer, p_scope text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok()
    or p_page is null or p_page not between 0 and 100000 then
    raise exception 'Verified Payments access and a valid page are required' using errcode='42501';
  end if;
  return coalesce((
    select jsonb_agg(to_jsonb(q) order by q.submitted_at,q.id) from (
      select d.id,d.version,s.reference,d.purpose,d.amount::text,d.currency,d.due_date,
        d.project_name,c.name as company,m.display_name as requester,b.name as beneficiary,s.submitted_at,
        s.native_request,dep.name as department,
        case when s.native_request and p_scope='department' and d.project_id is null then
          pras_private.native_payment_budget_advisory(s.company_id,d.charged_department_id,null,'operating',
            date_trunc('month',d.due_date::timestamp)::date,d.id,coalesce(s.fx_total_sar,d.amount)) end as budget_advisory
      from pras_private.payment_request_submissions s
      join pras_private.payment_drafts d on d.id=s.draft_id
      join pras_private.companies c on c.id=s.company_id
      join budget_v2.members m on m.user_id=d.created_by
      left join pras_private.beneficiaries b on b.id=d.beneficiary_id
      left join pras_private.departments dep on dep.id=d.charged_department_id
      where s.status='pending_manager' and ((s.manager_id=auth.uid() and (not s.native_request or exists(select from pras_private.native_payment_manager_candidates(d) x where x=auth.uid()))) or (s.native_request and (d.third_party_original_id is null and workspace_org_private.finance_solo_allowed(d.native_company_id,auth.uid())) and pras_private.native_payment_role(d,case when d.project_id is null then 'manager' else 'project' end,array['review'])))
        and (p_scope is null or p_scope=case when d.project_id is null then 'department' else 'project' end)
      order by s.submitted_at,d.id limit 26 offset 25*p_page
    ) q
  ),'[]'::jsonb);
end;
$function$;

CREATE OR REPLACE FUNCTION pras_private.finish_payment_finance(p_id uuid, p_version integer, p_action text, p_note text)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare
  draft pras_private.payment_drafts%rowtype;
  request pras_private.payment_request_submissions%rowtype;
  next_status text;
begin
  select d.* into draft from pras_private.payment_drafts d where d.id=p_id and (
    (p_action='withdrawn' and d.created_by=auth.uid() and d.native_company_id is null)
    or (p_action in ('returned','pending_treasury') and (d.created_by<>auth.uid() or (d.third_party_original_id is null and workspace_org_private.finance_solo_allowed(d.native_company_id,auth.uid()))))
  ) for update;
  if not found then raise exception 'This action requires the requester or an independent Finance approver assigned to the company' using errcode='42501'; end if;
  select * into request from pras_private.payment_request_submissions where draft_id=p_id;
  if draft.version is distinct from p_version or request.status is distinct from 'pending_finance' then
    raise exception 'This payment request changed. Refresh the queue.' using errcode='P0001';
  end if;
  if p_action<>'withdrawn' then
    perform pras_private.require_bank_request_role(request.company_id,p_id,'finance','finance',array['approve'],true);
  end if;
  if p_action='pending_treasury' then
    perform pras_private.verify_payment_submission(draft,request.company_id);
  elsif request.native_request then
    update pras_private.department_payment_budget_allocations set state='released'
    where request_id=p_id and state='reserved';
    if not found then raise exception 'Native reservation unavailable for release' using errcode='P0001'; end if;
  else
    update pras_private.payment_monthly_limits set reserved_sar=reserved_sar-request.reserved_sar where id=request.budget_id;
  end if;
  next_status:=p_action;
  update pras_private.payment_request_submissions set status=next_status,review_note=p_note,
    finance_by=case when p_action='pending_treasury' then auth.uid() end,
    reserved_sar=case when p_action='pending_treasury' then request.reserved_sar else 0 end
  where draft_id=p_id;
  update pras_private.payment_drafts set version=version+1,updated_at=clock_timestamp() where id=p_id;
  insert into pras_private.payment_request_events(draft_id,event,actor_id,budget_id,amount_sar,note)
  values(p_id,next_status,auth.uid(),request.budget_id,request.reserved_sar,p_note);
end;
$function$;

CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pras_approve_funded_payment(p_id uuid, p_version integer, p_account uuid, p_note text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  item pras_private.payment_request_submissions%rowtype;
  draft pras_private.payment_drafts%rowtype;
  note text:=btrim(coalesce(p_note,''));
begin
  select s.* into item from pras_private.payment_request_submissions s where s.draft_id=p_id;
  if not found then raise exception 'Finance access is required for this request' using errcode='42501'; end if;
  perform pras_private.require_bank_request_role(item.company_id,p_id,'finance','finance',array['approve'],true);
  if length(note)>1000 then raise exception 'Review note is too long' using errcode='22023'; end if;
  select * into draft from pras_private.payment_drafts where id=p_id and (created_by<>auth.uid() or (third_party_original_id is null and workspace_org_private.finance_solo_allowed(native_company_id,auth.uid()))) for update;
  if not found then raise exception 'An independent Finance approver is required' using errcode='42501'; end if;
  select * into item from pras_private.payment_request_submissions where draft_id=p_id;
  if draft.version is distinct from p_version or (item.status<>'pending_finance'
    and not(item.status='pending_treasury' and item.treasury_account_id is null)) then
    raise exception 'This payment request changed. Refresh the queue.' using errcode='P0001';
  end if;
  perform 1 from pras_private.treasury_accounts where id=p_account and company_id=item.company_id and status='active'
    and account_type=case draft.payment_method when 'cash' then 'cash' when 'bank_transfer' then 'bank' end;
  if not found then raise exception 'Select an approved funding account matching the payment method and company' using errcode='22023'; end if;

  update pras_private.payment_request_submissions set treasury_account_id=p_account,funding_selected_by=auth.uid() where draft_id=p_id;
  if item.status='pending_finance' then
    perform pras_private.finish_payment_finance(p_id,p_version,'pending_treasury',nullif(note,''));
  else
    perform pras_private.verify_payment_submission(draft,item.company_id);
    update pras_private.payment_drafts set version=version+1,updated_at=clock_timestamp() where id=p_id;
    insert into pras_private.payment_request_events(draft_id,event,actor_id,budget_id,amount_sar,note)
    values(p_id,'funding_selected',auth.uid(),item.budget_id,item.reserved_sar,nullif(note,''));
  end if;
end;
$function$;

CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pras_allocate_payment(p_company uuid, p_id uuid, p_version integer, p_movement text)
 RETURNS numeric
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  draft pras_private.payment_drafts%rowtype;
  item pras_private.payment_request_submissions%rowtype;
  account pras_private.treasury_accounts%rowtype;
  coverage numeric(14,2);
begin
  perform pras_private.require_bank_request_role(p_company,p_id,'treasury','bank',array['upload'],true);
  select d.* into draft from pras_private.payment_drafts d join pras_private.payment_request_submissions s
    on s.draft_id=d.id and s.company_id=p_company where d.id=p_id for update of d;
  if not found then raise exception 'This request is unavailable in the company' using errcode='42501'; end if;
  select * into item from pras_private.payment_request_submissions where draft_id=p_id;
  if (item.status='pending_executive' or (item.status='approved' and not item.executive_approval_required)) and item.treasury_by=auth.uid() and draft.version=p_version+1 and item.movement_type=p_movement then
    return item.covered_liquidity_sar;
  end if;
  if item.status is distinct from 'pending_treasury' or draft.version is distinct from p_version then
    raise exception 'This request changed. Refresh the Treasury queue.' using errcode='P0001';
  end if;
  if (auth.uid() in (draft.created_by,item.finance_by,item.funding_selected_by) or pras_private.payment_backup_submitter(p_id)) and not (draft.third_party_original_id is null and workspace_org_private.finance_solo_allowed(draft.native_company_id,auth.uid())) then
    raise exception 'An independent Treasury reviewer is required' using errcode='42501';
  end if;
  if p_movement is null or not(
    (draft.payment_method='cash' and p_movement='cash')
    or (draft.payment_method='bank_transfer' and p_movement in ('local','international','fast','sadad'))
  ) then raise exception 'Select a movement type matching the payment method' using errcode='22023'; end if;
  perform pras_private.verify_payment_submission(draft,p_company);

  select * into account from pras_private.treasury_accounts where id=item.treasury_account_id and company_id=p_company and status='active'
    and account_type=case draft.payment_method when 'cash' then 'cash' when 'bank_transfer' then 'bank' end for update;
  if not found then raise exception 'An approved funding account is required' using errcode='22023'; end if;
  coverage:=least(item.reserved_sar,greatest(account.balance_sar+pras_private.overdraft_limit(account.id,(now() at time zone 'Asia/Riyadh')::date)-account.minimum_sar-account.reserved_sar,0));
  update pras_private.treasury_accounts set reserved_sar=reserved_sar+coverage where id=account.id;
  update pras_private.payment_request_submissions set status=case when item.executive_approval_required then 'pending_executive' else 'approved' end,movement_type=p_movement,
    covered_liquidity_sar=coverage,treasury_by=auth.uid() where draft_id=p_id;
  update pras_private.payment_drafts set version=version+1,updated_at=clock_timestamp() where id=p_id;
  insert into pras_private.payment_request_events(draft_id,event,actor_id,budget_id,amount_sar,note)
  values(p_id,'treasury_allocated',auth.uid(),item.budget_id,coverage,'Movement: '||p_movement);
  return coverage;
end;
$function$;

CREATE OR REPLACE FUNCTION pras_private.payment_execution_actor(p_actor uuid, p_creator uuid, p_request pras_private.payment_request_submissions)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  select (p_request.native_request and not p_request.executive_approval_required and workspace_org_private.finance_solo_allowed(p_request.company_id,p_actor)) or (p_actor is not null and (p_request.bank_operator_id is null or p_request.bank_operator_id=p_actor) and not exists (
    select 1 from unnest(array[p_creator,p_request.finance_by,p_request.funding_selected_by,
      p_request.executive_first_by,p_request.executive_second_by]) actor where actor=p_actor
  ));
$function$;

CREATE OR REPLACE FUNCTION pras_private.check_assigned_bank_operator()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
begin
  if new.bank_operator_id is not null and auth.uid() is distinct from new.bank_operator_id and not (new.native_request and workspace_org_private.finance_solo_allowed(new.company_id,auth.uid()))
    and ((new.treasury_by is not null and new.treasury_by is distinct from old.treasury_by)
      or (new.treasury_handoff_by is not null and new.treasury_handoff_by is distinct from old.treasury_handoff_by)) then
    raise exception 'Only the assigned bank officer may process this payment' using errcode='42501';
  end if;
  return new;
end;
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_confirm_payment_handoff(p_company uuid, p_id uuid, p_version integer, p_step text, p_reference text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  draft pras_private.payment_drafts%rowtype;
  item pras_private.payment_request_submissions%rowtype;
  today date:=(now() at time zone 'Asia/Riyadh')::date;
  reference_text text:=btrim(coalesce(p_reference,''));
  entry_event text;
begin
  if p_step is null or p_step not in ('treasury','bank') then
    raise exception 'Invalid payment stage' using errcode='22023';
  end if;
  perform pras_private.require_bank_request_role(p_company,p_id,
    case p_step when 'treasury' then 'treasury' else 'finance' end,
    case p_step when 'treasury' then 'bank' else 'finance' end,
    case p_step when 'treasury' then array['upload'] else array['approve'] end,true);
  select d.* into draft from pras_private.payment_drafts d join pras_private.payment_request_submissions s
    on s.draft_id=d.id and s.company_id=p_company where d.id=p_id for update of d;
  if not found then raise exception 'This request is unavailable in the company' using errcode='42501'; end if;
  select * into item from pras_private.payment_request_submissions where draft_id=p_id;
  if item.status is distinct from 'approved' or draft.version is distinct from p_version then
    raise exception 'This request changed. Refresh the queue.' using errcode='P0001';
  end if;
  if (draft.created_by=auth.uid() or pras_private.payment_backup_submitter(p_id)) and not (draft.third_party_original_id is null and workspace_org_private.finance_solo_allowed(draft.native_company_id,auth.uid())) then
    raise exception 'An independent assigned operator is required' using errcode='42501';
  end if;
  perform pras_private.verify_payment_submission(draft,p_company);
  if p_step='treasury' then
    if not pras_private.payment_execution_actor(auth.uid(),draft.created_by,item) then
      raise exception 'An independent Treasury operator is required' using errcode='42501';
    end if;
    if item.treasury_handoff_at is not null then raise exception 'Treasury already confirmed this payment'; end if;
    if draft.payment_method='cash' and item.scheduled_payment_on>today then
      raise exception 'Cash payment cannot be confirmed before its scheduled date' using errcode='22023';
    end if;
    if length(reference_text) not between 1 and 120 or reference_text ~ '[[:cntrl:]]' then
      raise exception 'Enter the bank submission or cash receipt reference' using errcode='22023';
    end if;
    perform 1 from pras_private.treasury_accounts a where a.id=item.treasury_account_id and a.company_id=p_company
      and a.status='active' and a.balance_sar+pras_private.overdraft_limit(a.id,today)-a.minimum_sar-a.reserved_sar
      +item.covered_liquidity_sar>=coalesce(item.fx_total_sar,draft.amount) for share;
    if not found then raise exception 'Full liquidity from the approved funding account is required' using errcode='22023'; end if;
    update pras_private.payment_request_submissions set treasury_handoff_reference=reference_text,
      treasury_handoff_by=auth.uid(),treasury_handoff_at=clock_timestamp() where draft_id=p_id;
    entry_event:=case when draft.payment_method='cash' then 'cash_payment_confirmed' else 'bank_submission_confirmed' end;
  else
    if draft.payment_method is distinct from 'bank_transfer' or item.treasury_handoff_at is null
      or item.bank_confirmed_at is not null or (item.treasury_handoff_by=auth.uid() and not (draft.third_party_original_id is null and workspace_org_private.finance_solo_allowed(draft.native_company_id,auth.uid()))) then
      raise exception 'Bank authorization must follow an independent Treasury submission' using errcode='22023';
    end if;
    update pras_private.payment_request_submissions set bank_confirmed_by=auth.uid(),bank_confirmed_at=clock_timestamp()
      where draft_id=p_id;
    entry_event:='bank_authorization_confirmed';
    reference_text:=item.treasury_handoff_reference;
  end if;
  update pras_private.payment_drafts set version=version+1,updated_at=clock_timestamp() where id=p_id;
  insert into pras_private.payment_request_events(draft_id,event,actor_id,budget_id,amount_sar,note)
    values(p_id,entry_event,auth.uid(),item.budget_id,item.reserved_sar,reference_text);
end;
$function$;

CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pras_decide_bank_posting(p_id uuid, p_version integer, p_action text, p_note text, p_name text DEFAULT NULL::text, p_mime text DEFAULT NULL::text, p_base64 text DEFAULT NULL::text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  item record;
  result text;
  note text:=btrim(coalesce(p_note,''));
  verified_file bytea;
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then
    raise exception 'Verified Payments access required' using errcode='42501';
  end if;
  select d.created_by,d.native_company_id,d.third_party_original_id,s.company_id,s.budget_id,e.amount_sar,coalesce(a.status,'review') as stage,coalesce(a.version,0) as version
    into item from pras_private.payment_drafts d join pras_private.payment_request_submissions s on s.draft_id=d.id
    join pras_private.payment_executions e on e.draft_id=d.id left join pras_private.bank_accounting_review a on a.draft_id=d.id
    where d.id=p_id and d.deleted_at is null and d.payment_method='bank_transfer' and s.status='paid' for update of d;
  if not found or not pras_private.functional_draft_allowed(p_id) then raise exception 'Payment unavailable' using errcode='42501'; end if;
  -- Recheck the separate review row after taking the draft lock.
  select coalesce((select version from pras_private.bank_accounting_review where draft_id=p_id),0),
    coalesce((select status from pras_private.bank_accounting_review where draft_id=p_id),'review') into item.version,item.stage;
  if p_action='resubmit' then
    if item.created_by<>auth.uid() or item.stage<>'correction' then
      raise exception 'Only the creator may resubmit a returned file' using errcode='42501';
    end if;
    result:='review';
  elsif p_action in ('post','return') then
    perform pras_private.require_bank_request_role(item.company_id,p_id,'accounting','accounting',array['post'],false);
    if (item.created_by=auth.uid() and not (item.third_party_original_id is null and workspace_org_private.finance_solo_allowed(item.native_company_id,auth.uid()))) or item.stage<>'review' then
      raise exception 'An independent Accounting reviewer is required' using errcode='42501';
    end if;
    result:=case when p_action='post' then 'posted' else 'correction' end;
  else raise exception 'Invalid Accounting action' using errcode='22023';
  end if;
  if item.version is distinct from p_version or length(note) not between 1 and 1000 then
    raise exception 'Enter the posting reference or correction note. Refresh if the request changed.' using errcode='22023';
  end if;
  if p_name is not null or p_mime is not null or p_base64 is not null then
    if p_action<>'resubmit' or p_name is null or length(btrim(p_name)) not between 1 and 160
      or p_name ~ '[[:cntrl:]/]' or strpos(p_name,chr(92))>0 then
      raise exception 'Choose a valid supporting document' using errcode='22023';
    end if;
    verified_file:=pras_private.payment_execution_proof(p_base64,p_mime);
    if (select coalesce(sum(octet_length(bytes)),0) from pras_private.payment_documents where draft_id=p_id)
      + octet_length(verified_file)>20971520 then
      raise exception 'The request supports up to 20 MB of retained documents' using errcode='22023';
    end if;
    insert into pras_private.payment_documents(id,draft_id,filename,mime,bytes,uploaded_by)
      values(gen_random_uuid(),p_id,btrim(p_name),p_mime,verified_file,auth.uid());
  end if;
  insert into pras_private.bank_accounting_review(draft_id,status,version,note)
    values(p_id,result,item.version+1,note)
    on conflict (draft_id) do update set status=excluded.status,version=excluded.version,note=excluded.note;
  insert into pras_private.payment_request_events(draft_id,event,actor_id,budget_id,amount_sar,note)
    values(p_id,'bank_accounting_'||result,auth.uid(),item.budget_id,item.amount_sar,note);
end;
$function$;

CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pras_treasury_payment_queue(p_company uuid, p_page integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare allow_legacy boolean;
begin
  allow_legacy:=pras_private.bank_queue_legacy_permission(p_company,'treasury','bank',array['upload']);
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.submitted_at,q.id) from (
    select d.id,d.version,(select b.name from pras_private.beneficiaries b where b.id=d.third_party_original_id) as third_party_original,d.purpose,d.payment_method,coalesce(s.fx_total_sar,d.amount)::text as amount_sar,d.currency,d.amount::text as original_amount,s.fx_estimated_fee::text,s.reference,s.submitted_at,a.label as account_label,s.executive_approval_required,
      greatest(a.balance_sar+pras_private.overdraft_limit(a.id,(now() at time zone 'Asia/Riyadh')::date)-a.minimum_sar-a.reserved_sar,0)::text as available_sar,
      a.status='active' and ((d.created_by<>auth.uid() and s.finance_by is distinct from auth.uid() and s.funding_selected_by is distinct from auth.uid()) or (d.third_party_original_id is null and workspace_org_private.finance_solo_allowed(d.native_company_id,auth.uid()))) as actionable,
      pras_private.functional_draft_allowed(d.id,'review','new') as can_approve,
      pras_private.functional_draft_allowed(d.id,'review','edit') as can_return
    from pras_private.payment_request_submissions s join pras_private.payment_drafts d on d.id=s.draft_id
    join pras_private.treasury_accounts a on a.id=s.treasury_account_id
    where s.company_id=p_company and ((s.native_request and pras_private.native_payment_role(d,'bank',array['upload']))
      or (not s.native_request and allow_legacy)) and pras_private.functional_draft_allowed(d.id,'review') and s.status='pending_treasury' and (s.bank_operator_id is null or s.bank_operator_id=auth.uid() or (d.third_party_original_id is null and workspace_org_private.finance_solo_allowed(d.native_company_id,auth.uid())))
    order by s.submitted_at,d.id limit 26 offset 25*p_page
  )q),'[]'::jsonb);
end;
$function$;

CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pras_payment_finance_queue(p_company_id uuid, p_page integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare allow_legacy boolean;
begin
  allow_legacy:=pras_private.bank_queue_legacy_permission(p_company_id,'finance','finance',array['approve']);
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.submitted_at,q.id) from (
    select d.id,d.version,(select b.name from pras_private.beneficiaries b where b.id=d.third_party_original_id) as third_party_original,
      d.third_party_reason,(select filename from pras_private.payment_documents where id=d.third_party_document_id) as third_party_authorization,s.reference,s.submitted_at,d.purpose,d.due_date,d.payment_method,coalesce(s.fx_total_sar,d.amount)::text as amount_sar,d.currency,d.amount::text as original_amount,s.fx_estimated_fee::text,
      dep.name as department,d.project_name as project,s.native_request,
      case when s.native_request then pras_private.native_payment_budget_advisory(s.company_id,d.charged_department_id,
        d.project_id,'operating',date_trunc('month',d.due_date::timestamp)::date,d.id,coalesce(s.fx_total_sar,d.amount)) end as budget_advisory,
      b.name as beneficiary,a.bank_name,a.last_four,coalesce(a.registration_proof_pending,false) as registration_proof_pending,(d.created_by<>auth.uid() or (d.third_party_original_id is null and workspace_org_private.finance_solo_allowed(d.native_company_id,auth.uid()))) as actionable,
      pras_private.functional_draft_allowed(d.id,'initial_approval','new') as can_approve,
      pras_private.functional_draft_allowed(d.id,'initial_approval','edit') as can_return,
      s.status as finance_status, s.review_note as funding_note,
      case when s.status='pending_finance' then ((s.manager_id is null and co.executive_approval_enabled) or d.third_party_original_id is not null) else s.executive_approval_required end as executive_approval_required
    from pras_private.payment_request_submissions s join pras_private.payment_drafts d on d.id=s.draft_id
    join pras_private.companies co on co.id=s.company_id
    left join pras_private.departments dep on dep.id=coalesce(d.charged_department_id,
      (select c.department_id from pras_private.cost_centers c where c.id=d.cost_center_id and c.company_id=s.company_id))
    join pras_private.beneficiaries b on b.id=d.beneficiary_id
    left join pras_private.beneficiary_bank_accounts a on a.id=d.bank_account_id
    where s.company_id=p_company_id
      and ((s.native_request and pras_private.native_payment_role(d,'finance',array['approve']))
        or (not s.native_request and allow_legacy))
      and (pras_private.functional_draft_allowed(d.id,'initial_approval') or pras_private.functional_draft_allowed(d.id,'review')) and (s.status='pending_finance' or (s.status='pending_treasury' and s.treasury_account_id is null))
    order by s.submitted_at,d.id limit 26 offset 25*p_page
  )q),'[]'::jsonb);
end;
$function$;

CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pras_bank_dispatch_choices(p_company uuid, p_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform pras_private.require_bank_request_role(p_company,p_id,'finance','finance',array['approve'],false);
  if not exists(select 1 from pras_private.payment_request_submissions s join pras_private.payment_drafts d on d.id=s.draft_id
    where s.company_id=p_company and s.draft_id=p_id and d.payment_method='bank_transfer'
      and s.status in ('pending_finance','pending_treasury') and (d.created_by<>auth.uid() or (d.third_party_original_id is null and workspace_org_private.finance_solo_allowed(d.native_company_id,auth.uid())))
      and pras_private.functional_draft_allowed(d.id,'initial_approval')) then
    raise exception 'Bank request is unavailable for this Finance approval' using errcode='42501';
  end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id',m.user_id,'name',m.display_name) order by m.display_name,m.user_id)
    from budget_v2.members m
    join pras_private.payment_request_submissions s on s.draft_id=p_id
    join pras_private.payment_drafts d on d.id=s.draft_id
    where m.active and m.removed_at is null
      and (s.native_request or m.system_admin
        or exists(select 1 from budget_v2.pras_portal_access p where p.user_id=m.user_id))
      and (s.native_request or exists(select from pras_private.beneficiary_review_roles r
        where r.company_id=p_company and r.role_code='treasury' and r.user_id=m.user_id))
      and ((m.user_id not in (d.created_by,auth.uid()) and m.user_id is distinct from s.manager_id) or (m.user_id=auth.uid() and (d.third_party_original_id is null and workspace_org_private.finance_solo_allowed(d.native_company_id,auth.uid()))))
      and (not s.native_request or exists(select from pras_private.central_effective e
        where e.member=m.user_id and e.company_id=p_company and e.portal='pras'
          and e.path=p_company::text||'/'||d.charged_department_id::text||'/pras/bank/upload')
        and exists(select from pras_private.central_effective e
          where e.member=m.user_id and e.company_id=p_company and e.portal='pras'
            and e.path=p_company::text||'/'||d.charged_department_id::text||'/pras/bank/proof'))),'[]'::jsonb);
end;
$function$;

CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pras_payment_execution_stage_queue(p_company uuid, p_page integer, p_stage text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare allow_legacy boolean;
begin
  allow_legacy:=pras_private.bank_queue_legacy_permission(p_company,'treasury','bank',
    case p_stage when 'treasury' then array['upload'] else array['proof'] end);
  if p_stage is null or p_stage not in ('treasury','proof') or p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(case when q.registration_proof_pending then jsonb_build_object('beneficiary',q.beneficiary,'registration_proof_pending',true) else to_jsonb(q) end order by q.paid,q.submitted_at,q.id) from (
    select d.id,d.version,(select b.name from pras_private.beneficiaries b where b.id=d.third_party_original_id) as third_party_original,
      d.third_party_reason,(select filename from pras_private.payment_documents where id=d.third_party_document_id) as third_party_authorization,d.purpose,coalesce(e.amount_sar,s.fx_total_sar,d.amount)::text as amount_sar,d.currency,d.amount::text as original_amount,s.fx_estimated_fee::text,s.fx_rate_tol::text,s.fx_fee_tol::text,q.sar_per_unit::text as approved_rate,e.actual_fx_rate::text,e.actual_fx_fee::text,s.reference,s.submitted_at,s.scheduled_payment_on,s.treasury_handoff_reference,s.treasury_handoff_at,s.bank_confirmed_at,d.payment_method,s.single_external_bank_executive,
      s.status='paid' as paid,e.executed_on,e.record_number,e.payment_reference,
      b.name as beneficiary,coalesce(bank.registration_proof_pending,false) and d.payment_method='bank_transfer' as registration_proof_pending,a.label as funding_account,s.movement_type,bank.last_four as beneficiary_last_four,
      greatest(coalesce(s.fx_total_sar,d.amount)-greatest(a.balance_sar+pras_private.overdraft_limit(a.id,(now() at time zone 'Asia/Riyadh')::date)-a.minimum_sar-a.reserved_sar+s.covered_liquidity_sar,0),0)::text as shortfall_sar,
      pras_private.payment_execution_actor(auth.uid(),d.created_by,s) as actionable,
      pras_private.functional_draft_allowed(d.id,'review','new') as can_approve,
      pras_private.functional_draft_allowed(d.id,'review','edit') as can_return,
      (b.payment_hold or b.status is distinct from 'approved' or coalesce(b.document_expiry < (now() at time zone 'Asia/Riyadh')::date,false)
       or a.status is distinct from 'active' or (d.payment_method='bank_transfer' and bank.status is distinct from 'approved')) as destination_blocked,b.payment_hold as beneficiary_on_hold
    from pras_private.payment_request_submissions s
    join pras_private.payment_drafts d on d.id=s.draft_id
    join pras_private.beneficiaries b on b.id=d.beneficiary_id
    join pras_private.treasury_accounts a on a.id=s.treasury_account_id
    left join pras_private.beneficiary_bank_accounts bank on bank.id=d.bank_account_id
    left join pras_private.payment_executions e on e.draft_id=d.id
    left join pras_private.fx_rate_quotes q on q.id=s.fx_quote_id
    where s.company_id=p_company and ((s.native_request and pras_private.native_payment_role(d,'bank',
      case p_stage when 'treasury' then array['upload'] else array['proof'] end)) or (not s.native_request and allow_legacy))
      and (s.bank_operator_id is null or s.bank_operator_id=auth.uid() or (d.third_party_original_id is null and workspace_org_private.finance_solo_allowed(d.native_company_id,auth.uid()))) and pras_private.functional_draft_allowed(d.id,'review') and s.status in ('approved','paid')
    and ((p_stage='treasury' and s.status='approved' and s.treasury_handoff_at is null)
      or (p_stage='proof' and (s.status='approved' and (s.treasury_handoff_at is not null
        and (d.payment_method='cash' or s.bank_confirmed_at is not null)))))
    order by s.status='paid',s.submitted_at,d.id limit 26 offset 25*p_page
  )q),'[]'::jsonb);
end;
$function$;

CREATE OR REPLACE FUNCTION pras_private.portal_final_independent(d pras_private.payment_drafts, s pras_private.payment_request_submissions)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 select (d.third_party_original_id is null and workspace_org_private.finance_solo_allowed(d.native_company_id,auth.uid())) or coalesce(auth.uid()<>d.created_by and not exists (
   select 1 from unnest(array[s.manager_id,s.finance_by,s.funding_selected_by,s.treasury_handoff_by,s.bank_confirmed_by,s.bank_operator_id]) a
   where a=auth.uid()) and not pras_private.payment_backup_submitter(d.id),false);
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_native_final_bank_queue(p_page integer, p_for text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 perform budget_v2.require_operations_identity();
 if p_page is null or p_page not between 0 and 100000 or p_for is null or p_for not in ('executive','finance','bank') then
   raise exception 'Invalid view' using errcode='22023';
 end if;
 return coalesce((select jsonb_agg(to_jsonb(q) order by q.bank_confirmed_at,q.id) from (
  select d.id,d.version,s.company_id,s.reference,d.purpose,d.amount::text,d.currency,
    s.treasury_handoff_reference,s.bank_confirmed_at,r.stage,
    s.portal_executive_required and p_for='executive' and r.stage='pending'
      and pras_private.portal_final_independent(d,s) as actionable,
    p_for='finance' and r.stage='return' as can_resubmit,
    p_for='bank' as can_record_bank_result,
    (select e.reason from pras_private.bank_final_review_events e
      where e.draft_id=d.id and e.bank_confirmed_at=s.bank_confirmed_at and e.action='return'
      order by e.id desc limit 1) as last_return_reason
  from pras_private.payment_request_submissions s join pras_private.payment_drafts d on d.id=s.draft_id
  cross join lateral (select pras_private.portal_final_review_state(s) stage) r
  where s.native_request and s.single_external_bank_executive and s.bank_confirmed_at is not null
    and s.status='approved' and d.payment_method='bank_transfer' and d.deleted_at is null
    and case p_for
      when 'executive' then pras_private.native_payment_role(d,'final',array['approve'])
      when 'finance' then r.stage='return' and pras_private.native_payment_role(d,'finance',array['approve'])
        and (auth.uid()=s.bank_confirmed_by or (d.third_party_original_id is null and workspace_org_private.finance_solo_allowed(d.native_company_id,auth.uid())))
      when 'bank' then r.stage in ('approve','not_required') and (auth.uid()=s.bank_operator_id or (d.third_party_original_id is null and workspace_org_private.finance_solo_allowed(d.native_company_id,auth.uid())))
        and pras_private.native_payment_role(d,'bank',array['proof'])
        and pras_private.payment_execution_actor(auth.uid(),d.created_by,s)
      else false end
  order by s.bank_confirmed_at,d.id limit 26 offset 25*p_page) q),'[]'::jsonb);
end; $function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_native_final_bank_decision(p_company uuid, p_id uuid, p_version integer, p_action text, p_reason text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare d pras_private.payment_drafts%rowtype; s pras_private.payment_request_submissions%rowtype;
 state text; reason text:=nullif(btrim(coalesce(p_reason,'')),'');
begin
 perform budget_v2.require_operations_identity();
 if p_action is null or p_action not in ('approve','return','resubmit') or length(reason)>1000
   or p_action in ('return','resubmit') and reason is null then
   raise exception 'Choose a decision and supply a reason for return or resubmission' using errcode='22023';
 end if;
 select * into d from pras_private.payment_drafts where id=p_id and deleted_at is null for update;
 select * into s from pras_private.payment_request_submissions where draft_id=p_id and company_id=p_company for update;
 if not found or d.native_company_id is distinct from p_company or not s.portal_executive_required
   or not s.native_request or d.payment_method is distinct from 'bank_transfer'
   or not pras_private.recent_review_totp() then raise exception 'Final payment action unavailable' using errcode='42501'; end if;
 if p_action='resubmit' then
   if not coalesce(pras_private.native_payment_role(d,'finance',array['approve']),false)
     or (auth.uid() is distinct from s.bank_confirmed_by and not (d.third_party_original_id is null and workspace_org_private.finance_solo_allowed(d.native_company_id,auth.uid()))) then raise exception 'Assigned Finance required' using errcode='42501'; end if;
 elsif not coalesce(pras_private.native_payment_role(d,'final',array['approve']),false)
   or not pras_private.portal_final_independent(d,s) then raise exception 'Independent Final Approver required' using errcode='42501';
 end if;
 state:=pras_private.portal_final_review_state(s);
 if s.status<>'approved' or s.bank_confirmed_at is null or d.version is distinct from p_version
   or state<>(case when p_action='resubmit' then 'return' else 'pending' end)
   or exists(select 1 from pras_private.payment_executions where draft_id=p_id) then
    raise exception 'The request changed. Refresh the queue.' using errcode='P0001';
 end if;
 if p_action='approve' then perform pras_private.require_approval_amount(p_company,auth.uid(),s.reserved_sar); end if;
 insert into pras_private.bank_final_review_events(draft_id,bank_confirmed_at,action,actor_id,reason)
  values(p_id,s.bank_confirmed_at,p_action,auth.uid(),reason);
 update pras_private.payment_drafts set version=version+1,updated_at=clock_timestamp() where id=p_id;
end; $function$;

CREATE OR REPLACE FUNCTION pras_private.record_payment_amount(p_company uuid, p_id uuid, p_version integer, p_executed_on date, p_reference text, p_proof_name text, p_proof_mime text, p_proof_base64 text, p_rate numeric, p_fee numeric, p_check boolean)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  draft pras_private.payment_drafts%rowtype;
  item pras_private.payment_request_submissions%rowtype;
  today date:=(now() at time zone 'Asia/Riyadh')::date;
  proof_name text:=btrim(coalesce(p_proof_name,''));
  pay_ref text:=btrim(coalesce(p_reference,''));
  proof bytea;
  final_on date;
  v_approved_sar numeric;
  debit_sar numeric;
  approved_rate numeric;
  budget_period date;
begin
  perform pras_private.require_bank_request_role(p_company,p_id,'treasury','bank',array['proof'],not p_check);
  select d.* into draft from pras_private.payment_drafts d join pras_private.payment_request_submissions s
    on s.draft_id=d.id and s.company_id=p_company where d.id=p_id for update of d;
  if not found then raise exception 'This request is unavailable in the company' using errcode='42501'; end if;
  select * into item from pras_private.payment_request_submissions where draft_id=p_id;
  if not pras_private.payment_execution_actor(auth.uid(),draft.created_by,item) or (pras_private.payment_backup_submitter(p_id) and not (draft.third_party_original_id is null and workspace_org_private.finance_solo_allowed(draft.native_company_id,auth.uid()))) then
    raise exception 'An independent Treasury operator is required' using errcode='42501';
  end if;
  if not pras_private.functional_draft_allowed(p_id,'review','new') then
    raise exception 'Your functional role does not allow this payment action' using errcode='42501';
  end if;
  if not p_check and item.status='paid' and draft.version=p_version+1 and exists (
    select 1 from pras_private.payment_executions e where e.draft_id=p_id and e.recorded_by=auth.uid()
      and e.payment_reference=pay_ref and e.executed_on=p_executed_on
      and e.actual_fx_rate is not distinct from p_rate and e.actual_fx_fee is not distinct from p_fee
  ) then return; end if;
  if item.status is distinct from 'approved' or draft.version is distinct from p_version then
    raise exception 'This request is no longer awaiting execution. Refresh the queue.' using errcode='P0001';
  end if;
  if not p_check and (item.treasury_handoff_at is null or (draft.payment_method='bank_transfer' and item.bank_confirmed_at is null)) then
    raise exception 'Complete Treasury handoff and any bank authorization before recording payment' using errcode='22023';
  end if;
  if item.scheduled_payment_on is not null and p_executed_on<item.scheduled_payment_on then
    raise exception 'Execution cannot precede the scheduled payment date' using errcode='22023';
  end if;
  select (recorded_at at time zone 'Asia/Riyadh')::date into final_on
    from pras_private.payment_request_events where draft_id=p_id
      and event=case when item.executive_approval_required then 'executive_second_approved' else 'treasury_allocated' end
    order by id desc limit 1;
  final_on:=coalesce(final_on,(item.submitted_at at time zone 'Asia/Riyadh')::date);
  if p_executed_on is null or not isfinite(p_executed_on) or p_executed_on not between final_on and today
    or (not p_check and (length(pay_ref) not between 1 and 120 or length(proof_name) not between 1 and 160
      or proof_name ~ '[[:cntrl:]/]' or strpos(proof_name,chr(92))>0)) then
    raise exception 'Enter a valid execution date, bank or cash receipt reference and proof name' using errcode='22023';
  end if;
  if not p_check then proof:=pras_private.payment_execution_proof(p_proof_base64,p_proof_mime); end if;
  perform pras_private.verify_payment_submission(draft,p_company);
  v_approved_sar:=coalesce(item.fx_total_sar,draft.amount);
  if item.reserved_sar<>v_approved_sar then raise exception 'The reserved budget differs from the approved amount' using errcode='P0001'; end if;
  if draft.currency='SAR' then
    if p_rate is not null or p_fee is not null then raise exception 'SAR payments do not use FX fields' using errcode='22023'; end if;
    debit_sar:=draft.amount;
  else
    select sar_per_unit into approved_rate from pras_private.fx_rate_quotes where id=item.fx_quote_id;
    if approved_rate is null or p_rate is null or not(p_rate>0 and p_rate<100000000) or round(p_rate,8)<>p_rate
      or p_fee is null or not(p_fee>=0 and p_fee<1000000000000) or round(p_fee,2)<>p_fee then
      raise exception 'Enter the bank rate and fees in SAR' using errcode='22023';
    end if;
    if abs(p_rate-approved_rate)>approved_rate*item.fx_rate_tol/100 or p_fee>item.fx_estimated_fee+item.fx_fee_tol then
      raise exception 'The rate or fees exceed the approved tolerance' using errcode='22023';
    end if;
    debit_sar:=round(draft.amount*p_rate,2)+p_fee;
    if debit_sar<=p_fee or debit_sar>=1000000000000 then raise exception 'The executed amount is outside the supported range' using errcode='22023'; end if;
  end if;

  perform 1 from pras_private.treasury_accounts where id=item.treasury_account_id and company_id=p_company and status='active'
    and account_type=case draft.payment_method when 'cash' then 'cash' else 'bank' end
    and reserved_sar>=item.covered_liquidity_sar and balance_sar+pras_private.payment_overdraft_limit(id,p_executed_on)-minimum_sar-reserved_sar+item.covered_liquidity_sar>=debit_sar
    for update;
  if not found then raise exception 'Full liquidity from the approved funding account is required' using errcode='22023'; end if;
  if item.native_request then
    if not pras_private.native_payment_role(draft,'bank',array['proof']) then
      raise exception 'Bank proof permission is required for the charge department' using errcode='42501';
    end if;
    select b.period into budget_period from pras_private.department_payment_budget_allocations a
    join pras_private.department_payment_budgets b on b.id=a.budget_id
    where a.request_id=p_id and a.state='reserved' and a.amount_sar=v_approved_sar
      and b.company_id=p_company and b.department_id=draft.charged_department_id
      and b.project_id is not distinct from draft.project_id and b.kind='operating' for update of a,b;
  else
    select period into budget_period from pras_private.payment_monthly_limits where id=item.budget_id and reserved_sar>=v_approved_sar
      and spent_sar+reserved_sar-v_approved_sar+debit_sar<=limit_sar for update;
  end if;
  if not found then raise exception 'The available budget does not cover the actual SAR debit' using errcode='22023'; end if;
  perform pras_private.require_open_fiscal_date(p_company,budget_period);
  perform pras_private.require_open_fiscal_date(p_company,p_executed_on);
  if debit_sar>v_approved_sar then
    perform pras_private.require_approval_amount(p_company,item.finance_by,debit_sar);
    perform pras_private.require_approval_amount(p_company,item.funding_selected_by,debit_sar);
    perform pras_private.require_approval_amount(p_company,item.executive_first_by,debit_sar);
    perform pras_private.require_approval_amount(p_company,item.executive_second_by,debit_sar);
  end if;
  if p_check then return; end if;
  update pras_private.treasury_accounts set balance_sar=balance_sar-debit_sar,reserved_sar=reserved_sar-item.covered_liquidity_sar
    where id=item.treasury_account_id;
  if item.native_request then
    update pras_private.department_payment_budget_allocations set amount_sar=debit_sar,state='posted'
    where request_id=p_id and state='reserved';
    if not found then raise exception 'Native reservation unavailable for posting' using errcode='P0001'; end if;
  else
    update pras_private.payment_monthly_limits set reserved_sar=reserved_sar-v_approved_sar,spent_sar=spent_sar+debit_sar where id=item.budget_id;
  end if;
  insert into pras_private.payment_executions(draft_id,account_id,executed_on,amount_sar,payment_reference,proof_name,proof_mime,proof_bytes,recorded_by,actual_fx_rate,actual_fx_fee)
  values(p_id,item.treasury_account_id,p_executed_on,debit_sar,pay_ref,proof_name,p_proof_mime,proof,auth.uid(),p_rate,p_fee);
  update pras_private.payment_request_submissions set status='paid',reserved_sar=0,covered_liquidity_sar=debit_sar where draft_id=p_id;
  update pras_private.payment_drafts set version=version+1,updated_at=clock_timestamp() where id=p_id;
  insert into pras_private.payment_request_events(draft_id,event,actor_id,budget_id,amount_sar)
  values(p_id,'payment_recorded',auth.uid(),item.budget_id,debit_sar);
exception when unique_violation then
  raise exception 'This bank or cash receipt reference is already recorded for the account' using errcode='23505';
end;
$function$;

CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pras_bank_posting_action_queue(p_company uuid, p_page integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare allow_legacy boolean;
begin
  allow_legacy:=pras_private.bank_queue_legacy_permission(p_company,'accounting','accounting',array['post']);
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.report_date desc,q.id) from (
    select (select dep.name from pras_private.departments dep where dep.id=d.charged_department_id) as department,d.project_name as project,d.id,s.reference,b.name as beneficiary,t.label as funding_account,e.amount_sar::text,
      e.payment_reference,e.executed_on as report_date,coalesce(a.status,'review') as stage,
      coalesce(a.version,0) as review_version,a.note
    from pras_private.payment_drafts d
    join pras_private.payment_request_submissions s on s.draft_id=d.id
    join pras_private.payment_executions e on e.draft_id=d.id
    join pras_private.treasury_accounts t on t.id=e.account_id
    left join pras_private.beneficiaries b on b.id=d.beneficiary_id
    left join pras_private.bank_accounting_review a on a.draft_id=d.id
    where d.payment_method='bank_transfer' and s.status='paid' and d.deleted_at is null
      and ((s.native_request and pras_private.native_payment_role(d,'accounting',array['post']))
        or (not s.native_request and allow_legacy)) and pras_private.functional_draft_allowed(d.id)
      and s.company_id=p_company and (d.created_by<>auth.uid() or (d.third_party_original_id is null and workspace_org_private.finance_solo_allowed(d.native_company_id,auth.uid())))
      and coalesce(a.status,'review')='review'
    order by e.executed_on desc,d.id limit 26 offset p_page*25
  ) q),'[]'::jsonb);
end;
$function$;

CREATE OR REPLACE FUNCTION pras_private.payment_document_access(p_draft uuid)
 RETURNS text
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  select case
    when not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then null
    when d.deleted_at is not null then null
    when d.native_company_id is not null then
      case when d.created_by=auth.uid() and (s.status is null or s.status in ('returned','withdrawn'))
        and (pras_private.may_file_department_payment(d.native_company_id,d.origin_department_id,
               d.charged_department_id,d.project_id,'edit')
          or (d.version=1 and s.draft_id is null and pras_private.may_file_department_payment(d.native_company_id,
               d.origin_department_id,d.charged_department_id,d.project_id,'add')))
        then 'edit'
        when s.status='pending_manager' and ((s.manager_id=auth.uid() and exists(select from pras_private.native_payment_manager_candidates(d) x where x=auth.uid())) or ((d.third_party_original_id is null and workspace_org_private.finance_solo_allowed(d.native_company_id,auth.uid())) and pras_private.native_payment_role(d,case when d.project_id is null then 'manager' else 'project' end,array['review']))) then 'view'
        when d.created_by=auth.uid() and (
          pras_private.may_file_department_payment(d.native_company_id,d.origin_department_id,d.charged_department_id,d.project_id,'add')
          or pras_private.may_file_department_payment(d.native_company_id,d.origin_department_id,d.charged_department_id,d.project_id,'edit'))
          then 'view'
        when s.status in ('pending_finance','pending_treasury','approved','paid')
          and pras_private.native_payment_role(d,'finance',array['approve']) then 'view'
        when s.status in ('pending_treasury','approved','paid') and s.bank_operator_id=auth.uid()
          and pras_private.native_payment_role(d,'bank',array['upload','proof']) and not exists(select from pras_private.beneficiary_bank_accounts ba where ba.id=d.bank_account_id and ba.registration_proof_pending) then 'view'
        when s.status='paid' and pras_private.native_payment_role(d,'accounting',array['post']) then 'view'
      end
    when s.status='pending_manager' and s.manager_id=auth.uid() then 'view'
    when not pras_private.functional_draft_allowed(d.id) then null
    when d.created_by=auth.uid() and (pras_private.admin_state()='ready' or pras_private.requester_center(d.cost_center_id))
      then case when (s.status is null or s.status in ('returned','withdrawn'))
        and (pras_private.functional_draft_allowed(d.id,'create','edit')
          or (d.version=1 and s.draft_id is null and pras_private.functional_draft_allowed(d.id,'create','new'))) then 'edit' else 'view' end
    when s.status is not null and exists (
      select 1 from pras_private.beneficiary_review_roles r where r.company_id=s.company_id and r.user_id=auth.uid() and (
        r.role_code='finance'
        or (r.role_code='accounting' and s.status='paid')
        or (r.role_code='treasury' and s.status in ('pending_treasury','pending_executive','pending_executive_second','approved','paid') and not exists(select from pras_private.beneficiary_bank_accounts ba where ba.id=d.bank_account_id and ba.registration_proof_pending))
        or (s.executive_approval_required and r.role_code='executive_first'
          and s.status in ('pending_executive','pending_executive_second','approved','paid'))
        or (s.executive_approval_required and r.role_code='executive_second'
          and s.status in ('pending_executive_second','approved','paid'))
      )
    ) then 'view'
    when d.created_by<>auth.uid() and not pras_private.payment_backup_submitter(d.id)
      and s.company_id=(select cc.company_id from pras_private.cost_centers cc where cc.id=d.cost_center_id)
      and pras_private.payment_backup_company(s.company_id) and case s.status
        when 'pending_finance' then true
        when 'pending_treasury' then s.treasury_account_id is null
          or not coalesce(auth.uid() in (s.finance_by,s.funding_selected_by),false)
        when 'approved' then pras_private.payment_execution_actor(auth.uid(),d.created_by,s)
        when 'pending_executive' then pras_private.payment_executive_independent(auth.uid(),d.created_by,s)
        when 'pending_executive_second' then pras_private.payment_executive_independent(auth.uid(),d.created_by,s)
        else false end then 'view'
  end
  from pras_private.payment_drafts d left join pras_private.payment_request_submissions s on s.draft_id=d.id where d.id=p_draft;
$function$;

CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pras_return_treasury_payment(p_company uuid, p_id uuid, p_version integer, p_reason text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  draft pras_private.payment_drafts%rowtype;
  item pras_private.payment_request_submissions%rowtype;
  reason text:=btrim(coalesce(p_reason,''));
begin
  perform pras_private.treasury_require_role(p_company,'treasury',true);
  if length(reason) not between 1 and 1000 then raise exception 'Explain why this payment is being returned' using errcode='22023'; end if;
  select d.* into draft from pras_private.payment_drafts d join pras_private.payment_request_submissions s
    on s.draft_id=d.id and s.company_id=p_company where d.id=p_id for update of d;
  if not found then raise exception 'This request is unavailable in the company' using errcode='42501'; end if;
  select * into item from pras_private.payment_request_submissions where draft_id=p_id;
  if item.status is distinct from 'pending_treasury' or draft.version is distinct from p_version then
    raise exception 'This request changed. Refresh the Treasury queue.' using errcode='P0001';
  end if;
  if (auth.uid() in (draft.created_by,item.finance_by,item.funding_selected_by) or pras_private.payment_backup_submitter(p_id)) and not (draft.third_party_original_id is null and workspace_org_private.finance_solo_allowed(draft.native_company_id,auth.uid())) then
    raise exception 'An independent Treasury reviewer is required' using errcode='42501';
  end if;
  update pras_private.payment_request_submissions set status='pending_finance',treasury_account_id=null,
    funding_selected_by=null,review_note=reason where draft_id=p_id;
  update pras_private.payment_drafts set version=version+1,updated_at=clock_timestamp() where id=p_id;
  insert into pras_private.payment_request_events(draft_id,event,actor_id,budget_id,amount_sar,note)
  values(p_id,'treasury_returned',auth.uid(),item.budget_id,item.reserved_sar,reason);
end;
$function$;

CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pras_return_bank_to_creator(p_company uuid, p_id uuid, p_version integer, p_stage text, p_note text, p_unpaid boolean)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  d pras_private.payment_drafts%rowtype;
  s pras_private.payment_request_submissions%rowtype;
  note text:=btrim(coalesce(p_note,''));
begin
  if p_stage is null or p_stage not in ('allocation','prepare','authorize','execute') or p_unpaid is distinct from true
    or length(note) not between 1 and 1000 then
    raise exception 'Enter a reason and confirm that the bank payment has not been made and no submission can still execute' using errcode='22023';
  end if;
  perform pras_private.require_bank_request_role(p_company,p_id,
    case when p_stage='authorize' then 'finance' else 'treasury' end,
    case when p_stage='authorize' then 'finance' else 'bank' end,
    case when p_stage='authorize' then array['approve'] when p_stage='execute' then array['proof'] else array['upload'] end,true);
  select * into d from pras_private.payment_drafts where id=p_id and deleted_at is null for update;
  select * into s from pras_private.payment_request_submissions where draft_id=p_id and company_id=p_company for update;
  if not found or d.payment_method is distinct from 'bank_transfer' or (d.created_by=auth.uid() and not (d.third_party_original_id is null and workspace_org_private.finance_solo_allowed(d.native_company_id,auth.uid())))
    or not pras_private.functional_draft_allowed(p_id) or pras_private.payment_backup_submitter(p_id)
    or (p_stage in ('prepare','execute') and not pras_private.payment_execution_actor(auth.uid(),d.created_by,s))
    or (p_stage='allocation' and (coalesce(auth.uid() in (s.finance_by,s.funding_selected_by),false)
      or not pras_private.functional_draft_allowed(p_id,'review','edit')))
    or (p_stage='authorize' and auth.uid()=s.treasury_handoff_by and not (d.third_party_original_id is null and workspace_org_private.finance_solo_allowed(d.native_company_id,auth.uid()))) then
    raise exception 'An independent assigned reviewer is required' using errcode='42501';
  end if;
  if d.version is distinct from p_version or s.status<>(case when p_stage='allocation' then 'pending_treasury' else 'approved' end)
    or p_stage='prepare' and s.treasury_handoff_at is not null
    or p_stage='authorize' and (s.treasury_handoff_at is null or s.bank_confirmed_at is not null)
    or p_stage='execute' and s.bank_confirmed_at is null
    or exists(select 1 from pras_private.payment_executions where draft_id=p_id) then
    raise exception 'This request no longer awaits the selected stage' using errcode='P0001';
  end if;
  if s.native_request then
    update pras_private.department_payment_budget_allocations set state='released'
      where request_id=p_id and state='reserved' and amount_sar=s.reserved_sar;
  else
    update pras_private.payment_monthly_limits set reserved_sar=reserved_sar-s.reserved_sar
      where id=s.budget_id and reserved_sar>=s.reserved_sar;
  end if;
  if not found then raise exception 'Budget reservation is inconsistent' using errcode='P0001'; end if;
  if p_stage<>'allocation' then
    update pras_private.treasury_accounts set reserved_sar=reserved_sar-s.covered_liquidity_sar
      where id=s.treasury_account_id and company_id=p_company and reserved_sar>=s.covered_liquidity_sar;
    if not found then raise exception 'Treasury reservation is inconsistent' using errcode='P0001'; end if;
  end if;
  update pras_private.payment_request_submissions set status='returned',reserved_sar=0,treasury_account_id=null,
    funding_selected_by=null,treasury_by=null,movement_type=null,covered_liquidity_sar=null,finance_by=null,
    executive_first_by=null,executive_second_by=null,scheduled_payment_on=null,manager_approved_at=null,
    treasury_handoff_reference=null,treasury_handoff_by=null,treasury_handoff_at=null,bank_confirmed_by=null,
    bank_confirmed_at=null,bank_operation=null,bank_beneficiary_name=null,review_note=note where draft_id=p_id;
  update pras_private.payment_drafts set version=version+1,updated_at=clock_timestamp() where id=p_id;
  insert into pras_private.payment_request_events(draft_id,event,actor_id,budget_id,amount_sar,note)
    values(p_id,'bank_returned_to_creator',auth.uid(),s.budget_id,s.reserved_sar,note);
end;
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_native_bank_nonpayment_outcome(p_company uuid, p_id uuid, p_version integer, p_outcome text, p_reason text, p_unpaid boolean)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare d pras_private.payment_drafts%rowtype; s pras_private.payment_request_submissions%rowtype;
 reason text:=btrim(coalesce(p_reason,''));
begin
 perform budget_v2.require_operations_identity();
 if p_outcome is null or p_outcome not in ('rejected','returned') or p_unpaid is distinct from true
  or length(reason) not between 1 and 1000 then
   raise exception 'Confirm that the payment did not and cannot execute at the bank, and supply a reason' using errcode='22023';
 end if;
 select * into d from pras_private.payment_drafts where id=p_id and deleted_at is null for update;
 select * into s from pras_private.payment_request_submissions where draft_id=p_id and company_id=p_company for update;
 if not found or d.native_company_id is distinct from p_company or not s.native_request
   or not s.single_external_bank_executive or (auth.uid() is distinct from s.bank_operator_id and not (d.third_party_original_id is null and workspace_org_private.finance_solo_allowed(d.native_company_id,auth.uid())))
   or not coalesce(pras_private.native_payment_role(d,'bank',array['proof']),false)
   or not coalesce(pras_private.payment_execution_actor(auth.uid(),d.created_by,s),false) then
   raise exception 'Assigned independent Bank Officer required' using errcode='42501';
 end if;
 if s.status<>'approved' or s.bank_confirmed_at is null or d.version is distinct from p_version
   or pras_private.portal_final_review_state(s) not in ('approve','not_required') then
    raise exception 'Refresh the request or complete Final Approval in PRAS' using errcode='P0001';
 end if;
 perform workspace_operations_impl.budget_v2_pras_return_bank_to_creator(p_company,p_id,p_version,'execute',reason,true);
 insert into pras_private.bank_final_review_events(draft_id,bank_confirmed_at,action,actor_id,reason)
  values(p_id,s.bank_confirmed_at,'bank_'||p_outcome,auth.uid(),reason);
end; $function$;

CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pras_bank_sent_queue(p_company uuid, p_page integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare allow_legacy boolean;
begin
  allow_legacy:=pras_private.bank_queue_legacy_permission(p_company,'treasury','bank',array['upload','proof']);
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.treasury_handoff_at desc,q.id) from (
    select d.id,s.reference,d.purpose,b.name as beneficiary,s.treasury_handoff_reference,s.treasury_handoff_at,
      coalesce(s.fx_total_sar,d.amount)::text as amount_sar
    from pras_private.payment_request_submissions s join pras_private.payment_drafts d on d.id=s.draft_id
    left join pras_private.beneficiaries b on b.id=d.beneficiary_id
    where s.company_id=p_company and ((s.native_request and pras_private.native_payment_role(d,'bank',array['upload','proof']))
      or (not s.native_request and allow_legacy)) and d.payment_method='bank_transfer' and s.status='approved'
      and (s.treasury_handoff_by=auth.uid() or (d.third_party_original_id is null and workspace_org_private.finance_solo_allowed(d.native_company_id,auth.uid()))) and s.bank_confirmed_at is null
    order by s.treasury_handoff_at desc,d.id limit 26 offset p_page*25
  )q),'[]'::jsonb);
end;
$function$;


-- Section: 05-pras-treasury.sql
-- Preserve every original self-decision constraint except an explicitly stamped, verified
-- Finance operator on an exact company record. The marker cannot be set by a normal caller.
create function pras_private.stamp_solo_treasury_decision()
returns trigger language plpgsql set search_path='' as $$
declare company uuid; actor uuid:=auth.uid();
begin
 if tg_table_name='fx_rate_quotes' then company:=new.company_id;
 else select a.company_id into company from pras_private.treasury_accounts a where a.id=new.account_id;end if;
 if tg_op='UPDATE' and new.submitted_by is not distinct from old.submitted_by
   and new.decided_by is not distinct from old.decided_by then
   new.solo_finance_actor:=old.solo_finance_actor;
 elsif new.decided_by is not null and new.decided_by=new.submitted_by then
   if not workspace_org_private.finance_solo_allowed(company,actor) or actor is distinct from new.decided_by then
     raise exception 'Independent decision required' using errcode='42501';end if;
   new.solo_finance_actor:=actor;
 else new.solo_finance_actor:=null;end if;
 return new;
end $$;
revoke all on function pras_private.stamp_solo_treasury_decision() from public,anon,authenticated;

alter table pras_private.treasury_receipts add column solo_finance_actor uuid;
alter table pras_private.treasury_receipts drop constraint treasury_receipts_check;
alter table pras_private.treasury_receipts add constraint treasury_receipts_check check(decided_by is null or decided_by<>submitted_by or (solo_finance_actor is not null and decided_by=solo_finance_actor));
create trigger pras_stamp_solo_decision before insert or update on pras_private.treasury_receipts for each row execute function pras_private.stamp_solo_treasury_decision();

alter table pras_private.fx_rate_quotes add column solo_finance_actor uuid;
alter table pras_private.fx_rate_quotes drop constraint fx_rate_quotes_check;
alter table pras_private.fx_rate_quotes add constraint fx_rate_quotes_check check(decided_by is null or decided_by<>submitted_by or (solo_finance_actor is not null and decided_by=solo_finance_actor));
create trigger pras_stamp_solo_decision before insert or update on pras_private.fx_rate_quotes for each row execute function pras_private.stamp_solo_treasury_decision();

alter table pras_private.treasury_overdraft_facilities add column solo_finance_actor uuid;
alter table pras_private.treasury_overdraft_facilities drop constraint treasury_overdraft_facilities_check1;
alter table pras_private.treasury_overdraft_facilities add constraint treasury_overdraft_facilities_check1 check(decided_by is null or decided_by<>submitted_by or (solo_finance_actor is not null and decided_by=solo_finance_actor));
create trigger pras_stamp_solo_decision before insert or update on pras_private.treasury_overdraft_facilities for each row execute function pras_private.stamp_solo_treasury_decision();

CREATE OR REPLACE FUNCTION pras_private.treasury_require_role(p_company uuid, p_role text, p_fresh boolean)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok()
    or (p_fresh and not pras_private.recent_review_totp()) then
    raise exception 'A verified PRAS session is required. Confirm your authenticator when taking action.' using errcode='42501';
  end if;
  perform 1 from pras_private.beneficiary_review_roles where company_id=p_company and user_id=auth.uid() and role_code=p_role;
  if not found and not pras_private.payment_backup_role(p_company,p_role,null) and not (p_role in ('finance','treasury','accounting') and workspace_org_private.finance_solo_allowed(p_company,auth.uid())) then raise exception 'This action requires the assigned role for this company' using errcode='42501'; end if;
end;
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_central_decide_opening(p_company uuid, p_id uuid, p_approve boolean, p_note text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare note text:=btrim(coalesce(p_note,''));
begin
 perform budget_v2.require_operations_identity();
 if not pras_private.central_opening_role(p_company,'finance',true) then
   raise exception 'Sign in as a verified Finance Manager with Final Approval for this company' using errcode='42501';
 end if;
 if p_approve and exists(select 1 from pras_private.treasury_accounts where id=p_id and company_id=p_company and status='pending_finance' and (opening_on is null or account_type='bank' and (bank_name is null or account_number is null))) then raise exception 'Opening Balance Date or bank identity is missing. Return to submitter to complete the actual details.' using errcode='22023'; end if;
 if p_approve then perform pras_private.require_open_fiscal_date(p_company,(select opening_on from pras_private.treasury_accounts where id=p_id and company_id=p_company)); end if;
 if p_approve is null or length(note)>1000 or (not p_approve and note='') then
  raise exception 'Enter a return reason, or approve the opening balance' using errcode='22023';
 end if;
 update pras_private.treasury_accounts set status=case when p_approve then 'active' else 'returned' end,
  balance_sar=case when p_approve then opening_sar else 0 end, finance_by=auth.uid(),decision_note=nullif(note,'')
 where id=p_id and company_id=p_company and status='pending_finance' and (created_by<>auth.uid() or workspace_org_private.finance_solo_allowed(p_company,auth.uid())) and (not p_approve or opening_on is not null);
 if not found then raise exception 'An independent Finance Manager must review a pending account for this company' using errcode='42501'; end if;
 insert into pras_private.treasury_account_events(account_id,event,actor_id,note)
 values(p_id,case when p_approve then 'approved' else 'returned' end,auth.uid(),nullif(note,''));
end; $function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_central_reject_opening(p_company uuid, p_id uuid, p_note text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare a pras_private.treasury_accounts%rowtype;
begin
 perform budget_v2.require_operations_identity();
 if not pras_private.central_opening_role(p_company,'finance',true) then raise exception 'Independent Finance Manager required' using errcode='42501'; end if;
 if length(btrim(coalesce(p_note,''))) not between 1 and 1000 then raise exception 'Enter rejection reason' using errcode='22023'; end if;
 update pras_private.treasury_accounts set status='rejected',finance_by=auth.uid(),decision_note=btrim(p_note)
 where id=p_id and company_id=p_company and status='pending_finance' and (created_by<>auth.uid() or workspace_org_private.finance_solo_allowed(p_company,auth.uid()))
 returning * into a;
 if not found then raise exception 'Pending opening balance is not available for independent rejection' using errcode='42501'; end if;
 insert into pras_private.treasury_account_events(account_id,event,actor_id,note) values (a.id,'rejected',auth.uid(),jsonb_build_object('reason',btrim(p_note),'opening_on',a.opening_on,'opening_sar',a.opening_sar,'minimum_sar',a.minimum_sar,'evidence',a.evidence_reference)::text);
end; $function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_central_opening_worklist()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 perform budget_v2.require_operations_identity();
 return coalesce((select jsonb_agg(jsonb_build_object('id',c.id,'name',c.name,
   'can_submit',access.cash_submit or access.bank_submit,'can_approve',access.approve,'accounts',coalesce((
     select jsonb_agg(jsonb_build_object('id',a.id,'label',a.label,'type',a.account_type,'status',a.status,'opening_on',a.opening_on,'bank_name',a.bank_name,'account_number',a.account_number,
       'opening_sar',case when (a.status='pending_finance' and access.approve or a.status='returned' and a.created_by=auth.uid()) then a.opening_sar::text end,
       'minimum_sar',case when (a.status='pending_finance' and access.approve or a.status='returned' and a.created_by=auth.uid()) then a.minimum_sar::text end,
       'evidence',case when (a.status='pending_finance' and access.approve or a.status='returned' and a.created_by=auth.uid()) then a.evidence_reference end,
       'can_submit',(case a.account_type when 'bank' then access.bank_submit when 'cash' then access.cash_submit else false end) and (a.status in ('defined','rejected') or (a.status='returned' and a.created_by=auth.uid())),
       'return_reason',case when a.status='returned' and a.created_by=auth.uid() and (case a.account_type when 'bank' then access.bank_submit when 'cash' then access.cash_submit else false end) then a.decision_note end,
       'can_decide',access.approve and a.status='pending_finance' and (a.created_by<>auth.uid() or workspace_org_private.finance_solo_allowed(a.company_id,auth.uid()))) order by a.account_type,a.label,a.id)
     from pras_private.treasury_accounts a where a.company_id=c.id and
        (((case a.account_type when 'bank' then access.bank_submit when 'cash' then access.cash_submit else false end) and (a.status in ('defined','rejected') or (a.status='returned' and a.created_by=auth.uid()))) or (access.approve and a.status='pending_finance'))
   ),'[]'::jsonb)) order by c.name,c.id)
 from pras_private.companies c
 cross join lateral (select pras_private.central_opening_role(c.id,'treasury',false) cash_submit,
   pras_private.central_opening_role(c.id,'bank',false) bank_submit,
   pras_private.central_opening_role(c.id,'finance',false) approve) access
 where access.cash_submit or access.bank_submit or access.approve),'[]'::jsonb);
end; $function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_balance_adjustment_decide(p_id uuid, p_company uuid, p_approve boolean, p_note text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare a pras_private.treasury_accounts%rowtype; r pras_private.balance_adjustments%rowtype; today date:=(now() at time zone 'Asia/Riyadh')::date;
begin
 perform pras_private.cash_funding_verified(true);
 if p_approve is null or not pras_private.central_opening_role(p_company,'finance',true) then raise exception 'Independent Finance Manager approval required' using errcode='42501'; end if;
 if length(btrim(coalesce(p_note,'')))>1000 or (not p_approve and length(btrim(coalesce(p_note,'')))=0) then raise exception 'Enter a return reason' using errcode='22023'; end if;
 select * into r from pras_private.balance_adjustments where id=p_id and company_id=p_company for update;
 if not found or (r.submitted_by=auth.uid() and not workspace_org_private.finance_solo_allowed(p_company,auth.uid())) or r.status<>'pending_finance' then raise exception 'An independent Finance Manager must review this pending adjustment' using errcode='42501'; end if;
 if not p_approve then
  update pras_private.balance_adjustments set status='returned',decided_by=auth.uid(),decided_at=now(),decision_note=btrim(p_note) where id=p_id;
  return;
 end if;
 if not exists(select 1 from pras_private.balance_adjustment_evidence where adjustment_id=r.id) then raise exception 'Supporting document missing. Return the adjustment for attachment.' using errcode='22023';end if;
 perform pras_private.lock_fiscal_company(p_company);
 if r.adjustment_on is null then raise exception 'Return this legacy adjustment and resubmit with Adjustment Date' using errcode='22023';end if;
 if exists(select 1 from pras_private.approver_limits l where l.company_id=p_company and l.user_id=auth.uid() and l.limit_sar is not null and abs(r.delta_sar)>l.limit_sar) then raise exception 'Adjustment exceeds your approval limit' using errcode='22023'; end if;
 select * into a from pras_private.treasury_accounts where id=r.account_id and company_id=p_company and status='active' for update;
 if not found then raise exception 'Active account required' using errcode='22023';end if;
 perform pras_private.require_adjustment_date(p_company,a.opening_on,r.adjustment_on);
 if pras_private.adjustment_balance_at(p_company,a.id,r.adjustment_on)<>r.balance_before then raise exception 'Balance changed since submission. Return for reconciliation.' using errcode='40001'; end if;
 if a.account_type='cash' and a.balance_sar+r.delta_sar<0 then raise exception 'Adjustment would make the current cash box negative' using errcode='22023';end if;
 update pras_private.treasury_accounts set balance_sar=balance_sar+r.delta_sar where id=a.id;
 insert into pras_private.treasury_account_events(account_id,event,actor_id,note)
 values(a.id,'balance_adjustment',auth.uid(),'Adjustment '||r.id::text||' · '||r.evidence_reference);
 update pras_private.balance_adjustments set status='accounting_queue',decided_by=auth.uid(),decided_at=now(),decision_note=nullif(btrim(coalesce(p_note,'')),''),approved_at=now() where id=r.id;
end; $function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_balance_adjustment_post(p_id uuid, p_company uuid, p_reference text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 perform pras_private.cash_funding_verified(true);
 if not pras_private.cash_funding_actor_role(auth.uid(),p_company,'accounting') then raise exception 'Accountant required' using errcode='42501'; end if;
 if length(btrim(coalesce(p_reference,''))) not between 1 and 150 then raise exception 'External accounting reference required' using errcode='22023'; end if;
 update pras_private.balance_adjustments set status='posted',posted_by=auth.uid(),posted_at=now(),accounting_reference=btrim(p_reference)
 where id=p_id and company_id=p_company and status='accounting_queue' and (decided_by<>auth.uid() or workspace_org_private.finance_solo_allowed(p_company,auth.uid()));
 if not found then raise exception 'Approved movement awaiting independent Accounting is required' using errcode='42501'; end if;
end; $function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_balance_adjustment_workspace()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 perform pras_private.cash_funding_verified(false);
 return coalesce((select jsonb_agg(jsonb_build_object('id',c.id,'name',c.name,
 'can_bank',access.bank,'can_cash',access.cash,'can_finance',access.finance,'can_accounting',access.accounting,
 'accounts',coalesce((select jsonb_agg(jsonb_build_object('id',a.id,'label',a.label,'type',a.account_type,'balance',a.balance_sar::text,'opening_on',a.opening_on)
 order by a.account_type,a.label) from pras_private.treasury_accounts a where a.company_id=c.id and a.status='active'
 and access.cash),'[]'::jsonb),
 'rows',coalesce((select jsonb_agg(to_jsonb(r) order by r.created_at desc,r.id) from (
   select a.id,t.label,a.balance_before::text,a.target_sar::text,a.delta_sar::text,a.adjustment_on,a.evidence_on,a.evidence_reference,
    a.reason,a.status,a.created_at,a.decision_note,a.approved_at,a.accounting_reference,(select count(*) from pras_private.balance_adjustment_evidence e where e.adjustment_id=a.id) as attachment_count,
    access.finance and a.status='pending_finance' and (a.submitted_by<>auth.uid() or workspace_org_private.finance_solo_allowed(a.company_id,auth.uid())) as can_decide,
    access.accounting and a.status='accounting_queue' and (a.decided_by<>auth.uid() or workspace_org_private.finance_solo_allowed(a.company_id,auth.uid())) as can_post
   from pras_private.balance_adjustments a join pras_private.treasury_accounts t on t.id=a.account_id
   where a.company_id=c.id and (access.finance or a.submitted_by=auth.uid() or access.accounting and a.status in ('accounting_queue','posted'))
   order by a.created_at desc,a.id limit 150
 )r),'[]'::jsonb)) order by c.name,c.id)
 from pras_private.companies c cross join lateral (
 select false bank,
 pras_private.central_opening_role(c.id,'treasury',false) cash,
 pras_private.central_opening_role(c.id,'finance',false) finance,
 pras_private.cash_funding_actor_role(auth.uid(),c.id,'accounting') accounting
 ) access where access.bank or access.cash or access.finance or access.accounting),'[]'::jsonb);
end; $function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_native_interbank_action(p_company uuid, p_id uuid, p_action text, p_reference text, p_executed_on date DEFAULT NULL::date, p_approval_evidence text DEFAULT NULL::text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare t pras_private.native_interbank; actor uuid:=auth.uid();
 ref text:=nullif(btrim(p_reference),''); proof text:=nullif(btrim(p_approval_evidence),''); permitted boolean;
begin
 select * into t from pras_private.native_interbank where id=p_id and company_id=p_company for update;
 if not found then raise exception 'Transfer unavailable' using errcode='42501'; end if;
 if p_action='confirm_execution' and t.state in('accounting','posted') and t.reviewer_by=actor
   and t.execution_reference=ref and t.executed_on=p_executed_on and t.approval_evidence=proof
   and pras_private.native_interbank_role(p_company,'treasury','add') then return; end if;
 if p_action='post' and t.state='posted' and t.accounting_by=actor and t.posting_reference=ref
   and pras_private.native_interbank_role(p_company,'accounting','post') then return; end if;
 permitted:=case t.state when 'finance' then pras_private.native_interbank_role(p_company,'finance','approve')
   when 'final' then pras_private.native_interbank_role(p_company,'final','approve')
   when 'treasury' then pras_private.native_interbank_role(p_company,'treasury','add')
   when 'accounting' then pras_private.native_interbank_role(p_company,'accounting','post') else false end;
 if not coalesce(permitted,false) or (actor in(t.bank_by,coalesce(t.finance_by,t.bank_by),coalesce(t.final_by,t.bank_by),coalesce(t.reviewer_by,t.bank_by)) and not workspace_org_private.finance_solo_allowed(p_company,actor)) then
   raise exception 'Independent authorized operator required' using errcode='42501';
 end if;
 if ((p_action='return' and t.state in('finance','final')) or
     (p_action='confirmed_not_executed' and t.state='treasury')) and length(ref) between 1 and 500 then
   update pras_private.treasury_accounts set reserved_sar=reserved_sar-t.amount_sar where id=t.source_id and reserved_sar>=t.amount_sar;
   if not found then raise exception 'Transfer reservation is missing'; end if;
   update pras_private.native_interbank set state='returned',return_reason=ref where id=p_id;
 elsif p_action='approve' and t.state='finance' then
   perform pras_private.require_approval_amount(p_company,actor,t.amount_sar);
   update pras_private.native_interbank set state=case when route='portal' then 'final' else 'treasury' end,
     finance_by=actor,approved_at=clock_timestamp() where id=p_id;
 elsif p_action='approve' and t.state='final' then
   perform pras_private.require_approval_amount(p_company,actor,t.amount_sar);
   update pras_private.native_interbank set state='treasury',final_by=actor,approved_at=clock_timestamp() where id=p_id;
 elsif p_action='confirm_execution' and t.state='treasury' then
   if coalesce(length(ref),0) not between 1 and 120 or coalesce(length(proof),0) not between 1 and 500
     or (t.route='external' and lower(ref)=lower(proof)) or p_executed_on is null
     or p_executed_on not between (t.approved_at at time zone 'Asia/Riyadh')::date and (now() at time zone 'Asia/Riyadh')::date then
      raise exception 'Record valid independent approval evidence, execution date and bank reference' using errcode='22023'; end if;
   perform pras_private.require_open_fiscal_date(p_company,p_executed_on);
   perform 1 from pras_private.treasury_accounts where id in(t.source_id,t.destination_id) and company_id=p_company order by id for update;
   update pras_private.treasury_accounts set balance_sar=balance_sar-t.amount_sar,reserved_sar=reserved_sar-t.amount_sar
    where id=t.source_id and company_id=p_company and status='active' and account_type='bank' and reserved_sar>=t.amount_sar
    and balance_sar-minimum_sar>=reserved_sar;
   if not found then raise exception 'Source liquidity or transfer reservation unavailable' using errcode='22023'; end if;
   update pras_private.treasury_accounts set balance_sar=balance_sar+t.amount_sar
    where id=t.destination_id and company_id=p_company and status='active' and account_type='bank';
   if not found then raise exception 'Destination account unavailable' using errcode='22023'; end if;
   insert into pras_private.treasury_transfers(id,company_id,source_id,destination_id,amount_sar,purpose,created_by,status,
     finance_by,first_by,approved_at,executed_on,execution_reference)
   values(t.id,p_company,t.source_id,t.destination_id,t.amount_sar,t.purpose,t.bank_by,'executed',t.finance_by,t.final_by,t.approved_at,p_executed_on,ref);
   insert into pras_private.treasury_transfer_events(transfer_id,stage,action,actor) values(t.id,'approved','execute',actor);
   update pras_private.native_interbank set state='accounting',reviewer_by=actor,execution_reference=ref,
     executed_on=p_executed_on,approval_evidence=proof where id=p_id;
 elsif p_action='post' and t.state='accounting' and length(ref) between 1 and 120 then
   update pras_private.native_interbank set state='posted',accounting_by=actor,posting_reference=ref where id=p_id;
 else raise exception 'Action is not valid in this stage' using errcode='22023'; end if;
 insert into pras_private.native_interbank_events values(p_id,t.state,p_action,actor,clock_timestamp(),ref);
end $function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_native_interbank_queue(p_company uuid, p_page integer DEFAULT 0)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare bank boolean:=pras_private.native_interbank_role(p_company,'bank','upload');
 finance boolean:=pras_private.native_interbank_role(p_company,'finance','approve');
 final boolean:=pras_private.native_interbank_role(p_company,'final','approve');
 treasury boolean:=pras_private.native_interbank_role(p_company,'treasury','add');
 accounting boolean:=pras_private.native_interbank_role(p_company,'accounting','post');
begin
 if not coalesce(bank or finance or final or treasury or accounting,false) then raise exception 'Inter-bank queue unavailable' using errcode='42501'; end if;
 if p_page is null or p_page not between 0 and 10000 then raise exception 'Invalid page' using errcode='22023'; end if;
 return coalesce((select jsonb_agg(to_jsonb(q) order by q.created_at desc,q.id desc) from (
   select t.id,t.created_at,t.state,t.route,t.amount_sar::text,t.purpose,s.label source,d.label destination,
   t.approval_evidence,t.execution_reference,t.executed_on,t.posting_reference,t.return_reason,
   case when auth.uid() in(t.bank_by,coalesce(t.finance_by,t.bank_by),coalesce(t.final_by,t.bank_by),coalesce(t.reviewer_by,t.bank_by)) and not workspace_org_private.finance_solo_allowed(p_company,auth.uid())
      then array[]::text[]
     when finance and state='finance' then array['approve','return']
     when final and state='final' then array['approve','return']
     when treasury and state='treasury' then array['confirm_execution','confirmed_not_executed']
     when accounting and state='accounting' then array['post'] else array[]::text[] end as actions
   from pras_private.native_interbank t join pras_private.treasury_accounts s on s.id=t.source_id
    join pras_private.treasury_accounts d on d.id=t.destination_id
   where t.company_id=p_company and ((bank and t.bank_by=auth.uid()) or finance
     or ((final or treasury) and t.finance_by is not null)
     or (accounting and t.state in('accounting','posted')))
   order by t.created_at desc,t.id desc limit 50 offset 50*p_page
 ) q),'[]');
end $function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_native_bank_collection_action(p_company uuid, p_id uuid, p_action text, p_reference text DEFAULT NULL::text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare x pras_private.native_bank_collections; actor uuid:=auth.uid(); ref text:=nullif(btrim(p_reference),'');
begin
 if p_action in('approve','return') then
  if not coalesce(pras_private.native_collection_role(p_company,'finance','approve'),false) then raise exception 'Finance access required' using errcode='42501';end if;
 elsif p_action='post' then
  if not coalesce(pras_private.native_collection_role(p_company,'accounting','post'),false) then raise exception 'Accounting access required' using errcode='42501';end if;
 else raise exception 'Unknown action' using errcode='22023';end if;
 select * into x from pras_private.native_bank_collections n where n.id=p_id and n.company_id=p_company for update;
 if not found or (actor=x.submitted_by and not workspace_org_private.finance_solo_allowed(p_company,actor)) then raise exception 'Independent authorized operator required' using errcode='42501';end if;
 if coalesce(length(ref),0)>150 or (p_action in('return','post') and ref is null) then raise exception 'Enter the required reference or return reason' using errcode='22023';end if;
 if p_action='approve' and x.state in('accounting','posted') and x.finance_by=actor then return;end if;
 if p_action='post' and x.state='posted' and x.accounting_by=actor and x.posting_ref=ref then return;end if;
 if p_action='post' then
  if x.state<>'accounting' or (actor=x.finance_by and not workspace_org_private.finance_solo_allowed(p_company,actor)) then raise exception 'An approved collection and independent accountant are required' using errcode='42501';end if;
  update pras_private.native_bank_collections set state='posted',accounting_by=actor,posting_ref=ref,posted_at=clock_timestamp() where id=x.id;
 elsif x.state<>'finance' then raise exception 'Collection already decided' using errcode='22023';
 elsif p_action='return' then
  update pras_private.native_bank_collections set state='returned',finance_by=actor,finance_at=clock_timestamp(),finance_note=ref where id=x.id;
 else
  perform pras_private.require_approval_amount(p_company,actor,x.amount_sar);
  perform pras_private.require_open_fiscal_date(p_company,x.received_on);
  perform 1 from pras_private.treasury_accounts a where a.id=x.account_id and a.company_id=p_company and a.account_type='bank' and a.status='active' for update;
  if not found then raise exception 'Receiving bank account is not active' using errcode='22023';end if;
  insert into pras_private.treasury_receipts(id,account_id,received_on,amount_sar,receipt_reference,payer,status,submitted_by,submitted_at,decided_by,decided_at,decision_note)
  values(x.id,x.account_id,x.received_on,x.amount_sar,x.statement_ref,x.payer,'approved',x.submitted_by,x.submitted_at,actor,clock_timestamp(),ref);
  update pras_private.treasury_accounts set balance_sar=balance_sar+x.amount_sar where id=x.account_id;
  update pras_private.native_bank_collections set state='accounting',finance_by=actor,finance_at=clock_timestamp(),finance_note=ref where id=x.id;
 end if;
end $function$;

CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pras_decide_fx_rate(p_company uuid, p_id uuid, p_approve boolean, p_note text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare note_text text:=nullif(btrim(p_note),''); result text;
begin
  perform pras_private.treasury_require_role(p_company,'finance',true);
  if p_approve is null or (not p_approve and note_text is null) or length(note_text)>500 then
    raise exception 'Provide a decision and a reason when returning a quote' using errcode='22023';
  end if;
  result:=case when p_approve then 'approved' else 'returned' end;
  update pras_private.fx_rate_quotes set status=result,decided_by=auth.uid(),decided_at=clock_timestamp(),note=note_text
    where id=p_id and company_id=p_company and (submitted_by<>auth.uid() or workspace_org_private.finance_solo_allowed(p_company,auth.uid())) and status='pending_finance';
  if not found and not exists(select 1 from pras_private.fx_rate_quotes
    where id=p_id and company_id=p_company and decided_by=auth.uid() and status=result and note is not distinct from note_text) then
    raise exception 'This quote changed or requires an independent Finance approver' using errcode='42501';
  end if;
end;
$function$;

CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pras_decide_overdraft(p_company uuid, p_id uuid, p_action text, p_note text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare facility pras_private.treasury_overdraft_facilities; account pras_private.treasury_accounts;
  note text:=nullif(btrim(p_note),''); today date:=(now() at time zone 'Asia/Riyadh')::date;
begin
  perform pras_private.treasury_require_role(p_company,'finance',true);
  if p_action is null or p_action not in ('approve','return','terminate') or length(note)>500 or (p_action<>'approve' and note is null) then
    raise exception 'Choose a decision and enter a reason when returning or ending a facility' using errcode='22023';
  end if;
  select f.* into facility from pras_private.treasury_overdraft_facilities f join pras_private.treasury_accounts a on a.id=f.account_id
    where f.id=p_id and a.company_id=p_company for update of f;
  if not found or (facility.submitted_by=auth.uid() and not workspace_org_private.finance_solo_allowed(p_company,auth.uid())) then
    raise exception 'An independent Finance approver is required in this company' using errcode='42501';
  end if;
  select * into account from pras_private.treasury_accounts where id=facility.account_id for update;
  if p_action='terminate' then
    if facility.status='terminated' and facility.terminated_by=auth.uid() and facility.termination_note=note then return; end if;
    if facility.status<>'approved' or facility.expires_on<today then
      raise exception 'Select an approved facility that has not expired' using errcode='22023';
    end if;
    if facility.effective_on<=today and (account.balance_sar<0 or account.reserved_sar>greatest(account.balance_sar-account.minimum_sar,0)) then
      raise exception 'Repay the overdraft and cover existing reservations before ending this facility' using errcode='22023';
    end if;
    update pras_private.treasury_overdraft_facilities set status='terminated',terminated_at=clock_timestamp(),
      terminated_by=auth.uid(),termination_note=note where id=p_id;
    return;
  end if;
  if facility.status<>'pending_finance' then
    if facility.status=(case p_action when 'approve' then 'approved' else 'returned' end)
      and facility.decided_by=auth.uid() and facility.decision_note is not distinct from note then return; end if;
    raise exception 'The facility has already been reviewed' using errcode='22023';
  end if;
  if p_action='approve' then
    if account.status<>'active' or facility.expires_on<today then
      raise exception 'The bank account must be active and the facility must be unexpired' using errcode='22023';
    end if;
    if exists(select 1 from pras_private.treasury_overdraft_facilities f where f.account_id=account.id and f.status='approved'
      and f.effective_on<=facility.expires_on and f.expires_on>=greatest(facility.effective_on,today)) then
      raise exception 'An approved facility already covers part of this term' using errcode='22023';
    end if;
    perform pras_private.require_approval_amount(p_company,auth.uid(),facility.limit_sar);
  end if;
  update pras_private.treasury_overdraft_facilities set status=case when p_action='approve' then 'approved' else 'returned' end,
    decided_by=auth.uid(),decided_at=clock_timestamp(),decision_note=note where id=p_id;
end;
$function$;

CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pras_decide_treasury_receipt(p_company uuid, p_id uuid, p_decision text, p_note text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  receipt pras_private.treasury_receipts;
  outcome text;
  note text := nullif(btrim(p_note),'');
begin
  perform pras_private.treasury_require_role(p_company,'finance',true);
  if p_decision is null or p_decision not in ('approve','return')
    or (p_decision='return' and note is null) or length(note)>500 then
    raise exception 'Choose a valid decision and provide a reason when returning a receipt' using errcode='22023';
  end if;
  outcome := case when p_decision='approve' then 'approved' else 'returned' end;
  select r.* into receipt from pras_private.treasury_receipts r
    join pras_private.treasury_accounts a on a.id=r.account_id
    where r.id=p_id and a.company_id=p_company for update of r;
  if not found or (receipt.submitted_by=auth.uid() and not workspace_org_private.finance_solo_allowed(p_company,auth.uid())) then
    raise exception 'An independent Finance approver is required for this receipt' using errcode='42501';
  end if;
  if receipt.status<>'pending_finance' then
    if receipt.status=outcome and receipt.decided_by=auth.uid() and receipt.decision_note is not distinct from note then return; end if;
    raise exception 'This receipt has already been reviewed' using errcode='22023';
  end if;
  if outcome='approved' then
    update pras_private.treasury_accounts set balance_sar=balance_sar+receipt.amount_sar
      where id=receipt.account_id and company_id=p_company and status='active';
    if not found then raise exception 'The receiving account must be active' using errcode='22023'; end if;
  end if;
  update pras_private.treasury_receipts set status=outcome,decided_by=auth.uid(),decided_at=clock_timestamp(),decision_note=note where id=p_id;
end;
$function$;

CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pras_fx_rates(p_company uuid, p_page integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare assigned text;
begin
  select role_code into assigned from pras_private.beneficiary_review_roles
    where company_id=p_company and user_id=auth.uid() and role_code in ('finance','treasury');
  perform pras_private.treasury_require_role(p_company,assigned,false);
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid quote page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.reviewed,q.quote_date desc,q.submitted_at desc,q.id desc) from (
    select f.id,f.quote_date,f.submitted_at,f.currency,f.sar_per_unit::text,f.source_reference,f.status,f.note,
      f.status<>'pending_finance' as reviewed,
      assigned='finance' and f.status='pending_finance' and (f.submitted_by<>auth.uid() or workspace_org_private.finance_solo_allowed(p_company,auth.uid())) as actionable,
      f.status='approved' and not exists(select 1 from pras_private.fx_rate_quotes newer
        where newer.company_id=f.company_id and newer.currency=f.currency and newer.quote_date=f.quote_date
        and newer.status='approved' and (newer.decided_at,newer.id)>(f.decided_at,f.id)) as current_quote
    from pras_private.fx_rate_quotes f where f.company_id=p_company
    order by reviewed,f.quote_date desc,f.submitted_at desc,f.id desc limit 26 offset p_page*25
  )q),'[]'::jsonb);
end;
$function$;

CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pras_overdraft_facilities(p_company uuid, p_page integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare assigned text; today date:=(now() at time zone 'Asia/Riyadh')::date;
begin
  select role_code into assigned from pras_private.beneficiary_review_roles where company_id=p_company and user_id=auth.uid()
    and role_code in ('treasury','finance');
  perform pras_private.treasury_require_role(p_company,assigned,false);
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid facility page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.actionable desc,q.submitted_at desc,q.id desc) from (
    select f.id,a.label,f.limit_sar::text,f.effective_on,f.expires_on,f.facility_reference,f.submitted_at,
      case when f.status='approved' and f.expires_on<today then 'expired'
        when f.status='approved' and f.effective_on>today then 'scheduled' else f.status end as status,
      coalesce(f.termination_note,f.decision_note) as note,
      assigned='finance' and (f.submitted_by<>auth.uid() or workspace_org_private.finance_solo_allowed(p_company,auth.uid())) and f.status='pending_finance' as actionable,
      assigned='finance' and (f.submitted_by<>auth.uid() or workspace_org_private.finance_solo_allowed(p_company,auth.uid())) and f.status='approved' and f.expires_on>=today as can_terminate
    from pras_private.treasury_overdraft_facilities f join pras_private.treasury_accounts a on a.id=f.account_id
    where a.company_id=p_company order by actionable desc,f.submitted_at desc,f.id desc limit 26 offset p_page*25
  )q),'[]'::jsonb);
end;
$function$;

CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pras_treasury_receipts(p_company uuid, p_page integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  reviewer text;
begin if not central_read.whole_company(p_company) then raise exception 'Company scope required' using errcode='42501'; end if;
  select role_code into reviewer from pras_private.beneficiary_review_roles
    where company_id=p_company and user_id=auth.uid() and role_code in ('finance','treasury');
  perform pras_private.treasury_require_role(p_company,reviewer,false);
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid receipt page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.reviewed,q.submitted_at desc,q.id desc) from (
    select r.id,r.record_number,r.received_on,r.amount_sar::text as amount_sar,r.receipt_reference,r.payer,r.status,r.decided_at,
      r.status<>'pending_finance' as reviewed,r.submitted_at,r.decision_note,a.label as account_label,
      reviewer='finance' and r.status='pending_finance' and (r.submitted_by<>auth.uid() or workspace_org_private.finance_solo_allowed(p_company,auth.uid())) as can_decide
    from pras_private.treasury_receipts r join pras_private.treasury_accounts a on a.id=r.account_id
    where a.company_id=p_company
    order by reviewed,r.submitted_at desc,r.id desc limit 26 offset p_page*25
  )q),'[]'::jsonb);
end;
$function$;

CREATE OR REPLACE FUNCTION pras_private.cash_funding_manager(p_actor uuid, p_company uuid, p_department bigint, p_project bigint, p_kind text)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 select exists(select 1 from pras_private.central_effective e
  where e.member=p_actor and e.company_id=p_company and e.department_id=p_department::text
    and e.portal='pras' and split_part(e.path,'/',4)=p_kind and split_part(e.path,'/',5)='review'
    and (p_kind='manager' or (p_kind='project' and exists (select 1 from pras_private.project_manager_assignments x
       where x.company_id=p_company and x.project_id=p_project and x.user_id=p_actor) or workspace_org_private.finance_solo_allowed(p_company,p_actor))));
$function$;

CREATE OR REPLACE FUNCTION pras_private.cash_funding_actions(r pras_private.cash_funding_requests)
 RETURNS text[]
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 select case
  when workspace_org_private.finance_solo_allowed(r.company_id,auth.uid()) then case
   when r.status='manager_review' and pras_private.cash_funding_manager(auth.uid(),r.company_id,r.department_id,r.project_id,r.manager_kind) then array['manager_review','return']
   when r.status='accounting_check' and pras_private.cash_funding_accounting(auth.uid(),r.company_id,r.department_id) then array['accounting_check','return']
   when r.status='finance_initial' and pras_private.cash_funding_actor_role(auth.uid(),r.company_id,'finance') then array['finance_initial','return']
   when r.status='bank_instruction' and pras_private.cash_funding_actor_role(auth.uid(),r.company_id,'bank') then array['bank_instruction']
   when r.status='finance_match' and pras_private.cash_funding_actor_role(auth.uid(),r.company_id,'finance') then array['finance_match','return']
   when r.status='final_approve' and pras_private.cash_funding_actor_role(auth.uid(),r.company_id,'final') then array['final_approve','return']
   when r.status='bank_proof' and pras_private.cash_funding_actor_role(auth.uid(),r.company_id,'bank_proof') then array['bank_proof']
   when r.status='bank_correction' and pras_private.cash_funding_actor_role(auth.uid(),r.company_id,'bank_proof') then array['bank_void']
   when r.status='finance_receipt' and pras_private.cash_funding_actor_role(auth.uid(),r.company_id,'finance') then array['finance_receipt','return']
   when r.status='accounting_queue' and r.route<>'cash_transfer' and pras_private.cash_funding_actor_role(auth.uid(),r.company_id,'accounting') then array['accounting_post']
   else array[]::text[] end
  when r.status='manager_review' and auth.uid()<>r.created_by
    and pras_private.cash_funding_manager(auth.uid(),r.company_id,r.department_id,r.project_id,r.manager_kind)
    then array['manager_review','return']
  when r.status='accounting_check' and auth.uid()<>r.created_by and auth.uid() is distinct from r.manager_by
    and pras_private.cash_funding_accounting(auth.uid(),r.company_id,r.department_id)
    then array['accounting_check','return']
  when r.status='finance_initial' and auth.uid()<>r.created_by and auth.uid() is distinct from r.accounting_check_by
    and auth.uid() is distinct from r.manager_by and pras_private.cash_funding_actor_role(auth.uid(),r.company_id,'finance')
    then array['finance_initial','return']
  when r.status='bank_instruction' and auth.uid() not in (r.created_by,r.finance_initial_by)
    and auth.uid() is distinct from r.accounting_check_by and pras_private.cash_funding_actor_role(auth.uid(),r.company_id,'bank')
    then array['bank_instruction']
  when r.status='finance_match' and auth.uid() not in (r.created_by,r.bank_entered_by)
    and auth.uid() is distinct from r.accounting_check_by and pras_private.cash_funding_actor_role(auth.uid(),r.company_id,'finance')
    then array['finance_match','return']
  when r.status='final_approve' and auth.uid() not in (r.created_by,r.finance_initial_by,r.bank_entered_by,r.finance_external_by)
    and auth.uid() is distinct from r.accounting_check_by and pras_private.cash_funding_actor_role(auth.uid(),r.company_id,'final')
    then array['final_approve','return']
  when r.status='bank_proof' and auth.uid()=r.bank_entered_by
    and pras_private.cash_funding_actor_role(auth.uid(),r.company_id,'bank_proof') then array['bank_proof']
  when r.status='bank_correction' and auth.uid()=r.bank_entered_by
    and pras_private.cash_funding_actor_role(auth.uid(),r.company_id,'bank_proof') then array['bank_void']
  when r.status='finance_receipt' and auth.uid()<>r.created_by and auth.uid()<>r.destination_holder
    and pras_private.cash_funding_actor_role(auth.uid(),r.company_id,'finance') then array['finance_receipt','return']
  when r.status='accounting_queue' and r.route<>'cash_transfer'
    and auth.uid()<>r.created_by and auth.uid() is distinct from r.finance_initial_by
    and auth.uid() is distinct from r.finance_external_by and auth.uid() is distinct from r.finance_receipt_by
    and auth.uid() is distinct from r.bank_entered_by
    and pras_private.cash_funding_actor_role(auth.uid(),r.company_id,'accounting') then array['accounting_post']
  else array[]::text[] end;
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_native_cash_funding_start(p_company uuid, p_route text, p_source uuid, p_destination uuid, p_amount numeric, p_reference text, p_batch_ref text, p_department bigint, p_project bigint, p_proof_name text, p_proof_mime text, p_proof_base64 text, p_source_description text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare source pras_private.treasury_accounts%rowtype; dest pras_private.treasury_accounts%rowtype;
 cfg pras_private.companies%rowtype; linked pras_private.native_cash_requests%rowtype;
 sender uuid; receiver uuid; request_id uuid; stage text; kind text; mode text:='finance'; proof bytea;
 existing pras_private.cash_funding_requests%rowtype; actor uuid:=auth.uid();
 ref text:=btrim(coalesce(p_reference,'')); batch text:=nullif(btrim(coalesce(p_batch_ref,'')),'');
 description text:=nullif(btrim(coalesce(p_source_description,'')),'');
 name_text text:=nullif(btrim(coalesce(p_proof_name,'')),'');
begin
 perform pras_private.cash_funding_verified(true);
 if p_route is null or p_route not in ('bank','cash_transfer','outside_receipt') or p_destination is null
  or (p_route='outside_receipt')<>(p_source is null) or p_source=p_destination
  or p_amount is null or not(p_amount>0 and p_amount<1000000000000) or p_amount<>round(p_amount,2)
  or length(ref) not between 1 and 120 or ref ~ '[[:cntrl:]]' or length(description)>300
  or (p_route='outside_receipt' and description is null) then raise exception 'Enter the required accounts, amount, payer and reference' using errcode='22023'; end if;
 if not pras_private.cash_funding_actor_role(actor,p_company,case when p_route='outside_receipt' then 'treasury' else 'cash' end)
 then raise exception 'The assigned role must submit this funding route' using errcode='42501'; end if;
 if p_route='cash_transfer' then
  if batch is null or batch !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
   raise exception 'Select your exact Batch Closer request' using errcode='22023'; end if;
  select * into linked from pras_private.native_cash_requests b where b.id=batch::uuid and b.company_id=p_company
    and b.created_by=actor for update;
  if not found then raise exception 'Select your own cash batch in this company' using errcode='42501'; end if;
  p_department:=linked.department_id;p_project:=linked.project_id;
 end if;
 if p_department is null or not exists(select 1 from pras_private.payment_company_departments x
   where x.company_id=p_company and x.department_id=p_department and x.active)
  or (p_project is not null and not exists(select 1 from pras_private.payment_company_projects x
    join pras_private.projects j on j.id=x.project_id and j.status in ('planned','active')
    where x.company_id=p_company and x.department_id=p_department and x.project_id=p_project)) then
   raise exception 'Select a department and any related project of this company' using errcode='22023';
 end if;
 if p_route='bank' and not exists(select 1 from pras_private.central_effective e where e.member=actor and e.company_id=p_company
  and e.department_id=p_department::text and e.portal='pras' and split_part(e.path,'/',4)='cash' and split_part(e.path,'/',5)='add') then
   raise exception 'Select your assigned department' using errcode='42501';
 end if;
 if p_route in ('cash_transfer','outside_receipt') then
  if name_text is null or length(name_text)>160 or name_text~'[[:cntrl:]/]' or strpos(name_text,chr(92))>0 then
   raise exception 'Attach the original signed receipt' using errcode='22023'; end if;
  proof:=pras_private.payment_execution_proof(p_proof_base64,p_proof_mime);
 end if;
 select * into cfg from pras_private.companies where id=p_company for update;
 if not found then raise exception 'Company unavailable' using errcode='42501'; end if;
 select * into existing from pras_private.cash_funding_requests where company_id=p_company and route=p_route and lower(reference)=lower(ref) and status<>'returned';
 if found then
  if existing.created_by=actor and (existing.source_id,existing.destination_id,existing.amount_sar,existing.batch_id,
      existing.department_id,existing.project_id,existing.source_description)
   is not distinct from (p_source,p_destination,p_amount,linked.id,p_department,p_project,description)
    and (proof is null or exists(select 1 from pras_private.cash_funding_proofs x
      where x.request_id=existing.id and x.version=1 and x.content=proof and x.mime=p_proof_mime and x.filename=name_text)) then return existing.id; end if;
  raise exception 'That source reference is already recorded for this company' using errcode='23505';
 end if;
 if p_route='cash_transfer' and linked.status not in ('draft','returned') then
  raise exception 'Add the transfer to Batch Closer before sending the batch for review' using errcode='P0001'; end if;
 perform 1 from pras_private.treasury_accounts a where a.company_id=p_company and a.id in (p_source,p_destination) order by a.id for update;
 select * into dest from pras_private.treasury_accounts where id=p_destination and company_id=p_company and status='active' and account_type='cash';
 select holder_id into receiver from pras_private.cash_funding_holders where account_id=p_destination and company_id=p_company;
 if dest.id is null or not pras_private.cash_funding_actor_role(receiver,p_company,'cash')
   or (p_route='bank' and receiver is distinct from actor) or (p_route<>'bank' and receiver=actor) then
  raise exception 'Choose the active cash box held by the appropriate Petty Cash Holder' using errcode='42501';
 end if;
 if p_source is not null then
  select * into source from pras_private.treasury_accounts where id=p_source and company_id=p_company and status='active'
   and account_type=(case p_route when 'bank' then 'bank' else 'cash' end);
  if source.id is null then raise exception 'Select an active source account in this company' using errcode='42501'; end if;
 end if;
 if p_route='cash_transfer' then
  select holder_id into sender from pras_private.cash_funding_holders where account_id=p_source and company_id=p_company;
  if sender is distinct from actor then raise exception 'Only the sending holder can attach this voucher' using errcode='42501'; end if;
  update pras_private.treasury_accounts set reserved_sar=reserved_sar+p_amount where id=p_source
    and balance_sar-minimum_sar-reserved_sar>=p_amount;
  if not found then raise exception 'Insufficient unreserved funds in the sending cash box' using errcode='22023'; end if;
  stage:='batch_pending';
 elsif p_route='outside_receipt' then stage:='finance_receipt';
 else
  if cfg.executive_approval_enabled then raise exception 'Choose a supported approval policy before requesting bank funding' using errcode='22023'; end if;
  mode:=case when cfg.portal_executive_required then 'portal' when cfg.single_external_bank_executive then 'external' else 'finance' end;
  if workspace_org_private.finance_solo_allowed(p_company,actor) then kind:=case when p_project is not null then 'project' else 'manager' end;
  elsif p_project is not null and exists(select 1 from budget_v2.members m where m.user_id<>actor
    and pras_private.cash_funding_manager(m.user_id,p_company,p_department,p_project,'project')) then kind:='project';
  elsif exists(select 1 from budget_v2.members m where pras_private.cash_funding_manager(m.user_id,p_company,p_department,p_project,'manager'))
    and not pras_private.cash_funding_manager(actor,p_company,p_department,p_project,'manager') then kind:='manager'; end if;
  stage:=case when kind is null then 'accounting_check' else 'manager_review' end;
 end if;
 insert into pras_private.cash_funding_requests(company_id,route,status,source_id,destination_id,source_holder,destination_holder,
  amount_sar,reference,batch_reference,batch_id,created_by,department_id,project_id,manager_kind,policy_mode,source_description,
  receipt_prepared_by,proof_version)
 values(p_company,p_route,stage,p_source,p_destination,sender,receiver,p_amount,ref,batch,linked.id,actor,p_department,p_project,kind,mode,description,
   case when proof is not null then actor end,case when proof is not null then 1 end) returning id into request_id;
 if proof is not null then insert into pras_private.cash_funding_proofs values(request_id,1,name_text,p_proof_mime,proof,actor); end if;
 insert into pras_private.cash_funding_events(request_id,version,actor_id,action,to_status) values(request_id,1,actor,'submit',stage);
 return request_id;
end; $function$;

CREATE OR REPLACE FUNCTION pras_private.cash_funding_follow_batch()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r pras_private.cash_funding_requests%rowtype; total numeric;
begin
 if old.status is not distinct from new.status then return new; end if;
 if not exists(select 1 from pras_private.cash_funding_requests n where n.batch_id=new.id) then return new; end if;
 perform 1 from pras_private.companies c where c.id=new.company_id for update;
 if old.status='finance' and new.status='accounting_posting' then
   select coalesce(sum(n.amount_sar),0) into total from pras_private.cash_funding_requests n where n.batch_id=new.id and n.status='batch_pending';
   if total>0 then
    perform pras_private.require_approval_amount(new.company_id,auth.uid(),new.total_sar+total);
   end if;
   for r in select * from pras_private.cash_funding_requests n where n.batch_id=new.id and n.status='batch_pending' order by n.id for update loop
    if (auth.uid() in (r.created_by,r.destination_holder) and not workspace_org_private.finance_solo_allowed(r.company_id,auth.uid())) or not exists(select 1 from pras_private.cash_funding_proofs x where x.request_id=r.id and x.version=r.proof_version)
     then raise exception 'Independent Finance approval and signed voucher required' using errcode='42501'; end if;
    perform pras_private.cash_funding_post(r);
    update pras_private.cash_funding_requests set status='accounting_queue',version=version+1,
      finance_receipt_by=auth.uid(),posted_at=clock_timestamp() where id=r.id;
    insert into pras_private.cash_funding_events(request_id,version,actor_id,action,from_status,to_status)
    values(r.id,r.version+1,auth.uid(),'finance_cash_transfer',r.status,'accounting_queue');
   end loop;
 elsif new.status in ('returned','deleted') then
   if old.status='accounting_posting' and exists(select 1 from pras_private.cash_funding_requests n where n.batch_id=new.id and n.status='accounting_queue') then
     raise exception 'Approved custody transfer already posted. Resolve it separately before reversing the batch.' using errcode='P0001';
   end if;
   for r in select * from pras_private.cash_funding_requests n where n.batch_id=new.id and n.status='batch_pending' order by n.id for update loop
    update pras_private.treasury_accounts set reserved_sar=reserved_sar-r.amount_sar where id=r.source_id
      and company_id=r.company_id and reserved_sar>=r.amount_sar;
    if not found then raise exception 'The cash reservation requires reconciliation' using errcode='P0001'; end if;
    update pras_private.cash_funding_requests set status='returned',version=version+1 where id=r.id;
    insert into pras_private.cash_funding_events(request_id,version,actor_id,action,from_status,to_status)
    values(r.id,r.version+1,auth.uid(),'batch_return',r.status,'returned');
   end loop;
 elsif old.status='accounting_posting' and new.status='posted' then
   for r in select * from pras_private.cash_funding_requests n where n.batch_id=new.id and n.status='accounting_queue' order by n.id for update loop
    update pras_private.cash_funding_requests set status='posted',version=version+1,accounting_reference=new.note where id=r.id;
    insert into pras_private.cash_funding_events(request_id,version,actor_id,action,from_status,to_status,note)
    values(r.id,r.version+1,auth.uid(),'accounting_post',r.status,'posted',new.note);
   end loop;
 end if;
 return new;
end; $function$;


-- Section: 06-pras-payroll.sql
-- Preserve the original assigned manager identity when Finance covers an existing review.
alter table pras_private.native_payroll_review_lines add column solo_prior_manager_id uuid;
create function pras_private.payroll_solo_manager(p_company uuid,p_department bigint,p_actor uuid)
returns boolean language sql stable set search_path='' as $$
select workspace_org_private.finance_solo_allowed(p_company,p_actor)
 and exists(select 1 from pras_private.central_effective e where e.member=p_actor and e.company_id=p_company and e.portal='pras' and e.department_id=p_department::text and split_part(e.path,'/',4)='manager' and split_part(e.path,'/',5)='review')
$$;
revoke all on function pras_private.payroll_solo_manager(uuid,bigint,uuid) from public,anon,authenticated;

CREATE OR REPLACE FUNCTION pras_private.native_payroll_manager_candidates(p_company uuid, p_department bigint, p_creator uuid)
 RETURNS SETOF uuid
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  select p_creator where p_creator=auth.uid() and pras_private.payroll_solo_manager(p_company,p_department,p_creator)
 union all
 select distinct e.member
  from pras_private.central_effective e
  join budget_v2.members m on m.user_id=e.member and m.active and m.removed_at is null

  join pras_private.payment_company_departments d on d.company_id=p_company and d.department_id=p_department and d.active
  where e.company_id=p_company and e.portal='pras' and e.member<>p_creator and not (p_creator=auth.uid() and pras_private.payroll_solo_manager(p_company,p_department,p_creator)) and not pras_private.payroll_solo_manager(p_company,p_department,e.member)
    and e.department_id=p_department::text
    and e.path=p_company::text||'/'||p_department::text||'/pras/manager/review';
$function$;

CREATE OR REPLACE FUNCTION pras_private.native_payroll_independent_scope(p_draft uuid, p_attempt integer, p_actor uuid, p_scope text)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  select pras_private.native_payroll_full_scope(p_draft,p_attempt,p_actor,p_scope)
    and (exists(select from pras_private.native_payroll_reviews r where r.draft_id=p_draft and r.attempt=p_attempt and workspace_org_private.finance_solo_allowed(r.company_id,p_actor)) or (exists(select from pras_private.native_payroll_reviews r
      where r.draft_id=p_draft and r.attempt=p_attempt and r.created_by<>p_actor)
    and not exists(select from pras_private.native_payroll_review_lines l
      where l.draft_id=p_draft and l.attempt=p_attempt and (l.manager_id=p_actor or l.decided_by=p_actor))));
$function$;

CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pras_decide_native_payroll_review(p_id uuid, p_attempt integer, p_department bigint, p_version integer, p_approved boolean, p_note text DEFAULT NULL::text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  r pras_private.native_payroll_reviews%rowtype;
  l pras_private.native_payroll_review_lines%rowtype;
  reason text:=nullif(btrim(p_note),'');
  outcome text;
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then
    raise exception 'Verified Payments access is required' using errcode='42501';
  end if;
  if p_id is null or p_attempt is null or p_attempt<1 or p_department is null or p_version is null or p_version<1
    or p_approved is null or (p_approved and reason is not null)
    or (not p_approved and (reason is null or length(reason)>1000)) then
    raise exception 'Choose Approve or provide a return reason of at most 1,000 characters' using errcode='22023';
  end if;
  perform pg_advisory_xact_lock(hashtextextended(p_id::text,0));
  select * into r from pras_private.native_payroll_reviews where draft_id=p_id and attempt=p_attempt for update;
  select * into l from pras_private.native_payroll_review_lines
    where draft_id=p_id and attempt=p_attempt and department_id=p_department for update;
  if r.draft_id is null or not ((l.manager_id=auth.uid() and exists(select from pras_private.native_payroll_manager_candidates(r.company_id,p_department,r.created_by) m where m=auth.uid())) or pras_private.payroll_solo_manager(r.company_id,p_department,auth.uid())) then
    raise exception 'Only this department’s assigned independent manager may review its payroll amount' using errcode='42501';
  end if;
  if exists(select from pras_private.native_payroll_reviews x where x.draft_id=p_id and x.attempt>p_attempt) then
    raise exception 'This payroll review was superseded. Refresh the queue.' using errcode='P0001';
  end if;
  if l.version=p_version+1 and
     ((p_approved and l.status='approved' and r.status<>'returned') or
      (not p_approved and l.status='returned' and r.status='returned' and l.return_note=reason)) then
    return case when p_approved then 'approved' else 'returned' end; -- never discloses other departments' decisions
  end if;
  if r.status<>'pending_manager' or l.status<>'pending' or l.version<>p_version then
    raise exception 'This payroll review changed. Refresh the queue.' using errcode='P0001';
  end if;
  if p_approved then perform pras_private.require_open_fiscal_date(r.company_id,r.period); end if;
  outcome:=case when p_approved then 'approved' else 'returned' end;
  update pras_private.native_payroll_review_lines set status=outcome,version=version+1,
    solo_prior_manager_id=case when manager_id<>auth.uid() then coalesce(solo_prior_manager_id,manager_id) else solo_prior_manager_id end,
    manager_id=auth.uid(),
    decided_at=clock_timestamp(),decided_by=auth.uid(),return_note=reason
    where draft_id=p_id and attempt=p_attempt and department_id=p_department;
  if not p_approved then
    update pras_private.native_payroll_review_lines set status='cancelled',version=version+1,
      decided_at=clock_timestamp(),decided_by=auth.uid()
      where draft_id=p_id and attempt=p_attempt and status='pending';
    update pras_private.native_payroll_reviews set status='returned',closed_at=clock_timestamp()
      where draft_id=p_id and attempt=p_attempt;
    update pras_private.payment_drafts set version=version+1,updated_at=clock_timestamp() where id=p_id;
  elsif not exists(select from pras_private.native_payroll_review_lines x where x.draft_id=p_id
       and x.attempt=p_attempt and x.status<>'approved') then
    update pras_private.native_payroll_reviews set status='pending_finance',closed_at=clock_timestamp()
      where draft_id=p_id and attempt=p_attempt;
  end if;
  return outcome;
end;
$function$;

CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pras_native_payroll_manager_queue(p_company uuid, p_department bigint, p_page integer DEFAULT 0)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok()
    or p_page is null or p_page not between 0 and 100000 then
    raise exception 'Verified Payments access and a valid page are required' using errcode='42501';
  end if;
  return coalesce((
    select jsonb_agg(to_jsonb(q) order by q.submitted_at,q.id) from (
      select l.draft_id as id,l.attempt,l.version,r.reference,l.department_id::text,d.name as department,
        l.amount_sar::text,'SAR'::text as currency,r.period,r.submitted_at,
        pras_private.native_payment_budget_advisory(l.company_id,l.department_id,null,'payroll',
          r.period,l.draft_id,l.amount_sar) as budget_advisory
      from pras_private.native_payroll_review_lines l
      join pras_private.native_payroll_reviews r using(draft_id,attempt,company_id)
      join pras_private.departments d on d.id=l.department_id
      where l.company_id=p_company and l.department_id=p_department and (l.manager_id=auth.uid() or pras_private.payroll_solo_manager(l.company_id,l.department_id,auth.uid()))
        and l.status='pending' and r.status='pending_manager'
        and (exists(select from pras_private.native_payroll_manager_candidates(l.company_id,l.department_id,r.created_by) m where m=auth.uid()) or pras_private.payroll_solo_manager(l.company_id,l.department_id,auth.uid()))
      order by r.submitted_at,l.draft_id limit 26 offset p_page*25
    ) q
  ),'[]'::jsonb);
end;
$function$;

CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pras_fund_native_payroll(p_id uuid, p_attempt integer, p_account uuid, p_officer uuid, p_date date)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  r pras_private.native_payroll_reviews%rowtype;
  d pras_private.payment_drafts%rowtype;
  a pras_private.treasury_accounts%rowtype;
  c pras_private.companies%rowtype;
  line record;
  b uuid;
begin
  perform pras_private.require_native_payroll_session(true);
  select * into d from pras_private.payment_drafts where id=p_id and native_payment_kind='payroll'
    and deleted_at is null for update;
  select * into r from pras_private.native_payroll_reviews where draft_id=p_id and attempt=p_attempt for update;
  if d.id is null or r.draft_id is null or r.status<>'pending_finance' or r.company_id is distinct from d.native_company_id
    or exists(select from pras_private.native_payroll_reviews later where later.draft_id=p_id and later.attempt>p_attempt)
    or exists(select from pras_private.native_payroll_processing f where f.draft_id=p_id) then
    raise exception 'This payroll run is not awaiting Finance funding' using errcode='P0001';
  end if;
  if p_officer is null or (p_officer=auth.uid() and not workspace_org_private.finance_solo_allowed(r.company_id,auth.uid()))
    or not pras_private.native_payroll_independent_scope(p_id,p_attempt,auth.uid(),'finance/approve')
    or not pras_private.native_payroll_independent_scope(p_id,p_attempt,p_officer,'bank/upload')
    or not pras_private.native_payroll_independent_scope(p_id,p_attempt,p_officer,'bank/proof') then
    raise exception 'Separate Finance and bank officers authorized for every payroll department are required' using errcode='42501';
  end if;
  if p_date is null or not isfinite(p_date) or p_date<(now() at time zone 'Asia/Riyadh')::date then
    raise exception 'Choose a scheduled date on or after today' using errcode='22023';
  end if;
  perform pras_private.require_open_fiscal_date(r.company_id,r.period);
  perform pras_private.require_open_fiscal_date(r.company_id,p_date);
  perform pras_private.require_approval_amount(r.company_id,auth.uid(),r.total_sar);
  select * into a from pras_private.treasury_accounts where id=p_account and company_id=r.company_id
    and account_type='bank' and status='active' for share;
  if not found then raise exception 'Select an approved payroll funding bank account' using errcode='22023'; end if;
  select * into strict c from pras_private.companies where id=r.company_id for share;
  if c.executive_approval_enabled and not c.single_external_bank_executive then
    raise exception 'This company requires a separate dual approval workflow for payroll' using errcode='22023';
  end if;
  if r.total_sar is distinct from d.amount or r.total_sar is distinct from (
    select sum(amount_sar) from pras_private.native_payroll_review_lines where draft_id=p_id and attempt=p_attempt
  ) then raise exception 'Payroll approved allocations do not reconcile to the run total' using errcode='P0001'; end if;

  for line in select department_id,amount_sar from pras_private.native_payroll_review_lines
    where draft_id=p_id and attempt=p_attempt order by department_id
  loop
    insert into pras_private.department_payment_budgets(company_id,department_id,kind,period)
      values(r.company_id,line.department_id,'payroll',r.period) on conflict do nothing;
    select id into strict b from pras_private.department_payment_budgets where company_id=r.company_id
      and department_id=line.department_id and kind='payroll' and period=r.period and project_id is null for update;
    insert into pras_private.department_payment_budget_allocations(request_id,budget_id,amount_sar,state)
      values(p_id,b,line.amount_sar,'reserved');
  end loop;

  insert into pras_private.native_payroll_processing(draft_id,attempt,company_id,account_id,finance_id,officer_id,
    scheduled_on,require_external_executive,stage)
  values(p_id,p_attempt,r.company_id,p_account,auth.uid(),p_officer,p_date,c.single_external_bank_executive,'funded');
  insert into pras_private.native_payroll_processing_events(draft_id,actor,stage) values(p_id,auth.uid(),'funded');
  return 1;
end;
$function$;

CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pras_advance_native_payroll(p_id uuid, p_version integer, p_action text, p_reference text DEFAULT NULL::text, p_receipt_name text DEFAULT NULL::text, p_receipt_mime text DEFAULT NULL::text, p_receipt_base64 text DEFAULT NULL::text, p_paid_on date DEFAULT NULL::date, p_confirmed_bank_amount numeric DEFAULT NULL::numeric)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  w pras_private.native_payroll_processing%rowtype;
  r pras_private.native_payroll_reviews%rowtype;
  clean_ref text:=nullif(btrim(p_reference),'');
  clean_name text:=btrim(p_receipt_name);
  role_code text;
  role_scope text;
  next_stage text;
  proof bytea;
  day_now date:=(now() at time zone 'Asia/Riyadh')::date;
  changed integer;
begin
  perform pras_private.require_native_payroll_session(true);
  select * into w from pras_private.native_payroll_processing where draft_id=p_id for update;
  if not found or w.version is distinct from p_version then
    raise exception 'Payroll processing stage unavailable or changed' using errcode='P0001';
  end if;
  select * into strict r from pras_private.native_payroll_reviews where draft_id=p_id and attempt=w.attempt;
  role_code:=case when p_action in ('handoff','proof') then 'treasury'
    when p_action='verify' then 'finance' when p_action='post' then 'accounting' end;
  role_scope:=case p_action when 'handoff' then 'bank/upload' when 'proof' then 'bank/proof'
    when 'verify' then 'finance/approve' when 'post' then 'accounting/post' end;
  next_stage:=case p_action when 'handoff' then 'handed_off' when 'verify' then 'bank_verified'
    when 'proof' then 'paid' when 'post' then 'posted' end;
  if role_code is null or w.stage is distinct from (case p_action when 'handoff' then 'funded'
      when 'verify' then 'handed_off' when 'proof' then 'bank_verified' when 'post' then 'paid' end) then
    raise exception 'Payroll is not awaiting this action' using errcode='P0001';
  end if;
  if not pras_private.native_payroll_independent_scope(p_id,w.attempt,auth.uid(),role_scope)
    or (not workspace_org_private.finance_solo_allowed(w.company_id,auth.uid()) and
    ((role_code='treasury' and auth.uid()<>w.officer_id)
    or (role_code='finance' and auth.uid()=w.officer_id)
    or (role_code='accounting' and auth.uid() in(w.officer_id,w.finance_id,w.verified_by)))) then
    raise exception 'Independent payroll processing access is required across the approved departments' using errcode='42501';
  end if;

  if p_action in ('handoff','verify','post') and (clean_ref is null or length(clean_ref)>120 or clean_ref ~ '[[:cntrl:]]') then
    raise exception 'Enter a valid bank or accounting reference' using errcode='22023';
  end if;
  if p_action='handoff' then
    perform 1 from pras_private.treasury_accounts a where a.id=w.account_id and a.company_id=w.company_id
      and a.status='active' and a.account_type='bank'
      and a.balance_sar+pras_private.payment_overdraft_limit(a.id,day_now)-a.minimum_sar-a.reserved_sar>=r.total_sar
      for share;
    if not found then raise exception 'Full liquidity is required before submitting the consolidated payroll at the bank' using errcode='22023'; end if;
  elsif p_action='verify' and (clean_ref is distinct from w.bank_reference or p_confirmed_bank_amount is distinct from r.total_sar) then
    raise exception 'Verify the same bank reference and approved payroll total' using errcode='22023';
  elsif p_action='proof' then
    if w.require_external_executive and (clean_ref is null or length(clean_ref)>120 or clean_ref ~ '[[:cntrl:]]') then
      raise exception 'Record the final external executive approval reference before uploading proof' using errcode='22023';
    end if;
    if not w.require_external_executive and clean_ref is not null then
      raise exception 'This payroll policy does not use an executive reference' using errcode='22023';
    end if;
    if p_paid_on is null or not isfinite(p_paid_on) or p_paid_on not between w.scheduled_on and day_now
      or p_confirmed_bank_amount is distinct from r.total_sar or clean_name is null or length(clean_name) not between 1 and 160
      or clean_name ~ '[[:cntrl:]/]' or strpos(clean_name,chr(92))>0 then
      raise exception 'Enter the actual payroll payment date, matching total and aggregate bank proof' using errcode='22023';
    end if;
    perform pras_private.require_open_fiscal_date(w.company_id,r.period);
    perform pras_private.require_open_fiscal_date(w.company_id,p_paid_on);
    proof:=pras_private.payment_execution_proof(p_receipt_base64,p_receipt_mime);
    update pras_private.treasury_accounts a set balance_sar=a.balance_sar-r.total_sar
      where a.id=w.account_id and a.company_id=w.company_id and a.status='active' and a.account_type='bank'
        and a.balance_sar+pras_private.payment_overdraft_limit(a.id,p_paid_on)-a.minimum_sar-a.reserved_sar>=r.total_sar;
    if not found then raise exception 'Full liquidity from the approved funding bank is required' using errcode='22023'; end if;
    update pras_private.department_payment_budget_allocations a set state='posted'
      from pras_private.department_payment_budgets b,pras_private.native_payroll_review_lines l
      where a.request_id=p_id and a.state='reserved' and a.budget_id=b.id and b.kind='payroll'
        and b.company_id=w.company_id and b.period=r.period and l.draft_id=p_id and l.attempt=w.attempt
        and b.department_id=l.department_id and a.amount_sar=l.amount_sar;
    get diagnostics changed=row_count;
    if changed<>(select count(*) from pras_private.native_payroll_review_lines where draft_id=p_id and attempt=w.attempt) then
      raise exception 'Payroll budget allocation reconciliation failed; no payment was recorded' using errcode='P0001';
    end if;
  end if;

  update pras_private.native_payroll_processing set stage=next_stage,version=version+1,
    bank_reference=case when p_action='handoff' then clean_ref else bank_reference end,
    verified_by=case when p_action='verify' then auth.uid() else verified_by end,
    executive_reference=case when p_action='proof' then clean_ref else executive_reference end,
    receipt_name=case when p_action='proof' then clean_name else receipt_name end,
    receipt_mime=case when p_action='proof' then p_receipt_mime else receipt_mime end,
    receipt_bytes=case when p_action='proof' then proof else receipt_bytes end,
    paid_on=case when p_action='proof' then p_paid_on else paid_on end,
    accounting_reference=case when p_action='post' then clean_ref else accounting_reference end,
    posted_by=case when p_action='post' then auth.uid() else posted_by end
  where draft_id=p_id returning version into changed;
  insert into pras_private.native_payroll_processing_events(draft_id,actor,stage) values(p_id,auth.uid(),next_stage);
  return changed;
end;
$function$;

CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pras_native_payroll_processing_queue(p_company uuid, p_stage text, p_page integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare scope_name text;
begin
  perform pras_private.require_native_payroll_session(false);
  scope_name:=case p_stage when 'fund' then 'finance/approve' when 'verify' then 'finance/approve'
    when 'handoff' then 'bank/upload' when 'proof' then 'bank/proof' when 'post' then 'accounting/post' end;
  if p_company is null or scope_name is null or p_page is null or p_page not between 0 and 100000 then
    raise exception 'Invalid payroll queue' using errcode='22023';
  end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.submitted_at desc,q.id) from (
    select r.draft_id as id,r.attempt,coalesce(w.version,0) as version,r.reference,r.period,r.total_sar::text,
      r.submitted_at,w.scheduled_on,w.bank_reference,w.require_external_executive,
      case when p_stage='fund' then (
        select jsonb_agg(jsonb_build_object('department',d.name,'amount_sar',l.amount_sar::text,
          'advisory',pras_private.native_payment_budget_advisory(r.company_id,l.department_id,null,'payroll',
            r.period,r.draft_id,l.amount_sar)) order by d.name,d.id)
        from pras_private.native_payroll_review_lines l join pras_private.departments d on d.id=l.department_id
        where l.draft_id=r.draft_id and l.attempt=r.attempt
      ) end as department_totals,
      case when p_stage='fund' then (
        select coalesce(jsonb_agg(jsonb_build_object('id',a.id,'label',a.label) order by a.label,a.id),'[]'::jsonb)
        from pras_private.treasury_accounts a where a.company_id=r.company_id and a.status='active' and a.account_type='bank'
      ) end as funding_accounts,
      case when p_stage='fund' then (
        select coalesce(jsonb_agg(jsonb_build_object('id',m.user_id,'name',m.display_name) order by m.display_name,m.user_id),'[]'::jsonb)
        from budget_v2.members m
        where m.active and not m.system_admin and m.removed_at is null and (m.user_id<>auth.uid() or workspace_org_private.finance_solo_allowed(r.company_id,auth.uid()))
          and pras_private.native_payroll_independent_scope(r.draft_id,r.attempt,m.user_id,'bank/upload')
          and pras_private.native_payroll_independent_scope(r.draft_id,r.attempt,m.user_id,'bank/proof')
      ) end as bank_officers
    from pras_private.native_payroll_reviews r left join pras_private.native_payroll_processing w
      on w.draft_id=r.draft_id and w.attempt=r.attempt
    where r.company_id=p_company and r.status='pending_finance'
      and not exists(select from pras_private.native_payroll_reviews newer where newer.draft_id=r.draft_id and newer.attempt>r.attempt)
      and pras_private.native_payroll_independent_scope(r.draft_id,r.attempt,auth.uid(),scope_name)
      and case p_stage when 'fund' then w.draft_id is null
        when 'handoff' then w.stage='funded' and (w.officer_id=auth.uid() or workspace_org_private.finance_solo_allowed(r.company_id,auth.uid()))
        when 'verify' then w.stage='handed_off' and (w.officer_id<>auth.uid() or workspace_org_private.finance_solo_allowed(r.company_id,auth.uid()))
        when 'proof' then w.stage='bank_verified' and (w.officer_id=auth.uid() or workspace_org_private.finance_solo_allowed(r.company_id,auth.uid()))
        when 'post' then w.stage='paid' and (auth.uid() not in (w.officer_id,w.finance_id,w.verified_by) or workspace_org_private.finance_solo_allowed(r.company_id,auth.uid()))
        else false end
    order by r.submitted_at desc,r.draft_id limit 26 offset p_page*25
  ) q),'[]'::jsonb);
end;
$function$;

CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pras_native_payroll_receipt(p_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare w pras_private.native_payroll_processing%rowtype;
begin
  perform pras_private.require_native_payroll_session(false);
  select * into w from pras_private.native_payroll_processing where draft_id=p_id and stage in ('paid','posted');
  if not found or not (((w.officer_id=auth.uid() or workspace_org_private.finance_solo_allowed(w.company_id,auth.uid())) and pras_private.native_payroll_independent_scope(p_id,w.attempt,auth.uid(),'bank/proof'))
      or pras_private.native_payroll_independent_scope(p_id,w.attempt,auth.uid(),'finance/approve')
      or ((auth.uid() not in (w.officer_id,w.finance_id,w.verified_by) or workspace_org_private.finance_solo_allowed(w.company_id,auth.uid())) and
        pras_private.native_payroll_independent_scope(p_id,w.attempt,auth.uid(),'accounting/post'))) then
    raise exception 'Consolidated payroll proof is unavailable for this session' using errcode='42501';
  end if;
  return jsonb_build_object('name',w.receipt_name,'mime',w.receipt_mime,'content',encode(w.receipt_bytes,'base64'));
end;
$function$;

-- Permit recorded overlap only when the same authorized Finance operator acts.
alter table pras_private.native_payroll_processing add column solo_finance_actor uuid;
alter table pras_private.native_payroll_processing drop constraint native_payroll_processing_check;
alter table pras_private.native_payroll_processing add constraint native_payroll_processing_check
 check(finance_id<>officer_id or (solo_finance_actor is not null and finance_id=solo_finance_actor));
alter table pras_private.native_payroll_processing drop constraint native_payroll_processing_check2;
alter table pras_private.native_payroll_processing add constraint native_payroll_processing_check2
 check((stage in('funded','handed_off') and verified_by is null) or
       (stage in('bank_verified','paid','posted') and verified_by is not null and
       (verified_by<>officer_id or (solo_finance_actor is not null and verified_by=solo_finance_actor))));
create function pras_private.stamp_solo_payroll_processing()
returns trigger language plpgsql set search_path='' as $$
declare actor uuid:=auth.uid();
begin
 if tg_op='INSERT' then
  new.solo_finance_actor:=null;
  if new.finance_id=new.officer_id then
   if actor is distinct from new.finance_id or not workspace_org_private.finance_solo_allowed(new.company_id,actor) then
    raise exception 'Independent Finance and bank officer required' using errcode='42501';end if;
   new.solo_finance_actor:=actor;
  end if;
 else
  new.solo_finance_actor:=old.solo_finance_actor;
  if new.verified_by is distinct from old.verified_by and new.verified_by=new.officer_id then
   if actor is distinct from new.verified_by or not workspace_org_private.finance_solo_allowed(new.company_id,actor)
    or (old.solo_finance_actor is not null and old.solo_finance_actor<>actor) then
    raise exception 'Independent bank verification required' using errcode='42501';end if;
   new.solo_finance_actor:=actor;
  end if;
 end if;
 return new;
end $$;
revoke all on function pras_private.stamp_solo_payroll_processing() from public,anon,authenticated;
create trigger pras_stamp_solo_payroll before insert or update on pras_private.native_payroll_processing for each row execute function pras_private.stamp_solo_payroll_processing();


-- Section: 07-read-and-queue.sql
create function workspace_org_private.finance_solo_any()
returns boolean language sql stable set search_path='' as $$
select exists(select from workspace_org_private.finance_solo_scope s where s.member=auth.uid() and workspace_org_private.finance_solo_allowed(s.company_id,auth.uid()))
$$;
revoke all on function workspace_org_private.finance_solo_any() from public,anon,authenticated;
create function workspace_org_private.finance_solo_pricing_department(p_department bigint)
returns boolean language sql stable set search_path='' as $$
select workspace_org_private.finance_solo_allowed(workspace_org_private.pricing_company_for_record(null,p_department),auth.uid())
$$;
revoke all on function workspace_org_private.finance_solo_pricing_department(bigint) from public,anon,authenticated;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_access()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_admin boolean;v_manage boolean;v_member boolean;v_global_enter boolean;v_global_review boolean;v_global_approve boolean;v_global_add boolean;v_global_edit boolean;v_global_delete boolean;v_read boolean;v_enter boolean;v_submit boolean;v_review boolean;v_approve boolean;v_add boolean;v_edit boolean;v_delete boolean;v_issue boolean;v_scoped_submit boolean;
begin
 if workspace_org_private.pricing_uses_scoped_roles() then
  select count(*) filter(where split_part(e.path,'/',4)='reviewer' and split_part(e.path,'/',5)='review')>0,
     count(*) filter(where split_part(e.path,'/',4)='approver' and split_part(e.path,'/',5)='approve')>0,
     count(*) filter(where split_part(e.path,'/',4)='entry' and split_part(e.path,'/',5)='add')>0,
     count(*) filter(where split_part(e.path,'/',4)='entry' and split_part(e.path,'/',5)='edit')>0,
     count(*) filter(where split_part(e.path,'/',4)='entry' and split_part(e.path,'/',5)='issue')>0,
     count(*) filter(where split_part(e.path,'/',4)='entry' and split_part(e.path,'/',5)='submit')>0
   into v_review,v_approve,v_add,v_edit,v_issue,v_scoped_submit
   from workspace_org_private.pricing_workflow_leaves e where e.member=auth.uid() and e.portal='pricing'
    and public.budget_v2_my_pricing_assignments() @> '[{"portal":"pricing"}]'::jsonb;
  return jsonb_build_object('can_enter',v_review or v_approve or v_add or v_edit or v_scoped_submit,'can_manage',false,'pricing_admin',false,'scoped_assignment',true,
   'scoped_technical',(public.budget_v2_my_pricing_assignments() @> '[{"portal":"pricing","role_code":"reviewer","permission_code":"technical_review"}]'::jsonb
     or public.budget_v2_my_pricing_assignments() @> '[{"portal":"pricing","role_code":"project_manager","permission_code":"technical_review"}]'::jsonb),
   'scoped_finance_return',public.budget_v2_my_pricing_assignments() @> '[{"portal":"pricing","role_code":"approver","permission_code":"return"}]'::jsonb,
   'can_approve',v_approve,
   'workflow_supervisor',false,'finance_solo_mode',workspace_org_private.finance_solo_any(),'scoped_review',v_review,'scoped_finance',v_approve,'scoped_issue',v_issue,
   'permissions',jsonb_build_object('can_enter',v_add or v_edit or v_scoped_submit,'can_read',workspace_org_private.finance_solo_any(),'can_submit',v_scoped_submit,
    'can_review',v_review,'can_add',v_add,'can_edit',v_edit,'can_delete',false,'can_approve',v_approve,'can_issue',v_issue));
 end if;
 select exists(select 1 from budget_v2.members where user_id=auth.uid() and active and system_admin),
        exists(select 1 from budget_v2.members where user_id=auth.uid() and active and (finance_admin or system_admin)),
        exists(select 1 from budget_v2.pricing_members where user_id=auth.uid() and active and can_read),
        exists(select 1 from budget_v2.pricing_members where user_id=auth.uid() and active and can_enter),
        exists(select 1 from budget_v2.pricing_members where user_id=auth.uid() and active and can_review),
        exists(select 1 from budget_v2.pricing_members where user_id=auth.uid() and active and can_approve),
        exists(select 1 from budget_v2.pricing_members where user_id=auth.uid() and active and can_add),
        exists(select 1 from budget_v2.pricing_members where user_id=auth.uid() and active and can_edit),
        exists(select 1 from budget_v2.pricing_members where user_id=auth.uid() and active and can_delete)
 into v_admin,v_manage,v_member,v_global_enter,v_global_review,v_global_approve,v_global_add,v_global_edit,v_global_delete;
 v_read:=v_admin or (v_member and exists(select 1 from budget_v2.member_department_access where user_id=auth.uid() and can_view));
 v_enter:=v_admin or (v_member and v_global_enter and exists(select 1 from budget_v2.member_department_access where user_id=auth.uid() and can_view and (can_add or can_edit)));
 v_submit:=v_admin or (v_member and v_global_add and exists(select 1 from budget_v2.member_department_access where user_id=auth.uid() and role_code='data_entry' and (can_add or can_edit)));
 v_review:=v_admin or (v_member and v_global_review and exists(select 1 from budget_v2.member_department_access where user_id=auth.uid() and role_code='reviewer' and can_review));
 v_approve:=v_admin or (v_member and v_global_approve and exists(select 1 from budget_v2.member_department_access where user_id=auth.uid() and role_code='final_approver' and can_final_approve));
 v_add:=v_admin or (v_member and v_global_add and exists(select 1 from budget_v2.member_department_access where user_id=auth.uid() and can_add));
 v_edit:=v_admin or (v_member and v_global_edit and exists(select 1 from budget_v2.member_department_access where user_id=auth.uid() and can_edit));
 v_delete:=v_admin or (v_member and v_global_delete and exists(select 1 from budget_v2.member_department_access where user_id=auth.uid() and can_delete));
 return jsonb_build_object('can_enter',v_read or v_admin,'can_manage',v_manage,'pricing_admin',v_admin,'can_approve',v_approve,
  'workflow_supervisor',budget_v2.pricing_workflow_supervisor(auth.uid()),
  'permissions',jsonb_build_object('can_enter',v_enter,'can_read',v_read,'can_submit',v_submit,'can_review',v_review,'can_add',v_add,'can_edit',v_edit,'can_delete',v_delete,'can_approve',v_approve));
end
$function$;

CREATE OR REPLACE FUNCTION budget_v2.can_access_pricing_department(p_department_id bigint, p_capability text DEFAULT 'read'::text)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select (p_capability in ('read','export') and workspace_org_private.finance_solo_pricing_department(p_department_id)) or exists(
  select 1 from budget_v2.members m
  where m.user_id=auth.uid() and m.active and m.finance_admin and m.system_admin
 ) or exists(
  select 1 from budget_v2.members m
  join budget_v2.member_department_access a on a.user_id=m.user_id and a.department_id=p_department_id
  where m.user_id=auth.uid() and m.active and case p_capability
   when 'read' then a.can_view
   when 'enter' then a.can_add or a.can_edit
   when 'add' then a.can_add
   when 'edit' then a.can_edit
   when 'delete' then a.can_delete
   when 'review' then a.can_review
   when 'approve' then a.can_final_approve
   when 'export' then a.can_export
   when 'submit' then a.can_add or a.can_edit
   else false
  end
 );
$function$;

CREATE OR REPLACE FUNCTION workspace_org_private.pricing_independent_visible(p_comparison bigint, p_download boolean)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 with scope as (
  select c.*,workspace_org_private.pricing_company_for_record(c.project_id,c.department_id) as company_id,
   array[c.department_id]||array(select distinct i.target_department_id from budget_v2.pricing_items i
       where i.comparison_id=c.id and i.target_department_id is not null)
   ||case when c.target_order_id is null then array[]::bigint[] else coalesce(project_budget_live.shared_depts(c.target_order_id),array[null]::bigint[]) end as departments
  from budget_v2.pricing_comparisons c where c.id=p_comparison
 )
 select exists(
  select 1 from scope c where c.company_id is not null and p_download is not null
   and (workspace_org_private.finance_solo_allowed(c.company_id,auth.uid()) or not exists(select 1 from budget_v2.pricing_line_routes r
    where r.comparison_id=c.id and r.stage='project' and r.recipient_id=auth.uid()))
   and (workspace_org_private.finance_solo_allowed(c.company_id,auth.uid()) or not exists(select 1 from budget_v2.pricing_preliminary_reviews pr
    where pr.comparison_id=c.id and pr.recipient=auth.uid() and pr.recipient_role='project' and pr.state in ('in_review','awaiting_link')))
   and not exists(
     select 1 from unnest(c.departments) required(id)
     where workspace_org_private.pricing_company_for_record(c.project_id,required.id) is distinct from c.company_id
      or (not (not p_download and c.created_by=auth.uid() and public.budget_v2_my_pricing_assignments() @> '[{"portal":"pricing","role_code":"entry","permission_code":"add"}]'::jsonb and workspace_org_private.pricing_cross_department_officer(auth.uid(),c.company_id,required.id,'add')) and not exists(select 1 from jsonb_array_elements(public.budget_v2_my_pricing_assignments()) leaf
       where leaf->>'company_id'=c.company_id::text and leaf->>'department_id'=required.id::text
        and (leaf->>'permission_code'=case when p_download then 'export' else 'read' end
         or not p_download and c.created_by=auth.uid() and leaf->>'role_code'='entry'
           and leaf->>'permission_code' in('add','edit','submit'))))
   ))
$function$;

CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pricing_materials_order_catalog()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare result jsonb;
begin
 if not exists(select 1 from budget_v2.members m join budget_v2.pricing_members p using(user_id)
  where m.user_id=auth.uid() and m.active and p.active and p.can_read) and not workspace_org_private.finance_solo_any() then
  raise exception 'Supplier Pricing read permission required' using errcode='42501';
 end if;
 select coalesce(jsonb_agg(jsonb_build_object('id',o.id,'code',o.code,'order_number',o.order_number,'closed',o.closed_at is not null)
   order by o.order_number nulls last,o.code,o.id),'[]'::jsonb)
 into result
 from budget_v2.orders o
 left join budget_v2.projects p on p.id=o.project_id
 where (
   budget_v2.can_access_pricing_department(coalesce(o.primary_department_id,p.department_id),'read')
   or exists(select 1 from budget_v2.order_departments od where od.order_id=o.id
             and budget_v2.can_access_pricing_department(od.department_id,'read'))
 )
 and (
   o.closed_at is null
   or exists(select 1 from central_read.pricing_comparisons() c where c.target_order_id=o.id
    and not coalesce(c.is_preliminary,false)
    and (c.status in ('draft','submitted','pending_approval','returned','approved','line_workflow')
      or (c.status='rejected' and exists (
       select 1 from budget_v2.pricing_line_routes r where r.comparison_id=c.id and r.stage='completed'
        and nullif(btrim(r.po_reference),'') is not null
      )))
    and budget_v2.can_access_pricing_department(c.department_id,'read'))
 );
 return result;
end
$function$;

CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pricing_materials_for_customer_po(p_order_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare result jsonb;
begin
 if not exists(select 1 from budget_v2.members m join budget_v2.pricing_members p using(user_id)
  where m.user_id=auth.uid() and m.active and p.active and p.can_read) and not workspace_org_private.finance_solo_any() then
  raise exception 'Supplier Pricing read permission required' using errcode='42501';
 end if;
 if not exists(select 1 from budget_v2.orders o left join budget_v2.projects p on p.id=o.project_id
  where o.id=p_order_id and (
   budget_v2.can_access_pricing_department(coalesce(o.primary_department_id,p.department_id),'read') or
   exists(select 1 from budget_v2.order_departments od where od.order_id=o.id and budget_v2.can_access_pricing_department(od.department_id,'read'))
  )) then raise exception 'Customer purchase order not found or not permitted' using errcode='42501';end if;

 with visible as (
  select c.id,c.comparison_no,c.title,c.comparison_date,c.status,d.name department,rd.purchasing_decisions,rd.issued_at
  from central_read.pricing_comparisons() c
  left join budget_v2.departments d on d.id=c.department_id
  left join budget_v2.pricing_review_rounds rd on (rd.comparison_id,rd.submitted_at)=(c.id,c.submitted_at)
  where c.target_order_id=p_order_id and not coalesce(c.is_preliminary,false)
   and c.status in ('draft','submitted','pending_approval','returned','approved','line_workflow','rejected')
   and budget_v2.can_access_pricing_department(c.department_id,'read')
 ), materials as (
  select c.id comparison_id,c.comparison_no,c.title,c.comparison_date,c.status,c.department,
   case when route.stage='completed' then route.updated_at when route.stage is null then c.issued_at end issued_at,
   route.stage as item_stage,
   i.line_no,case when picked.alternative_description is null then i.item_code end item_code,
   coalesce(picked.alternative_description,i.description) description,picked.alternative_description,
   i.item_code original_item_code,i.description original_description,i.quantity,i.unit,
   picked.net_unit_price_sar,picked.supplier_names,item_state.approved,
   round(picked.net_unit_price_sar*i.quantity,2) line_total_sar
  from visible c
  join central_read.pricing_items() i on i.comparison_id=c.id
  left join budget_v2.pricing_line_routes route on (route.comparison_id,route.item_id)=(c.id,i.id)
  cross join lateral (
   select coalesce(route.stage in ('issue','completed'),c.status='approved') as approved
  ) item_state
  join lateral (
   -- An approved item always uses the exact awarded offer, including a selected alternative.
   select o.net_unit_price_sar,o.alternative_description,array[s.supplier_name_snapshot] supplier_names
   from budget_v2.pricing_offers o
   join budget_v2.pricing_comparison_suppliers s on s.id=o.comparison_supplier_id and s.comparison_id=c.id
   where item_state.approved and o.comparison_id=c.id and o.item_id=i.id and o.net_unit_price_sar>=0
    and o.id=case when route.stage is not null then route.selected_offer_id else (
     select a.offer_id from budget_v2.pricing_awards a where a.comparison_id=c.id and a.item_id=i.id
    ) end
   union all
   (
    -- Keep original quotes comparable. If none exist, present the cheapest alternative explicitly.
    select o.net_unit_price_sar,o.alternative_description,
     array_agg(distinct s.supplier_name_snapshot order by s.supplier_name_snapshot) supplier_names
    from budget_v2.pricing_offers o
    join budget_v2.pricing_comparison_suppliers s on s.id=o.comparison_supplier_id and s.comparison_id=c.id
    where not item_state.approved and o.comparison_id=c.id and o.item_id=i.id and o.net_unit_price_sar>=0
    group by o.net_unit_price_sar,o.alternative_description
    order by (o.alternative_description is not null),o.net_unit_price_sar,o.alternative_description
    limit 1
   )
  ) picked on true
  where (c.status<>'rejected' or (route.stage='completed' and nullif(btrim(route.po_reference),'') is not null))
   and (route.stage in ('creator','project','purchasing','finance','issue','completed')
    or (route.stage is null and c.status<>'line_workflow'))
   and (route.stage is not null or c.status not in ('approved','pending_approval')
    or c.purchasing_decisions is null or exists(
     select 1 from jsonb_array_elements(case when jsonb_typeof(c.purchasing_decisions)='array' then c.purchasing_decisions else '[]'::jsonb end) decision
     where decision->>'item_id'=i.id::text and decision->>'decision'='accepted'
    ))
 )
 select jsonb_build_object(
  'in_pricing',coalesce(jsonb_agg(to_jsonb(m)-'approved' order by m.comparison_date desc,m.comparison_id desc,m.line_no)
   filter(where not m.approved),'[]'::jsonb),
  'approved',coalesce(jsonb_agg(to_jsonb(m)-'approved' order by m.comparison_date desc,m.comparison_id desc,m.line_no)
   filter(where m.approved),'[]'::jsonb))
 into result from materials m;
 return result;
end
$function$;

CREATE OR REPLACE FUNCTION budget_v2.pricing_historical_report_source(p_filters jsonb)
 RETURNS TABLE(id bigint, item_id bigint, item_code text, description text, unit text, supplier_key text, supplier_name text, supplier_snapshot text, purchase_date date, purchase_voucher_no text, quantity numeric, unit_price numeric, currency text, department_id bigint, department_name text, main_group_id bigint, main_group text, sub_group_id bigint, sub_group text, source_filename text, source_row integer)
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE
 actor uuid := auth.uid();
 is_admin boolean;
 dept bigint := nullif(p_filters->>'department_id','')::bigint;
 starts date := nullif(p_filters->>'from_date','')::date;
 ends date := nullif(p_filters->>'to_date','')::date;
 main_id bigint := nullif(p_filters->>'main_group_id','')::bigint;
 sub_id bigint := nullif(p_filters->>'sub_group_id','')::bigint;
 needle text := nullif(lower(btrim(p_filters->>'search')),'');
BEGIN
 IF actor IS NULL THEN RAISE EXCEPTION 'Authentication required'; END IF;
 SELECT EXISTS (
  SELECT 1 FROM budget_v2.members m WHERE m.user_id=actor AND m.active
    AND (m.finance_admin OR m.system_admin)
 ) INTO is_admin;
 IF NOT is_admin AND NOT workspace_org_private.finance_solo_any() AND NOT EXISTS (
  SELECT 1 FROM budget_v2.pricing_members pm WHERE pm.user_id=actor AND pm.active AND pm.can_read
 ) THEN RAISE EXCEPTION 'Supplier Pricing read permission required'; END IF;
 IF starts > ends THEN RAISE EXCEPTION 'The start date must be on or before the end date'; END IF;
 IF dept IS NOT NULL AND NOT is_admin AND NOT workspace_org_private.finance_solo_pricing_department(dept) AND NOT EXISTS (
  SELECT 1 FROM budget_v2.portal_department_permissions x
  WHERE x.user_id=actor AND x.portal_code='supplier_pricing' AND x.department_id=dept AND x.can_view
 ) THEN RAISE EXCEPTION 'Department access denied'; END IF;

 RETURN QUERY
 WITH historic_visible AS MATERIALIZED (
  select * from central_read.pricing_historical_purchases()
 ), solo_departments AS MATERIALIZED (
  select distinct d.shared_department_id
  from workspace_org_private.company_departments d
  where workspace_org_private.finance_solo_pricing_department(d.shared_department_id)
 )
 SELECT h.id,h.item_id,i.item_code,i.description,
        CASE WHEN norm.unit_key IN ('pc','pcs','piece','pieces','piece (pc)') THEN 'Piece'
             ELSE norm.unit_key END,
        CASE WHEN h.supplier_id IS NOT NULL THEN 'id:'||h.supplier_id::text
             ELSE 'name:'||norm.supplier_key END,
        coalesce(nullif(btrim(s.name),''),nullif(btrim(h.supplier_name_snapshot),''),'Unknown supplier'),
        h.supplier_name_snapshot,h.purchase_date,h.purchase_voucher_no,h.quantity,h.unit_price,
        upper(btrim(h.currency)),h.department_id,d.name,
        i.main_group_id,mg.name,i.sub_group_id,sg.name,h.source_filename,h.source_row
 FROM (select * from historic_visible
 union all select h0.* from budget_v2.pricing_historical_purchases h0
 join solo_departments sd on sd.shared_department_id=h0.department_id
 where not exists(select 1 from historic_visible old where old.id=h0.id)) h
 JOIN budget_v2.pricing_item_master i ON i.id=h.item_id
 LEFT JOIN budget_v2.pricing_suppliers s ON s.id=h.supplier_id
 LEFT JOIN budget_v2.departments d ON d.id=h.department_id
 LEFT JOIN budget_v2.pricing_item_groups mg ON mg.id=i.main_group_id
 LEFT JOIN budget_v2.pricing_item_groups sg ON sg.id=i.sub_group_id
 CROSS JOIN LATERAL (
  SELECT nullif(lower(regexp_replace(btrim(h.unit),'[[:space:]]+',' ','g')),'') AS unit_key,
         coalesce(nullif(lower(regexp_replace(btrim(h.supplier_name_snapshot),'[[:space:]]+',' ','g')),''),'unknown') AS supplier_key
 ) norm
 WHERE (is_admin OR EXISTS (select 1 from solo_departments sd where sd.shared_department_id=h.department_id) OR EXISTS (
   SELECT 1 FROM budget_v2.portal_department_permissions x
   WHERE x.user_id=actor AND x.portal_code='supplier_pricing' AND x.department_id=h.department_id AND x.can_view
 ))
 AND (dept IS NULL OR h.department_id=dept)
 AND (starts IS NULL OR h.purchase_date>=starts)
 AND (ends IS NULL OR h.purchase_date<=ends)
 AND (main_id IS NULL OR i.main_group_id=main_id)
 AND (sub_id IS NULL OR i.sub_group_id=sub_id)
 AND (needle IS NULL OR strpos(lower(i.description),needle)>0 OR strpos(lower(i.item_code),needle)>0
      OR strpos(lower(h.supplier_name_snapshot),needle)>0 OR strpos(lower(s.name),needle)>0);
END
$function$;

CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pras_treasury_accounts(p_company uuid, p_page integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() or not exists(
    select 1 from pras_private.beneficiary_review_roles where company_id=p_company and user_id=auth.uid()
      and role_code in ('finance','treasury','accounting')
  ) then raise exception 'Treasury, Finance or Accounting access is required for this company' using errcode='42501'; end if;
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.created_at desc,q.id) from (
    select id,account_type,label,opening_sar::text as opening_sar,balance_sar::text as balance_sar,minimum_sar::text as minimum_sar,
      reserved_sar::text as reserved_sar,greatest(balance_sar+pras_private.overdraft_limit(id,(now() at time zone 'Asia/Riyadh')::date)-minimum_sar-reserved_sar,0)::text as available_sar,
      pras_private.overdraft_limit(id,(now() at time zone 'Asia/Riyadh')::date)::text as overdraft_limit_sar,greatest(-balance_sar,0)::text as overdraft_used_sar,
      evidence_reference,status,decision_note,created_at,(created_by<>auth.uid() or workspace_org_private.finance_solo_allowed(p_company,auth.uid())) as independent
    from pras_private.treasury_accounts where company_id=p_company and status<>'defined' order by created_at desc,id limit 26 offset p_page*25
  )q),'[]'::jsonb);
end;
$function$;

CREATE OR REPLACE FUNCTION pras_private.personal_core_actionable_ids()
 RETURNS TABLE(kind text, id uuid)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
with identity_ok as (
 select auth.uid() actor where public.budget_v2_pras_access() and pras_private.review_mfa_ok()
 and exists(select from budget_v2.members m where m.user_id=auth.uid() and m.active and m.removed_at is null and not m.system_admin)
), tasks as (
 select 'bank' kind,d.id from identity_ok i
 join pras_private.payment_request_submissions s on s.native_request
 join pras_private.payment_drafts d on d.id=s.draft_id and d.native_company_id=s.company_id and d.deleted_at is null and d.native_payment_kind is distinct from 'payroll'
 left join pras_private.bank_accounting_review ar on ar.draft_id=d.id
 left join pras_private.payment_executions pe on pe.draft_id=d.id
 where (s.status='pending_manager' and ((s.manager_id=i.actor and exists(select from pras_private.native_payment_manager_candidates(d) candidate where candidate=i.actor)) or (d.third_party_original_id is null and workspace_org_private.finance_solo_allowed(d.native_company_id,i.actor) and pras_private.native_payment_role(d,case when d.project_id is null then 'manager' else 'project' end,array['review']))))
 or ((s.status='pending_finance' or (s.status='pending_treasury' and s.treasury_account_id is null))
  and (d.created_by<>i.actor or (d.third_party_original_id is null and workspace_org_private.finance_solo_allowed(d.native_company_id,i.actor))) and pras_private.native_payment_role(d,'finance',array['approve'])
  and (pras_private.functional_draft_allowed(d.id,'initial_approval','new') or pras_private.functional_draft_allowed(d.id,'initial_approval','edit')))
 or (s.status='approved' and s.treasury_handoff_at is not null and s.bank_confirmed_at is null
  and (s.manager_id is null or s.bank_operation is not null) and d.payment_method='bank_transfer'
  and pras_private.native_payment_role(d,'finance',array['approve']) and (d.created_by<>i.actor or (d.third_party_original_id is null and workspace_org_private.finance_solo_allowed(d.native_company_id,i.actor)))
  and (s.treasury_handoff_by is distinct from i.actor or (d.third_party_original_id is null and workspace_org_private.finance_solo_allowed(d.native_company_id,i.actor))))
 or (s.bank_operator_id is null or s.bank_operator_id=i.actor or (d.third_party_original_id is null and workspace_org_private.finance_solo_allowed(d.native_company_id,i.actor))) and
  ((s.status='pending_treasury' and s.treasury_account_id is not null and (d.created_by<>i.actor or (d.third_party_original_id is null and workspace_org_private.finance_solo_allowed(d.native_company_id,i.actor)))
    and ((s.finance_by is distinct from i.actor and s.funding_selected_by is distinct from i.actor) or (d.third_party_original_id is null and workspace_org_private.finance_solo_allowed(d.native_company_id,i.actor)))
    and pras_private.native_payment_role(d,'bank',array['upload'])
    and (pras_private.functional_draft_allowed(d.id,'review','new') or pras_private.functional_draft_allowed(d.id,'review','edit')))
   or (s.status='approved' and pras_private.functional_draft_allowed(d.id,'review')
    and pras_private.payment_execution_actor(i.actor,d.created_by,s)
    and ((s.treasury_handoff_at is null and pras_private.native_payment_role(d,'bank',array['upload']))
     or (s.treasury_handoff_at is not null and s.bank_confirmed_at is not null and pras_private.native_payment_role(d,'bank',array['proof'])))))
 or (s.status='returned' and d.created_by=i.actor and pras_private.may_file_department_payment(d.native_company_id,d.origin_department_id,d.charged_department_id,d.project_id,'edit'))
 or (s.status='paid' and d.payment_method='bank_transfer' and (d.created_by<>i.actor or (d.third_party_original_id is null and workspace_org_private.finance_solo_allowed(d.native_company_id,i.actor))) and pe.draft_id is not null
   and coalesce(ar.status,'review')='review' and pras_private.functional_draft_allowed(d.id)
   and pras_private.native_payment_role(d,'accounting',array['post']))
 union all
 select 'cash',x.id from identity_ok i cross join pras_private.native_cash_requests x
 cross join lateral(select pras_private.native_cash_actor_role(x) role) r
 where (r.role='manager' and x.status='manager') or (r.role='treasury' and x.status='treasury')
 or (r.role='accounting' and x.status in('accounting_audit','accounting_posting'))
 or (r.role='finance' and x.status='finance')
 or (r.role='creator' and x.status='returned' and x.created_by=i.actor
  and pras_private.may_file_department_payment(x.company_id,x.origin_department_id,x.department_id,x.project_id,'edit'))
 union all
 select 'payroll',r.draft_id from identity_ok i cross join pras_private.native_payroll_reviews r
 left join pras_private.native_payroll_processing x on x.draft_id=r.draft_id and x.attempt=r.attempt
 where r.status='pending_finance'
 and not exists(select from pras_private.native_payroll_reviews newer where newer.draft_id=r.draft_id and newer.attempt>r.attempt)
 and ((x.draft_id is null and pras_private.native_payroll_independent_scope(r.draft_id,r.attempt,i.actor,'finance/approve'))
  or (x.stage='funded' and (x.officer_id=i.actor or workspace_org_private.finance_solo_allowed(r.company_id,i.actor)) and pras_private.native_payroll_independent_scope(r.draft_id,r.attempt,i.actor,'bank/upload'))
  or (x.stage='handed_off' and (x.officer_id<>i.actor or workspace_org_private.finance_solo_allowed(r.company_id,i.actor)) and pras_private.native_payroll_independent_scope(r.draft_id,r.attempt,i.actor,'finance/approve'))
  or (x.stage='bank_verified' and (x.officer_id=i.actor or workspace_org_private.finance_solo_allowed(r.company_id,i.actor)) and pras_private.native_payroll_independent_scope(r.draft_id,r.attempt,i.actor,'bank/proof'))
  or (x.stage='paid' and (i.actor not in(x.officer_id,x.finance_id,x.verified_by) or workspace_org_private.finance_solo_allowed(r.company_id,i.actor))
   and pras_private.native_payroll_independent_scope(r.draft_id,r.attempt,i.actor,'accounting/post')))
 union all
 select 'payroll',l.draft_id from identity_ok i cross join pras_private.native_payroll_review_lines l
 join pras_private.native_payroll_reviews r using(draft_id,attempt,company_id)
 where ((l.manager_id=i.actor and exists(select from pras_private.native_payroll_manager_candidates(l.company_id,l.department_id,r.created_by) m where m=i.actor)) or pras_private.payroll_solo_manager(l.company_id,l.department_id,i.actor)) and l.status='pending' and r.status='pending_manager'
 union all
 select 'funding',r.id from identity_ok cross join pras_private.cash_funding_requests r
 where cardinality(pras_private.cash_funding_actions(r))>0
 union all
 select 'opening',(a->>'id')::uuid from identity_ok
 cross join lateral jsonb_array_elements(case when exists(select from pras_private.treasury_accounts a where a.status in ('pending_finance','returned')) then public.budget_v2_pras_central_opening_worklist() else '[]'::jsonb end) c
 cross join lateral jsonb_array_elements(c->'accounts') a
 where coalesce((a->>'can_decide')::boolean,false) or
   (a->>'status'='returned' and coalesce((a->>'can_submit')::boolean,false))
 union all
 select 'adjustment',(r->>'id')::uuid from identity_ok
 cross join lateral jsonb_array_elements(case when exists(select from pras_private.balance_adjustments a where a.status in ('pending_finance','accounting_queue')) then public.budget_v2_pras_balance_adjustment_workspace() else '[]'::jsonb end) c
 cross join lateral jsonb_array_elements(c->'rows') r
 where coalesce((r->>'can_decide')::boolean,false) or coalesce((r->>'can_post')::boolean,false)
 union all
 select 'interbank',t.id from identity_ok i cross join pras_private.native_interbank t
 where (i.actor not in(t.bank_by,coalesce(t.finance_by,t.bank_by),coalesce(t.final_by,t.bank_by),coalesce(t.reviewer_by,t.bank_by)) or workspace_org_private.finance_solo_allowed(t.company_id,i.actor))
 and case t.state when 'finance' then pras_private.native_interbank_role(t.company_id,'finance','approve')
 when 'final' then pras_private.native_interbank_role(t.company_id,'final','approve')
 when 'treasury' then pras_private.native_interbank_role(t.company_id,'treasury','add')
 when 'accounting' then pras_private.native_interbank_role(t.company_id,'accounting','post') else false end
 union all
 select 'collection',t.id from identity_ok i cross join pras_private.native_bank_collections t
 where (t.submitted_by<>i.actor or workspace_org_private.finance_solo_allowed(t.company_id,i.actor)) and case t.state
 when 'finance' then pras_private.native_collection_role(t.company_id,'finance','approve')
 when 'accounting' then (t.finance_by is distinct from i.actor or workspace_org_private.finance_solo_allowed(t.company_id,i.actor)) and pras_private.native_collection_role(t.company_id,'accounting','post')
 else false end

)
select distinct t.kind,t.id from tasks t
$function$;
CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pricing_my_comparisons()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$ declare j jsonb;begin
 if not exists(select 1 from budget_v2.pricing_members where user_id=auth.uid() and active and can_read) and not (public.budget_v2_my_pricing_assignments() @> '[{"portal":"pricing","role_code":"entry","permission_code":"add"}]'::jsonb) then raise exception 'Read permission required';end if;
 if workspace_org_private.finance_solo_any() then
  return (select coalesce(jsonb_agg(jsonb_build_object('id',id,'comparison_no',comparison_no,'title',title,'comparison_date',comparison_date,'status',status,'return_reason',return_reason,'submitted_at',submitted_at,'approved_at',approved_at,
   'review_decision',review_decision,'review_recommendation',review_recommendation,'final_decision',final_decision,'final_decision_reason',final_decision_reason,'reviewed_at',reviewed_at,'final_decided_at',final_decided_at) order by created_at desc),'[]'::jsonb)
   from central_read.pricing_comparisons() c where workspace_org_private.finance_solo_allowed(workspace_org_private.pricing_company_for_record(c.project_id,c.department_id),auth.uid()));
 end if;
 select coalesce(jsonb_agg(x.value||jsonb_build_object(
  'review_decision',c.review_decision,'review_recommendation',c.review_recommendation,
  'final_decision',c.final_decision,'final_decision_reason',c.final_decision_reason,
  'reviewed_at',c.reviewed_at,'final_decided_at',c.final_decided_at
 ) order by c.created_at desc),'[]'::jsonb) into j
 from jsonb_array_elements(public.budget_v2_pricing_my_comparisons_unscoped()) x(value)
 join central_read.pricing_comparisons() c on c.id=(x.value->>'id')::bigint
 where (budget_v2.can_access_pricing_department(c.department_id,'read') or (c.created_by=auth.uid() and public.budget_v2_my_pricing_assignments() @> '[{"portal":"pricing","role_code":"entry","permission_code":"add"}]'::jsonb and workspace_org_private.pricing_independent_visible(c.id,false)));
 return j;
end $function$;
CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pricing_workspace_list(p_scope text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare visible jsonb; result jsonb;
begin
 if p_scope is null or p_scope not in ('active','mine','submitted','archive','all','mine_all') then
  raise exception 'Choose Active, Mine, Submitted, Archive, All or Mine All';
 end if;
 if not exists(select 1 from budget_v2.members m join budget_v2.pricing_members p using(user_id)
   where m.user_id=auth.uid() and m.active and p.active and p.can_read) and not (public.budget_v2_my_pricing_assignments() @> '[{"portal":"pricing","role_code":"entry","permission_code":"add"}]'::jsonb) then
  raise exception 'Supplier Pricing read permission required' using errcode='42501';
 end if;
 if p_scope='all' and not budget_v2.pricing_workflow_supervisor(auth.uid()) and not workspace_org_private.finance_solo_any() then
  raise exception 'Workflow supervisor access is required for All Comparisons' using errcode='42501';
 end if;
 visible:=case when p_scope='submitted' then public.budget_v2_pricing_my_submissions() else public.budget_v2_pricing_my_comparisons() end;
 select coalesce(jsonb_agg(x.value||jsonb_build_object('created_by_current_user',c.created_by=auth.uid(),'is_preliminary',c.is_preliminary,'preliminary_review_state',pre.state,'current_recipients',coalesce(targets.names,'[]'::jsonb))||case when p_scope in ('all','mine_all')
   then budget_v2.pricing_current_comparison_progress(c.id,false) else '{}'::jsonb end
   ||case when p_scope='archive' then jsonb_build_object('archived_at',coalesce(closure.closed_at,modern.closed_at,c.approved_at,c.final_decided_at,c.updated_at),'po_issued',rd.issued_at is not null or exists(
     select 1 from budget_v2.pricing_line_routes issued where issued.comparison_id=c.id
      and issued.stage='completed' and issued.po_reference is not null),'closure_note',closure.note) else '{}'::jsonb end order by
   case when p_scope='archive' then coalesce(closure.closed_at,modern.closed_at,c.approved_at,c.final_decided_at,c.updated_at) end desc nulls last,
   x.ordinality),'[]'::jsonb)
 into result
 from jsonb_array_elements(visible) with ordinality x(value,ordinality)
 join central_read.pricing_comparisons() c on c.id=(x.value->>'id')::bigint
 left join budget_v2.pricing_preliminary_reviews pre on c.id=pre.comparison_id and c.is_preliminary
 left join budget_v2.pricing_review_rounds rd on (rd.comparison_id,rd.submitted_at)=(c.id,c.submitted_at)
 left join lateral (
   select jsonb_agg(jsonb_build_object('name',names.display,'sent_at',names.sent_at) order by names.display,names.sent_at) as names
   from (
    select coalesce(nullif(btrim(m.display_name),''),nullif(btrim(m.username),'')) as display,max(people.sent_at) as sent_at
    from (
     select pre.recipient as id,pre.updated_at as sent_at where pre.state='in_review'
     union all
     select r.recipient_id,r.updated_at from budget_v2.pricing_line_routes r
     where not c.is_preliminary and c.status='line_workflow' and r.comparison_id=c.id
       and r.stage in ('project','purchasing','finance','issue')
     union all
     select unnest(c.reviewer_ids),c.submitted_at where not c.is_preliminary and c.status='submitted'
    ) people
    join budget_v2.members m on m.user_id=people.id and m.active
    where c.created_by=auth.uid() or budget_v2.pricing_workflow_supervisor(auth.uid()) or workspace_org_private.finance_solo_allowed(workspace_org_private.pricing_company_for_record(c.project_id,c.department_id),auth.uid())
    group by m.user_id,m.display_name,m.username
   ) names
   where names.display is not null
 ) targets on p_scope in ('active','mine','all','mine_all')
 left join lateral (
   select a.details->>'reason' as note,a.created_at as closed_at from budget_v2.pricing_audit_log a
   where p_scope='archive' and a.entity_type='comparison' and a.entity_id=c.id and a.action='pricing_creator_closed_rejected'
   order by a.id desc limit 1
 ) closure on true
 left join lateral (
  select max(r.updated_at) as closed_at from budget_v2.pricing_line_routes r
  where r.comparison_id=c.id and r.stage='completed' and r.po_reference is not null
 ) modern on p_scope='archive' and c.status='approved'
 where coalesce(pre.state,'') not in ('archived','budget_reference')
   and (p_scope not in ('mine','mine_all') or c.created_by=auth.uid())
   and (p_scope<>'archive' or c.status<>'approved' or rd.finance_outcome is distinct from 'approved' or rd.issued_at is not null)
   and (p_scope in ('all','mine_all') or (p_scope='archive')=(c.status in ('approved','rejected')));
 return result;
end
$function$;
CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pricing_line_inbox_stages()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare caps jsonb;
begin
 if workspace_org_private.pricing_uses_scoped_roles() then
  caps:=public.budget_v2_pricing_access();
  return (select coalesce(jsonb_agg(k order by pos),'[]'::jsonb)
   from (values ('creator',1),('project',2),('purchasing',3),('finance',4),('issue',5),('completed',6)) t(k,pos)
   where case k
    when 'creator' then coalesce((caps->'permissions'->>'can_add')::boolean,false) or coalesce((caps->'permissions'->>'can_edit')::boolean,false)
    when 'project' then coalesce((caps->>'scoped_technical')::boolean,false)
    when 'purchasing' then coalesce((caps->'permissions'->>'can_review')::boolean,false)
    when 'finance' then coalesce((caps->'permissions'->>'can_approve')::boolean,false) or coalesce((caps->>'scoped_finance_return')::boolean,false)
    when 'issue' then coalesce((caps->'permissions'->>'can_issue')::boolean,false)
    when 'completed' then workspace_org_private.finance_solo_any()
    else false end);
 end if;
 return (select coalesce(jsonb_agg(stages.stage order by stages.position),'[]')
 from (values ('creator',1),('project',2),('purchasing',3),('finance',4),('issue',5),('completed',6)) stages(stage,position)
 where budget_v2.pricing_workflow_supervisor(auth.uid()) or case stages.stage
  when 'project' then public.budget_v2_pricing_project_manager_access()
  when 'issue' then public.budget_v2_pricing_line_inbox_access()
  else exists (
   select 1 from budget_v2.members m join budget_v2.pricing_members p using(user_id)
   where m.user_id=auth.uid() and m.active and p.active and p.can_read
    and case stages.stage
     when 'creator' then (p.can_add or p.can_edit or m.system_admin)
      and (m.system_admin or exists(select 1 from budget_v2.member_department_access a
       where a.user_id=m.user_id and (a.can_add or a.can_edit)))
     when 'purchasing' then p.can_enter and p.can_review
      and ((m.finance_admin and m.system_admin) or exists(select 1 from budget_v2.member_department_access a
       where a.user_id=m.user_id and a.can_view and a.can_review))
     when 'finance' then p.can_approve
      and ((m.finance_admin and m.system_admin) or exists(select 1 from budget_v2.member_department_access a
       where a.user_id=m.user_id and a.can_final_approve
         and (m.finance_admin or a.role_code='final_approver')))
    end
  ) end);
end;
$function$;

CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pricing_comparison_activity(p_comparison_id bigint, p_offset integer DEFAULT 0)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 with access as (
  select c.*,auth.uid() as viewer,
   (budget_v2.pricing_workflow_supervisor(auth.uid()) or workspace_org_private.finance_solo_allowed(workspace_org_private.pricing_company_for_record(c.project_id,c.department_id),auth.uid()) or (c.created_by=auth.uid()
      and budget_v2.can_access_pricing_department(c.department_id,'read')
      and exists(select 1 from budget_v2.pricing_members pm where pm.user_id=auth.uid() and pm.active and pm.can_read))) as owner_or_supervisor,
   exists(select 1 from budget_v2.pricing_preliminary_reviews p where p.comparison_id=c.id
    and p.recipient=auth.uid() and p.state in ('in_review','awaiting_link')
    and budget_v2.pricing_preliminary_recipient(c,c.created_by,auth.uid(),p.recipient_role)) as preliminary_reviewer
  from central_read.pricing_comparisons() c
  where c.id=p_comparison_id and exists(select 1 from budget_v2.members m where m.user_id=auth.uid() and m.active)
 ), visible_lines as (
  select r.item_id from access a join budget_v2.pricing_line_routes r on r.comparison_id=a.id
  where a.owner_or_supervisor or (r.stage in ('project','purchasing','finance','issue')
   and (r.recipient_id is null or r.recipient_id=a.viewer)
   and budget_v2.pricing_line_can_act(a.viewer,r.item_id,r.stage,a.project_id,a.department_id,a.created_by,r.finance_actor))
 ), events as (
  select e.id,1 as source,e.recorded_at as at,e.actor_id,e.action,e.from_stage,e.to_stage,i.line_no,
   e.action='resubmit' and (e.event_data->>'prior_specification' is distinct from e.event_data->>'specification') as specification_changed,
   case when jsonb_typeof(e.event_data->'revised_prices')='array' then jsonb_array_length(e.event_data->'revised_prices') else 0 end as price_edits,
   nullif(e.event_data->>'recipient_id','') as recipient,
   e.event_data#>>'{role_mode,role_owner_id}' as role_owner,e.event_data#>>'{role_mode,acting_role}' as acting_role
  from visible_lines v join budget_v2.pricing_line_route_events e on e.item_id=v.item_id
  join central_read.pricing_items() i on i.id=e.item_id
  union all
  select b.id,0,b.created_at,b.actor,b.action,null,null,null,false,0,b.details->>'recipient',b.details->>'role_owner_id',b.details->>'role'
  from access a join budget_v2.pricing_audit_log b on b.entity_type='comparison' and b.entity_id=a.id
  where (a.owner_or_supervisor or a.preliminary_reviewer or exists(select 1 from visible_lines)) and (
   b.action in ('preliminary_review_send','preliminary_review_approve','preliminary_review_return','preliminary_review_withdraw',
    'preliminary_review_link','preliminary_review_budget','preliminary_review_archive','preliminary_review_reopen',
    'submitted','approved','returned','rejected','preliminary_linked_to_customer_po','pricing_creator_closed_rejected','finance_created_on_behalf')
   or b.action='created' and (
    b.created_at>a.submitted_at or exists(select 1 from budget_v2.pricing_audit_log old
     where old.entity_type='comparison' and old.entity_id=a.id and old.action in ('submitted','preliminary_review_send')
      and (old.created_at,old.id)<(b.created_at,b.id))
   )
  )
 ), page as (
  select events.* from events order by at desc,source desc,id desc
  limit 26 offset greatest(coalesce(p_offset,0),0)
 )
 select jsonb_build_object('has_more',(select count(*)>25 from page),'events',coalesce((
  select jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
    'at',p.at,'actor',coalesce(nullif(m.display_name,''),m.username,'Former user'),
    'action',p.action,'from_stage',p.from_stage,'to_stage',p.to_stage,'line',p.line_no,
    'specification_changed',p.specification_changed,'price_edits',p.price_edits,
    'recipient',coalesce(nullif(dest.display_name,''),dest.username),
    'role_owner',coalesce(nullif(role_owner.display_name,''),role_owner.username),
    'acting_role',p.acting_role
  )) order by p.at desc,p.source desc,p.id desc)
  from (select * from page order by at desc,source desc,id desc limit 25) p
  left join budget_v2.members m on m.user_id=p.actor_id
  left join budget_v2.members dest on dest.user_id::text=p.recipient
  left join budget_v2.members role_owner on role_owner.user_id::text=p.role_owner
 ),'[]'::jsonb))
$function$;


-- Section: 08-composite-compatibility.sql
-- Preserve the private view and composite return type after additive budget columns.
create or replace view central_read.budgets with (security_barrier=true) as
 select b.* from project_budget_live.budgets b
 where central_read.budget_ok(b.source_order_id,b.department_ids,false);
revoke all on central_read.budgets from public,anon,authenticated;

