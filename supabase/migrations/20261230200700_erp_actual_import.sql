-- ERP actual cost importer. No production data or mappings seeded.
-- Existing Project Budgeting identity and permission predicates are authoritative.
CREATE TABLE project_budget_live.erp_map_revision (
 company_id uuid PRIMARY KEY REFERENCES pras_private.companies(id),
 version bigint NOT NULL DEFAULT 0 CHECK(version>=0)
);
CREATE TABLE project_budget_live.erp_mapping (
 company_id uuid NOT NULL REFERENCES pras_private.companies(id), kind text NOT NULL CHECK(kind IN ('company','department','project','account','main_account')),
 code text NOT NULL CHECK(length(code) BETWEEN 1 AND 120), name text NOT NULL CHECK(length(name) BETWEEN 1 AND 500),
 target jsonb NOT NULL CHECK(jsonb_typeof(target)='object'), changed_by uuid NOT NULL, changed_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(company_id,kind,code)
);
CREATE TABLE project_budget_live.erp_mapping_history (
 company_id uuid NOT NULL REFERENCES pras_private.companies(id), version bigint NOT NULL, kind text NOT NULL, code text NOT NULL,
 old_mapping jsonb, new_mapping jsonb NOT NULL, changed_by uuid NOT NULL, changed_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(company_id,version,kind,code)
);
CREATE TABLE project_budget_live.erp_import_batch(
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),company_id uuid NOT NULL REFERENCES pras_private.companies(id),
 source_company text NOT NULL, source_company_name text NOT NULL, sha256 text NOT NULL CHECK(sha256 ~ '^[0-9a-f]{64}$'),
 as_of date NOT NULL, map_version bigint NOT NULL, created_by uuid NOT NULL,created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 state text NOT NULL DEFAULT 'staging' CHECK(state IN ('staging','activated','cancelled')),
 last_chunk int NOT NULL DEFAULT 0,last_row_no bigint NOT NULL DEFAULT 1,activated_by uuid,activated_at timestamptz, CHECK(last_chunk>=0 AND last_row_no>=1)
);
CREATE UNIQUE INDEX erp_import_one_pending ON project_budget_live.erp_import_batch(company_id) WHERE state='staging';
CREATE TABLE project_budget_live.erp_month(
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),company_id uuid NOT NULL REFERENCES pras_private.companies(id),
 fiscal_year int NOT NULL CHECK(fiscal_year BETWEEN 1900 AND 2200),fiscal_month int NOT NULL CHECK(fiscal_month BETWEEN 1 AND 12),
 active_batch_id uuid REFERENCES project_budget_live.erp_import_batch(id),latest_through date, latest_as_of date,closed bool NOT NULL DEFAULT false,
 UNIQUE(company_id,fiscal_year,fiscal_month),CHECK((active_batch_id IS NULL)=(latest_through IS NULL)),CHECK((active_batch_id IS NULL)=(latest_as_of IS NULL))
);
CREATE TABLE project_budget_live.erp_import_period(
 batch_id uuid NOT NULL REFERENCES project_budget_live.erp_import_batch(id),month_id uuid NOT NULL REFERENCES project_budget_live.erp_month(id),
 coverage_from date NOT NULL,coverage_to date NOT NULL,previous_batch_id uuid REFERENCES project_budget_live.erp_import_batch(id),was_closed boolean NOT NULL,
 expected_rows bigint NOT NULL CHECK(expected_rows>=0),expected_posted bigint NOT NULL CHECK(expected_posted>=0 AND expected_posted<=expected_rows),
 expected_dr numeric(38,8) NOT NULL,expected_cr numeric(38,8) NOT NULL,
 received_rows bigint NOT NULL DEFAULT 0,posted_rows bigint NOT NULL DEFAULT 0,source_dr numeric(38,8) NOT NULL DEFAULT 0,source_cr numeric(38,8) NOT NULL DEFAULT 0,
 ignored_rows bigint NOT NULL DEFAULT 0,ignored_dr numeric(38,8) NOT NULL DEFAULT 0,ignored_cr numeric(38,8) NOT NULL DEFAULT 0,
 CHECK(coverage_from<=coverage_to),PRIMARY KEY(batch_id,month_id)
);
CREATE TABLE project_budget_live.erp_import_chunk(
 batch_id uuid NOT NULL REFERENCES project_budget_live.erp_import_batch(id),chunk_no int NOT NULL CHECK(chunk_no>0),payload_hash text NOT NULL,
 row_count int NOT NULL CHECK(row_count BETWEEN 1 AND 1000), first_row bigint NOT NULL,last_row bigint NOT NULL,CHECK(first_row<=last_row),
 PRIMARY KEY(batch_id,chunk_no)
);
CREATE TABLE project_budget_live.erp_actual_lines(
 batch_id uuid NOT NULL, month_id uuid NOT NULL, row_no bigint NOT NULL CHECK(row_no>1),
 trans_date date NOT NULL,account_code text NOT NULL,account_name text NOT NULL,main_account_code text NOT NULL,main_account_name text NOT NULL,
 department_code text NOT NULL,department_name text NOT NULL,project_code text NOT NULL,project_name text NOT NULL,
 doc_code text NOT NULL,trans_no text NOT NULL,
 department_id bigint,project_id bigint,scope text NOT NULL CHECK(scope IN ('company','department','project','exception')),
 cost_role text CHECK(cost_role IN ('direct','overhead','non_operating')),
 cost_key text CHECK(cost_key IN ('materials','labor','equipment','services','contract','assets','supplies','administrative','finance','zakat','other_expense')),
 dr_sar numeric(28,8) NOT NULL,cr_sar numeric(28,8) NOT NULL,issue text,
 CHECK((scope='exception')=(issue IS NOT NULL)),CHECK((scope='exception')=(cost_key IS NULL)),CHECK((scope='exception')=(cost_role IS NULL)),
 CHECK((scope='company' AND department_id IS NULL AND project_id IS NULL) OR (scope='department' AND department_id IS NOT NULL AND project_id IS NULL)
 OR (scope='project' AND department_id IS NOT NULL AND project_id IS NOT NULL) OR scope='exception'),
 PRIMARY KEY(batch_id,row_no),FOREIGN KEY(batch_id,month_id) REFERENCES project_budget_live.erp_import_period(batch_id,month_id)
);
CREATE INDEX erp_actual_by_month ON project_budget_live.erp_actual_lines(month_id,batch_id,scope,trans_date);
CREATE TABLE project_budget_live.erp_actual_daily(
 batch_id uuid NOT NULL, month_id uuid NOT NULL, trans_date date NOT NULL, department_id bigint, project_id bigint, scope text NOT NULL,
 cost_key text NOT NULL,cost_role text NOT NULL CHECK(cost_role IN ('direct','overhead','non_operating')), dr_sar numeric(38,8) NOT NULL,cr_sar numeric(38,8) NOT NULL,line_count bigint NOT NULL,
 FOREIGN KEY(batch_id,month_id) REFERENCES project_budget_live.erp_import_period(batch_id,month_id)
);
CREATE INDEX erp_actual_daily_active ON project_budget_live.erp_actual_daily(month_id,batch_id,trans_date);
CREATE TABLE project_budget_live.erp_actual_exceptions(
 batch_id uuid NOT NULL, month_id uuid NOT NULL,issue text NOT NULL,dr_sar numeric(38,8) NOT NULL,cr_sar numeric(38,8) NOT NULL,line_count bigint NOT NULL,
 PRIMARY KEY(batch_id,month_id,issue),FOREIGN KEY(batch_id,month_id) REFERENCES project_budget_live.erp_import_period(batch_id,month_id)
);
DO $$ DECLARE t text;
BEGIN
 FOREACH t IN ARRAY ARRAY['erp_map_revision','erp_mapping','erp_mapping_history','erp_import_batch','erp_month','erp_import_period','erp_import_chunk','erp_actual_lines','erp_actual_daily','erp_actual_exceptions'] LOOP
  EXECUTE format('ALTER TABLE project_budget_live.%I ENABLE ROW LEVEL SECURITY',t);
  EXECUTE format('REVOKE ALL ON TABLE project_budget_live.%I FROM PUBLIC,anon,authenticated',t);
 END LOOP;
