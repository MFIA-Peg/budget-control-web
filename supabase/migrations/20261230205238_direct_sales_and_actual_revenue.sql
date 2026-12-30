-- Additive Direct Sales functionality. No production data or default mappings seeded.
CREATE TABLE project_budget_live.sales_reference(
 company_id uuid NOT NULL REFERENCES pras_private.companies(id),code text NOT NULL CHECK(length(code) BETWEEN 1 AND 120),name text NOT NULL CHECK(length(name) BETWEEN 1 AND 500),
 department_id bigint NOT NULL, reference text NOT NULL CHECK(length(reference) BETWEEN 1 AND 120),enabled boolean NOT NULL,
 PRIMARY KEY(company_id,code),UNIQUE(company_id,reference)
);
CREATE TABLE project_budget_live.sales_revenue_account(
 company_id uuid NOT NULL REFERENCES pras_private.companies(id),code text NOT NULL CHECK(length(code) BETWEEN 1 AND 120),name text NOT NULL CHECK(length(name) BETWEEN 1 AND 500),
 kind text NOT NULL CHECK(kind IN('revenue','discount')),category text NOT NULL,expense_flag text NOT NULL CHECK(expense_flag IN('checked','unchecked')),enabled boolean NOT NULL,
 PRIMARY KEY(company_id,code),
 CHECK((kind='revenue' AND category='revenue' AND expense_flag='unchecked' AND code ~ '^4') OR (kind='discount' AND category IN('expenses','other expenses','revenue') AND code ~ '^8'))
);
CREATE TABLE project_budget_live.sales_config_history(
 company_id uuid NOT NULL REFERENCES pras_private.companies(id),version bigint NOT NULL,actor uuid NOT NULL,changed_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 prior jsonb NOT NULL,changes jsonb NOT NULL,PRIMARY KEY(company_id,version)
);
ALTER TABLE project_budget_live.sales_reference ENABLE ROW LEVEL SECURITY;
ALTER TABLE project_budget_live.sales_revenue_account ENABLE ROW LEVEL SECURITY;
ALTER TABLE project_budget_live.sales_config_history ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE project_budget_live.sales_reference,project_budget_live.sales_revenue_account,project_budget_live.sales_config_history FROM PUBLIC,anon,authenticated;
CREATE FUNCTION public.project_budget_sales_config(p_company uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
BEGIN
 PERFORM project_budget_live.erp_guard(p_company,true);
 RETURN jsonb_build_object('references',coalesce((SELECT jsonb_agg(jsonb_build_object('code',code,'name',name,'departmentId',department_id::text,'reference',reference,'enabled',enabled) ORDER BY code) FROM project_budget_live.sales_reference WHERE company_id=p_company),'[]'::jsonb),
 'accounts',coalesce((SELECT jsonb_agg(jsonb_build_object('code',code,'name',name,'kind',kind,'category',category,'expenseFlag',expense_flag,'enabled',enabled) ORDER BY code) FROM project_budget_live.sales_revenue_account WHERE company_id=p_company),'[]'::jsonb),
 'version',coalesce((SELECT version FROM project_budget_live.erp_map_revision WHERE company_id=p_company),0));
END $$;
CREATE FUNCTION public.project_budget_sales_config_save(p_company uuid,p_references jsonb,p_revenue_accounts jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE x record; v bigint; prior jsonb;
BEGIN
 PERFORM project_budget_live.erp_guard(p_company,true);
 IF jsonb_typeof(p_references) IS DISTINCT FROM 'array' OR jsonb_typeof(p_revenue_accounts) IS DISTINCT FROM 'array' OR jsonb_array_length(p_references)+jsonb_array_length(p_revenue_accounts) NOT BETWEEN 1 AND 200 OR octet_length(p_references::text)+octet_length(p_revenue_accounts::text)>150000 THEN RAISE EXCEPTION 'Invalid sales configuration'; END IF;
 IF EXISTS(SELECT FROM jsonb_array_elements(p_references) j GROUP BY ltrim(btrim(j->>'code'),'0') HAVING count(*)>1) OR EXISTS(SELECT FROM jsonb_array_elements(p_revenue_accounts) j GROUP BY btrim(j->>'code') HAVING count(*)>1) THEN RAISE EXCEPTION 'Duplicate source identity'; END IF;
 INSERT INTO project_budget_live.erp_map_revision(company_id) VALUES(p_company) ON CONFLICT DO NOTHING;
 PERFORM 1 FROM project_budget_live.erp_map_revision WHERE company_id=p_company FOR UPDATE;
 prior:=public.project_budget_sales_config(p_company);
 UPDATE project_budget_live.erp_map_revision SET version=version+1 WHERE company_id=p_company RETURNING version INTO v;
 FOR x IN SELECT * FROM jsonb_to_recordset(p_references) j(code text,name text,"departmentId" bigint,reference text,enabled bool) LOOP
  IF x.code IS NULL OR btrim(x.code)!~'^[0-9]+$' OR ltrim(btrim(x.code),'0')='' OR project_budget_live.erp_norm(x.name)='' OR project_budget_live.erp_norm(x.reference)='' OR x.enabled IS NULL OR NOT coalesce(project_budget_live.master_scope(p_company,x."departmentId"),false) THEN RAISE EXCEPTION 'Invalid direct-sales dimension or department';END IF;
  IF EXISTS(SELECT FROM project_budget_live.erp_mapping m WHERE m.company_id=p_company AND m.kind='project' AND ltrim(m.code,'0')=ltrim(btrim(x.code),'0') AND m.target->>'scope'='project') THEN RAISE EXCEPTION 'Source code already identifies a real project';END IF;
  IF EXISTS(SELECT FROM budget_v2.orders o CROSS JOIN LATERAL unnest(array_prepend(o.primary_department_id,coalesce(o.secondary_department_ids,'{}'::bigint[]))) dd(dept) WHERE ltrim(substring(btrim(o.code) FROM '^([0-9]+)'),'0')=ltrim(btrim(x.code),'0') AND project_budget_live.erp_project_scope_ok(p_company,dd.dept,o.project_id)) THEN RAISE EXCEPTION 'Source code already identifies a real project order';END IF;
  INSERT INTO project_budget_live.sales_reference VALUES(p_company,ltrim(btrim(x.code),'0'),btrim(x.name),x."departmentId",btrim(x.reference),x.enabled)
  ON CONFLICT(company_id,code) DO UPDATE SET name=excluded.name,department_id=excluded.department_id,reference=excluded.reference,enabled=excluded.enabled;
 END LOOP;
 FOR x IN SELECT * FROM jsonb_to_recordset(p_revenue_accounts) j(code text,name text,kind text,category text,"expenseFlag" text,enabled bool) LOOP
  IF project_budget_live.erp_norm(x.code)='' OR project_budget_live.erp_norm(x.name)='' OR x.enabled IS NULL THEN RAISE EXCEPTION 'Invalid revenue account identity'; END IF;
  INSERT INTO project_budget_live.sales_revenue_account VALUES(p_company,btrim(x.code),btrim(x.name),x.kind,project_budget_live.erp_norm(x.category),project_budget_live.erp_norm(x."expenseFlag"),x.enabled)
  ON CONFLICT(company_id,code) DO UPDATE SET name=excluded.name,kind=excluded.kind,category=excluded.category,expense_flag=excluded.expense_flag,enabled=excluded.enabled;
 END LOOP;
 INSERT INTO project_budget_live.sales_config_history VALUES(p_company,v,auth.uid(),clock_timestamp(),prior,public.project_budget_sales_config(p_company));
 RETURN public.project_budget_sales_config(p_company);
END $$;
REVOKE ALL ON FUNCTION public.project_budget_sales_config(uuid),public.project_budget_sales_config_save(uuid,jsonb,jsonb) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.project_budget_sales_config(uuid),public.project_budget_sales_config_save(uuid,jsonb,jsonb) TO authenticated;

-- Replace only affected CHECK constraints; preserve all other invariants.
DO $$ DECLARE c record;
BEGIN
 FOR c IN SELECT conname,pg_get_constraintdef(oid) def FROM pg_constraint WHERE conrelid='project_budget_live.erp_actual_lines'::regclass AND contype='c' LOOP
  IF c.def LIKE '%scope = ANY%' OR c.def LIKE '%cost_key = ANY%' OR (c.def LIKE '%department_id IS NULL%' AND c.def LIKE '%project_id IS NOT NULL%') THEN
   EXECUTE format('ALTER TABLE project_budget_live.erp_actual_lines DROP CONSTRAINT %I',c.conname);
  END IF;
 END LOOP;
END $$;
ALTER TABLE project_budget_live.erp_actual_lines ADD CONSTRAINT erp_sales_scope_check CHECK(scope IN('company','department','project','exception','sales')),
 ADD CONSTRAINT erp_sales_cost_key_check CHECK(cost_key IN('materials','labor','equipment','services','contract','assets','supplies','administrative','finance','zakat','other_expense','revenue')),
 ADD CONSTRAINT erp_sales_dimension_check CHECK((scope='company' AND department_id IS NULL AND project_id IS NULL) OR (scope IN('department','sales') AND department_id IS NOT NULL AND project_id IS NULL) OR (scope='project' AND department_id IS NOT NULL AND project_id IS NOT NULL) OR scope='exception'),
 ADD CONSTRAINT erp_sales_revenue_check CHECK(cost_key IS DISTINCT FROM 'revenue' OR (scope='sales' AND cost_role='non_operating'));
CREATE OR REPLACE VIEW project_budget_live.erp_actual_rollup AS
 SELECT m.company_id,m.fiscal_year,m.fiscal_month,d.trans_date,d.department_id,d.project_id,d.scope,d.cost_key,d.cost_role,d.dr_sar,d.cr_sar,
  d.dr_sar-d.cr_sar amount_sar,d.line_count
 FROM project_budget_live.erp_month m JOIN project_budget_live.erp_actual_daily d ON d.month_id=m.id AND d.batch_id=m.active_batch_id
 WHERE d.cost_key<>'revenue';
CREATE VIEW project_budget_live.erp_sales_revenue_rollup AS
 SELECT m.company_id,m.fiscal_year,m.fiscal_month,d.trans_date,d.department_id,d.dr_sar,d.cr_sar,d.cr_sar-d.dr_sar amount_sar,d.line_count
 FROM project_budget_live.erp_month m JOIN project_budget_live.erp_actual_daily d ON d.month_id=m.id AND d.batch_id=m.active_batch_id
 WHERE d.scope='sales' AND d.cost_key='revenue';
REVOKE ALL ON TABLE project_budget_live.erp_sales_revenue_rollup FROM PUBLIC,anon,authenticated;
CREATE FUNCTION project_budget_live.erp_classify_without_sales(p_company uuid,r jsonb) RETURNS jsonb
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
REVOKE ALL ON FUNCTION project_budget_live.erp_classify_without_sales(uuid,jsonb) FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE FUNCTION project_budget_live.erp_classify(p_company uuid,r jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path='' AS $$
DECLARE s project_budget_live.sales_reference%rowtype; a project_budget_live.sales_revenue_account%rowtype; old jsonb; d project_budget_live.erp_mapping%rowtype;
 cat text:=project_budget_live.erp_norm(r->>'account_category'); flag text:=project_budget_live.erp_norm(r->>'expense_flag'); source_code text:=btrim(coalesce(r->>'project_code',''));
BEGIN
 SELECT * INTO s FROM project_budget_live.sales_reference WHERE company_id=p_company AND sales_reference.code=ltrim(source_code,'0');
 IF NOT FOUND THEN RETURN project_budget_live.erp_classify_without_sales(p_company,r); END IF;
 -- Disabled references must not silently fall back to a project or department.
 -- Non-cost/non-revenue balance sheet lines are ignored before dimension checks.
 old:=project_budget_live.erp_classify_without_sales(p_company,r||jsonb_build_object('project_code','','project_name','','department_code','','department_name',''));
 SELECT * INTO a FROM project_budget_live.sales_revenue_account WHERE company_id=p_company AND sales_revenue_account.code=r->>'account_code';
 IF old->>'scope'='ignore' AND a.code IS NULL AND cat<>'revenue' THEN RETURN old; END IF;
 -- Previously approved corporate-cost override takes precedence over project/sales dimensions.
 -- It is not a revenue override: exact sales revenue/account mismatches still stay unresolved.
 IF a.code IS NULL AND cat<>'revenue' AND old->>'scope'='company' AND old->>'cost_key' IS NOT NULL THEN
  SELECT * INTO d FROM project_budget_live.erp_mapping WHERE company_id=p_company AND kind='department' AND erp_mapping.code=btrim(r->>'department_code');
  IF d.code IS NOT NULL AND project_budget_live.erp_norm(d.name)=project_budget_live.erp_norm(r->>'department_name') AND d.target->>'scope'='company' AND d.target->>'override_project'='true' THEN
   RETURN project_budget_live.erp_classify_without_sales(p_company,r);
  END IF;
 END IF;
 IF NOT s.enabled OR project_budget_live.erp_norm(s.name)<>project_budget_live.erp_norm(r->>'project_name') OR EXISTS(SELECT FROM project_budget_live.erp_mapping m WHERE m.company_id=p_company AND m.kind='project' AND ltrim(m.code,'0')=s.code AND m.target->>'scope'='project') OR EXISTS(SELECT FROM budget_v2.orders o CROSS JOIN LATERAL unnest(array_prepend(o.primary_department_id,coalesce(o.secondary_department_ids,'{}'::bigint[]))) dd(dept) WHERE ltrim(substring(btrim(o.code) FROM '^([0-9]+)'),'0')=s.code AND project_budget_live.erp_project_scope_ok(p_company,dd.dept,o.project_id)) THEN RETURN jsonb_build_object('scope','exception','issue',CASE WHEN a.code IS NOT NULL OR cat='revenue' THEN 'sales_revenue_reference_mismatch' ELSE 'sales_reference_mismatch' END);END IF;
 IF NOT coalesce(project_budget_live.master_scope(p_company,s.department_id),false) THEN RETURN jsonb_build_object('scope','exception','issue',CASE WHEN a.code IS NOT NULL OR cat='revenue' THEN 'sales_revenue_department_scope_changed' ELSE 'sales_department_scope_changed' END);END IF;
 IF project_budget_live.erp_norm(r->>'department_code')<>'' OR project_budget_live.erp_norm(r->>'department_name')<>'' THEN
  SELECT * INTO d FROM project_budget_live.erp_mapping WHERE company_id=p_company AND kind='department' AND erp_mapping.code=btrim(r->>'department_code');
  IF d.code IS NULL OR project_budget_live.erp_norm(d.name)<>project_budget_live.erp_norm(r->>'department_name') OR d.target->>'scope' IS DISTINCT FROM 'department' OR (d.target->>'department_id')::bigint IS DISTINCT FROM s.department_id THEN RETURN jsonb_build_object('scope','exception','issue',CASE WHEN a.code IS NOT NULL OR cat='revenue' THEN 'sales_revenue_department_conflict' ELSE 'sales_department_conflict' END); END IF;
 END IF;
 IF a.code IS NOT NULL THEN
  IF NOT a.enabled OR project_budget_live.erp_norm(a.name)<>project_budget_live.erp_norm(r->>'account_name') OR a.category IS DISTINCT FROM cat OR a.expense_flag IS DISTINCT FROM flag OR old->>'scope' IS DISTINCT FROM 'ignore' THEN RETURN jsonb_build_object('scope','exception','issue','sales_revenue_account_conflict'); END IF;
  RETURN jsonb_build_object('scope','sales','department_id',s.department_id,'project_id',NULL,'cost_key','revenue','cost_role','non_operating');
 ELSIF cat='revenue' THEN RETURN jsonb_build_object('scope','exception','issue','sales_revenue_mapping_required');
 ELSIF old->>'scope'='exception' THEN RETURN old;
 END IF;
 RETURN old||jsonb_build_object('scope',CASE WHEN old->>'cost_role'='direct' THEN 'sales' ELSE 'department' END,'department_id',s.department_id,'project_id',NULL);
END $$;
CREATE OR REPLACE FUNCTION public.project_budget_erp_activate(p_batch uuid,p_expected_preview jsonb) RETURNS jsonb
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
 (d.scope IN('department','sales') AND NOT COALESCE(project_budget_live.master_scope(b.company_id,d.department_id),false))) THEN RAISE EXCEPTION 'Shared directory changed; re-import for verified scopes';END IF;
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
CREATE OR REPLACE FUNCTION project_budget_live.erp_preview_core(p_batch uuid) RETURNS jsonb
LANGUAGE sql STABLE SET search_path TO '' AS $$
 WITH counts AS (
 SELECT month_id,coalesce(sum(dr_sar-cr_sar) FILTER(WHERE scope<>'exception' AND cost_key<>'revenue'),0) mapped_cost_amount,coalesce(sum(cr_sar-dr_sar) FILTER(WHERE scope<>'exception' AND cost_key='revenue'),0) sales_revenue_amount,count(*) FILTER(WHERE scope<>'exception') mapped_rows,count(*) FILTER(WHERE scope='exception') exception_rows,
 COALESCE(sum(dr_sar) FILTER(WHERE scope<>'exception'),0) mapped_dr,COALESCE(sum(cr_sar) FILTER(WHERE scope<>'exception'),0) mapped_cr,
 COALESCE(sum(dr_sar) FILTER(WHERE scope='exception'),0) exception_dr,COALESCE(sum(cr_sar) FILTER(WHERE scope='exception'),0) exception_cr
 FROM project_budget_live.erp_actual_lines WHERE batch_id=p_batch GROUP BY month_id
 ), p AS (
 SELECT m.fiscal_year,m.fiscal_month,t.coverage_from,t.coverage_to,m.closed,t.previous_batch_id,
  t.expected_rows,t.received_rows,t.expected_posted,t.posted_rows,t.expected_dr,t.expected_cr,t.source_dr,t.source_cr,t.ignored_rows,t.ignored_dr,t.ignored_cr,
  coalesce(c.mapped_cost_amount,0) mapped_cost_amount,coalesce(c.sales_revenue_amount,0) sales_revenue_amount,coalesce(c.mapped_rows,0) mapped_rows,coalesce(c.mapped_dr,0) mapped_dr,coalesce(c.mapped_cr,0) mapped_cr,coalesce(c.exception_rows,0) exception_rows,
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
CREATE OR REPLACE FUNCTION project_budget_live.annual_ledger(co uuid,y integer,approved_only boolean)
RETURNS TABLE(month date,department_id bigint,project_id bigint,project_key text,kind text,category text,lane text,amount numeric,source text)
LANGUAGE sql STABLE SET search_path='' AS $$
WITH active_month AS MATERIALIZED (
 SELECT make_date(m.fiscal_year,m.fiscal_month,1) AS month FROM project_budget_live.erp_month m WHERE m.company_id=co AND m.fiscal_year=y AND m.active_batch_id IS NOT NULL
), budgets AS MATERIALIZED (
 SELECT b.id,b.version,b.department_ids,coalesce(b.reference_project_id,o.project_id) p,
 CASE WHEN coalesce(b.reference_project_id,o.project_id) IS NULL THEN 'budget:'||b.id::text ELSE 'project:'||coalesce(b.reference_project_id,o.project_id)::text END pkey,
 CASE WHEN coalesce(b.reference_order_id,b.source_order_id) IS NOT NULL THEN 'order:'||coalesce(b.reference_order_id,b.source_order_id)::text
 WHEN coalesce(b.reference_project_id,o.project_id) IS NOT NULL AND coalesce(b.reference_customer_id,o.customer_id,x.customer_id) IS NOT NULL THEN 'preliminary:'||coalesce(b.reference_project_id,o.project_id)::text||'/'||coalesce(b.reference_customer_id,o.customer_id,x.customer_id)::text
 ELSE 'budget:'||b.id::text END refkey
 FROM project_budget_live.budgets b LEFT JOIN budget_v2.orders o ON o.id=coalesce(b.reference_order_id,b.source_order_id)
 LEFT JOIN budget_v2.projects x ON x.id=coalesce(b.reference_project_id,o.project_id)
 WHERE b.workflow_company_id=co AND b.stage<>'archived' AND (NOT approved_only OR b.stage='approved')
), static AS (
 SELECT l.month,coalesce((SELECT CASE WHEN count(*)=1 THEN max(d.id) END FROM budget_v2.departments d JOIN workspace_org_private.company_departments w ON w.shared_department_id=d.id AND w.company_id=co
   WHERE d.id=ANY(b.department_ids) AND lower(btrim(d.name))=lower(btrim(l.department))),CASE WHEN nullif(btrim(l.department),'') IS NULL AND cardinality(b.department_ids)=1 THEN b.department_ids[1] END) dept,
 b.p,b.pkey,CASE WHEN l.category IN('admin','finance','reserve') THEN 'legacy_computed' WHEN l.category='administrative' THEN 'project_overhead' ELSE 'project_direct' END kind,
 l.category,l.lane,l.cents/100 amount,'project_budget' source
 FROM budgets b JOIN project_budget_live.report_static_monthly l ON l.budget_id=b.id
 WHERE l.month>=make_date(y,1,1) AND l.month<make_date(y+1,1,1)
 AND (l.lane='plan' OR l.lane='actual' AND NOT EXISTS(SELECT 1 FROM active_month a WHERE a.month=l.month))
), computed_financing AS (
 SELECT date_trunc('month',f.start_date)::date AS month,CASE WHEN cardinality(b.department_ids)=1 THEN b.department_ids[1] END dept,b.p,b.pkey,
 'legacy_computed' kind,'finance' category,'plan' lane,f.cost/100 amount,'project_budget' source
 FROM budgets b JOIN project_budget_live.report_plan_finance_charges f ON f.budget_id=b.id
 WHERE f.start_date>=make_date(y,1,1) AND f.start_date<make_date(y+1,1,1)
 -- Static projection may already contain finance; prefer one fact source.
 AND NOT EXISTS(SELECT 1 FROM project_budget_live.report_static_monthly x WHERE x.budget_id=b.id AND x.lane='plan' AND x.category='finance' AND x.month=date_trunc('month',f.start_date)::date)
), billing_sources AS (
 SELECT b.*,s.lane,s.signature,s.explicit_allocation FROM budgets b JOIN project_budget_live.report_billing_source s ON s.budget_id=b.id
), unique_billing AS (
 SELECT refkey,lane,count(*) group_size FROM billing_sources GROUP BY refkey,lane
 HAVING count(DISTINCT signature)=1 AND (refkey NOT LIKE 'preliminary:%' OR count(*)=1)
), chosen AS (
 SELECT DISTINCT ON (s.refkey,s.lane) s.*,u.group_size FROM billing_sources s JOIN unique_billing u USING(refkey,lane) ORDER BY s.refkey,s.lane,s.id
), billing_month AS (
 SELECT c.id,c.p,c.pkey,c.department_ids,c.lane,c.group_size,c.explicit_allocation,e.month,
 sum(e.cents) FILTER(WHERE e.department_key='') total,
 sum(e.cents) FILTER(WHERE e.department_key<>'') parts
 FROM chosen c JOIN project_budget_live.report_billing_period e ON e.budget_id=c.id AND e.lane=c.lane
 WHERE e.month>=make_date(y,1,1) AND e.month<make_date(y+1,1,1)
 AND e.metric=CASE WHEN c.lane='plan' THEN 'invoicePlan' ELSE 'invoiceActual' END GROUP BY c.id,c.p,c.pkey,c.department_ids,c.lane,c.group_size,c.explicit_allocation,e.month
), billing AS (
 -- Assign to one department only when the source scope has one department. Multi-department explicit allocation is valid only when department rows reconcile to the top-level amount.
 SELECT b.month,CASE WHEN b.group_size=1 AND cardinality(b.department_ids)=1 THEN b.department_ids[1] END dept,b.p,b.pkey,'project_revenue' kind,'revenue' category,b.lane,b.total/100 amount,'project_billings' source
 FROM billing_month b WHERE b.total IS NOT NULL AND (b.group_size=1 AND cardinality(b.department_ids)=1 OR NOT b.explicit_allocation OR b.parts IS DISTINCT FROM b.total)
 UNION ALL
 SELECT b.month,coalesce((SELECT CASE WHEN count(*)=1 THEN max(d.id) END FROM budget_v2.departments d JOIN workspace_org_private.company_departments w ON w.shared_department_id=d.id AND w.company_id=co
 WHERE d.id=ANY(b.department_ids) AND lower(btrim(d.name))=lower(btrim(e.department_key))),NULL),b.p,b.pkey,'project_revenue','revenue',b.lane,e.cents/100,'project_billings'
 FROM billing_month b JOIN project_budget_live.report_billing_period e ON e.budget_id=b.id AND e.lane=b.lane AND e.month=b.month
 WHERE NOT(b.group_size=1 AND cardinality(b.department_ids)=1) AND b.explicit_allocation AND b.parts=b.total AND e.department_key<>'' AND e.metric=CASE WHEN b.lane='plan' THEN 'invoicePlan' ELSE 'invoiceActual' END
), plan AS (
 SELECT x.month,x.department_id,NULL::bigint,NULL::text,x.kind,x.category,'plan',x.amount_sar,'annual_plan'
 FROM project_budget_live.annual_plan x WHERE x.company_id=co AND x.fiscal_year=y AND (NOT approved_only OR x.status='approved')
), legacy AS (
 SELECT x.month,x.department_id,NULL::bigint,NULL::text,
 CASE WHEN x.direction='income' AND x.lane='actual' AND EXISTS(SELECT 1 FROM project_budget_live.erp_sales_revenue_rollup z WHERE z.company_id=co AND make_date(z.fiscal_year,z.fiscal_month,1)=x.month AND z.department_id=x.department_id) THEN 'legacy_computed' WHEN x.direction='income' THEN 'legacy_nonproject_income' WHEN x.department_id IS NULL THEN 'company_overhead' ELSE 'department_overhead' END,
 'legacy:'||x.category,x.lane,x.amount_sar,'legacy_nonproject'
 FROM project_budget_live.master_nonproject_amounts x WHERE x.company_id=co AND x.month>=make_date(y,1,1) AND x.month<make_date(y+1,1,1)
 AND (x.lane='plan' OR x.lane='actual' AND (x.direction='income' OR NOT EXISTS(SELECT 1 FROM active_month a WHERE a.month=x.month)))
 -- Prevent double-counting an old and new annual plan at same scope/month, even if the legacy screen was used later.
 AND (x.lane<>'plan' OR NOT EXISTS(SELECT 1 FROM project_budget_live.annual_plan p WHERE p.company_id=co AND p.fiscal_year=y AND p.month=x.month AND p.department_id IS NOT DISTINCT FROM x.department_id AND (NOT approved_only OR p.status='approved')))
), erp AS (
 SELECT make_date(x.fiscal_year,x.fiscal_month,1),x.department_id,x.project_id,CASE WHEN x.project_id IS NOT NULL THEN 'project:'||x.project_id::text END,
 CASE WHEN x.cost_key='finance' THEN 'finance_cost' WHEN x.cost_key='zakat' THEN 'zakat_cost' WHEN x.cost_key='other_expense' OR x.cost_role='non_operating' THEN 'other_expense'
 WHEN x.scope='company' THEN 'company_overhead' WHEN x.scope='department' THEN 'department_overhead' WHEN x.scope='sales' THEN 'sales_cost'
 WHEN x.scope='project' AND (x.cost_key='administrative' OR x.cost_role='overhead') THEN 'project_overhead' ELSE 'project_direct' END,
 x.cost_key,'actual',sum(x.amount_sar),'erp'
 FROM project_budget_live.erp_actual_rollup x JOIN active_month a ON a.month=make_date(x.fiscal_year,x.fiscal_month,1)
 WHERE x.company_id=co AND x.fiscal_year=y AND x.scope IN('company','department','project','sales')
 GROUP BY x.fiscal_year,x.fiscal_month,x.department_id,x.project_id,x.scope,x.cost_key,x.cost_role
)
SELECT make_date(x.fiscal_year,x.fiscal_month,1),x.department_id,NULL::bigint,NULL::text,'sales_revenue','revenue','actual',sum(x.amount_sar),'erp_sales'
 FROM project_budget_live.erp_sales_revenue_rollup x WHERE x.company_id=co AND x.fiscal_year=y GROUP BY x.fiscal_year,x.fiscal_month,x.department_id
 UNION ALL SELECT * FROM static UNION ALL SELECT * FROM computed_financing UNION ALL SELECT * FROM billing UNION ALL SELECT * FROM plan UNION ALL SELECT * FROM legacy UNION ALL SELECT * FROM erp
$$;
CREATE OR REPLACE FUNCTION public.project_budget_annual_report(p_company uuid,p_year integer,p_department bigint DEFAULT NULL,p_project bigint DEFAULT NULL,p_approved_only boolean DEFAULT true)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE res jsonb; full_scope boolean; coverage jsonb; exc jsonb; warnings jsonb; found_project boolean; reconciliation jsonb; unresolved_total numeric; unresolved_revenue numeric;
BEGIN
 PERFORM project_budget_live.annual_identity();
 PERFORM project_budget_live.annual_validate_period(p_year,make_date(p_year,1,1));
 IF p_approved_only IS NULL THEN RAISE EXCEPTION 'Invalid report mode';END IF;
 full_scope:=project_budget_live.annual_read_company(p_company);
 IF NOT ((p_department IS NULL AND full_scope) OR (p_department IS NOT NULL AND project_budget_live.annual_department(p_company,p_department) AND (full_scope OR 'department'=ANY(project_budget_live.report_kinds(p_company,ARRAY[p_department]))))) THEN
  RAISE EXCEPTION 'Annual budget report permission required' USING ERRCODE='42501'; END IF;
 IF p_project IS NOT NULL THEN
  IF p_department IS NOT NULL THEN found_project:=project_budget_live.annual_validate_project(p_company,p_department,p_project);
  ELSE SELECT EXISTS(SELECT 1 FROM workspace_org_private.company_departments d WHERE d.company_id=p_company AND project_budget_live.annual_validate_project(p_company,d.shared_department_id,p_project)) INTO found_project; END IF;
  IF NOT found_project THEN RAISE EXCEPTION 'Unknown or unauthorized project' USING ERRCODE='42501'; END IF;
 END IF;
 IF EXISTS(SELECT 1 FROM project_budget_live.budgets b LEFT JOIN project_budget_live.report_projection_state s ON s.budget_id=b.id LEFT JOIN project_budget_live.report_budget_fact f ON f.budget_id=b.id
 WHERE b.workflow_company_id=p_company AND b.stage<>'archived' AND (NOT p_approved_only OR b.stage='approved') AND (s.budget_id IS NULL OR f.budget_id IS NULL OR s.version<>b.version OR s.catalog_keys IS DISTINCT FROM project_budget_live.report_filter_used_keys(project_budget_live.report_catalog_keys(p_company),s.catalog_keys) OR f.currency NOT IN('','SAR'))) THEN
  RAISE EXCEPTION 'Budget projection stale, incomplete or currency unavailable; refresh the existing report projection' USING ERRCODE='40001';
 END IF;
 WITH active AS MATERIALIZED (
 SELECT make_date(m.fiscal_year,m.fiscal_month,1) m,m.latest_through,m.closed FROM project_budget_live.erp_month m WHERE m.company_id=p_company AND m.fiscal_year=p_year AND m.active_batch_id IS NOT NULL
 ), original AS MATERIALIZED (
 SELECT l.month,l.department_id,l.project_id,l.project_key,l.kind,l.category,
 coalesce(sum(l.amount) FILTER(WHERE l.lane='plan'),0) budgeted,
 sum(l.amount) FILTER(WHERE l.lane='actual') raw_actual,
 bool_or(l.lane='plan') plan_present,bool_or(l.lane='actual') actual_present,
 bool_or(l.source='legacy_nonproject') legacy
 FROM project_budget_live.annual_ledger(p_company,p_year,p_approved_only) l
 GROUP BY l.month,l.department_id,l.project_id,l.project_key,l.kind,l.category
 ), base AS MATERIALIZED (
 SELECT o.*,
 o.budgeted*(1-coalesce(t.reduction_pct,0)/100) target,
 CASE WHEN o.kind IN('sales_revenue','project_revenue','legacy_nonproject_income','legacy_computed') THEN o.raw_actual
 WHEN EXISTS(SELECT 1 FROM active a WHERE a.m=o.month) THEN coalesce(o.raw_actual,0) ELSE o.raw_actual END actual,
 t.id IS NOT NULL target_defined,
 CASE WHEN o.kind IN('sales_revenue','project_revenue','legacy_nonproject_income','legacy_computed') THEN o.actual_present ELSE o.actual_present OR EXISTS(SELECT 1 FROM active a WHERE a.m=o.month) END actual_available
 FROM original o LEFT JOIN project_budget_live.annual_target t ON t.company_id=p_company AND t.fiscal_year=p_year
 AND t.month=o.month AND t.department_id IS NOT DISTINCT FROM o.department_id AND t.project_id IS NOT DISTINCT FROM o.project_id
 AND t.kind=o.kind AND t.category=o.category AND t.status='approved'
 ), recipients AS MATERIALIZED (
 -- Allocations use positive net direct cost per child; negative refunds never create negative allocation weights.
 SELECT month,department_id,project_id,coalesce(project_key,'sales:'||department_id::text) child,
 greatest(coalesce(sum(budgeted),0),0) plan_weight,greatest(coalesce(sum(actual),0),0) actual_weight
 FROM base WHERE department_id IS NOT NULL AND kind IN('project_direct','sales_cost')
 GROUP BY month,department_id,project_id,coalesce(project_key,'sales:'||department_id::text)
 ), weights AS MATERIALIZED (
 SELECT month,department_id,sum(plan_weight) pw,sum(actual_weight) aw FROM recipients GROUP BY month,department_id
 ), company_ratio AS (
 SELECT w.*,sum(pw) OVER(PARTITION BY month) pt,sum(aw) OVER(PARTITION BY month) atotal,
 sum(pw) OVER(PARTITION BY month ORDER BY department_id ROWS UNBOUNDED PRECEDING) pcum,
 sum(aw) OVER(PARTITION BY month ORDER BY department_id ROWS UNBOUNDED PRECEDING) acum
 FROM weights w
 ), company_to_dept AS MATERIALIZED (
 SELECT b.month,w.department_id,NULL::bigint project_id,NULL::text project_key,'company_to_department' stage,b.category,'company_overhead' source_kind,
 CASE WHEN pt>0 THEN round(b.budgeted*pcum/pt,8)-round(b.budgeted*(pcum-pw)/pt,8) ELSE 0 END budgeted,
 CASE WHEN pt>0 THEN round(b.target*pcum/pt,8)-round(b.target*(pcum-pw)/pt,8) ELSE 0 END target,
 CASE WHEN atotal>0 AND b.actual IS NOT NULL THEN round(b.actual*acum/atotal,8)-round(b.actual*(acum-aw)/atotal,8) WHEN b.actual IS NOT NULL THEN 0 END actual
 FROM base b JOIN company_ratio w USING(month) WHERE b.department_id IS NULL AND b.kind='company_overhead' AND (pt>0 OR atotal>0)
 ), dept_pools AS (
 SELECT month,department_id,category,'department_overhead' source_kind,sum(budgeted) budgeted,sum(target) target,sum(actual) actual FROM base WHERE kind='department_overhead' AND department_id IS NOT NULL GROUP BY month,department_id,category
 UNION ALL SELECT month,department_id,category,source_kind,budgeted,target,actual FROM company_to_dept
 ), dept_ratio AS (
 SELECT r.*,sum(plan_weight) OVER(PARTITION BY month,department_id) pt,
 sum(actual_weight) OVER(PARTITION BY month,department_id) atotal,
 sum(plan_weight) OVER(PARTITION BY month,department_id ORDER BY child ROWS UNBOUNDED PRECEDING) pcum,
 sum(actual_weight) OVER(PARTITION BY month,department_id ORDER BY child ROWS UNBOUNDED PRECEDING) acum FROM recipients r
 ), dept_to_child AS MATERIALIZED (
 SELECT b.month,w.department_id,w.project_id,w.child project_key,CASE WHEN w.child LIKE 'sales:%' THEN 'department_to_sales' ELSE 'department_to_project' END stage,b.category,b.source_kind,
 CASE WHEN pt>0 THEN round(b.budgeted*pcum/pt,8)-round(b.budgeted*(pcum-plan_weight)/pt,8) ELSE 0 END budgeted,
 CASE WHEN pt>0 THEN round(b.target*pcum/pt,8)-round(b.target*(pcum-plan_weight)/pt,8) ELSE 0 END target,
 CASE WHEN atotal>0 AND b.actual IS NOT NULL THEN round(b.actual*acum/atotal,8)-round(b.actual*(acum-actual_weight)/atotal,8) WHEN b.actual IS NOT NULL THEN 0 END actual
 FROM dept_pools b JOIN dept_ratio w USING(month,department_id) WHERE pt>0 OR atotal>0
 ), alloc AS MATERIALIZED (
 SELECT * FROM company_to_dept UNION ALL SELECT * FROM dept_to_child
 ), undistributed AS (
 SELECT b.month,b.department_id,b.category,b.kind source_kind,b.budgeted-coalesce(sum(a.budgeted),0) budgeted,b.target-coalesce(sum(a.target),0) target,
 CASE WHEN b.actual IS NOT NULL THEN b.actual-coalesce(sum(a.actual),0) END actual
 FROM base b LEFT JOIN company_to_dept a ON b.month=a.month AND b.category=a.category WHERE b.kind='company_overhead' AND b.department_id IS NULL
 GROUP BY b.month,b.department_id,b.category,b.kind,b.budgeted,b.target,b.actual
 UNION ALL
 SELECT b.month,b.department_id,b.category,b.source_kind,b.budgeted-coalesce(sum(a.budgeted),0),b.target-coalesce(sum(a.target),0),
 CASE WHEN b.actual IS NOT NULL THEN b.actual-coalesce(sum(a.actual),0) END
 FROM dept_pools b LEFT JOIN dept_to_child a ON b.month=a.month AND b.department_id=a.department_id AND b.category=a.category AND b.source_kind=a.source_kind
 GROUP BY b.month,b.department_id,b.category,b.source_kind,b.budgeted,b.target,b.actual
 ), visible AS MATERIALIZED (
 SELECT b.* FROM base b WHERE (p_department IS NULL OR b.department_id=p_department) AND (p_project IS NULL OR b.project_id=p_project)
 ), visible_alloc AS MATERIALIZED (
 SELECT a.* FROM alloc a WHERE (p_department IS NULL OR a.department_id=p_department) AND (p_project IS NULL OR a.project_id=p_project)
 ), cost_totals AS (
 SELECT coalesce(sum(budgeted),0) budgeted,coalesce(sum(target),0) target,sum(actual) actual,bool_or(actual_available) available
 FROM visible WHERE kind NOT IN('sales_revenue','project_revenue','legacy_nonproject_income','legacy_computed')
 ), amounts_added AS (
 -- Add only the incoming allocation at the requested level; never add both allocation stages.
 SELECT coalesce(sum(budgeted),0) budgeted,coalesce(sum(target),0) target,sum(actual) actual FROM visible_alloc
 WHERE (p_project IS NOT NULL AND stage='department_to_project') OR (p_project IS NULL AND p_department IS NOT NULL AND stage='company_to_department')
 ), revenues AS (
 SELECT coalesce(sum(budgeted),0) budgeted,coalesce(sum(target),0) target,sum(actual) actual FROM visible WHERE kind IN('sales_revenue','project_revenue','legacy_nonproject_income')
 ), totals AS (
 SELECT c.budgeted+a.budgeted estimated,c.target+a.target targeted,
 CASE WHEN c.actual IS NOT NULL OR a.actual IS NOT NULL THEN coalesce(c.actual,0)+coalesce(a.actual,0)
 WHEN EXISTS(SELECT 1 FROM active) THEN 0 END actual,
 r.budgeted rb,r.target rt,r.actual ra,NOT EXISTS(SELECT FROM visible WHERE kind='sales_revenue' AND plan_present) revenue_covered,coalesce(c.available,false) OR EXISTS(SELECT 1 FROM active) available
 FROM cost_totals c CROSS JOIN amounts_added a CROSS JOIN revenues r
 ), monthly_base AS (
 SELECT month,sum(budgeted) budgeted,sum(target) target,sum(actual) actual FROM visible WHERE kind NOT IN('sales_revenue','project_revenue','legacy_nonproject_income','legacy_computed') GROUP BY month
 ), monthly_added AS (
 SELECT month,sum(budgeted) budgeted,sum(target) target,sum(actual) actual FROM visible_alloc
 WHERE (p_project IS NOT NULL AND stage='department_to_project') OR (p_project IS NULL AND p_department IS NOT NULL AND stage='company_to_department') GROUP BY month
 ), monthly_revenue AS (
 SELECT month,sum(budgeted) budgeted,sum(target) target,sum(actual) actual,sum(actual) FILTER(WHERE kind='sales_revenue') sales_actual,sum(actual) FILTER(WHERE kind='project_revenue') project_billing,sum(actual) FILTER(WHERE kind='legacy_nonproject_income') legacy_income FROM visible WHERE kind IN('sales_revenue','project_revenue','legacy_nonproject_income') GROUP BY month
 ), monthly AS (
 SELECT make_date(p_year,g,1) AS month,
 coalesce(b.budgeted,0)+coalesce(a.budgeted,0) budgeted,coalesce(b.target,0)+coalesce(a.target,0) target,
 CASE WHEN b.actual IS NOT NULL OR a.actual IS NOT NULL OR x.m IS NOT NULL THEN coalesce(b.actual,0)+coalesce(a.actual,0) END actual,
 coalesce(r.budgeted,0) revenue_budgeted,coalesce(r.target,0) revenue_target,r.actual revenue_actual,r.sales_actual,r.project_billing,r.legacy_income,
 x.latest_through,x.closed
 FROM generate_series(1,12) g LEFT JOIN monthly_base b ON b.month=make_date(p_year,g,1) LEFT JOIN monthly_added a ON a.month=make_date(p_year,g,1)
 LEFT JOIN monthly_revenue r ON r.month=make_date(p_year,g,1) LEFT JOIN active x ON x.m=make_date(p_year,g,1)
 )
 SELECT jsonb_build_object('companyId',p_company,'year',p_year,'departmentId',p_department::text,'projectId',p_project::text,'approvedOnly',p_approved_only,
 'rows',coalesce((SELECT jsonb_agg(jsonb_build_object('month',b.month,'departmentId',b.department_id::text,'projectId',b.project_id::text,'projectKey',b.project_key,'kind',b.kind,'category',b.category,'budgeted',b.budgeted,'target',b.target,'actual',b.actual,'actualAvailable',b.actual_available,'targetDefined',b.target_defined,'planPresent',b.plan_present,'legacy',b.legacy)
 ORDER BY b.month,b.department_id,b.project_key,b.kind,b.category) FROM visible b WHERE b.kind<>'legacy_computed'),'[]'),
 'memo',coalesce((SELECT jsonb_agg(jsonb_build_object('month',b.month,'departmentId',b.department_id::text,'projectId',b.project_id::text,'projectKey',b.project_key,'category',b.category,'budgeted',b.budgeted,'actual',b.actual)) FROM visible b WHERE b.kind='legacy_computed'),'[]'),
 'allocations',coalesce((SELECT jsonb_agg(jsonb_build_object('month',a.month,'departmentId',a.department_id::text,'projectId',a.project_id::text,'projectKey',a.project_key,'stage',a.stage,'category',a.category,'sourceKind',a.source_kind,'budgeted',a.budgeted,'target',a.target,'actual',a.actual) ORDER BY a.month,a.department_id,a.project_key,a.stage,a.category) FROM visible_alloc a),'[]'),
 'undistributed',coalesce((SELECT jsonb_agg(jsonb_build_object('month',u.month,'departmentId',u.department_id::text,'category',u.category,'sourceKind',u.source_kind,'budgeted',u.budgeted,'target',u.target,'actual',u.actual))
 FROM undistributed u WHERE p_project IS NULL AND (p_department IS NULL OR u.department_id=p_department) AND (abs(u.budgeted)>0.000001 OR abs(u.target)>0.000001 OR abs(coalesce(u.actual,0))>0.000001)),'[]'),
 'monthly',coalesce((SELECT jsonb_agg(jsonb_build_object('month',month,'budgeted',budgeted,'target',target,'actual',actual,'revenueBudgeted',revenue_budgeted,'revenueTarget',revenue_target,'revenueActual',revenue_actual,'actualSalesRevenue',sales_actual,'actualProjectBilling',project_billing,'actualLegacyIncome',legacy_income,'actualThrough',latest_through,'closed',coalesce(closed,false)) ORDER BY month) FROM monthly),'[]'),
 'totals',jsonb_build_object('budgeted',estimated,'target',targeted,'actual',actual,'revenueBudgeted',rb,'revenueTarget',rt,'revenueActual',ra,'profitBudgeted',rb-estimated,'profitTarget',rt-targeted,'profitActual',NULL::numeric,'billingLessClassifiedCost',NULL::numeric,'actualSalesRevenue',(SELECT sum(actual) FROM visible WHERE kind='sales_revenue'),'actualProjectBilling',(SELECT sum(actual) FROM visible WHERE kind='project_revenue'),'actualLegacyIncome',(SELECT sum(actual) FROM visible WHERE kind='legacy_nonproject_income'),'revenueActualComplete',false,'actualAvailable',available,'actualComplete',((SELECT count(*) FROM active WHERE closed)=12 AND NOT EXISTS(SELECT FROM project_budget_live.erp_actual_exception_rollup x WHERE x.company_id=p_company AND x.fiscal_year=p_year AND x.line_count>0))),
 'revenueBasis','Project billings + approved direct sales GL revenue, not cash receipts or complete recognized revenue') INTO res FROM totals;
 SELECT coalesce(jsonb_agg(jsonb_build_object('month',make_date(m.fiscal_year,m.fiscal_month,1),'through',m.latest_through,'closed',m.closed) ORDER BY m.fiscal_month),'[]') INTO coverage FROM project_budget_live.erp_month m WHERE m.company_id=p_company AND m.fiscal_year=p_year AND m.active_batch_id IS NOT NULL;
 IF full_scope AND p_department IS NULL AND p_project IS NULL THEN
 SELECT coalesce(jsonb_agg(jsonb_build_object('month',make_date(x.fiscal_year,x.fiscal_month,1),'issue',x.issue,'count',x.line_count,'amount',x.amount_sar)),'[]'),coalesce(sum(x.amount_sar) FILTER(WHERE x.issue NOT LIKE 'sales_revenue_%'),0),coalesce(sum(-x.amount_sar) FILTER(WHERE x.issue LIKE 'sales_revenue_%'),0) INTO exc,unresolved_total,unresolved_revenue FROM project_budget_live.erp_actual_exception_rollup x WHERE x.company_id=p_company AND x.fiscal_year=p_year;
 WITH a AS (
  SELECT fiscal_month FROM project_budget_live.erp_month WHERE company_id=p_company AND fiscal_year=p_year AND active_batch_id IS NOT NULL
 ), known AS (
  SELECT fiscal_month,sum(amount_sar) amount FROM project_budget_live.erp_actual_rollup x WHERE company_id=p_company AND fiscal_year=p_year AND scope IN('company','department','project','sales') GROUP BY fiscal_month
 ), unknowns AS (
  SELECT fiscal_month,sum(amount_sar) FILTER(WHERE issue NOT LIKE 'sales_revenue_%') amount,sum(line_count) FILTER(WHERE issue NOT LIKE 'sales_revenue_%') lines,sum(-amount_sar) FILTER(WHERE issue LIKE 'sales_revenue_%') revenue_unclassified FROM project_budget_live.erp_actual_exception_rollup WHERE company_id=p_company AND fiscal_year=p_year GROUP BY fiscal_month
 )
 SELECT jsonb_build_object('monthly',coalesce(jsonb_agg(jsonb_build_object('month',make_date(p_year,a.fiscal_month,1),'knownClassified',coalesce(k.amount,0),'unclassified',coalesce(u.amount,0),'unclassifiedRows',coalesce(u.lines,0),'unclassifiedRevenue',coalesce(u.revenue_unclassified,0),'sourceCostNet',coalesce(k.amount,0)+coalesce(u.amount,0)) ORDER BY a.fiscal_month),'[]'),
 'knownClassified',coalesce(sum(k.amount),0),'unclassifiedRevenue',coalesce(sum(u.revenue_unclassified),0),'unclassified',coalesce(sum(u.amount),0),'sourceCostNet',coalesce(sum(k.amount),0)+coalesce(sum(u.amount),0),'basis','Mapped costs plus mutually exclusive unresolved ERP ledger lines; unresolved classification is not confirmed cost')
 INTO reconciliation FROM a LEFT JOIN known k USING(fiscal_month) LEFT JOIN unknowns u USING(fiscal_month);
 res:=jsonb_set(res,'{totals}',res->'totals'||jsonb_build_object('actualClassified',(res->'totals'->>'actual')::numeric,
 'actualIncludingUnclassified',CASE WHEN (res->'totals'->>'actual') IS NOT NULL THEN (res->'totals'->>'actual')::numeric+unresolved_total END,'unclassified',unresolved_total,'unclassifiedRevenue',unresolved_revenue));
 ELSE exc:='[]';reconciliation:=NULL;END IF;
 warnings:=jsonb_build_array('Actual ERP cost supersedes displayed manual cost for its active month; original records retained. Actual costs are not payments.','Only original costs are included at company level. Allocation rows are memo for lower levels.','Project computed admin/finance/reserve shown separately; not added to avoid double counting.','Project billings are not recognized sales or collections; approved direct sales GL revenue is separate from billed project amounts; legacy overlapping income shown as memo. Conflicting billing schedules are omitted pending reconciliation in the existing master report.','Unapproved target rows do not affect the comparison; no target means budget unchanged.');
 IF EXISTS(SELECT 1 FROM project_budget_live.master_nonproject_amounts x JOIN project_budget_live.annual_plan p ON p.company_id=x.company_id AND p.month=x.month AND p.department_id IS NOT DISTINCT FROM x.department_id
 WHERE x.company_id=p_company AND x.lane='plan' AND p.fiscal_year=p_year AND (p_department IS NULL OR x.department_id=p_department) AND (NOT p_approved_only OR p.status='approved'))
 THEN warnings:=warnings||jsonb_build_array('Existing legacy plan overlaps annual schedule; legacy rows omitted for that scope/month pending reconciliation.'); END IF;
 IF full_scope AND EXISTS(SELECT 1 FROM jsonb_array_elements(res->'rows') r WHERE r->>'departmentId' IS NULL AND r->>'projectKey' IS NOT NULL) THEN warnings:=warnings||jsonb_build_array('Some project rows lack a unique department match. Retained at company total only; not allocated to a department.'); END IF;
 RETURN res||jsonb_build_object('coverage',coverage,'exceptions',exc,'reconciliation',reconciliation,'warnings',warnings);
END $$;
CREATE OR REPLACE FUNCTION public.project_budget_annual_weekly(p_company uuid,p_year integer,p_department bigint DEFAULT NULL,p_project bigint DEFAULT NULL,p_approved_only boolean DEFAULT true)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE result jsonb; full_scope boolean; found_project boolean;
BEGIN
 PERFORM project_budget_live.annual_identity();
 PERFORM project_budget_live.annual_validate_period(p_year,make_date(p_year,1,1));
 IF p_approved_only IS NULL THEN RAISE EXCEPTION 'Invalid report mode';END IF;
 full_scope:=project_budget_live.annual_read_company(p_company);
 IF NOT ((p_department IS NULL AND full_scope) OR (p_department IS NOT NULL AND project_budget_live.annual_department(p_company,p_department) AND (full_scope OR 'department'=ANY(project_budget_live.report_kinds(p_company,ARRAY[p_department]))))) THEN
  RAISE EXCEPTION 'Annual budget report permission required' USING ERRCODE='42501'; END IF;
 IF p_project IS NOT NULL THEN
  IF p_department IS NOT NULL THEN found_project:=project_budget_live.annual_validate_project(p_company,p_department,p_project);
  ELSE SELECT EXISTS(SELECT 1 FROM workspace_org_private.company_departments d WHERE d.company_id=p_company AND project_budget_live.annual_validate_project(p_company,d.shared_department_id,p_project)) INTO found_project; END IF;
  IF NOT found_project THEN RAISE EXCEPTION 'Unknown or unauthorized project' USING ERRCODE='42501'; END IF;
 END IF;
 IF EXISTS(SELECT 1 FROM project_budget_live.budgets b LEFT JOIN project_budget_live.report_projection_state s ON s.budget_id=b.id LEFT JOIN project_budget_live.report_budget_fact f ON f.budget_id=b.id
 WHERE b.workflow_company_id=p_company AND b.stage<>'archived' AND (NOT p_approved_only OR b.stage='approved') AND (s.budget_id IS NULL OR f.budget_id IS NULL OR s.version<>b.version OR s.catalog_keys IS DISTINCT FROM project_budget_live.report_filter_used_keys(project_budget_live.report_catalog_keys(p_company),s.catalog_keys) OR f.currency NOT IN('','SAR'))) THEN
  RAISE EXCEPTION 'Budget projection stale, incomplete or currency unavailable; refresh the existing report projection' USING ERRCODE='40001'; END IF;
 WITH active AS MATERIALIZED (
 SELECT make_date(fiscal_year,fiscal_month,1) AS month,latest_through FROM project_budget_live.erp_month WHERE company_id=p_company AND fiscal_year=p_year AND active_batch_id IS NOT NULL
 ), weeks AS MATERIALIZED (
 SELECT g::date week_start,greatest(g::date,make_date(p_year,1,1)) period_start,least(g::date+6,make_date(p_year,12,31)) period_end
 FROM generate_series(date_trunc('week',make_date(p_year,1,1))::date,date_trunc('week',make_date(p_year,12,31))::date,'7 days'::interval) g
 ), cover AS (
 SELECT w.week_start,count(*) FILTER(WHERE a.month IS NOT NULL AND a.latest_through>=d::date) covered_days,count(*) days,max(d::date) FILTER(WHERE a.month IS NOT NULL AND a.latest_through>=d::date) through
 FROM weeks w CROSS JOIN LATERAL generate_series(w.period_start,w.period_end,'1 day'::interval) d
 LEFT JOIN active a ON a.month=date_trunc('month',d)::date GROUP BY w.week_start
 ), budget_scope AS MATERIALIZED (
 SELECT b.id,b.department_ids,coalesce(b.reference_project_id,o.project_id) p
 FROM project_budget_live.budgets b LEFT JOIN budget_v2.orders o ON o.id=coalesce(b.reference_order_id,b.source_order_id)
 WHERE b.workflow_company_id=p_company AND b.stage<>'archived' AND (NOT p_approved_only OR b.stage='approved')
 AND (p_project IS NULL OR coalesce(b.reference_project_id,o.project_id)=p_project)
 ), plan_lines AS MATERIALIZED (
 SELECT s.*,b.p,coalesce((SELECT CASE WHEN count(*)=1 THEN max(d.id) END FROM budget_v2.departments d JOIN workspace_org_private.company_departments w ON w.shared_department_id=d.id AND w.company_id=p_company
 WHERE d.id=ANY(b.department_ids) AND lower(btrim(d.name))=lower(btrim(s.department))),CASE WHEN nullif(btrim(s.department),'') IS NULL AND cardinality(b.department_ids)=1 THEN b.department_ids[1] END) dept
 FROM budget_scope b JOIN project_budget_live.report_static_lines s ON s.budget_id=b.id
 WHERE s.lane='plan' AND s.category NOT IN('admin','finance','reserve') AND s.month BETWEEN make_date(p_year,1,1) AND make_date(p_year,12,31)
 ), plans AS (
 SELECT w.week_start,sum(project_budget_live.report_filtered_cents(l.cents,l.start_date,l.last_date,l.pattern,w.period_start,w.period_end))/100 budgeted,
 sum(project_budget_live.report_filtered_cents(l.cents,l.start_date,l.last_date,l.pattern,w.period_start,w.period_end)*(1-coalesce(t.reduction_pct,0)/100))/100 target
 FROM weeks w JOIN plan_lines l ON l.start_date<=w.period_end AND l.last_date>=w.period_start
 LEFT JOIN project_budget_live.annual_target t ON t.company_id=p_company AND t.fiscal_year=p_year AND t.month=l.month
 AND t.department_id IS NOT DISTINCT FROM l.dept AND t.project_id IS NOT DISTINCT FROM l.p AND t.category=l.category AND t.status='approved'
 AND t.kind=CASE WHEN l.category='administrative' THEN 'project_overhead' ELSE 'project_direct' END
 WHERE (p_department IS NULL OR l.dept=p_department) GROUP BY w.week_start
 ), actuals AS (
 SELECT date_trunc('week',x.trans_date)::date week_start,sum(x.amount_sar) actual,sum(x.amount_sar) FILTER(WHERE x.scope='project') project_actual,sum(x.amount_sar) FILTER(WHERE x.scope='project' AND x.cost_role<>'non_operating' AND x.cost_key NOT IN('finance','zakat','other_expense')) comparable
 FROM project_budget_live.erp_actual_rollup x JOIN active a ON a.month=make_date(x.fiscal_year,x.fiscal_month,1)
 WHERE x.company_id=p_company AND x.fiscal_year=p_year AND x.scope IN('company','department','project','sales')
 AND x.trans_date BETWEEN make_date(p_year,1,1) AND make_date(p_year,12,31) AND x.trans_date<=a.latest_through
 AND (p_department IS NULL OR x.department_id=p_department) AND (p_project IS NULL OR x.project_id=p_project)
 GROUP BY 1
 )
 SELECT jsonb_build_object('rows',coalesce(jsonb_agg(jsonb_build_object('weekStart',w.week_start,'weekEnd',w.period_end,'periodStart',w.period_start,
 'budgetedProject',coalesce(p.budgeted,0),'targetProject',coalesce(p.target,0),'actualERP',CASE WHEN c.covered_days>0 THEN coalesce(a.actual,0) END,
 'actualProjectERP',CASE WHEN c.covered_days>0 THEN coalesce(a.project_actual,0) END,'actualProjectComparable',CASE WHEN c.covered_days>0 THEN coalesce(a.comparable,0) END,'actualCoverageComplete',c.covered_days=c.days,'coveredThrough',c.through,
 'coveredDays',c.covered_days,'periodDays',c.days) ORDER BY w.week_start),'[]'),
 'note','Planned weekly figures use existing dated project cost schedules only. Monthly overhead and sales plans are not spread into weeks. ERP actual is cost recognition, not payment. Exceptions omitted; period coverage is not proof all lines mapped.') INTO result
 FROM weeks w JOIN cover c USING(week_start) LEFT JOIN plans p USING(week_start) LEFT JOIN actuals a USING(week_start);
 RETURN result;
END $$;
