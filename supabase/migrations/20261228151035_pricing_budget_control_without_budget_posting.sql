-- Pricing-side control only. No budget rows, projections, or actual costs are written.
BEGIN;
ALTER TABLE budget_v2.pricing_comparisons ADD COLUMN budget_cost_key text;
ALTER TABLE budget_v2.pricing_comparisons ADD COLUMN budget_control_id uuid;
ALTER TABLE budget_v2.pricing_comparisons ADD CONSTRAINT pricing_budget_control_choice_ck CHECK (budget_control_id IS NULL OR budget_cost_key IS NOT NULL);
CREATE INDEX pricing_budget_control_scope_idx ON budget_v2.pricing_comparisons(target_order_id,department_id,budget_cost_key) WHERE budget_cost_key IS NOT NULL;
CREATE INDEX pricing_budget_control_budget_idx ON project_budget_live.budgets(workflow_company_id,workflow_owner_department_id,reference_order_id,stage) WHERE reference_order_id IS NOT NULL AND stage <> 'archived';
CREATE SCHEMA pricing_budget_control_private;
REVOKE ALL ON SCHEMA pricing_budget_control_private FROM PUBLIC, anon, authenticated;

-- An exact canonical client order, company and budget owner department are mandatory.
-- Approved overrides indicative; multiple qualifying budgets are an exception, not a guessed sum.
CREATE FUNCTION pricing_budget_control_private.basis(p_order bigint,p_department bigint)
RETURNS TABLE(state text,budget_id uuid,version integer,company_id uuid) LANGUAGE sql STABLE SET search_path='' AS $$
WITH scope AS (
 SELECT workspace_org_private.pricing_company_for_record(o.project_id,p_department) company
 FROM budget_v2.orders o WHERE o.id=p_order AND (o.primary_department_id=p_department OR EXISTS(SELECT 1 FROM budget_v2.order_departments od WHERE od.order_id=o.id AND od.department_id=p_department))
), matching AS (
 SELECT b.id,b.version,b.stage,b.workflow_company_id company FROM project_budget_live.budgets b JOIN scope s ON s.company=b.workflow_company_id
 WHERE b.workflow_owner_department_id=p_department AND b.reference_order_id=p_order AND b.stage<>'archived'
), priority AS (SELECT *,CASE WHEN stage='approved' THEN 0 ELSE 1 END priority FROM matching), selected AS (SELECT * FROM priority WHERE priority=(SELECT min(priority) FROM priority)), summary AS (SELECT count(*) n FROM selected)
SELECT CASE WHEN s.company IS NULL THEN 'invalid_scope' WHEN summary.n=0 THEN 'no_budget' WHEN summary.n>1 THEN 'ambiguous_budget' WHEN b.stage='approved' THEN 'approved' ELSE 'indicative' END,
 CASE WHEN summary.n=1 THEN b.id END, CASE WHEN summary.n=1 THEN b.version END,s.company
FROM (SELECT (SELECT company FROM scope) company) s CROSS JOIN summary LEFT JOIN selected b ON summary.n=1;
$$;
-- Only selected/used cost elements; no overhead reserves, financing or sales. Assets use explicit planned acquisition cost, never depreciation.
CREATE FUNCTION pricing_budget_control_private.categories(p_budget uuid,p_version integer,p_department bigint)
RETURNS TABLE(category_key text,label text,limit_sar numeric) LANGUAGE sql STABLE SET search_path='' AS $$
WITH b AS (SELECT * FROM project_budget_live.budgets WHERE id=p_budget AND version=p_version AND workflow_owner_department_id=p_department),
 cat AS (SELECT x.category_key,x.label,x.rank FROM b CROSS JOIN LATERAL jsonb_to_recordset(project_budget_live.company_cost_categories(b.workflow_company_id)) x(category_key text,label text,enabled boolean,rank integer) WHERE x.enabled),
 used AS (SELECT c.category_key,c.label,c.rank FROM cat c CROSS JOIN b WHERE c.category_key NOT IN ('admin','reserve','finance','billing') AND (coalesce(b.document->'selectedCostCategories','[]'::jsonb) ? c.category_key OR EXISTS(SELECT 1 FROM project_budget_live.report_static_monthly m WHERE m.budget_id=b.id AND m.lane='plan' AND m.category=c.category_key))),
 sums AS (SELECT m.category,sum(m.cents)/100 amount FROM b JOIN budget_v2.departments d ON d.id=p_department JOIN project_budget_live.report_static_monthly m ON m.budget_id=b.id AND m.lane='plan' AND project_budget_live.report_norm(m.department)=project_budget_live.report_norm(d.name) GROUP BY m.category),
 assets AS (SELECT coalesce(sum(round(project_budget_live.num(r->>'qty')*project_budget_live.num(r->>'rate'),2)),0) amount FROM b CROSS JOIN LATERAL jsonb_array_elements(coalesce(b.document->'constructionPurchases','[]')) r)