END $$;
CREATE VIEW project_budget_live.erp_actual_rollup AS
 SELECT m.company_id,m.fiscal_year,m.fiscal_month,d.trans_date,d.department_id,d.project_id,d.scope,d.cost_key,d.cost_role,d.dr_sar,d.cr_sar,
  d.dr_sar-d.cr_sar amount_sar,d.line_count
 FROM project_budget_live.erp_month m JOIN project_budget_live.erp_actual_daily d ON d.month_id=m.id AND d.batch_id=m.active_batch_id;
CREATE VIEW project_budget_live.erp_actual_exception_rollup AS
 SELECT m.company_id,m.fiscal_year,m.fiscal_month,d.issue,d.line_count,d.dr_sar,d.cr_sar,d.dr_sar-d.cr_sar amount_sar
 FROM project_budget_live.erp_month m JOIN project_budget_live.erp_actual_exceptions d ON d.month_id=m.id AND d.batch_id=m.active_batch_id;
REVOKE ALL ON TABLE project_budget_live.erp_actual_rollup,project_budget_live.erp_actual_exception_rollup FROM PUBLIC,anon,authenticated;
CREATE FUNCTION project_budget_live.erp_norm(p text) RETURNS text LANGUAGE sql IMMUTABLE SET search_path TO '' AS $$
 SELECT CASE WHEN lower(btrim(coalesce(p,''))) IN ('','none','null','n/a') THEN '' ELSE lower(regexp_replace(btrim(p),'[[:space:]]+',' ','g')) END
$$;
CREATE UNIQUE INDEX erp_source_company_single_owner ON project_budget_live.erp_mapping(code,project_budget_live.erp_norm(name)) WHERE kind='company';
CREATE FUNCTION project_budget_live.erp_guard(p_company uuid,p_finance bool DEFAULT false) RETURNS void LANGUAGE plpgsql STABLE SET search_path TO '' AS $$
BEGIN
 PERFORM budget_v2.require_operations_identity();PERFORM project_budget_live.workflow_actor_session();
 IF p_company IS NULL OR NOT EXISTS(SELECT FROM pras_private.companies WHERE id=p_company) OR NOT (
   coalesce(project_budget_live.master_finance_access(p_company),false) OR
   (NOT p_finance AND coalesce(project_budget_live.controller_allowed(p_company),false))
 ) THEN RAISE EXCEPTION 'ERP actual costs access denied' USING ERRCODE='42501';END IF;
END $$;
CREATE FUNCTION project_budget_live.erp_project_scope_ok(p_company uuid,p_dept bigint,p_project bigint)
 RETURNS boolean LANGUAGE sql STABLE SET search_path TO '' AS $$
 SELECT project_budget_live.master_scope(p_company,p_dept) AND COALESCE(workspace_org_private.shared_project_company_exists(p_company,p_project),false) AND EXISTS(
 SELECT FROM budget_v2.projects p WHERE p.id=p_project AND (
 p.budget_shared_global OR p.department_id=p_dept OR EXISTS(SELECT FROM workspace_org_private.shared_project_department_definition q
 WHERE q.project_id=p.id AND q.company_id=p_company AND q.primary_department_id=p_dept)
 OR EXISTS(SELECT FROM budget_v2.order_departments q WHERE q.project_id=p.id AND q.department_id=p_dept)
 OR (p.budget_shared_global AND EXISTS(SELECT FROM budget_v2.orders q WHERE q.project_id=p.id AND (q.primary_department_id=p_dept OR p_dept=ANY(q.secondary_department_ids))))
 OR (p.budget_shared_global AND EXISTS(SELECT FROM project_budget_live.budgets b WHERE b.workflow_company_id=p_company AND (b.reference_project_id=p.id OR EXISTS(SELECT FROM budget_v2.orders q WHERE q.id=b.source_order_id AND q.project_id=p.id)) AND p_dept=ANY(b.department_ids)))
 OR (EXISTS(SELECT FROM workspace_org_private.shared_project_company_enrollment q WHERE q.project_id=p.id AND q.company_id=p_company)
 AND EXISTS(SELECT FROM workspace_org_private.shared_project_department_definition d WHERE d.project_id=p.id AND d.company_id=p_company AND d.primary_department_id=p_dept))
 ))
