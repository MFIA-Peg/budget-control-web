-- Read-path optimization: same permission leaves, MFA and live eligibility; materialize the explicit grant once per statement.
CREATE OR REPLACE FUNCTION workspace_org_private.finance_solo_allowed(p_company uuid, p_actor uuid)
RETURNS boolean LANGUAGE plpgsql STABLE SET search_path TO '' AS $function$
BEGIN
 IF p_actor IS NULL OR p_actor IS DISTINCT FROM auth.uid() OR p_company IS NULL THEN RETURN false; END IF;
 -- An ordinary user without this explicit grant must not evaluate the remaining expensive eligibility tree.
 IF NOT EXISTS (SELECT 1 FROM workspace_org_private.finance_solo_grants g WHERE g.member=p_actor AND g.company_id=p_company AND g.enabled) THEN RETURN false; END IF;
 IF auth.jwt()->>'aal' IS DISTINCT FROM 'aal2' THEN RETURN false; END IF;
 IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(CASE WHEN jsonb_typeof(auth.jwt()->'amr')='array' THEN auth.jwt()->'amr' ELSE '[]'::jsonb END) a WHERE a->>'method' IN ('totp','mfa/totp')) THEN RETURN false; END IF;
 IF NOT EXISTS (SELECT 1 FROM auth.sessions s JOIN auth.users u ON u.id=s.user_id WHERE s.id::text=lower(coalesce(auth.jwt()->>'session_id','')) AND s.user_id=p_actor AND (s.not_after IS NULL OR s.not_after>now()) AND u.raw_app_meta_data->>'workspace_first_login_pending' IS DISTINCT FROM 'true') THEN RETURN false; END IF;
 RETURN EXISTS (SELECT 1 FROM workspace_org_private.finance_solo_scope x WHERE x.member=p_actor AND x.company_id=p_company);
END $function$;
CREATE OR REPLACE VIEW pras_private.central_effective AS
WITH verified_solo AS MATERIALIZED (
 SELECT g.member,g.company_id FROM workspace_org_private.finance_solo_grants g
 WHERE g.enabled AND g.member=(select auth.uid()) AND workspace_org_private.finance_solo_allowed(g.company_id,g.member)
), manual AS (
         SELECT n.member,
            n.path,
            split_part(n.path, '/'::text, 1)::uuid AS company_id,
            split_part(n.path, '/'::text, 2) AS department_id,
            split_part(n.path, '/'::text, 3) AS portal
           FROM pras_private.central_nodes n
             JOIN pras_private.central_paths p USING (path)
             JOIN budget_v2.members m ON m.user_id = n.member
          WHERE p.depth = 5 AND m.active AND NOT m.system_admin AND m.removed_at IS NULL AND NOT (EXISTS ( SELECT
                   FROM generate_series(1, 4) i(i)
                  WHERE NOT (EXISTS ( SELECT
                           FROM pras_private.central_nodes b
                          WHERE b.member = n.member AND b.path = array_to_string((string_to_array(n.path, '/'::text))[1:i.i], '/'::text)))))
        )
 SELECT m.member,
    m.path,
    m.company_id,
    m.department_id,
    m.portal
   FROM manual m
  WHERE NOT (m.portal = 'pras'::text AND (split_part(m.path, '/'::text, 4) = ANY (ARRAY['finance'::text, 'final'::text])) AND (EXISTS ( SELECT 1
           FROM pras_private.master_user_grants g
          WHERE g.member = m.member AND g.enabled))) AND NOT (m.portal = 'budget'::text AND split_part(m.path, '/'::text, 4) = 'approver'::text AND (EXISTS ( SELECT 1
           FROM workspace_org_private.operational_master_portal_scope x
          WHERE x.member = m.member AND x.company_id = m.company_id)))