SELECT u.category_key,CASE WHEN u.category_key='assets' THEN u.label||' (new purchases only)' ELSE u.label END,
 CASE WHEN u.category_key='assets' THEN assets.amount ELSE coalesce(s.amount,0) END FROM used u LEFT JOIN sums s ON s.category=u.category_key CROSS JOIN assets ORDER BY u.rank,u.label;
$$;
-- A current budget projection is mandatory; never present missing/stale amounts as a zero limit.
CREATE FUNCTION pricing_budget_control_private.projection_current(p_budget uuid,p_version integer) RETURNS boolean LANGUAGE sql STABLE SET search_path='' AS $$
 SELECT EXISTS(SELECT 1 FROM project_budget_live.budgets b JOIN project_budget_live.report_projection_state s ON s.budget_id=b.id AND s.version=b.version WHERE b.id=p_budget AND b.version=p_version AND coalesce(upper(b.document->>'currency'),'SAR')='SAR' AND s.catalog_keys IS NOT DISTINCT FROM project_budget_live.report_filter_used_keys(project_budget_live.report_catalog_keys(b.workflow_company_id),s.catalog_keys));
$$;
-- Price-only commitments are computed from selected offers in the finance-approved/issued states.
-- One item = one commitment; award table is used only for old, comparison-level workflow, never in addition to line workflow.
CREATE FUNCTION pricing_budget_control_private.committed(p_order bigint,p_department bigint,p_key text,p_exclude bigint DEFAULT NULL)
RETURNS numeric LANGUAGE sql STABLE SET search_path='' AS $$
 WITH active AS (SELECT c.id,c.status FROM budget_v2.pricing_comparisons c WHERE c.target_order_id=p_order AND c.department_id=p_department AND c.budget_cost_key=p_key AND c.budget_control_id IS NOT NULL AND (p_exclude IS NULL OR c.id<>p_exclude)),
 chosen AS (
 SELECT a.id comparison_id,r.item_id,r.selected_offer_id offer_id FROM active a JOIN budget_v2.pricing_line_routes r ON r.comparison_id=a.id WHERE r.stage IN('issue','completed') AND r.selected_offer_id IS NOT NULL
 UNION ALL SELECT a.id,wa.item_id,wa.offer_id FROM active a JOIN budget_v2.pricing_awards wa ON wa.comparison_id=a.id WHERE a.status='approved' AND NOT EXISTS(SELECT 1 FROM budget_v2.pricing_line_routes rr WHERE rr.comparison_id=a.id)
 ), vals AS (SELECT a.id,q.offer_id,q.issued_total FROM active a CROSS JOIN LATERAL budget_v2.pricing_quote_values(a.id) q)
 SELECT coalesce(sum(v.issued_total),0) FROM chosen c JOIN vals v ON v.id=c.comparison_id AND v.offer_id=c.offer_id;