$$;
CREATE FUNCTION public.project_budget_erp_map_save(p_company uuid,p_mapping jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS $$
DECLARE v bigint; x record; old jsonb; t jsonb; role_name text;dst_dept bigint;dst_project bigint;dst_depts bigint[];n int:=0;
BEGIN
 PERFORM project_budget_live.erp_guard(p_company,true);
 IF jsonb_typeof(p_mapping) IS DISTINCT FROM 'array' OR jsonb_array_length(p_mapping)<1 OR jsonb_array_length(p_mapping)>1500 OR octet_length(p_mapping::text)>1000000 THEN RAISE EXCEPTION 'Mapping list must contain 1–1500 approved entries';END IF;
 IF EXISTS(SELECT FROM jsonb_to_recordset(p_mapping) AS j(kind text,code text) GROUP BY kind,btrim(code) HAVING count(*)>1) THEN RAISE EXCEPTION 'Duplicate mapping code';END IF;
 INSERT INTO project_budget_live.erp_map_revision(company_id) VALUES(p_company) ON CONFLICT DO NOTHING;
 UPDATE project_budget_live.erp_map_revision SET version=version+1 WHERE company_id=p_company RETURNING version INTO v;
 FOR x IN SELECT * FROM jsonb_to_recordset(p_mapping) AS j(kind text,code text,name text,target jsonb) LOOP
  x.code:=btrim(x.code);x.name:=btrim(x.name);
  IF x.kind IS NULL OR x.kind NOT IN ('company','department','project','account','main_account') OR project_budget_live.erp_norm(x.code)='' OR project_budget_live.erp_norm(x.name)='' OR jsonb_typeof(x.target)<>'object' THEN RAISE EXCEPTION 'Invalid source mapping identity';END IF;
  t:=x.target;dst_dept:=NULL;dst_project:=NULL;dst_depts:=NULL;
  IF x.kind='company' THEN
   IF t->>'company_id' IS DISTINCT FROM p_company::text THEN RAISE EXCEPTION 'Company aliases are scoped to the selected company';END IF;
   IF EXISTS(SELECT FROM project_budget_live.erp_mapping m WHERE m.kind='company' AND m.company_id<>p_company AND m.code=x.code AND project_budget_live.erp_norm(m.name)=project_budget_live.erp_norm(x.name)) THEN RAISE EXCEPTION 'Source company identity already mapped';END IF;
   t:=jsonb_build_object('company_id',p_company);
  ELSIF x.kind='department' THEN
   dst_dept:=(t->>'department_id')::bigint;
   IF t->>'scope'='company' AND dst_dept IS NULL THEN
    t:=jsonb_build_object('scope','company','department_id',NULL,'override_project',COALESCE(t->>'override_project'='true',false));
   ELSIF COALESCE(t->>'scope','department')='department' AND COALESCE(project_budget_live.master_scope(p_company,dst_dept),false) THEN
    t:=jsonb_build_object('scope','department','department_id',dst_dept);
   ELSE RAISE EXCEPTION 'Invalid company department mapping';END IF;
  ELSIF x.kind='project' THEN
   dst_dept:=(t->>'department_id')::bigint;dst_project:=(t->>'project_id')::bigint;
   IF t->>'scope'='project' THEN
    IF t->'department_ids' IS NOT NULL AND t->'department_ids' IS DISTINCT FROM 'null'::jsonb THEN
     IF jsonb_typeof(t->'department_ids')<>'array' OR jsonb_array_length(t->'department_ids') NOT BETWEEN 1 AND 100 THEN RAISE EXCEPTION 'Invalid project department list';END IF;
     SELECT array_agg(DISTINCT j.dept_id::bigint ORDER BY j.dept_id::bigint) INTO dst_depts FROM jsonb_array_elements_text(t->'department_ids') j(dept_id);
    ELSE dst_depts:=ARRAY[dst_dept];END IF;
    IF cardinality(dst_depts) IS NULL OR cardinality(dst_depts)=0 OR (dst_dept IS NOT NULL AND NOT COALESCE(dst_dept=ANY(dst_depts),false)) OR EXISTS(SELECT FROM unnest(dst_depts) d WHERE NOT COALESCE(project_budget_live.erp_project_scope_ok(p_company,d,dst_project),false)) THEN
     RAISE EXCEPTION 'Invalid or unverified company/project/department scope';
    END IF;
    dst_dept:=CASE WHEN cardinality(dst_depts)=1 THEN dst_depts[1] ELSE NULL END;
   ELSIF t->>'scope'='department' AND dst_project IS NULL AND ((t->>'use_source_department'='true' AND dst_dept IS NULL) OR COALESCE(project_budget_live.master_scope(p_company,dst_dept),false)) THEN NULL;
   ELSIF t->>'scope' IN('company','source') AND dst_project IS NULL AND dst_dept IS NULL THEN NULL;
   ELSE RAISE EXCEPTION 'Invalid or unverified company/project/department scope';END IF;
   t:=jsonb_build_object('scope',t->>'scope','department_id',dst_dept,'department_ids',dst_depts,'project_id',dst_project,'use_source_department',t->>'scope'='department' AND COALESCE(t->>'use_source_department'='true',false));
  ELSE
   IF t->>'disposition' IS NULL OR t->>'disposition' NOT IN ('cost','ignore','review') OR
    (t->>'disposition'='cost' AND (t->>'cost_key' IS NULL OR t->>'cost_key' NOT IN ('materials','labor','equipment','services','contract','assets','supplies','administrative','finance','zakat','other_expense'))) OR
    (t->>'disposition'<>'cost' AND t->>'cost_key' IS NOT NULL) OR
    (x.kind='main_account' AND t->>'inherit' IS DISTINCT FROM 'true') THEN RAISE EXCEPTION 'Invalid approved account disposition';END IF;
   role_name:=NULL;
   IF t->>'disposition'='cost' THEN
    role_name:=coalesce(t->>'cost_role',CASE WHEN t->>'cost_key' IN ('finance','zakat','other_expense') THEN 'non_operating'
       WHEN x.code LIKE '6%' THEN 'overhead' WHEN x.code LIKE '8%' THEN 'non_operating' ELSE 'direct' END);
    IF role_name NOT IN ('direct','overhead','non_operating') OR (t->>'cost_key' IN ('finance','zakat','other_expense') AND role_name<>'non_operating') THEN RAISE EXCEPTION 'Invalid cost responsibility role';END IF;
   END IF;
   IF t->>'override_expense_flag'='true' AND (x.kind<>'account' OR t->>'disposition'<>'ignore' OR length(btrim(coalesce(t->>'reason','')))<5 OR length(t->>'reason')>500) THEN RAISE EXCEPTION 'Explicit Finance reason required for an expense-flag override';END IF;
   t:=jsonb_build_object('disposition',t->>'disposition','cost_key',t->>'cost_key','cost_role',role_name,'inherit',x.kind='main_account',
    'override_expense_flag',COALESCE(t->>'override_expense_flag'='true',false),'reason',nullif(btrim(coalesce(t->>'reason','')),''));
  END IF;
  SELECT to_jsonb(m) INTO old FROM project_budget_live.erp_mapping m WHERE m.company_id=p_company AND m.kind=x.kind AND m.code=x.code;
  INSERT INTO project_budget_live.erp_mapping(company_id,kind,code,name,target,changed_by) VALUES(p_company,x.kind,x.code,x.name,t,auth.uid())
   ON CONFLICT(company_id,kind,code) DO UPDATE SET name=excluded.name,target=excluded.target,changed_by=excluded.changed_by,changed_at=clock_timestamp();
  INSERT INTO project_budget_live.erp_mapping_history(company_id,version,kind,code,old_mapping,new_mapping,changed_by)
   VALUES(p_company,v,x.kind,x.code,old,jsonb_build_object('name',x.name,'target',t),auth.uid());
  n:=n+1;
 END LOOP;
 RETURN jsonb_build_object('version',v,'saved',n);
END $$;
CREATE FUNCTION public.project_budget_erp_catalog(p_company uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path TO '' AS $$
DECLARE fin bool;result jsonb;
BEGIN
 PERFORM project_budget_live.erp_guard(p_company);
 fin:=COALESCE(project_budget_live.master_finance_access(p_company),false);
 SELECT jsonb_build_object('finance',fin,'mapping_version',COALESCE((SELECT version FROM project_budget_live.erp_map_revision WHERE company_id=p_company),0),
 'months',COALESCE((SELECT jsonb_agg(jsonb_build_object('year',fiscal_year,'month',fiscal_month,'through',latest_through,'closed',closed,'active',active_batch_id IS NOT NULL,'batch',CASE WHEN fin THEN active_batch_id ELSE NULL END) ORDER BY fiscal_year,fiscal_month) FROM project_budget_live.erp_month WHERE company_id=p_company),'[]'::jsonb),
 'pending',(SELECT jsonb_build_object('batch',id,'mine',created_by=auth.uid(),'created_at',created_at,'as_of',as_of,'last_chunk',last_chunk) FROM project_budget_live.erp_import_batch WHERE company_id=p_company AND state='staging'),
 'company_aliases',COALESCE((SELECT jsonb_agg(jsonb_build_object('code',code,'name',name)) FROM project_budget_live.erp_mapping WHERE company_id=p_company AND kind='company'),'[]'::jsonb))
 INTO result;
 IF fin THEN
  result:=result||jsonb_build_object('mapping',COALESCE((SELECT jsonb_agg(jsonb_build_object('kind',kind,'code',code,'name',name,'target',target) ORDER BY kind,code) FROM project_budget_live.erp_mapping WHERE company_id=p_company),'[]'::jsonb),
  'departments',COALESCE((SELECT jsonb_agg(jsonb_build_object('id',d.id,'name',d.name,'code',d.code) ORDER BY d.name) FROM budget_v2.departments d WHERE project_budget_live.master_scope(p_company,d.id)),'[]'::jsonb),
  'projects',COALESCE((SELECT jsonb_agg(jsonb_build_object('id',p.id,'name',p.name,'department_id',d.id,'department_name',d.name) ORDER BY p.name,d.name) FROM budget_v2.projects p CROSS JOIN budget_v2.departments d WHERE project_budget_live.erp_project_scope_ok(p_company,d.id,p.id)),'[]'::jsonb));
 END IF;
 RETURN result;
END $$;
-- Manifest confirms each coverage period explicitly (including zero-row months).
CREATE FUNCTION public.project_budget_erp_begin(p_company uuid,p_source_company text,p_source_name text,p_sha256 text,p_as_of date,p_periods jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS $$
DECLARE b uuid;v bigint;fin bool; x record;m project_budget_live.erp_month%rowtype;start_date date;end_date date;
BEGIN
 PERFORM project_budget_live.erp_guard(p_company);fin:=COALESCE(project_budget_live.master_finance_access(p_company),false);
 IF p_as_of IS NULL OR p_sha256 IS NULL OR p_sha256 !~ '^[0-9a-f]{64}$' OR jsonb_typeof(p_periods) IS DISTINCT FROM 'array' OR jsonb_array_length(p_periods)<1 OR jsonb_array_length(p_periods)>24 THEN RAISE EXCEPTION 'Invalid import manifest';END IF;
 IF NOT EXISTS(SELECT FROM project_budget_live.erp_mapping WHERE company_id=p_company AND kind='company' AND code=btrim(p_source_company) AND project_budget_live.erp_norm(name)=project_budget_live.erp_norm(p_source_name)) THEN RAISE EXCEPTION 'Finance must confirm the ERP company code and name first';END IF;
 IF (SELECT coalesce(sum(j.expected_rows),0) FROM jsonb_to_recordset(p_periods) j(expected_rows bigint))>500000 THEN RAISE EXCEPTION 'Import manifest exceeds 500,000 source rows';END IF;
 IF EXISTS(SELECT FROM jsonb_to_recordset(p_periods) AS j(year int,month int) GROUP BY year,month HAVING count(*)>1) THEN RAISE EXCEPTION 'Duplicate period in manifest';END IF;
 INSERT INTO project_budget_live.erp_map_revision(company_id) VALUES(p_company) ON CONFLICT DO NOTHING;
 SELECT version INTO v FROM project_budget_live.erp_map_revision WHERE company_id=p_company FOR SHARE;
 INSERT INTO project_budget_live.erp_import_batch(company_id,source_company,source_company_name,sha256,as_of,map_version,created_by)
 VALUES(p_company,btrim(p_source_company),btrim(p_source_name),p_sha256,p_as_of,v,auth.uid()) RETURNING id INTO b;
 FOR x IN SELECT * FROM jsonb_to_recordset(p_periods) AS j(year int,month int,"from" date,"to" date,expected_rows bigint,expected_posted bigint,expected_dr numeric,expected_cr numeric) ORDER BY year,month LOOP
  IF x.year IS NULL OR x.year NOT BETWEEN 1900 AND 2200 OR x.month IS NULL OR x.month NOT BETWEEN 1 AND 12 THEN RAISE EXCEPTION 'Invalid fiscal month';END IF;
  start_date:=make_date(x.year,x.month,1);end_date:=(start_date+interval '1 month -1 day')::date;
  IF x."from" IS DISTINCT FROM start_date OR x."to" IS NULL OR x."to"<start_date OR x."to">end_date OR x."to">p_as_of
   OR (x."to"<>end_date AND EXISTS(SELECT FROM jsonb_to_recordset(p_periods) j(year int,month int) WHERE (j.year,j.month)>(x.year,x.month))) THEN RAISE EXCEPTION 'Select complete months or current month-to-date starting on day 1';END IF;
  IF x.expected_rows IS NULL OR x.expected_rows<0 OR x.expected_rows>500000 OR x.expected_posted IS NULL OR x.expected_posted<0 OR x.expected_posted>x.expected_rows
   OR x.expected_dr IS NULL OR x.expected_cr IS NULL OR x.expected_dr::text IN ('NaN','Infinity','-Infinity') OR x.expected_cr::text IN ('NaN','Infinity','-Infinity')
   OR scale(x.expected_dr)>8 OR scale(x.expected_cr)>8 THEN RAISE EXCEPTION 'Invalid reconciliation manifest';END IF;
  INSERT INTO project_budget_live.erp_month(company_id,fiscal_year,fiscal_month) VALUES(p_company,x.year,x.month) ON CONFLICT DO NOTHING;
  SELECT * INTO m FROM project_budget_live.erp_month WHERE company_id=p_company AND fiscal_year=x.year AND fiscal_month=x.month FOR UPDATE;
  IF m.closed AND NOT fin THEN RAISE EXCEPTION 'Closed period correction requires Finance approval' USING ERRCODE='42501';END IF;
  IF m.latest_through>x."to" OR m.latest_as_of>p_as_of THEN RAISE EXCEPTION 'Stale or partial export cannot replace the active month';END IF;
  IF m.active_batch_id IS NOT NULL AND x.expected_rows=0 AND NOT fin THEN RAISE EXCEPTION 'Finance must approve replacement with a zero-row month' USING ERRCODE='42501';END IF;
  INSERT INTO project_budget_live.erp_import_period(batch_id,month_id,coverage_from,coverage_to,previous_batch_id,was_closed,expected_rows,expected_posted,expected_dr,expected_cr)
  VALUES(b,m.id,x."from",x."to",m.active_batch_id,m.closed,x.expected_rows,x.expected_posted,x.expected_dr,x.expected_cr);
 END LOOP;
 RETURN jsonb_build_object('batch',b,'mapping_version',v);
END $$;
-- Bound verified ERP order-code matching by numeric prefix; existing order rows are unchanged.
CREATE INDEX erp_order_project_prefix_idx ON budget_v2.orders ((ltrim(substring(btrim(code) FROM '^([0-9]+)'), '0')));
CREATE FUNCTION project_budget_live.erp_classify(p_company uuid,r jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path TO '' AS $$
DECLARE a project_budget_live.erp_mapping%rowtype;d project_budget_live.erp_mapping%rowtype;p project_budget_live.erp_mapping%rowtype;
 category text:=project_budget_live.erp_norm(r->>'account_category');flag text:=project_budget_live.erp_norm(r->>'expense_flag');
 cost_key text;cost_role text; issue text;dept bigint;proj bigint;allowed_depts bigint[];candidate_project bigint;candidate_count bigint;candidate_depts bigint[];scope text;dept_code text:=btrim(coalesce(r->>'department_code',''));dept_name text:=btrim(coalesce(r->>'department_name',''));project_code text:=btrim(coalesce(r->>'project_code',''));project_name text:=btrim(coalesce(r->>'project_name',''));
BEGIN
 -- Exact approved leaf mapping has priority; changed names are never silently inherited.
 SELECT * INTO a FROM project_budget_live.erp_mapping WHERE company_id=p_company AND kind='account' AND code=r->>'account_code';
 IF FOUND THEN
  IF project_budget_live.erp_norm(a.name)<>project_budget_live.erp_norm(r->>'account_name') THEN issue:='account_identity_changed';END IF;
 ELSE
  SELECT * INTO a FROM project_budget_live.erp_mapping WHERE company_id=p_company AND kind='main_account' AND code=r->>'main_account_code';
  IF FOUND THEN
   IF project_budget_live.erp_norm(a.name)<>project_budget_live.erp_norm(r->>'main_account_name') OR
    (a.target->>'disposition'='cost' AND (flag<>'checked' OR category NOT IN ('expenses','cost of revenue','other expenses'))) THEN issue:='unsafe_parent_inheritance'; END IF;
  END IF;
 END IF;
 IF issue IS NULL THEN
  IF a.code IS NULL THEN
   IF flag='unchecked' AND category IN ('assets','liabilities','equity','revenue','other income') AND r->>'account_code' !~ '^[568]' THEN RETURN jsonb_build_object('scope','ignore');END IF;
   issue:='account_mapping_required';
  ELSIF a.target->>'disposition'='ignore' THEN
   IF (flag='checked' OR category IN ('expenses','cost of revenue','other expenses')) AND a.target->>'override_expense_flag' IS DISTINCT FROM 'true' THEN issue:='ignore_conflicts_with_cost_flag';
   ELSE RETURN jsonb_build_object('scope','ignore');END IF;
  ELSIF a.target->>'disposition'='review' THEN issue:='account_finance_review';
  ELSE cost_key:=a.target->>'cost_key';cost_role:=a.target->>'cost_role';END IF;
 END IF;
 IF issue IS NOT NULL THEN RETURN jsonb_build_object('scope','exception','issue',issue);END IF;
 IF project_budget_live.erp_norm(dept_code)<>'' OR project_budget_live.erp_norm(dept_name)<>'' THEN
  SELECT * INTO d FROM project_budget_live.erp_mapping WHERE company_id=p_company AND kind='department' AND code=dept_code;
  IF d.code IS NULL OR project_budget_live.erp_norm(d.name)<>project_budget_live.erp_norm(dept_name) THEN issue:='department_mapping_required';
  ELSIF d.target->>'scope'='company' THEN dept:=NULL;
  ELSE dept:=(d.target->>'department_id')::bigint;IF NOT coalesce(project_budget_live.master_scope(p_company,dept),false) THEN issue:='department_scope_changed';END IF;END IF;
 END IF;
 IF issue IS NULL AND d.target->>'scope'='company' AND d.target->>'override_project'='true' THEN
  scope:='company';dept:=NULL;proj:=NULL;
 ELSIF project_budget_live.erp_norm(project_code)<>'' OR project_budget_live.erp_norm(project_name)<>'' THEN
  SELECT * INTO p FROM project_budget_live.erp_mapping WHERE company_id=p_company AND kind='project' AND code=project_code;
  -- A new project can inherit an explicit, unique ERP identity already stored in the official customer order code. No fuzzy matching and no production project creation.
  IF p.code IS NULL AND issue IS NULL AND project_code ~ '^[0-9]+$' AND project_budget_live.erp_norm(project_name)<>'' THEN
   WITH matches AS (
    SELECT DISTINCT o.project_id,ad.dept_id department_id FROM budget_v2.orders o
    CROSS JOIN LATERAL regexp_match(btrim(coalesce(o.code,'')),'^([0-9]+)([[:space:]]*:[[:space:]]*|[[:space:]]*-[[:space:]]*|[[:space:]]+)(.+)$') rx(parts)
    CROSS JOIN LATERAL unnest(array_prepend(o.primary_department_id,coalesce(o.secondary_department_ids,'{}'::bigint[]))) AS ad(dept_id)
    WHERE ltrim(substring(btrim(o.code) FROM '^([0-9]+)'), '0')=ltrim(project_code,'0') AND ltrim(rx.parts[1],'0')=ltrim(project_code,'0') AND project_budget_live.erp_norm(rx.parts[3])=project_budget_live.erp_norm(project_name)
     AND COALESCE(project_budget_live.erp_project_scope_ok(p_company,ad.dept_id,o.project_id),false)
   ) SELECT count(DISTINCT project_id),min(project_id),array_agg(DISTINCT department_id ORDER BY department_id) INTO candidate_count,candidate_project,candidate_depts FROM matches;
   IF candidate_count=1 AND cardinality(candidate_depts)>0 THEN
    p.code:=project_code;p.name:=project_name;p.target:=jsonb_build_object('scope','project','project_id',candidate_project,'department_ids',candidate_depts);
   END IF;
  END IF;
  IF p.code IS NULL OR project_budget_live.erp_norm(p.name)<>project_budget_live.erp_norm(project_name) THEN issue:=coalesce(issue,'project_mapping_required');
  ELSIF issue IS NULL THEN
   scope:=p.target->>'scope';
   IF scope='source' THEN scope:=CASE WHEN dept IS NULL THEN 'company' ELSE 'department' END;proj:=NULL;
   ELSIF scope='company' THEN dept:=NULL;proj:=NULL;
   ELSIF scope='project' THEN
    SELECT array_agg(v::bigint ORDER BY v::bigint) INTO allowed_depts FROM jsonb_array_elements_text(p.target->'department_ids') v;
    proj:=(p.target->>'project_id')::bigint;
    IF dept IS NULL THEN
      IF cardinality(allowed_depts)=1 THEN dept:=allowed_depts[1];ELSE issue:='project_department_ambiguous';END IF;
    ELSIF NOT COALESCE(dept=ANY(allowed_depts),false) THEN issue:='project_department_conflict';END IF;
    IF issue IS NULL AND NOT COALESCE(project_budget_live.erp_project_scope_ok(p_company,dept,proj),false) THEN issue:='project_scope_changed';END IF;
   ELSE
    IF p.target->>'use_source_department'='true' THEN
      IF dept IS NULL THEN issue:='overhead_department_required';END IF;
    ELSE
      IF dept IS NOT NULL AND dept IS DISTINCT FROM (p.target->>'department_id')::bigint THEN issue:='project_department_conflict';END IF;
      dept:=(p.target->>'department_id')::bigint;
    END IF;proj:=NULL;
    IF issue IS NULL AND NOT COALESCE(project_budget_live.master_scope(p_company,dept),false) THEN issue:='department_scope_changed';END IF;
   END IF;
  END IF;
 ELSE scope:=CASE WHEN dept IS NULL THEN 'company' ELSE 'department' END;END IF;
 IF issue IS NOT NULL THEN RETURN jsonb_build_object('scope','exception','issue',issue);END IF;
 RETURN jsonb_build_object('scope',scope,'department_id',dept,'project_id',proj,'cost_key',cost_key,'cost_role',cost_role);
END $$;
CREATE FUNCTION public.project_budget_erp_chunk(p_batch uuid,p_chunk_no int,p_rows jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS $$
DECLARE b project_budget_live.erp_import_batch%rowtype;old project_budget_live.erp_import_chunk%rowtype;n int;lo bigint;hi bigint;bad bool;h text;v bigint;
BEGIN
 SELECT * INTO b FROM project_budget_live.erp_import_batch WHERE id=p_batch FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Import not found' USING ERRCODE='42501';END IF;
 PERFORM project_budget_live.erp_guard(b.company_id);
 IF b.created_by IS DISTINCT FROM auth.uid() OR b.state<>'staging' THEN RAISE EXCEPTION 'Import not editable by this user' USING ERRCODE='42501';END IF;
 SELECT version INTO v FROM project_budget_live.erp_map_revision WHERE company_id=b.company_id FOR SHARE;
 IF v IS DISTINCT FROM b.map_version THEN RAISE EXCEPTION 'Finance mapping changed; cancel and re-import';END IF;
 IF p_chunk_no IS NULL OR p_chunk_no<1 OR jsonb_typeof(p_rows) IS DISTINCT FROM 'array' OR jsonb_array_length(p_rows)<1 OR jsonb_array_length(p_rows)>1000 OR octet_length(p_rows::text)>1800000 THEN RAISE EXCEPTION 'Invalid import chunk';END IF;
 n:=jsonb_array_length(p_rows);h:=encode(sha256(convert_to(p_rows::text,'UTF8')),'hex');
 SELECT * INTO old FROM project_budget_live.erp_import_chunk WHERE batch_id=p_batch AND chunk_no=p_chunk_no;
 IF FOUND THEN
  IF old.payload_hash=h AND old.row_count=n THEN RETURN jsonb_build_object('accepted',n,'replayed',true,'last_chunk',b.last_chunk);END IF;
  RAISE EXCEPTION 'Chunk retry differs from accepted data';
 END IF;
 IF p_chunk_no<>b.last_chunk+1 THEN RAISE EXCEPTION 'Import chunks must arrive in order';END IF;
 -- Source columns only, explicit values and coverage. No client-calculated classification.
 WITH j AS (SELECT x,o FROM jsonb_array_elements(p_rows) WITH ORDINALITY q(x,o)),
 a AS (SELECT x,o,(x->>'row_no')::bigint row_no,lag((x->>'row_no')::bigint) OVER(ORDER BY o) prev FROM j)
 SELECT min(row_no),max(row_no),coalesce(bool_or(
  row_no IS NULL OR row_no<=b.last_row_no OR (prev IS NOT NULL AND row_no<=prev)
  OR x->>'source_company' IS DISTINCT FROM b.source_company OR project_budget_live.erp_norm(x->>'source_company_name')<>project_budget_live.erp_norm(b.source_company_name)
  OR x->>'status' IS NULL OR x->>'status' NOT IN ('Posted','UnPosted')
  OR (x->>'status'='Posted' AND x->>'posted_flag' IS DISTINCT FROM 'Checked')
  OR (x->>'status'='UnPosted' AND x->>'posted_flag' IS DISTINCT FROM 'Unchecked')
  OR COALESCE(x->>'dr_sar','') !~ '^-?[0-9]{1,20}(\.[0-9]{1,8})?$'
  OR COALESCE(x->>'cr_sar','') !~ '^-?[0-9]{1,20}(\.[0-9]{1,8})?$'
  OR COALESCE(x->>'trans_date','') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
  OR COALESCE(x->>'fiscal_year','') !~ '^[0-9]{4}$'
  OR COALESCE(x->>'fiscal_month','') !~ '^[0-9]{1,2}$'
  OR project_budget_live.erp_norm(x->>'account_code')='' OR project_budget_live.erp_norm(x->>'account_name')=''
  OR length(coalesce(x->>'account_code',''))>120 OR length(coalesce(x->>'main_account_code',''))>120
  OR length(coalesce(x->>'account_name',''))>500 OR length(coalesce(x->>'main_account_name',''))>500
  OR length(coalesce(x->>'department_code',''))>120 OR length(coalesce(x->>'department_name',''))>500
  OR length(coalesce(x->>'project_code',''))>120 OR length(coalesce(x->>'project_name',''))>500
  OR length(coalesce(x->>'doc_code',''))>120 OR length(coalesce(x->>'trans_no',''))>120
 ),false) INTO lo,hi,bad FROM a;
 IF bad THEN RAISE EXCEPTION 'Invalid source row or duplicate source row ordinal';END IF;
 IF EXISTS(
 SELECT FROM jsonb_array_elements(p_rows) x
 LEFT JOIN project_budget_live.erp_month m ON m.company_id=b.company_id AND m.fiscal_year=(x->>'fiscal_year')::int AND m.fiscal_month=(x->>'fiscal_month')::int
 LEFT JOIN project_budget_live.erp_import_period t ON t.batch_id=b.id AND t.month_id=m.id
 WHERE t.month_id IS NULL OR (x->>'trans_date')::date NOT BETWEEN t.coverage_from AND t.coverage_to
 OR extract(year FROM (x->>'trans_date')::date)::int<>m.fiscal_year OR extract(month FROM (x->>'trans_date')::date)::int<>m.fiscal_month
 ) THEN RAISE EXCEPTION 'Row is outside declared fiscal period coverage';END IF;
 WITH src AS MATERIALIZED (
  SELECT x,m.id month_id,(x->>'row_no')::bigint row_no,(x->>'trans_date')::date dt,(x->>'dr_sar')::numeric dr,(x->>'cr_sar')::numeric cr,
   x->>'status'='Posted' posted
  FROM jsonb_array_elements(p_rows) x JOIN project_budget_live.erp_month m ON m.company_id=b.company_id
   AND m.fiscal_year=(x->>'fiscal_year')::int AND m.fiscal_month=(x->>'fiscal_month')::int
 ), classified AS MATERIALIZED (
  SELECT s.*,CASE WHEN s.posted THEN project_budget_live.erp_classify(b.company_id,s.x) ELSE jsonb_build_object('scope','unposted') END c FROM src s
 ), ins AS (
  INSERT INTO project_budget_live.erp_actual_lines(batch_id,month_id,row_no,trans_date,account_code,account_name,main_account_code,main_account_name,
   department_code,department_name,project_code,project_name,doc_code,trans_no,department_id,project_id,scope,cost_key,cost_role,dr_sar,cr_sar,issue)
  SELECT b.id,month_id,row_no,dt, x->>'account_code',x->>'account_name',coalesce(x->>'main_account_code',''),coalesce(x->>'main_account_name',''),
   coalesce(x->>'department_code',''),coalesce(x->>'department_name',''),coalesce(x->>'project_code',''),coalesce(x->>'project_name',''),coalesce(x->>'doc_code',''),coalesce(x->>'trans_no',''),
   (c->>'department_id')::bigint,(c->>'project_id')::bigint,c->>'scope',c->>'cost_key',c->>'cost_role',dr,cr,c->>'issue'
  FROM classified WHERE posted AND c->>'scope'<>'ignore' RETURNING 1
 ), sums AS (
  SELECT month_id,count(*) rows,count(*) FILTER(WHERE posted) posted_rows,
   coalesce(sum(dr) FILTER(WHERE posted),0) dr,coalesce(sum(cr) FILTER(WHERE posted),0) cr,
   count(*) FILTER(WHERE c->>'scope'='ignore') ign,coalesce(sum(dr) FILTER(WHERE c->>'scope'='ignore'),0) ign_dr,coalesce(sum(cr) FILTER(WHERE c->>'scope'='ignore'),0) ign_cr
  FROM classified GROUP BY month_id
 )
 UPDATE project_budget_live.erp_import_period p SET received_rows=p.received_rows+s.rows,posted_rows=p.posted_rows+s.posted_rows,source_dr=p.source_dr+s.dr,source_cr=p.source_cr+s.cr,
  ignored_rows=p.ignored_rows+s.ign,ignored_dr=p.ignored_dr+s.ign_dr,ignored_cr=p.ignored_cr+s.ign_cr
 FROM sums s WHERE p.batch_id=b.id AND p.month_id=s.month_id;
 IF EXISTS(SELECT FROM project_budget_live.erp_import_period WHERE batch_id=b.id AND (received_rows>expected_rows OR posted_rows>expected_posted)) THEN RAISE EXCEPTION 'Import exceeds reconciliation manifest';END IF;
 INSERT INTO project_budget_live.erp_import_chunk VALUES(b.id,p_chunk_no,h,n,lo,hi);
 UPDATE project_budget_live.erp_import_batch SET last_chunk=p_chunk_no,last_row_no=hi WHERE id=b.id;
 RETURN jsonb_build_object('accepted',n,'last_chunk',p_chunk_no,'replayed',false);
END $$;
CREATE FUNCTION project_budget_live.erp_preview_core(p_batch uuid) RETURNS jsonb
LANGUAGE sql STABLE SET search_path TO '' AS $$
 WITH counts AS (
 SELECT month_id,count(*) FILTER(WHERE scope<>'exception') mapped_rows,count(*) FILTER(WHERE scope='exception') exception_rows,
 COALESCE(sum(dr_sar) FILTER(WHERE scope<>'exception'),0) mapped_dr,COALESCE(sum(cr_sar) FILTER(WHERE scope<>'exception'),0) mapped_cr,
 COALESCE(sum(dr_sar) FILTER(WHERE scope='exception'),0) exception_dr,COALESCE(sum(cr_sar) FILTER(WHERE scope='exception'),0) exception_cr
 FROM project_budget_live.erp_actual_lines WHERE batch_id=p_batch GROUP BY month_id
 ), p AS (
 SELECT m.fiscal_year,m.fiscal_month,t.coverage_from,t.coverage_to,m.closed,t.previous_batch_id,
  t.expected_rows,t.received_rows,t.expected_posted,t.posted_rows,t.expected_dr,t.expected_cr,t.source_dr,t.source_cr,t.ignored_rows,t.ignored_dr,t.ignored_cr,
  coalesce(c.mapped_rows,0) mapped_rows,coalesce(c.mapped_dr,0) mapped_dr,coalesce(c.mapped_cr,0) mapped_cr,coalesce(c.exception_rows,0) exception_rows,
  coalesce(c.exception_dr,0) exception_dr,coalesce(c.exception_cr,0) exception_cr,
  (t.received_rows=t.expected_rows AND t.posted_rows=t.expected_posted AND t.source_dr=t.expected_dr AND t.source_cr=t.expected_cr
   AND t.posted_rows=t.ignored_rows+coalesce(c.mapped_rows,0)+coalesce(c.exception_rows,0)
   AND t.source_dr=t.ignored_dr+coalesce(c.mapped_dr,0)+coalesce(c.exception_dr,0)
   AND t.source_cr=t.ignored_cr+coalesce(c.mapped_cr,0)+coalesce(c.exception_cr,0)
   AND m.active_batch_id IS NOT DISTINCT FROM t.previous_batch_id AND m.closed=t.was_closed) reconciled
 FROM project_budget_live.erp_import_period t JOIN project_budget_live.erp_month m ON m.id=t.month_id LEFT JOIN counts c ON c.month_id=m.id
 WHERE t.batch_id=p_batch
 ), result AS (
 SELECT jsonb_build_object('batch',b.id,'state',b.state,'mapping_version',b.map_version,'last_chunk',b.last_chunk,'sha256',b.sha256,'as_of',b.as_of,
 'ready',b.state='staging' AND b.map_version=(SELECT version FROM project_budget_live.erp_map_revision WHERE company_id=b.company_id) AND COALESCE(bool_and(p.reconciled),false),
 'periods',COALESCE(jsonb_agg(to_jsonb(p)||jsonb_build_object('mapped_amount',p.mapped_dr-p.mapped_cr,'exception_amount',p.exception_dr-p.exception_cr) ORDER BY p.fiscal_year,p.fiscal_month),'[]'::jsonb)) j
 FROM project_budget_live.erp_import_batch b JOIN p ON true WHERE b.id=p_batch GROUP BY b.id
 ) SELECT j||jsonb_build_object('token',encode(sha256(convert_to(j::text,'UTF8')),'hex')) FROM result
$$;
CREATE FUNCTION public.project_budget_erp_preview(p_batch uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path TO '' AS $$
DECLARE b project_budget_live.erp_import_batch%rowtype;
BEGIN
 SELECT * INTO b FROM project_budget_live.erp_import_batch WHERE id=p_batch;
 IF NOT FOUND THEN RAISE EXCEPTION 'Import not found' USING ERRCODE='42501';END IF;
 PERFORM project_budget_live.erp_guard(b.company_id);
 IF b.created_by IS DISTINCT FROM auth.uid() AND NOT coalesce(project_budget_live.master_finance_access(b.company_id),false) THEN RAISE EXCEPTION 'Import not visible' USING ERRCODE='42501';END IF;
 IF b.state<>'staging' THEN RAISE EXCEPTION 'Import is not pending';END IF;
 RETURN project_budget_live.erp_preview_core(b.id);
END $$;
-- Preserve published snapshot counts/totals as an audit receipt when superseded.
ALTER TABLE project_budget_live.erp_import_period ADD COLUMN reconciliation_receipt jsonb;
CREATE FUNCTION public.project_budget_erp_activate(p_batch uuid,p_expected_preview jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS $$
DECLARE b project_budget_live.erp_import_batch%rowtype;v bigint;fin bool;x record;preview jsonb;
BEGIN
 SELECT * INTO b FROM project_budget_live.erp_import_batch WHERE id=p_batch FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Import not found' USING ERRCODE='42501';END IF;
 PERFORM project_budget_live.erp_guard(b.company_id);fin:=coalesce(project_budget_live.master_finance_access(b.company_id),false);
 IF b.state<>'staging' OR (b.created_by IS DISTINCT FROM auth.uid() AND NOT fin) THEN RAISE EXCEPTION 'Import not activatable' USING ERRCODE='42501';END IF;
 SELECT version INTO v FROM project_budget_live.erp_map_revision WHERE company_id=b.company_id FOR SHARE;
 IF v IS DISTINCT FROM b.map_version THEN RAISE EXCEPTION 'Finance mapping changed; re-import before activation';END IF;
 FOR x IN SELECT m.id,m.active_batch_id,m.latest_through,m.latest_as_of,m.closed,t.coverage_to,t.previous_batch_id,t.was_closed,t.expected_rows
 FROM project_budget_live.erp_import_period t JOIN project_budget_live.erp_month m ON m.id=t.month_id WHERE t.batch_id=b.id ORDER BY m.fiscal_year,m.fiscal_month FOR UPDATE OF m
 LOOP
  IF x.closed AND NOT fin THEN RAISE EXCEPTION 'Closed month correction requires Finance' USING ERRCODE='42501';END IF;
  IF x.active_batch_id IS DISTINCT FROM x.previous_batch_id OR x.closed IS DISTINCT FROM x.was_closed OR x.latest_through>x.coverage_to OR x.latest_as_of>b.as_of THEN RAISE EXCEPTION 'Active period changed or import is stale; re-import';END IF;
  IF x.active_batch_id IS NOT NULL AND x.expected_rows=0 AND NOT fin THEN RAISE EXCEPTION 'Finance must approve a zero-row replacement' USING ERRCODE='42501';END IF;
 END LOOP;
 preview:=project_budget_live.erp_preview_core(b.id);
 IF preview->>'ready' IS DISTINCT FROM 'true' OR p_expected_preview->>'token' IS DISTINCT FROM preview->>'token' THEN RAISE EXCEPTION 'Reconciliation failed or preview is stale';END IF;
 IF EXISTS(SELECT FROM (SELECT DISTINCT department_id,project_id,scope FROM project_budget_live.erp_actual_lines WHERE batch_id=b.id AND scope NOT IN ('company','exception')) d
 WHERE (d.scope='project' AND NOT COALESCE(project_budget_live.erp_project_scope_ok(b.company_id,d.department_id,d.project_id),false)) OR
 (d.scope='department' AND NOT COALESCE(project_budget_live.master_scope(b.company_id,d.department_id),false))) THEN RAISE EXCEPTION 'Shared directory changed; re-import for verified scopes';END IF;
 INSERT INTO project_budget_live.erp_actual_daily(batch_id,month_id,trans_date,department_id,project_id,scope,cost_key,cost_role,dr_sar,cr_sar,line_count)
 SELECT batch_id,month_id,trans_date,department_id,project_id,scope,cost_key,cost_role,sum(dr_sar),sum(cr_sar),count(*)
 FROM project_budget_live.erp_actual_lines WHERE batch_id=b.id AND scope<>'exception'
 GROUP BY batch_id,month_id,trans_date,department_id,project_id,scope,cost_key,cost_role;
 INSERT INTO project_budget_live.erp_actual_exceptions(batch_id,month_id,issue,dr_sar,cr_sar,line_count)
 SELECT batch_id,month_id,issue,sum(dr_sar),sum(cr_sar),count(*) FROM project_budget_live.erp_actual_lines WHERE batch_id=b.id AND scope='exception' GROUP BY batch_id,month_id,issue;
 UPDATE project_budget_live.erp_import_period t SET reconciliation_receipt=j
 FROM jsonb_array_elements(preview->'periods') j,project_budget_live.erp_month m
 WHERE t.batch_id=b.id AND t.month_id=m.id AND m.fiscal_year=(j->>'fiscal_year')::int AND m.fiscal_month=(j->>'fiscal_month')::int;
 UPDATE project_budget_live.erp_month m SET active_batch_id=b.id,latest_through=t.coverage_to,latest_as_of=b.as_of
 FROM project_budget_live.erp_import_period t WHERE t.batch_id=b.id AND m.id=t.month_id;
 -- Old snapshots remain in immutable batch + reconciliation metadata; only current financial detail is retained.
 DELETE FROM project_budget_live.erp_actual_lines l USING project_budget_live.erp_import_period t WHERE t.batch_id=b.id AND l.month_id=t.month_id AND l.batch_id=t.previous_batch_id;
 DELETE FROM project_budget_live.erp_actual_daily l USING project_budget_live.erp_import_period t WHERE t.batch_id=b.id AND l.month_id=t.month_id AND l.batch_id=t.previous_batch_id;
 DELETE FROM project_budget_live.erp_actual_exceptions l USING project_budget_live.erp_import_period t WHERE t.batch_id=b.id AND l.month_id=t.month_id AND l.batch_id=t.previous_batch_id;
 UPDATE project_budget_live.erp_import_batch SET state='activated',activated_by=auth.uid(),activated_at=clock_timestamp() WHERE id=b.id;
 RETURN preview||jsonb_build_object('state','activated','ready',false);
END $$;
CREATE FUNCTION public.project_budget_erp_cancel(p_batch uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS $$
DECLARE b project_budget_live.erp_import_batch%rowtype;
BEGIN
 SELECT * INTO b FROM project_budget_live.erp_import_batch WHERE id=p_batch FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Import not found' USING ERRCODE='42501';END IF;
 PERFORM project_budget_live.erp_guard(b.company_id);
 IF b.state<>'staging' OR (b.created_by IS DISTINCT FROM auth.uid() AND NOT coalesce(project_budget_live.master_finance_access(b.company_id),false)) THEN RAISE EXCEPTION 'Import not cancellable' USING ERRCODE='42501';END IF;
 DELETE FROM project_budget_live.erp_actual_lines WHERE batch_id=b.id;
 UPDATE project_budget_live.erp_import_batch SET state='cancelled' WHERE id=b.id;RETURN jsonb_build_object('cancelled',true);
END $$;
CREATE FUNCTION public.project_budget_erp_close_month(p_company uuid,p_year int,p_month int) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS $$
DECLARE m project_budget_live.erp_month%rowtype;
BEGIN
 PERFORM project_budget_live.erp_guard(p_company,true);
 SELECT * INTO m FROM project_budget_live.erp_month WHERE company_id=p_company AND fiscal_year=p_year AND fiscal_month=p_month FOR UPDATE;
 IF NOT FOUND OR m.active_batch_id IS NULL OR m.latest_through IS DISTINCT FROM (make_date(p_year,p_month,1)+interval '1 month -1 day')::date OR EXISTS(SELECT FROM project_budget_live.erp_actual_exceptions WHERE month_id=m.id AND batch_id=m.active_batch_id) THEN RAISE EXCEPTION 'Only complete reconciled months without outstanding classification exceptions may be closed';END IF;
 UPDATE project_budget_live.erp_month SET closed=true WHERE id=m.id;RETURN jsonb_build_object('closed',true);
END $$;
-- Finance-only bounded exception/detail view; never expose source ledger to Budget Controller by default.
CREATE FUNCTION public.project_budget_erp_exceptions(p_company uuid,p_batch uuid,p_limit int DEFAULT 50,p_after bigint DEFAULT 0) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path TO '' AS $$
DECLARE result jsonb;lim int:=least(100,greatest(1,coalesce(p_limit,50)));
BEGIN
 PERFORM project_budget_live.erp_guard(p_company,true);
 IF NOT EXISTS(SELECT FROM project_budget_live.erp_import_batch WHERE id=p_batch AND company_id=p_company AND state IN ('staging','activated')) THEN RAISE EXCEPTION 'Import not found' USING ERRCODE='42501';END IF;
 SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY x.row_no),'[]'::jsonb) INTO result FROM (
 SELECT l.row_no,l.trans_date,l.account_code,l.account_name,l.main_account_code,l.main_account_name,l.department_code,l.department_name,l.project_code,l.project_name,l.doc_code,l.trans_no,l.issue,l.dr_sar,l.cr_sar,l.dr_sar-l.cr_sar amount_sar
 FROM project_budget_live.erp_actual_lines l WHERE l.batch_id=p_batch AND l.scope='exception' AND l.row_no>coalesce(p_after,0) ORDER BY l.row_no LIMIT lim
 ) x;
 RETURN jsonb_build_object('rows',result,'next_after',CASE WHEN jsonb_array_length(result)=lim THEN (result->(lim-1)->>'row_no')::bigint ELSE NULL END);
END $$;
CREATE FUNCTION public.project_budget_erp_detail(p_company uuid,p_year int,p_month int,p_limit int DEFAULT 50,p_after bigint DEFAULT 0) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path TO '' AS $$
DECLARE result jsonb;lim int:=least(100,greatest(1,coalesce(p_limit,50)));
BEGIN
 PERFORM project_budget_live.erp_guard(p_company,true);
 SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY x.row_no),'[]'::jsonb) INTO result FROM (
 SELECT l.row_no,l.trans_date,l.account_code,l.account_name,l.main_account_code,l.main_account_name,l.department_code,l.department_name,l.project_code,l.project_name,l.doc_code,l.trans_no,l.scope,l.cost_key,l.cost_role,l.issue,l.dr_sar,l.cr_sar,l.dr_sar-l.cr_sar amount_sar
 FROM project_budget_live.erp_actual_lines l JOIN project_budget_live.erp_month m ON m.id=l.month_id AND m.active_batch_id=l.batch_id
 WHERE m.company_id=p_company AND m.fiscal_year=p_year AND m.fiscal_month=p_month AND l.row_no>coalesce(p_after,0) ORDER BY l.row_no LIMIT lim
 ) x;
 RETURN jsonb_build_object('rows',result,'next_after',CASE WHEN jsonb_array_length(result)=lim THEN (result->(lim-1)->>'row_no')::bigint ELSE NULL END);
END $$;

CREATE FUNCTION public.project_budget_erp_exception_groups(p_company uuid,p_batch uuid,p_limit int DEFAULT 50,p_after text DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path TO '' AS $$
DECLARE result jsonb;lim int:=least(100,greatest(1,coalesce(p_limit,50)));
BEGIN
 PERFORM project_budget_live.erp_guard(p_company,true);
 IF NOT EXISTS(SELECT FROM project_budget_live.erp_import_batch WHERE id=p_batch AND company_id=p_company AND state IN ('staging','activated')) THEN RAISE EXCEPTION 'Import not found' USING ERRCODE='42501';END IF;
 IF length(coalesce(p_after,''))>4000 THEN RAISE EXCEPTION 'Invalid exception cursor';END IF;
 WITH keyed AS (
  SELECT l.*,CASE WHEN l.issue LIKE 'department_%' THEN jsonb_build_array(l.issue,l.department_code,l.department_name)::text
    WHEN l.issue LIKE 'project_%' THEN jsonb_build_array(l.issue,l.project_code,l.project_name,l.department_code,l.department_name)::text
    ELSE jsonb_build_array(l.issue,l.account_code,l.account_name,l.main_account_code,l.main_account_name)::text END g
  FROM project_budget_live.erp_actual_lines l WHERE l.batch_id=p_batch AND l.scope='exception'
 ), groups AS (
  SELECT g,min(row_no) row_no,count(*) line_count,sum(dr_sar) dr_sar,sum(cr_sar) cr_sar
  FROM keyed WHERE p_after IS NULL OR g>p_after GROUP BY g ORDER BY g LIMIT lim
 )
 SELECT COALESCE(jsonb_agg(jsonb_build_object('cursor',g.g,'row_no',l.row_no,'account_code',l.account_code,'account_name',l.account_name,
 'main_account_code',l.main_account_code,'main_account_name',l.main_account_name,'department_code',l.department_code,'department_name',l.department_name,
 'project_code',l.project_code,'project_name',l.project_name,'issue',l.issue,'line_count',g.line_count,'dr_sar',g.dr_sar,'cr_sar',g.cr_sar,'amount_sar',g.dr_sar-g.cr_sar) ORDER BY g.g),'[]'::jsonb)
 INTO result FROM groups g JOIN keyed l ON l.g=g.g AND l.row_no=g.row_no;
 RETURN jsonb_build_object('rows',result,'next_after',CASE WHEN jsonb_array_length(result)=lim THEN result->(lim-1)->>'cursor' ELSE NULL END);
END $$;
DO $$ DECLARE r record;
BEGIN
 FOR r IN SELECT p.oid::regprocedure AS fn,p.pronamespace::regnamespace::text ns FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
 WHERE (n.nspname='public' AND p.proname LIKE 'project_budget_erp_%') OR (n.nspname='project_budget_live' AND p.proname LIKE 'erp_%')
 LOOP
  EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC,anon,authenticated',r.fn);
  IF r.ns='public' THEN EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO authenticated',r.fn);END IF;
 END LOOP;
END $$;