UNION
 SELECT g.member,
    (((((c.company_id::text || '/'::text) || c.department_id::text) || '/pras/'::text) || leaf.role_code) || '/'::text) || leaf.permission_code AS path,
    c.company_id,
    c.department_id::text AS department_id,
    'pras'::text AS portal
   FROM pras_private.master_user_grants g
     JOIN budget_v2.members m ON m.user_id = g.member
     CROSS JOIN pras_private.payment_company_departments c
     CROSS JOIN ( VALUES ('creator'::text,'add'::text), ('creator'::text,'edit'::text), ('creator'::text,'delete'::text), ('manager'::text,'review'::text), ('project'::text,'review'::text), ('bank'::text,'upload'::text), ('bank'::text,'proof'::text), ('treasury'::text,'add'::text), ('treasury'::text,'edit'::text), ('cash'::text,'add'::text), ('cash'::text,'edit'::text), ('cash'::text,'delete'::text), ('accounting'::text,'post'::text), ('report'::text,'read'::text), ('report'::text,'export'::text)) leaf(role_code, permission_code)
  WHERE g.enabled AND m.active AND NOT m.system_admin AND NOT COALESCE(m.finance_admin, false) AND m.removed_at IS NULL AND c.active
UNION
 SELECT g.member,
    p.path,
    c.company_id,
    c.department_id,
    c.portal
   FROM workspace_org_private.operational_master_portal_scope g
     JOIN pras_private.central_portal_departments c ON c.company_id = g.company_id AND c.portal = 'budget'::text
     JOIN workspace_org_private.company_departments cd ON cd.company_id = c.company_id
     JOIN pras_private.departments d ON d.id::text = c.department_id AND d.shared_id = cd.shared_department_id
     CROSS JOIN ( VALUES ('entry'::text,'add'::text), ('entry'::text,'edit'::text), ('entry'::text,'submit'::text), ('reviewer'::text,'review'::text), ('reviewer'::text,'return'::text), ('procurement_manager'::text,'review_second'::text), ('procurement_manager'::text,'return'::text), ('report'::text,'read'::text), ('report'::text,'export'::text), ('actuals'::text,'enter'::text)) duty(role_code, permission_code)
     JOIN pras_private.central_paths p ON p.path = concat_ws('/'::text, c.company_id, c.department_id, 'budget', duty.role_code, duty.permission_code) AND p.depth = 5
UNION
 SELECT g.member,
    p.path,
    c.company_id,
    c.department_id,
    c.portal
   FROM verified_solo g
     JOIN pras_private.central_portal_departments c ON c.company_id = g.company_id AND (c.portal = ANY (ARRAY['budget'::text, 'pras'::text]))
     JOIN pras_private.central_paths p ON p.depth = 5 AND split_part(p.path, '/'::text, 1) = g.company_id::text AND split_part(p.path, '/'::text, 2) = c.department_id AND split_part(p.path, '/'::text, 3) = c.portal
;
CREATE OR REPLACE VIEW workspace_org_private.pricing_effective_assignments AS
WITH verified_solo AS MATERIALIZED (
 SELECT g.member,g.company_id FROM workspace_org_private.finance_solo_grants g
 WHERE g.enabled AND g.member=(select auth.uid()) AND workspace_org_private.finance_solo_allowed(g.company_id,g.member)
)
 SELECT g.member,
    g.company_id,
    g.shared_department_id AS department_id,
    c.path,
    c.role_code,
    c.permission_code,
    c.company,
    c.department
   FROM workspace_org_private.pricing_assignment_grants g
     JOIN workspace_org_private.pricing_assignment_choices c USING (company_id, shared_department_id, role_code, permission_code)
     JOIN budget_v2.members m ON m.user_id = g.member AND m.active AND NOT m.system_admin AND m.removed_at IS NULL
  WHERE NOT (g.role_code = 'approver'::text AND (EXISTS ( SELECT 1
           FROM workspace_org_private.operational_master_portal_scope x
          WHERE x.member = g.member AND x.company_id = g.company_id)))
