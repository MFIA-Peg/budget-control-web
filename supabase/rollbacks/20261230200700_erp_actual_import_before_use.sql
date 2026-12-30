-- Roll back annual-budget SQL first. This is deliberately before-use only.
-- Any staged, cancelled, activated batch or approved mapping history must be preserved.
DO $$
BEGIN
 IF EXISTS(SELECT FROM project_budget_live.erp_import_batch)
 OR EXISTS(SELECT FROM project_budget_live.erp_mapping)
 OR EXISTS(SELECT FROM project_budget_live.erp_mapping_history)
 OR EXISTS(SELECT FROM project_budget_live.erp_month WHERE active_batch_id IS NOT NULL)
 OR EXISTS(SELECT FROM project_budget_live.erp_actual_lines)
 OR EXISTS(SELECT FROM project_budget_live.erp_actual_daily)
 OR EXISTS(SELECT FROM project_budget_live.erp_actual_exceptions) THEN
  RAISE EXCEPTION 'ERP importer has mapping or import history. Refusing rollback; preserve it with an approved migration plan.';
 END IF;
END $$;
DROP FUNCTION public.project_budget_erp_exception_groups(uuid,uuid,int,text);
DROP FUNCTION public.project_budget_erp_detail(uuid,int,int,int,bigint);
DROP FUNCTION public.project_budget_erp_exceptions(uuid,uuid,int,bigint);
DROP FUNCTION public.project_budget_erp_close_month(uuid,int,int);
DROP FUNCTION public.project_budget_erp_cancel(uuid);
DROP FUNCTION public.project_budget_erp_activate(uuid,jsonb);
DROP FUNCTION public.project_budget_erp_preview(uuid);
DROP FUNCTION public.project_budget_erp_chunk(uuid,int,jsonb);
DROP FUNCTION public.project_budget_erp_begin(uuid,text,text,text,date,jsonb);
DROP FUNCTION public.project_budget_erp_catalog(uuid);
DROP FUNCTION public.project_budget_erp_map_save(uuid,jsonb);
DROP FUNCTION project_budget_live.erp_preview_core(uuid);
DROP FUNCTION project_budget_live.erp_classify(uuid,jsonb);
DROP INDEX budget_v2.erp_order_project_prefix_idx;
DROP FUNCTION project_budget_live.erp_project_scope_ok(uuid,bigint,bigint);
DROP FUNCTION project_budget_live.erp_guard(uuid,bool);
DROP VIEW project_budget_live.erp_actual_exception_rollup;
DROP VIEW project_budget_live.erp_actual_rollup;
DROP TABLE project_budget_live.erp_actual_exceptions;
DROP TABLE project_budget_live.erp_actual_daily;
DROP TABLE project_budget_live.erp_actual_lines;
DROP TABLE project_budget_live.erp_import_chunk;
DROP TABLE project_budget_live.erp_import_period;
DROP TABLE project_budget_live.erp_month;
DROP TABLE project_budget_live.erp_import_batch;
DROP TABLE project_budget_live.erp_mapping_history;
DROP TABLE project_budget_live.erp_mapping;
DROP TABLE project_budget_live.erp_map_revision;
DROP FUNCTION project_budget_live.erp_norm(text);
