create function budget_v2.pricing_workflow_supervisor(p_user uuid)
returns boolean language sql stable set search_path='' as $$
 select exists(select 1 from budget_v2.members m
  where m.user_id=p_user and m.active and m.finance_admin and m.system_admin);
$$;
revoke all on function budget_v2.pricing_workflow_supervisor(uuid) from public,anon,authenticated;

CREATE OR REPLACE FUNCTION budget_v2.pricing_line_role(p_user uuid, p_stage text, p_project bigint, p_department bigint, p_creator uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 select exists(select 1 from budget_v2.members m where m.user_id=p_user and m.active)
 and case
  when budget_v2.pricing_workflow_supervisor(p_user) then
    p_stage='creator' or (p_user<>p_creator and p_stage in ('project','purchasing','finance','issue'))
  else case p_stage
  when 'creator' then p_user=p_creator and exists(
   select 1 from budget_v2.pricing_members pm join budget_v2.members m using(user_id)
   where pm.user_id=p_user and pm.active and pm.can_read and (pm.can_add or pm.can_edit or m.system_admin)
   and (m.system_admin or exists(select 1 from budget_v2.member_department_access a
    where a.user_id=p_user and a.department_id=p_department and (a.can_add or a.can_edit))))
  when 'project' then p_user<>p_creator and budget_v2.pricing_project_manager_eligible(p_user) and exists(
   select 1 from budget_v2.pricing_project_managers a where a.user_id=p_user and a.project_id=p_project)
  when 'purchasing' then p_user<>p_creator and exists(
   select 1 from budget_v2.eligible_pricing_reviewers(p_department,p_creator) r where r.reviewer_id=p_user)
  when 'finance' then p_user<>p_creator and exists(
   select 1 from budget_v2.members m join budget_v2.pricing_members pm using(user_id)
   where m.user_id=p_user and m.active and pm.active and pm.can_approve
   and ((m.finance_admin and m.system_admin) or exists(select 1 from budget_v2.member_department_access a
    where a.user_id=p_user and a.department_id=p_department and a.can_final_approve
      and (m.finance_admin or a.role_code='final_approver'))))
  when 'issue' then p_user<>p_creator and exists(
   select 1 from budget_v2.pricing_po_issuers a where a.user_id=p_user and a.department_id=p_department)
   and not exists(select 1 from budget_v2.pricing_project_managers pm where pm.user_id=p_user)
  else false
 end end
$function$;

create function budget_v2.pricing_line_can_act(
 p_user uuid,p_item bigint,p_stage text,p_project bigint,p_department bigint,p_creator uuid,p_finance_actor uuid
) returns boolean language sql stable set search_path='' as $$
 select budget_v2.pricing_line_role(p_user,p_stage,p_project,p_department,p_creator)
 and (p_stage<>'issue' or p_finance_actor is distinct from p_user)
 and not exists (
  select 1 from budget_v2.pricing_line_route_events e
  where e.item_id=p_item and e.actor_id=p_user and (
   (p_stage='finance' and e.from_stage in ('project','purchasing'))
   or (budget_v2.pricing_workflow_supervisor(p_user) and case p_stage
    when 'creator' then e.from_stage in ('project','purchasing','finance','issue')
    when 'project' then e.action='sent' or e.from_stage in ('creator','finance','issue')
    when 'purchasing' then e.action='sent' or e.from_stage in ('creator','finance','issue')
    when 'finance' then e.action='sent' or e.from_stage in ('creator','issue')
    when 'issue' then e.action='sent' or e.from_stage in ('creator','project','purchasing','finance')
    else false end)
  )
 );
$$;
revoke all on function budget_v2.pricing_line_can_act(uuid,bigint,text,bigint,bigint,uuid,uuid) from public,anon,authenticated;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_line_advance(p_item_id bigint, p_version integer, p_action text, p_comment text, p_offer_id bigint DEFAULT NULL::bigint, p_po_reference text DEFAULT NULL::text, p_description text DEFAULT NULL::text, p_revised_prices jsonb DEFAULT '[]'::jsonb)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare c budget_v2.pricing_comparisons%rowtype; r budget_v2.pricing_line_routes%rowtype;
 next_stage text; resume text; note text:=nullif(btrim(p_comment),''); item_description text;
 previous_description text; revised jsonb; offer_before numeric; price_changes jsonb:='[]';
begin
 select c0.* into c from budget_v2.pricing_comparisons c0
 join budget_v2.pricing_line_routes r0 on r0.comparison_id=c0.id
 where r0.item_id=p_item_id for update of c0;
 select * into r from budget_v2.pricing_line_routes where item_id=p_item_id for update;
 if c.status is distinct from 'line_workflow' or r.position_version is distinct from p_version
  then raise exception 'This line changed. Refresh your queue'; end if;
 if not budget_v2.pricing_line_can_act(auth.uid(),p_item_id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor)
  then raise exception 'Your current role or an earlier action prevents this movement' using errcode='42501'; end if;
 if note is null then raise exception 'Enter a comment for this movement'; end if;
 resume:=case when r.stage='issue' then 'finance' else r.stage end;
 case
  when p_action='return' and r.stage in ('project','purchasing','finance','issue') then next_stage:='creator';
  when p_action='accept' and r.stage='project' then next_stage:='purchasing';
  when p_action='accept' and r.stage='purchasing' then next_stage:='finance';
  when p_action='accept' and r.stage='finance' then
   if not exists(select 1 from budget_v2.pricing_offers o
    where o.id=p_offer_id and o.comparison_id=c.id and o.item_id=p_item_id)
    then raise exception 'Select a supplier offer for this line'; end if;
   next_stage:='issue';
  when p_action='issue' and r.stage='issue' then
   if length(btrim(coalesce(p_po_reference,''))) not between 1 and 100
    then raise exception 'Enter the issued supplier PO reference'; end if;
   next_stage:='completed';
  when p_action='resubmit' and r.stage='creator' then
   item_description:=nullif(btrim(p_description),'');
   if item_description is null then raise exception 'Enter the revised specification'; end if;
   next_stage:=r.resume_stage;
  else raise exception 'This action is unavailable for the current stage';
 end case;
 if next_stage not in ('creator','completed') and not exists (
  select 1 from budget_v2.members m where m.active
  and budget_v2.pricing_line_can_act(m.user_id,p_item_id,next_stage,c.project_id,c.department_id,c.created_by,
    case when next_stage='issue' then auth.uid() else r.finance_actor end)
  and (next_stage<>'finance' or m.user_id<>auth.uid())
  and (r.stage<>'creator' or m.user_id<>auth.uid())
 ) then raise exception 'Assign an eligible user to the next stage before proceeding'; end if;
 if p_action='resubmit' then
  select description into previous_description from budget_v2.pricing_items where id=p_item_id;
  update budget_v2.pricing_items set description=item_description,updated_at=now() where id=p_item_id;
  for revised in select value from jsonb_array_elements(coalesce(p_revised_prices,'[]')) loop
   select gross_unit_price_sar into offer_before from budget_v2.pricing_offers
   where id=(revised->>'id')::bigint and comparison_id=c.id and item_id=p_item_id for update;
   if not found or nullif(revised->>'price','') is null or revised->>'price' !~ '^[0-9]+([.][0-9]{1,2})?$'
    then raise exception 'Enter a valid gross unit price for an offer on this line'; end if;
   if offer_before is distinct from (revised->>'price')::numeric then
    update budget_v2.pricing_offers set gross_unit_price_sar=(revised->>'price')::numeric
    where id=(revised->>'id')::bigint and comparison_id=c.id and item_id=p_item_id;
    price_changes:=price_changes||jsonb_build_array(jsonb_build_object(
     'offer_id',(revised->>'id')::bigint,'from',offer_before,'to',(revised->>'price')::numeric));
   end if;
  end loop;
 end if;
 if next_stage in ('issue','creator') then
  delete from budget_v2.pricing_awards where comparison_id=c.id and item_id=p_item_id;
 end if;
 if next_stage='issue' then
  insert into budget_v2.pricing_awards(comparison_id,item_id,offer_id,selected_by,reason)
  values(c.id,p_item_id,p_offer_id,auth.uid(),note);
 end if;
 update budget_v2.pricing_line_routes set stage=next_stage,
  resume_stage=case when next_stage='creator' then resume end,
  position_version=position_version+1,updated_at=now(),
  selected_offer_id=case when r.stage='finance' and next_stage='issue' then p_offer_id
   when next_stage='creator' then null else selected_offer_id end,
  finance_actor=case when r.stage='finance' and next_stage='issue' then auth.uid()
   when next_stage='creator' then null else finance_actor end,
  po_reference=case when next_stage='completed' then btrim(p_po_reference) else po_reference end
 where item_id=p_item_id;
 insert into budget_v2.pricing_line_route_events(item_id,actor_id,action,from_stage,to_stage,comment,event_data)
 values(p_item_id,auth.uid(),p_action,r.stage,next_stage,note,jsonb_strip_nulls(jsonb_build_object(
  'prior_specification',previous_description,'specification',item_description,
  'revised_prices',case when price_changes<>'[]'::jsonb then price_changes end,
  'offer_id',case when next_stage='issue' then p_offer_id end,
  'po_reference',case when next_stage='completed' then btrim(p_po_reference) end)));
 if not exists(select 1 from budget_v2.pricing_line_routes where comparison_id=c.id and stage<>'completed') then
  update budget_v2.pricing_comparisons set status='approved',approved_by=r.finance_actor,
   approved_at=now(),final_decision='approved',updated_at=now() where id=c.id;
 end if;
 return next_stage;
end
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_line_inbox()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select coalesce(jsonb_agg(jsonb_build_object(
  'item_id',i.id,'line',i.line_no,'code',i.item_code,'description',
  case when r.stage='project' and exists(
   select 1 from budget_v2.pricing_comparison_suppliers s where s.comparison_id=c.id
    and nullif(btrim(s.supplier_name_snapshot),'') is not null
    and strpos(lower(i.description),lower(btrim(s.supplier_name_snapshot)))>0
  ) then 'Description withheld for blind review' else i.description end,
  'quantity',i.quantity,'unit',i.unit,'comparison',c.comparison_no,'comparison_id',c.id,
  'stage',r.stage,'version',r.position_version,'can_act',permission.can_act,
  'po_reference',case when access.supervisor then r.po_reference end,
  'offers',case when r.stage in ('finance','issue','creator') then (
   select coalesce(jsonb_agg(jsonb_build_object('id',o.id,'supplier',s.supplier_name_snapshot,
    'unit_price',o.net_unit_price_sar,'gross_unit_price',o.gross_unit_price_sar) order by s.sort_order),'[]')
   from budget_v2.pricing_offers o join budget_v2.pricing_comparison_suppliers s
    on s.id=o.comparison_supplier_id and s.comparison_id=c.id
   where o.comparison_id=c.id and o.item_id=i.id
    and (r.stage<>'issue' or o.id=r.selected_offer_id)
  ) when r.stage='project' then (
   select coalesce(jsonb_agg(jsonb_build_object('supplier','Supplier '||a.ordinal,
    'unit_price',o.net_unit_price_sar) order by a.ordinal),'[]')
   from (select s.id,row_number() over(order by md5(c.id::text||':'||auth.uid()::text||':'||s.id::text)) as ordinal
    from budget_v2.pricing_comparison_suppliers s where s.comparison_id=c.id) a
   join budget_v2.pricing_offers o on o.comparison_supplier_id=a.id
   where o.comparison_id=c.id and o.item_id=i.id
  ) else '[]'::jsonb end,
  'history',(select coalesce(jsonb_agg(jsonb_build_object('stage',e.from_stage,'next_stage',e.to_stage,
   'action',e.action,'comment',case when not access.supervisor and r.stage='project' and e.from_stage is distinct from 'project'
    then null else e.comment end,'date',e.recorded_at,
   'actor',case when access.supervisor then m.display_name end,
   'reference',case when access.supervisor then e.event_data->>'po_reference' end) order by e.id),'[]')
   from budget_v2.pricing_line_route_events e left join budget_v2.members m on m.user_id=e.actor_id where e.item_id=i.id)
 ) order by c.comparison_no,i.line_no),'[]')
 from budget_v2.pricing_line_routes r join budget_v2.pricing_items i on i.id=r.item_id
 join budget_v2.pricing_comparisons c on c.id=r.comparison_id
 cross join (select budget_v2.pricing_workflow_supervisor(auth.uid()) as supervisor) access
 cross join lateral (select budget_v2.pricing_line_can_act(auth.uid(),i.id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor) as can_act) permission
 where access.supervisor or permission.can_act
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_line_inbox_stages()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select coalesce(jsonb_agg(stages.stage order by stages.position),'[]')
 from (values ('creator',1),('project',2),('purchasing',3),('finance',4),('issue',5),('completed',6)) stages(stage,position)
 where budget_v2.pricing_workflow_supervisor(auth.uid()) or case stages.stage
  when 'project' then public.budget_v2_pricing_project_manager_access()
  when 'issue' then public.budget_v2_pricing_line_inbox_access()
  else exists (
   select 1 from budget_v2.members m join budget_v2.pricing_members p using(user_id)
   where m.user_id=auth.uid() and m.active and p.active and p.can_read
    and case stages.stage
     when 'creator' then (p.can_add or p.can_edit or m.system_admin)
      and (m.system_admin or exists(select 1 from budget_v2.member_department_access a
       where a.user_id=m.user_id and (a.can_add or a.can_edit)))
     when 'purchasing' then p.can_enter and p.can_review
      and ((m.finance_admin and m.system_admin) or exists(select 1 from budget_v2.member_department_access a
       where a.user_id=m.user_id and a.can_view and a.can_review))
     when 'finance' then p.can_approve
      and ((m.finance_admin and m.system_admin) or exists(select 1 from budget_v2.member_department_access a
       where a.user_id=m.user_id and a.can_final_approve
         and (m.finance_admin or a.role_code='final_approver')))
    end
  )
 end
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_access()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_admin boolean;v_manage boolean;v_member boolean;v_global_enter boolean;v_global_review boolean;v_global_approve boolean;v_global_add boolean;v_global_edit boolean;v_global_delete boolean;v_read boolean;v_enter boolean;v_submit boolean;v_review boolean;v_approve boolean;v_add boolean;v_edit boolean;v_delete boolean;
begin
 select exists(select 1 from budget_v2.members where user_id=auth.uid() and active and system_admin),
        exists(select 1 from budget_v2.members where user_id=auth.uid() and active and (finance_admin or system_admin)),
        exists(select 1 from budget_v2.pricing_members where user_id=auth.uid() and active and can_read),
        exists(select 1 from budget_v2.pricing_members where user_id=auth.uid() and active and can_enter),
        exists(select 1 from budget_v2.pricing_members where user_id=auth.uid() and active and can_review),
        exists(select 1 from budget_v2.pricing_members where user_id=auth.uid() and active and can_approve),
        exists(select 1 from budget_v2.pricing_members where user_id=auth.uid() and active and can_add),
        exists(select 1 from budget_v2.pricing_members where user_id=auth.uid() and active and can_edit),
        exists(select 1 from budget_v2.pricing_members where user_id=auth.uid() and active and can_delete)
 into v_admin,v_manage,v_member,v_global_enter,v_global_review,v_global_approve,v_global_add,v_global_edit,v_global_delete;
 v_read:=v_admin or (v_member and exists(select 1 from budget_v2.member_department_access where user_id=auth.uid() and can_view));
 v_enter:=v_admin or (v_member and v_global_enter and exists(select 1 from budget_v2.member_department_access where user_id=auth.uid() and can_view and (can_add or can_edit)));
 v_submit:=v_admin or (v_member and v_global_add and exists(select 1 from budget_v2.member_department_access where user_id=auth.uid() and role_code='data_entry' and (can_add or can_edit)));
 v_review:=v_admin or (v_member and v_global_review and exists(select 1 from budget_v2.member_department_access where user_id=auth.uid() and role_code='reviewer' and can_review));
 v_approve:=v_admin or (v_member and v_global_approve and exists(select 1 from budget_v2.member_department_access where user_id=auth.uid() and role_code='final_approver' and can_final_approve));
 v_add:=v_admin or (v_member and v_global_add and exists(select 1 from budget_v2.member_department_access where user_id=auth.uid() and can_add));
 v_edit:=v_admin or (v_member and v_global_edit and exists(select 1 from budget_v2.member_department_access where user_id=auth.uid() and can_edit));
 v_delete:=v_admin or (v_member and v_global_delete and exists(select 1 from budget_v2.member_department_access where user_id=auth.uid() and can_delete));
 return jsonb_build_object('can_enter',v_read or v_admin,'can_manage',v_manage,'pricing_admin',v_admin,'can_approve',v_approve,
  'workflow_supervisor',budget_v2.pricing_workflow_supervisor(auth.uid()),
  'permissions',jsonb_build_object('can_enter',v_enter,'can_read',v_read,'can_submit',v_submit,'can_review',v_review,'can_add',v_add,'can_edit',v_edit,'can_delete',v_delete,'can_approve',v_approve));
end
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_line_dispatch_options(p_comparison_id bigint)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select coalesce(jsonb_agg(route.stage order by route.position),'[]')
 from budget_v2.pricing_comparisons c
 cross join (values ('purchasing',1),('project',2),('finance',3)) route(stage,position)
 where c.id=p_comparison_id and c.status in ('draft','returned') and c.target_order_id is not null
   and budget_v2.pricing_line_role(auth.uid(),'creator',c.project_id,c.department_id,c.created_by)
   and exists(select 1 from budget_v2.members m
    where m.user_id<>auth.uid() and budget_v2.pricing_line_role(m.user_id,route.stage,c.project_id,c.department_id,c.created_by))
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_line_dispatch(p_comparison_id bigint, p_destination text, p_comment text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare c budget_v2.pricing_comparisons%rowtype;
begin
 select * into c from budget_v2.pricing_comparisons where id=p_comparison_id for update;
 if not found or c.status not in ('draft','returned') or c.target_order_id is null
  or not budget_v2.pricing_line_role(auth.uid(),'creator',c.project_id,c.department_id,c.created_by)
  then raise exception 'Only an authorized user can send an editable Client Purchase Request comparison' using errcode='42501'; end if;
 if p_destination is null or not (public.budget_v2_pricing_line_dispatch_options(c.id) ? p_destination)
  then raise exception 'Select an available review destination'; end if;
 if not exists(select 1 from budget_v2.pricing_items i where i.comparison_id=c.id)
  or exists(select 1 from budget_v2.pricing_items i where i.comparison_id=c.id
   and not exists(select 1 from budget_v2.pricing_offers o where o.comparison_id=c.id and o.item_id=i.id))
  then raise exception 'Every item must have at least one offer'; end if;
 insert into budget_v2.pricing_line_routes(item_id,comparison_id,stage)
 select id,c.id,p_destination from budget_v2.pricing_items where comparison_id=c.id;
 delete from budget_v2.pricing_awards where comparison_id=c.id;
 insert into budget_v2.pricing_line_route_events(item_id,actor_id,action,to_stage,comment)
 select item_id,auth.uid(),'sent',stage,coalesce(nullif(btrim(p_comment),''),'Sent for review')
 from budget_v2.pricing_line_routes where comparison_id=c.id;
 update budget_v2.pricing_comparisons set status='line_workflow',submitted_at=now(),updated_at=now() where id=c.id;
end
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_workspace_list(p_scope text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare visible jsonb; result jsonb;
begin
 if p_scope is null or p_scope not in ('active','mine','submitted','archive') then
  raise exception 'Choose Active, Mine, Submitted or Archive';
 end if;
 if not exists(select 1 from budget_v2.members m join budget_v2.pricing_members p using(user_id)
   where m.user_id=auth.uid() and m.active and p.active and p.can_read) then
  raise exception 'Supplier Pricing read permission required' using errcode='42501';
 end if;
 visible:=case when p_scope='submitted' then public.budget_v2_pricing_my_submissions() else public.budget_v2_pricing_my_comparisons() end;
 select coalesce(jsonb_agg(x.value||jsonb_build_object('created_by_current_user',c.created_by=auth.uid())||case when p_scope='archive' then jsonb_build_object('archived_at',coalesce(closure.closed_at,c.approved_at,c.final_decided_at,c.updated_at),'po_issued',rd.issued_at is not null,'closure_note',closure.note) else '{}'::jsonb end order by
   case when p_scope='archive' then coalesce(closure.closed_at,c.approved_at,c.final_decided_at,c.updated_at) end desc nulls last,
   x.ordinality),'[]'::jsonb)
 into result
 from jsonb_array_elements(visible) with ordinality x(value,ordinality)
 join budget_v2.pricing_comparisons c on c.id=(x.value->>'id')::bigint
 left join budget_v2.pricing_review_rounds rd on (rd.comparison_id,rd.submitted_at)=(c.id,c.submitted_at)
 left join lateral (
   select a.details->>'reason' as note,a.created_at as closed_at from budget_v2.pricing_audit_log a
   where p_scope='archive' and a.entity_type='comparison' and a.entity_id=c.id and a.action='pricing_creator_closed_rejected'
   order by a.id desc limit 1
 ) closure on true
 where (p_scope<>'mine' or c.created_by=auth.uid())
   and (p_scope='archive')=(c.status in ('approved','rejected'));
 return result;
end
$function$;
