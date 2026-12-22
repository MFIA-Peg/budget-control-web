-- Separate non-project planning amounts; no project documents, ledger postings or existing permissions are modified.
BEGIN;
CREATE TABLE project_budget_live.master_nonproject_amounts (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 company_id uuid NOT NULL REFERENCES pras_private.companies(id),
 department_id bigint,
 month date NOT NULL CHECK (isfinite(month) AND month>=DATE '2000-01-01' AND month<DATE '2201-01-01' AND extract(day FROM month)=1),
 lane text NOT NULL CHECK (lane IN ('plan','actual')),
 category text NOT NULL CHECK (length(btrim(category)) BETWEEN 1 AND 150),
 source_ref text NOT NULL CHECK (length(btrim(source_ref)) BETWEEN 1 AND 150),
 amount_sar numeric(14,2) NOT NULL CHECK (amount_sar>=0 AND amount_sar<1000000000000),
 direction text NOT NULL CHECK (direction IN ('cost','income')),
 counterparty_company_id uuid REFERENCES pras_private.companies(id),
 internal_reference text,
 created_by uuid NOT NULL DEFAULT auth.uid(),
 updated_by uuid NOT NULL DEFAULT auth.uid(),
 updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 version integer NOT NULL DEFAULT 1,
 FOREIGN KEY(company_id,department_id) REFERENCES workspace_org_private.company_departments(company_id,shared_department_id),
 CHECK ((counterparty_company_id IS NULL AND internal_reference IS NULL AND direction='cost') OR
  (counterparty_company_id IS NOT NULL AND counterparty_company_id<>company_id AND internal_reference IS NOT NULL AND length(btrim(internal_reference)) BETWEEN 1 AND 150))
);
CREATE UNIQUE INDEX master_nonproject_source_unique ON project_budget_live.master_nonproject_amounts(company_id,lane,lower(btrim(source_ref)));
CREATE INDEX master_nonproject_company_month_idx ON project_budget_live.master_nonproject_amounts(company_id,month);
CREATE TABLE project_budget_live.master_nonproject_events(
 id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
 record_id uuid NOT NULL REFERENCES project_budget_live.master_nonproject_amounts(id),
 actor uuid NOT NULL DEFAULT auth.uid(),
 at timestamptz NOT NULL DEFAULT clock_timestamp(),
 previous_record jsonb,
 current_record jsonb NOT NULL
);
CREATE INDEX master_nonproject_events_record_idx ON project_budget_live.master_nonproject_events(record_id,id);
ALTER TABLE project_budget_live.master_nonproject_amounts ENABLE ROW LEVEL SECURITY;
ALTER TABLE project_budget_live.master_nonproject_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON project_budget_live.master_nonproject_amounts,project_budget_live.master_nonproject_events FROM PUBLIC,anon,authenticated;

CREATE FUNCTION project_budget_live.master_finance_access(p_company uuid)
RETURNS boolean LANGUAGE sql STABLE SET search_path='' AS $$
 SELECT coalesce(project_budget_live.workflow_role_allowed(p_company,project_budget_live.workflow_company_department(p_company,'finance'),'approver','approve'),false)
$$;
CREATE FUNCTION project_budget_live.master_company_complete(p_company uuid)
RETURNS boolean LANGUAGE sql STABLE SET search_path='' AS $$
 SELECT EXISTS(SELECT 1 FROM workspace_org_private.company_departments d WHERE d.company_id=p_company)
 AND NOT EXISTS(SELECT 1 FROM workspace_org_private.company_departments d WHERE d.company_id=p_company
   AND NOT ('company'=ANY(project_budget_live.report_kinds(p_company,ARRAY[d.shared_department_id]))))
$$;
REVOKE ALL ON FUNCTION project_budget_live.master_finance_access(uuid),project_budget_live.master_company_complete(uuid) FROM PUBLIC,anon,authenticated;

