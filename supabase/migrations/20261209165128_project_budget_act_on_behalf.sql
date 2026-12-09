-- Explicit, audited use of existing authority on an existing Project Budget.
-- Queue-based review/approval has no named assignee; retain the exact task role.
CREATE TABLE project_budget_live.on_behalf_events (
 event_id bigint PRIMARY KEY REFERENCES project_budget_live.events(id) ON DELETE RESTRICT,
 prior_stage text NOT NULL CHECK (prior_stage IN ('draft','submitted','reviewed','approved')),
 original_role text NOT NULL CHECK (original_role IN ('budget_data_entry','budget_actuals_entry','budget_reviewer','budget_final_approver')),
 original_owner uuid,
 reason text NOT NULL CHECK (char_length(reason) BETWEEN 1 AND 500 AND reason ~ '[^[:space:]]')
);
ALTER TABLE project_budget_live.on_behalf_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON project_budget_live.on_behalf_events FROM PUBLIC, anon, authenticated;

CREATE FUNCTION public.project_budget_act_on_behalf(
 p_id uuid, p_version integer, p_action text, p_reason text, p_payload jsonb DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE
 acting_user uuid:=auth.uid();
 b project_budget_live.budgets;
 task_role text;
 owner_id uuid;
 result jsonb;
 normalized_reason text:=regexp_replace(p_reason,'^[[:space:]]+|[[:space:]]+$','','g');
 existing_event_id bigint;
BEGIN
 PERFORM project_budget_live.require_member();
 IF acting_user IS NULL OR NOT EXISTS (
  SELECT 1 FROM budget_v2.members m
  WHERE m.user_id=acting_user AND m.active AND m.removed_at IS NULL AND (m.finance_admin OR m.system_admin)
 ) THEN
  RAISE EXCEPTION 'Act on Behalf requires an active Finance Manager or System Administrator' USING ERRCODE='42501';
 END IF;
 IF normalized_reason IS NULL OR char_length(normalized_reason) NOT BETWEEN 1 AND 500 THEN
  RAISE EXCEPTION 'Enter a reason of up to 500 characters' USING ERRCODE='22023';
 END IF;
 IF p_action IS NULL OR p_action NOT IN ('save','submit','review','approve','return')
    OR (p_action IS DISTINCT FROM 'save' AND p_payload IS NOT NULL) THEN
  RAISE EXCEPTION 'This action is not supported on behalf of another role' USING ERRCODE='22023';
 END IF;
 SELECT * INTO b FROM project_budget_live.budgets x WHERE x.id=p_id FOR UPDATE;
 IF NOT FOUND OR b.stage='archived'
    OR NOT project_budget_live.all_allowed(project_budget_live.effective(b.department_ids,b.source_order_id),'view') THEN
  RAISE EXCEPTION 'Budget is not available' USING ERRCODE='42501';
 END IF;
 IF b.version IS DISTINCT FROM p_version THEN
  RAISE EXCEPTION 'This budget changed in another session. Reload before acting.' USING ERRCODE='40001';
 END IF;
 task_role:=CASE
  WHEN p_action IN ('save','submit') AND b.stage='draft' THEN 'budget_data_entry'
  WHEN p_action='save' AND b.stage IN ('submitted','reviewed','approved') THEN 'budget_actuals_entry'
  WHEN p_action IN ('review','return') AND b.stage='submitted' THEN 'budget_reviewer'
  WHEN p_action IN ('approve','return') AND b.stage='reviewed' THEN 'budget_final_approver'
 END;
 IF task_role IS NULL THEN
  RAISE EXCEPTION 'This action is not available at the current budget stage' USING ERRCODE='42501';
 END IF;
 -- Original author is known for a draft. Otherwise there is a shared role queue
 -- rather than a specific person. Do not label a prior reviewer as an assignee.
 owner_id:=CASE WHEN task_role='budget_data_entry' THEN b.created_by END;
 -- Normal action enforces existing department, payload, stage, plan-lock and
 -- actor separation rules; it runs using the real signed-in user, not an alias.
 result:=public.project_budget_action(p_id,p_version,p_action,p_payload);
 SELECT e.id INTO STRICT existing_event_id FROM project_budget_live.events e
 WHERE e.budget_id=p_id AND e.version=(result->>'version')::int
   AND e.action=p_action AND e.actor=acting_user;
 INSERT INTO project_budget_live.on_behalf_events(event_id,prior_stage,original_role,original_owner,reason)
 VALUES(existing_event_id,b.stage,task_role,owner_id,normalized_reason);
 RETURN result;
END
$$;
REVOKE ALL ON FUNCTION public.project_budget_act_on_behalf(uuid,integer,text,text,jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.project_budget_act_on_behalf(uuid,integer,text,text,jsonb) TO authenticated;

CREATE FUNCTION public.project_budget_on_behalf_history(p_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE b project_budget_live.budgets;
BEGIN
 PERFORM project_budget_live.require_member();
 IF NOT EXISTS (
  SELECT 1 FROM budget_v2.members m
  WHERE m.user_id=auth.uid() AND m.active AND m.removed_at IS NULL AND (m.finance_admin OR m.system_admin)
 ) THEN
  RAISE EXCEPTION 'Act on Behalf history requires a Finance Manager or System Administrator' USING ERRCODE='42501';
 END IF;
 SELECT * INTO b FROM project_budget_live.budgets x WHERE x.id=p_id;
 IF NOT FOUND OR b.stage='archived'
    OR NOT project_budget_live.all_allowed(project_budget_live.effective(b.department_ids,b.source_order_id),'view') THEN
  RAISE EXCEPTION 'Budget is not available' USING ERRCODE='42501';
 END IF;
 RETURN COALESCE((
  SELECT jsonb_agg(to_jsonb(history) ORDER BY history.version DESC)
  FROM (
   SELECT e.version,e.action,e.actor,e.at,t.prior_stage,t.original_role,t.original_owner,t.reason,
          nullif(btrim(performer.display_name),'') AS actor_name,
          nullif(btrim(author.display_name),'') AS owner_name
   FROM project_budget_live.events e JOIN project_budget_live.on_behalf_events t ON t.event_id=e.id
   LEFT JOIN budget_v2.members performer ON performer.user_id=e.actor
   LEFT JOIN budget_v2.members author ON author.user_id=t.original_owner
   WHERE e.budget_id=p_id ORDER BY e.version DESC LIMIT 20
  ) history
 ),'[]'::jsonb);
END
$$;
REVOKE ALL ON FUNCTION public.project_budget_on_behalf_history(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.project_budget_on_behalf_history(uuid) TO authenticated;
