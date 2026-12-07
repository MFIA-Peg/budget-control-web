-- Retire only the legacy Budget screens and their dedicated database objects.
-- Keep the central member/department permissions for Project Budgeting and Shared Data.
-- Keep shared master rows, procurement functions, budget mapping targets, and user audit.
BEGIN;
SET LOCAL lock_timeout = '5s';
LOCK TABLE budget_v2.asset_usage,budget_v2.catalog_attachments,budget_v2.cost_import_batches,budget_v2.cost_import_rows,budget_v2.invoices,budget_v2.payments,budget_v2.receipt_allocations,budget_v2.receipts IN ACCESS EXCLUSIVE MODE;
DO $guard$
BEGIN
 IF (SELECT count(*) FROM budget_v2.asset_usage)
  +(SELECT count(*) FROM budget_v2.catalog_attachments)
  +(SELECT count(*) FROM budget_v2.cost_import_batches)
  +(SELECT count(*) FROM budget_v2.cost_import_rows)
  +(SELECT count(*) FROM budget_v2.invoices)
  +(SELECT count(*) FROM budget_v2.payments)
  +(SELECT count(*) FROM budget_v2.receipt_allocations)
  +(SELECT count(*) FROM budget_v2.receipts) <> 0
 THEN RAISE EXCEPTION 'Unexpected data in the legacy-only tables; no objects removed'; END IF;
END $guard$;
DROP FUNCTION
 public.budget_v2_add_invoice(bigint,text,date,integer,numeric,boolean),
 public.budget_v2_add_payment(bigint,bigint,text,date,numeric),
 public.budget_v2_add_receipt(bigint,text,date,numeric,jsonb),
 public.budget_v2_approve_budget(bigint,integer),
 public.budget_v2_billing(bigint),
 public.budget_v2_budget(bigint),
 public.budget_v2_cash(bigint),
 public.budget_v2_cash_curve_periods(bigint),
 public.budget_v2_catalog(),
 public.budget_v2_catalog_attachment(text,bigint,text,bigint,text,text),
 public.budget_v2_dashboard(bigint,date,date),
 public.budget_v2_dashboard_filtered(bigint,date,date,bigint,bigint,bigint),
 public.budget_v2_decide_cost(bigint,boolean,boolean,boolean),
 public.budget_v2_financial_rows(date,date),
 public.budget_v2_manage_order_budget(bigint,text,integer,bigint,text,date,numeric),
 public.budget_v2_manage_planned_invoice(bigint,bigint,text,text,date,integer,numeric),
 public.budget_v2_order_alerts(),
 public.budget_v2_review_cost_batch(bigint),
 public.budget_v2_save_budget_line(bigint,integer,bigint,bigint,text,date,numeric),
 public.budget_v2_save_order_plan(bigint,integer,jsonb,jsonb),
 public.budget_v2_stage_costs(text,jsonb),
 public.budget_v2_upload_budget(bigint,integer,jsonb),
 budget_v2.approve_budget(bigint,integer),
 budget_v2.decide_cost_import(bigint,boolean,boolean,boolean),
 budget_v2.match_posted_cost(budget_v2.costs)
 RESTRICT;
DROP VIEW
 budget_v2.project_budget_totals,
 budget_v2.approved_budget_lines,
 budget_v2.approved_budget_revisions,
 budget_v2.cost_import_review,
 budget_v2.pending_cost_batch_matches,
 budget_v2.monthly_asset_depreciation,
 budget_v2.monthly_cash_movements,
 budget_v2.planned_receipts
 RESTRICT;
DROP TABLE
 budget_v2.asset_usage,
 budget_v2.catalog_attachments,
 budget_v2.cost_import_batches,
 budget_v2.cost_import_rows,
 budget_v2.invoices,
 budget_v2.payments,
 budget_v2.receipt_allocations,
 budget_v2.receipts
 RESTRICT;
COMMENT ON FUNCTION public.project_budget_catalog() IS
 'Project Budgeting uses the central budget department assignments managed in User Administration. These grants also serve shared data and are not legacy records.';
COMMIT;
