-- Read-only exact existing PO lookup for a bounded detailed project workbook.
CREATE FUNCTION public.project_budget_department_project_headers(p_company uuid,p_department bigint,p_orders bigint[])
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE rows jsonb;
BEGIN
 PERFORM project_budget_live.annual_identity();
 IF p_company IS NULL OR p_department IS NULL OR NOT coalesce(project_budget_live.annual_edit(p_company,p_department),false)
 OR NOT coalesce(project_budget_live.workflow_role_allowed(p_company,p_department,'entry','add'),false) THEN RAISE EXCEPTION 'Initiator permission required in selected department' USING ERRCODE='42501';END IF;
 IF cardinality(p_orders) IS NULL OR cardinality(p_orders) NOT BETWEEN 1 AND 10 OR cardinality(p_orders)<>(SELECT count(DISTINCT x) FROM unnest(p_orders) x) THEN RAISE EXCEPTION 'Select 1–10 distinct existing purchase orders';END IF;
 SELECT coalesce(jsonb_agg(jsonb_build_object('orderId',o.id::text,'projectId',o.project_id::text,'customerId',c.id::text,'companyId',p_company,
 'departmentId',p_department::text,'department',d.name,'project',p.name,'customer',c.name,'type',o.cost_category,'po',o.order_number,
 'contractValue',o.contract_value,'start',o.start_date,'end',o.end_date,'delivery',o.delivery_date,'final',o.final_payment_date,'poDate',o.client_po_date,
 'existingBudget',EXISTS(SELECT FROM project_budget_live.budgets b WHERE b.workflow_company_id=p_company AND b.workflow_owner_department_id=p_department AND coalesce(b.reference_order_id,b.source_order_id)=o.id)) ORDER BY o.id),'[]') INTO rows
 FROM budget_v2.orders o JOIN budget_v2.projects p ON p.id=o.project_id JOIN budget_v2.customers c ON c.id=coalesce(o.customer_id,p.customer_id)
 JOIN budget_v2.departments d ON d.id=p_department
 WHERE o.id=ANY(p_orders) AND o.closed_at IS NULL AND nullif(btrim(o.order_number),'') IS NOT NULL
 AND lower(btrim(o.order_number)) !~ '^(no[[:space:]_-]*po([[:space:]_-]|$)|preliminar)' AND o.cost_category='Industrial Construction & Fabrication'
 AND workspace_org_private.shared_project_order_company(o.id)=p_company AND coalesce(project_budget_live.annual_validate_project(p_company,p_department,p.id),false)
 AND (o.primary_department_id=p_department OR p_department=ANY(o.secondary_department_ids) OR EXISTS(SELECT FROM budget_v2.order_departments od WHERE od.order_id=o.id AND od.department_id=p_department));
 IF jsonb_array_length(rows)<>cardinality(p_orders) THEN RAISE EXCEPTION 'One or more selected POs is unavailable in this department' USING ERRCODE='42501';END IF;
 RETURN rows;
END $$;
REVOKE ALL ON FUNCTION public.project_budget_department_project_headers(uuid,bigint,bigint[]) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.project_budget_department_project_headers(uuid,bigint,bigint[]) TO authenticated;
-- Candidate transactional detailed project import. Requires tested project-header.sql.
-- Preview executes the exact existing save action inside a rolled-back subtransaction.
-- No APPROVE or SUBMIT action is ever called by this endpoint.
CREATE TABLE project_budget_live.department_project_batch(
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),company_id uuid NOT NULL,department_id bigint NOT NULL,
 fingerprint text NOT NULL CHECK(length(fingerprint)=64),result jsonb NOT NULL,created_by uuid NOT NULL DEFAULT auth.uid(),created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 UNIQUE(company_id,department_id,fingerprint));
