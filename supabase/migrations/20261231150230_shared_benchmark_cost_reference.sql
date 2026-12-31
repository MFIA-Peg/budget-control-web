BEGIN;
-- One shared reference taxonomy; immutable category keys across companies. Original
-- detailed calculations, source ledger identity, and prior financial records remain unchanged.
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
 ('custom_quantity_2082f98dc01e17e46774bb69cb298bc3','Finance / Other Costs',16),
 ('services','Legacy Logistics & Other Services',17)
$$;
ALTER TABLE project_budget_live.cost_category_catalog DROP CONSTRAINT cost_category_catalog_check,
 ADD CONSTRAINT cost_category_catalog_check CHECK((basis='builtin' AND category_key IN('materials','custom_quantity_059980d106799e5e2f56c94c1fbebee8','contract','custom_quantity_4a6a67177795758e863aaead1599f819','equipment','custom_quantity_837308f9697a4b97be949f9d34acfbb2','custom_quantity_17ece4b03660407d7bc4e979053ab1b3','custom_quantity_f791cb383df761cf7c714b8e190b4412','supplies','custom_quantity_836189395a8fedb732aead47030fc152','labor','assets','administrative','custom_quantity_7039772e44361f723a593e1d10487e38','custom_quantity_a65d4d280b0d660cd4a4a1100864d13f','custom_quantity_2082f98dc01e17e46774bb69cb298bc3','services'))
 OR (basis IN('amount','quantity') AND category_key ~ ('^custom_'||basis||'_[0-9a-f]{32}$') AND category_key NOT IN('custom_quantity_059980d106799e5e2f56c94c1fbebee8','custom_quantity_4a6a67177795758e863aaead1599f819','custom_quantity_837308f9697a4b97be949f9d34acfbb2','custom_quantity_17ece4b03660407d7bc4e979053ab1b3','custom_quantity_f791cb383df761cf7c714b8e190b4412','custom_quantity_836189395a8fedb732aead47030fc152','custom_quantity_7039772e44361f723a593e1d10487e38','custom_quantity_a65d4d280b0d660cd4a4a1100864d13f','custom_quantity_2082f98dc01e17e46774bb69cb298bc3')));
CREATE TABLE project_budget_live.benchmark_reference (
 category_key text PRIMARY KEY,
 benchmark numeric(8,3) NOT NULL CHECK(benchmark>=0 AND benchmark<=1000)
);
ALTER TABLE project_budget_live.benchmark_reference ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON project_budget_live.benchmark_reference FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION project_budget_live.company_cost_categories(p_company uuid) RETURNS jsonb
LANGUAGE sql STABLE SET search_path='' AS $$
 SELECT coalesce(jsonb_agg(to_jsonb(q) ORDER BY q.rank,q.label,q.category_key),'[]'::jsonb) FROM (
 SELECT p_company company_id,d.category_key,coalesce(c.label,d.label) label,'builtin'::text basis,
 coalesce(c.enabled,d.category_key<>'services') enabled,coalesce(c.sort_rank,d.rank) rank,r.benchmark
 FROM project_budget_live.default_cost_categories() d LEFT JOIN project_budget_live.cost_category_catalog c
 ON c.company_id=p_company AND c.category_key=d.category_key
 LEFT JOIN project_budget_live.benchmark_reference r ON r.category_key=d.category_key
 UNION ALL SELECT c.company_id,c.category_key,c.label,c.basis,c.enabled,c.sort_rank,NULL::numeric FROM project_budget_live.cost_category_catalog c
 WHERE c.company_id=p_company AND c.basis<>'builtin'
 ) q
$$;
ALTER TABLE project_budget_live.erp_actual_lines DROP CONSTRAINT erp_sales_cost_key_check,
 ADD CONSTRAINT erp_sales_cost_key_check CHECK(cost_key IN('materials','labor','equipment','services','contract','assets','supplies','administrative','finance','zakat','other_expense','revenue','custom_quantity_059980d106799e5e2f56c94c1fbebee8','custom_quantity_4a6a67177795758e863aaead1599f819','custom_quantity_837308f9697a4b97be949f9d34acfbb2','custom_quantity_17ece4b03660407d7bc4e979053ab1b3','custom_quantity_f791cb383df761cf7c714b8e190b4412','custom_quantity_836189395a8fedb732aead47030fc152','custom_quantity_7039772e44361f723a593e1d10487e38','custom_quantity_a65d4d280b0d660cd4a4a1100864d13f','custom_quantity_2082f98dc01e17e46774bb69cb298bc3'));
