-- Read-only indexed Budget register; full documents are returned by explicit ID only.
-- No write, workflow, financial arithmetic, or existing grant changes.
CREATE FUNCTION project_budget_live.register_search_vector(p_ref text,p_stage text,p_document jsonb)
RETURNS tsvector LANGUAGE sql IMMUTABLE SET search_path='' AS $$
 SELECT to_tsvector('pg_catalog.simple'::regconfig,
  coalesce(p_ref,'')||' '||coalesce(p_document->>'budgetNumber','')||' '||
  coalesce(p_document->>'po','')||' '||coalesce(p_document->>'project','')||' '||
  coalesce(p_document->>'customer','')||' '||coalesce(p_document->>'department','')||' '||
  coalesce(p_document->>'companyName','')||' '||coalesce(p_document->>'company','')||' '||coalesce(p_stage,''))
$$;
REVOKE ALL ON FUNCTION project_budget_live.register_search_vector(text,text,jsonb) FROM PUBLIC,anon,authenticated;
CREATE INDEX budget_register_search_idx ON project_budget_live.budgets USING gin(project_budget_live.register_search_vector(temporary_ref,stage,document)) WHERE stage<>'archived';
CREATE INDEX budget_register_active_id_idx ON project_budget_live.budgets(id) WHERE stage<>'archived';
CREATE INDEX budget_register_stage_id_idx ON project_budget_live.budgets(stage,id) WHERE stage<>'archived';
CREATE INDEX budget_register_company_id_idx ON project_budget_live.budgets(workflow_company_id,id) WHERE stage<>'archived';
CREATE INDEX budget_register_department_id_idx ON project_budget_live.budgets(workflow_company_id,workflow_owner_department_id,id) WHERE stage<>'archived';

-- Deliberately allowlist the fields consumed by the register, never put the
-- cost schedules, bills, document blobs, or rates in the list response.
CREATE FUNCTION project_budget_live.register_header(b project_budget_live.budgets,rights jsonb)
RETURNS jsonb LANGUAGE sql STABLE SET search_path='' AS $$
 SELECT jsonb_build_object('id',b.id,'ref',b.temporary_ref,'version',b.version,'workflow',b.stage,
  'budgetNumber',b.document->'budgetNumber','project',b.document->'project','customer',b.document->'customer',
  'po',coalesce(b.document->'po','""'::jsonb),'department',b.document->'department',
  'companyName',b.document->'companyName','company',b.document->'company',
  'companyId',b.workflow_company_id,'departmentId',b.workflow_owner_department_id,
  'orderStatus',b.document->'orderStatus','projectValueBeforeVat',b.document->'projectValueBeforeVat',
  'projectValueAfterVat',b.document->'projectValueAfterVat','projectVatRate',b.document->'projectVatRate',
  'commercialTermsVersion',b.document->'commercialTermsVersion','sharedOrderId',coalesce(b.reference_order_id,b.source_order_id),
  'sharedReferenceOrderId',b.reference_order_id,'sourceCustomerId',b.reference_customer_id,
  'sourceProjectId',b.reference_project_id,'independentReference',b.reference_project_id IS NOT NULL,
  'updatedAt',b.updated_at)||rights
$$;
REVOKE ALL ON FUNCTION project_budget_live.register_header(project_budget_live.budgets,jsonb) FROM PUBLIC,anon,authenticated;

