-- Company/department choices reflect existing company-specific Budget grants; no grants or data changes.
CREATE FUNCTION project_budget_live.editor_companies() RETURNS jsonb
 LANGUAGE sql STABLE SET search_path TO '' AS $function$
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',c.id,'name',c.name,'departments',
  (SELECT coalesce(jsonb_agg(jsonb_build_object('id',d.id,'name',d.name,
   'can_create_budget',project_budget_live.master_scope(c.id,d.id) AND project_budget_live.workflow_role_allowed(c.id,d.id,'entry','add'),
   'can_edit_budget',project_budget_live.master_scope(c.id,d.id) AND project_budget_live.workflow_role_allowed(c.id,d.id,'entry','edit'),
   'can_start',project_budget_live.master_scope(c.id,d.id) AND project_budget_live.workflow_role_allowed(c.id,d.id,'entry','add') AND project_budget_live.workflow_role_allowed(c.id,d.id,'entry','submit'),
   'can_edit',project_budget_live.master_scope(c.id,d.id) AND project_budget_live.workflow_role_allowed(c.id,d.id,'entry','edit') AND project_budget_live.workflow_role_allowed(c.id,d.id,'entry','submit')) ORDER BY d.name,d.id),'[]'::jsonb)
   FROM workspace_org_private.company_departments l JOIN budget_v2.departments d ON d.id=l.shared_department_id WHERE l.company_id=c.id)) ORDER BY c.name,c.id),'[]'::jsonb)
 FROM pras_private.companies c
 WHERE EXISTS(SELECT FROM workspace_org_private.company_departments l WHERE l.company_id=c.id
 AND project_budget_live.master_scope(c.id,l.shared_department_id) AND
 (project_budget_live.workflow_role_allowed(c.id,l.shared_department_id,'entry','add') OR project_budget_live.workflow_role_allowed(c.id,l.shared_department_id,'entry','edit')))
$function$;
REVOKE ALL ON FUNCTION project_budget_live.editor_companies() FROM PUBLIC,anon,authenticated;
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
 'revisable_projects',case when can_edit then (select coalesce(jsonb_agg(jsonb_build_object('id',p.id,'name',p.name,'department_id',p.department_id,'start_date',p.start_date,'end_date',p.end_date,'delivery_date',p.delivery_date,'final_payment_date',p.final_payment_date) order by p.name),'[]') from budget_v2.projects p where p.department_id=any(edit_depts) and exists(select from budget_v2.department_customers m where m.customer_id=p.customer_id and m.department_id=p.department_id) and not exists(select from budget_v2.orders o where o.project_id=p.id)) else '[]'::jsonb end,
 'revisable_cprs',case when can_edit then (select coalesce(jsonb_agg(jsonb_build_object('id',o.id,'name',o.order_number,'department_id',o.primary_department_id,'start_date',o.start_date,'end_date',o.end_date) order by o.order_number),'[]') from budget_v2.orders o where o.primary_department_id=any(edit_depts) and exists(select from budget_v2.department_customers m where m.customer_id=o.customer_id and m.department_id=o.primary_department_id) and not exists(select from project_budget_live.budgets q where q.source_order_id=o.id)) else '[]'::jsonb end,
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
 order by r.created_at desc limit 100) x));
end;
$function$;