UNION
 SELECT g.member,
    c.company_id,
    c.shared_department_id AS department_id,
    c.path,
    c.role_code,
    c.permission_code,
    c.company,
    c.department
   FROM workspace_org_private.operational_master_portal_scope g
     JOIN workspace_org_private.pricing_assignment_choices c ON c.company_id = g.company_id
     JOIN workspace_org_private.company_departments cd ON cd.company_id = c.company_id AND cd.shared_department_id = c.shared_department_id
  WHERE c.role_code = 'entry'::text AND c.permission_code = 'add'::text OR c.role_code = 'entry'::text AND c.permission_code = 'edit'::text OR c.role_code = 'entry'::text AND c.permission_code = 'delete'::text OR c.role_code = 'entry'::text AND c.permission_code = 'submit'::text OR c.role_code = 'entry'::text AND c.permission_code = 'issue'::text OR c.role_code = 'entry'::text AND c.permission_code = 'read'::text OR c.role_code = 'entry'::text AND c.permission_code = 'export'::text OR c.role_code = 'reviewer'::text AND c.permission_code = 'review'::text OR c.role_code = 'reviewer'::text AND c.permission_code = 'return'::text OR c.role_code = 'reviewer'::text AND c.permission_code = 'technical_review'::text OR c.role_code = 'reviewer'::text AND c.permission_code = 'read'::text OR c.role_code = 'reviewer'::text AND c.permission_code = 'export'::text OR c.role_code = 'project_manager'::text AND c.permission_code = 'technical_review'::text
UNION
 SELECT g.member,
    c.company_id,
    c.shared_department_id AS department_id,
    c.path,
    c.role_code,
    c.permission_code,
    c.company,
    c.department
   FROM verified_solo g
     JOIN workspace_org_private.pricing_assignment_choices c ON c.company_id = g.company_id
     JOIN workspace_org_private.company_departments d ON d.company_id = c.company_id AND d.shared_department_id = c.shared_department_id
;
CREATE OR REPLACE FUNCTION project_budget_live.workflow_role_allowed(p_company uuid, p_shared_department bigint, p_role text, p_permission text)
 RETURNS boolean
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
begin
 -- The enabled Finance scope grants only the leaves present in the same mapped company/department.
 if workspace_org_private.finance_solo_allowed(p_company,auth.uid()) and exists(
  select from pras_private.central_portal_departments c
  join pras_private.departments d on d.id::text=c.department_id
  join workspace_org_private.company_departments s on s.company_id=c.company_id and s.shared_department_id=d.shared_id
  join pras_private.central_paths p on p.depth=5 and p.path=concat_ws('/',c.company_id,c.department_id,'budget',p_role,p_permission)
  where c.company_id=p_company and c.portal='budget' and d.shared_id=p_shared_department
 ) then return true; end if;
 return exists (
  select 1 from pras_private.central_effective e
  join pras_private.departments d on d.id::text=e.department_id
  join workspace_org_private.company_departments s on s.company_id=e.company_id and s.shared_department_id=d.shared_id
  where e.member=auth.uid() and e.company_id=p_company and e.portal='budget'
    and d.shared_id=p_shared_department
    and split_part(e.path,'/',4)=p_role and split_part(e.path,'/',5)=p_permission
 );