-- Lazy report context. Canonical identity, permissions and version come from database, not user-supplied documents.
-- No company names, overhead data, project IDs or budget metadata are included outside their existing read scope.
CREATE FUNCTION public.project_budget_master_rollup_workspace(p_year int)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE companies jsonb; depts jsonb; budgets jsonb; extras jsonb;
BEGIN
 PERFORM budget_v2.require_operations_identity();
 PERFORM project_budget_live.workflow_actor_session();
 IF auth.jwt()->>'aal' IS DISTINCT FROM 'aal2' THEN RAISE EXCEPTION 'Verified identity required' USING ERRCODE='42501'; END IF;
 IF p_year IS NULL OR p_year NOT BETWEEN 2000 AND 2200 THEN RAISE EXCEPTION 'Choose a valid reporting year'; END IF;

 WITH allowed AS MATERIALIZED (
  SELECT d.company_id,d.shared_department_id,project_budget_live.report_kinds(d.company_id,ARRAY[d.shared_department_id]) kinds
  FROM workspace_org_private.company_departments d
 ), scoped AS MATERIALIZED (
  SELECT * FROM allowed WHERE kinds && ARRAY['project','department','company']
 ), totals AS (
  SELECT a.company_id, bool_and('company'=ANY(a.kinds)) company_complete
  FROM allowed a WHERE EXISTS(SELECT 1 FROM scoped s WHERE s.company_id=a.company_id) GROUP BY a.company_id
 )
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',c.id,'name',c.name,'companyComplete',t.company_complete,
 'canManage',t.company_complete AND project_budget_live.master_finance_access(c.id),'reportKinds',
 (SELECT to_jsonb(array_agg(DISTINCT k ORDER BY k)) FROM scoped s CROSS JOIN LATERAL unnest(s.kinds) k WHERE s.company_id=t.company_id)) ORDER BY c.name),'[]'),
 (SELECT coalesce(jsonb_agg(jsonb_build_object('companyId',s.company_id,'id',s.shared_department_id::text,'name',d.name,'reportKinds',to_jsonb(s.kinds)) ORDER BY s.company_id,d.name),'[]')
 FROM scoped s JOIN budget_v2.departments d ON d.id=s.shared_department_id)
 INTO companies,depts FROM totals t JOIN pras_private.companies c ON c.id=t.company_id;

 WITH budget_scopes AS MATERIALIZED (
  SELECT DISTINCT b.workflow_company_id,b.department_ids FROM project_budget_live.budgets b WHERE b.stage<>'archived'
 ), rights AS MATERIALIZED (
  SELECT s.workflow_company_id,s.department_ids,project_budget_live.report_kinds(s.workflow_company_id,s.department_ids) kinds FROM budget_scopes s
 )
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',b.id,'version',b.version,'companyId',b.workflow_company_id,'ownerDepartmentId',b.workflow_owner_department_id::text,
 'projectId',coalesce(b.reference_project_id,o.project_id)::text,'orderId',coalesce(b.reference_order_id,b.source_order_id)::text,
 'customerId',coalesce(b.reference_customer_id,o.customer_id,p.customer_id)::text,'departmentIds',to_jsonb(ARRAY(SELECT d::text FROM unnest(b.department_ids) d)),
 'project',p.name,'customer',c.name,
 'orderContractCents',CASE WHEN o.contract_value>0 AND EXISTS(
    SELECT 1 FROM workspace_org_private.company_departments owner
    WHERE owner.company_id=b.workflow_company_id AND owner.shared_department_id=coalesce(o.primary_department_id,p.department_id)
    AND ('company'=ANY(project_budget_live.report_kinds(owner.company_id,ARRAY[owner.shared_department_id])) OR owner.shared_department_id=ANY(b.department_ids))
 ) THEN round(o.contract_value*100) END,
 'reportKinds',to_jsonb(k.kinds)) ORDER BY b.id),'[]')
 INTO budgets FROM project_budget_live.budgets b
 LEFT JOIN budget_v2.orders o ON o.id=coalesce(b.reference_order_id,b.source_order_id)
 LEFT JOIN budget_v2.projects p ON p.id=coalesce(b.reference_project_id,o.project_id)
 LEFT JOIN budget_v2.customers c ON c.id=coalesce(b.reference_customer_id,o.customer_id,p.customer_id)
 JOIN rights k ON k.workflow_company_id=b.workflow_company_id AND k.department_ids=b.department_ids
 WHERE b.stage<>'archived' AND k.kinds && ARRAY['project','department','company'];

 -- For counterparty, conceal ID/ref if the other company's full report is not authorized.
 WITH allowed_companies AS MATERIALIZED (
  SELECT (c->>'id')::uuid id,(c->>'companyComplete')::boolean full_scope FROM jsonb_array_elements(companies) c
 ), allowed_departments AS MATERIALIZED (
  SELECT (d->>'companyId')::uuid company_id,(d->>'id')::bigint department_id FROM jsonb_array_elements(depts) d
  WHERE d->'reportKinds' ? 'department'
 )
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',e.id,'companyId',e.company_id,'departmentId',e.department_id::text,'month',e.month,'lane',e.lane,
 'category',e.category,'sourceRef',e.source_ref,'cents',e.amount_sar*100,'direction',e.direction,
 'internal',e.counterparty_company_id IS NOT NULL,'counterpartyCompanyId',CASE WHEN other.full_scope THEN e.counterparty_company_id END,
 'internalReference',CASE WHEN other.full_scope THEN e.internal_reference END,'version',e.version)
 ORDER BY e.month,e.id),'[]') INTO extras
 FROM project_budget_live.master_nonproject_amounts e
 JOIN allowed_companies owner ON owner.id=e.company_id
 LEFT JOIN allowed_companies other ON other.id=e.counterparty_company_id
 WHERE e.month>=make_date(p_year,1,1) AND e.month<make_date(p_year+1,1,1)
 AND (owner.full_scope OR EXISTS(SELECT 1 FROM allowed_departments d WHERE d.company_id=e.company_id AND d.department_id=e.department_id));

 RETURN jsonb_build_object('companies',companies,'departments',depts,'budgets',budgets,'extras',extras);