$$;
-- Hide supplier identities, expose only authorized category aggregates. A full-quote-only discount is not applied to a mixed award.
CREATE FUNCTION pricing_budget_control_private.lowest(p_comparison bigint) RETURNS numeric LANGUAGE sql STABLE SET search_path='' AS $$
 WITH items AS (SELECT i.id,CASE WHEN r.stage IN ('issue','completed') THEN r.selected_offer_id END fixed_offer FROM budget_v2.pricing_items i LEFT JOIN budget_v2.pricing_line_routes r ON r.item_id=i.id WHERE i.comparison_id=p_comparison AND coalesce(r.stage,'draft')<>'cancelled'),
 eligible AS (SELECT q.*,o.alternative_key,o.alternative_description,i0.quantity,o.quote_basis_qty, (q.mode='full_quote_only' AND q.has_quote_discount) full_discount FROM budget_v2.pricing_quote_values(p_comparison) q JOIN items i ON i.id=q.item_id JOIN budget_v2.pricing_offers o ON o.id=q.offer_id JOIN budget_v2.pricing_items i0 ON i0.id=q.item_id WHERE (i.fixed_offer=q.offer_id OR (i.fixed_offer IS NULL AND coalesce(budget_v2.pricing_confirmed_variant(i.id),'original')=coalesce(budget_v2.pricing_technical_variant_key(o.alternative_key,o.alternative_description),'original')))),
 per_item AS (SELECT item_id,min(CASE WHEN full_discount THEN base_total ELSE issued_total END) amount FROM eligible GROUP BY item_id),
 mixed AS (SELECT sum(amount) amount FROM per_item HAVING count(*)=(SELECT count(*) FROM items) AND count(*)>0),
 complete AS (SELECT sum(base_total-quote_discount) amount FROM eligible WHERE full_discount AND alternative_key IS NULL AND alternative_description IS NULL AND quantity=coalesce(quote_basis_qty,quantity) GROUP BY supplier_id HAVING count(DISTINCT item_id)=(SELECT count(*) FROM items) AND count(*)=(SELECT count(*) FROM items) AND count(*)>0)
 SELECT min(amount) FROM (SELECT amount FROM mixed UNION ALL SELECT amount FROM complete) options;
$$;
-- Internal readers are invoked only after existing workflow-scope validation.
CREATE FUNCTION pricing_budget_control_private.context(p_order bigint,p_department bigint,p_comparison bigint DEFAULT NULL) RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path='' AS $$
DECLARE b record;c budget_v2.pricing_comparisons%rowtype; cats jsonb:='[]'; selected text; lowest numeric;
BEGIN
 SELECT * INTO b FROM pricing_budget_control_private.basis(p_order,p_department);
 IF p_comparison IS NOT NULL THEN SELECT * INTO c FROM budget_v2.pricing_comparisons WHERE id=p_comparison; selected:=c.budget_cost_key; lowest:=pricing_budget_control_private.lowest(p_comparison); END IF;
 IF b.budget_id IS NOT NULL THEN
  IF NOT pricing_budget_control_private.projection_current(b.budget_id,b.version) THEN b.state:='stale_budget';
  ELSE SELECT coalesce(jsonb_agg(jsonb_build_object('key',k.category_key,'label',k.label,'limit',k.limit_sar,'committed',v.amount,'available',k.limit_sar-v.amount,'current_committed',pricing_budget_control_private.committed(p_order,p_department,k.category_key,NULL)-v.amount)),'[]'::jsonb) INTO cats
    FROM pricing_budget_control_private.categories(b.budget_id,b.version,p_department) k CROSS JOIN LATERAL (SELECT pricing_budget_control_private.committed(p_order,p_department,k.category_key,p_comparison) amount) v;
  END IF;
 END IF;
 RETURN jsonb_build_object('state',b.state,'categories',cats,'selected_key',selected,'lowest',lowest);