end
$function$
;
CREATE OR REPLACE FUNCTION workspace_operations_impl.project_budget_catalog()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare depts jsonb; orders jsonb; caps jsonb; co_id uuid; home_department bigint; companies jsonb; shared_orders jsonb;
begin
 perform project_budget_live.workflow_actor_session();
 select h.company_id,h.shared_department_id into co_id,home_department
 from workspace_org_private.employee_home_org h where h.user_id=auth.uid();
 caps:=coalesce(public.budget_v2_access(),'{}'::jsonb)||jsonb_build_object('can_view',true,'can_input',
   exists(select from workspace_org_private.company_departments d where project_budget_live.master_scope(d.company_id,d.shared_department_id) and project_budget_live.workflow_role_allowed(d.company_id,d.shared_department_id,'entry','add')));
 caps:=caps||jsonb_build_object('report_scopes',to_jsonb(project_budget_live.available_report_kinds()));
 select coalesce(jsonb_agg(jsonb_build_object('name',d.name,'id',d.id,'company_id',l.company_id) order by d.name),'[]'::jsonb) into depts
 from budget_v2.departments d join workspace_org_private.company_departments l on l.shared_department_id=d.id
 where project_budget_live.master_scope(l.company_id,d.id) and (project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','add') or project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','edit'));
 select coalesce(jsonb_agg(to_jsonb(x) order by x.po),'[]'::jsonb) into orders from (
  select o.id,o.order_number po,coalesce(c.name,'') customer,p.name project,d.name department,d.id department_id,l.company_id,
  p.id project_id,c.id customer_id,o.code erp_code,o.client_po_date,o.contract_value,NULL::numeric gross_value,p.billing_type project_billing_type,p.cost_category project_category,o.billing_type billing_type, p.start_date project_definition_start,p.end_date project_definition_end,p.delivery_date,p.final_payment_date,
  to_char(o.start_date,'YYYY-MM-DD') project_start,to_char(o.end_date,'YYYY-MM-DD') project_end
  from budget_v2.orders o join budget_v2.projects p on p.id=o.project_id
  join budget_v2.departments d on d.id=coalesce(o.primary_department_id,p.department_id)
  join workspace_org_private.company_departments l on l.shared_department_id=d.id
  left join budget_v2.customers c on c.id=coalesce(o.customer_id,p.customer_id)
  where project_budget_live.master_scope(l.company_id,d.id) and nullif(btrim(o.order_number),'') is not null
   and (select count(*) from workspace_org_private.company_departments l where l.shared_department_id=d.id)=1
   and not exists(select from unnest(project_budget_live.shared_depts(o.id)) x(dep) where not project_budget_live.master_scope(l.company_id,x.dep))
   and project_budget_live.workflow_allowed_for_all(l.company_id,project_budget_live.shared_depts(o.id),'entry','add')
 ) x;
 companies:=project_budget_live.editor_companies();
 if jsonb_array_length(companies)=0 then shared_orders:='[]'::jsonb;
 else
 SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY x.po,x.id),'[]'::jsonb) INTO shared_orders FROM (
  SELECT o.id,o.order_number po,o.code erp_code,p.id project_id,p.name project,c.id customer_id,c.name customer,
   d.id department_id,d.name department_name,l.company_id,co.name company_name,p.cost_category project_category,
   CASE WHEN project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','add') OR project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','edit') THEN o.client_po_date END client_po_date
  FROM budget_v2.orders o JOIN budget_v2.projects p ON p.id=o.project_id
  JOIN budget_v2.customers c ON c.id=coalesce(o.customer_id,p.customer_id)
  JOIN budget_v2.departments d ON d.id=coalesce(o.primary_department_id,p.department_id)
  JOIN workspace_org_private.company_departments l ON l.shared_department_id=d.id JOIN pras_private.companies co ON co.id=l.company_id
  WHERE project_budget_live.master_scope(l.company_id,d.id) AND nullif(btrim(o.order_number),'') IS NOT NULL
   AND c.id=p.customer_id AND (p.budget_shared_global OR (EXISTS(SELECT FROM workspace_org_private.company_departments lp WHERE lp.shared_department_id=p.department_id AND project_budget_live.master_scope(lp.company_id,p.department_id))
    AND EXISTS(SELECT FROM budget_v2.department_customers dc WHERE dc.customer_id=p.customer_id AND dc.department_id=p.department_id)))
 ) x;
 end if;
 return jsonb_build_object('access',caps,'departments',depts,'orders',orders,'companies',companies,'company_id',co_id,'company',(select c.name from pras_private.companies c where c.id=co_id),'shared_orders',shared_orders);
