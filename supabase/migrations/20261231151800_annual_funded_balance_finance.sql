BEGIN;
-- These are the inputs for the financing expense row, not separate cash-flow amounts.
ALTER TABLE project_budget_live.annual_baseline
 ADD COLUMN funding_basis_sar numeric(18,2),
 ADD COLUMN annual_finance_rate numeric(8,4),
 ADD CONSTRAINT annual_finance_basis_check CHECK (
  (funding_basis_sar IS NULL AND annual_finance_rate IS NULL) OR
  (kind='cost' AND category='custom_quantity_2082f98dc01e17e46774bb69cb298bc3' AND funding_basis_sar IS NOT NULL AND annual_finance_rate IS NOT NULL
   AND funding_basis_sar>=0 AND annual_finance_rate BETWEEN 0 AND 1000
   AND amount_sar=round(funding_basis_sar*annual_finance_rate/1200,2))
 );
CREATE OR REPLACE FUNCTION project_budget_live.baseline_json(x project_budget_live.annual_baseline)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 SELECT jsonb_build_object('id',x.id,'version',x.version,'departmentId',x.department_id::text,'month',x.month,'kind',x.kind,'category',x.category,'amount',x.amount_sar,'status',x.status,'sourceRef',x.source_ref,'fundingBasis',x.funding_basis_sar,'financeRate',x.annual_finance_rate)
$function$
;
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
    OR annual_rate<0 OR annual_rate>1000 OR annual_rate<>round(annual_rate,4) THEN RAISE EXCEPTION 'Enter a valid funded balance and annual financing rate';END IF;
   a:=round(funding*annual_rate/1200,2);
  END IF;
  PERFORM project_budget_live.annual_validate_period(p_year,m);
  IF d IS NULL THEN RAISE EXCEPTION 'Company annual goals are calculated from department goals; choose a department' USING ERRCODE='22023';END IF;
  IF NOT coalesce(project_budget_live.annual_edit(p_company,d),false) THEN RAISE EXCEPTION 'Annual plan edit permission required' USING ERRCODE='42501';END IF;
  IF k IS NULL OR k NOT IN('revenue','cost')
   OR c IS NULL OR (CASE WHEN k='revenue' THEN c<>'revenue' ELSE NOT(c=ANY(project_budget_live.report_catalog_keys(p_company))) END)
   OR (rid IS NULL AND k<>'revenue' AND NOT EXISTS(SELECT FROM jsonb_array_elements(project_budget_live.company_cost_categories(p_company)) x WHERE x->>'category_key'=c AND coalesce((x->>'enabled')::boolean,false)))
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
CREATE OR REPLACE FUNCTION project_budget_live.default_cost_categories()
RETURNS TABLE(category_key text,label text,rank integer) LANGUAGE sql IMMUTABLE SET search_path='' AS $$
 VALUES ('materials','Materials & Components',1),
 ('custom_quantity_059980d106799e5e2f56c94c1fbebee8','Engineering & Design',2),
 ('contract','Subcontractors',3),
 ('custom_quantity_4a6a67177795758e863aaead1599f819','Fabrication / Machining / Welding',4),
 ('equipment','Rented Equipment',5),
 ('custom_quantity_837308f9697a4b97be949f9d34acfbb2','Transportation & Logistics',6),
 ('custom_quantity_17ece4b03660407d7bc4e979053ab1b3','Fuel, Utilities & General Services',7),
 ('custom_quantity_f791cb383df761cf7c714b8e190b4412','Testing / Inspection / Certification',8),
 ('supplies','Maintenance / Consumables',9),
 ('custom_quantity_836189395a8fedb732aead47030fc152','Other Direct Costs',10),
 ('labor','Manpower & Labor',11),
 ('assets','Asset Depreciation (non-cash)',12),
 ('administrative','Corporate / Admin Overhead',13),
 ('custom_quantity_7039772e44361f723a593e1d10487e38','Government Fees',14),
 ('custom_quantity_a65d4d280b0d660cd4a4a1100864d13f','Contingency',15),
 ('custom_quantity_2e699b934ca649188f08a0e0c0157d57','Rent',16),
 ('custom_quantity_2082f98dc01e17e46774bb69cb298bc3','Finance / Other Costs',17),
 ('services','Legacy Logistics & Other Services',18)