END
$$;

-- Finance-only schedule entry (reporting inputs; not the ERP ledger, payment requests or project cost transactions).
CREATE FUNCTION public.project_budget_master_nonproject_save(p_id uuid,p_version int,p_company uuid,p_department bigint,p_month date,p_lane text,p_category text,p_source_ref text,p_amount numeric,p_direction text,p_counterparty uuid,p_internal_ref text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE old_record project_budget_live.master_nonproject_amounts; new_record project_budget_live.master_nonproject_amounts;
BEGIN
 PERFORM budget_v2.require_operations_identity();
 PERFORM project_budget_live.workflow_actor_session();
 IF auth.jwt()->>'aal' IS DISTINCT FROM 'aal2' THEN RAISE EXCEPTION 'Verified identity required' USING ERRCODE='42501'; END IF;
 IF NOT project_budget_live.master_finance_access(p_company) OR NOT project_budget_live.master_company_complete(p_company) THEN RAISE EXCEPTION 'Company finance permission required' USING ERRCODE='42501'; END IF;
 IF p_department IS NOT NULL AND NOT EXISTS(SELECT 1 FROM workspace_org_private.company_departments d WHERE d.company_id=p_company AND d.shared_department_id=p_department) THEN
  RAISE EXCEPTION 'Choose a department in the budget company';
 END IF;
 IF p_month IS NULL OR p_amount IS NULL OR p_amount<>round(p_amount,2) THEN RAISE EXCEPTION 'Enter a month and SAR amount with up to two decimals'; END IF;
 IF p_counterparty IS NOT NULL AND NOT (project_budget_live.master_company_complete(p_counterparty) AND project_budget_live.master_finance_access(p_counterparty)) THEN
  RAISE EXCEPTION 'Finance access to both companies is required to classify an internal transaction' USING ERRCODE='42501';
 END IF;
 IF p_id IS NOT NULL THEN
  SELECT * INTO old_record FROM project_budget_live.master_nonproject_amounts e WHERE e.id=p_id AND e.company_id=p_company FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Unknown or unauthorized record' USING ERRCODE='42501'; END IF;
  IF p_version IS DISTINCT FROM old_record.version THEN RAISE EXCEPTION 'The record changed; refresh Master Budget first'; END IF;
  IF old_record.counterparty_company_id IS NOT NULL AND NOT (project_budget_live.master_company_complete(old_record.counterparty_company_id) AND project_budget_live.master_finance_access(old_record.counterparty_company_id)) THEN
   RAISE EXCEPTION 'Finance access to both companies is required to change an internal transaction' USING ERRCODE='42501';
  END IF;
  UPDATE project_budget_live.master_nonproject_amounts SET department_id=p_department,month=p_month,lane=p_lane,category=btrim(p_category),source_ref=btrim(p_source_ref),
   amount_sar=p_amount,direction=p_direction,counterparty_company_id=p_counterparty,internal_reference=nullif(btrim(p_internal_ref),''),
   updated_at=clock_timestamp(),updated_by=auth.uid(),version=version+1 WHERE id=p_id RETURNING * INTO new_record;
 ELSE
  INSERT INTO project_budget_live.master_nonproject_amounts(company_id,department_id,month,lane,category,source_ref,amount_sar,direction,counterparty_company_id,internal_reference)
  VALUES(p_company,p_department,p_month,p_lane,btrim(p_category),btrim(p_source_ref),p_amount,p_direction,p_counterparty,nullif(btrim(p_internal_ref),'')) RETURNING * INTO new_record;
 END IF;
 INSERT INTO project_budget_live.master_nonproject_events(record_id,previous_record,current_record)
 VALUES(new_record.id,CASE WHEN p_id IS NOT NULL THEN to_jsonb(old_record) END,to_jsonb(new_record));
 RETURN jsonb_build_object('id',new_record.id,'version',new_record.version);
END
$$;
REVOKE ALL ON FUNCTION public.project_budget_master_rollup_workspace(int),public.project_budget_master_nonproject_save(uuid,int,uuid,bigint,date,text,text,text,numeric,text,uuid,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.project_budget_master_rollup_workspace(int),public.project_budget_master_nonproject_save(uuid,int,uuid,bigint,date,text,text,text,numeric,text,uuid,text) TO authenticated;
COMMIT;
