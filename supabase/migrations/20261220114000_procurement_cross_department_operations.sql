begin;
-- PRICING SECTION
create function workspace_org_private.pricing_finance_company_duty(p_actor uuid,p_company uuid,p_department bigint,p_permission text)
returns boolean language sql stable set search_path='' as $finance$
 select coalesce(p_company=workspace_org_private.pricing_company_for_record(null,p_department)
  and p_permission in ('approve','return')
  and exists(select 1 from budget_v2.members m where m.user_id=p_actor and m.active and not m.system_admin and m.removed_at is null)
  and exists(select 1 from workspace_org_private.pricing_assignment_grants g join workspace_org_private.pricing_effective_assignments e
    on e.member=g.member and e.company_id=g.company_id and e.department_id=g.shared_department_id and e.role_code=g.role_code and e.permission_code=g.permission_code
    join budget_v2.departments d on d.id=g.shared_department_id
    where g.member=p_actor and g.company_id=p_company and g.role_code='approver' and g.permission_code=p_permission
      and lower(btrim(d.name))='financial'
      and workspace_org_private.pricing_company_for_record(null,d.id)=p_company),false)
$finance$;
revoke all on function workspace_org_private.pricing_finance_company_duty(uuid,uuid,bigint,text) from public,anon,authenticated;
create function workspace_org_private.pricing_cross_department_officer(p_actor uuid,p_company uuid,p_department bigint,p_permission text)
returns boolean language sql stable set search_path='' as $helper$
 select coalesce(p_company=workspace_org_private.pricing_company_for_record(null,p_department)
  and p_permission in ('add','edit','submit','issue')
  and exists(select 1 from budget_v2.members m where m.user_id=p_actor and m.active and not m.system_admin
    and not coalesce(m.finance_admin,false) and m.removed_at is null)
  and exists(select 1 from workspace_org_private.pricing_assignment_grants g
    join workspace_org_private.pricing_effective_assignments e on e.member=g.member and e.company_id=g.company_id
      and e.department_id=g.shared_department_id and e.role_code=g.role_code and e.permission_code=g.permission_code
    where g.member=p_actor and g.company_id=p_company and g.role_code='entry' and g.permission_code='add'
      and exists(select 1 from workspace_org_private.pricing_assignment_grants x
        join workspace_org_private.pricing_effective_assignments y on y.member=x.member and y.company_id=x.company_id
          and y.department_id=x.shared_department_id and y.role_code=x.role_code and y.permission_code=x.permission_code
        where x.member=g.member and x.company_id=g.company_id and x.shared_department_id=g.shared_department_id
          and x.role_code='entry' and x.permission_code=p_permission)),false)
$helper$;
revoke all on function workspace_org_private.pricing_cross_department_officer(uuid,uuid,bigint,text) from public,anon,authenticated;
create function workspace_org_private.pricing_comparison_catalog_department(d bigint)
returns boolean language sql stable set search_path='' as $catalog$
select budget_v2.can_access_pricing_department(d,'read') or
 (public.budget_v2_my_pricing_assignments() @> '[{"portal":"pricing","role_code":"entry","permission_code":"add"}]'::jsonb and workspace_org_private.pricing_cross_department_officer(auth.uid(),workspace_org_private.pricing_company_for_record(null,d),d,'add'))
$catalog$;
revoke all on function workspace_org_private.pricing_comparison_catalog_department(bigint) from public,anon,authenticated;

CREATE OR REPLACE FUNCTION workspace_org_private.pricing_has_scoped_action(p_actor uuid, p_company uuid, p_department bigint, p_portal text, p_role text, p_permission text)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 select coalesce(p_actor=auth.uid() and p_portal in ('pricing','budget')
  and p_company=workspace_org_private.pricing_company_for_record(null,p_department)
  and (public.budget_v2_my_pricing_assignments() @> jsonb_build_array(jsonb_build_object(
    'company_id',p_company,'portal',p_portal,'role_code',p_role,'permission_code',p_permission))
    or (p_portal='pricing' and p_role='reviewer' and p_permission='technical_review'
      and public.budget_v2_my_pricing_assignments() @> jsonb_build_array(jsonb_build_object(
       'company_id',p_company,'portal','pricing','role_code','project_manager','permission_code','technical_review'))))
  and ((p_portal='pricing' and p_role='entry' and p_permission='submit' and workspace_org_private.pricing_cross_department_officer(p_actor,p_company,p_department,p_permission)) or (p_portal='pricing' and p_role='approver' and workspace_org_private.pricing_finance_company_duty(p_actor,p_company,p_department,p_permission)) or exists (
   select 1 from workspace_org_private.pricing_workflow_leaves leaf
   join workspace_org_private.pricing_workflow_choices choice using(company_id,department_id,portal)
   join pras_private.departments d on d.id::text=leaf.department_id
   where leaf.member=p_actor and leaf.company_id=p_company and d.shared_id=p_department
    and leaf.portal=p_portal and (split_part(leaf.path,'/',4)=p_role
      or (p_portal='pricing' and p_role='reviewer' and p_permission='technical_review' and split_part(leaf.path,'/',4)='project_manager'))
    and split_part(leaf.path,'/',5)=p_permission
  )),false)
