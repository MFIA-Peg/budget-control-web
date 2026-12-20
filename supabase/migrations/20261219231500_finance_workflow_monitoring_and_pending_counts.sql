begin;
-- Do not invent stage timestamps for historical rows.
ALTER TABLE project_budget_live.master_requests ADD COLUMN stage_entered_at timestamptz;
ALTER TABLE project_budget_live.master_requests ALTER COLUMN stage_entered_at SET DEFAULT clock_timestamp();
UPDATE project_budget_live.master_requests
SET stage_entered_at=created_at
WHERE stage_entered_at IS NULL AND state='department' AND version=1;

CREATE FUNCTION project_budget_live.stamp_master_request_stage_entry()
RETURNS trigger LANGUAGE plpgsql SET search_path='' AS $$
BEGIN
  IF NEW.state IS DISTINCT FROM OLD.state THEN
    NEW.stage_entered_at:=pg_catalog.clock_timestamp();
  ELSE
    NEW.stage_entered_at:=OLD.stage_entered_at;
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION project_budget_live.stamp_master_request_stage_entry() FROM PUBLIC, anon, authenticated;
CREATE TRIGGER stamp_master_request_stage_entry
BEFORE UPDATE ON project_budget_live.master_requests
FOR EACH ROW EXECUTE FUNCTION project_budget_live.stamp_master_request_stage_entry();

CREATE FUNCTION project_budget_live.finance_monitor_budget_rows()
RETURNS TABLE(company_id uuid,company text,department text,reference text,work_type text,stage text,owner text,waiting_since timestamptz,due_date date)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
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
                         WHEN 'procurement_reviewed' THEN 'Finance Approval' ELSE 'Initiator Correction' END) ||
             CASE WHEN ev.action='return' THEN ' (Returned)' ELSE '' END AS st,
           CASE b.stage WHEN 'submitted' THEN 'Department Manager (role)' WHEN 'reviewed' THEN 'Procurement Manager (role)'
                        WHEN 'procurement_reviewed' THEN 'Finance Manager (role)'
                        ELSE COALESCE(NULLIF(btrim(m.display_name),''),'Initiator (role)') END AS own,
           ev.at AS since
    FROM project_budget_live.budgets b
    LEFT JOIN LATERAL (
      SELECT e.action,e.at
      FROM project_budget_live.events e
      WHERE e.budget_id=b.id AND e.version<=b.version
        AND e.action IN ('submit','review','review_second','approve','return','reopen','archive')
      ORDER BY e.version DESC,e.id DESC LIMIT 1
    ) ev ON TRUE
    LEFT JOIN budget_v2.members m ON m.user_id=b.created_by AND m.active AND m.removed_at IS NULL
    WHERE b.stage IN ('submitted','reviewed','procurement_reviewed') OR (b.stage='draft' AND ev.action='return')
  ), flow AS (SELECT * FROM masters UNION ALL SELECT * FROM budgets)
  SELECT f.co,c.name::text,d.name::text,f.ref,f.typ,f.st,f.own,f.since,NULL::date
  FROM flow f
  JOIN workspace_org_private.company_departments cd ON cd.company_id=f.co AND cd.shared_department_id=f.dep
  JOIN budget_v2.departments d ON d.id=cd.shared_department_id
  JOIN pras_private.companies c ON c.id=f.co
  WHERE project_budget_live.workflow_role_allowed(f.co,project_budget_live.workflow_company_department(f.co,'finance'),'approver','approve');
END;
$$;
REVOKE ALL ON FUNCTION project_budget_live.finance_monitor_budget_rows() FROM PUBLIC, anon, authenticated;

-- Telemetry only: stage entry timestamp for future vendor requests; no historical writes.
alter table workspace_org_private.vendor_registration_requests add column stage_entered_at timestamptz;
alter table workspace_org_private.vendor_registration_requests alter column stage_entered_at set default clock_timestamp();
create function workspace_org_private.vendor_monitor_mark_stage_entry()
returns trigger language plpgsql set search_path='' as $$
begin
 if old.state is distinct from new.state then new.stage_entered_at:=clock_timestamp();end if;
 return new;
end $$;
revoke all on function workspace_org_private.vendor_monitor_mark_stage_entry() from public,anon,authenticated;
create trigger vendor_monitor_mark_stage_entry before update of state on workspace_org_private.vendor_registration_requests
 for each row execute function workspace_org_private.vendor_monitor_mark_stage_entry();

