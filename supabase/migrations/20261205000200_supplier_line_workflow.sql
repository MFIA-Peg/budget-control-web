begin;

alter table budget_v2.pricing_comparisons
 drop constraint pricing_comparisons_status_check,
 add constraint pricing_comparisons_status_check
 check (status in ('draft','submitted','pending_approval','approved','returned','rejected','cancelled','line_workflow'));

create table budget_v2.pricing_po_issuers (
 user_id uuid references budget_v2.members(user_id) on delete cascade,
 department_id bigint references budget_v2.departments(id) on delete cascade,
 assigned_at timestamptz not null default now(),
 primary key (user_id,department_id)
);
create table budget_v2.pricing_line_routes (
 item_id bigint primary key references budget_v2.pricing_items(id) on delete restrict,
 comparison_id bigint not null references budget_v2.pricing_comparisons(id) on delete restrict,
 stage text not null check (stage in ('project','purchasing','finance','issue','creator','completed')),
 resume_stage text check (resume_stage in ('project','purchasing','finance')),
 position_version integer not null default 1,
 selected_offer_id bigint references budget_v2.pricing_offers(id) on delete restrict,
 finance_actor uuid,
 po_reference text,
 updated_at timestamptz not null default now()
);
create index pricing_line_routes_comparison_stage on budget_v2.pricing_line_routes(comparison_id,stage);
create table budget_v2.pricing_line_route_events (
 id bigint generated always as identity primary key,
 item_id bigint not null references budget_v2.pricing_line_routes(item_id) on delete restrict,
 actor_id uuid not null,
 action text not null,
 from_stage text,
 to_stage text not null,
 comment text not null,
 event_data jsonb not null default '{}'::jsonb,
 recorded_at timestamptz not null default now()
);
create index pricing_line_route_events_item on budget_v2.pricing_line_route_events(item_id,id);
alter table budget_v2.pricing_po_issuers enable row level security;
alter table budget_v2.pricing_line_routes enable row level security;
alter table budget_v2.pricing_line_route_events enable row level security;
revoke all on budget_v2.pricing_po_issuers,budget_v2.pricing_line_routes,budget_v2.pricing_line_route_events
 from public,anon,authenticated;

create function budget_v2.pricing_line_role(
 p_user uuid,p_stage text,p_project bigint,p_department bigint,p_creator uuid
) returns boolean language sql stable set search_path='' as $$
 select exists(select 1 from budget_v2.members m where m.user_id=p_user and m.active)
 and case p_stage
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
   where m.user_id=p_user and m.active and m.finance_admin and pm.active and pm.can_approve
   and (m.system_admin or exists(select 1 from budget_v2.member_department_access a
    where a.user_id=p_user and a.department_id=p_department and a.can_final_approve)))
  when 'issue' then p_user<>p_creator and exists(
   select 1 from budget_v2.pricing_po_issuers a where a.user_id=p_user and a.department_id=p_department)
   and not exists(select 1 from budget_v2.pricing_project_managers pm where pm.user_id=p_user)
  else false
 end
$$;

create function budget_v2.pricing_line_route_available(
 p_stage text,p_project bigint,p_department bigint,p_creator uuid
) returns boolean language sql stable set search_path='' as $$
 select exists(select 1 from budget_v2.members m
  where m.active and budget_v2.pricing_line_role(m.user_id,p_stage,p_project,p_department,p_creator))
$$;

create function public.budget_v2_pricing_line_dispatch_options(p_comparison_id bigint)
returns jsonb language sql stable security definer set search_path='' as $$
 select coalesce(jsonb_agg(route.stage order by route.position),'[]')
 from budget_v2.pricing_comparisons c
 cross join (values ('purchasing',1),('project',2),('finance',3)) route(stage,position)
 where c.id=p_comparison_id and c.status in ('draft','returned') and c.target_order_id is not null
   and budget_v2.pricing_line_role(auth.uid(),'creator',c.project_id,c.department_id,c.created_by)
   and budget_v2.pricing_line_route_available(route.stage,c.project_id,c.department_id,c.created_by)
$$;

create function public.budget_v2_pricing_line_dispatch(p_comparison_id bigint,p_destination text,p_comment text)
returns void language plpgsql security definer set search_path='' as $$
declare c budget_v2.pricing_comparisons%rowtype;
begin
 select * into c from budget_v2.pricing_comparisons where id=p_comparison_id for update;
 if not found or c.status not in ('draft','returned') or c.target_order_id is null
  or not budget_v2.pricing_line_role(auth.uid(),'creator',c.project_id,c.department_id,c.created_by)
  then raise exception 'Only the authorized creator can send an editable customer PO comparison' using errcode='42501'; end if;
 if p_destination is null or p_destination not in ('purchasing','project','finance') or not
  budget_v2.pricing_line_route_available(p_destination,c.project_id,c.department_id,c.created_by)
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
$$;

