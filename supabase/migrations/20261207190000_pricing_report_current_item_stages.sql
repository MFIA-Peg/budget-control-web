-- Align the materials report with item-stage workflow, not header status.
CREATE OR REPLACE FUNCTION public.budget_v2_pricing_materials_for_customer_po(p_order_id bigint)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path TO ''
AS $function$
declare result jsonb;
begin
 if not exists(select 1 from budget_v2.members m join budget_v2.pricing_members p using(user_id)
  where m.user_id=auth.uid() and m.active and p.active and p.can_read) then
  raise exception 'Supplier Pricing read permission required' using errcode='42501';
 end if;
 if not exists(select 1 from budget_v2.orders o left join budget_v2.projects p on p.id=o.project_id
  where o.id=p_order_id and (
   budget_v2.can_access_pricing_department(coalesce(o.primary_department_id,p.department_id),'read') or
   exists(select 1 from budget_v2.order_departments od where od.order_id=o.id and budget_v2.can_access_pricing_department(od.department_id,'read'))
  )) then raise exception 'Customer purchase order not found or not permitted' using errcode='42501';end if;

 with visible as (
  select c.id,c.comparison_no,c.title,c.comparison_date,c.status,d.name department,rd.purchasing_decisions,rd.issued_at
  from budget_v2.pricing_comparisons c
  left join budget_v2.departments d on d.id=c.department_id
  left join budget_v2.pricing_review_rounds rd on (rd.comparison_id,rd.submitted_at)=(c.id,c.submitted_at)
  where c.target_order_id=p_order_id and not coalesce(c.is_preliminary,false)
   and c.status in ('draft','submitted','pending_approval','returned','approved','line_workflow','rejected')
   and budget_v2.can_access_pricing_department(c.department_id,'read')
 ), materials as (
  select c.id comparison_id,c.comparison_no,c.title,c.comparison_date,c.status,c.department,
   case when route.stage='completed' then route.updated_at when route.stage is null then c.issued_at end issued_at,
   route.stage as item_stage,
   i.line_no,case when picked.alternative_description is null then i.item_code end item_code,
   coalesce(picked.alternative_description,i.description) description,picked.alternative_description,
   i.item_code original_item_code,i.description original_description,i.quantity,i.unit,
   picked.net_unit_price_sar,picked.supplier_names,item_state.approved,
   round(picked.net_unit_price_sar*i.quantity,2) line_total_sar
  from visible c
  join budget_v2.pricing_items i on i.comparison_id=c.id
  left join budget_v2.pricing_line_routes route on (route.comparison_id,route.item_id)=(c.id,i.id)
  cross join lateral (
   select coalesce(route.stage in ('issue','completed'),c.status='approved') as approved
  ) item_state
  join lateral (
   -- An approved item always uses the exact awarded offer, including a selected alternative.
   select o.net_unit_price_sar,o.alternative_description,array[s.supplier_name_snapshot] supplier_names
   from budget_v2.pricing_offers o
   join budget_v2.pricing_comparison_suppliers s on s.id=o.comparison_supplier_id and s.comparison_id=c.id
   where item_state.approved and o.comparison_id=c.id and o.item_id=i.id and o.net_unit_price_sar>=0
    and o.id=case when route.stage is not null then route.selected_offer_id else (
     select a.offer_id from budget_v2.pricing_awards a where a.comparison_id=c.id and a.item_id=i.id
    ) end
   union all
   (
    -- Keep original quotes comparable. If none exist, present the cheapest alternative explicitly.
    select o.net_unit_price_sar,o.alternative_description,
     array_agg(distinct s.supplier_name_snapshot order by s.supplier_name_snapshot) supplier_names
    from budget_v2.pricing_offers o
    join budget_v2.pricing_comparison_suppliers s on s.id=o.comparison_supplier_id and s.comparison_id=c.id
    where not item_state.approved and o.comparison_id=c.id and o.item_id=i.id and o.net_unit_price_sar>=0
    group by o.net_unit_price_sar,o.alternative_description
    order by (o.alternative_description is not null),o.net_unit_price_sar,o.alternative_description
    limit 1
   )
  ) picked on true
  where (c.status<>'rejected' or (route.stage='completed' and nullif(btrim(route.po_reference),'') is not null))
   and (route.stage in ('creator','project','purchasing','finance','issue','completed')
    or (route.stage is null and c.status<>'line_workflow'))
   and (route.stage is not null or c.status not in ('approved','pending_approval')
    or c.purchasing_decisions is null or exists(
     select 1 from jsonb_array_elements(case when jsonb_typeof(c.purchasing_decisions)='array' then c.purchasing_decisions else '[]'::jsonb end) decision
     where decision->>'item_id'=i.id::text and decision->>'decision'='accepted'
    ))
 )
 select jsonb_build_object(
  'in_pricing',coalesce(jsonb_agg(to_jsonb(m)-'approved' order by m.comparison_date desc,m.comparison_id desc,m.line_no)
   filter(where not m.approved),'[]'::jsonb),
  'approved',coalesce(jsonb_agg(to_jsonb(m)-'approved' order by m.comparison_date desc,m.comparison_id desc,m.line_no)
   filter(where m.approved),'[]'::jsonb))
 into result from materials m;
 return result;