CREATE OR REPLACE FUNCTION public.project_budget_master_submit(p_id uuid, p_kind text, p_data jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare co uuid; dept bigint; doc jsonb; r project_budget_live.master_requests; new_id bigint; inserted boolean;
begin
 perform budget_v2.require_operations_identity();perform project_budget_live.workflow_actor_session();
 select h.company_id,h.shared_department_id into co,dept from workspace_org_private.employee_home_org h where h.user_id=auth.uid();
 co:=coalesce(nullif(p_data->>'company_id','')::uuid,co);
 dept:=coalesce(nullif(p_data->>'department_id','')::bigint,dept);
 if not project_budget_live.master_scope(co,dept) or not project_budget_live.workflow_role_allowed(co,dept,'entry','add') or not project_budget_live.workflow_role_allowed(co,dept,'entry','submit') then raise exception 'Assigned initiator add and submit permissions required' using errcode='42501';end if;
 doc:=project_budget_live.master_payload(co,dept,p_kind,p_data-ARRAY['department_id','company_id']);
 insert into project_budget_live.master_requests(id,company_id,department_id,kind,payload,created_by) values(p_id,co,dept,p_kind,doc,auth.uid()) on conflict(id) do nothing;
 inserted:=found;
 select * into r from project_budget_live.master_requests where id=p_id for update;
 if (r.created_by,r.company_id,r.department_id,r.kind,r.payload,r.target_id) is distinct from (auth.uid(),co,dept,p_kind,doc,null::bigint) then raise exception 'Request ID already used' using errcode='23505';end if;
 if inserted and r.kind='cpr' then
  perform pg_advisory_xact_lock(hashtextextended(co::text||':'||(doc->>'project_id')||':cpr',0));
  if exists(select from budget_v2.orders o where o.project_id=(doc->>'project_id')::bigint and (lower(btrim(o.order_number))=lower(btrim(doc->>'order_number')) or upper(o.code)=upper(doc->>'code')))
   or exists(select from project_budget_live.master_requests q where q.id<>p_id and q.company_id=co and q.kind='cpr' and q.state in ('department','finance','returned') and q.target_id is null
     and q.payload->>'project_id'=doc->>'project_id' and (lower(btrim(q.payload->>'order_number'))=lower(btrim(doc->>'order_number')) or upper(q.payload->>'code')=upper(doc->>'code'))) then
   raise exception 'This purchase order or ERP code already exists for this project. Select the existing record or follow its pending request.' using errcode='23505';
  end if;
 end if;
 if inserted and r.state='department' and r.version=1 and r.kind in ('customer','project','cpr')
    and r.department_reviewer is null and r.finance_reviewer is null then
  if r.kind='customer' then
   insert into budget_v2.customers(name,phone,approved_email,relationship_started_on)
    values(doc->>'name',doc->>'phone',doc->>'approved_email',(doc->>'relationship_started_on')::date)
    on conflict (project_budget_live.customer_identity(name)) do nothing returning id into new_id;
   if new_id is null then select c.id into strict new_id from budget_v2.customers c where project_budget_live.customer_identity(c.name)=project_budget_live.customer_identity(doc->>'name');end if;
   insert into budget_v2.department_customers(department_id,customer_id) values(dept,new_id) on conflict do nothing;
  elsif r.kind='project' then
   perform pg_advisory_xact_lock(hashtextextended(co::text||':'||dept::text||':'||(doc->>'customer_id')||':'||lower(btrim(doc->>'name')),0));
   if exists(select from budget_v2.projects p where p.department_id=dept and p.customer_id=(doc->>'customer_id')::bigint and lower(btrim(p.name))=lower(btrim(doc->>'name'))) then raise exception 'Project already exists; select it from the list' using errcode='23505';end if;
   insert into budget_v2.projects(name,customer_id,department_id,status,start_date,end_date,billing_type,delivery_date,final_payment_date,cost_category)
    values(doc->>'name',(doc->>'customer_id')::bigint,dept,'planned',(doc->>'start_date')::date,(doc->>'end_date')::date,doc->>'billing_type',(doc->>'delivery_date')::date,(doc->>'final_payment_date')::date,doc->>'cost_category') returning id into new_id;
   insert into budget_v2.project_departments(project_id,department_id) values(new_id,dept) on conflict do nothing;
  else
   insert into budget_v2.orders(project_id,customer_id,primary_department_id,code,order_number,billing_type,start_date,end_date,contract_value,client_po_date)
    values((doc->>'project_id')::bigint,(doc->>'customer_id')::bigint,dept,doc->>'code',doc->>'order_number',doc->>'billing_type',(doc->>'start_date')::date,(doc->>'end_date')::date,(doc->>'contract_value')::numeric,(doc->>'client_po_date')::date) returning id into new_id;
   insert into budget_v2.order_departments(order_id,project_id,department_id) values(new_id,(doc->>'project_id')::bigint,dept) on conflict do nothing;
  end if;
  update project_budget_live.master_requests set state='approved',registered_directly=true,canonical_id=new_id,
   pras_linked=case when r.kind='project' then pras_private.link_approved_shared_project(co,dept,new_id) else null end,
   version=version+1 where id=p_id returning * into r;
 end if;
 return to_jsonb(r)-'expected_snapshot';
end;
$function$;

CREATE OR REPLACE FUNCTION public.project_budget_master_revise(p_id uuid, p_kind text, p_target bigint, p_data jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare co uuid;dept bigint;doc jsonb;snapshot jsonb;r project_budget_live.master_requests;
begin
 perform budget_v2.require_operations_identity();perform project_budget_live.workflow_actor_session();
 if p_kind='project' then select p.department_id into dept from budget_v2.projects p where p.id=p_target;
 elsif p_kind='cpr' then select o.primary_department_id into dept from budget_v2.orders o where o.id=p_target;
 else raise exception 'Unknown revision type' using errcode='22023';end if;
 select l.company_id into co from workspace_org_private.company_departments l where l.shared_department_id=dept and project_budget_live.master_scope(l.company_id,dept);
 if co is null or not project_budget_live.master_scope(co,dept) or not project_budget_live.workflow_role_allowed(co,dept,'entry','edit') or not project_budget_live.workflow_role_allowed(co,dept,'entry','submit') then raise exception 'Assigned edit and submit permissions required' using errcode='42501';end if;
 doc:=project_budget_live.master_revision_payload(p_kind,p_data);
 snapshot:=project_budget_live.master_revision_snapshot(p_kind,p_target,dept);
 if snapshot is null then raise exception 'Scoped canonical record not found' using errcode='42501';end if;
 if not exists(select from budget_v2.department_customers c where c.department_id=dept and c.customer_id=(snapshot->>'customer_id')::bigint) then raise exception 'Customer is not assigned to this department' using errcode='42501';end if;
 insert into project_budget_live.master_requests(id,company_id,department_id,kind,payload,created_by,target_id,expected_snapshot)
  values(p_id,co,dept,p_kind,doc,auth.uid(),p_target,snapshot) on conflict(id) do nothing;
 select * into r from project_budget_live.master_requests where id=p_id;
 if (r.created_by,r.company_id,r.department_id,r.kind,r.payload,r.target_id) is distinct from (auth.uid(),co,dept,p_kind,doc,p_target) then raise exception 'Request ID already used' using errcode='23505';end if;
 return to_jsonb(r)-'expected_snapshot';
end;
$function$;

CREATE OR REPLACE FUNCTION public.project_budget_master_resubmit(p_id uuid, p_version integer, p_data jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r project_budget_live.master_requests;doc jsonb;
begin
 perform budget_v2.require_operations_identity();perform project_budget_live.workflow_actor_session();
 select * into r from project_budget_live.master_requests where id=p_id for update;
 if not found or r.state<>'returned' or r.created_by<>auth.uid()
 or not project_budget_live.master_scope(r.company_id,r.department_id)
 or not project_budget_live.workflow_role_allowed(r.company_id,r.department_id,'entry',case when r.target_id is null then 'add' else 'edit' end)
 or not project_budget_live.workflow_role_allowed(r.company_id,r.department_id,'entry','submit') then raise exception 'Returned request unavailable' using errcode='42501';end if;
 if p_version is distinct from r.version then raise exception 'Stale request version' using errcode='40001';end if;
 if r.target_id is null then doc:=project_budget_live.master_payload(r.company_id,r.department_id,r.kind,p_data);
 else
  if project_budget_live.master_revision_snapshot(r.kind,r.target_id,r.department_id) is distinct from r.expected_snapshot then raise exception 'Canonical record changed; submit a new revision' using errcode='40001';end if;
  doc:=project_budget_live.master_revision_payload(r.kind,p_data);
 end if;
 update project_budget_live.master_requests set payload=doc, state='department',return_reason=null,department_reviewer=null,finance_reviewer=null,version=version+1 where id=p_id returning * into r;
 return to_jsonb(r)-'expected_snapshot';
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
 return jsonb_build_object('access',caps,'departments',depts,'orders',orders,'companies',project_budget_live.editor_companies(),'company_id',co_id,'company',(select c.name from pras_private.companies c where c.id=co_id));
end
$function$;

CREATE OR REPLACE FUNCTION workspace_operations_impl.project_budget_action(p_id uuid, p_version integer, p_action text, p_payload jsonb DEFAULT NULL::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE old project_budget_live.budgets; saved project_budget_live.budgets; doc jsonb; o record; ids bigint[]; current_ids bigint[]; source_id bigint; po_key text; ref text;
 has_record boolean; rights jsonb; co_id uuid; owner_id bigint;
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
  doc:=p_payload - ARRAY['id','ref','sharedOrderId','version','workflow','updatedAt','mayEdit','maySubmit','mayView','mayReview','mayReviewSecond','mayApprove','mayReturn','mayEnterActualCosts','mayEditOtherActuals','mayViewReports','mayExportReports','mayReopen','mayArchive','createdBy','sample','approvedBudget','projectValueHeaderVersion','companyName','company'];
  IF has_record AND (nullif(p_payload->>'companyId','')::uuid IS NOT NULL AND (p_payload->>'companyId')::uuid IS DISTINCT FROM co_id OR nullif(p_payload->>'departmentId','')::bigint IS NOT NULL AND (p_payload->>'departmentId')::bigint IS DISTINCT FROM owner_id) THEN
   RAISE EXCEPTION 'A saved budget cannot change its company or owner department' USING ERRCODE='42501';
  END IF;
  doc:=doc||jsonb_build_object('companyName',(select c.name from pras_private.companies c where c.id=co_id),'companyId',co_id,'departmentId',owner_id,'department',(select d.name from budget_v2.departments d where d.id=owner_id));
  IF NOT has_record OR old.document->>'projectValueHeaderVersion'='1' THEN
   doc:=doc||jsonb_build_object('projectValueHeaderVersion',1);
  END IF;
  IF coalesce(doc->>'type','') NOT IN ('Build & Operate / Monthly Rental','Industrial Construction & Fabrication','Local or Imported Supply','Technical Services') THEN RAISE EXCEPTION 'Choose a project type'; END IF;
  IF length(coalesce(doc->>'customer',''))>300 OR length(coalesce(doc->>'project',''))>300 THEN RAISE EXCEPTION 'Project and customer names are too long'; END IF;
  IF doc->>'orderStatus'='Purchase order received' THEN
   source_id:=nullif(p_payload->>'sharedOrderId','')::bigint;
   SELECT a.order_number,p.name project,coalesce(c.name,'') customer,d.name department,d.id shared_department,a.contract_value,a.code erp_code INTO o
   FROM budget_v2.orders a JOIN budget_v2.projects p ON p.id=a.project_id JOIN budget_v2.departments d ON d.id=coalesce(a.primary_department_id,p.department_id)
   LEFT JOIN budget_v2.customers c ON c.id=coalesce(a.customer_id,p.customer_id) WHERE a.id=source_id;
   IF NOT FOUND OR project_budget_live.norm(o.order_number)='' OR o.shared_department IS DISTINCT FROM owner_id
     OR EXISTS(select 1 from unnest(project_budget_live.shared_depts(source_id)) q(id)
       where (select count(*) from workspace_org_private.company_departments d where d.shared_department_id=q.id)<>1
          or not exists(select 1 from workspace_org_private.company_departments d where d.shared_department_id=q.id and d.company_id=co_id)) THEN RAISE EXCEPTION 'Choose an accessible client purchase order from Shared Data' USING ERRCODE='42501'; END IF;
   IF project_budget_live.dt(doc->>'poDate') IS NULL THEN RAISE EXCEPTION 'Client purchase order date is required'; END IF;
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
  ids:=project_budget_live.validate_document(doc,project_budget_live.shared_depts(source_id));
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
   UPDATE project_budget_live.budgets SET document=doc,source_order_id=source_id,order_key=po_key,department_ids=ids,version=version+1,updated_at=clock_timestamp() WHERE id=p_id RETURNING * INTO saved;
  ELSE
   IF EXISTS(select from jsonb_each(coalesce(doc->'data'->'actual','{}'::jsonb)) e
     where jsonb_typeof(e.value)<>'array' or case when jsonb_typeof(e.value)='array' then jsonb_array_length(e.value) else 0 end>0)
    OR EXISTS(select from jsonb_each_text(coalesce(doc->'rates'->'actual','{}'::jsonb)) e where coalesce(e.value,'') not in ('','0','0.0','0.00'))
    OR (doc ? 'rentalActual' AND doc->'rentalActual' NOT IN ('{}'::jsonb,'null'::jsonb)) THEN
    RAISE EXCEPTION 'Create the plan without actual costs or billing' USING ERRCODE='42501';
   END IF;
   INSERT INTO project_budget_live.budgets(id,temporary_ref,source_order_id,order_key,department_ids,document,workflow_company_id,workflow_owner_department_id)
    VALUES(p_id,ref,source_id,po_key,ids,doc,co_id,owner_id) RETURNING * INTO saved;
  END IF;
  PERFORM project_budget_live.replace_keys(p_id,doc);
 ELSE
  IF p_action='submit' AND rights->'maySubmit'='true'::jsonb THEN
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