create function public.budget_v2_pricing_issuer_permissions(
 p_user uuid default null,p_department bigint default null,p_grant boolean default null
) returns jsonb language plpgsql security definer set search_path='' as $$
begin
 if not exists(select 1 from budget_v2.members where user_id=auth.uid() and active and system_admin)
  then raise exception 'System Administrator access required' using errcode='42501'; end if;
 if p_grant is true then
  if not exists(select 1 from budget_v2.members where user_id=p_user and active)
   or exists(select 1 from budget_v2.pricing_project_managers where user_id=p_user)
   then raise exception 'Select an active account without blind Project Manager assignments'; end if;
  insert into budget_v2.pricing_po_issuers(user_id,department_id) values(p_user,p_department) on conflict do nothing;
 elsif p_grant is false then
  delete from budget_v2.pricing_po_issuers where user_id=p_user and department_id=p_department;
 end if;
 return jsonb_build_object(
  'members',(select coalesce(jsonb_agg(jsonb_build_object('id',user_id,'name',display_name) order by display_name),'[]')
   from budget_v2.members m where m.active
    and not exists(select 1 from budget_v2.pricing_project_managers a where a.user_id=m.user_id)),
  'departments',(select coalesce(jsonb_agg(jsonb_build_object('id',id,'name',name) order by name),'[]')
   from budget_v2.departments),
  'assignments',(select coalesce(jsonb_agg(jsonb_build_object('user_id',a.user_id,'department_id',a.department_id,
   'member',m.display_name,'department',d.name) order by m.display_name,d.name),'[]')
   from budget_v2.pricing_po_issuers a join budget_v2.members m on m.user_id=a.user_id
   join budget_v2.departments d on d.id=a.department_id));
end
$$;

create function public.budget_v2_pricing_line_inbox_access()
returns boolean language sql stable security definer set search_path='' as $$
 select exists(
  select 1 from budget_v2.pricing_po_issuers a join budget_v2.members m using(user_id)
  where a.user_id=auth.uid() and m.active
   and not exists(select 1 from budget_v2.pricing_project_managers pm where pm.user_id=a.user_id))
$$;

create function public.budget_v2_pricing_line_inbox_stages()
returns jsonb language sql stable security definer set search_path='' as $$
 select coalesce(jsonb_agg(stages.stage order by stages.position),'[]')
 from (values ('creator',1),('project',2),('purchasing',3),('finance',4),('issue',5)) stages(stage,position)
 where case stages.stage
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
     when 'finance' then m.finance_admin and p.can_approve
      and (m.system_admin or exists(select 1 from budget_v2.member_department_access a
       where a.user_id=m.user_id and a.can_final_approve))
    end
  )
 end
$$;

create function public.budget_v2_pricing_line_inbox()
returns jsonb language sql stable security definer set search_path='' as $$
 select coalesce(jsonb_agg(jsonb_build_object(
  'item_id',i.id,'line',i.line_no,'code',i.item_code,'description',
  case when r.stage='project' and exists(
   select 1 from budget_v2.pricing_comparison_suppliers s where s.comparison_id=c.id
    and nullif(btrim(s.supplier_name_snapshot),'') is not null
    and strpos(lower(i.description),lower(btrim(s.supplier_name_snapshot)))>0
  ) then 'Description withheld for blind review' else i.description end,
  'quantity',i.quantity,'unit',i.unit,'comparison',c.comparison_no,'comparison_id',c.id,
  'stage',r.stage,'version',r.position_version,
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
   'action',e.action,'comment',case when r.stage='project' and e.from_stage is distinct from 'project'
    then null else e.comment end,'date',e.recorded_at) order by e.id),'[]')
   from budget_v2.pricing_line_route_events e where e.item_id=i.id)
 ) order by c.comparison_no,i.line_no),'[]')
 from budget_v2.pricing_line_routes r join budget_v2.pricing_items i on i.id=r.item_id
 join budget_v2.pricing_comparisons c on c.id=r.comparison_id
 where budget_v2.pricing_line_role(auth.uid(),r.stage,c.project_id,c.department_id,c.created_by)
   and (r.stage<>'issue' or r.finance_actor is distinct from auth.uid())
   and (r.stage<>'finance' or not exists(select 1 from budget_v2.pricing_line_route_events e
    where e.item_id=r.item_id and e.from_stage in ('project','purchasing') and e.actor_id=auth.uid()))
$$;

