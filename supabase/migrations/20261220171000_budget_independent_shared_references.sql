-- A shared reference is informational; it never expands a budget's operating or approval scope.
ALTER TABLE project_budget_live.budgets
 ADD COLUMN reference_customer_id bigint REFERENCES budget_v2.customers(id) ON DELETE RESTRICT,
 ADD COLUMN reference_project_id bigint REFERENCES budget_v2.projects(id) ON DELETE RESTRICT,
 ADD COLUMN reference_order_id bigint REFERENCES budget_v2.orders(id) ON DELETE RESTRICT,
 ADD CONSTRAINT budgets_independent_reference_scope CHECK (
  (reference_project_id IS NULL AND reference_customer_id IS NULL AND reference_order_id IS NULL)
  OR (reference_project_id IS NOT NULL AND reference_customer_id IS NOT NULL
      AND source_order_id IS NULL AND order_key IS NULL
      AND department_ids=ARRAY[workflow_owner_department_id]));
CREATE UNIQUE INDEX budgets_owner_client_order_unique ON project_budget_live.budgets
 (workflow_company_id,workflow_owner_department_id,COALESCE(reference_order_id,source_order_id))
 WHERE stage<>'archived' AND COALESCE(reference_order_id,source_order_id) IS NOT NULL;

-- Available only to explicitly assigned Budget entry roles; deliberately no amount, VAT, banking,
-- attachments, contact fields, financial documents, or other budgets in this directory.
CREATE FUNCTION project_budget_live.shared_reference_directory() RETURNS jsonb
 LANGUAGE plpgsql STABLE SET search_path TO '' AS $function$
DECLARE out_customers jsonb; out_projects jsonb; out_orders jsonb;
BEGIN
 IF jsonb_array_length(project_budget_live.editor_companies())=0 THEN
  RETURN jsonb_build_object('shared_customers','[]'::jsonb,'shared_projects','[]'::jsonb,'shared_orders','[]'::jsonb);
 END IF;
 SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY x.name,x.id,x.department_id),'[]'::jsonb) INTO out_customers FROM (
  SELECT c.id,c.name,d.id department_id,d.name department_name,l.company_id,co.name company_name
  FROM budget_v2.customers c JOIN budget_v2.department_customers dc ON dc.customer_id=c.id
  JOIN budget_v2.departments d ON d.id=dc.department_id JOIN workspace_org_private.company_departments l ON l.shared_department_id=d.id
  JOIN pras_private.companies co ON co.id=l.company_id
  WHERE project_budget_live.master_scope(l.company_id,d.id)
 ) x;
 SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY x.name,x.id),'[]'::jsonb) INTO out_projects FROM (
  SELECT p.id,p.name,p.customer_id,d.id department_id,d.name department_name,l.company_id,co.name company_name,p.cost_category,
   CASE WHEN project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','add') OR project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','edit') THEN p.start_date END start_date,
   CASE WHEN project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','add') OR project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','edit') THEN p.end_date END end_date,
   CASE WHEN project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','add') OR project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','edit') THEN p.delivery_date END delivery_date,
   CASE WHEN project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','add') OR project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','edit') THEN p.final_payment_date END final_payment_date
  FROM budget_v2.projects p JOIN budget_v2.customers c ON c.id=p.customer_id
  JOIN budget_v2.departments d ON d.id=p.department_id JOIN workspace_org_private.company_departments l ON l.shared_department_id=d.id
  JOIN pras_private.companies co ON co.id=l.company_id
  WHERE project_budget_live.master_scope(l.company_id,d.id)
   AND EXISTS(SELECT FROM budget_v2.department_customers dc WHERE dc.customer_id=p.customer_id AND dc.department_id=p.department_id)
 ) x;
 SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY x.po,x.id),'[]'::jsonb) INTO out_orders FROM (
  SELECT o.id,o.order_number po,o.code erp_code,p.id project_id,p.name project,c.id customer_id,c.name customer,
   d.id department_id,d.name department_name,l.company_id,co.name company_name,p.cost_category project_category,
   CASE WHEN project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','add') OR project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','edit') THEN o.client_po_date END client_po_date
  FROM budget_v2.orders o JOIN budget_v2.projects p ON p.id=o.project_id
  JOIN budget_v2.customers c ON c.id=coalesce(o.customer_id,p.customer_id)
  JOIN budget_v2.departments d ON d.id=coalesce(o.primary_department_id,p.department_id)
  JOIN workspace_org_private.company_departments l ON l.shared_department_id=d.id JOIN pras_private.companies co ON co.id=l.company_id
  WHERE project_budget_live.master_scope(l.company_id,d.id) AND nullif(btrim(o.order_number),'') IS NOT NULL
   AND c.id=p.customer_id AND EXISTS(SELECT FROM workspace_org_private.company_departments lp WHERE lp.shared_department_id=p.department_id AND project_budget_live.master_scope(lp.company_id,p.department_id))
   AND EXISTS(SELECT FROM budget_v2.department_customers dc WHERE dc.customer_id=p.customer_id AND dc.department_id=p.department_id)
 ) x;
 RETURN jsonb_build_object('shared_customers',out_customers,'shared_projects',out_projects,'shared_orders',out_orders);
END
$function$;
REVOKE ALL ON FUNCTION project_budget_live.shared_reference_directory() FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE FUNCTION project_budget_live.pack(b project_budget_live.budgets)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 select b.document||jsonb_build_object('id',b.id,'ref',b.temporary_ref,'sharedOrderId',coalesce(b.reference_order_id,b.source_order_id),'sharedReferenceOrderId',b.reference_order_id,'sourceCustomerId',b.reference_customer_id,'sourceProjectId',b.reference_project_id,'independentReference',b.reference_project_id IS NOT NULL,
 'version',b.version,'workflow',b.stage,'updatedAt',b.updated_at)||project_budget_live.workflow_assignment_state(b)