DO $body$
DECLARE f text; old_list text := 't->>''cost_key'' NOT IN (''materials'',''labor'',''equipment'',''services'',''contract'',''assets'',''supplies'',''administrative'',''finance'',''zakat'',''other_expense'')';
BEGIN
 f:=pg_get_functiondef('public.project_budget_erp_map_save(uuid,jsonb)'::regprocedure);
 IF position(old_list IN f)=0 THEN RAISE EXCEPTION 'Unexpected ERP mapping validation';END IF;
 f:=replace(f,old_list,'t->>''cost_key'' NOT IN (''materials'',''labor'',''equipment'',''services'',''contract'',''assets'',''supplies'',''administrative'',''finance'',''zakat'',''other_expense'',''custom_quantity_059980d106799e5e2f56c94c1fbebee8'',''custom_quantity_4a6a67177795758e863aaead1599f819'',''custom_quantity_837308f9697a4b97be949f9d34acfbb2'',''custom_quantity_17ece4b03660407d7bc4e979053ab1b3'',''custom_quantity_f791cb383df761cf7c714b8e190b4412'',''custom_quantity_836189395a8fedb732aead47030fc152'',''custom_quantity_7039772e44361f723a593e1d10487e38'',''custom_quantity_a65d4d280b0d660cd4a4a1100864d13f'',''custom_quantity_2082f98dc01e17e46774bb69cb298bc3'')');
 EXECUTE f;
END $body$;
DO $body$
DECLARE f text;
BEGIN
 f:=pg_get_functiondef('public.project_budget_baseline_workspace(uuid,integer)'::regprocedure);
 IF position('''basis'',c->>''basis''' IN f)=0 THEN RAISE EXCEPTION 'Unexpected annual workspace category shape';END IF;
 EXECUTE replace(f,'''basis'',c->>''basis''','''basis'',c->>''basis'',''benchmark'',c->''benchmark''');
END $body$;
-- Preserve the existing allocation formulas, but exclude all explicitly defined
-- benchmark overhead lines from the direct-cost base in both browser and SQL models.
DO $body$
DECLARE fn record; def text; patched text;
BEGIN
 FOR fn IN SELECT p.oid FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
 WHERE n.nspname IN ('public','project_budget_live') AND p.proname IN
 ('annual_ledger','legacy_company_detail_rows','legacy_department_summary','master_projected_model',
 'master_relational_monthly','master_relational_report','refresh_report_projection','report_cost_lines',
 'report_projected_cost_lines','project_budget_annual_weekly','project_budget_legacy_portfolio_summary')
 AND p.prosrc LIKE '%category%administrative%' LOOP
   def:=pg_get_functiondef(fn.oid);
   patched:=replace(replace(def,'category<>''administrative''','category NOT IN(''administrative'', ''custom_quantity_7039772e44361f723a593e1d10487e38'', ''custom_quantity_a65d4d280b0d660cd4a4a1100864d13f'', ''custom_quantity_2082f98dc01e17e46774bb69cb298bc3'')'),'category=''administrative''','category IN(''administrative'', ''custom_quantity_7039772e44361f723a593e1d10487e38'', ''custom_quantity_a65d4d280b0d660cd4a4a1100864d13f'', ''custom_quantity_2082f98dc01e17e46774bb69cb298bc3'')');
   patched:=replace(patched,'cost_key=''administrative''','cost_key IN(''administrative'', ''custom_quantity_7039772e44361f723a593e1d10487e38'', ''custom_quantity_a65d4d280b0d660cd4a4a1100864d13f'', ''custom_quantity_2082f98dc01e17e46774bb69cb298bc3'')');
   IF patched<>def THEN EXECUTE patched;END IF;
 END LOOP;
END $body$;
COMMIT;
