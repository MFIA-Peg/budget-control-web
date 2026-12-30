-- Only valid before annual module use; retains previous Budget Control and ERP snapshots.
BEGIN;
DO $$
BEGIN
 IF EXISTS(SELECT 1 FROM project_budget_live.annual_plan)
 OR EXISTS(SELECT 1 FROM project_budget_live.annual_target)
 OR EXISTS(SELECT 1 FROM project_budget_live.annual_events) THEN
  RAISE EXCEPTION 'Annual module has records or audit history; planned export/reconciliation required before rollback';
 END IF;
END $$;
DROP FUNCTION public.project_budget_annual_weekly(uuid,integer,bigint,bigint,boolean);
DROP FUNCTION public.project_budget_annual_report(uuid,integer,bigint,bigint,boolean);
DROP FUNCTION project_budget_live.annual_ledger(uuid,integer,boolean);
DROP FUNCTION public.project_budget_annual_target_action(uuid,uuid,integer,text,text);
DROP FUNCTION public.project_budget_annual_target_save(uuid,integer,jsonb);
DROP FUNCTION public.project_budget_annual_plan_action(uuid,uuid,integer,text,text);
DROP FUNCTION public.project_budget_annual_plan_save(uuid,integer,jsonb);
DROP FUNCTION public.project_budget_annual_workspace(uuid,integer);
DROP FUNCTION project_budget_live.annual_target_json(project_budget_live.annual_target);
DROP FUNCTION project_budget_live.annual_plan_json(project_budget_live.annual_plan);
DROP FUNCTION project_budget_live.annual_event(uuid,text,uuid,text,text,jsonb,jsonb);
DROP FUNCTION project_budget_live.annual_validate_project(uuid,bigint,bigint);
DROP FUNCTION project_budget_live.annual_validate_period(integer,date);
DROP FUNCTION project_budget_live.annual_read_company(uuid);
DROP FUNCTION project_budget_live.annual_read_department(uuid,bigint);
DROP FUNCTION project_budget_live.annual_edit(uuid,bigint);
DROP FUNCTION project_budget_live.annual_department(uuid,bigint);
DROP FUNCTION project_budget_live.annual_finance(uuid);
DROP FUNCTION project_budget_live.annual_identity();
DROP TABLE project_budget_live.annual_events;
DROP TABLE project_budget_live.annual_target;
DROP TABLE project_budget_live.annual_plan;
COMMIT;
