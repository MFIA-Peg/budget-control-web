BEGIN;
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
 ('custom_quantity_0f2e1f88678972a7de7245f2ada2e999','Administrative Salaries',14),
 ('custom_quantity_7039772e44361f723a593e1d10487e38','Government Fees',15),
 ('custom_quantity_a65d4d280b0d660cd4a4a1100864d13f','Contingency',16),
 ('custom_quantity_2e699b934ca649188f08a0e0c0157d57','Rent',17),
 ('custom_quantity_2082f98dc01e17e46774bb69cb298bc3','Finance / Other Costs',18),
 ('services','Legacy Logistics & Other Services',19)
$$;
ALTER TABLE project_budget_live.cost_category_catalog DROP CONSTRAINT cost_category_catalog_check,
 ADD CONSTRAINT cost_category_catalog_check CHECK((basis='builtin' AND category_key IN('materials','custom_quantity_059980d106799e5e2f56c94c1fbebee8','contract','custom_quantity_4a6a67177795758e863aaead1599f819','equipment','custom_quantity_837308f9697a4b97be949f9d34acfbb2','custom_quantity_17ece4b03660407d7bc4e979053ab1b3','custom_quantity_f791cb383df761cf7c714b8e190b4412','supplies','custom_quantity_836189395a8fedb732aead47030fc152','labor','assets','administrative','custom_quantity_7039772e44361f723a593e1d10487e38','custom_quantity_a65d4d280b0d660cd4a4a1100864d13f','custom_quantity_2082f98dc01e17e46774bb69cb298bc3','custom_quantity_2e699b934ca649188f08a0e0c0157d57','custom_quantity_0f2e1f88678972a7de7245f2ada2e999','services'))
 OR (basis IN('amount','quantity') AND category_key ~ ('^custom_'||basis||'_[0-9a-f]{32}$') AND category_key NOT IN('custom_quantity_059980d106799e5e2f56c94c1fbebee8','custom_quantity_4a6a67177795758e863aaead1599f819','custom_quantity_837308f9697a4b97be949f9d34acfbb2','custom_quantity_17ece4b03660407d7bc4e979053ab1b3','custom_quantity_f791cb383df761cf7c714b8e190b4412','custom_quantity_836189395a8fedb732aead47030fc152','custom_quantity_7039772e44361f723a593e1d10487e38','custom_quantity_a65d4d280b0d660cd4a4a1100864d13f','custom_quantity_2082f98dc01e17e46774bb69cb298bc3','custom_quantity_2e699b934ca649188f08a0e0c0157d57','custom_quantity_0f2e1f88678972a7de7245f2ada2e999')));
ALTER TABLE project_budget_live.erp_actual_lines DROP CONSTRAINT erp_sales_cost_key_check,
 ADD CONSTRAINT erp_sales_cost_key_check CHECK(cost_key IN('materials','labor','equipment','services','contract','assets','supplies','administrative','finance','zakat','other_expense','revenue','custom_quantity_059980d106799e5e2f56c94c1fbebee8','custom_quantity_4a6a67177795758e863aaead1599f819','custom_quantity_837308f9697a4b97be949f9d34acfbb2','custom_quantity_17ece4b03660407d7bc4e979053ab1b3','custom_quantity_f791cb383df761cf7c714b8e190b4412','custom_quantity_836189395a8fedb732aead47030fc152','custom_quantity_7039772e44361f723a593e1d10487e38','custom_quantity_a65d4d280b0d660cd4a4a1100864d13f','custom_quantity_2082f98dc01e17e46774bb69cb298bc3','custom_quantity_2e699b934ca649188f08a0e0c0157d57','custom_quantity_0f2e1f88678972a7de7245f2ada2e999'));
DO $body$
DECLARE f text; prior text; patched text; fn record;
BEGIN
 f:=pg_get_functiondef('public.project_budget_erp_map_save(uuid,jsonb)'::regprocedure);
 prior:='''custom_quantity_2e699b934ca649188f08a0e0c0157d57''';
 IF position(prior IN f)=0 THEN RAISE EXCEPTION 'Unexpected ERP mapping validation'; END IF;
 patched:=replace(f,prior,'''custom_quantity_2e699b934ca649188f08a0e0c0157d57'',''custom_quantity_0f2e1f88678972a7de7245f2ada2e999''');
 EXECUTE patched;
 FOR fn IN SELECT p.oid FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
 WHERE n.nspname IN ('public','project_budget_live') AND p.proname IN
 ('annual_ledger','legacy_company_detail_rows','legacy_department_summary','master_projected_model',
 'master_relational_monthly','master_relational_report','refresh_report_projection','report_cost_lines',
 'report_projected_cost_lines','project_budget_annual_weekly','project_budget_legacy_portfolio_summary')
 AND p.prosrc LIKE '%custom_quantity_2e699b934ca649188f08a0e0c0157d57%' LOOP
  f:=pg_get_functiondef(fn.oid);
  patched:=replace(f,prior,'''custom_quantity_2e699b934ca649188f08a0e0c0157d57'', ''custom_quantity_0f2e1f88678972a7de7245f2ada2e999''');
  IF patched<>f THEN EXECUTE patched; END IF;
 END LOOP;
END $body$;
-- Explicit administrative payroll is financed overhead, not direct-cost markup.
DO $body$
DECLARE f text; prior text:=$old$ARRAY['administrative','custom_quantity_7039772e44361f723a593e1d10487e38','custom_quantity_2e699b934ca649188f08a0e0c0157d57']$old$;
BEGIN
 IF to_regprocedure('project_budget_live.report_financing_schedule(jsonb,text,numeric,date,text)') IS NOT NULL THEN
  f:=pg_get_functiondef('project_budget_live.report_financing_schedule(jsonb,text,numeric,date,text)'::regprocedure);
  IF position(prior IN f)=0 THEN RAISE EXCEPTION 'Unexpected project financing basis'; END IF;
  EXECUTE replace(f,prior,$new$ARRAY['administrative','custom_quantity_7039772e44361f723a593e1d10487e38','custom_quantity_2e699b934ca649188f08a0e0c0157d57','custom_quantity_0f2e1f88678972a7de7245f2ada2e999']$new$);
 END IF;
END $body$;
COMMIT;