END $$;
CREATE FUNCTION public.budget_v2_pricing_budget_context(p_order_id bigint DEFAULT NULL,p_department_id bigint DEFAULT NULL,p_comparison_id bigint DEFAULT NULL) RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE c budget_v2.pricing_comparisons%rowtype;o budget_v2.orders%rowtype;b record; actor uuid:=auth.uid();
BEGIN
 PERFORM budget_v2.require_operations_identity();
 IF actor IS NULL THEN RAISE EXCEPTION 'Pricing access required' USING ERRCODE='42501'; END IF;
 IF p_comparison_id IS NOT NULL THEN
  SELECT * INTO STRICT c FROM budget_v2.pricing_comparisons WHERE id=p_comparison_id;
  IF NOT EXISTS(SELECT 1 FROM budget_v2.pricing_line_routes r WHERE r.comparison_id=c.id AND r.stage IN('project','purchasing','finance','issue','creator') AND budget_v2.pricing_line_can_act(actor,r.item_id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor)) THEN
   PERFORM public.budget_v2_pricing_comparison_project_context(p_comparison_id);
  END IF;
  IF EXISTS(SELECT 1 FROM budget_v2.pricing_items i WHERE i.comparison_id=c.id AND i.target_department_id IS NOT NULL AND i.target_department_id<>c.department_id) THEN RAISE EXCEPTION 'Mixed department pricing requires separate budget allocations' USING ERRCODE='22023'; END IF;
  RETURN pricing_budget_control_private.context(c.target_order_id,c.department_id,c.id);
 END IF;
 SELECT * INTO o FROM budget_v2.orders WHERE id=p_order_id;
 SELECT * INTO b FROM pricing_budget_control_private.basis(p_order_id,p_department_id);
 IF NOT FOUND OR b.company_id IS NULL OR o.id IS NULL OR NOT coalesce(CASE WHEN workspace_org_private.pricing_uses_scoped_roles() THEN workspace_org_private.pricing_has_scoped_action(actor,b.company_id,p_department_id,'pricing','entry','add') OR workspace_org_private.pricing_has_scoped_action(actor,b.company_id,p_department_id,'pricing','entry','edit') OR workspace_org_private.finance_solo_allowed(b.company_id,actor) ELSE budget_v2.can_access_pricing_department(p_department_id,'add') OR budget_v2.can_access_pricing_department(p_department_id,'edit') END,false) THEN
  RAISE EXCEPTION 'Order and department pricing access required' USING ERRCODE='42501'; END IF;
 RETURN pricing_budget_control_private.context(p_order_id,p_department_id,NULL);
