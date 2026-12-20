-- A budget creator may view only their own summary automatically.
-- This does not grant any comparison-report or export permission.
DO $migration$
DECLARE definition text:=pg_get_functiondef('project_budget_live.workflow_assignment_state(project_budget_live.budgets)'::regprocedure);
        needle text:=$needle$  'mayViewReports',cardinality(report_kinds)>0,$needle$;
        replacement text:=$replace$  'mayViewOwnBudgetSummary',coalesce(auth.uid() is not null and auth.uid()=b.created_by and b.stage<>'archived' and (entry_edit or entry_submit),false),
  'mayViewReports',cardinality(report_kinds)>0,$replace$;
BEGIN
 IF position('mayViewOwnBudgetSummary' in definition)>0 OR (length(definition)-length(replace(definition,needle,'')))<>length(needle) THEN
  RAISE EXCEPTION 'Expected existing report permission expression not found exactly once; no change made';
 END IF;
 EXECUTE replace(definition,needle,replacement);
END $migration$;