end
$function$;

-- Issuance is a line event; a separate returned line cannot make a recorded PO disappear.
CREATE OR REPLACE FUNCTION public.budget_v2_pricing_completed_customer_order_lines(p_order_id bigint)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO ''
AS $function$
 with visible as (
  select c.id,c.comparison_no,c.status,rd.issued_at,rd.po_reference
  from budget_v2.pricing_comparisons c
  left join budget_v2.pricing_review_rounds rd on (rd.comparison_id,rd.submitted_at)=(c.id,c.submitted_at)
  where c.target_order_id=p_order_id and not coalesce(c.is_preliminary,false)
   and c.status in ('line_workflow','approved','rejected')
   and budget_v2.can_access_pricing_department(c.department_id,'read')
   and exists(select 1 from budget_v2.members m join budget_v2.pricing_members p using(user_id)
    where m.user_id=auth.uid() and m.active and p.active and p.can_read)
 ), issued as (
  select c.id as comparison_id,c.comparison_no,r.item_id,r.selected_offer_id as offer_id,r.po_reference
  from visible c join budget_v2.pricing_line_routes r on r.comparison_id=c.id
  where r.stage='completed' and nullif(btrim(r.po_reference),'') is not null
  union all
  select c.id,c.comparison_no,a.item_id,a.offer_id,c.po_reference
  from visible c join budget_v2.pricing_awards a on a.comparison_id=c.id
  where c.status='approved' and c.issued_at is not null and nullif(btrim(c.po_reference),'') is not null
   and not exists(select 1 from budget_v2.pricing_line_routes r where r.comparison_id=c.id and r.item_id=a.item_id)
 )
 select coalesce(jsonb_agg(jsonb_build_object('comparison',c.comparison_no,'line',i.line_no,
  'item_code',case when o.alternative_description is null then i.item_code end,
  'description',coalesce(o.alternative_description,i.description),'alternative_description',o.alternative_description,
  'original_item_code',i.item_code,'original_description',i.description,'quantity',i.quantity,'unit',i.unit,
  'supplier',s.supplier_name_snapshot,'po_reference',c.po_reference) order by c.comparison_no,i.line_no),'[]')
 from issued c
 join budget_v2.pricing_items i on i.id=c.item_id and i.comparison_id=c.comparison_id
 join budget_v2.pricing_offers o on o.id=c.offer_id and o.comparison_id=c.comparison_id and o.item_id=c.item_id
 join budget_v2.pricing_comparison_suppliers s on s.id=o.comparison_supplier_id and s.comparison_id=c.comparison_id
$function$;

-- Keep the existing archive visibility and owner restrictions; derive issuance for modern workflows.
CREATE OR REPLACE FUNCTION public.budget_v2_pricing_workspace_list(p_scope text)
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
   where m.user_id=auth.uid() and m.active and p.active and p.can_read) then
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
 join budget_v2.pricing_comparisons c on c.id=(x.value->>'id')::bigint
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

