-- Merge is a read-only project comparison, not a register visibility grant.
-- Use exactly the reference matching and report scope already checked by
-- project_budget_merge_preview; do not return full budget documents.
CREATE FUNCTION project_budget_live.merge_reference_key(p_order bigint,p_source bigint,p_customer bigint,p_project bigint)
RETURNS text LANGUAGE sql IMMUTABLE SET search_path='' AS $$
 SELECT CASE WHEN coalesce(p_order,p_source) IS NOT NULL THEN 'po:'||coalesce(p_order,p_source)::text
 WHEN p_customer IS NOT NULL AND p_project IS NOT NULL THEN 'estimate:'||p_customer::text||':'||p_project::text END
$$;
REVOKE ALL ON FUNCTION project_budget_live.merge_reference_key(bigint,bigint,bigint,bigint) FROM PUBLIC,anon,authenticated;
CREATE INDEX budget_merge_reference_idx ON project_budget_live.budgets
 (project_budget_live.merge_reference_key(reference_order_id,source_order_id,reference_customer_id,reference_project_id),stage,id)
 WHERE stage<>'archived';

CREATE FUNCTION public.project_budget_merge_candidates(
 p_approved_only boolean DEFAULT true,p_after uuid DEFAULT NULL,p_limit int DEFAULT 50,p_search text DEFAULT NULL,p_reference text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE lim int:=least(50,greatest(1,coalesce(p_limit,50))); terms tsquery; found_rows jsonb;
BEGIN
 PERFORM budget_v2.require_operations_identity();
 PERFORM project_budget_live.workflow_actor_session();
 IF p_approved_only IS NULL OR length(coalesce(p_search,''))>240 OR length(coalesce(p_reference,''))>100 THEN
  RAISE EXCEPTION 'Invalid merge filters' USING ERRCODE='22023';
 END IF;
 IF nullif(btrim(p_search),'') IS NOT NULL THEN
  SELECT (string_agg(quote_literal(tok)||':*',' & '))::tsquery INTO terms
  FROM unnest(tsvector_to_array(to_tsvector('pg_catalog.simple'::regconfig,p_search))) tok;
  IF terms IS NULL THEN RETURN jsonb_build_object('records','[]'::jsonb,'after',NULL); END IF;
 END IF;
 WITH scopes AS MATERIALIZED (
  SELECT DISTINCT b.workflow_company_id,b.department_ids FROM project_budget_live.budgets b
  WHERE b.stage<>'archived' AND (NOT p_approved_only OR b.stage='approved')
 ), authorized_scopes AS MATERIALIZED (
  SELECT s.* FROM scopes s
  WHERE 'project'=ANY(project_budget_live.report_kinds(s.workflow_company_id,s.department_ids))
 )
 SELECT coalesce(jsonb_agg(jsonb_build_object(
 'id',q.id,'ref',q.temporary_ref,'budgetNumber',q.budget_number,
 'workflow',q.stage,'project',q.project,'customer',q.customer,'po',q.po,
 'department',q.department,'companyName',q.company_name,'company',q.company,
 'mergeKey',q.reference_key) ORDER BY q.id),'[]'::jsonb) INTO found_rows
 FROM (
 SELECT b.id,b.temporary_ref,b.document->'budgetNumber' budget_number,b.stage,
  b.document->'project' project,b.document->'customer' customer,b.document->'po' po,
  b.document->'department' department,b.document->'companyName' company_name,b.document->'company' company,
  ref.key reference_key
 FROM project_budget_live.budgets b
 CROSS JOIN LATERAL (SELECT project_budget_live.merge_reference_key(b.reference_order_id,b.source_order_id,b.reference_customer_id,b.reference_project_id) key) ref
 WHERE b.stage<>'archived' AND (NOT p_approved_only OR b.stage='approved')
 AND (p_after IS NULL OR b.id>p_after)
 AND ref.key IS NOT NULL AND (p_reference IS NULL OR ref.key=p_reference)
 AND (terms IS NULL OR project_budget_live.register_search_vector(b.temporary_ref,b.stage,b.document)@@terms)
 AND EXISTS(SELECT FROM authorized_scopes a WHERE a.workflow_company_id=b.workflow_company_id AND a.department_ids IS NOT DISTINCT FROM b.department_ids)
 -- A candidate has another separately report-authorized budget with the same
 -- reference. Do not infer eligibility from the current page or search term.
 AND EXISTS(SELECT FROM project_budget_live.budgets other
 WHERE other.id<>b.id AND other.stage<>'archived' AND (NOT p_approved_only OR other.stage='approved')
 AND project_budget_live.merge_reference_key(other.reference_order_id,other.source_order_id,other.reference_customer_id,other.reference_project_id)=ref.key
 AND EXISTS(SELECT FROM authorized_scopes a WHERE a.workflow_company_id=other.workflow_company_id AND a.department_ids IS NOT DISTINCT FROM other.department_ids))
 ORDER BY b.id LIMIT lim+1
 ) q;
 IF jsonb_array_length(found_rows)>lim THEN RETURN jsonb_build_object('records',found_rows-lim,'after',found_rows->(lim-1)->>'id'); END IF;
 RETURN jsonb_build_object('records',found_rows,'after',NULL);
END $$;
REVOKE ALL ON FUNCTION public.project_budget_merge_candidates(boolean,uuid,int,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.project_budget_merge_candidates(boolean,uuid,int,text,text) TO authenticated;

-- Request Comparison has an exact, individually authorized report. Keep its
-- existing day-level calculation in the browser for ONE selected request only.
-- No changes to the broader grouped report or its financial semantics.
CREATE FUNCTION public.project_budget_request_report_candidates(p_after uuid DEFAULT NULL,p_limit int DEFAULT 50,p_search text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE lim int:=least(50,greatest(1,coalesce(p_limit,50))); terms tsquery; found_rows jsonb;
BEGIN
 PERFORM budget_v2.require_operations_identity();
 PERFORM project_budget_live.workflow_actor_session();
 IF length(coalesce(p_search,''))>240 THEN RAISE EXCEPTION 'Search is limited to 240 characters' USING ERRCODE='22023'; END IF;
 IF nullif(btrim(p_search),'') IS NOT NULL THEN
  SELECT (string_agg(quote_literal(tok)||':*',' & '))::tsquery INTO terms
  FROM unnest(tsvector_to_array(to_tsvector('pg_catalog.simple'::regconfig,p_search))) tok;
  IF terms IS NULL THEN RETURN jsonb_build_object('records','[]'::jsonb,'after',NULL); END IF;
 END IF;
 WITH scopes AS MATERIALIZED (
 SELECT DISTINCT workflow_company_id,department_ids FROM project_budget_live.budgets WHERE stage<>'archived'
 ), authorized_scopes AS MATERIALIZED (
 SELECT * FROM scopes s WHERE 'request'=ANY(project_budget_live.report_kinds(s.workflow_company_id,s.department_ids))
 )
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',q.id,'ref',q.temporary_ref,'po',q.po,'orderStatus',q.order_status,
 'budgetNumber',q.budget_number,'project',q.project,'customer',q.customer,'department',q.department) ORDER BY q.id),'[]'::jsonb) INTO found_rows
 FROM (
 SELECT b.id,b.temporary_ref,b.document->'po' po,b.document->'orderStatus' order_status,b.document->'budgetNumber' budget_number,
 b.document->'project' project,b.document->'customer' customer,b.document->'department' department
 FROM project_budget_live.budgets b
 WHERE b.stage<>'archived' AND (p_after IS NULL OR b.id>p_after)
 AND (terms IS NULL OR project_budget_live.register_search_vector(b.temporary_ref,b.stage,b.document)@@terms)
 AND EXISTS(SELECT FROM authorized_scopes a WHERE a.workflow_company_id=b.workflow_company_id AND a.department_ids IS NOT DISTINCT FROM b.department_ids)
 ORDER BY b.id LIMIT lim+1
 ) q;
 IF jsonb_array_length(found_rows)>lim THEN RETURN jsonb_build_object('records',found_rows-lim,'after',found_rows->(lim-1)->>'id'); END IF;
 RETURN jsonb_build_object('records',found_rows,'after',NULL);
END $$;

CREATE FUNCTION public.project_budget_request_report_open(p_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE existing project_budget_live.budgets;
BEGIN
 PERFORM budget_v2.require_operations_identity();
 PERFORM project_budget_live.workflow_actor_session();
 SELECT * INTO existing FROM project_budget_live.budgets b WHERE b.id=p_id AND b.stage<>'archived';
 IF NOT FOUND OR NOT ('request'=ANY(project_budget_live.report_kinds(existing.workflow_company_id,existing.department_ids))) THEN
  RAISE EXCEPTION 'Request comparison permission required' USING ERRCODE='42501';
 END IF;
 RETURN project_budget_live.pack(existing);
END $$;
REVOKE ALL ON FUNCTION public.project_budget_request_report_candidates(uuid,int,text),public.project_budget_request_report_open(uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.project_budget_request_report_candidates(uuid,int,text),public.project_budget_request_report_open(uuid) TO authenticated;
