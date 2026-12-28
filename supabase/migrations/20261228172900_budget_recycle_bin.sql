-- Budget-only recycle bin. No records are moved by installing this migration.
CREATE TABLE project_budget_live.budget_recycle_bin (
  budget_id uuid PRIMARY KEY,
  company_id uuid NOT NULL,
  deletion_token uuid NOT NULL UNIQUE DEFAULT gen_random_uuid(),
  deleted_by uuid NOT NULL,
  deleted_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  budget_snapshot jsonb NOT NULL CHECK (jsonb_typeof(budget_snapshot)='object'),
  detail_keys_snapshot jsonb NOT NULL CHECK (jsonb_typeof(detail_keys_snapshot)='array'),
  events_snapshot jsonb NOT NULL CHECK (jsonb_typeof(events_snapshot)='array'),
  behalf_snapshot jsonb NOT NULL CHECK (jsonb_typeof(behalf_snapshot)='array'),
  CHECK (budget_snapshot->>'id'=budget_id::text AND budget_snapshot->>'workflow_company_id'=company_id::text)
);
ALTER TABLE project_budget_live.budget_recycle_bin ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON project_budget_live.budget_recycle_bin FROM PUBLIC,anon,authenticated;
CREATE INDEX budget_recycle_bin_company_date_idx ON project_budget_live.budget_recycle_bin(company_id,deleted_at DESC,budget_id DESC);

CREATE FUNCTION project_budget_live.recycle_bin_companies() RETURNS uuid[]
LANGUAGE sql STABLE SET search_path='' AS $$
  SELECT coalesce(array_agg(DISTINCT d.company_id),ARRAY[]::uuid[])
  FROM (SELECT DISTINCT company_id FROM workspace_org_private.company_departments) d
  WHERE auth.uid() IS NOT NULL AND project_budget_live.master_finance_access(d.company_id)
$$;
REVOKE ALL ON FUNCTION project_budget_live.recycle_bin_companies() FROM PUBLIC,anon,authenticated;

-- Reuse the existing company-scoped Budget Finance approval permission, not a system-admin flag.
CREATE FUNCTION project_budget_live.require_recycle_finance(p_company uuid) RETURNS void
LANGUAGE plpgsql STABLE SET search_path='' AS $$
BEGIN
  IF auth.uid() IS NULL OR p_company IS NULL OR NOT coalesce(project_budget_live.master_finance_access(p_company),false) THEN
    RAISE EXCEPTION 'Budget Finance Manager permission required' USING ERRCODE='42501';
  END IF;
END $$;
REVOKE ALL ON FUNCTION project_budget_live.require_recycle_finance(uuid) FROM PUBLIC,anon,authenticated;

-- The existing pricing workflow locks the exact approved budget FOR SHARE before posting
-- its reference. Holding FOR UPDATE on the budget prevents a concurrent approval from
-- creating a dangling budget link. Do not delete or change anyone else's financial data.
CREATE FUNCTION public.project_budget_move_to_recycle_bin(p_id uuid,p_version integer) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE b project_budget_live.budgets%ROWTYPE;
BEGIN
  PERFORM budget_v2.require_operations_identity();
  PERFORM project_budget_live.workflow_actor_session();
  SELECT * INTO b FROM project_budget_live.budgets WHERE id=p_id AND project_budget_live.master_finance_access(workflow_company_id) FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Budget not available or Finance Manager permission required' USING ERRCODE='42501'; END IF;
  PERFORM project_budget_live.require_recycle_finance(b.workflow_company_id);
  IF b.version IS DISTINCT FROM p_version THEN RAISE EXCEPTION 'Budget changed; refresh before deleting' USING ERRCODE='40001'; END IF;
  IF EXISTS(SELECT 1 FROM budget_v2.pricing_comparisons WHERE budget_control_id=b.id) THEN
    RAISE EXCEPTION 'This budget is linked to Supplier Pricing. Resolve the independent pricing reference before deletion.' USING ERRCODE='23503';
  END IF;
  INSERT INTO project_budget_live.budget_recycle_bin(budget_id,company_id,deleted_by,budget_snapshot,detail_keys_snapshot,events_snapshot,behalf_snapshot)
  VALUES(b.id,b.workflow_company_id,auth.uid(),to_jsonb(b),
    (SELECT coalesce(jsonb_agg(to_jsonb(k) ORDER BY k.key),'[]'::jsonb) FROM project_budget_live.detail_keys k WHERE k.budget_id=b.id),
    (SELECT coalesce(jsonb_agg(to_jsonb(e) ORDER BY e.id),'[]'::jsonb) FROM project_budget_live.events e WHERE e.budget_id=b.id),
    (SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY x.event_id),'[]'::jsonb) FROM project_budget_live.on_behalf_events x JOIN project_budget_live.events e ON e.id=x.event_id WHERE e.budget_id=b.id));
  DELETE FROM project_budget_live.on_behalf_events x USING project_budget_live.events e WHERE e.budget_id=b.id AND e.id=x.event_id;
  DELETE FROM project_budget_live.events WHERE budget_id=b.id;
  DELETE FROM project_budget_live.detail_keys WHERE budget_id=b.id;
  -- The report projection state, its seven dependent fact tables and legacy department
  -- rows are FK cascades. They are derived from the budget, not independent transactions.
  DELETE FROM project_budget_live.budgets WHERE id=b.id;
  RETURN jsonb_build_object('id',b.id,'moved',true);