CREATE FUNCTION public.project_budget_register_page(p_after uuid DEFAULT NULL,p_limit int DEFAULT 50,p_search text DEFAULT NULL,
 p_stage text DEFAULT NULL,p_company uuid DEFAULT NULL,p_department bigint DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE lim int:=least(50,greatest(1,coalesce(p_limit,50))); terms tsquery; found_rows jsonb;
BEGIN
 PERFORM budget_v2.require_operations_identity();
 PERFORM project_budget_live.workflow_actor_session();
 IF length(coalesce(p_search,''))>240 THEN RAISE EXCEPTION 'Search is limited to 240 characters' USING ERRCODE='22023'; END IF;
 IF p_stage IS NOT NULL AND p_stage NOT IN ('draft','submitted','reviewed','procurement_reviewed','approved') THEN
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
END $$;
REVOKE ALL ON FUNCTION public.project_budget_register_page(uuid,int,text,text,uuid,bigint) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.project_budget_register_page(uuid,int,text,text,uuid,bigint) TO authenticated;

CREATE FUNCTION public.project_budget_open(p_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE existing project_budget_live.budgets; rights jsonb;
BEGIN
 PERFORM budget_v2.require_operations_identity();
 PERFORM project_budget_live.workflow_actor_session();
 SELECT * INTO existing FROM project_budget_live.budgets b WHERE b.id=p_id AND b.stage<>'archived';
 IF NOT FOUND THEN RAISE EXCEPTION 'Budget is not available' USING ERRCODE='42501'; END IF;
 rights:=project_budget_live.workflow_assignment_state(existing);
 IF rights->'mayView' IS DISTINCT FROM 'true'::jsonb THEN RAISE EXCEPTION 'Budget is not available' USING ERRCODE='42501'; END IF;
 RETURN project_budget_live.pack(existing);
END $$;
REVOKE ALL ON FUNCTION public.project_budget_open(uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.project_budget_open(uuid) TO authenticated;

-- Cross-budget actual duplicate preview after removing the browser-wide document
-- download. Return only input positions (never another budget's identity or data).
-- The existing transactional replace_keys write guard remains authoritative.
CREATE INDEX budget_detail_key_prefix_idx ON project_budget_live.detail_keys USING spgist(key);
CREATE FUNCTION public.project_budget_actual_conflicts(p_id uuid,p_rows jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE existing project_budget_live.budgets; rights jsonb; conflicts jsonb;
BEGIN
 PERFORM budget_v2.require_operations_identity();PERFORM project_budget_live.workflow_actor_session();
 SELECT * INTO existing FROM project_budget_live.budgets b WHERE b.id=p_id AND b.stage<>'archived';
 IF NOT FOUND THEN RAISE EXCEPTION 'Budget is not available' USING ERRCODE='42501'; END IF;
 rights:=project_budget_live.workflow_assignment_state(existing);
 IF rights->'mayView' IS DISTINCT FROM 'true'::jsonb OR rights->'mayEnterActualCosts' IS DISTINCT FROM 'true'::jsonb THEN
  RAISE EXCEPTION 'Actual cost entry permission required' USING ERRCODE='42501'; END IF;
 IF jsonb_typeof(p_rows) IS DISTINCT FROM 'array' OR jsonb_array_length(p_rows)>500 OR octet_length(p_rows::text)>1500000 THEN
  RAISE EXCEPTION 'Invalid duplicate preview batch' USING ERRCODE='22023'; END IF;
 IF EXISTS(SELECT FROM jsonb_array_elements(p_rows) x(v) WHERE jsonb_typeof(x.v->'row') IS DISTINCT FROM 'object'
  OR NOT EXISTS(SELECT FROM jsonb_array_elements(project_budget_live.company_cost_categories(existing.workflow_company_id)) cat(v)
     WHERE cat.v->>'category_key'=x.v->>'key' AND (cat.v->'enabled'='true'::jsonb
       OR coalesce(existing.document->'selectedCostCategories' ? (x.v->>'key'),false)
       OR coalesce(jsonb_array_length(existing.document->'data'->'plan'->(x.v->>'key')),0)>0
       OR coalesce(jsonb_array_length(existing.document->'data'->'actual'->(x.v->>'key')),0)>0)))
 THEN RAISE EXCEPTION 'Cost category is not available in this budget' USING ERRCODE='42501'; END IF;
 WITH entries AS (
  SELECT x.v->>'key' category,x.v->'row' r,x.n
  FROM jsonb_array_elements(p_rows) WITH ORDINALITY x(v,n)
  WHERE x.v->'row'->>'mode'='Detailed' AND project_budget_live.norm(x.v->'row'->>'source')<>''
 ), keys AS (
  SELECT n,project_budget_live.detail_key('actual',category,r-'duplicateReviewId',project_budget_live.amount(category,r)) base_key,
   project_budget_live.detail_key('actual',category,r-array['movementType','duplicateReviewId'],project_budget_live.amount(category,r)) legacy_key
  FROM entries
 )
 SELECT coalesce(jsonb_agg(k.n-1 ORDER BY k.n),'[]'::jsonb) INTO conflicts
 FROM keys k WHERE EXISTS(
  SELECT FROM project_budget_live.detail_keys d WHERE d.budget_id<>p_id AND (
    d.key=k.base_key OR d.key=k.legacy_key
    OR d.key ^@ (left(k.base_key,length(k.base_key)-1)||', {"reviewed":')
    OR d.key ^@ (left(k.legacy_key,length(k.legacy_key)-1)||', {"reviewed":')
    OR (k.base_key=k.legacy_key AND d.key ^@ (left(k.legacy_key,length(k.legacy_key)-1)||','))
  )
 );
 RETURN conflicts;
END $$;
REVOKE ALL ON FUNCTION public.project_budget_actual_conflicts(uuid,jsonb) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.project_budget_actual_conflicts(uuid,jsonb) TO authenticated;