end
$function$
;
CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pricing_master_data()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$ begin
 if not exists(select 1 from budget_v2.members m join budget_v2.pricing_members p using(user_id)
  where m.user_id=auth.uid() and m.active and p.active and p.can_read
  and (m.finance_admin and m.system_admin or exists(select 1 from budget_v2.member_department_access a where a.user_id=m.user_id and a.can_view))) and not (public.budget_v2_my_pricing_assignments() @> '[{"portal":"pricing","role_code":"entry","permission_code":"add"}]'::jsonb) then raise exception 'No department Supplier Pricing access';end if;
 return (with allowed as materialized (
 select d.id from budget_v2.departments d where workspace_org_private.pricing_comparison_catalog_department(d.id)
 union all select null::bigint where workspace_org_private.pricing_comparison_catalog_department(null)
) select jsonb_build_object(
  'projects',(select coalesce(jsonb_agg(jsonb_build_object('id',p.id,'name',p.name,'customer_id',p.customer_id,'department_id',p.department_id) order by p.name),'[]'::jsonb) from budget_v2.projects p where exists(select 1 from allowed a where a.id is not distinct from p.department_id) or exists(select 1 from budget_v2.project_departments pd where pd.project_id=p.id and exists(select 1 from allowed a where a.id is not distinct from pd.department_id))),
  'customers',(select coalesce(jsonb_agg(jsonb_build_object('id',c.id,'name',c.name) order by c.name),'[]'::jsonb) from budget_v2.customers c where exists(select 1 from budget_v2.projects p where p.customer_id=c.id and (exists(select 1 from allowed a where a.id is not distinct from p.department_id) or exists(select 1 from budget_v2.project_departments pd where pd.project_id=p.id and exists(select 1 from allowed a where a.id is not distinct from pd.department_id)))) or exists(select 1 from budget_v2.department_customers dc where dc.customer_id=c.id and exists(select 1 from allowed a where a.id is not distinct from dc.department_id))),
  'departments',(select coalesce(jsonb_agg(jsonb_build_object('id',d.id,'name',d.name,'company_id',workspace_org_private.pricing_company_for_record(null,d.id)) order by d.name),'[]'::jsonb) from budget_v2.departments d where exists(select 1 from allowed a where a.id=d.id)),
  'orders',(select coalesce(jsonb_agg(jsonb_build_object('id',o.id,'code',o.code,'project_id',o.project_id,'customer_id',o.customer_id,'department_id',o.primary_department_id) order by o.code),'[]'::jsonb) from budget_v2.orders o where exists(select 1 from allowed a where a.id is not distinct from coalesce(o.primary_department_id,(select p.department_id from budget_v2.projects p where p.id=o.project_id))) or exists(select 1 from budget_v2.order_departments od where od.order_id=o.id and exists(select 1 from allowed a where a.id is not distinct from od.department_id)))
 ));
end $function$;
CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pricing_tender_catalog()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 if not exists(select 1 from budget_v2.members m join budget_v2.pricing_members p using(user_id)
  where m.user_id=auth.uid() and m.active and p.active and p.can_read
  and (m.finance_admin and m.system_admin or exists(select 1 from budget_v2.member_department_access a where a.user_id=m.user_id and a.can_view))) and not (public.budget_v2_my_pricing_assignments() @> '[{"portal":"pricing","role_code":"entry","permission_code":"add"}]'::jsonb) then raise exception 'No department Supplier Pricing access';end if;
 return (with allowed as materialized (
 select d.id from budget_v2.departments d where workspace_org_private.pricing_comparison_catalog_department(d.id)
 union all select null::bigint where workspace_org_private.pricing_comparison_catalog_department(null)
) select jsonb_build_object('orders',coalesce((select jsonb_agg(jsonb_build_object('id',o.id,'code',o.code,'project_id',o.project_id,'customer_id',o.customer_id,'department_id',o.primary_department_id,'order_number',o.order_number,'department_ids',array(select distinct x.id from (select o.primary_department_id as id union all select od.department_id from budget_v2.order_departments od where od.order_id=o.id) x where x.id is not null and exists(select 1 from allowed a where a.id=x.id))) order by o.code)
 from budget_v2.orders o where exists(select 1 from allowed a where a.id is not distinct from coalesce(o.primary_department_id,(select p.department_id from budget_v2.projects p where p.id=o.project_id))) or exists(select 1 from budget_v2.order_departments od where od.order_id=o.id and exists(select 1 from allowed a where a.id is not distinct from od.department_id))),'[]'::jsonb),
'items',coalesce((select jsonb_agg(jsonb_build_object('item_code',i.item_code,'description',i.description,'unit',i.unit,'main_group',g.name,'sub_group',s.name) order by i.item_code)
 from budget_v2.pricing_item_master i left join budget_v2.pricing_item_groups g on g.id=i.main_group_id left join budget_v2.pricing_item_groups s on s.id=i.sub_group_id where i.active and i.item_code is not null),'[]'::jsonb),
 'suppliers',coalesce((select jsonb_agg(s.name order by s.name) from budget_v2.pricing_suppliers s where s.is_active),'[]'::jsonb),
 'item_groups',coalesce((select jsonb_agg(jsonb_build_object('id',id,'name',name,'parent_group_id',parent_group_id) order by name)
 from budget_v2.pricing_item_groups where active),'[]'::jsonb)));
end $function$;