ALTER TABLE project_budget_live.department_project_batch ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON project_budget_live.department_project_batch FROM PUBLIC,anon,authenticated;
CREATE FUNCTION public.project_budget_department_project_batch(p_company uuid,p_department bigint,p_docs jsonb,p_confirm text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' SET lock_timeout='3s' AS $$
DECLARE fp text; prior project_budget_live.department_project_batch;j jsonb; h jsonb; headers jsonb; orders bigint[]; saved project_budget_live.budgets; ids jsonb:='[]'; outcome jsonb; order_id bigint; draft_id uuid;
BEGIN
 PERFORM project_budget_live.annual_identity();
 IF p_company IS NULL OR p_department IS NULL OR NOT coalesce(project_budget_live.annual_edit(p_company,p_department),false)
 OR NOT coalesce(project_budget_live.workflow_role_allowed(p_company,p_department,'entry','add'),false) THEN RAISE EXCEPTION 'Initiator permission required in department' USING ERRCODE='42501';END IF;
 IF jsonb_typeof(p_docs) IS DISTINCT FROM 'array' OR jsonb_array_length(p_docs) NOT BETWEEN 1 AND 10 OR octet_length(p_docs::text)>1500000 THEN RAISE EXCEPTION 'Invalid detailed project batch';END IF;
 fp:=encode(sha256(convert_to(p_docs::text,'UTF8')),'hex');IF p_confirm IS NOT NULL AND p_confirm<>fp THEN RAISE EXCEPTION 'Project batch changed after preview';END IF;
 IF p_confirm IS NOT NULL THEN
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(p_company::text||'/'||p_department::text||'/projects',0));
  -- Conflicts with normal INSERT/UPDATE/DELETE row-exclusive locks. Acquire
  -- before the existing-budget check; readers unaffected, wait bounded by 3s.
  LOCK TABLE project_budget_live.budgets IN SHARE ROW EXCLUSIVE MODE;
 END IF;
 SELECT * INTO prior FROM project_budget_live.department_project_batch b WHERE b.company_id=p_company AND b.department_id=p_department AND b.fingerprint=fp;
 IF FOUND THEN
  IF EXISTS(SELECT FROM jsonb_array_elements(prior.result->'drafts') d WHERE NOT EXISTS(
   SELECT FROM project_budget_live.budgets b WHERE b.id=(d->>'id')::uuid AND b.workflow_company_id=p_company AND b.workflow_owner_department_id=p_department
   AND b.reference_order_id=(d->>'orderId')::bigint AND b.version>=(d->>'version')::int)) THEN RAISE EXCEPTION 'Previously imported draft identity unavailable; reconcile existing batch without another import';END IF;
  RETURN prior.result||jsonb_build_object('alreadyImported',true);
 END IF;
 SELECT array_agg((v->>'sharedReferenceOrderId')::bigint) INTO orders FROM jsonb_array_elements(p_docs) v;
 IF p_confirm IS NOT NULL THEN PERFORM 1 FROM budget_v2.orders o WHERE o.id=ANY(orders) ORDER BY o.id FOR SHARE; END IF;
 headers:=public.project_budget_department_project_headers(p_company,p_department,orders);
 IF EXISTS(SELECT FROM jsonb_array_elements(p_docs) v GROUP BY v->>'id' HAVING count(*)>1) THEN RAISE EXCEPTION 'Duplicate draft identifier';END IF;
 FOR j IN SELECT value FROM jsonb_array_elements(p_docs) LOOP
  draft_id:=(j->>'id')::uuid;order_id:=(j->>'sharedReferenceOrderId')::bigint;
  SELECT v INTO h FROM jsonb_array_elements(headers) v WHERE (v->>'orderId')::bigint=order_id;
  IF h IS NULL OR h->>'existingBudget' IS DISTINCT FROM 'false' OR draft_id IS NULL OR EXISTS(SELECT FROM project_budget_live.budgets b WHERE b.id=draft_id)
  OR (j->>'companyId')::uuid IS DISTINCT FROM p_company OR (j->>'departmentId')::bigint IS DISTINCT FROM p_department
  OR j->>'independentReference' IS DISTINCT FROM 'true' OR j->>'type' IS DISTINCT FROM 'Industrial Construction & Fabrication'
  OR j->>'constructionBudgetVersion' IS DISTINCT FROM '1' OR j->>'orderStatus' IS DISTINCT FROM 'Purchase order received'
  OR (j->>'sharedOrderId')::bigint IS DISTINCT FROM order_id OR (j->>'sourceProjectId')::bigint IS DISTINCT FROM (h->>'projectId')::bigint
  OR (j->>'sourceCustomerId')::bigint IS DISTINCT FROM (h->>'customerId')::bigint OR j->>'po' IS DISTINCT FROM h->>'po'
  OR (j->>'projectValueBeforeVat')::numeric IS NULL OR (j->>'projectValueBeforeVat')::numeric<=0 OR (h->>'contractValue')::numeric IS NULL OR (j->>'projectValueBeforeVat')::numeric>(h->>'contractValue')::numeric
  OR (h->>'start' IS NOT NULL AND j->>'projectStart' IS DISTINCT FROM h->>'start') OR(h->>'end' IS NOT NULL AND j->>'projectEnd' IS DISTINCT FROM h->>'end')
  OR (h->>'delivery' IS NOT NULL AND j->>'projectDelivery' IS DISTINCT FROM h->>'delivery') OR(h->>'final' IS NOT NULL AND j->>'projectFinalPayment' IS DISTINCT FROM h->>'final') OR(h->>'poDate' IS NOT NULL AND j->>'poDate' IS DISTINCT FROM h->>'poDate')
  OR jsonb_typeof(j#>'{data,actual}') IS DISTINCT FROM 'object' OR EXISTS(SELECT FROM jsonb_each(j#>'{data,actual}') a WHERE a.value<>'[]'::jsonb)
  OR NOT EXISTS(SELECT FROM jsonb_each(j#>'{data,plan}') a WHERE a.key<>'billing' AND jsonb_array_length(a.value)>0)
  THEN RAISE EXCEPTION 'Project document identity, terms or initial draft state invalid; existing budgets are never overwritten' USING ERRCODE='22023'; END IF;
 END LOOP;
 -- Whole-batch save with normal server-side validators, keys, projections,
 -- security checks and draft workflow. Preview discards all effects.
 BEGIN
  FOR j IN SELECT value FROM jsonb_array_elements(p_docs) LOOP
   draft_id:=(j->>'id')::uuid;order_id:=(j->>'sharedReferenceOrderId')::bigint;
   PERFORM public.project_budget_action(draft_id,0,'save',j);
   SELECT * INTO saved FROM project_budget_live.budgets b WHERE b.id=draft_id;
   IF NOT FOUND OR saved.stage<>'draft' OR saved.version<>1 OR saved.workflow_company_id IS DISTINCT FROM p_company OR saved.workflow_owner_department_id IS DISTINCT FROM p_department OR saved.reference_order_id IS DISTINCT FROM order_id THEN RAISE EXCEPTION 'Save did not produce the requested independent draft';END IF;
   ids:=ids||jsonb_build_array(jsonb_build_object('id',saved.id,'orderId',saved.reference_order_id::text,'projectId',saved.reference_project_id::text,'stage',saved.stage,'version',saved.version));
  END LOOP;
  IF p_confirm IS NULL THEN RAISE SQLSTATE 'ZB001' USING MESSAGE='Discard preview savepoint';END IF;
 EXCEPTION WHEN SQLSTATE 'ZB001' THEN
  IF p_confirm IS NOT NULL THEN RAISE;END IF;
 END;
 outcome:=jsonb_build_object('fingerprint',fp,'drafts',ids,'committed',p_confirm IS NOT NULL,'alreadyImported',false,'projectCount',jsonb_array_length(p_docs));
 IF p_confirm IS NOT NULL THEN INSERT INTO project_budget_live.department_project_batch(company_id,department_id,fingerprint,result) VALUES(p_company,p_department,fp,outcome);END IF;
 RETURN outcome;
END $$;
REVOKE ALL ON FUNCTION public.project_budget_department_project_batch(uuid,bigint,jsonb,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.project_budget_department_project_batch(uuid,bigint,jsonb,text) TO authenticated;
-- Optional combined import after the annual and detailed standalone import migrations.
CREATE FUNCTION public.project_budget_department_combined(p_company uuid,p_department bigint,p_year int,p_rows jsonb,p_docs jsonb,p_confirm text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' SET lock_timeout='3s' AS $$
DECLARE fingerprint text; ar jsonb; pr jsonb;
BEGIN
 PERFORM project_budget_live.annual_identity();
 IF p_company IS NULL OR p_department IS NULL OR NOT coalesce(project_budget_live.annual_edit(p_company,p_department),false) THEN RAISE EXCEPTION 'Department planning permission required' USING ERRCODE='42501'; END IF;
 IF p_year IS NULL OR p_year NOT BETWEEN 2000 AND 2199 OR jsonb_typeof(p_rows) IS DISTINCT FROM 'array' OR jsonb_typeof(p_docs) IS DISTINCT FROM 'array'
 OR jsonb_array_length(p_rows)>1440 OR jsonb_array_length(p_docs)>10 OR octet_length(p_rows::text)>1000000 OR octet_length(p_docs::text)>1500000
 OR jsonb_array_length(p_rows)+jsonb_array_length(p_docs)=0 THEN RAISE EXCEPTION 'Invalid combined department workbook';END IF;
 IF EXISTS(SELECT FROM jsonb_array_elements(p_rows) x WHERE x->>'kind' LIKE 'project_prepare_%') THEN RAISE EXCEPTION 'Use detailed project rows in this workbook, not project preparation amounts';END IF;
 fingerprint:=encode(sha256(convert_to(jsonb_build_array(p_company,p_department,p_year,p_rows,p_docs)::text,'UTF8')),'hex');
 IF p_confirm IS NOT NULL AND p_confirm<>fingerprint THEN RAISE EXCEPTION 'Combined workbook changed after preview';END IF;
 -- Always obtain underlying locks in this order. One transaction commits both or neither.
 IF jsonb_array_length(p_rows)>0 THEN
  ar:=public.project_budget_department_bulk(p_company,p_department,p_year,p_rows,CASE WHEN p_confirm IS NOT NULL THEN md5(p_rows::text) END);
 END IF;
 IF jsonb_array_length(p_docs)>0 THEN
  pr:=public.project_budget_department_project_batch(p_company,p_department,p_docs,CASE WHEN p_confirm IS NOT NULL THEN encode(sha256(convert_to(p_docs::text,'UTF8')),'hex') END);
 END IF;
 RETURN jsonb_build_object('fingerprint',fingerprint,'annual',ar,'projects',pr,'committed',p_confirm IS NOT NULL);
END $$;
REVOKE ALL ON FUNCTION public.project_budget_department_combined(uuid,bigint,int,jsonb,jsonb,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.project_budget_department_combined(uuid,bigint,int,jsonb,jsonb,text) TO authenticated;

-- Bounded, on-demand eligible reference list, never loads a whole catalog.
CREATE FUNCTION public.project_budget_department_project_choices(p_company uuid,p_department bigint,p_search text DEFAULT '')
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE rows jsonb;
BEGIN
 PERFORM project_budget_live.annual_identity();
 IF p_company IS NULL OR p_department IS NULL OR NOT coalesce(project_budget_live.annual_edit(p_company,p_department),false)
 OR NOT coalesce(project_budget_live.workflow_role_allowed(p_company,p_department,'entry','add'),false) THEN RAISE EXCEPTION 'Initiator permission required in selected department' USING ERRCODE='42501';END IF;
 IF length(coalesce(p_search,''))>120 THEN RAISE EXCEPTION 'Search term too long';END IF;
 SELECT coalesce(jsonb_agg(to_jsonb(q)),'[]') INTO rows FROM (
 SELECT o.id::text "orderId",o.project_id::text "projectId",p.name project,c.name customer,o.order_number po,o.contract_value "contractValue",
 o.start_date start,o.end_date "end",o.delivery_date delivery,o.final_payment_date final,o.client_po_date "poDate"
 FROM budget_v2.orders o JOIN budget_v2.projects p ON p.id=o.project_id JOIN budget_v2.customers c ON c.id=coalesce(o.customer_id,p.customer_id)
 WHERE o.closed_at IS NULL AND nullif(btrim(o.order_number),'') IS NOT NULL AND lower(btrim(o.order_number)) !~ '^(no[[:space:]_-]*po([[:space:]_-]|$)|preliminar)'
 AND o.cost_category='Industrial Construction & Fabrication' AND o.contract_value>0
 AND workspace_org_private.shared_project_order_company(o.id)=p_company AND coalesce(project_budget_live.annual_validate_project(p_company,p_department,p.id),false)
 AND (o.primary_department_id=p_department OR p_department=ANY(o.secondary_department_ids) OR EXISTS(SELECT FROM budget_v2.order_departments od WHERE od.order_id=o.id AND od.department_id=p_department))
 AND NOT EXISTS(SELECT FROM project_budget_live.budgets b WHERE b.workflow_company_id=p_company AND b.workflow_owner_department_id=p_department AND coalesce(b.reference_order_id,b.source_order_id)=o.id)
 AND (strpos(lower(o.order_number),lower(btrim(coalesce(p_search,''))))>0 OR strpos(lower(p.name),lower(btrim(coalesce(p_search,''))))>0 OR strpos(lower(c.name),lower(btrim(coalesce(p_search,''))))>0)
 ORDER BY o.order_number,o.id LIMIT 50
 ) q;
 RETURN rows;
END $$;
REVOKE ALL ON FUNCTION public.project_budget_department_project_choices(uuid,bigint,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.project_budget_department_project_choices(uuid,bigint,text) TO authenticated;