-- Read-only Supplier Pricing contribution to the Finance workflow monitor.
create or replace function workspace_org_private.finance_monitor_pricing_rows(p_company uuid default null)
returns table(company_id uuid,company text,department text,reference text,work_type text,stage text,owner text,waiting_since timestamptz,due_date date)
language sql stable
set search_path=''
as $function$
with finance_company as materialized (
 select distinct a.company_id
 from jsonb_to_recordset(public.budget_v2_my_pricing_assignments()) a(portal text,company_id uuid,role_code text,permission_code text)
 where a.portal='pricing' and a.role_code='approver' and a.permission_code='approve'
 and (p_company is null or a.company_id=p_company)
),
scoped_comparison as materialized (
 select c.*, f.company_id
 from budget_v2.pricing_comparisons c
 join finance_company f on f.company_id=workspace_org_private.pricing_company_for_record(c.project_id,c.department_id)
 where c.status not in ('cancelled','rejected')
),
tasks as (
 select c.company_id,c.department_id,c.comparison_no||' · Line '||i.line_no::text as reference,
 'Comparison item'::text work_type,
 case when ex.action='not_executed' then 'PO not executed'
  when r.stage='project' then 'Technical review'
  when r.stage='purchasing' then 'Procurement review'
  when r.stage='finance' then 'Finance approval'
  when r.stage='issue' then 'Vendor PO issuance'
  else 'Returned to creator' end stage,
 case when ex.action='not_executed' then workspace_org_private.pricing_po_exception_owner(r.item_id)
      when r.stage='creator' then coalesce(r.recipient_id,c.created_by)
      else r.recipient_id end owner_id,
 false multiple_owners,
 case when ex.action in ('not_executed','resume_issue') then greatest(ex.recorded_at,entered.recorded_at) else entered.recorded_at end waiting_since
 from scoped_comparison c
 join budget_v2.pricing_line_routes r on r.comparison_id=c.id
 join budget_v2.pricing_items i on i.id=r.item_id and i.comparison_id=c.id
 left join lateral (
   select e.recorded_at from budget_v2.pricing_line_route_events e
   where e.item_id=r.item_id and e.to_stage=r.stage and e.from_stage is distinct from e.to_stage
   order by e.id desc limit 1
 ) entered on true
 left join lateral (
   select e.action,e.recorded_at from budget_v2.pricing_line_route_events e
   where e.item_id=r.item_id and e.action in ('not_executed','resume_issue')
   order by e.id desc limit 1
 ) ex on r.stage='issue'
 where r.stage in ('project','purchasing','finance','issue','creator')

 union all
 select c.company_id,c.department_id,c.comparison_no,'Preliminary comparison'::text,
 case p.state when 'in_review' then 'Preliminary review' when 'awaiting_link' then 'Awaiting client order or budget link' else 'Returned to creator' end,
 case when p.state='returned' then c.created_by else p.recipient end,
 false,p.updated_at
 from scoped_comparison c join budget_v2.pricing_preliminary_reviews p on p.comparison_id=c.id
 where c.is_preliminary and p.state in ('in_review','awaiting_link','returned')

 union all
 select c.company_id,c.department_id,c.comparison_no,'Comparison'::text,
 case c.status when 'submitted' then 'Procurement review' when 'pending_approval' then 'Finance approval'
  when 'approved' then 'Vendor PO issuance' else 'Returned to creator' end,
 case c.status when 'submitted' then case when cardinality(c.reviewer_ids)=1 then c.reviewer_ids[1] end
  when 'returned' then c.created_by else null end,
 coalesce(c.status='submitted' and cardinality(c.reviewer_ids)>1,false),
 case c.status when 'submitted' then c.submitted_at when 'pending_approval' then coalesce(rr.preliminary_at,c.reviewed_at)
  when 'approved' then rr.final_at else c.returned_at end
 from scoped_comparison c
 left join budget_v2.pricing_review_rounds rr on rr.comparison_id=c.id and rr.submitted_at=c.submitted_at
 where not c.is_preliminary and c.status in ('submitted','pending_approval','returned','approved')
 and (c.status<>'approved' or (rr.finance_outcome='approved' and rr.issued_at is null and rr.po_reference is null))
 and not exists(select from budget_v2.pricing_line_routes r where r.comparison_id=c.id)

 union all
 select r.company_id,r.department_id,'Vendor request '||r.id::text,'Vendor registration'::text,
 case r.state when 'review' then 'Procurement review' when 'finance' then 'Finance approval' else 'Returned to creator' end,
 case when r.state='returned' then r.created_by else null end,false,
 coalesce(r.stage_entered_at,case r.state when 'review' then case when r.request_revision=1 then r.created_at end
              when 'finance' then r.reviewed_at else coalesce(r.decided_at,r.reviewed_at) end)
 from workspace_org_private.vendor_registration_requests r join finance_company f on f.company_id=r.company_id
 where r.state in ('review','finance','returned')
)
select t.company_id,co.name,coalesce(dep.name,'Unspecified department'),t.reference,t.work_type,t.stage,
 case when t.multiple_owners then 'Multiple assigned reviewers'
      when t.owner_id is null and t.work_type='Vendor registration' and t.stage='Procurement review' then 'Procurement Manager (role)'
      when t.owner_id is null and t.work_type='Vendor registration' and t.stage='Finance approval' then 'Finance Manager (role)'
      when t.owner_id is null then 'Unassigned'
      else coalesce(nullif(btrim(m.display_name),''),'Assigned (name unavailable)') end,
 t.waiting_since,null::date
from tasks t
join budget_v2.shared_companies co on co.id=t.company_id
left join budget_v2.departments dep on dep.id=t.department_id
left join budget_v2.members m on m.user_id=t.owner_id
$function$;
revoke all on function workspace_org_private.finance_monitor_pricing_rows(uuid) from public,anon,authenticated;