$function$;

CREATE OR REPLACE FUNCTION public.project_budget_master_workspace()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare co uuid; dept bigint; can_start boolean; can_edit boolean; add_depts bigint[]; edit_depts bigint[]; read_depts bigint[]; actor uuid:=auth.uid();
begin
 perform budget_v2.require_operations_identity();perform project_budget_live.workflow_actor_session();
 select company_id,shared_department_id into co,dept from workspace_org_private.employee_home_org where user_id=actor;
 select coalesce(array_agg(d.shared_department_id),'{}'::bigint[]) into add_depts from workspace_org_private.company_departments d
 where project_budget_live.master_scope(d.company_id,d.shared_department_id)
 and project_budget_live.workflow_role_allowed(d.company_id,d.shared_department_id,'entry','add')
 and project_budget_live.workflow_role_allowed(d.company_id,d.shared_department_id,'entry','submit');
 select coalesce(array_agg(d.shared_department_id),'{}'::bigint[]) into edit_depts from workspace_org_private.company_departments d
 where project_budget_live.master_scope(d.company_id,d.shared_department_id)
 and project_budget_live.workflow_role_allowed(d.company_id,d.shared_department_id,'entry','edit')
 and project_budget_live.workflow_role_allowed(d.company_id,d.shared_department_id,'entry','submit');
 select coalesce(array_agg(d.shared_department_id),'{}'::bigint[]) into read_depts from workspace_org_private.company_departments d
 where project_budget_live.master_scope(d.company_id,d.shared_department_id)
 and (project_budget_live.workflow_role_allowed(d.company_id,d.shared_department_id,'entry','add') or project_budget_live.workflow_role_allowed(d.company_id,d.shared_department_id,'entry','edit'));
 can_start:=cardinality(add_depts)>0;can_edit:=cardinality(edit_depts)>0;
 return jsonb_build_object('can_start',can_start,'can_edit',can_edit,
 'department',case when dept=any(read_depts) then (select name from budget_v2.departments where id=dept) end,
 'department_id',case when dept=any(read_depts) then dept end,
 'companies',project_budget_live.editor_companies(),
 'company_id',co,
 'departments',(select coalesce(jsonb_agg(jsonb_build_object('id',d.id,'name',d.name,'company_id',l.company_id,'can_start',d.id=any(add_depts),'can_edit',d.id=any(edit_depts),'can_create_budget',project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','add'),'can_edit_budget',project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','edit')) order by d.name),'[]') from budget_v2.departments d join workspace_org_private.company_departments l on l.shared_department_id=d.id where d.id=any(read_depts)),
 'company',case when cardinality(read_depts)>0 then (select c.name from pras_private.companies c where c.id=co) end,
 'revisable_projects',case when can_edit then (select coalesce(jsonb_agg(jsonb_build_object('id',p.id,'name',p.name,'department_id',p.department_id,'start_date',p.start_date,'end_date',p.end_date,'delivery_date',p.delivery_date,'final_payment_date',p.final_payment_date) order by p.name),'[]') from budget_v2.projects p where p.department_id=any(edit_depts) and exists(select from budget_v2.department_customers m where m.customer_id=p.customer_id and m.department_id=p.department_id) and not exists(select from budget_v2.orders o where o.project_id=p.id) and not exists(select from project_budget_live.budgets b where b.reference_project_id=p.id)) else '[]'::jsonb end,
 'revisable_cprs',case when can_edit then (select coalesce(jsonb_agg(jsonb_build_object('id',o.id,'name',o.order_number,'department_id',o.primary_department_id,'start_date',o.start_date,'end_date',o.end_date) order by o.order_number),'[]') from budget_v2.orders o where o.primary_department_id=any(edit_depts) and exists(select from budget_v2.department_customers m where m.customer_id=o.customer_id and m.department_id=o.primary_department_id) and not exists(select from project_budget_live.budgets q where q.source_order_id=o.id or q.reference_order_id=o.id)) else '[]'::jsonb end,
 'customers',case when cardinality(read_depts)>0 then (select coalesce(jsonb_agg(jsonb_build_object('id',c.id,'name',c.name,'department_id',m.department_id,'company_id',(select l.company_id from workspace_org_private.company_departments l where l.shared_department_id=m.department_id)) order by c.name,m.department_id),'[]') from budget_v2.customers c join budget_v2.department_customers m on m.customer_id=c.id where m.department_id=any(read_depts)) else '[]'::jsonb end,
 'projects',case when cardinality(read_depts)>0 then (select coalesce(jsonb_agg(jsonb_build_object('id',p.id,'name',p.name,'department_id',p.department_id,'company_id',(select l.company_id from workspace_org_private.company_departments l where l.shared_department_id=p.department_id),'customer_id',p.customer_id,'billing_type',p.billing_type,'cost_category',p.cost_category,'start_date',p.start_date,'end_date',p.end_date,'delivery_date',p.delivery_date,'final_payment_date',p.final_payment_date) order by p.name,p.id),'[]') from budget_v2.projects p where p.department_id=any(read_depts) and exists(select from budget_v2.department_customers m where m.customer_id=p.customer_id and m.department_id=p.department_id)) else '[]'::jsonb end,
 'requests',(select coalesce(jsonb_agg(to_jsonb(x)-'expected_snapshot' order by x.created_at desc),'[]') from (
 select r.*, (select c.name from pras_private.companies c where c.id=r.company_id) as company_name,
  (select d.name from budget_v2.departments d where d.id=r.department_id) as department_name,
  (r.state='returned' and r.created_by=actor and (case when r.target_id is null then r.department_id=any(add_depts) else r.department_id=any(edit_depts) end)) as can_resubmit,
  (actor<>r.created_by and r.state='department' and project_budget_live.workflow_role_allowed(r.company_id,r.department_id,'reviewer','review')) as can_review,
  (actor<>r.created_by and actor is distinct from r.department_reviewer and r.state='finance' and project_budget_live.workflow_role_allowed(r.company_id,project_budget_live.workflow_company_department(r.company_id,'finance'),'approver','approve')) as can_approve,
  (actor<>r.created_by and case r.state when 'department' then project_budget_live.workflow_role_allowed(r.company_id,r.department_id,'reviewer','return')
     when 'finance' then actor is distinct from r.department_reviewer and project_budget_live.workflow_role_allowed(r.company_id,project_budget_live.workflow_company_department(r.company_id,'finance'),'approver','return') else false end) as can_return
 from project_budget_live.master_requests r where project_budget_live.master_scope(r.company_id,r.department_id) and
 ((r.created_by=actor and r.department_id=any(add_depts||edit_depts) and project_budget_live.workflow_role_allowed(r.company_id,r.department_id,'entry','submit'))
  or (r.state='department' and (project_budget_live.workflow_role_allowed(r.company_id,r.department_id,'reviewer','review') or project_budget_live.workflow_role_allowed(r.company_id,r.department_id,'reviewer','return')))
  or (r.state='finance' and (project_budget_live.workflow_role_allowed(r.company_id,project_budget_live.workflow_company_department(r.company_id,'finance'),'approver','approve') or project_budget_live.workflow_role_allowed(r.company_id,project_budget_live.workflow_company_department(r.company_id,'finance'),'approver','return'))))
 order by r.created_at desc limit 100) x))||(project_budget_live.shared_reference_directory()-'shared_orders');