END $$;
REVOKE ALL ON FUNCTION public.project_budget_move_to_recycle_bin(uuid,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.project_budget_move_to_recycle_bin(uuid,integer) TO authenticated;

CREATE FUNCTION public.project_budget_recycle_bin_page(p_after_at timestamptz DEFAULT NULL,p_after_id uuid DEFAULT NULL,p_limit integer DEFAULT 50) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE companies uuid[]; lim integer:=least(greatest(coalesce(p_limit,50),1),50);
BEGIN
  PERFORM budget_v2.require_operations_identity();
  PERFORM project_budget_live.workflow_actor_session();
  companies:=project_budget_live.recycle_bin_companies();
  IF cardinality(companies)=0 THEN RAISE EXCEPTION 'Budget Finance Manager permission required' USING ERRCODE='42501';END IF;
  IF (p_after_at IS NULL)<>(p_after_id IS NULL) THEN RAISE EXCEPTION 'Invalid recycle bin page cursor' USING ERRCODE='22023';END IF;
  RETURN (
    WITH hits AS (
      SELECT b.*,row_number() OVER(ORDER BY b.deleted_at DESC,b.budget_id DESC) rn
      FROM project_budget_live.budget_recycle_bin b WHERE b.company_id=ANY(companies)
        AND (p_after_at IS NULL OR (b.deleted_at,b.budget_id)<(p_after_at,p_after_id))
      ORDER BY b.deleted_at DESC,b.budget_id DESC LIMIT lim+1
    )
    SELECT jsonb_build_object('records',coalesce(jsonb_agg(
      jsonb_build_object('id',budget_id,'token',deletion_token,'deletedAt',deleted_at,'ref',budget_snapshot->>'temporary_ref',
        'budgetNumber',budget_snapshot#>>'{document,budgetNumber}','project',budget_snapshot#>>'{document,project}',
        'customer',budget_snapshot#>>'{document,customer}','company',budget_snapshot#>>'{document,companyName}',
        'department',budget_snapshot#>>'{document,department}','stage',budget_snapshot->>'stage')
      ORDER BY rn) FILTER(WHERE rn<=lim),'[]'::jsonb),
      'after',CASE WHEN count(*)>lim THEN jsonb_build_object('at',max(deleted_at) FILTER(WHERE rn=lim),'id',max(budget_id::text) FILTER(WHERE rn=lim)) ELSE NULL END)
    FROM hits
  );
END $$;
REVOKE ALL ON FUNCTION public.project_budget_recycle_bin_page(timestamptz,uuid,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.project_budget_recycle_bin_page(timestamptz,uuid,integer) TO authenticated;

CREATE FUNCTION public.project_budget_recycle_bin_action(p_id uuid,p_token uuid,p_action text,p_confirm_ref text DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE t project_budget_live.budget_recycle_bin%ROWTYPE;
        b project_budget_live.budgets%ROWTYPE;
        restored project_budget_live.budgets%ROWTYPE;
BEGIN
  PERFORM budget_v2.require_operations_identity();
  PERFORM project_budget_live.workflow_actor_session();
  SELECT * INTO t FROM project_budget_live.budget_recycle_bin WHERE budget_id=p_id AND project_budget_live.master_finance_access(company_id) FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Budget not available in recycle bin' USING ERRCODE='42501';END IF;
  PERFORM project_budget_live.require_recycle_finance(t.company_id);
  IF t.deletion_token IS DISTINCT FROM p_token THEN RAISE EXCEPTION 'Recycle bin entry changed; reload' USING ERRCODE='40001';END IF;
  IF p_action='purge' THEN
    IF p_confirm_ref IS DISTINCT FROM t.budget_snapshot->>'temporary_ref' THEN
      RAISE EXCEPTION 'Type the exact budget reference to permanently delete it' USING ERRCODE='22023';
    END IF;
    DELETE FROM project_budget_live.budget_recycle_bin WHERE budget_id=p_id;
    RETURN jsonb_build_object('id',p_id,'purged',true);
  ELSIF p_action='restore' THEN
    b:=jsonb_populate_record(NULL::project_budget_live.budgets,t.budget_snapshot);
    -- A new budget may have been created against this order while the original was in the bin.
    -- Avoid conflicting approved or ambiguous pricing bases; keep the bin entry on failure.
    LOCK TABLE project_budget_live.budgets IN SHARE ROW EXCLUSIVE MODE;
    IF b.reference_order_id IS NOT NULL AND EXISTS(
      SELECT 1 FROM project_budget_live.budgets a
      WHERE a.workflow_company_id=b.workflow_company_id AND a.workflow_owner_department_id=b.workflow_owner_department_id
        AND a.reference_order_id=b.reference_order_id AND a.stage<>'archived'
        AND (a.stage='approved')=(b.stage='approved')
    ) THEN RAISE EXCEPTION 'A conflicting budget now exists for this client order and department; the original remains in Recycle Bin' USING ERRCODE='23505'; END IF;
    -- Restore the original identity, complete document, workflow/approval actors, and
    -- original event history. Increment the version so stale editors cannot overwrite.
    b.version:=b.version+1;
    b.updated_at:=clock_timestamp();
    INSERT INTO project_budget_live.budgets SELECT (b).* RETURNING * INTO restored;
    IF to_jsonb(restored) IS DISTINCT FROM to_jsonb(b) THEN
      RAISE EXCEPTION 'Current budget validation would change the archived record; restore cancelled' USING ERRCODE='23514';
    END IF;
    INSERT INTO project_budget_live.detail_keys SELECT * FROM jsonb_populate_recordset(NULL::project_budget_live.detail_keys,t.detail_keys_snapshot);
    INSERT INTO project_budget_live.events OVERRIDING SYSTEM VALUE SELECT * FROM jsonb_populate_recordset(NULL::project_budget_live.events,t.events_snapshot);
    INSERT INTO project_budget_live.on_behalf_events SELECT * FROM jsonb_populate_recordset(NULL::project_budget_live.on_behalf_events,t.behalf_snapshot);
    -- INSERT fires the existing projection trigger. Keep all historical events intact.
    INSERT INTO project_budget_live.events(budget_id,version,action,actor,snapshot)
      VALUES(p_id,b.version,'restore',auth.uid(),restored.document);
    DELETE FROM project_budget_live.budget_recycle_bin WHERE budget_id=p_id;
    RETURN jsonb_build_object('id',p_id,'restored',true,'version',restored.version);
  END IF;
  RAISE EXCEPTION 'Invalid recycle bin action' USING ERRCODE='22023';
END $$;
REVOKE ALL ON FUNCTION public.project_budget_recycle_bin_action(uuid,uuid,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.project_budget_recycle_bin_action(uuid,uuid,text,text) TO authenticated;

-- Extend existing catalog response with company-scoped capabilities.
CREATE OR REPLACE FUNCTION public.project_budget_catalog() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
BEGIN
  PERFORM budget_v2.require_operations_identity();
  RETURN workspace_operations_impl.project_budget_catalog() ||
    jsonb_build_object('budget_recycle_companies',to_jsonb(project_budget_live.recycle_bin_companies()));
END $$;
-- Retire the previous system-admin Archive action. Do not let a version-zero
-- save resurrect a budget while its original is in the bin.
CREATE OR REPLACE FUNCTION public.project_budget_action(p_id uuid,p_version integer,p_action text,p_payload jsonb DEFAULT NULL::jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
  PERFORM budget_v2.require_operations_identity();
  IF p_action='archive' THEN RAISE EXCEPTION 'Use the Finance Manager recycle bin' USING ERRCODE='42501'; END IF;
  IF EXISTS(SELECT 1 FROM project_budget_live.budget_recycle_bin WHERE budget_id=p_id) THEN
    RAISE EXCEPTION 'Budget is not available' USING ERRCODE='42501';
  END IF;
  RETURN workspace_operations_impl.project_budget_action($1,$2,$3,$4);
END $$;