create or replace function pras_private.finance_workflow_monitor_rows(p_company uuid default null)
returns table(company_id uuid, company text, department text, reference text, work_type text,
 stage text, owner text, waiting_since timestamptz, due_date date)
language sql stable set search_path='' as $$
with scope as materialized (
 select distinct a.company_id,a.department_id
 from pras_private.payment_company_departments a join pras_private.central_effective e
 on e.company_id=a.company_id and e.department_id=a.department_id::text and e.member=auth.uid()
 and e.portal='pras' and e.path=a.company_id::text||'/'||a.department_id::text||'/pras/finance/approve'
 where a.active and (p_company is null or a.company_id=p_company)
 and public.budget_v2_pras_access() and pras_private.review_mfa_ok()
 and exists(select from budget_v2.members m where m.user_id=auth.uid() and m.active and m.removed_at is null and not m.system_admin)
), cos as (select distinct a.company_id,c.name from scope a join pras_private.companies c on c.id=a.company_id)
select s.company_id,c.name,dep.name,s.reference,
 case when d.native_payment_kind='payroll' then 'Payroll bank payment' else 'Bank payment' end,
 b.stage,
 case b.stage when 'pending_manager' then coalesce(mm.display_name,'Department Manager (unassigned)')
  when 'pending_finance' then 'Finance Manager (role queue)'
  when 'pending_treasury' then coalesce(bo.display_name,'Bank Officer (role queue)')
  when 'finance_funding_selection' then 'Finance Manager (role queue)'
  when 'portal_final_approval' then 'Final Approver (role queue)'
  when 'portal_final_return_to_finance' then coalesce(fc.display_name,'Finance Manager (unassigned)')
  when 'bank_execution_external_proof' then coalesce(bo.display_name,'Bank Officer (role queue)')
  when 'bank_execution_proof' then coalesce(bo.display_name,'Bank Officer (role queue)')
  when 'bank_handoff' then coalesce(bo.display_name,'Bank Officer (role queue)')
  when 'bank_confirmation' then 'Finance Manager (role queue)'
  when 'bank_execution_or_final_evidence' then coalesce(bo.display_name,'Bank Officer / Final Approver (role queue)')
  when 'accounting_posting' then 'Accounting (role queue)'
  when 'pending_executive' then 'Final Approver (role queue)'
  when 'pending_executive_second' then 'Final Approver (role queue)'
  when 'returned' then coalesce(cr.display_name,'Requester (unassigned)')
  else 'Role not recorded' end,
 case b.stage when 'pending_manager' then s.submitted_at when 'pending_finance' then s.manager_approved_at
   when 'portal_final_return_to_finance' then case when fe.action='return' then fe.recorded_at end
   when 'portal_final_approval' then case when fe.action='resubmit' then fe.recorded_at when fe.action is null then s.bank_confirmed_at end
   when 'bank_execution_external_proof' then case when fin.stage='approve' then fe.recorded_at when fin.stage='not_required' then s.bank_confirmed_at end
   when 'bank_execution_proof' then s.bank_confirmed_at
   when 'bank_confirmation' then s.treasury_handoff_at when 'bank_execution_or_final_evidence' then s.bank_confirmed_at
   when 'accounting_posting' then pe.recorded_at end,
 d.due_date
from pras_private.payment_request_submissions s
join pras_private.payment_drafts d on d.id=s.draft_id and d.native_company_id=s.company_id
join scope k on k.company_id=s.company_id and k.department_id=d.charged_department_id
join cos c on c.company_id=s.company_id join pras_private.departments dep on dep.id=k.department_id
left join budget_v2.members mm on mm.user_id=s.manager_id
left join budget_v2.members cr on cr.user_id=d.created_by
left join budget_v2.members bo on bo.user_id=s.bank_operator_id
left join budget_v2.members fc on fc.user_id=s.bank_confirmed_by
left join pras_private.payment_executions pe on pe.draft_id=s.draft_id
left join pras_private.bank_accounting_review ar on ar.draft_id=s.draft_id
left join lateral (select e.action,e.recorded_at from pras_private.bank_final_review_events e
 where s.single_external_bank_executive and s.status='approved' and e.draft_id=d.id and e.bank_confirmed_at=s.bank_confirmed_at
 order by e.id desc limit 1) fe on true
cross join lateral (select case when s.single_external_bank_executive and s.bank_confirmed_at is not null
 and s.status='approved' then pras_private.portal_final_review_state(s) end stage) fin
cross join lateral (select case
  when s.status='pending_treasury' and s.treasury_account_id is null then 'finance_funding_selection'
  when s.status='approved' and s.treasury_handoff_at is null then 'bank_handoff'
  when s.status='approved' and s.bank_confirmed_at is null then 'bank_confirmation'
  when s.status='approved' and fin.stage='pending' then 'portal_final_approval'
  when s.status='approved' and fin.stage='return' then 'portal_final_return_to_finance'
  when s.status='approved' and fin.stage in('approve','not_required') then 'bank_execution_external_proof'
  when s.status='approved' and not s.single_external_bank_executive then 'bank_execution_proof'
  when s.status='approved' then 'bank_execution_or_final_evidence'
  when s.status='paid' then 'accounting_posting' else s.status end stage) b
