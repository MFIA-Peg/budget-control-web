BEGIN;
-- Capital investment is a separate annual goal, never a P&L cost category.
ALTER TABLE project_budget_live.annual_baseline DROP CONSTRAINT annual_baseline_kind_check,
 ADD CONSTRAINT annual_baseline_kind_check CHECK(kind IN('revenue','cost','capital')),
 ADD CONSTRAINT annual_baseline_capital_kind_check CHECK((kind='capital')=(category='capital_asset_additions')),
 ALTER COLUMN annual_finance_rate TYPE numeric(10,6);
CREATE OR REPLACE FUNCTION public.project_budget_baseline_save(p_company uuid, p_year integer, p_rows jsonb, p_force_draft boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE j jsonb; oldrow project_budget_live.annual_baseline; newrow project_budget_live.annual_baseline; d bigint; m date; k text;c text; a numeric; sr text; rid uuid; finance boolean; funding numeric; annual_rate numeric; outrows jsonb:='[]';
BEGIN
 PERFORM project_budget_live.annual_identity();
 IF jsonb_typeof(p_rows) IS DISTINCT FROM 'array' OR jsonb_array_length(p_rows) NOT BETWEEN 1 AND 1440 THEN RAISE EXCEPTION 'Enter 1–1440 monthly rows';END IF;
 finance:=project_budget_live.annual_finance(p_company) AND NOT coalesce(p_force_draft,false);
 FOR j IN SELECT value FROM jsonb_array_elements(p_rows) LOOP
  d:=nullif(j->>'departmentId','')::bigint;m:=(j->>'month')::date;k:=j->>'kind';c:=btrim(j->>'category');a:=(j->>'amount')::numeric;sr:=coalesce(btrim(j->>'sourceRef'),'');rid:=nullif(j->>'id','')::uuid;
  funding:=NULLIF(j->>'fundingBasis','')::numeric;annual_rate:=NULLIF(j->>'financeRate','')::numeric;
  IF funding IS NOT NULL OR annual_rate IS NOT NULL THEN
   IF c IS DISTINCT FROM 'custom_quantity_2082f98dc01e17e46774bb69cb298bc3' OR k IS DISTINCT FROM 'cost' OR funding IS NULL OR annual_rate IS NULL
    OR funding<0 OR funding>9999999999999999.99 OR funding<>round(funding,2)
    OR annual_rate<0 OR annual_rate>1000 OR annual_rate<>round(annual_rate,6) THEN RAISE EXCEPTION 'Enter a valid funded balance and annual financing rate';END IF;
   a:=round(funding*annual_rate/1200,2);
  END IF;
  PERFORM project_budget_live.annual_validate_period(p_year,m);
  IF d IS NULL THEN RAISE EXCEPTION 'Company annual goals are calculated from department goals; choose a department' USING ERRCODE='22023';END IF;
  IF NOT coalesce(project_budget_live.annual_edit(p_company,d),false) THEN RAISE EXCEPTION 'Annual plan edit permission required' USING ERRCODE='42501';END IF;
  IF k IS NULL OR k NOT IN('revenue','cost','capital')
   OR c IS NULL OR (CASE WHEN k='revenue' THEN c<>'revenue' WHEN k='capital' THEN c<>'capital_asset_additions' ELSE c='capital_asset_additions' OR NOT(c=ANY(project_budget_live.report_catalog_keys(p_company))) END)
   OR (rid IS NULL AND k='cost' AND NOT EXISTS(SELECT FROM jsonb_array_elements(project_budget_live.company_cost_categories(p_company)) x WHERE x->>'category_key'=c AND coalesce((x->>'enabled')::boolean,false)))
   OR a IS NULL OR a<0 OR a<>round(a,2) OR a>9999999999999999.99 OR length(sr)>250 THEN RAISE EXCEPTION 'Invalid annual plan amount, scope or category';END IF;
  IF rid IS NULL THEN
   INSERT INTO project_budget_live.annual_baseline(company_id,fiscal_year,department_id,month,kind,category,amount_sar,source_ref,status,approved_by,funding_basis_sar,annual_finance_rate)
    VALUES(p_company,p_year,d,m,k,c,a,sr,CASE WHEN finance THEN 'approved' ELSE 'draft' END,CASE WHEN finance THEN auth.uid() END,funding,annual_rate) RETURNING * INTO newrow;
   PERFORM project_budget_live.baseline_event(p_company,'plan',newrow.id,CASE WHEN finance THEN 'finance_direct' ELSE 'draft' END,'',NULL,to_jsonb(newrow));
  ELSE
   SELECT * INTO oldrow FROM project_budget_live.annual_baseline x WHERE x.id=rid AND x.company_id=p_company AND x.fiscal_year=p_year FOR UPDATE;
   IF NOT FOUND OR oldrow.department_id IS DISTINCT FROM d THEN RAISE EXCEPTION 'Unknown or unauthorized annual row' USING ERRCODE='42501';END IF;
   IF oldrow.version IS DISTINCT FROM (j->>'version')::integer THEN RAISE EXCEPTION 'Row changed; refresh';END IF;
   IF oldrow.status NOT IN('draft','returned') THEN RAISE EXCEPTION 'Approved or submitted annual budget cannot be edited';END IF;
   IF oldrow.month<>m OR oldrow.kind<>k OR oldrow.category<>c THEN RAISE EXCEPTION 'Scope and category cannot change on an existing row';END IF;
   IF oldrow.funding_basis_sar IS NOT NULL AND funding IS NULL THEN RAISE EXCEPTION 'A calculated financing row requires the funding basis and annual rate';END IF;
  UPDATE project_budget_live.annual_baseline SET funding_basis_sar=funding,annual_finance_rate=annual_rate,amount_sar=a,source_ref=sr,status=CASE WHEN finance THEN 'approved' ELSE 'draft' END,approved_by=CASE WHEN finance THEN auth.uid() END,version=version+1,updated_by=auth.uid(),updated_at=clock_timestamp() WHERE id=rid RETURNING * INTO newrow;
   PERFORM project_budget_live.baseline_event(p_company,'plan',newrow.id,CASE WHEN finance THEN 'finance_direct' ELSE 'edit' END,'',to_jsonb(oldrow),to_jsonb(newrow));
  END IF;
  outrows:=outrows||jsonb_build_array(project_budget_live.baseline_json(newrow));
 END LOOP;
 RETURN jsonb_build_object('rows',outrows);
END $function$
;
CREATE OR REPLACE FUNCTION public.project_budget_department_bulk(p_company uuid, p_department bigint, p_year integer, p_rows jsonb, p_confirm text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE j jsonb; x record; m date; k text; c text; amount_value numeric; sr text; center text; pr bigint; po bigint; fp text; prior project_budget_live.department_bulk_batch; nr project_budget_live.annual_plan; goals jsonb; plans jsonb; preparations jsonb; summary jsonb; saved_goals jsonb; saved_plans jsonb:='[]'; output jsonb;
BEGIN
 PERFORM project_budget_live.annual_identity();
 IF p_company IS NULL OR p_department IS NULL OR NOT coalesce(project_budget_live.annual_edit(p_company,p_department),false) THEN RAISE EXCEPTION 'Department planning permission required' USING ERRCODE='42501'; END IF;
 IF p_year IS NULL OR p_year NOT BETWEEN 2000 AND 2199 OR jsonb_typeof(p_rows) IS DISTINCT FROM 'array' OR jsonb_array_length(p_rows) NOT BETWEEN 1 AND 1440 OR octet_length(p_rows::text)>1000000 THEN RAISE EXCEPTION 'Invalid workbook row count or fiscal year' USING ERRCODE='22023'; END IF;
 fp:=md5(p_rows::text);
 IF p_confirm IS NOT NULL AND p_confirm<>fp THEN RAISE EXCEPTION 'Workbook changed after preview' USING ERRCODE='22023'; END IF;
 -- Serializes repeated imports for the exact department/year. The financial
 -- tables' unique constraints still arbitrate concurrent normal edits.
 IF p_confirm IS NOT NULL THEN PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(p_company::text||'/'||p_department::text||'/'||p_year::text,0)); END IF;
 SELECT * INTO prior FROM project_budget_live.department_bulk_batch b WHERE b.company_id=p_company AND b.department_id=p_department AND b.fiscal_year=p_year AND b.fingerprint=fp;
 IF FOUND THEN
  IF prior.source_rows IS DISTINCT FROM p_rows THEN RAISE EXCEPTION 'Import fingerprint collision'; END IF;
  RETURN prior.result||jsonb_build_object('alreadyImported',true);
 END IF;
 FOR j IN SELECT value FROM jsonb_array_elements(p_rows) LOOP
  IF jsonb_typeof(j) IS DISTINCT FROM 'object' OR j - ARRAY['kind','month','category','amount','sourceRef','centerPath','projectId','orderId','lineId'] <> '{}'::jsonb THEN RAISE EXCEPTION 'Invalid workbook fields';END IF;
  k:=j->>'kind';m:=(j->>'month')::date;c:=btrim(j->>'category');amount_value:=(j->>'amount')::numeric;sr:=coalesce(btrim(j->>'sourceRef'),'');center:=coalesce(btrim(j->>'centerPath'),'');pr:=nullif(j->>'projectId','')::bigint;po:=nullif(j->>'orderId','')::bigint;
  PERFORM project_budget_live.annual_validate_period(p_year,m);
  IF k IS NULL OR k NOT IN ('goal_revenue','goal_cost','goal_capital','department_overhead','sales_revenue','sales_cost','project_prepare_revenue','project_prepare_cost') OR c IS NULL OR c IS DISTINCT FROM j->>'category' OR j->>'month' IS DISTINCT FROM to_char(m,'YYYY-MM-DD') OR amount_value IS NULL OR amount_value<0 OR amount_value<>round(amount_value,2) OR amount_value>9999999999999999.99
   OR length(sr) NOT BETWEEN 1 AND 200 OR length(center)>200 OR center~'(^/|/$|//|[[:space:]]/|/[[:space:]])' OR coalesce(j->>'lineId','')!~'^[A-Za-z0-9_-]{1,80}$'
   OR (k IN ('goal_revenue','sales_revenue','project_prepare_revenue'))<>(c='revenue')
   OR ((k='goal_capital')<>(c='capital_asset_additions'))
   OR (c NOT IN('revenue','capital_asset_additions') AND NOT EXISTS(SELECT FROM jsonb_array_elements(project_budget_live.company_cost_categories(p_company)) v WHERE v->>'category_key'=c AND coalesce((v->>'enabled')::boolean,false)))
   THEN RAISE EXCEPTION 'Invalid row kind, category, amount, reference or center path'; END IF;
  IF k LIKE 'project_prepare_%' THEN
   IF pr IS NULL OR po IS NULL OR pr::text IS DISTINCT FROM j->>'projectId' OR po::text IS DISTINCT FROM j->>'orderId' OR NOT coalesce(project_budget_live.annual_validate_project(p_company,p_department,pr),false)
    OR NOT coalesce(project_budget_live.workflow_role_allowed(p_company,p_department,'entry','add'),false)
    OR workspace_org_private.shared_project_order_company(po) IS DISTINCT FROM p_company
    OR NOT EXISTS(SELECT FROM budget_v2.orders o WHERE o.id=po AND o.project_id=pr AND (o.primary_department_id=p_department OR p_department=ANY(o.secondary_department_ids)))
    THEN RAISE EXCEPTION 'Project preparation requires an existing authorized project and exact order' USING ERRCODE='42501'; END IF;
  ELSIF pr IS NOT NULL OR po IS NOT NULL THEN RAISE EXCEPTION 'Only project preparation rows may contain project and order IDs'; END IF;
 END LOOP;
 IF EXISTS(SELECT FROM jsonb_array_elements(p_rows) q GROUP BY lower(q->>'lineId') HAVING count(*)>1)
 OR EXISTS(SELECT FROM jsonb_array_elements(p_rows) q GROUP BY q->>'kind',q->>'month',q->>'category',lower(coalesce(btrim(q->>'centerPath'),'')),lower(btrim(q->>'sourceRef')),q->>'projectId',q->>'orderId' HAVING count(*)>1)
 THEN RAISE EXCEPTION 'Duplicate workbook line or source reference';END IF;
 -- Never sum an explicit parent total with children for the same lane/month/category.
 IF EXISTS(SELECT FROM jsonb_array_elements(p_rows) a CROSS JOIN jsonb_array_elements(p_rows) b WHERE a->>'lineId'<>b->>'lineId' AND a->>'kind'=b->>'kind' AND a->>'month'=b->>'month' AND a->>'category'=b->>'category' AND a->>'projectId' IS NOT DISTINCT FROM b->>'projectId' AND a->>'orderId' IS NOT DISTINCT FROM b->>'orderId'
  AND (coalesce(btrim(a->>'centerPath'),'')='' AND coalesce(btrim(b->>'centerPath'),'')<>'' OR lower(left(coalesce(btrim(b->>'centerPath'),''),length(coalesce(btrim(a->>'centerPath'),''))+1))=lower(coalesce(btrim(a->>'centerPath'),''))||'/'))
 THEN RAISE EXCEPTION 'Parent and child totals overlap; enter leaf-only rows';END IF;
 SELECT coalesce(jsonb_agg(jsonb_build_object('departmentId',p_department,'month',m1,'kind',kind1,'category',cat,'amount',amt,'sourceRef','Department workbook '||fp) ORDER BY m1,kind1,cat),'[]') INTO goals FROM (
 SELECT q->>'month' m1,CASE q->>'kind' WHEN 'goal_revenue' THEN 'revenue' WHEN 'goal_capital' THEN 'capital' ELSE 'cost' END kind1,q->>'category' cat,sum((q->>'amount')::numeric) amt FROM jsonb_array_elements(p_rows) q WHERE q->>'kind' IN('goal_revenue','goal_cost','goal_capital') GROUP BY 1,2,3) g;
 SELECT coalesce(jsonb_agg(jsonb_build_object('month',m1,'kind',kind1,'category',cat,'amount',amt) ORDER BY m1,kind1,cat),'[]') INTO plans FROM (
 SELECT q->>'month' m1,q->>'kind' kind1,q->>'category' cat,sum((q->>'amount')::numeric) amt FROM jsonb_array_elements(p_rows) q WHERE q->>'kind' IN('department_overhead','sales_revenue','sales_cost') GROUP BY 1,2,3) g;
 SELECT coalesce(jsonb_agg(q ORDER BY q->>'projectId',q->>'orderId',q->>'lineId'),'[]') INTO preparations FROM jsonb_array_elements(p_rows) q WHERE q->>'kind' LIKE 'project_prepare_%';
 IF EXISTS(SELECT FROM jsonb_array_elements(goals||plans) q WHERE (q->>'amount')::numeric>9999999999999999.99) THEN RAISE EXCEPTION 'Aggregated budget amount exceeds supported range';END IF;
 IF EXISTS(SELECT FROM jsonb_array_elements(goals) q JOIN project_budget_live.annual_baseline b ON b.company_id=p_company AND b.department_id=p_department AND b.fiscal_year=p_year AND b.month=(q->>'month')::date AND b.kind=q->>'kind' AND b.category=q->>'category')
 OR EXISTS(SELECT FROM jsonb_array_elements(plans) q JOIN project_budget_live.annual_plan b ON b.company_id=p_company AND b.department_id=p_department AND b.fiscal_year=p_year AND b.month=(q->>'month')::date AND b.kind=q->>'kind' AND b.category=q->>'category')
 OR EXISTS(SELECT FROM jsonb_array_elements(plans) q JOIN project_budget_live.master_nonproject_amounts b ON b.company_id=p_company AND b.department_id=p_department AND b.month=(q->>'month')::date AND b.lane='plan')
 THEN RAISE EXCEPTION 'Workbook overlaps an existing goal or non-project schedule. No rows changed; reconcile manually.';END IF;
 summary:=jsonb_build_object('fingerprint',fp,'goalRows',goals,'planRows',plans,'projectPreparations',preparations,'sourceCount',jsonb_array_length(p_rows),'alreadyImported',false);
 IF p_confirm IS NULL THEN RETURN summary; END IF;
 IF jsonb_array_length(goals)>0 THEN saved_goals:=public.project_budget_baseline_save(p_company,p_year,goals,true); ELSE saved_goals:=jsonb_build_object('rows','[]'::jsonb);END IF;
 FOR x IN SELECT * FROM jsonb_to_recordset(plans) z(month date,kind text,category text,amount numeric) LOOP
  INSERT INTO project_budget_live.annual_plan(company_id,fiscal_year,department_id,month,kind,category,amount_sar,source_ref,status,approved_by)
  VALUES(p_company,p_year,p_department,x.month,x.kind,x.category,x.amount,'Department workbook '||fp,'draft',NULL) RETURNING * INTO nr;
  PERFORM project_budget_live.annual_event(p_company,'plan',nr.id,'draft','Department workbook '||fp,NULL,to_jsonb(nr));
  saved_plans:=saved_plans||jsonb_build_array(project_budget_live.annual_plan_json(nr));
 END LOOP;
 output:=summary||jsonb_build_object('savedGoals',saved_goals,'savedPlans',saved_plans,'committed',true);
 INSERT INTO project_budget_live.department_bulk_batch(company_id,department_id,fiscal_year,fingerprint,source_rows,result) VALUES(p_company,p_department,p_year,fp,p_rows,output);
 RETURN output;
END $function$
;
COMMIT;