END $$;
REVOKE ALL ON FUNCTION public.budget_v2_pricing_budget_context(bigint,bigint,bigint) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.budget_v2_pricing_budget_context(bigint,bigint,bigint) TO authenticated;
-- The existing tender path retains authorization and validation. The selection is saved in pricing only, with no budget reference in a draft.
CREATE OR REPLACE FUNCTION public.budget_v2_pricing_save_tender(p_payload jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE result jsonb;c budget_v2.pricing_comparisons%rowtype;b record;choice text:=nullif(btrim(p_payload->>'budget_cost_key'),'');
BEGIN
 PERFORM budget_v2.require_operations_identity();
 result:=workspace_operations_impl.budget_v2_pricing_save_tender(p_payload);
 SELECT * INTO STRICT c FROM budget_v2.pricing_comparisons WHERE id=(result->>'id')::bigint FOR UPDATE;
 SELECT * INTO b FROM pricing_budget_control_private.basis(c.target_order_id,c.department_id);
 IF NOT (p_payload ? 'budget_cost_key') THEN choice:=c.budget_cost_key; END IF;
 IF b.budget_id IS NOT NULL AND pricing_budget_control_private.projection_current(b.budget_id,b.version) AND EXISTS(SELECT 1 FROM pricing_budget_control_private.categories(b.budget_id,b.version,c.department_id)) THEN
  IF choice IS NULL OR NOT EXISTS(SELECT 1 FROM pricing_budget_control_private.categories(b.budget_id,b.version,c.department_id) k WHERE k.category_key=choice) THEN RAISE EXCEPTION 'Select a cost element from this project budget' USING ERRCODE='22023'; END IF;
 ELSIF choice IS NOT NULL AND choice IS DISTINCT FROM c.budget_cost_key THEN RAISE EXCEPTION 'Budget cost element is unavailable; refresh the comparison' USING ERRCODE='22023'; END IF;
 UPDATE budget_v2.pricing_comparisons SET budget_cost_key=choice,budget_control_id=NULL WHERE id=c.id;
 RETURN result;
END $$;
-- Returned item revisions keep the comparison category. A legacy unclassified comparison may be assigned once by its authorized creator before financial approval.
CREATE FUNCTION public.budget_v2_pricing_budget_choose_returned(p_comparison_id bigint,p_key text) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE c budget_v2.pricing_comparisons%rowtype;b record;actor uuid:=auth.uid();
BEGIN
 PERFORM budget_v2.require_operations_identity();
 SELECT * INTO STRICT c FROM budget_v2.pricing_comparisons WHERE id=p_comparison_id FOR UPDATE;
 IF c.is_preliminary OR c.status<>'line_workflow' OR c.budget_control_id IS NOT NULL OR EXISTS(SELECT 1 FROM budget_v2.pricing_line_routes r WHERE r.comparison_id=c.id AND r.stage IN('finance','issue','completed')) OR NOT EXISTS(SELECT 1 FROM budget_v2.pricing_line_routes r WHERE r.comparison_id=c.id AND r.stage='creator' AND budget_v2.pricing_line_can_act(actor,r.item_id,'creator',c.project_id,c.department_id,c.created_by,r.finance_actor)) THEN RAISE EXCEPTION 'Budget classification can only change on an authorized returned comparison before financial approval' USING ERRCODE='42501';END IF;
 SELECT * INTO b FROM pricing_budget_control_private.basis(c.target_order_id,c.department_id);
 IF b.budget_id IS NULL OR NOT pricing_budget_control_private.projection_current(b.budget_id,b.version) OR NOT EXISTS(SELECT 1 FROM pricing_budget_control_private.categories(b.budget_id,b.version,c.department_id) k WHERE k.category_key=p_key) THEN RAISE EXCEPTION 'Select an available budget cost element';END IF;
 UPDATE budget_v2.pricing_comparisons SET budget_cost_key=p_key WHERE id=c.id;
 INSERT INTO budget_v2.pricing_audit_log(actor,entity_type,entity_id,action,details) VALUES(actor,'comparison',c.id,'budget_cost_element_selected',jsonb_build_object('category',p_key));
 RETURN pricing_budget_control_private.context(c.target_order_id,c.department_id,c.id);
END $$;
REVOKE ALL ON FUNCTION public.budget_v2_pricing_budget_choose_returned(bigint,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.budget_v2_pricing_budget_choose_returned(bigint,text) TO authenticated;
-- Approval and PO issuance are server-side gates, including legacy and Finance-on-behalf paths.
CREATE FUNCTION pricing_budget_control_private.require_approved(p_order bigint,p_department bigint,p_key text,p_comparison bigint) RETURNS uuid LANGUAGE plpgsql VOLATILE SET search_path='' AS $$
DECLARE b record;
BEGIN
 IF p_order IS NULL OR p_department IS NULL OR p_key IS NULL THEN RAISE EXCEPTION 'Select a cost element on an approved project budget before forwarding to Finance or issuing a PO.' USING ERRCODE='23514'; END IF;
 IF EXISTS(SELECT 1 FROM budget_v2.pricing_items i WHERE i.comparison_id=p_comparison AND i.target_department_id IS NOT NULL AND i.target_department_id<>p_department) THEN RAISE EXCEPTION 'Use separate pricing comparisons for each budget department' USING ERRCODE='23514'; END IF;
 -- Lock the canonical scope and budget until the transaction ends, and recheck after acquiring the locks.
 PERFORM pg_advisory_xact_lock(hashtextextended('pricing-budget:'||p_order::text||':'||p_department::text,0));
 SELECT * INTO b FROM pricing_budget_control_private.basis(p_order,p_department);
 IF b.state IS DISTINCT FROM 'approved' THEN RAISE EXCEPTION 'Budget not approved or ambiguous. Keep this comparison with the reviewer until an approved budget is available.' USING ERRCODE='23514'; END IF;
 PERFORM 1 FROM project_budget_live.budgets WHERE id=b.budget_id AND version=b.version AND stage='approved' FOR SHARE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Budget changed; refresh and retry' USING ERRCODE='40001'; END IF;
 IF NOT pricing_budget_control_private.projection_current(b.budget_id,b.version) OR NOT EXISTS(SELECT 1 FROM pricing_budget_control_private.categories(b.budget_id,b.version,p_department) k WHERE k.category_key=p_key) THEN RAISE EXCEPTION 'Approved budget cost element is unavailable. Refresh or return to creator.' USING ERRCODE='23514'; END IF;
 RETURN b.budget_id;
END $$;
CREATE FUNCTION pricing_budget_control_private.line_gate() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE c budget_v2.pricing_comparisons%rowtype; b uuid;
BEGIN
 IF NEW.stage NOT IN ('finance','issue','completed') OR (TG_OP='UPDATE' AND NEW.stage=OLD.stage) THEN RETURN NEW;END IF;
 SELECT * INTO STRICT c FROM budget_v2.pricing_comparisons WHERE id=NEW.comparison_id FOR UPDATE;
 b:=pricing_budget_control_private.require_approved(c.target_order_id,c.department_id,c.budget_cost_key,c.id);
 UPDATE budget_v2.pricing_comparisons SET budget_control_id=b WHERE id=c.id AND budget_control_id IS DISTINCT FROM b;
 RETURN NEW;
END $$;
CREATE TRIGGER pricing_budget_forward_gate BEFORE INSERT OR UPDATE OF stage ON budget_v2.pricing_line_routes FOR EACH ROW EXECUTE FUNCTION pricing_budget_control_private.line_gate();
CREATE FUNCTION pricing_budget_control_private.comparison_gate() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF NEW.budget_mapping_mode IS DISTINCT FROM OLD.budget_mapping_mode AND NEW.budget_mapping_mode IN ('estimated','actual') THEN RAISE EXCEPTION 'Pricing must not post amounts to the project budget. Use pricing-side budget control.' USING ERRCODE='23514';END IF;
 IF NEW.status IN ('pending_approval','approved') AND NEW.status IS DISTINCT FROM OLD.status THEN
  IF NEW.budget_mapping_mode IN ('estimated','actual') THEN RAISE EXCEPTION 'Pricing must not post amounts to the project budget' USING ERRCODE='23514';END IF;
  NEW.budget_control_id:=pricing_budget_control_private.require_approved(NEW.target_order_id,NEW.department_id,NEW.budget_cost_key,NEW.id);
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER pricing_budget_comparison_gate BEFORE UPDATE OF status,budget_mapping_mode ON budget_v2.pricing_comparisons FOR EACH ROW EXECUTE FUNCTION pricing_budget_control_private.comparison_gate();
CREATE FUNCTION pricing_budget_control_private.legacy_issue_gate() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE c budget_v2.pricing_comparisons%rowtype;
BEGIN
 IF NEW.issued_at IS NOT NULL AND OLD.issued_at IS NULL THEN SELECT * INTO STRICT c FROM budget_v2.pricing_comparisons WHERE id=NEW.comparison_id FOR UPDATE;
  PERFORM pricing_budget_control_private.require_approved(c.target_order_id,c.department_id,c.budget_cost_key,c.id);
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER pricing_budget_legacy_issue_gate BEFORE UPDATE OF issued_at ON budget_v2.pricing_review_rounds FOR EACH ROW EXECUTE FUNCTION pricing_budget_control_private.legacy_issue_gate();
CREATE FUNCTION pricing_budget_control_private.preliminary_gate() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN IF NEW.state='budget_reference' AND (TG_OP='INSERT' OR OLD.state IS DISTINCT FROM NEW.state) THEN RAISE EXCEPTION 'Link preliminary pricing to its client purchase order and select a current budget cost element. No legacy budget reference is saved.' USING ERRCODE='23514'; END IF;RETURN NEW;END $$;
CREATE TRIGGER pricing_budget_preliminary_gate BEFORE INSERT OR UPDATE OF state ON budget_v2.pricing_preliminary_reviews FOR EACH ROW EXECUTE FUNCTION pricing_budget_control_private.preliminary_gate();
-- Store the approval-time budget snapshot in the existing pricing audit event, not in the budget.
CREATE FUNCTION pricing_budget_control_private.finance_audit() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE c budget_v2.pricing_comparisons%rowtype;b record;lim numeric;total numeric;excess numeric;
BEGIN
 IF NEW.action<>'accept' OR NEW.from_stage IS DISTINCT FROM 'finance' OR NEW.to_stage IS DISTINCT FROM 'issue' THEN RETURN NEW;END IF;
 SELECT pc.* INTO STRICT c FROM budget_v2.pricing_comparisons pc JOIN budget_v2.pricing_line_routes r ON r.comparison_id=pc.id WHERE r.item_id=NEW.item_id;
 SELECT * INTO b FROM pricing_budget_control_private.basis(c.target_order_id,c.department_id);
 SELECT k.limit_sar INTO STRICT lim FROM pricing_budget_control_private.categories(b.budget_id,b.version,c.department_id) k WHERE k.category_key=c.budget_cost_key;
 total:=pricing_budget_control_private.committed(c.target_order_id,c.department_id,c.budget_cost_key,NULL);
 excess:=greatest(0,total-lim);
 IF excess>0 AND (nullif(btrim(coalesce(NEW.comment,'')),'') IS NULL OR btrim(NEW.comment)='System suggestion accepted: lowest eligible net unit price.') THEN RAISE EXCEPTION 'Budget exceeded. Enter the Finance Manager approval reason; the over-budget purchase can still be approved.' USING ERRCODE='23514'; END IF;
 NEW.event_data:=coalesce(NEW.event_data,'{}')||jsonb_build_object('budget_control',jsonb_build_object('budget_id',b.budget_id,'budget_version',b.version,'category',c.budget_cost_key,'limit_sar',lim,'committed_sar',total,'excess_sar',excess));
 RETURN NEW;
END $$;
CREATE TRIGGER pricing_budget_finance_audit BEFORE INSERT ON budget_v2.pricing_line_route_events FOR EACH ROW EXECUTE FUNCTION pricing_budget_control_private.finance_audit();
CREATE FUNCTION pricing_budget_control_private.legacy_finance_audit() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE c budget_v2.pricing_comparisons%rowtype;b record;lim numeric;total numeric;excess numeric;
BEGIN
 IF NEW.entity_type<>'comparison' OR NEW.action NOT IN('approved','final_approved') THEN RETURN NEW;END IF;
 SELECT * INTO c FROM budget_v2.pricing_comparisons WHERE id=NEW.entity_id;
 IF c.status IS DISTINCT FROM 'approved' OR c.budget_control_id IS NULL OR EXISTS(SELECT 1 FROM budget_v2.pricing_line_routes r WHERE r.comparison_id=c.id) THEN RETURN NEW;END IF;
 SELECT * INTO b FROM pricing_budget_control_private.basis(c.target_order_id,c.department_id);
 SELECT k.limit_sar INTO STRICT lim FROM pricing_budget_control_private.categories(b.budget_id,b.version,c.department_id) k WHERE k.category_key=c.budget_cost_key;
 total:=pricing_budget_control_private.committed(c.target_order_id,c.department_id,c.budget_cost_key,NULL);excess:=greatest(0,total-lim);
 IF excess>0 AND nullif(btrim(coalesce(NEW.details->>'reason','')),'') IS NULL THEN RAISE EXCEPTION 'Budget exceeded. Enter the Finance Manager approval reason.' USING ERRCODE='23514';END IF;
 NEW.details:=coalesce(NEW.details,'{}')||jsonb_build_object('budget_control',jsonb_build_object('budget_id',b.budget_id,'version',b.version,'category',c.budget_cost_key,'limit_sar',lim,'committed_sar',total,'excess_sar',excess));RETURN NEW;
END $$;
CREATE TRIGGER pricing_budget_legacy_finance_audit BEFORE INSERT ON budget_v2.pricing_audit_log FOR EACH ROW EXECUTE FUNCTION pricing_budget_control_private.legacy_finance_audit();
-- Preserve the existing legacy Finance decision reason when its line-review wrapper calls the award RPC.
DO $migration$ DECLARE f text; updated text; BEGIN
 SELECT pg_get_functiondef('workspace_operations_impl.budget_v2_pricing_line_finance_submit(bigint,timestamptz,jsonb,jsonb,text,text)'::regprocedure) INTO f;
 updated:=replace(f,'public.budget_v2_pricing_finance_decide(c.id,true,null,p_mapping_mode,p_awards)','public.budget_v2_pricing_finance_decide(c.id,true,note,p_mapping_mode,p_awards)');
 IF updated=f THEN RAISE EXCEPTION 'Legacy finance workflow definition changed; review migration'; END IF;EXECUTE updated;
END $migration$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA pricing_budget_control_private FROM PUBLIC,anon,authenticated;
COMMIT;