where s.native_request and d.deleted_at is null and d.native_payment_kind is distinct from 'payroll' and (s.status in('pending_manager','pending_finance','pending_treasury','pending_executive','pending_executive_second','returned','approved')
 or (s.status='paid' and pe.draft_id is not null and coalesce(ar.status,'review')='review'))
union all
select x.company_id,c.name,dep.name,x.id::text,'Cash payment',x.status,
 case when x.status in('manager','pending_manager') then coalesce(mm.display_name,'Department Manager (unassigned)')
 when x.status in('returned','draft') then coalesce(cr.display_name,'Requester (unassigned)')
 when x.status in('treasury','pending_treasury') then 'Cash Custodian (role queue)'
 when x.status in('finance','pending_finance') then 'Finance Manager (role queue)'
 when x.status in('accounting_audit','accounting_posting','accounting_post') then 'Accounting (role queue)'
 else 'Role not recorded' end,
 ev.recorded_at,null::date
from pras_private.native_cash_requests x join scope k on k.company_id=x.company_id and k.department_id=x.department_id
join cos c on c.company_id=x.company_id join pras_private.departments dep on dep.id=x.department_id
left join budget_v2.members mm on mm.user_id=x.manager_id
left join budget_v2.members cr on cr.user_id=x.created_by
left join lateral (select e.recorded_at from pras_private.native_cash_events e
 where e.request_id=x.id and e.status=x.status and e.from_status is distinct from e.status
 order by e.version desc limit 1) ev on true
where x.status in('manager','treasury','accounting_audit','finance','accounting_posting','returned')
union all
select x.company_id,c.name,null,x.id::text,'Internal bank transfer',x.state,
 case x.state when 'finance' then 'Finance Manager (role queue)' when 'final' then 'Final Approver (role queue)'
 when 'treasury' then 'Treasury Reviewer (role queue)' else 'Accounting (role queue)' end,
 case x.state when 'finance' then x.created_at when 'final' then x.approved_at
 when 'treasury' then x.approved_at when 'accounting' then ev.recorded_at end,null::date
from pras_private.native_interbank x join cos c on c.company_id=x.company_id
left join pras_private.native_interbank_events ev on ev.transfer_id=x.id and ev.stage='treasury' and ev.action='confirm_execution'
where x.state in('finance','final','treasury','accounting')
union all
select x.company_id,c.name,null,x.id::text,'Incoming bank collection',x.state,
 case x.state when 'finance' then 'Finance Manager (role queue)' else 'Accounting (role queue)' end,
 case x.state when 'finance' then x.submitted_at else x.finance_at end,null::date
from pras_private.native_bank_collections x join cos c on c.company_id=x.company_id
where x.state in('finance','accounting')

union all
select f.company_id,c.name,dep.name,coalesce(f.reference,f.id::text),'Cash funding',f.status,
 case f.status when 'manager_review' then case when f.manager_kind='project' then 'Project Manager (role queue)' else 'Department Manager (role queue)' end
  when 'accounting_check' then 'Accounting (role queue)' when 'accounting_queue' then 'Accounting (role queue)'
  when 'bank_instruction' then 'Bank Officer (role queue)' when 'bank_proof' then 'Bank Officer (role queue)'
  when 'bank_correction' then 'Bank Officer (role queue)' when 'final_approve' then 'Final Approver (role queue)'
  when 'returned' then coalesce(cr.display_name,'Requester (unassigned)')
  when 'batch_pending' then 'Cash funding batch (role not recorded)' else 'Finance Manager (role queue)' end,
 ev.recorded_at,null::date
from pras_private.cash_funding_requests f join cos c on c.company_id=f.company_id
left join pras_private.departments dep on dep.id=f.department_id
left join budget_v2.members cr on cr.user_id=f.created_by
left join lateral (select e.recorded_at from pras_private.cash_funding_events e
 where e.request_id=f.id and e.to_status=f.status and e.from_status is distinct from e.to_status
 order by e.version desc limit 1) ev on true
where f.status in('manager_review','accounting_check','finance_initial','bank_instruction','finance_match','final_approve',
 'bank_proof','bank_correction','batch_pending','finance_receipt','accounting_queue','returned') and (f.department_id is null or exists(select from scope a where a.company_id=f.company_id and a.department_id=f.department_id))
union all
select x.company_id,c.name,null,x.id::text,'Treasury balance adjustment',x.status,
 case x.status when 'pending_finance' then 'Finance Manager (role queue)' else 'Accounting (role queue)' end,
 case x.status when 'pending_finance' then x.created_at else x.approved_at end,null::date
from pras_private.balance_adjustments x join cos c on c.company_id=x.company_id
where x.status in('pending_finance','accounting_queue')
union all
select x.company_id,c.name,null,x.id::text,'Treasury opening balance',x.status,
 'Finance Manager (role queue)',null::timestamptz,null::date
from pras_private.treasury_accounts x join cos c on c.company_id=x.company_id
where x.status='pending_finance' and pras_private.central_opening_role(x.company_id,'finance',false)

union all
select r.company_id,c.name,dep.name,r.reference,'Payroll review','pending_manager',
 coalesce(m.display_name,'Department Manager (unassigned)'),r.submitted_at,null::date