$function$;
CREATE OR REPLACE FUNCTION workspace_org_private.pricing_officer_can(p_company uuid, p_department text, p_permission text, p_status text, p_creator uuid, p_finance_outcome text, p_already_issued boolean)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
select coalesce(
  public.budget_v2_my_pricing_assignments() @> '[{"portal":"pricing"}]'::jsonb
  and case p_permission
   when 'add' then p_status='new' and p_creator=auth.uid()
   when 'edit' then p_status in ('draft','returned') and p_creator=auth.uid()
   when 'delete' then p_status in ('draft','returned') and p_creator=auth.uid()
   when 'issue' then p_status='approved' and p_finance_outcome='approved' and not p_already_issued
      and p_creator is not null
   else false end
  and (workspace_org_private.pricing_cross_department_officer(auth.uid(),p_company,(select d.shared_id from pras_private.departments d where d.id::text=p_department),p_permission) or exists (
    select 1 from workspace_org_private.pricing_workflow_leaves e where e.member=auth.uid()
    and e.portal='pricing' and e.company_id=p_company and e.department_id=p_department
    and split_part(e.path,'/',4)='entry' and split_part(e.path,'/',5)=p_permission
  )),false);
$function$;
CREATE OR REPLACE FUNCTION workspace_org_private.pricing_next_role_eligible(p_item bigint, p_stage text, p_candidate uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 with context as (
  select r.stage current_stage,r.recipient_id current_recipient,c.created_by owner,c.department_id source_department,
    c.project_id,i.target_department_id,
    workspace_org_private.pricing_company_for_record(c.project_id,c.department_id) company_id
  from budget_v2.pricing_items i join budget_v2.pricing_comparisons c on c.id=i.comparison_id
  join budget_v2.pricing_line_routes r on r.item_id=i.id and r.comparison_id=c.id
  where i.id=p_item and c.status='line_workflow' and r.recipient_id=auth.uid()
    and ((r.stage='project' and p_stage='purchasing') or (r.stage='purchasing' and p_stage='finance') or (r.stage='finance' and p_stage='issue'))
 ), scopes as (
  select c.*,
   case when p_stage='purchasing' then array[(
     select case when count(*)=1 then min(reg.shared_department_id) end
     from workspace_org_private.company_departments reg join budget_v2.departments d on d.id=reg.shared_department_id
     where reg.company_id=c.company_id and lower(btrim(d.name))='procurement')]
    else array[c.source_department,coalesce(c.target_department_id,c.source_department)] end recipient_departments
  from context c
 )
 select exists(
  select 1 from scopes s join budget_v2.members m on m.user_id=p_candidate and m.active and not m.system_admin and m.removed_at is null
   where s.company_id is not null and (p_stage='issue' or p_candidate<>s.owner) and p_candidate<>s.current_recipient
     and workspace_org_private.pricing_company_for_record(s.project_id,coalesce(s.target_department_id,s.source_department))=s.company_id
     and not exists (select from unnest(s.recipient_departments) requested(dept) where
        workspace_org_private.pricing_company_for_record(s.project_id,requested.dept) is distinct from s.company_id
        or (not ((p_stage='issue' and workspace_org_private.pricing_cross_department_officer(p_candidate,s.company_id,requested.dept,'issue')) or (p_stage='finance' and workspace_org_private.pricing_finance_company_duty(p_candidate,s.company_id,requested.dept,'approve'))) and not exists (
         select 1 from workspace_org_private.pricing_workflow_leaves leaf
         join workspace_org_private.pricing_workflow_choices available using(company_id,department_id,portal)
         join pras_private.departments d on d.id::text=leaf.department_id and d.shared_id=requested.dept
         where leaf.member=p_candidate and leaf.company_id=s.company_id and leaf.portal='pricing'
          and split_part(leaf.path,'/',4)=case p_stage when 'finance' then 'approver' when 'issue' then 'entry' else 'reviewer' end
          and split_part(leaf.path,'/',5)=case p_stage when 'finance' then 'approve' when 'issue' then 'issue' else 'review' end
        ))))
$function$;
CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pricing_master_data()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$ begin
 if not exists(select 1 from budget_v2.members m join budget_v2.pricing_members p using(user_id)
  where m.user_id=auth.uid() and m.active and p.active and p.can_read
  and (m.finance_admin and m.system_admin or exists(select 1 from budget_v2.member_department_access a where a.user_id=m.user_id and a.can_view))) and not (public.budget_v2_my_pricing_assignments() @> '[{"portal":"pricing","role_code":"entry","permission_code":"add"}]'::jsonb) then raise exception 'No department Supplier Pricing access';end if;
 return jsonb_build_object(
  'projects',(select coalesce(jsonb_agg(jsonb_build_object('id',p.id,'name',p.name,'customer_id',p.customer_id,'department_id',p.department_id) order by p.name),'[]'::jsonb) from budget_v2.projects p where workspace_org_private.pricing_comparison_catalog_department(p.department_id) or exists(select 1 from budget_v2.project_departments pd where pd.project_id=p.id and workspace_org_private.pricing_comparison_catalog_department(pd.department_id))),
  'customers',(select coalesce(jsonb_agg(jsonb_build_object('id',c.id,'name',c.name) order by c.name),'[]'::jsonb) from budget_v2.customers c where exists(select 1 from budget_v2.projects p where p.customer_id=c.id and (workspace_org_private.pricing_comparison_catalog_department(p.department_id) or exists(select 1 from budget_v2.project_departments pd where pd.project_id=p.id and workspace_org_private.pricing_comparison_catalog_department(pd.department_id)))) or exists(select 1 from budget_v2.department_customers dc where dc.customer_id=c.id and workspace_org_private.pricing_comparison_catalog_department(dc.department_id))),
  'departments',(select coalesce(jsonb_agg(jsonb_build_object('id',d.id,'name',d.name,'company_id',workspace_org_private.pricing_company_for_record(null,d.id)) order by d.name),'[]'::jsonb) from budget_v2.departments d where workspace_org_private.pricing_comparison_catalog_department(d.id)),
  'orders',(select coalesce(jsonb_agg(jsonb_build_object('id',o.id,'code',o.code,'project_id',o.project_id,'customer_id',o.customer_id,'department_id',o.primary_department_id) order by o.code),'[]'::jsonb) from budget_v2.orders o where workspace_org_private.pricing_comparison_catalog_department(coalesce(o.primary_department_id,(select p.department_id from budget_v2.projects p where p.id=o.project_id))) or exists(select 1 from budget_v2.order_departments od where od.order_id=o.id and workspace_org_private.pricing_comparison_catalog_department(od.department_id)))
 );
end $function$;
CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pricing_tender_catalog()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare master jsonb;
begin
 master:=public.budget_v2_pricing_master_data();
 return jsonb_build_object(
 'orders',coalesce((select jsonb_agg(j.value || jsonb_build_object('order_number',o.order_number,'department_ids',array(select distinct x.id from (select o.primary_department_id as id union all select od.department_id from budget_v2.order_departments od where od.order_id=o.id) x where x.id is not null and workspace_org_private.pricing_comparison_catalog_department(x.id))))
 from jsonb_array_elements(master->'orders') j join budget_v2.orders o on o.id=(j.value->>'id')::bigint),'[]'::jsonb),
 'items',coalesce((select jsonb_agg(jsonb_build_object('item_code',i.item_code,'description',i.description,'unit',i.unit,'main_group',g.name,'sub_group',s.name) order by i.item_code)
 from budget_v2.pricing_item_master i left join budget_v2.pricing_item_groups g on g.id=i.main_group_id left join budget_v2.pricing_item_groups s on s.id=i.sub_group_id where i.active and i.item_code is not null),'[]'::jsonb),
 'suppliers',coalesce((select jsonb_agg(s.name order by s.name) from budget_v2.pricing_suppliers s where s.is_active),'[]'::jsonb),
 'item_groups',coalesce((select jsonb_agg(jsonb_build_object('id',id,'name',name,'parent_group_id',parent_group_id) order by name)
 from budget_v2.pricing_item_groups where active),'[]'::jsonb));
end $function$;
CREATE OR REPLACE FUNCTION workspace_org_private.pricing_independent_visible(p_comparison bigint, p_download boolean)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 with scope as (
  select c.*,workspace_org_private.pricing_company_for_record(c.project_id,c.department_id) as company_id,
   array[c.department_id]||array(select distinct i.target_department_id from budget_v2.pricing_items i
       where i.comparison_id=c.id and i.target_department_id is not null)
   ||case when c.target_order_id is null then array[]::bigint[] else coalesce(project_budget_live.shared_depts(c.target_order_id),array[null]::bigint[]) end as departments
  from budget_v2.pricing_comparisons c where c.id=p_comparison
 )
 select exists(
  select 1 from scope c where c.company_id is not null and p_download is not null
   and not exists(select 1 from budget_v2.pricing_line_routes r
    where r.comparison_id=c.id and r.stage='project' and r.recipient_id=auth.uid())
   and not exists(select 1 from budget_v2.pricing_preliminary_reviews pr
    where pr.comparison_id=c.id and pr.recipient=auth.uid() and pr.recipient_role='project' and pr.state in ('in_review','awaiting_link'))
   and not exists(
     select 1 from unnest(c.departments) required(id)
     where workspace_org_private.pricing_company_for_record(c.project_id,required.id) is distinct from c.company_id
      or (not (not p_download and c.created_by=auth.uid() and public.budget_v2_my_pricing_assignments() @> '[{"portal":"pricing","role_code":"entry","permission_code":"add"}]'::jsonb and workspace_org_private.pricing_cross_department_officer(auth.uid(),c.company_id,required.id,'add')) and not exists(select 1 from jsonb_array_elements(public.budget_v2_my_pricing_assignments()) leaf
       where leaf->>'company_id'=c.company_id::text and leaf->>'department_id'=required.id::text
        and (leaf->>'permission_code'=case when p_download then 'export' else 'read' end
         or not p_download and c.created_by=auth.uid() and leaf->>'role_code'='entry'
           and leaf->>'permission_code' in('add','edit','submit'))))
   ))
$function$;
CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pricing_get_editable(p_comparison_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$ declare v_department bigint;begin
 select department_id into v_department from central_read.pricing_comparisons() where id=p_comparison_id;
 if v_department is null then
  select department_id into v_department from budget_v2.pricing_comparisons where id=p_comparison_id and created_by=auth.uid() and status in ('draft','returned');
 end if;
 if not coalesce(budget_v2.can_access_pricing_department(v_department,'edit'),false) and not (
  exists(select 1 from budget_v2.pricing_comparisons where id=p_comparison_id and created_by=auth.uid() and status in ('draft','returned') and department_id=v_department)
  and public.budget_v2_my_pricing_assignments() @> '[{"portal":"pricing","role_code":"entry","permission_code":"edit"}]'::jsonb
  and exists(select 1 from budget_v2.pricing_comparisons c where c.id=p_comparison_id and c.created_by=auth.uid() and c.status in ('draft','returned') and workspace_org_private.pricing_scope_matches(c.project_id,c.department_id,'edit',c.status,c.created_by,null,false))) then raise exception 'Department edit permission required';end if;
 return public.budget_v2_pricing_get_editable_unscoped(p_comparison_id);
end $function$;
CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pricing_save_supplier_terms(p_comparison_id bigint, p_terms jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$ declare v_department bigint;begin
 select department_id into v_department from budget_v2.pricing_comparisons where id=p_comparison_id and created_by=auth.uid() and status in('draft','returned');
 if v_department is null or (not coalesce(budget_v2.can_access_pricing_department(v_department,'edit'),false) and not (
  public.budget_v2_my_pricing_assignments() @> '[{"portal":"pricing","role_code":"entry","permission_code":"edit"}]'::jsonb
  and exists(select 1 from budget_v2.pricing_comparisons c where c.id=p_comparison_id and c.created_by=auth.uid() and c.status in ('draft','returned') and workspace_org_private.pricing_scope_matches(c.project_id,c.department_id,'edit',c.status,c.created_by,null,false)))) then raise exception 'Department edit permission required';end if;
 return public.budget_v2_pricing_save_supplier_terms_unscoped(p_comparison_id,p_terms);
end $function$;
CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pricing_my_comparisons()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$ declare j jsonb;begin
 if not exists(select 1 from budget_v2.pricing_members where user_id=auth.uid() and active and can_read) and not (public.budget_v2_my_pricing_assignments() @> '[{"portal":"pricing","role_code":"entry","permission_code":"add"}]'::jsonb) then raise exception 'Read permission required';end if;
 select coalesce(jsonb_agg(x.value||jsonb_build_object(
  'review_decision',c.review_decision,'review_recommendation',c.review_recommendation,
  'final_decision',c.final_decision,'final_decision_reason',c.final_decision_reason,
  'reviewed_at',c.reviewed_at,'final_decided_at',c.final_decided_at
 ) order by c.created_at desc),'[]'::jsonb) into j
 from jsonb_array_elements(public.budget_v2_pricing_my_comparisons_unscoped()) x(value)
 join central_read.pricing_comparisons() c on c.id=(x.value->>'id')::bigint
 where (budget_v2.can_access_pricing_department(c.department_id,'read') or (c.created_by=auth.uid() and public.budget_v2_my_pricing_assignments() @> '[{"portal":"pricing","role_code":"entry","permission_code":"add"}]'::jsonb and workspace_org_private.pricing_independent_visible(c.id,false)));
 return j;
end $function$;
CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pricing_my_submissions()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare actor uuid:=auth.uid(); submissions jsonb;
begin
 if not exists (
  select 1 from budget_v2.pricing_members p join budget_v2.members m using(user_id)
  where p.user_id=actor and p.active and m.active and p.can_read
    and (p.can_add or p.can_edit or m.system_admin)
 ) and not (public.budget_v2_my_pricing_assignments() @> '[{"portal":"pricing","role_code":"entry","permission_code":"add"}]'::jsonb) then raise exception 'Supplier Pricing data entry permission required' using errcode='42501'; end if;
 select coalesce(jsonb_agg(jsonb_build_object(
  'id',c.id,'comparison_no',c.comparison_no,'title',c.title,'submitted_at',c.submitted_at,
  'status',c.status,'review_decision',c.review_decision,'po_reference',rd.po_reference,
  'finance_outcome',rd.finance_outcome,'preliminary_at',rd.preliminary_at,
  'line_workflow_summary',case when rd.finance_note is not null then rd.finance_note else rd.purchasing_note end,
  'line_progress',coalesce(progress.by_stage,'{}'::jsonb),
  'line_progress_at',progress.latest_at,
  'line_recipients',coalesce(targets.names,'[]'::jsonb),
  'latest_revision',history.latest,
  'decision_note',case c.status
   when 'returned' then coalesce(c.return_reason,c.final_decision_reason,c.review_recommendation)
   when 'rejected' then c.final_decision_reason
   when 'pending_approval' then c.review_recommendation
  end
 ) order by c.submitted_at desc,c.id desc),'[]'::jsonb)
 into submissions
 from central_read.pricing_comparisons() c
 left join budget_v2.pricing_review_rounds rd on (rd.comparison_id,rd.submitted_at)=(c.id,c.submitted_at)
 left join lateral (
  select jsonb_object_agg(grouped.stage,grouped.item_count) as by_stage,max(grouped.updated_at) as latest_at
  from (
   select r.stage,count(*) as item_count,max(r.updated_at) as updated_at
   from budget_v2.pricing_line_routes r
   where r.comparison_id=c.id
   group by r.stage
  ) grouped
 ) progress on true
 left join lateral (
  select jsonb_agg(person.name order by person.name) as names
  from (
   select distinct coalesce(nullif(btrim(m.display_name),''),nullif(btrim(m.username),'')) as name
   from budget_v2.pricing_line_routes r
   join budget_v2.members m on m.user_id=r.recipient_id and m.active
   where r.comparison_id=c.id and r.stage in ('project','purchasing','finance','issue')
  ) person where person.name is not null
 ) targets on true
 left join lateral (
  select jsonb_build_object('id',r.id,'number',r.revision_no,'status',r.status) as latest
  from budget_v2.pricing_comparison_revisions r where r.comparison_id=c.id and r.creator_id=actor
  order by r.revision_no desc limit 1
 ) history on true
 where c.created_by=actor and c.submitted_at is not null
  and (budget_v2.can_access_pricing_department(c.department_id,'read') or (c.created_by=auth.uid() and public.budget_v2_my_pricing_assignments() @> '[{"portal":"pricing","role_code":"entry","permission_code":"add"}]'::jsonb and workspace_org_private.pricing_independent_visible(c.id,false)));
 return submissions;
end $function$;
CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pricing_workspace_list(p_scope text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare visible jsonb; result jsonb;
begin
 if p_scope is null or p_scope not in ('active','mine','submitted','archive','all','mine_all') then
  raise exception 'Choose Active, Mine, Submitted, Archive, All or Mine All';
 end if;
 if not exists(select 1 from budget_v2.members m join budget_v2.pricing_members p using(user_id)
   where m.user_id=auth.uid() and m.active and p.active and p.can_read) and not (public.budget_v2_my_pricing_assignments() @> '[{"portal":"pricing","role_code":"entry","permission_code":"add"}]'::jsonb) then
  raise exception 'Supplier Pricing read permission required' using errcode='42501';
 end if;
 if p_scope='all' and not budget_v2.pricing_workflow_supervisor(auth.uid()) then
  raise exception 'Workflow supervisor access is required for All Comparisons' using errcode='42501';
 end if;
 visible:=case when p_scope='submitted' then public.budget_v2_pricing_my_submissions() else public.budget_v2_pricing_my_comparisons() end;
 select coalesce(jsonb_agg(x.value||jsonb_build_object('created_by_current_user',c.created_by=auth.uid(),'is_preliminary',c.is_preliminary,'preliminary_review_state',pre.state,'current_recipients',coalesce(targets.names,'[]'::jsonb))||case when p_scope in ('all','mine_all')
   then budget_v2.pricing_current_comparison_progress(c.id,false) else '{}'::jsonb end
   ||case when p_scope='archive' then jsonb_build_object('archived_at',coalesce(closure.closed_at,modern.closed_at,c.approved_at,c.final_decided_at,c.updated_at),'po_issued',rd.issued_at is not null or exists(
     select 1 from budget_v2.pricing_line_routes issued where issued.comparison_id=c.id
      and issued.stage='completed' and issued.po_reference is not null),'closure_note',closure.note) else '{}'::jsonb end order by
   case when p_scope='archive' then coalesce(closure.closed_at,modern.closed_at,c.approved_at,c.final_decided_at,c.updated_at) end desc nulls last,
   x.ordinality),'[]'::jsonb)
 into result
 from jsonb_array_elements(visible) with ordinality x(value,ordinality)
 join central_read.pricing_comparisons() c on c.id=(x.value->>'id')::bigint
 left join budget_v2.pricing_preliminary_reviews pre on c.id=pre.comparison_id and c.is_preliminary
 left join budget_v2.pricing_review_rounds rd on (rd.comparison_id,rd.submitted_at)=(c.id,c.submitted_at)
 left join lateral (
   select jsonb_agg(jsonb_build_object('name',names.display,'sent_at',names.sent_at) order by names.display,names.sent_at) as names
   from (
    select coalesce(nullif(btrim(m.display_name),''),nullif(btrim(m.username),'')) as display,max(people.sent_at) as sent_at
    from (
     select pre.recipient as id,pre.updated_at as sent_at where pre.state='in_review'
     union all
     select r.recipient_id,r.updated_at from budget_v2.pricing_line_routes r
     where not c.is_preliminary and c.status='line_workflow' and r.comparison_id=c.id
       and r.stage in ('project','purchasing','finance','issue')
     union all
     select unnest(c.reviewer_ids),c.submitted_at where not c.is_preliminary and c.status='submitted'
    ) people
    join budget_v2.members m on m.user_id=people.id and m.active
    where c.created_by=auth.uid() or budget_v2.pricing_workflow_supervisor(auth.uid())
    group by m.user_id,m.display_name,m.username
   ) names
   where names.display is not null
 ) targets on p_scope in ('active','mine','all','mine_all')
 left join lateral (
   select a.details->>'reason' as note,a.created_at as closed_at from budget_v2.pricing_audit_log a
   where p_scope='archive' and a.entity_type='comparison' and a.entity_id=c.id and a.action='pricing_creator_closed_rejected'
   order by a.id desc limit 1
 ) closure on true
 left join lateral (
  select max(r.updated_at) as closed_at from budget_v2.pricing_line_routes r
  where r.comparison_id=c.id and r.stage='completed' and r.po_reference is not null
 ) modern on p_scope='archive' and c.status='approved'
 where coalesce(pre.state,'') not in ('archived','budget_reference')
   and (p_scope not in ('mine','mine_all') or c.created_by=auth.uid())
   and (p_scope<>'archive' or c.status<>'approved' or rd.finance_outcome is distinct from 'approved' or rd.issued_at is not null)
   and (p_scope in ('all','mine_all') or (p_scope='archive')=(c.status in ('approved','rejected')));
 return result;
end
$function$;
CREATE OR REPLACE FUNCTION public.budget_v2_pricing_my_comparisons_unscoped()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$declare j jsonb;begin
 if not exists(select 1 from budget_v2.pricing_members where user_id=auth.uid() and active and can_read) and not (public.budget_v2_my_pricing_assignments() @> '[{"portal":"pricing","role_code":"entry","permission_code":"add"}]'::jsonb) then raise exception 'Read permission required';end if;
 select coalesce(jsonb_agg(jsonb_build_object('id',id,'comparison_no',comparison_no,'title',title,'comparison_date',comparison_date,'status',status,'return_reason',return_reason,'submitted_at',submitted_at,'approved_at',approved_at) order by created_at desc),'[]'::jsonb) into j from central_read.pricing_comparisons() c where c.created_by=auth.uid() or exists(select 1 from budget_v2.pricing_members p where p.user_id=auth.uid() and p.active and p.can_read);return j;
end$function$;
CREATE OR REPLACE FUNCTION public.budget_v2_pricing_get_editable_unscoped(p_comparison_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$declare j jsonb;begin
 if not exists(select 1 from budget_v2.pricing_members where user_id=auth.uid() and active and can_edit) and not (public.budget_v2_my_pricing_assignments() @> '[{"portal":"pricing","role_code":"entry","permission_code":"edit"}]'::jsonb and exists(select 1 from budget_v2.pricing_comparisons c where c.id=p_comparison_id and c.created_by=auth.uid() and c.status in('draft','returned') and workspace_org_private.pricing_scope_matches(c.project_id,c.department_id,'edit',c.status,c.created_by,null,false))) then raise exception 'Edit permission required';end if;
 select jsonb_build_object('id',c.id,'title',c.title,'comparison_date',c.comparison_date,'notes',c.notes,'status',c.status,
 'suppliers',(select coalesce(jsonb_agg(jsonb_build_object('supplier_id',cs.supplier_id::text,'name',cs.supplier_name_snapshot,'payment_terms',cs.payment_terms,'supply_terms',cs.supply_terms,'delivery_notes',cs.delivery_notes,'quote_attachment_path',cs.quote_attachment_path) order by cs.sort_order),'[]'::jsonb) from budget_v2.pricing_comparison_suppliers cs where cs.comparison_id=c.id),
 'items',(select coalesce(jsonb_agg(jsonb_build_object('item_code',i.item_code,'description',i.description,'quantity',i.quantity,'unit',i.unit,
 'award_supplier_index',(select cs.sort_order-1 from budget_v2.pricing_awards a join budget_v2.pricing_offers o on o.id=a.offer_id join budget_v2.pricing_comparison_suppliers cs on cs.id=o.comparison_supplier_id where a.comparison_id=i.comparison_id and a.item_id=i.id),
 'offers',(select coalesce(jsonb_agg(jsonb_build_object('supplier_index',cs.sort_order-1,'gross_unit_price_sar',o.gross_unit_price_sar,'discount_percent',o.discount_percent,'alternative_key',o.alternative_key,'alternative_description',o.alternative_description,'price_note',o.price_note) order by (o.alternative_key is not null),case when o.alternative_key is null then cs.sort_order end,o.id,cs.sort_order),'[]'::jsonb) from budget_v2.pricing_offers o join budget_v2.pricing_comparison_suppliers cs on cs.id=o.comparison_supplier_id where o.comparison_id=i.comparison_id and o.item_id=i.id)
 ) order by i.line_no),'[]'::jsonb) from central_read.pricing_items() i where i.comparison_id=c.id))
 into j from central_read.pricing_comparisons() c where c.id=p_comparison_id and c.created_by=auth.uid() and c.status in('draft','returned');
 if j is null then raise exception 'Comparison not found or is not editable';end if;return j;
end$function$;
CREATE OR REPLACE FUNCTION public.budget_v2_pricing_save_supplier_terms_unscoped(p_comparison_id bigint, p_terms jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$declare u uuid:=auth.uid();x jsonb;begin if not exists(select 1 from budget_v2.pricing_members where user_id=u and active and can_edit) and not (public.budget_v2_my_pricing_assignments() @> '[{"portal":"pricing","role_code":"entry","permission_code":"edit"}]'::jsonb and exists(select 1 from budget_v2.pricing_comparisons c where c.id=p_comparison_id and c.created_by=auth.uid() and c.status in('draft','returned') and workspace_org_private.pricing_scope_matches(c.project_id,c.department_id,'edit',c.status,c.created_by,null,false))) then raise exception 'Edit permission required';end if;if not exists(select 1 from budget_v2.pricing_comparisons where id=p_comparison_id and created_by=u and status in('draft','returned')) then raise exception 'Only your draft or returned comparison can be updated';end if;for x in select value from jsonb_array_elements(coalesce(p_terms,'[]'::jsonb)) loop update budget_v2.pricing_comparison_suppliers set payment_terms=nullif(x->>'payment_terms',''),supply_terms=nullif(x->>'supply_terms',''),quote_attachment_path=nullif(x->>'quote_attachment_path',''),delivery_notes=nullif(x->>'delivery_notes','') where comparison_id=p_comparison_id and sort_order=(x->>'supplier_index')::integer+1;end loop;return jsonb_build_object('ok',true);end$function$;
CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pricing_categories()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$ begin
 if not exists(select 1 from budget_v2.pricing_members where user_id=auth.uid() and active and can_read) and not (public.budget_v2_my_pricing_assignments() @> '[{"portal":"pricing","role_code":"entry","permission_code":"add"}]'::jsonb) then raise exception 'Read permission required'; end if;
 return (select coalesce(jsonb_agg(jsonb_build_object('code',code,'name',name) order by name),'[]'::jsonb) from budget_v2.categories);
end $function$;

-- PRAS SECTION
-- Direct payment filing for explicitly assigned procurement officers. Preserve payroll's former department predicate.
CREATE OR REPLACE FUNCTION pras_private.may_file_department_payment_strict(p_company uuid, p_origin bigint, p_department bigint, p_project bigint, p_action text)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  select coalesce(p_action in ('add','edit') and public.budget_v2_pras_access() and pras_private.review_mfa_ok()
    and exists (
      select from budget_v2.members m
      join pras_private.payment_company_departments origin on origin.company_id=p_company
        and origin.department_id=p_origin and origin.active
      join pras_private.payment_company_departments target on target.company_id=p_company
        and target.department_id=p_department and target.active
      join pras_private.central_effective e on e.member=m.user_id and e.company_id=p_company
        and e.department_id=p_origin::text and e.portal='pras'
        and e.path=p_company::text||'/'||p_origin::text||'/pras/creator/'||p_action
      where m.user_id=auth.uid() and m.active and m.removed_at is null
        and (p_project is null or exists (
          select from pras_private.payment_company_projects a join pras_private.projects p on p.id=a.project_id
          where a.company_id=p_company and a.department_id=p_department and a.project_id=p_project
            and p.status in ('planned','active')
        ))
        and (p_origin=p_department or exists (
          select from pras_private.payment_filing_delegations g
          where g.member=m.user_id and g.company_id=p_company and g.origin_department_id=p_origin
            and g.charged_department_id=p_department and g.project_id is not distinct from p_project
        ))
    ),false);
$function$;
CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pras_native_payroll_departments(p_company uuid, p_origin bigint, p_action text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if not pras_private.may_file_department_payment_strict(p_company,p_origin,p_origin,null,p_action) then
    raise exception 'Native payroll filing access is required for this company' using errcode='42501';
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object('department_id',a.department_id::text,'name',d.name)
      order by d.name,a.department_id)
    from pras_private.payment_company_departments a join pras_private.departments d on d.id=a.department_id
    where a.company_id=p_company and a.active
      and pras_private.may_file_department_payment_strict(p_company,p_origin,a.department_id,null,p_action)
  ),'[]'::jsonb);
end;
$function$;
CREATE OR REPLACE FUNCTION workspace_operations_impl.budget_v2_pras_save_native_payroll_draft(p_id uuid, p_version integer, p_company uuid, p_origin bigint, p_amount numeric, p_due_date date, p_allocations jsonb)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  actor uuid:=auth.uid();
  action text:=case when p_version is null then 'add' else 'edit' end;
  draft_row pras_private.payment_drafts%rowtype;
  saved integer;
  line_count integer;
  unique_count integer;
  total numeric;
  canonical jsonb;
  previous jsonb;
begin
  if not pras_private.may_file_department_payment_strict(p_company,p_origin,p_origin,null,action) then
    raise exception 'Native payroll filing access is required for this company' using errcode='42501';
  end if;
  if p_id is null or p_due_date is null or not isfinite(p_due_date)
    or p_amount is null or not (p_amount>0 and p_amount<1000000000000) or round(p_amount,2)<>p_amount
    or jsonb_typeof(p_allocations) is distinct from 'array' or jsonb_array_length(p_allocations) not between 1 and 75 then
    raise exception 'Enter a positive exact SAR total and 1 to 75 department allocations' using errcode='22023';
  end if;
  if exists(select from jsonb_array_elements(p_allocations) x
     where jsonb_typeof(x) is distinct from 'object'
       or (case when jsonb_typeof(x)='object' then x-'department_id'-'amount_sar' end) is distinct from '{}'::jsonb
       or jsonb_typeof(x->'department_id') is distinct from 'string'
       or jsonb_typeof(x->'amount_sar') is distinct from 'string'
       or coalesce(x->>'department_id','') !~ '^[1-9][0-9]{0,17}$'
       or coalesce(x->>'amount_sar','') !~ '^[0-9]{1,12}(\.[0-9]{1,2})?$'
  ) then
    raise exception 'Payroll allocations are department totals in SAR only' using errcode='22023';
  end if;
  select count(*),count(distinct dept),sum(amount),
    jsonb_agg(jsonb_build_object('department_id',dept::text,'amount_sar',amount::text) order by dept)
   into line_count,unique_count,total,canonical
   from (select (x->>'department_id')::bigint dept,(x->>'amount_sar')::numeric(14,2) amount
         from jsonb_array_elements(p_allocations) x) q;
  if line_count<>unique_count or total<>p_amount or
    exists(select from jsonb_array_elements(canonical) x where (x->>'amount_sar')::numeric<=0) then
    raise exception 'Each department must be unique and its positive allocation must sum to the total' using errcode='22023';
  end if;
  if exists(select from jsonb_array_elements(canonical) x
    where not pras_private.may_file_department_payment_strict(p_company,p_origin,(x->>'department_id')::bigint,null,action)) then
    raise exception 'A department is not authorized for this payroll draft' using errcode='42501';
  end if;

  perform pg_advisory_xact_lock(hashtextextended(p_id::text,0));
  select * into draft_row from pras_private.payment_drafts where id=p_id for update;
  if draft_row.id is not null and (draft_row.created_by is distinct from actor or draft_row.deleted_at is not null
       or draft_row.native_company_id is distinct from p_company or draft_row.origin_department_id is distinct from p_origin
       or draft_row.native_payment_kind is distinct from 'payroll') then
    raise exception 'This payroll draft is unavailable' using errcode='42501';
  end if;

  if p_version is null and draft_row.id is null then
    insert into pras_private.payment_drafts(id,native_company_id,origin_department_id,native_payment_kind,
      created_by,purpose,currency,amount,due_date)
    values(p_id,p_company,p_origin,'payroll',actor,'Payroll','SAR',p_amount,p_due_date) returning version into saved;
  elsif p_version is null and draft_row.version=1 and draft_row.amount=p_amount and draft_row.due_date=p_due_date then
    select jsonb_agg(jsonb_build_object('department_id',a.department_id::text,'amount_sar',a.amount_sar::text)
      order by a.department_id) into previous from pras_private.payroll_draft_allocations a where a.draft_id=p_id;
    if previous=canonical then return draft_row.version; end if;
  elsif p_version is not null and draft_row.id is not null and draft_row.version=p_version then
    if exists(select from pras_private.payroll_draft_allocations a where a.draft_id=p_id
      and not pras_private.may_file_department_payment_strict(p_company,p_origin,a.department_id,null,'edit')) then
      raise exception 'A department is not authorized for this payroll draft' using errcode='42501';
    end if;
    update pras_private.payment_drafts set amount=p_amount,due_date=p_due_date,version=version+1,
      updated_at=clock_timestamp() where id=p_id returning version into saved;
  end if;

  if saved is null then raise exception 'This payroll draft changed. Reopen the latest version.' using errcode='P0001'; end if;
  delete from pras_private.payroll_draft_allocations where draft_id=p_id;
  insert into pras_private.payroll_draft_allocations(draft_id,company_id,department_id,amount_sar)
   select p_id,p_company,(x->>'department_id')::bigint,(x->>'amount_sar')::numeric
   from jsonb_array_elements(canonical) x;
  return saved;
end;
$function$;
CREATE OR REPLACE FUNCTION pras_private.native_payroll_draft_scope(p_draft uuid, p_company uuid, p_origin bigint, p_action text)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  select pras_private.may_file_department_payment_strict(p_company,p_origin,p_origin,null,p_action)
    and exists(select from pras_private.payroll_draft_allocations a where a.draft_id=p_draft)
    and not exists(select from pras_private.payroll_draft_allocations a where a.draft_id=p_draft
      and (a.company_id is distinct from p_company
         or not pras_private.may_file_department_payment_strict(p_company,p_origin,a.department_id,null,p_action)));
$function$;
REVOKE ALL ON FUNCTION pras_private.may_file_department_payment_strict(uuid,bigint,bigint,bigint,text) FROM public,anon,authenticated;
CREATE OR REPLACE FUNCTION pras_private.may_file_department_payment(p_company uuid,p_origin bigint,p_department bigint,p_project bigint,p_action text)
RETURNS boolean LANGUAGE sql STABLE SET search_path='' AS $body$
SELECT pras_private.may_file_department_payment_strict(p_company,p_origin,p_department,p_project,p_action)
 OR coalesce(p_origin<>p_department AND p_action IN ('add','edit')
  AND public.budget_v2_pras_access() AND pras_private.review_mfa_ok()
  AND EXISTS (
    SELECT 1 FROM budget_v2.members m
    JOIN pras_private.payment_company_departments o ON o.company_id=p_company AND o.department_id=p_origin AND o.active
    JOIN pras_private.payment_company_departments t ON t.company_id=p_company AND t.department_id=p_department AND t.active
    JOIN pras_private.central_effective e ON e.member=m.user_id AND e.company_id=p_company AND e.department_id=p_origin::text AND e.portal='pras'
      AND e.path=p_company::text||'/'||p_origin::text||'/pras/creator/'||p_action
    WHERE m.user_id=auth.uid() AND m.active AND NOT m.system_admin AND NOT coalesce(m.finance_admin,false) AND m.removed_at IS NULL
      AND EXISTS (SELECT 1 FROM workspace_org_private.pricing_effective_assignments a
          JOIN workspace_org_private.pricing_assignment_grants g ON g.member=a.member AND g.company_id=a.company_id
             AND g.shared_department_id=a.department_id AND g.role_code=a.role_code AND g.permission_code=a.permission_code
          WHERE a.member=m.user_id AND a.company_id=p_company AND a.role_code='entry' AND a.permission_code='add')
      AND (p_project IS NULL OR EXISTS (SELECT 1 FROM pras_private.payment_company_projects x JOIN pras_private.projects p ON p.id=x.project_id
          WHERE x.company_id=p_company AND x.department_id=p_department AND x.project_id=p_project AND p.status IN ('planned','active')))
  ),false);
$body$;
REVOKE ALL ON FUNCTION pras_private.may_file_department_payment(uuid,bigint,bigint,bigint,text) FROM public,anon,authenticated;

commit;
