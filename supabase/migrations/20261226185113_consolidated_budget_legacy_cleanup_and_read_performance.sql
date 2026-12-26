BEGIN;
-- All legacy-only data is backed up out of the repository. Reject a changed snapshot.
LOCK TABLE "budget_control"."actual_costs", "budget_control"."cost_categories", "budget_control"."customer_orders", "budget_control"."customers", "budget_control"."departments", "budget_control"."monthly_budget", "budget_control"."monthly_project_plan", "budget_control"."monthly_project_progress", "budget_control"."project_financial_transactions", "budget_control"."projects", "budget_control"."remaining_forecast", "budget_control"."supplier_order_lines", "budget_control"."supplier_orders", "budget_control"."suppliers", "budget_dashboard_private"."project_center", "training_demo"."batch" IN ACCESS EXCLUSIVE MODE;
DO $verify$ BEGIN
 IF (SELECT md5(coalesce(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t)::text),'[]'::jsonb)::text) FROM "budget_control"."actual_costs" t) IS DISTINCT FROM 'd751713988987e9331980363e24189ce' THEN RAISE EXCEPTION 'Legacy snapshot changed: budget_control.actual_costs'; END IF;
 IF (SELECT md5(coalesce(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t)::text),'[]'::jsonb)::text) FROM "budget_control"."cost_categories" t) IS DISTINCT FROM '20f0f5bbc94e769afb97d944607653c3' THEN RAISE EXCEPTION 'Legacy snapshot changed: budget_control.cost_categories'; END IF;
 IF (SELECT md5(coalesce(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t)::text),'[]'::jsonb)::text) FROM "budget_control"."customer_orders" t) IS DISTINCT FROM 'd751713988987e9331980363e24189ce' THEN RAISE EXCEPTION 'Legacy snapshot changed: budget_control.customer_orders'; END IF;
 IF (SELECT md5(coalesce(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t)::text),'[]'::jsonb)::text) FROM "budget_control"."customers" t) IS DISTINCT FROM '2d56924f4b2b6bf2f395469e75c69e8e' THEN RAISE EXCEPTION 'Legacy snapshot changed: budget_control.customers'; END IF;
 IF (SELECT md5(coalesce(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t)::text),'[]'::jsonb)::text) FROM "budget_control"."departments" t) IS DISTINCT FROM '1d880cc586b08c24161771fafdfbfd61' THEN RAISE EXCEPTION 'Legacy snapshot changed: budget_control.departments'; END IF;
 IF (SELECT md5(coalesce(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t)::text),'[]'::jsonb)::text) FROM "budget_control"."monthly_budget" t) IS DISTINCT FROM 'd751713988987e9331980363e24189ce' THEN RAISE EXCEPTION 'Legacy snapshot changed: budget_control.monthly_budget'; END IF;
 IF (SELECT md5(coalesce(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t)::text),'[]'::jsonb)::text) FROM "budget_control"."monthly_project_plan" t) IS DISTINCT FROM 'd751713988987e9331980363e24189ce' THEN RAISE EXCEPTION 'Legacy snapshot changed: budget_control.monthly_project_plan'; END IF;
 IF (SELECT md5(coalesce(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t)::text),'[]'::jsonb)::text) FROM "budget_control"."monthly_project_progress" t) IS DISTINCT FROM 'd751713988987e9331980363e24189ce' THEN RAISE EXCEPTION 'Legacy snapshot changed: budget_control.monthly_project_progress'; END IF;
 IF (SELECT md5(coalesce(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t)::text),'[]'::jsonb)::text) FROM "budget_control"."project_financial_transactions" t) IS DISTINCT FROM 'd751713988987e9331980363e24189ce' THEN RAISE EXCEPTION 'Legacy snapshot changed: budget_control.project_financial_transactions'; END IF;
 IF (SELECT md5(coalesce(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t)::text),'[]'::jsonb)::text) FROM "budget_control"."projects" t) IS DISTINCT FROM 'd751713988987e9331980363e24189ce' THEN RAISE EXCEPTION 'Legacy snapshot changed: budget_control.projects'; END IF;
 IF (SELECT md5(coalesce(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t)::text),'[]'::jsonb)::text) FROM "budget_control"."remaining_forecast" t) IS DISTINCT FROM 'd751713988987e9331980363e24189ce' THEN RAISE EXCEPTION 'Legacy snapshot changed: budget_control.remaining_forecast'; END IF;
 IF (SELECT md5(coalesce(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t)::text),'[]'::jsonb)::text) FROM "budget_control"."supplier_order_lines" t) IS DISTINCT FROM 'd751713988987e9331980363e24189ce' THEN RAISE EXCEPTION 'Legacy snapshot changed: budget_control.supplier_order_lines'; END IF;
 IF (SELECT md5(coalesce(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t)::text),'[]'::jsonb)::text) FROM "budget_control"."supplier_orders" t) IS DISTINCT FROM 'd751713988987e9331980363e24189ce' THEN RAISE EXCEPTION 'Legacy snapshot changed: budget_control.supplier_orders'; END IF;
 IF (SELECT md5(coalesce(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t)::text),'[]'::jsonb)::text) FROM "budget_control"."suppliers" t) IS DISTINCT FROM 'c70db611ca0b2e2349acd96381e7bcce' THEN RAISE EXCEPTION 'Legacy snapshot changed: budget_control.suppliers'; END IF;
 IF (SELECT md5(coalesce(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t)::text),'[]'::jsonb)::text) FROM "budget_dashboard_private"."project_center" t) IS DISTINCT FROM 'd751713988987e9331980363e24189ce' THEN RAISE EXCEPTION 'Legacy snapshot changed: budget_dashboard_private.project_center'; END IF;
 IF md5(pg_get_functiondef('budget_dashboard_private.creation_centers()'::regprocedure)) IS DISTINCT FROM '30aee66f3d98a10ca0643994d5004c7f' THEN RAISE EXCEPTION 'Legacy API changed: creation_centers'; END IF;
 IF md5(pg_get_functiondef('budget_dashboard_private.import_monthly(jsonb, boolean)'::regprocedure)) IS DISTINCT FROM 'f6d2c513394a1f50f794f7c4bd5ca2cb' THEN RAISE EXCEPTION 'Legacy API changed: import_monthly'; END IF;
 IF md5(pg_get_functiondef('budget_dashboard_private.in_scope(bigint, text)'::regprocedure)) IS DISTINCT FROM '29f5b7a2b071f7c34368147f545f0c2f' THEN RAISE EXCEPTION 'Legacy API changed: in_scope'; END IF;
 IF md5(pg_get_functiondef('budget_dashboard_private.manage_monthly_budget(text, jsonb)'::regprocedure)) IS DISTINCT FROM '464093564571bac51e38cfe4cbe13592' THEN RAISE EXCEPTION 'Legacy API changed: manage_monthly_budget'; END IF;
 IF md5(pg_get_functiondef('budget_dashboard_private.manage_projects(text, jsonb)'::regprocedure)) IS DISTINCT FROM '08d0987ded17e636bbb6d6be4ee301ee' THEN RAISE EXCEPTION 'Legacy API changed: manage_projects'; END IF;
 IF md5(pg_get_functiondef('budget_dashboard_private.read_projects()'::regprocedure)) IS DISTINCT FROM '5dc532562d55985f38c7c6c44241954c' THEN RAISE EXCEPTION 'Legacy API changed: read_projects'; END IF;
 IF md5(pg_get_functiondef('public.budget_dashboard_import_monthly(jsonb, boolean)'::regprocedure)) IS DISTINCT FROM 'acf518ac47f2e5424de86489565082ba' THEN RAISE EXCEPTION 'Legacy API changed: budget_dashboard_import_monthly'; END IF;
 IF md5(pg_get_functiondef('public.budget_dashboard_manage_projects(text, jsonb)'::regprocedure)) IS DISTINCT FROM '1a26c2ea13247107b99d7aeaa4f7d128' THEN RAISE EXCEPTION 'Legacy API changed: budget_dashboard_manage_projects'; END IF;
 IF md5(pg_get_functiondef('public.budget_dashboard_monthly_budget(text, jsonb)'::regprocedure)) IS DISTINCT FROM '63f39c2517a73e2310d785dabd6c8644' THEN RAISE EXCEPTION 'Legacy API changed: budget_dashboard_monthly_budget'; END IF;
 IF md5(pg_get_functiondef('public.budget_dashboard_project_entry(jsonb)'::regprocedure)) IS DISTINCT FROM '2e463ab2e460deaa6255a10a9652ecfd' THEN RAISE EXCEPTION 'Legacy API changed: budget_dashboard_project_entry'; END IF;
 IF md5(pg_get_functiondef('public.budget_dashboard_projects()'::regprocedure)) IS DISTINCT FROM '1ea9b335d0bec74c94c820fafd984fd0' THEN RAISE EXCEPTION 'Legacy API changed: budget_dashboard_projects'; END IF;
 IF md5(pg_get_functiondef('workspace_operations_impl.budget_dashboard_project_entry(jsonb)'::regprocedure)) IS DISTINCT FROM 'c34b65e1c07ccb701ca454e87d2b3761' THEN RAISE EXCEPTION 'Legacy API changed: budget_dashboard_project_entry'; END IF;
 IF md5(pg_get_functiondef('public.budget_v2_training_demo(text, bigint, uuid)'::regprocedure)) IS DISTINCT FROM '877bd25a34018302cf5a3d19d79690ef' THEN RAISE EXCEPTION 'Legacy API changed: budget_v2_training_demo'; END IF;
 IF md5(pg_get_functiondef('public.budget_v2_training_simulator()'::regprocedure)) IS DISTINCT FROM 'd10b5e070bbfcbd783a0be4f06ca18d6' THEN RAISE EXCEPTION 'Legacy API changed: budget_v2_training_simulator'; END IF;
 IF EXISTS(SELECT 1 FROM training_demo.batch) THEN RAISE EXCEPTION 'A training session has been created since review'; END IF;