$$;
ALTER TABLE project_budget_live.cost_category_catalog DROP CONSTRAINT cost_category_catalog_check,
 ADD CONSTRAINT cost_category_catalog_check CHECK((basis='builtin' AND category_key IN('materials','custom_quantity_059980d106799e5e2f56c94c1fbebee8','contract','custom_quantity_4a6a67177795758e863aaead1599f819','equipment','custom_quantity_837308f9697a4b97be949f9d34acfbb2','custom_quantity_17ece4b03660407d7bc4e979053ab1b3','custom_quantity_f791cb383df761cf7c714b8e190b4412','supplies','custom_quantity_836189395a8fedb732aead47030fc152','labor','assets','administrative','custom_quantity_7039772e44361f723a593e1d10487e38','custom_quantity_a65d4d280b0d660cd4a4a1100864d13f','custom_quantity_2082f98dc01e17e46774bb69cb298bc3','custom_quantity_2e699b934ca649188f08a0e0c0157d57','services'))
 OR (basis IN('amount','quantity') AND category_key ~ ('^custom_'||basis||'_[0-9a-f]{32}$') AND category_key NOT IN('custom_quantity_059980d106799e5e2f56c94c1fbebee8','custom_quantity_4a6a67177795758e863aaead1599f819','custom_quantity_837308f9697a4b97be949f9d34acfbb2','custom_quantity_17ece4b03660407d7bc4e979053ab1b3','custom_quantity_f791cb383df761cf7c714b8e190b4412','custom_quantity_836189395a8fedb732aead47030fc152','custom_quantity_7039772e44361f723a593e1d10487e38','custom_quantity_a65d4d280b0d660cd4a4a1100864d13f','custom_quantity_2082f98dc01e17e46774bb69cb298bc3','custom_quantity_2e699b934ca649188f08a0e0c0157d57')));
ALTER TABLE project_budget_live.erp_actual_lines DROP CONSTRAINT erp_sales_cost_key_check,
 ADD CONSTRAINT erp_sales_cost_key_check CHECK(cost_key IN('materials','labor','equipment','services','contract','assets','supplies','administrative','finance','zakat','other_expense','revenue','custom_quantity_059980d106799e5e2f56c94c1fbebee8','custom_quantity_4a6a67177795758e863aaead1599f819','custom_quantity_837308f9697a4b97be949f9d34acfbb2','custom_quantity_17ece4b03660407d7bc4e979053ab1b3','custom_quantity_f791cb383df761cf7c714b8e190b4412','custom_quantity_836189395a8fedb732aead47030fc152','custom_quantity_7039772e44361f723a593e1d10487e38','custom_quantity_a65d4d280b0d660cd4a4a1100864d13f','custom_quantity_2082f98dc01e17e46774bb69cb298bc3','custom_quantity_2e699b934ca649188f08a0e0c0157d57'));
DO $body$
DECLARE f text; prior text; patched text; fn record;
BEGIN
 f:=pg_get_functiondef('public.project_budget_erp_map_save(uuid,jsonb)'::regprocedure);
 prior:='''custom_quantity_2082f98dc01e17e46774bb69cb298bc3''';
 IF position(prior IN f)=0 THEN RAISE EXCEPTION 'Unexpected ERP mapping validation'; END IF;
 patched:=replace(f,prior,'''custom_quantity_2082f98dc01e17e46774bb69cb298bc3'',''custom_quantity_2e699b934ca649188f08a0e0c0157d57''');
 EXECUTE patched;
 FOR fn IN SELECT p.oid FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
 WHERE n.nspname IN ('public','project_budget_live') AND p.proname IN
 ('annual_ledger','legacy_company_detail_rows','legacy_department_summary','master_projected_model',
 'master_relational_monthly','master_relational_report','refresh_report_projection','report_cost_lines',
 'report_projected_cost_lines','project_budget_annual_weekly','project_budget_legacy_portfolio_summary')
 AND p.prosrc LIKE '%custom_quantity_2082f98dc01e17e46774bb69cb298bc3%' LOOP
  f:=pg_get_functiondef(fn.oid);
  patched:=replace(f,prior,'''custom_quantity_2082f98dc01e17e46774bb69cb298bc3'', ''custom_quantity_2e699b934ca649188f08a0e0c0157d57''');
  IF patched<>f THEN EXECUTE patched; END IF;
 END LOOP;
END $body$;
-- Explicit project rent and government costs are funded overhead, not a
-- direct-cost markup basis. The existing monthly interest and repayment logic stays intact.
DO $body$
DECLARE f text; prior text := $old$SELECT coalesce(sum(project_budget_live.report_js_money(project_budget_live.report_raw_amount('administrative',r.value))),0) INTO admin_direct FROM jsonb_array_elements(coalesce(p_document->'data'->p_lane->'administrative','[]')) r;$old$;
BEGIN
 IF to_regprocedure('project_budget_live.report_financing_schedule(jsonb,text,numeric,date,text)') IS NOT NULL THEN
  f:=pg_get_functiondef('project_budget_live.report_financing_schedule(jsonb,text,numeric,date,text)'::regprocedure);
  IF position(prior IN f)=0 THEN RAISE EXCEPTION 'Unexpected project financing basis'; END IF;
  EXECUTE replace(f,prior,$new$SELECT coalesce(sum(project_budget_live.report_js_money(project_budget_live.report_raw_amount(k.category,r.value))),0) INTO admin_direct FROM unnest(ARRAY['administrative','custom_quantity_7039772e44361f723a593e1d10487e38','custom_quantity_2e699b934ca649188f08a0e0c0157d57']) k(category) CROSS JOIN LATERAL jsonb_array_elements(coalesce(p_document->'data'->p_lane->k.category,'[]')) r;$new$);
 END IF;
END $body$;
COMMIT;