from pras_private.native_payroll_reviews r join cos c on c.company_id=r.company_id
join pras_private.native_payroll_review_lines l on (l.draft_id,l.attempt,l.company_id)=(r.draft_id,r.attempt,r.company_id)
join scope k on (k.company_id,k.department_id)=(l.company_id,l.department_id)
join pras_private.departments dep on dep.id=l.department_id
left join budget_v2.members m on m.user_id=l.manager_id
where r.status='pending_manager' and l.status='pending'
 and not exists(select from pras_private.native_payroll_reviews newer where newer.draft_id=r.draft_id and newer.attempt>r.attempt)
union all
select r.company_id,c.name,null,r.reference,'Payroll bank payment',coalesce(x.stage,'pending_finance'),
 case x.stage when 'funded' then coalesce(m.display_name,'Bank Officer (unassigned)')
  when 'bank_verified' then coalesce(m.display_name,'Bank Officer (unassigned)')
  when 'paid' then 'Accounting (role queue)' else 'Finance Manager (role queue)' end,
 case when x.draft_id is null then (select max(l.decided_at) from pras_private.native_payroll_review_lines l
  where (l.draft_id,l.attempt)=(r.draft_id,r.attempt)) end,null::date
from pras_private.native_payroll_reviews r join cos c on c.company_id=r.company_id
left join pras_private.native_payroll_processing x on (x.draft_id,x.attempt)=(r.draft_id,r.attempt)
left join budget_v2.members m on m.user_id=x.officer_id
where r.status='pending_finance' and coalesce(x.stage,'pending_finance') in('pending_finance','funded','handed_off','bank_verified','paid')
 and not exists(select from pras_private.native_payroll_reviews newer where newer.draft_id=r.draft_id and newer.attempt>r.attempt)
 and exists(select from pras_private.native_payroll_review_lines l where (l.draft_id,l.attempt)=(r.draft_id,r.attempt))
 and not exists(select from pras_private.native_payroll_review_lines l where (l.draft_id,l.attempt)=(r.draft_id,r.attempt)
   and not exists(select from scope k where (k.company_id,k.department_id)=(l.company_id,l.department_id)))
$$;
revoke all on function pras_private.finance_workflow_monitor_rows(uuid) from public,anon,authenticated;


