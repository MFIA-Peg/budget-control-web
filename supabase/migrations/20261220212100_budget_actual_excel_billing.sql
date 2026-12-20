-- Atomic import of cost and actual billing groups, using both existing permissions.
DO $migration$
DECLARE definition text:=pg_get_functiondef('workspace_operations_impl.project_budget_action(uuid,integer,text,jsonb)'::regprocedure);
        needle text:=$needle$ IF p_action='save_actual_costs' THEN$needle$;
        replacement text:=$replace$ IF p_action='save_actual_excel' THEN
  IF NOT has_record OR rights->'mayEnterActualCosts' IS DISTINCT FROM 'true'::jsonb OR rights->'mayEditOtherActuals' IS DISTINCT FROM 'true'::jsonb THEN
   RAISE EXCEPTION 'Both actual cost and billing entry permissions are required for combined Excel import' USING ERRCODE='42501';
  END IF;
  IF jsonb_typeof(p_payload) IS DISTINCT FROM 'object' OR jsonb_typeof(p_payload->'costs') IS DISTINCT FROM 'object' OR jsonb_typeof(p_payload->'billing') IS DISTINCT FROM 'array'
     OR p_payload-'costs'-'billing'<>'{}'::jsonb OR octet_length(p_payload::text)>1500000 THEN
   RAISE EXCEPTION 'Combined Excel import accepts cost groups and billing entries only' USING ERRCODE='22023';
  END IF;
  doc:=project_budget_live.patch_actuals_only(old.document,p_payload->'costs');
  doc:=jsonb_set(doc,'{data,actual,billing}',p_payload->'billing',true);
  ids:=project_budget_live.validate_document(doc,project_budget_live.shared_depts(old.source_order_id));
  IF NOT (ids <@ current_ids AND current_ids <@ ids) THEN RAISE EXCEPTION 'Actual Excel import cannot change the budget department scope' USING ERRCODE='42501'; END IF;
  PERFORM project_budget_live.replace_keys(p_id,doc);
  UPDATE project_budget_live.budgets SET document=doc,version=version+1,updated_at=clock_timestamp() WHERE id=p_id RETURNING * INTO saved;
 ELSIF p_action='save_actual_costs' THEN$replace$;
BEGIN
 IF position('save_actual_excel' in definition)>0 OR (length(definition)-length(replace(definition,needle,'')))<>length(needle) THEN
   RAISE EXCEPTION 'Expected actual-cost action not found exactly once; no change made';
 END IF;
 EXECUTE replace(definition,needle,replacement);
END $migration$;
