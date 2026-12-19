BEGIN;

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

COMMIT;