-- Internal helper; one task per distinct native core request the current
-- actor can act on. Excludes workflow visibility and legacy compatibility.
create function pras_private.personal_core_actionable_ids()
returns table(kind text,id uuid) language sql stable set search_path='' as $$
with identity_ok as (
 select auth.uid() actor where public.budget_v2_pras_access() and pras_private.review_mfa_ok()
 and exists(select from budget_v2.members m where m.user_id=auth.uid() and m.active and m.removed_at is null and not m.system_admin)
), tasks as (
 select 'bank' kind,d.id from identity_ok i
 join pras_private.payment_request_submissions s on s.native_request
 join pras_private.payment_drafts d on d.id=s.draft_id and d.native_company_id=s.company_id and d.deleted_at is null and d.native_payment_kind is distinct from 'payroll'
 left join pras_private.bank_accounting_review ar on ar.draft_id=d.id
 left join pras_private.payment_executions pe on pe.draft_id=d.id
 where (s.status='pending_manager' and s.manager_id=i.actor and
   exists(select from pras_private.native_payment_manager_candidates(d) candidate where candidate=i.actor))
 or ((s.status='pending_finance' or (s.status='pending_treasury' and s.treasury_account_id is null))
  and d.created_by<>i.actor and pras_private.native_payment_role(d,'finance',array['approve'])
  and (pras_private.functional_draft_allowed(d.id,'initial_approval','new') or pras_private.functional_draft_allowed(d.id,'initial_approval','edit')))
 or (s.status='approved' and s.treasury_handoff_at is not null and s.bank_confirmed_at is null
  and (s.manager_id is null or s.bank_operation is not null) and d.payment_method='bank_transfer'
  and pras_private.native_payment_role(d,'finance',array['approve']) and d.created_by<>i.actor
  and s.treasury_handoff_by is distinct from i.actor)
 or (s.bank_operator_id is null or s.bank_operator_id=i.actor) and
  ((s.status='pending_treasury' and s.treasury_account_id is not null and d.created_by<>i.actor
    and s.finance_by is distinct from i.actor and s.funding_selected_by is distinct from i.actor
    and pras_private.native_payment_role(d,'bank',array['upload'])
    and (pras_private.functional_draft_allowed(d.id,'review','new') or pras_private.functional_draft_allowed(d.id,'review','edit')))
   or (s.status='approved' and pras_private.functional_draft_allowed(d.id,'review')
    and pras_private.payment_execution_actor(i.actor,d.created_by,s)
    and ((s.treasury_handoff_at is null and pras_private.native_payment_role(d,'bank',array['upload']))
     or (s.treasury_handoff_at is not null and s.bank_confirmed_at is not null and pras_private.native_payment_role(d,'bank',array['proof'])))))
 or (s.status='returned' and d.created_by=i.actor and pras_private.may_file_department_payment(d.native_company_id,d.origin_department_id,d.charged_department_id,d.project_id,'edit'))
 or (s.status='paid' and d.payment_method='bank_transfer' and d.created_by<>i.actor and pe.draft_id is not null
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
  or (x.stage='funded' and x.officer_id=i.actor and pras_private.native_payroll_independent_scope(r.draft_id,r.attempt,i.actor,'bank/upload'))
  or (x.stage='handed_off' and x.officer_id<>i.actor and pras_private.native_payroll_independent_scope(r.draft_id,r.attempt,i.actor,'finance/approve'))
  or (x.stage='bank_verified' and x.officer_id=i.actor and pras_private.native_payroll_independent_scope(r.draft_id,r.attempt,i.actor,'bank/proof'))
  or (x.stage='paid' and i.actor not in(x.officer_id,x.finance_id,x.verified_by)
   and pras_private.native_payroll_independent_scope(r.draft_id,r.attempt,i.actor,'accounting/post')))
 union all
 select 'payroll',l.draft_id from identity_ok i cross join pras_private.native_payroll_review_lines l
 join pras_private.native_payroll_reviews r using(draft_id,attempt,company_id)
 where l.manager_id=i.actor and l.status='pending' and r.status='pending_manager'
 and exists(select from pras_private.native_payroll_manager_candidates(l.company_id,l.department_id,r.created_by) m where m=i.actor)
 union all
 select 'funding',r.id from identity_ok cross join pras_private.cash_funding_requests r
 where cardinality(pras_private.cash_funding_actions(r))>0
 union all
 select 'opening',(a->>'id')::uuid from identity_ok
 cross join lateral jsonb_array_elements(public.budget_v2_pras_central_opening_worklist()) c
 cross join lateral jsonb_array_elements(c->'accounts') a
 where coalesce((a->>'can_decide')::boolean,false) or
   (a->>'status'='returned' and coalesce((a->>'can_submit')::boolean,false))
 union all
 select 'adjustment',(r->>'id')::uuid from identity_ok
 cross join lateral jsonb_array_elements(public.budget_v2_pras_balance_adjustment_workspace()) c
 cross join lateral jsonb_array_elements(c->'rows') r
 where coalesce((r->>'can_decide')::boolean,false) or coalesce((r->>'can_post')::boolean,false)
 union all
 select 'interbank',t.id from identity_ok i cross join pras_private.native_interbank t
 where i.actor not in(t.bank_by,coalesce(t.finance_by,t.bank_by),coalesce(t.final_by,t.bank_by),coalesce(t.reviewer_by,t.bank_by))
 and case t.state when 'finance' then pras_private.native_interbank_role(t.company_id,'finance','approve')
 when 'final' then pras_private.native_interbank_role(t.company_id,'final','approve')
 when 'treasury' then pras_private.native_interbank_role(t.company_id,'treasury','add')
 when 'accounting' then pras_private.native_interbank_role(t.company_id,'accounting','post') else false end
 union all
 select 'collection',t.id from identity_ok i cross join pras_private.native_bank_collections t
 where t.submitted_by<>i.actor and case t.state
 when 'finance' then pras_private.native_collection_role(t.company_id,'finance','approve')
 when 'accounting' then t.finance_by is distinct from i.actor and pras_private.native_collection_role(t.company_id,'accounting','post')
 else false end

)
select distinct t.kind,t.id from tasks t
$$;
revoke all on function pras_private.personal_core_actionable_ids() from public,anon,authenticated;

-- The published queue returns 26 rows for a 25-row page. Consume its
-- authorized action flags rather than counting every visible row.
create function pras_private.personal_final_bank_actionable_ids()
returns table(kind text,id uuid)
language plpgsql stable set search_path='' as $$
declare lane text; page integer; data jsonb;
begin
 if not coalesce(public.budget_v2_pras_access() and pras_private.review_mfa_ok(),false)
 or not exists(select from budget_v2.members m where m.user_id=auth.uid() and m.active and m.removed_at is null and not m.system_admin) then return; end if;
 foreach lane in array array['executive','finance','bank'] loop
  page:=0;
  loop
   data:=public.budget_v2_pras_native_final_bank_queue(page,lane);
   return query select 'bank'::text,(r.value->>'id')::uuid
    from jsonb_array_elements(coalesce(data,'[]')) with ordinality r(value,n)
    where r.n<=25 and r.value->>'id' is not null and
      case lane when 'executive' then coalesce((r.value->>'actionable')::boolean,false)
       when 'finance' then coalesce((r.value->>'can_resubmit')::boolean,false)
       else coalesce((r.value->>'can_record_bank_result')::boolean,false) end;
   exit when coalesce(jsonb_array_length(data),0)<=25;
   page:=page+1;
  end loop;
 end loop;
end $$;
revoke all on function pras_private.personal_final_bank_actionable_ids() from public,anon,authenticated;

create function pras_private.personal_core_actionable_count()
returns integer language sql stable set search_path='' as $$
 select count(*)::integer from (
  select case when x.kind='payroll' then 'bank' else x.kind end kind,x.id from pras_private.personal_core_actionable_ids() x
  union
  select * from pras_private.personal_final_bank_actionable_ids()
 ) x
$$;
revoke all on function pras_private.personal_core_actionable_count() from public,anon,authenticated;