-- Open statuses retain privacy-safe visibility; legacy stages count actual items, not absent modern routes.
CREATE OR REPLACE FUNCTION public.budget_v2_pricing_open_comparison_status()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 with actor as (
  select m.user_id,budget_v2.pricing_workflow_supervisor(m.user_id) as supervisor,
   coalesce(p.active and p.can_read,false) as can_read
  from budget_v2.members m left join budget_v2.pricing_members p using(user_id)
  where m.user_id=auth.uid() and m.active
 ), visible as (
  select c.id,c.comparison_no,c.status,c.updated_at,c.is_preliminary,pre.state as pre_state,
   rd.finance_outcome,rd.issued_at,rd.reviewer_id,rd.purchasing_decisions,
   greatest(c.updated_at,rd.final_at,pre.updated_at) as changed_at
  from actor a
  join budget_v2.pricing_comparisons c on c.status in ('draft','returned','submitted','pending_approval','line_workflow','approved')
  left join budget_v2.pricing_preliminary_reviews pre on c.id=pre.comparison_id and c.is_preliminary
  left join budget_v2.pricing_review_rounds rd on (rd.comparison_id,rd.submitted_at)=(c.id,c.submitted_at)
  where coalesce(pre.state,'') not in ('archived','budget_reference')
   and (c.status<>'approved' or (rd.finance_outcome='approved' and rd.issued_at is null))
   and (
    a.supervisor
    or (pre.recipient=a.user_id and pre.state in ('in_review','awaiting_link')
        and budget_v2.pricing_preliminary_recipient(c,c.created_by,a.user_id,pre.recipient_role))
    or (a.can_read and budget_v2.can_access_pricing_department(c.department_id,'read') and
        (c.created_by=a.user_id or (c.status<>'draft' and not coalesce(c.is_preliminary,false))))
    or (not coalesce(c.is_preliminary,false) and c.status in ('submitted','pending_approval','line_workflow') and
        budget_v2.pricing_line_role(a.user_id,'project',c.project_id,c.department_id,c.created_by) and
        budget_v2.project_manager_assigned_order(a.user_id,c.target_order_id,c.project_id))
    or (c.status='line_workflow' and
        budget_v2.pricing_line_role(a.user_id,'issue',c.project_id,c.department_id,c.created_by) and
        (exists(select 1 from budget_v2.pricing_line_routes r where r.comparison_id=c.id and r.stage='issue' and r.recipient_id=a.user_id)
         or exists(select 1 from budget_v2.pricing_line_route_events e join budget_v2.pricing_line_routes r on r.item_id=e.item_id
                  where r.comparison_id=c.id and e.from_stage='issue' and e.actor_id=a.user_id)))
   )
 ), status_rows as (
  select v.comparison_no, greatest(v.changed_at,stage.last_route_at) as updated_at,
   case when v.status='line_workflow' then stage.counts else
    jsonb_build_object(case v.status
     when 'draft' then case when not v.is_preliminary then 'draft'
      when v.pre_state='in_review' then 'preliminary_review'
      when v.pre_state='awaiting_link' then 'preliminary_link'
      when v.pre_state='returned' then 'creator' else 'preliminary' end
     when 'returned' then 'creator' when 'submitted' then 'purchasing'
     when 'pending_approval' then 'finance' when 'approved' then 'issue' end,coalesce(stage.item_count,(select count(*) from budget_v2.pricing_items i where i.comparison_id=v.id
      and case
       when v.status='approved' then exists(select 1 from budget_v2.pricing_awards a where (a.comparison_id,a.item_id)=(v.id,i.id))
       when v.status='pending_approval' and jsonb_typeof(v.purchasing_decisions)='array' then exists(
        select 1 from jsonb_array_elements(v.purchasing_decisions) decision
        where decision->>'item_id'=i.id::text and decision->>'decision'='accepted')
       else true end),0))
   end as stages
  from visible v
  left join lateral (
   select jsonb_object_agg(s.stage,s.quantity) as counts,max(s.last_route_at) last_route_at,sum(s.quantity)::bigint as item_count,
    coalesce(bool_or(s.stage in ('creator','project','purchasing','finance','issue')),false) as open_route
   from (select r.stage,count(*) as quantity,max(r.updated_at) last_route_at from budget_v2.pricing_line_routes r
         where r.comparison_id=v.id group by r.stage) s
  ) stage on true
  where v.status<>'line_workflow' or stage.open_route
 )
 select coalesce(jsonb_agg(jsonb_build_object('comparison_no',comparison_no,'updated_at',updated_at,'stages',stages)
  order by updated_at desc nulls last,comparison_no),'[]'::jsonb) from status_rows
$function$;

-- Catalogue only for Materials by Client Purchase Request. Do not change the active-work picker.
create function public.budget_v2_pricing_materials_order_catalog()
returns jsonb
language plpgsql stable security definer set search_path=''
as $function$
declare result jsonb;
begin
 if not exists(select 1 from budget_v2.members m join budget_v2.pricing_members p using(user_id)
  where m.user_id=auth.uid() and m.active and p.active and p.can_read) then
  raise exception 'Supplier Pricing read permission required' using errcode='42501';
 end if;
 select coalesce(jsonb_agg(jsonb_build_object('id',o.id,'code',o.code,'order_number',o.order_number,'closed',o.closed_at is not null)
   order by o.order_number nulls last,o.code,o.id),'[]'::jsonb)
 into result
 from budget_v2.orders o
 left join budget_v2.projects p on p.id=o.project_id
 where (
   budget_v2.can_access_pricing_department(coalesce(o.primary_department_id,p.department_id),'read')
   or exists(select 1 from budget_v2.order_departments od where od.order_id=o.id
             and budget_v2.can_access_pricing_department(od.department_id,'read'))
 )
 and (
   o.closed_at is null
   or exists(select 1 from budget_v2.pricing_comparisons c where c.target_order_id=o.id
    and not coalesce(c.is_preliminary,false)
    and (c.status in ('draft','submitted','pending_approval','returned','approved','line_workflow')
      or (c.status='rejected' and exists (
       select 1 from budget_v2.pricing_line_routes r where r.comparison_id=c.id and r.stage='completed'
        and nullif(btrim(r.po_reference),'') is not null
      )))
    and budget_v2.can_access_pricing_department(c.department_id,'read'))
 );
 return result;
end
$function$;
revoke all on function public.budget_v2_pricing_materials_order_catalog() from public,anon;
grant execute on function public.budget_v2_pricing_materials_order_catalog() to authenticated;

notify pgrst,'reload schema';