create function public.budget_v2_pricing_line_advance(
 p_item_id bigint,p_version integer,p_action text,p_comment text,
 p_offer_id bigint default null,p_po_reference text default null,p_description text default null,
 p_revised_prices jsonb default '[]'::jsonb
) returns text language plpgsql security definer set search_path='' as $$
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
 if not budget_v2.pricing_line_role(auth.uid(),r.stage,c.project_id,c.department_id,c.created_by)
  or (r.stage='issue' and r.finance_actor=auth.uid())
  or (r.stage='finance' and exists(select 1 from budget_v2.pricing_line_route_events e
   where e.item_id=p_item_id and e.from_stage in ('project','purchasing') and e.actor_id=auth.uid()))
  then raise exception 'This line is not assigned to your role' using errcode='42501'; end if;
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
  and budget_v2.pricing_line_role(m.user_id,next_stage,c.project_id,c.department_id,c.created_by)
  and (next_stage<>'issue' or m.user_id<>auth.uid())
  and (next_stage<>'finance' or (m.user_id<>auth.uid() and not exists(
   select 1 from budget_v2.pricing_line_route_events e where e.item_id=p_item_id
    and e.from_stage in ('project','purchasing') and e.actor_id=m.user_id)))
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
$$;

create function public.budget_v2_pricing_completed_customer_order_lines(p_order_id bigint)
returns jsonb language sql stable security definer set search_path='' as $$
 select coalesce(jsonb_agg(jsonb_build_object('comparison',c.comparison_no,'line',i.line_no,
  'item_code',i.item_code,'description',i.description,'quantity',i.quantity,'unit',i.unit,
  'supplier',s.supplier_name_snapshot,'po_reference',r.po_reference) order by c.comparison_no,i.line_no),'[]')
 from budget_v2.pricing_line_routes r join budget_v2.pricing_comparisons c on c.id=r.comparison_id
 join budget_v2.pricing_items i on i.id=r.item_id
 join budget_v2.pricing_offers o on o.id=r.selected_offer_id
 join budget_v2.pricing_comparison_suppliers s on s.id=o.comparison_supplier_id
 where r.stage='completed' and c.target_order_id=p_order_id and c.status='approved'
 and budget_v2.can_access_pricing_department(c.department_id,'read')
 and exists(select 1 from budget_v2.pricing_members p where p.user_id=auth.uid() and p.active and p.can_read)
$$;

create function public.budget_v2_pricing_line_history(p_comparison_id bigint)
returns jsonb language sql stable security definer set search_path='' as $$
 select coalesce(jsonb_agg(jsonb_build_object('line',i.line_no,'action',e.action,'from_stage',e.from_stage,
  'to_stage',e.to_stage,'comment',e.comment,'at',e.recorded_at,'actor',m.display_name,
  'po_reference',e.event_data->>'po_reference') order by e.id),'[]')
 from budget_v2.pricing_line_route_events e join budget_v2.pricing_line_routes r on r.item_id=e.item_id
 join budget_v2.pricing_comparisons c on c.id=r.comparison_id join budget_v2.pricing_items i on i.id=r.item_id
 left join budget_v2.members m on m.user_id=e.actor_id
 where c.id=p_comparison_id and budget_v2.can_access_pricing_department(c.department_id,'read')
   and exists(select 1 from budget_v2.pricing_members p where p.user_id=auth.uid() and p.active and p.can_read)
$$;

revoke all on function budget_v2.pricing_line_role(uuid,text,bigint,bigint,uuid),
 budget_v2.pricing_line_route_available(text,bigint,bigint,uuid) from public,anon,authenticated;
revoke all on function public.budget_v2_pricing_line_dispatch_options(bigint),
 public.budget_v2_pricing_line_dispatch(bigint,text,text),
 public.budget_v2_pricing_issuer_permissions(uuid,bigint,boolean),
 public.budget_v2_pricing_line_inbox_access(),public.budget_v2_pricing_line_inbox(),
 public.budget_v2_pricing_line_inbox_stages(),
 public.budget_v2_pricing_line_advance(bigint,integer,text,text,bigint,text,text,jsonb),
 public.budget_v2_pricing_completed_customer_order_lines(bigint),
 public.budget_v2_pricing_line_history(bigint) from public,anon;
grant execute on function public.budget_v2_pricing_line_dispatch_options(bigint),
 public.budget_v2_pricing_line_dispatch(bigint,text,text),
 public.budget_v2_pricing_issuer_permissions(uuid,bigint,boolean),
 public.budget_v2_pricing_line_inbox_access(),public.budget_v2_pricing_line_inbox(),
 public.budget_v2_pricing_line_inbox_stages(),
 public.budget_v2_pricing_line_advance(bigint,integer,text,text,bigint,text,text,jsonb),
 public.budget_v2_pricing_completed_customer_order_lines(bigint),
 public.budget_v2_pricing_line_history(bigint) to authenticated;
notify pgrst,'reload schema';
commit;