end;
$function$;

CREATE OR REPLACE FUNCTION workspace_operations_impl.project_budget_catalog()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare depts jsonb; orders jsonb; caps jsonb; co_id uuid; home_department bigint;
begin
 perform project_budget_live.workflow_actor_session();
 select h.company_id,h.shared_department_id into co_id,home_department
 from workspace_org_private.employee_home_org h where h.user_id=auth.uid();
 caps:=coalesce(public.budget_v2_access(),'{}'::jsonb)||jsonb_build_object('can_view',true,'can_input',
   exists(select from workspace_org_private.company_departments d where project_budget_live.master_scope(d.company_id,d.shared_department_id) and project_budget_live.workflow_role_allowed(d.company_id,d.shared_department_id,'entry','add')));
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
 return jsonb_build_object('access',caps,'departments',depts,'orders',orders,'companies',project_budget_live.editor_companies(),'company_id',co_id,'company',(select c.name from pras_private.companies c where c.id=co_id),'shared_orders',project_budget_live.shared_reference_directory()->'shared_orders');
end
$function$;

CREATE OR REPLACE FUNCTION public.project_budget_master_action(p_id uuid, p_version integer, p_action text, p_reason text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r project_budget_live.master_requests; doc jsonb; new_id bigint; fin bigint; actor uuid:=auth.uid(); allowed boolean;
begin
 perform budget_v2.require_operations_identity();perform project_budget_live.workflow_actor_session();
 select * into r from project_budget_live.master_requests where id=p_id for update;
 if not found or not project_budget_live.master_scope(r.company_id,r.department_id) or actor=r.created_by then raise exception 'Request unavailable' using errcode='42501'; end if;
 fin:=project_budget_live.workflow_company_department(r.company_id,'finance');
 allowed:=case r.state when 'department' then project_budget_live.workflow_role_allowed(r.company_id,r.department_id,'reviewer',case when p_action='return' then 'return' else 'review' end)
 when 'finance' then actor is distinct from r.department_reviewer and project_budget_live.workflow_role_allowed(r.company_id,fin,'approver',case when p_action='return' then 'return' else 'approve' end) else false end;
 if not allowed then raise exception 'Action is not available in this scope and stage' using errcode='42501';end if;
 if r.version is distinct from p_version then raise exception 'Stale request version' using errcode='40001';end if;
 if p_action='return' then
  if length(btrim(coalesce(p_reason,''))) not between 1 and 500 then raise exception 'Enter a return reason' using errcode='22023';end if;
  update project_budget_live.master_requests set state='returned',return_reason=btrim(p_reason),version=version+1,
   department_reviewer=case when state='department' then actor else department_reviewer end,
   finance_reviewer=case when state='finance' then actor end where id=p_id returning * into r;
 elsif r.state='department' and p_action='review' then
  update project_budget_live.master_requests set state='finance',department_reviewer=actor,version=version+1 where id=p_id returning * into r;
 elsif r.state='finance' and p_action='approve' then
  if r.target_id is not null then
   doc:=project_budget_live.master_revision_payload(r.kind,r.payload);
   if r.kind='project' then perform 1 from budget_v2.projects where id=r.target_id for update;
   else perform 1 from budget_v2.orders where id=r.target_id for update;end if;
   if project_budget_live.master_revision_snapshot(r.kind,r.target_id,r.department_id) is distinct from r.expected_snapshot then raise exception 'Canonical record changed; submit a new revision' using errcode='40001';end if;
   if not exists(select from budget_v2.department_customers c where c.department_id=r.department_id and c.customer_id=(r.expected_snapshot->>'customer_id')::bigint) then raise exception 'Customer authorization changed' using errcode='42501';end if;
   if r.kind='project' then
    if exists(select from budget_v2.orders where project_id=r.target_id) or exists(select from project_budget_live.budgets where reference_project_id=r.target_id) then raise exception 'Project has dependent CPRs; revise using a historical replacement' using errcode='42501';end if;
    update budget_v2.projects set name=doc->>'name',start_date=(doc->>'start_date')::date,end_date=(doc->>'end_date')::date,delivery_date=case when doc ? 'delivery_date' then (doc->>'delivery_date')::date else delivery_date end,final_payment_date=case when doc ? 'final_payment_date' then (doc->>'final_payment_date')::date else final_payment_date end where id=r.target_id returning id into new_id;
   else
    if exists(select from project_budget_live.budgets where source_order_id=r.target_id or reference_order_id=r.target_id) then raise exception 'CPR has dependent budgets; revise using a historical replacement' using errcode='42501';end if;
    update budget_v2.orders set start_date=(doc->>'start_date')::date,end_date=(doc->>'end_date')::date where id=r.target_id returning id into new_id;
   end if;
  else
  doc:=project_budget_live.master_payload(r.company_id,r.department_id,r.kind,r.payload);
  if r.kind='customer' then
   insert into budget_v2.customers(name,phone,approved_email,relationship_started_on)
   values(doc->>'name',doc->>'phone',doc->>'approved_email',(doc->>'relationship_started_on')::date)
   on conflict (project_budget_live.customer_identity(name)) do nothing returning id into new_id;
   if new_id is null then select c.id into strict new_id from budget_v2.customers c where project_budget_live.customer_identity(c.name)=project_budget_live.customer_identity(doc->>'name');end if;
   insert into budget_v2.department_customers(department_id,customer_id) values(r.department_id,new_id) on conflict do nothing;
  elsif r.kind='project' then
   insert into budget_v2.projects(name,customer_id,department_id,status,start_date,end_date,billing_type,delivery_date,final_payment_date,cost_category) values(doc->>'name',(doc->>'customer_id')::bigint,r.department_id,'planned',(doc->>'start_date')::date,(doc->>'end_date')::date,doc->>'billing_type',(doc->>'delivery_date')::date,(doc->>'final_payment_date')::date,doc->>'cost_category') returning id into new_id;
   insert into budget_v2.project_departments(project_id,department_id) values(new_id,r.department_id) on conflict do nothing;
  else
   insert into budget_v2.orders(project_id,customer_id,primary_department_id,code,order_number,billing_type,start_date,end_date,contract_value,client_po_date)
    values((doc->>'project_id')::bigint,(doc->>'customer_id')::bigint,r.department_id,doc->>'code',doc->>'order_number',doc->>'billing_type',(doc->>'start_date')::date,(doc->>'end_date')::date,(doc->>'contract_value')::numeric,(doc->>'client_po_date')::date) returning id into new_id;
   insert into budget_v2.order_departments(order_id,project_id,department_id) values(new_id,(doc->>'project_id')::bigint,r.department_id) on conflict do nothing;
  end if;
  end if;
  update project_budget_live.master_requests set state='approved',finance_reviewer=actor,canonical_id=new_id,pras_linked=case when r.kind='project' then pras_private.link_approved_shared_project(r.company_id,r.department_id,new_id) else null end,version=version+1 where id=p_id returning * into r;
 else raise exception 'Unexpected action' using errcode='22023';end if;
 return to_jsonb(r)-'expected_snapshot';
end;
$function$;

CREATE OR REPLACE FUNCTION workspace_operations_impl.project_budget_action(p_id uuid, p_version integer, p_action text, p_payload jsonb DEFAULT NULL::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE old project_budget_live.budgets; saved project_budget_live.budgets; doc jsonb; o record; ids bigint[]; current_ids bigint[]; source_id bigint; po_key text; ref text;
 has_record boolean; rights jsonb; co_id uuid; owner_id bigint; independent boolean; reference_customer bigint; reference_project bigint; reference_order bigint; project_ref record; order_ref record;
BEGIN
 PERFORM project_budget_live.workflow_actor_session();
 SELECT * INTO old FROM project_budget_live.budgets b WHERE b.id=p_id FOR UPDATE;has_record:=FOUND;
 IF has_record THEN
  current_ids:=project_budget_live.effective(old.department_ids,old.source_order_id);
  rights:=project_budget_live.workflow_assignment_state(old);
  co_id:=old.workflow_company_id;owner_id:=old.workflow_owner_department_id;
  IF old.stage='archived' OR rights->'mayView' IS DISTINCT FROM 'true'::jsonb THEN RAISE EXCEPTION 'Budget is not available' USING ERRCODE='42501'; END IF;
  IF p_version IS DISTINCT FROM old.version THEN RAISE EXCEPTION 'This budget changed in another session. Reload before saving.' USING ERRCODE='40001'; END IF;
 ELSIF p_action IS DISTINCT FROM 'save' OR p_version IS DISTINCT FROM 0 THEN RAISE EXCEPTION 'Budget is not available' USING ERRCODE='42501';
 END IF;
 IF p_action='save_actual_costs' THEN
  IF NOT has_record OR rights->'mayEnterActualCosts' IS DISTINCT FROM 'true'::jsonb THEN
   RAISE EXCEPTION 'Actual cost entry is not assigned for this approved budget' USING ERRCODE='42501';
  END IF;
  IF octet_length(p_payload::text)>1500000 THEN RAISE EXCEPTION 'Actual cost payload too large' USING ERRCODE='22023'; END IF;
  doc:=project_budget_live.patch_actuals_only(old.document,p_payload);
  ids:=project_budget_live.validate_document(doc,project_budget_live.shared_depts(old.source_order_id));
  IF NOT (ids <@ current_ids AND current_ids <@ ids) THEN RAISE EXCEPTION 'Actual costs cannot change the budget department scope' USING ERRCODE='42501'; END IF;
  PERFORM project_budget_live.replace_keys(p_id,doc);
  UPDATE project_budget_live.budgets SET document=doc,version=version+1,updated_at=clock_timestamp() WHERE id=p_id RETURNING * INTO saved;
 ELSIF p_action IN ('save_billing_actuals','save_rental_actuals','save_overhead_actuals') THEN
  IF NOT has_record OR rights->'mayEditOtherActuals' IS DISTINCT FROM 'true'::jsonb THEN
   RAISE EXCEPTION 'This actual entry section is not assigned for this budget' USING ERRCODE='42501';
  END IF;
  IF octet_length(p_payload::text)>1500000 THEN RAISE EXCEPTION 'Actuals payload too large' USING ERRCODE='22023'; END IF;
  IF p_action='save_billing_actuals' AND jsonb_typeof(p_payload)='array' THEN
   doc:=jsonb_set(old.document,'{data,actual,billing}',p_payload,true);
  ELSIF p_action='save_rental_actuals' AND jsonb_typeof(p_payload)='object'
    AND old.document->>'type'='Build & Operate / Monthly Rental' THEN
   doc:=jsonb_set(old.document,'{rentalActual}',p_payload,true);
  ELSIF p_action='save_overhead_actuals' AND jsonb_typeof(p_payload)='object'
    AND NOT EXISTS(select from jsonb_each_text(p_payload) x where
     x.key NOT IN ('admin','finance','reserve') OR coalesce(x.value,'!') !~ '^(|[0-9]{1,3}(\.[0-9]{1,4})?)$'
     OR CASE WHEN coalesce(x.value,'') ~ '^[0-9]{1,3}(\.[0-9]{1,4})?$' THEN x.value::numeric>100 ELSE false END)
  THEN
   doc:=jsonb_set(old.document,'{rates}',coalesce(old.document->'rates','{}'::jsonb)||jsonb_build_object('actual',p_payload),true);
  ELSE RAISE EXCEPTION 'This section only accepts its own actual fields' USING ERRCODE='22023';END IF;
  ids:=project_budget_live.validate_document(doc,project_budget_live.shared_depts(old.source_order_id));
  IF NOT (ids <@ current_ids AND current_ids <@ ids) THEN RAISE EXCEPTION 'Actuals cannot change the budget department scope' USING ERRCODE='42501'; END IF;
  PERFORM project_budget_live.replace_keys(p_id,doc);
  UPDATE project_budget_live.budgets SET document=doc,version=version+1,updated_at=clock_timestamp() WHERE id=p_id RETURNING * INTO saved;
 ELSIF p_action='save' THEN
  IF has_record AND (old.stage<>'draft' OR rights->'mayEdit' IS DISTINCT FROM 'true'::jsonb) THEN
   RAISE EXCEPTION 'Only the assigned initiator may edit a draft plan' USING ERRCODE='42501';
  END IF;
  IF NOT has_record THEN
   SELECT h.company_id,h.shared_department_id INTO co_id,owner_id FROM workspace_org_private.employee_home_org h WHERE h.user_id=auth.uid();
   co_id:=coalesce(nullif(p_payload->>'companyId','')::uuid,co_id);
   owner_id:=coalesce(nullif(p_payload->>'departmentId','')::bigint,project_budget_live.dept(p_payload->>'department'));
   IF NOT project_budget_live.master_scope(co_id,owner_id) OR NOT project_budget_live.workflow_role_allowed(co_id,owner_id,'entry','add') THEN
    RAISE EXCEPTION 'Initiator permission required in the primary department' USING ERRCODE='42501';
   END IF;
  END IF;
  IF p_id IS NULL OR jsonb_typeof(p_payload) IS DISTINCT FROM 'object' OR octet_length(p_payload::text)>1500000 THEN RAISE EXCEPTION 'Invalid budget payload'; END IF;
  ref:=CASE WHEN has_record THEN old.temporary_ref ELSE upper(p_payload->>'ref') END;
  doc:=p_payload - ARRAY['id','ref','sharedOrderId','version','workflow','updatedAt','mayEdit','maySubmit','mayView','mayReview','mayReviewSecond','mayApprove','mayReturn','mayEnterActualCosts','mayEditOtherActuals','mayViewReports','mayExportReports','mayReopen','mayArchive','createdBy','sample','approvedBudget','projectValueHeaderVersion','companyName','company','sourceCustomerId','sourceProjectId','sharedReferenceOrderId','independentReference','referenceCompanyName','referenceDepartmentName'];
  IF has_record AND (nullif(p_payload->>'companyId','')::uuid IS NOT NULL AND (p_payload->>'companyId')::uuid IS DISTINCT FROM co_id OR nullif(p_payload->>'departmentId','')::bigint IS NOT NULL AND (p_payload->>'departmentId')::bigint IS DISTINCT FROM owner_id) THEN
   RAISE EXCEPTION 'A saved budget cannot change its company or owner department' USING ERRCODE='42501';
  END IF;
  doc:=doc||jsonb_build_object('companyName',(select c.name from pras_private.companies c where c.id=co_id),'companyId',co_id,'departmentId',owner_id,'department',(select d.name from budget_v2.departments d where d.id=owner_id));
  IF NOT has_record OR old.document->>'projectValueHeaderVersion'='1' THEN
   doc:=doc||jsonb_build_object('projectValueHeaderVersion',1);
  END IF;
  IF coalesce(doc->>'type','') NOT IN ('Build & Operate / Monthly Rental','Industrial Construction & Fabrication','Local or Imported Supply','Technical Services') THEN RAISE EXCEPTION 'Choose a project type'; END IF;
  IF length(coalesce(doc->>'customer',''))>300 OR length(coalesce(doc->>'project',''))>300 THEN RAISE EXCEPTION 'Project and customer names are too long'; END IF;
  independent:=CASE WHEN has_record THEN old.reference_project_id IS NOT NULL ELSE
   nullif(p_payload->>'sourceProjectId','') IS NOT NULL OR nullif(p_payload->>'sourceCustomerId','') IS NOT NULL OR coalesce(p_payload->>'independentReference','false')='true' END;
  IF independent THEN
   reference_customer:=nullif(p_payload->>'sourceCustomerId','')::bigint;
   reference_project:=nullif(p_payload->>'sourceProjectId','')::bigint;
   IF has_record AND (reference_customer IS DISTINCT FROM old.reference_customer_id OR reference_project IS DISTINCT FROM old.reference_project_id) THEN
    RAISE EXCEPTION 'A saved independent budget retains its original shared project and customer' USING ERRCODE='42501';
   END IF;
   SELECT p.name project,c.name customer,d.name department,co.name company INTO project_ref
   FROM budget_v2.projects p JOIN budget_v2.customers c ON c.id=p.customer_id
   JOIN budget_v2.departments d ON d.id=p.department_id JOIN workspace_org_private.company_departments l ON l.shared_department_id=d.id
   JOIN pras_private.companies co ON co.id=l.company_id
   WHERE p.id=reference_project AND c.id=reference_customer AND project_budget_live.master_scope(l.company_id,d.id)
    AND EXISTS(SELECT FROM budget_v2.department_customers dc WHERE dc.customer_id=c.id AND dc.department_id=d.id)
   FOR SHARE OF p,c;
   IF NOT FOUND THEN RAISE EXCEPTION 'Choose a registered shared customer and project' USING ERRCODE='42501'; END IF;
   doc:=doc||jsonb_build_object('customer',project_ref.customer,'project',project_ref.project,
     'referenceCompanyName',project_ref.company,'referenceDepartmentName',project_ref.department);
   IF doc->>'orderStatus'='Purchase order received' THEN
    reference_order:=coalesce(nullif(p_payload->>'sharedReferenceOrderId','')::bigint,nullif(p_payload->>'sharedOrderId','')::bigint);
    IF nullif(p_payload->>'sharedReferenceOrderId','') IS NOT NULL AND nullif(p_payload->>'sharedOrderId','') IS NOT NULL
      AND (p_payload->>'sharedReferenceOrderId')::bigint IS DISTINCT FROM (p_payload->>'sharedOrderId')::bigint THEN
       RAISE EXCEPTION 'Conflicting shared purchase order references';
    END IF;
    SELECT ord.order_number,ord.code erp_code,d.name department,co.name company INTO order_ref
    FROM budget_v2.orders ord JOIN budget_v2.projects p ON p.id=ord.project_id
    JOIN budget_v2.departments d ON d.id=coalesce(ord.primary_department_id,p.department_id)
    JOIN workspace_org_private.company_departments l ON l.shared_department_id=d.id JOIN pras_private.companies co ON co.id=l.company_id
    WHERE ord.id=reference_order AND ord.project_id=reference_project AND coalesce(ord.customer_id,p.customer_id)=reference_customer
     AND project_budget_live.master_scope(l.company_id,d.id) AND nullif(btrim(ord.order_number),'') IS NOT NULL
    FOR SHARE OF ord;
    IF NOT FOUND THEN RAISE EXCEPTION 'Choose the shared purchase order belonging to the selected project and customer' USING ERRCODE='42501'; END IF;
    PERFORM project_budget_live.dt(doc->>'poDate');
    doc:=doc||jsonb_build_object('po',order_ref.order_number,'clientPurchaseRequestNumber',order_ref.erp_code,
     'referenceCompanyName',order_ref.company,'referenceDepartmentName',order_ref.department);
   ELSIF doc->>'orderStatus'='Preliminary — awaiting purchase order' THEN
    doc:=doc||jsonb_build_object('po','','poDate','','clientPurchaseRequestNumber',ref);
   ELSE RAISE EXCEPTION 'Choose a valid purchase order status'; END IF;
   IF has_record AND old.reference_order_id IS NOT NULL AND old.reference_order_id IS DISTINCT FROM reference_order THEN
    RAISE EXCEPTION 'The linked shared client purchase order cannot be changed';
   END IF;
  ELSIF doc->>'orderStatus'='Purchase order received' THEN
   source_id:=nullif(p_payload->>'sharedOrderId','')::bigint;
   SELECT a.order_number,p.name project,coalesce(c.name,'') customer,d.name department,d.id shared_department,a.contract_value,a.code erp_code INTO o
   FROM budget_v2.orders a JOIN budget_v2.projects p ON p.id=a.project_id JOIN budget_v2.departments d ON d.id=coalesce(a.primary_department_id,p.department_id)
   LEFT JOIN budget_v2.customers c ON c.id=coalesce(a.customer_id,p.customer_id) WHERE a.id=source_id;
   IF NOT FOUND OR project_budget_live.norm(o.order_number)='' OR o.shared_department IS DISTINCT FROM owner_id
     OR EXISTS(select 1 from unnest(project_budget_live.shared_depts(source_id)) q(id)
       where (select count(*) from workspace_org_private.company_departments d where d.shared_department_id=q.id)<>1
          or not exists(select 1 from workspace_org_private.company_departments d where d.shared_department_id=q.id and d.company_id=co_id)) THEN RAISE EXCEPTION 'Choose an accessible client purchase order from Shared Data' USING ERRCODE='42501'; END IF;
   PERFORM project_budget_live.dt(doc->>'poDate');
   IF o.contract_value IS NOT NULL AND o.contract_value>0 AND nullif(btrim(doc->>'projectValueBeforeVat'),'') IS NOT NULL THEN
    IF (doc->>'projectValueBeforeVat') !~ '^[0-9]{1,15}(\.[0-9]{1,2})?$' THEN
      RAISE EXCEPTION 'Invalid project value excluding VAT' USING ERRCODE='22023';
    ELSIF (doc->>'projectValueBeforeVat')::numeric<>o.contract_value THEN
      RAISE EXCEPTION 'Value excluding VAT must match the registered client purchase order';
    END IF;
   END IF;
   po_key:=project_budget_live.norm(o.order_number);
   doc:=doc||jsonb_build_object('po',o.order_number,'customer',o.customer,'project',o.project,'department',o.department,'clientPurchaseRequestNumber',o.erp_code);
  ELSIF doc->>'orderStatus'='Preliminary — awaiting purchase order' THEN
   IF has_record AND old.source_order_id IS NOT NULL THEN RAISE EXCEPTION 'A linked client purchase order cannot be removed from this budget'; END IF;
   doc:=doc||jsonb_build_object('po','','poDate','','clientPurchaseRequestNumber',ref);
  ELSE RAISE EXCEPTION 'Choose a valid purchase order status'; END IF;
  IF btrim(coalesce(doc->>'customer',''))='' OR btrim(coalesce(doc->>'project',''))='' THEN RAISE EXCEPTION 'Customer and project are required'; END IF;
  IF project_budget_live.dt(doc->>'projectEnd')<project_budget_live.dt(doc->>'projectStart') OR project_budget_live.num(doc->>'advancePct')+project_budget_live.num(doc->>'retentionPct')>100 THEN RAISE EXCEPTION 'Project dates or budget rates are invalid'; END IF;
  ids:=project_budget_live.validate_document(doc,CASE WHEN independent THEN ARRAY[owner_id] ELSE project_budget_live.shared_depts(source_id) END);
  IF independent AND ids IS DISTINCT FROM ARRAY[owner_id] THEN
    RAISE EXCEPTION 'Enter costs only for this budget owner department; use separate budgets for the other departments' USING ERRCODE='42501';
  END IF;
  IF project_budget_live.dept(doc->>'department') IS DISTINCT FROM owner_id
   OR (owner_id=any(ids)) IS DISTINCT FROM true
   OR NOT project_budget_live.workflow_allowed_for_all(co_id,ids,'entry',CASE WHEN has_record THEN 'edit' ELSE 'add' END) THEN
    RAISE EXCEPTION 'Initiator access is required in every department on this budget' USING ERRCODE='42501';
  END IF;
  IF has_record AND old.source_order_id IS NOT NULL AND old.source_order_id IS DISTINCT FROM source_id THEN RAISE EXCEPTION 'The linked client purchase order cannot be changed'; END IF;
  IF has_record THEN
   IF doc->'data'->'actual' IS DISTINCT FROM old.document->'data'->'actual'
     OR doc->'rates'->'actual' IS DISTINCT FROM old.document->'rates'->'actual'
     OR doc->'rentalActual' IS DISTINCT FROM old.document->'rentalActual' THEN
    RAISE EXCEPTION 'Use the separately assigned Actual Costs action' USING ERRCODE='42501';
   END IF;
   UPDATE project_budget_live.budgets SET document=doc,source_order_id=source_id,order_key=po_key,reference_customer_id=reference_customer,reference_project_id=reference_project,reference_order_id=reference_order,department_ids=ids,version=version+1,updated_at=clock_timestamp() WHERE id=p_id RETURNING * INTO saved;
  ELSE
   IF EXISTS(select from jsonb_each(coalesce(doc->'data'->'actual','{}'::jsonb)) e
     where jsonb_typeof(e.value)<>'array' or case when jsonb_typeof(e.value)='array' then jsonb_array_length(e.value) else 0 end>0)
    OR EXISTS(select from jsonb_each_text(coalesce(doc->'rates'->'actual','{}'::jsonb)) e where coalesce(e.value,'') not in ('','0','0.0','0.00'))
    OR (doc ? 'rentalActual' AND doc->'rentalActual' NOT IN ('{}'::jsonb,'null'::jsonb)) THEN
    RAISE EXCEPTION 'Create the plan without actual costs or billing' USING ERRCODE='42501';
   END IF;
   INSERT INTO project_budget_live.budgets(id,temporary_ref,source_order_id,order_key,department_ids,document,workflow_company_id,workflow_owner_department_id,reference_customer_id,reference_project_id,reference_order_id)
    VALUES(p_id,ref,source_id,po_key,ids,doc,co_id,owner_id,reference_customer,reference_project,reference_order) RETURNING * INTO saved;
  END IF;
  PERFORM project_budget_live.replace_keys(p_id,doc);
 ELSE
  IF p_action='submit' AND rights->'maySubmit'='true'::jsonb THEN
    IF old.document->>'orderStatus'='Purchase order received' AND project_budget_live.dt(old.document->>'poDate') IS NULL THEN
      RAISE EXCEPTION 'Enter the client purchase order date before submitting for review';
    END IF;
    IF old.document->>'projectValueHeaderVersion'='1' AND
      (nullif(btrim(old.document->>'projectValueBeforeVat'),'') IS NULL OR nullif(btrim(old.document->>'projectValueAfterVat'),'') IS NULL) THEN
      RAISE EXCEPTION 'Enter both project values (excluding and including VAT) before submitting';
    END IF;
    IF NOT EXISTS(SELECT 1 FROM jsonb_each(old.document->'data'->'plan') j WHERE j.key<>'billing' AND jsonb_array_length(j.value)>0) THEN RAISE EXCEPTION 'Save planned costs before submitting'; END IF;
    UPDATE project_budget_live.budgets SET stage='submitted',submitted_by=auth.uid(),reviewed_by=NULL,procurement_reviewed_by=NULL,approved_by=NULL WHERE id=p_id;
   ELSIF p_action='review' AND rights->'mayReview'='true'::jsonb THEN
    UPDATE project_budget_live.budgets SET stage='reviewed',reviewed_by=auth.uid() WHERE id=p_id;
   ELSIF p_action='review_second' AND rights->'mayReviewSecond'='true'::jsonb THEN
    UPDATE project_budget_live.budgets SET stage='procurement_reviewed',procurement_reviewed_by=auth.uid() WHERE id=p_id;
   ELSIF p_action='approve' AND rights->'mayApprove'='true'::jsonb THEN
    UPDATE project_budget_live.budgets SET stage='approved',approved_by=auth.uid() WHERE id=p_id;
   ELSIF p_action='return' AND rights->'mayReturn'='true'::jsonb THEN
    UPDATE project_budget_live.budgets SET
     stage=CASE old.stage WHEN 'procurement_reviewed' THEN 'reviewed' WHEN 'reviewed' THEN 'submitted' ELSE 'draft' END,
     submitted_by=CASE WHEN old.stage='submitted' THEN NULL ELSE old.submitted_by END,
     reviewed_by=CASE WHEN old.stage='procurement_reviewed' THEN old.reviewed_by ELSE NULL END,
     procurement_reviewed_by=NULL,approved_by=NULL WHERE id=p_id;
   ELSIF p_action='reopen' AND rights->'mayReopen'='true'::jsonb THEN
    UPDATE project_budget_live.budgets SET stage='draft',submitted_by=NULL,reviewed_by=NULL,procurement_reviewed_by=NULL,approved_by=NULL WHERE id=p_id;
   ELSIF p_action='archive' AND rights->'mayArchive'='true'::jsonb THEN
    UPDATE project_budget_live.budgets SET stage='archived',source_order_id=NULL,order_key=NULL WHERE id=p_id;
    DELETE FROM project_budget_live.detail_keys WHERE budget_id=p_id;
  ELSE RAISE EXCEPTION 'This workflow action is not available to this user' USING ERRCODE='42501';
  END IF;
  UPDATE project_budget_live.budgets SET version=version+1,updated_at=clock_timestamp() WHERE id=p_id RETURNING * INTO saved;
 END IF;
 INSERT INTO project_budget_live.events(budget_id,version,action,snapshot) VALUES(p_id,saved.version,p_action,CASE WHEN p_action IN ('approve','archive') THEN saved.document END);
 RETURN project_budget_live.pack(saved);
END $function$;

-- The merge is a live, read-only report; never copies or updates a budget.
CREATE FUNCTION public.project_budget_merge_preview(p_ids uuid[],p_approved_only boolean DEFAULT true) RETURNS jsonb
 LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path TO '' AS $function$
DECLARE selected_count integer; reference_count integer; result jsonb;
BEGIN
 PERFORM project_budget_live.workflow_actor_session();
 IF p_approved_only IS NULL OR cardinality(p_ids) IS NULL OR cardinality(p_ids) NOT BETWEEN 2 AND 50
  OR (SELECT count(DISTINCT id) FROM unnest(p_ids) id)<>cardinality(p_ids) THEN
  RAISE EXCEPTION 'Select 2 to 50 distinct budgets' USING ERRCODE='22023';
 END IF;
 SELECT count(*),count(DISTINCT x.reference_key),coalesce(jsonb_agg(project_budget_live.pack(x.b) ORDER BY (x.b).id),'[]'::jsonb)
 INTO selected_count,reference_count,result
 FROM (
  SELECT b,
   CASE WHEN coalesce(b.reference_order_id,b.source_order_id) IS NOT NULL THEN 'po:'||coalesce(b.reference_order_id,b.source_order_id)::text
    WHEN b.reference_customer_id IS NOT NULL AND b.reference_project_id IS NOT NULL THEN 'estimate:'||b.reference_customer_id::text||':'||b.reference_project_id::text END reference_key
  FROM project_budget_live.budgets b WHERE b.id=ANY(p_ids) AND b.stage<>'archived' AND (NOT p_approved_only OR b.stage='approved')
   AND project_budget_live.workflow_assignment_state(b)->'mayViewReports'='true'::jsonb
 ) x WHERE x.reference_key IS NOT NULL;
 IF selected_count<>cardinality(p_ids) THEN
  RAISE EXCEPTION 'Every selected budget must be report-authorized and, for approved consolidation, separately approved' USING ERRCODE='42501';
 END IF;
 IF reference_count<>1 THEN RAISE EXCEPTION 'Select budgets sharing the same client order or preliminary project' USING ERRCODE='22023'; END IF;
 RETURN jsonb_build_object('records',result);
END
$function$;
REVOKE ALL ON FUNCTION public.project_budget_merge_preview(uuid[],boolean) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.project_budget_merge_preview(uuid[],boolean) TO authenticated;

CREATE OR REPLACE FUNCTION project_budget_live.replace_keys(p_id uuid, doc jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE l text; k text; r jsonb; rows jsonb; amount numeric; key_value text; independent boolean;
BEGIN
 SELECT (b.reference_project_id IS NOT NULL) INTO independent FROM project_budget_live.budgets b WHERE b.id=p_id;
 DELETE FROM project_budget_live.detail_keys WHERE budget_id=p_id;
 FOR l IN SELECT unnest(ARRAY['plan','actual']) LOOP
  FOR k,rows IN SELECT key,value FROM jsonb_each(doc->'data'->l) WHERE key<>'billing' LOOP
   FOR r IN SELECT value FROM jsonb_array_elements(rows) WHERE value->>'mode'='Detailed' LOOP
    IF project_budget_live.norm(CASE l WHEN 'actual' THEN r->>'source' ELSE r->>'lineRef' END)<>'' THEN
     amount:=project_budget_live.amount(k,r);
     key_value:=project_budget_live.detail_key(l,k,r,amount);
     -- Planned lines belong to their independent budget. Actual posting deduplication stays global.
     IF independent AND l='plan' THEN key_value:=p_id::text||':'||key_value; END IF;
     INSERT INTO project_budget_live.detail_keys VALUES (p_id,key_value);
    END IF;
   END LOOP;
  END LOOP;
 END LOOP;
EXCEPTION WHEN unique_violation THEN RAISE EXCEPTION 'A detailed cost duplicates reference, date, description, category and amount' USING ERRCODE='23505';
END $function$;