-- Unified read-only Finance workspace monitor. No approval rights are granted.
create function workspace_org_private.finance_monitor_portals()
returns text[] language plpgsql stable set search_path='' as $$
declare out_portals text[]:=array[]::text[];
begin
 if auth.uid() is null or not exists(select from budget_v2.members m where m.user_id=auth.uid() and m.active and m.removed_at is null and not m.system_admin) then return out_portals;end if;
 begin
  if exists(select from budget_v2.shared_companies c where project_budget_live.workflow_role_allowed(c.id,project_budget_live.workflow_company_department(c.id,'finance'),'approver','approve')) then
    out_portals:=array_append(out_portals,'Project Budgeting');end if;
 exception when others then null;end;
 begin
  if exists(select from jsonb_to_recordset(public.budget_v2_my_pricing_assignments()) a(portal text,role_code text,permission_code text) where a.portal='pricing' and a.role_code='approver' and a.permission_code='approve') then
    out_portals:=array_append(out_portals,'Supplier Pricing');end if;
 exception when others then null;end;
 begin
  if exists(select from pras_private.companies c where pras_private.native_interbank_role(c.id,'finance','approve')) then
    out_portals:=array_append(out_portals,'PRAS');end if;
 exception when others then null;end;
 return out_portals;
end $$;
revoke all on function workspace_org_private.finance_monitor_portals() from public,anon,authenticated;
create function public.budget_v2_workflow_monitoring_access()
returns boolean language plpgsql stable security definer set search_path='' as $$
begin
 perform budget_v2.require_operations_identity();
 return cardinality(workspace_org_private.finance_monitor_portals())>0;
end $$;
revoke all on function public.budget_v2_workflow_monitoring_access() from public,anon,authenticated;
grant execute on function public.budget_v2_workflow_monitoring_access() to authenticated;
create function public.budget_v2_workflow_monitoring()
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare scope_portals text[]; missing_portals text[]:=array[]::text[]; all_rows jsonb:='[]'::jsonb; part jsonb;
begin
 perform budget_v2.require_operations_identity();
 scope_portals:=workspace_org_private.finance_monitor_portals();
 if cardinality(scope_portals)=0 then raise exception 'Finance workflow monitoring access required' using errcode='42501';end if;
 if 'Project Budgeting'=any(scope_portals) then
  begin
   select coalesce(jsonb_agg(to_jsonb(x)||jsonb_build_object('portal','Project Budgeting')),'[]'::jsonb) into part from project_budget_live.finance_monitor_budget_rows() x;
   all_rows:=all_rows||part;
  exception when others then missing_portals:=array_append(missing_portals,'Project Budgeting');end;
 end if;
 if 'Supplier Pricing'=any(scope_portals) then
  begin
   select coalesce(jsonb_agg(to_jsonb(x)||jsonb_build_object('portal','Supplier Pricing')),'[]'::jsonb) into part from workspace_org_private.finance_monitor_pricing_rows(null) x;
   all_rows:=all_rows||part;
  exception when others then missing_portals:=array_append(missing_portals,'Supplier Pricing');end;
 end if;
 if 'PRAS'=any(scope_portals) then
  begin
   select coalesce(jsonb_agg(to_jsonb(x)||jsonb_build_object('portal','PRAS')),'[]'::jsonb) into part from pras_private.finance_workflow_monitor_rows(null) x;
   all_rows:=all_rows||part;
  exception when others then missing_portals:=array_append(missing_portals,'PRAS');end;
 end if;
 return jsonb_build_object('rows',all_rows,'coverage',scope_portals,'unavailable',missing_portals);
end $$;
revoke all on function public.budget_v2_workflow_monitoring() from public,anon,authenticated;
grant execute on function public.budget_v2_workflow_monitoring() to authenticated;

-- Pending approvals and returned tasks belonging to the current Budget user only.
create function project_budget_live.personal_budget_pending_count()
returns bigint language plpgsql stable set search_path='' as $$
declare n bigint; master_count bigint; j jsonb; v_actor uuid:=auth.uid();
begin
 perform project_budget_live.workflow_actor_session();
 select count(*) into n from project_budget_live.budgets b
 cross join lateral (select project_budget_live.workflow_assignment_state(b) as rights) a
 left join lateral (select e.action from project_budget_live.events e where e.budget_id=b.id
  and e.version<=b.version and e.action in('submit','review','review_second','approve','return','reopen','archive') order by e.version desc,e.id desc limit 1) ev on true
 where (a.rights->'mayView')='true'::jsonb and
  ((b.stage='submitted' and (a.rights->'mayReview')='true'::jsonb)
   or (b.stage='reviewed' and (a.rights->'mayReviewSecond')='true'::jsonb)
   or (b.stage in('reviewed','procurement_reviewed') and (a.rights->'mayApprove')='true'::jsonb)
   or (b.stage in('submitted','reviewed','procurement_reviewed') and (a.rights->'mayReturn')='true'::jsonb)
   or (b.stage='draft' and ev.action='return' and b.created_by=v_actor and ((a.rights->'mayEdit')='true'::jsonb or (a.rights->'maySubmit')='true'::jsonb)));
 j:=public.project_budget_master_workspace();
 select count(distinct x->>'id') into master_count from jsonb_array_elements(j->'requests') x
 where x->'can_review'='true'::jsonb or x->'can_approve'='true'::jsonb or x->'can_return'='true'::jsonb
 or (x->>'state'='returned' and x->>'created_by'=v_actor::text and (j->'can_start'='true'::jsonb or j->'can_edit'='true'::jsonb));
 return n+master_count;