END $verify$;
DROP FUNCTION "budget_dashboard_private"."creation_centers"(),
 "budget_dashboard_private"."import_monthly"(p_rows jsonb, p_commit boolean),
 "budget_dashboard_private"."in_scope"(pid bigint, act text),
 "budget_dashboard_private"."manage_monthly_budget"(p_action text, p_record jsonb),
 "budget_dashboard_private"."manage_projects"(p_action text, p_project jsonb),
 "budget_dashboard_private"."read_projects"(),
 "public"."budget_dashboard_import_monthly"(p_rows jsonb, p_commit boolean),
 "public"."budget_dashboard_manage_projects"(p_action text, p_project jsonb),
 "public"."budget_dashboard_monthly_budget"(p_action text, p_record jsonb),
 "public"."budget_dashboard_project_entry"(p_project jsonb),
 "public"."budget_dashboard_projects"(),
 "workspace_operations_impl"."budget_dashboard_project_entry"(p_project jsonb),
 "public"."budget_v2_training_demo"(p_action text, p_department bigint, p_batch uuid),
 "public"."budget_v2_training_simulator"() RESTRICT;
DROP VIEW "budget_control"."monthly_performance", "budget_control"."open_supplier_commitments", "budget_control"."project_performance", "budget_control"."monthly_financial_actuals", "budget_control"."monthly_project_comparison" RESTRICT;
DROP TABLE "budget_control"."actual_costs", "budget_control"."cost_categories", "budget_control"."customer_orders", "budget_control"."customers", "budget_control"."departments", "budget_control"."monthly_budget", "budget_control"."monthly_project_plan", "budget_control"."monthly_project_progress", "budget_control"."project_financial_transactions", "budget_control"."projects", "budget_control"."remaining_forecast", "budget_control"."supplier_order_lines", "budget_control"."supplier_orders", "budget_control"."suppliers", "budget_dashboard_private"."project_center" RESTRICT;
DROP SCHEMA budget_control RESTRICT;
CREATE OR REPLACE FUNCTION project_budget_live.editor_companies()
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 WITH raw AS MATERIALIZED (
 SELECT l.company_id,d.id,d.name,project_budget_live.master_scope(l.company_id,d.id) scoped,
 project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','add') can_add,
 project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','edit') can_edit,
 project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','submit') can_submit
 FROM workspace_org_private.company_departments l JOIN budget_v2.departments d ON d.id=l.shared_department_id
 ), flags AS MATERIALIZED (
 SELECT *,scoped AND can_add AS can_create_budget,scoped AND can_edit AS can_edit_budget,
 scoped AND can_add AND can_submit AS can_start,scoped AND can_edit AND can_submit AS can_start_edit
 FROM raw
 )
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',c.id,'name',c.name,'departments',
 (SELECT coalesce(jsonb_agg(jsonb_build_object('id',d.id,'name',d.name,
 'can_create_budget',d.can_create_budget,'can_edit_budget',d.can_edit_budget,'can_start',d.can_start,'can_edit',d.can_start_edit) ORDER BY d.name,d.id),'[]'::jsonb)
 FROM flags d WHERE d.company_id=c.id)) ORDER BY c.name,c.id),'[]'::jsonb)
 FROM pras_private.companies c WHERE EXISTS(SELECT FROM flags d WHERE d.company_id=c.id AND (d.can_create_budget OR d.can_edit_budget))
