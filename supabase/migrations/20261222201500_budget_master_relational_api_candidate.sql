-- Candidate public switch only. Apply after the relational proof migration;
-- never fall back to whole-document reports or partial totals.
-- No automatic backfill, no changes to budget documents or approval state.
CREATE OR REPLACE FUNCTION public.project_budget_master_report_options(
 p_year int,p_kind text,p_approved_only boolean,p_search text DEFAULT '',p_after text DEFAULT NULL,p_expense_after uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
BEGIN
 PERFORM budget_v2.require_operations_identity();
 PERFORM project_budget_live.workflow_actor_session();
 IF auth.jwt()->>'aal' IS DISTINCT FROM 'aal2' THEN RAISE EXCEPTION 'Verified identity required' USING ERRCODE='42501';END IF;
 RETURN project_budget_live.master_relational_options(p_year,p_kind,p_approved_only,p_search,p_after,p_expense_after);
END $$;

CREATE OR REPLACE FUNCTION public.project_budget_master_report(
 p_year int,p_month int,p_kind text,p_selection text,p_company uuid DEFAULT NULL,p_department bigint DEFAULT NULL,p_approved_only boolean DEFAULT true,p_monthly boolean DEFAULT false)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE asof date:=(statement_timestamp() AT TIME ZONE 'Asia/Riyadh')::date; model jsonb; monthly jsonb;
BEGIN
 PERFORM budget_v2.require_operations_identity();
 PERFORM project_budget_live.workflow_actor_session();
 IF auth.jwt()->>'aal' IS DISTINCT FROM 'aal2' THEN RAISE EXCEPTION 'Verified identity required' USING ERRCODE='42501';END IF;
 IF p_year IS NULL OR p_year NOT BETWEEN 2000 AND 2200 OR p_month IS NULL OR p_month NOT BETWEEN 0 AND 12
    OR p_kind IS NULL OR p_kind NOT IN('project','department','company','group') OR nullif(p_selection,'') IS NULL
    OR p_monthly IS NULL OR p_approved_only IS NULL
    OR(p_kind='department' AND p_selection IS DISTINCT FROM(p_company::text||'/'||p_department::text))
 THEN RAISE EXCEPTION 'Invalid report selection' USING ERRCODE='22023';END IF;
 model:=project_budget_live.master_relational_report(p_year,p_month,p_kind,p_selection,p_company,p_department,p_approved_only,asof);
 IF p_monthly THEN
  monthly:=project_budget_live.master_relational_monthly(p_year,p_kind,p_selection,p_company,p_department,p_approved_only,asof);
  IF jsonb_typeof(monthly) IS DISTINCT FROM 'array' OR jsonb_array_length(monthly)<>12 THEN
   RAISE EXCEPTION 'Incomplete monthly report; refresh before reviewing totals' USING ERRCODE='40001';
  END IF;
 END IF;
 -- Compatibility and least privilege: preserve the previous UI shape but not
 -- private source reference IDs, counterpart IDs or conflicting row details.
 model:=model-'internal'-'revenue'||jsonb_build_object('internal',jsonb_build_object('matched',model->'internal'->'matched'),
  'revenue',jsonb_build_object('financial',model->'revenue'->'financial','contractKnown',model->'revenue'->'contractKnown'));
 RETURN jsonb_build_object('model',model,'monthly',monthly,'asOf',asof);
EXCEPTION WHEN serialization_failure THEN
 IF SQLERRM LIKE 'Budget projection is stale or incomplete%' THEN
  RAISE EXCEPTION 'Budget projection is stale or incomplete. Finance Manager: use Refresh affected budget reports in Cost Category Setup before reviewing totals.' USING ERRCODE='40001';
 END IF;
 RAISE;
END $$;

REVOKE ALL ON FUNCTION public.project_budget_master_report_options(int,text,boolean,text,text,uuid),public.project_budget_master_report(int,int,text,text,uuid,bigint,boolean,boolean) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.project_budget_master_report_options(int,text,boolean,text,text,uuid),public.project_budget_master_report(int,int,text,text,uuid,bigint,boolean,boolean) TO authenticated;
-- Audit-only previous private model remains callable by owner in an isolated
-- validation session; no authenticated/anonymous direct grants.
REVOKE ALL ON FUNCTION project_budget_live.master_projected_scope_report(int,int,text,text,uuid,bigint,boolean,date,boolean),project_budget_live.master_relational_report(int,int,text,text,uuid,bigint,boolean,date),project_budget_live.master_relational_monthly(int,text,text,uuid,bigint,boolean,date),project_budget_live.master_relational_options(int,text,boolean,text,text,uuid) FROM PUBLIC,anon,authenticated;