end $$;
revoke all on function project_budget_live.personal_budget_pending_count() from public,anon,authenticated;

-- Current Pricing workflow. Deduplicate actionable items to one comparison.
create function workspace_org_private.personal_pricing_pending_count()
returns bigint language plpgsql stable set search_path='' as $$
declare v_actor uuid:=auth.uid(); a jsonb; q1 jsonb:='[]'; q2 jsonb:='[]'; q3 jsonb:='[]'; comparisons bigint; vendors bigint;
begin
 a:=public.budget_v2_pricing_access();
 if a->'can_enter'='true'::jsonb or a->'scoped_issue'='true'::jsonb or a->'scoped_technical'='true'::jsonb
    or a->'scoped_finance_return'='true'::jsonb or public.budget_v2_pricing_line_inbox_access() then
   if a->'scoped_review'='true'::jsonb or a->'scoped_finance'='true'::jsonb or a->'scoped_issue'='true'::jsonb or a->'scoped_technical'='true'::jsonb or a->'scoped_finance_return'='true'::jsonb
      or a->'permissions'->'can_review'='true'::jsonb or a->'permissions'->'can_approve'='true'::jsonb or public.budget_v2_pricing_line_inbox_access()
   then q1:=public.budget_v2_pricing_line_inbox_with_technical_alternatives();end if;
   q2:=public.budget_v2_pricing_preliminary_review('queue',null::bigint,null::uuid,null::text,null::text,null::bigint,null::integer,null::bigint,null::integer);
   if a->'scoped_review'='true'::jsonb then q3:=public.budget_v2_pricing_po_nonexecution_queue();end if;
 end if;
 with actionable as (
   select (x->>'comparison_id')::bigint id from jsonb_array_elements(coalesce(q1,'[]'::jsonb)) x where x->'can_act'='true'::jsonb and x->>'comparison_id' is not null
   union
   select (x->>'id')::bigint from jsonb_array_elements(coalesce(q2,'[]'::jsonb)) x
   where (x->'assigned_to_me'='true'::jsonb and x->>'state' in ('in_review','awaiting_link'))
      or (x->'can_manage'='true'::jsonb and x->>'state' in ('awaiting_link','returned'))
   union
   select i.comparison_id from jsonb_array_elements(coalesce(q3,'[]'::jsonb)) x join budget_v2.pricing_items i on i.id=(x->>'item_id')::bigint
   union
   select c.id from budget_v2.pricing_comparisons c
   where c.created_by=v_actor and not c.is_preliminary
    and (c.status='returned' or exists(select from budget_v2.pricing_line_routes r where r.comparison_id=c.id and r.stage='creator'))
    and case when workspace_org_private.pricing_uses_scoped_roles() then workspace_org_private.pricing_can_submit_comparison(c.id)
             else budget_v2.pricing_line_role(v_actor,'creator',c.project_id,c.department_id,c.created_by) end
 )
 select count(*) into comparisons from actionable;
 select count(*) into vendors from workspace_org_private.vendor_registration_requests r
 where (r.state='review' and r.created_by<>v_actor and workspace_org_private.vendor_actor(r.company_id,r.department_id,'reviewer','review'))
    or (r.state='finance' and r.created_by<>v_actor and r.reviewer_by is distinct from v_actor and workspace_org_private.vendor_actor(r.company_id,null,'approver','approve'))
    or (r.state='returned' and r.created_by=v_actor and workspace_org_private.vendor_actor(r.company_id,r.department_id,'entry','add'));
 return comparisons+vendors;
end $$;
revoke all on function workspace_org_private.personal_pricing_pending_count() from public,anon,authenticated;


-- Pending action counters for the current verified user, no target ID.
create function public.budget_v2_my_workflow_pending_counts()
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare pras_count bigint; pricing_count bigint; budget_count bigint;
begin
 perform budget_v2.require_operations_identity();
 if auth.uid() is null or not exists(select from budget_v2.members m where m.user_id=auth.uid() and m.active and m.removed_at is null and not m.system_admin) then
   raise exception 'Verified operating identity required' using errcode='42501';end if;
 begin
   pras_count:=pras_private.personal_core_actionable_count();
 exception when others then pras_count:=null;end;
 begin
   pricing_count:=workspace_org_private.personal_pricing_pending_count();
 exception when others then pricing_count:=null;end;
 begin
   budget_count:=project_budget_live.personal_budget_pending_count();
 exception when others then budget_count:=null;end;
 return jsonb_build_object('pras',pras_count,'pricing',pricing_count,'budget',budget_count);
end $$;
revoke all on function public.budget_v2_my_workflow_pending_counts() from public,anon,authenticated;
grant execute on function public.budget_v2_my_workflow_pending_counts() to authenticated;

commit;