$function$;
CREATE OR REPLACE FUNCTION public.project_budget_open(p_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE existing project_budget_live.budgets; rights jsonb;
BEGIN
 PERFORM budget_v2.require_operations_identity();
 PERFORM project_budget_live.workflow_actor_session();
 SELECT * INTO existing FROM project_budget_live.budgets b WHERE b.id=p_id AND b.stage<>'archived';
 IF NOT FOUND THEN RAISE EXCEPTION 'Budget is not available' USING ERRCODE='42501'; END IF;
 rights:=project_budget_live.workflow_assignment_state(existing);
 IF rights->'mayView' IS DISTINCT FROM 'true'::jsonb THEN RAISE EXCEPTION 'Budget is not available' USING ERRCODE='42501'; END IF;
 RETURN existing.document||jsonb_build_object('id',existing.id,'ref',existing.temporary_ref,'sharedOrderId',coalesce(existing.reference_order_id,existing.source_order_id),'sharedReferenceOrderId',existing.reference_order_id,'sourceCustomerId',existing.reference_customer_id,'sourceProjectId',existing.reference_project_id,'independentReference',existing.reference_project_id IS NOT NULL,
 'version',existing.version,'workflow',existing.stage,'updatedAt',existing.updated_at)||rights;
END $function$;
COMMIT;
