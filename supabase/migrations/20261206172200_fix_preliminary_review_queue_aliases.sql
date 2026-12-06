-- Qualify SQL aliases distinctly from PL/pgSQL row variables in reviewer queue.
CREATE OR REPLACE FUNCTION public.budget_v2_pricing_preliminary_review(p_action text, p_comparison_id bigint DEFAULT NULL::bigint, p_recipient uuid DEFAULT NULL::uuid, p_role text DEFAULT NULL::text, p_note text DEFAULT NULL::text, p_order_id bigint DEFAULT NULL::bigint, p_version integer DEFAULT NULL::integer, p_budget_project_id bigint DEFAULT NULL::bigint, p_budget_revision integer DEFAULT NULL::integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
 actor uuid:=auth.uid(); c budget_v2.pricing_comparisons; r budget_v2.pricing_preliminary_reviews;
 o budget_v2.orders; owner_access boolean; reviewer_access boolean; decision_access boolean; target_access boolean; blind boolean;
 next_state text; new_number text; offers jsonb; requests jsonb; budgets jsonb; note text:=nullif(btrim(p_note),'');
begin
 if not exists(select 1 from budget_v2.members m where m.user_id=actor and m.active) then
  raise exception 'An active workflow account is required' using errcode='42501';
 end if;
 if p_action='queue' then
  return coalesce((select jsonb_agg(jsonb_build_object(
    'id',cmp.id,'number',cmp.comparison_no,'state',pr.state,'date',cmp.comparison_date,
    'can_manage',budget_v2.pricing_line_role(actor,'creator',cmp.project_id,cmp.department_id,cmp.created_by)
   ) order by pr.updated_at desc)
   from budget_v2.pricing_preliminary_reviews pr join budget_v2.pricing_comparisons cmp on cmp.id=pr.comparison_id
   where cmp.is_preliminary and (budget_v2.pricing_line_role(actor,'creator',cmp.project_id,cmp.department_id,cmp.created_by)
    or (pr.recipient=actor and pr.state in ('in_review','awaiting_link') and budget_v2.pricing_preliminary_recipient(cmp,cmp.created_by,actor,pr.recipient_role)))),'[]');
 end if;
 if p_action in ('options','detail') then
  select * into c from budget_v2.pricing_comparisons where id=p_comparison_id;
 else
  select * into c from budget_v2.pricing_comparisons where id=p_comparison_id for update;
 end if;
 if not found or not c.is_preliminary or c.status<>'draft' or c.target_order_id is not null then
  raise exception 'This preliminary comparison is unavailable' using errcode='42501';
 end if;
 select * into r from budget_v2.pricing_preliminary_reviews where comparison_id=c.id;
 owner_access:=budget_v2.pricing_line_role(actor,'creator',c.project_id,c.department_id,c.created_by);
 reviewer_access:=coalesce(r.recipient=actor and r.state in ('in_review','awaiting_link')
   and budget_v2.pricing_preliminary_recipient(c,c.created_by,actor,r.recipient_role),false);
 decision_access:=reviewer_access and r.state='in_review';
 target_access:=owner_access and budget_v2.can_access_pricing_department(c.department_id,'edit');
 if p_action='options' and owner_access then
  if r.state is not null and r.state not in ('returned') then raise exception 'Refresh the list. This comparison is already in review or closed.';end if;
  return jsonb_build_object('preliminary',true,'recipients',coalesce((
   select jsonb_agg(jsonb_build_object('id',m.user_id,'name',m.display_name,'role',s.role) order by s.role,m.display_name,m.user_id)
   from budget_v2.members m cross join (values ('project'),('purchasing')) s(role)
   where m.active and budget_v2.pricing_preliminary_recipient(c,actor,m.user_id,s.role)),'[]'));
 end if;
 if p_action='detail' and (owner_access or reviewer_access) and r.comparison_id is not null then
  blind:=not owner_access and r.recipient_role='project';
  with aliases as (
   select s.*,row_number() over(order by md5(s.id::text||':'||actor::text)) n
   from budget_v2.pricing_comparison_suppliers s where s.comparison_id=c.id
  )
  select coalesce(jsonb_agg(jsonb_build_object('line',i.line_no,
   'item',case when blind then budget_v2.pricing_blind_alternative(c.id,i.description) else i.description end,
   'qty',i.quantity,'unit',i.unit,'offers',coalesce((
    select jsonb_agg(jsonb_build_object(
     'supplier',case when blind then 'Supplier '||a.n else a.supplier_name_snapshot end,
     'price',po.net_unit_price_sar,
     'alternative',case when blind then budget_v2.pricing_blind_alternative(c.id,po.alternative_description) else po.alternative_description end,
     'note',case when not blind then po.price_note end) order by a.n,po.id)
    from aliases a join budget_v2.pricing_offers po on po.comparison_supplier_id=a.id where po.item_id=i.id),'[]')) order by i.line_no),'[]')
  into offers from budget_v2.pricing_items i where i.comparison_id=c.id;
  if (owner_access or reviewer_access) and r.state='awaiting_link' then
   select coalesce(jsonb_agg(jsonb_build_object('id',o1.id,'number',coalesce(o1.order_number,o1.code)) order by o1.order_number),'[]') into requests
   from budget_v2.orders o1 where o1.closed_at is null
    and (target_access or budget_v2.can_access_budget_order(o1.id,'view')) and (o1.primary_department_id=c.department_id or exists(
    select 1 from budget_v2.order_departments od where od.order_id=o1.id and od.department_id=c.department_id));
   select coalesce(jsonb_agg(jsonb_build_object('project_id',b.project_id,'revision',b.revision,'name',b.name) order by b.name,b.revision desc),'[]')
    into budgets from (
     select distinct x.project_id,x.revision,p.name from budget_v2.budget_changes x
     join budget_v2.projects p on p.id=x.project_id
     where x.department_id=c.department_id and budget_v2.can_access_budget_department(c.department_id,'view')
      and budget_v2.can_access_budget_project(x.project_id,'view')
    ) b;
  end if;
  return jsonb_build_object('number',c.comparison_no,'title',case when not blind then c.title end,
   'state',r.state,'version',r.version,'can_decide',decision_access,'can_manage',owner_access,
   'note',r.review_note,'items',offers,'requests',coalesce(requests,'[]'),'budgets',coalesce(budgets,'[]'),
   'can_reopen',r.state='archived' and target_access,
   'can_dispose',r.state='awaiting_link' and (owner_access or reviewer_access),
   'budget_reference',case when budget_v2.can_access_budget_project(r.budget_project_id,'view')
      then jsonb_build_object('project_id',r.budget_project_id,'revision',r.budget_revision,'name',(select name from budget_v2.projects where id=r.budget_project_id)) end);
 end if;
 if p_action='send' and owner_access and (r.state is null or r.state='returned')
   and budget_v2.pricing_preliminary_recipient(c,actor,p_recipient,p_role) then
  if not exists(select 1 from budget_v2.pricing_offers x where x.comparison_id=c.id) then
   raise exception 'Enter at least one supplier offer before sending for preliminary review';
  end if;
  insert into budget_v2.pricing_preliminary_reviews as cur(comparison_id,recipient,recipient_role,state)
  values(c.id,p_recipient,p_role,'in_review') on conflict(comparison_id) do update
  set recipient=excluded.recipient,recipient_role=excluded.recipient_role,state='in_review',review_note=null,
   version=cur.version+1,updated_at=now();
  next_state:='in_review';
 elsif p_action='withdraw' and owner_access and r.state='in_review' and r.version=p_version then
  next_state:='returned';
  update budget_v2.pricing_preliminary_reviews set state=next_state,review_note='Withdrawn by the creator',
   version=version+1,updated_at=now() where comparison_id=c.id;
 elsif p_action in ('approve','return') and decision_access and r.version=p_version then
  if p_action='return' and note is null then raise exception 'Enter a reason for returning this pricing';end if;
  next_state:=case when p_action='approve' then 'awaiting_link' else 'returned' end;
  update budget_v2.pricing_preliminary_reviews set state=next_state,review_note=note,version=version+1,updated_at=now() where comparison_id=c.id;
 elsif p_action='reopen' and owner_access and r.state='archived' and r.version=p_version
   and budget_v2.can_access_pricing_department(c.department_id,'edit') then
  next_state:='awaiting_link';
  update budget_v2.pricing_preliminary_reviews set state=next_state,version=version+1,updated_at=now() where comparison_id=c.id;
 elsif p_action in ('link','archive','budget') and (owner_access or reviewer_access) and r.state='awaiting_link' and r.version=p_version then
  next_state:=case p_action when 'link' then 'linked' when 'budget' then 'budget_reference' else 'archived' end;
  if p_action='budget' and not exists (
   select 1 from budget_v2.budget_changes x where x.project_id=p_budget_project_id and x.revision=p_budget_revision
    and x.department_id=c.department_id and budget_v2.can_access_budget_department(c.department_id,'view')
    and budget_v2.can_access_budget_project(x.project_id,'view')
  ) then raise exception 'Choose an available budget revision in the original department';end if;
  if p_action='link' then
   select * into o from budget_v2.orders where id=p_order_id and closed_at is null for share;
   if not found or not (target_access or budget_v2.can_access_budget_order(o.id,'view'))
    or not (coalesce(o.primary_department_id=c.department_id,false) or exists(
    select 1 from budget_v2.order_departments od where od.order_id=o.id and od.department_id=c.department_id)) then
    raise exception 'Select an open Client Purchase Request in the original department';
   end if;
  end if;
  update budget_v2.pricing_preliminary_reviews set state=next_state,version=version+1,updated_at=now(),
   budget_project_id=case when p_action='budget' then p_budget_project_id end,
   budget_revision=case when p_action='budget' then p_budget_revision end where comparison_id=c.id;
  if p_action='link' then
   select upper(left(d.name,3))||'-'||right(coalesce(nullif(o.order_number,''),o.code),6)||'-'||lpad(c.id::text,greatest(length(c.id::text),5),'0')
    into new_number from budget_v2.departments d where d.id=c.department_id;
   if exists(select 1 from budget_v2.pricing_comparisons cc where cc.comparison_no=new_number and cc.id<>c.id) then new_number:=c.comparison_no;end if;
   update budget_v2.pricing_comparisons set is_preliminary=false,target_order_id=o.id,project_id=o.project_id,
    customer_id=o.customer_id,comparison_no=coalesce(new_number,c.comparison_no),updated_at=now() where id=c.id;
   update budget_v2.pricing_items set category_code=coalesce(category_code,'MAT'),budget_date=coalesce(budget_date,c.comparison_date)
    where comparison_id=c.id;
  end if;
 else
  raise exception 'Action unavailable. Refresh the comparison and check the assigned role.' using errcode='42501';
 end if;
 insert into budget_v2.pricing_audit_log(actor,entity_type,entity_id,action,details)
 values(actor,'comparison',c.id,'preliminary_review_'||p_action,jsonb_strip_nulls(jsonb_build_object(
  'state',next_state,'note',note,'recipient',p_recipient,'role',p_role,'order_id',case when p_action='link' then o.id end,
  'budget_project_id',case when p_action='budget' then p_budget_project_id end,'budget_revision',case when p_action='budget' then p_budget_revision end)));
 return jsonb_build_object('state',next_state,'number',coalesce(new_number,c.comparison_no));
end
$function$;
notify pgrst,'reload schema';
