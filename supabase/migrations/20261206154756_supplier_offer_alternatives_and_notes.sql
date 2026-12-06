-- A supplier can quote an original and a single distinct alternative on one
-- requested item. Neither the option nor its price note belongs in the catalog.
alter table budget_v2.pricing_offers
 add column alternative_description text,
 add column price_note text,
 add constraint pricing_offers_alternative_description_valid check (
  alternative_description is null or char_length(btrim(alternative_description)) between 1 and 400
 ),
 add constraint pricing_offers_price_note_valid check (
  price_note is null or char_length(btrim(price_note)) between 1 and 600
 );
create unique index pricing_offers_original_unique on budget_v2.pricing_offers
 (comparison_id,item_id,comparison_supplier_id) where alternative_description is null;
create unique index pricing_offers_alternative_unique on budget_v2.pricing_offers
 (comparison_id,item_id,comparison_supplier_id) where alternative_description is not null;
alter table budget_v2.pricing_offers drop constraint pricing_offers_comparison_id_item_id_comparison_supplier_id_key;

-- Old supplier-index-based approval paths cannot select a specific variant.
-- Existing rows and alternative-free comparisons continue on their current paths.
create function budget_v2.pricing_require_variant_workflow()
returns trigger language plpgsql security definer set search_path='' as $$
begin
 if new.status in ('submitted','pending_approval') and old.status is distinct from new.status
 and exists(select 1 from budget_v2.pricing_offers o where o.comparison_id=new.id
             and o.alternative_description is not null) then
  raise exception 'Send comparisons with alternative offers through the item-by-item workflow';
 end if;
 return new;
end
$$;
revoke all on function budget_v2.pricing_require_variant_workflow() from public,anon,authenticated;
create trigger pricing_require_variant_workflow before update of status on budget_v2.pricing_comparisons
 for each row execute function budget_v2.pricing_require_variant_workflow();

-- Use the existing exact supplier-name suppression policy for blind labels.
create function budget_v2.pricing_blind_alternative(p_comparison_id bigint,p_value text)
returns text language sql stable set search_path='' as $$
 select case when exists (
  select 1 from budget_v2.pricing_comparison_suppliers s
  where s.comparison_id=p_comparison_id and nullif(btrim(s.supplier_name_snapshot),'') is not null
    and strpos(lower(p_value),lower(btrim(s.supplier_name_snapshot)))>0
 ) then 'Alternative specifications withheld for blind review' else p_value end
$$;
revoke all on function budget_v2.pricing_blind_alternative(bigint,text) from public,anon,authenticated;

CREATE OR REPLACE FUNCTION budget_v2.pricing_write_comparison(p_payload jsonb, p_submit boolean)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
 v_user uuid := auth.uid(); v_role text; v_id bigint; v_no text; v_date date; v_requested_id bigint; v_old_status text; v_creator uuid;
 v_supplier jsonb; v_item jsonb; v_offer jsonb; v_sid bigint; v_csid bigint;
 v_item_id bigint; v_offer_id bigint; v_item_no integer; v_supplier_no integer;
 v_award_no integer; v_offer_count integer; v_supplier_count integer;
 v_alternative text; v_price_note text;
begin
 if v_user is null then raise exception 'Authentication required'; end if;
 select role into v_role from budget_v2.pricing_members where user_id=v_user and active;
 if v_role is null then raise exception 'No active Supplier Pricing permission'; end if;
 if length(btrim(coalesce(p_payload->>'title','')))=0 then raise exception 'Comparison title is required'; end if;
 if jsonb_typeof(p_payload->'items') is distinct from 'array' or jsonb_array_length(p_payload->'items')=0 then raise exception 'At least one item is required'; end if;
 if jsonb_typeof(p_payload->'suppliers') is distinct from 'array' or jsonb_array_length(p_payload->'suppliers')=0 then raise exception 'At least one supplier is required'; end if;
 perform budget_v2.pricing_reconcile_shared_masters(p_payload);
 v_supplier_count := jsonb_array_length(p_payload->'suppliers');
 if exists(select lower(btrim(value->>'name')) from jsonb_array_elements(p_payload->'suppliers') group by 1 having count(*)>1) then raise exception 'Supplier names must be unique within a comparison'; end if;
 v_date := coalesce(nullif(p_payload->>'date','')::date,current_date);
 v_requested_id := nullif(p_payload->>'comparison_id','')::bigint;
 if v_requested_id is null then
  v_no := 'PR-'||to_char(v_date,'YYYYMMDD')||'-'||upper(substr(gen_random_uuid()::text,1,8));
  insert into budget_v2.pricing_comparisons(comparison_no,title,comparison_date,notes,status,created_by,submitted_at)
  values(v_no,left(btrim(p_payload->>'title'),300),v_date,nullif(p_payload->>'notes',''),case when p_submit then 'submitted' else 'draft' end,v_user,case when p_submit then now() else null end) returning id into v_id;
 else
  select status,created_by,comparison_no into v_old_status,v_creator,v_no
  from budget_v2.pricing_comparisons where id=v_requested_id for update;
  if v_creator is distinct from v_user or v_old_status not in ('draft','returned') then
   raise exception 'Only your own draft or returned comparison can be edited';
  end if;
  if p_payload->>'offer_variant_schema' is distinct from '1' and exists (
    select 1 from budget_v2.pricing_offers o where o.comparison_id=v_requested_id and
    (o.alternative_description is not null or o.price_note is not null)
  ) then raise exception 'Reload the updated comparison editor before changing alternatives or price notes';end if;
  v_id := v_requested_id;
  update budget_v2.pricing_comparisons set title=left(btrim(p_payload->>'title'),300),comparison_date=v_date,
   notes=nullif(p_payload->>'notes',''),status=case when p_submit then 'submitted' else 'draft' end,
   submitted_at=case when p_submit then now() else null end,returned_by=null,returned_at=null,return_reason=null,
   updated_at=now() where id=v_id;
  delete from budget_v2.pricing_awards where comparison_id=v_id;
  delete from budget_v2.pricing_offers where comparison_id=v_id;
  delete from budget_v2.pricing_items where comparison_id=v_id;
  delete from budget_v2.pricing_comparison_suppliers where comparison_id=v_id;
 end if;
 for v_supplier,v_supplier_no in select value,(ordinality-1)::integer from jsonb_array_elements(p_payload->'suppliers') with ordinality loop
  if length(btrim(coalesce(v_supplier->>'name','')))=0 then raise exception 'Supplier name is required'; end if;
  select id into strict v_sid from budget_v2.pricing_suppliers
   where is_active and lower(btrim(name))=lower(btrim(v_supplier->>'name'));
  insert into budget_v2.pricing_comparison_suppliers(comparison_id,supplier_id,sort_order,supplier_name_snapshot,payment_terms)
  values(v_id,v_sid,v_supplier_no+1,btrim(v_supplier->>'name'),nullif(btrim(v_supplier->>'payment_terms'),'')) returning id into v_csid;
 end loop;
 for v_item,v_item_no in select value,ordinality::integer from jsonb_array_elements(p_payload->'items') with ordinality loop
  if length(btrim(coalesce(v_item->>'description','')))=0 or coalesce((v_item->>'quantity')::numeric,0)<=0 or length(btrim(coalesce(v_item->>'unit','')))=0 then
   raise exception 'Every item needs a description, positive quantity, and unit';
  end if;
  insert into budget_v2.pricing_items(comparison_id,line_no,item_code,description,model_year,quantity,unit)
  values(v_id,v_item_no,nullif(btrim(v_item->>'item_code'),''),btrim(v_item->>'description'),nullif(v_item->>'model_year','')::integer,(v_item->>'quantity')::numeric,btrim(v_item->>'unit')) returning id into v_item_id;
  v_award_no := nullif(v_item->>'award_supplier_index','')::integer; v_offer_count := 0;
  for v_offer in select value from jsonb_array_elements(coalesce(v_item->'offers','[]'::jsonb)) loop
   select (ordinality-1)::integer into v_supplier_no from jsonb_array_elements(p_payload->'suppliers') with ordinality
    where lower(btrim(value->>'name'))=lower(btrim(v_offer->>'supplier_name'));
   if v_supplier_no is null then raise exception 'Offer supplier does not match a participant'; end if;
   select cs.id,s.id into v_csid,v_sid from budget_v2.pricing_comparison_suppliers cs
    join budget_v2.pricing_suppliers s on s.id=cs.supplier_id
    where cs.comparison_id=v_id and lower(btrim(s.name))=lower(btrim(v_offer->>'supplier_name'));
   if coalesce(jsonb_typeof(v_offer->'alternative_description'),'null') not in ('null','string')
      or coalesce(jsonb_typeof(v_offer->'price_note'),'null') not in ('null','string') then
     raise exception 'Alternative specifications and price notes must be text';end if;
   v_alternative:=nullif(btrim(v_offer->>'alternative_description'),'');
   v_price_note:=nullif(btrim(v_offer->>'price_note'),'');
   if v_offer ? 'alternative_description' and v_offer->'alternative_description'<>'null'::jsonb and v_alternative is null
     then raise exception 'Enter the alternative specifications';end if;
   if char_length(v_alternative)>400 or char_length(v_price_note)>600 then
     raise exception 'Maximum 400 characters for alternative specifications and 600 for a price note';end if;
   if v_alternative is not null and p_submit then
     raise exception 'Save this comparison as a draft and send it through the item-by-item workflow';end if;
   if exists(select 1 from budget_v2.pricing_offers o where o.comparison_id=v_id and o.item_id=v_item_id
      and o.comparison_supplier_id=v_csid and (o.alternative_description is null)=(v_alternative is null))
     then raise exception 'Each supplier can quote one original and one alternative per item';end if;
   insert into budget_v2.pricing_offers(comparison_id,item_id,comparison_supplier_id,gross_unit_price_sar,discount_percent,created_by,alternative_description,price_note)
   values(v_id,v_item_id,v_csid,(v_offer->>'gross_unit_price_sar')::numeric,coalesce(nullif(v_offer->>'discount_percent','')::numeric,0),v_user,v_alternative,v_price_note)
   returning id into v_offer_id;
   v_offer_count := v_offer_count+1;
   if v_award_no=v_supplier_no and v_alternative is null then
    insert into budget_v2.pricing_awards(comparison_id,item_id,offer_id,selected_by) values(v_id,v_item_id,v_offer_id,v_user);
   end if;
  end loop;
  if p_submit and (v_offer_count=0 or v_award_no is null or not exists(select 1 from budget_v2.pricing_awards a where a.comparison_id=v_id and a.item_id=v_item_id)) then
   raise exception 'Every item needs offers and a selected winning supplier before submission';
  end if;
 end loop;
 insert into budget_v2.pricing_audit_log(actor,entity_type,entity_id,action,details)
 values(v_user,'comparison',v_id,case when p_submit then 'submitted' else 'created' end,
  jsonb_build_object('comparison_no',v_no,'item_count',v_item_no,'supplier_count',v_supplier_count));
 return jsonb_build_object('id',v_id,'comparison_no',v_no,'status',case when p_submit then 'submitted' else 'draft' end);
end;
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_get_report_unscoped(p_comparison_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$declare v jsonb;begin
 if not exists(select 1 from budget_v2.pricing_members where user_id=auth.uid() and active and can_read) then raise exception 'Read permission required';end if;
 select jsonb_build_object('id',c.id,'project_id',c.project_id,'comparison_no',c.comparison_no,'title',c.title,'comparison_date',c.comparison_date,'status',c.status,'notes',c.notes,'created_by_name',coalesce(m.display_name,u.email),'approved_at',c.approved_at,
 'suppliers',(select coalesce(jsonb_agg(jsonb_build_object('id',cs.id,'name',cs.supplier_name_snapshot,'payment_terms',cs.payment_terms) order by cs.sort_order),'[]'::jsonb) from budget_v2.pricing_comparison_suppliers cs where cs.comparison_id=c.id),
 'items',(select coalesce(jsonb_agg(jsonb_build_object('id',i.id,'line_no',i.line_no,'item_code',i.item_code,'description',i.description,'quantity',i.quantity,'unit',i.unit,'selected_offer_id',(select a.offer_id from budget_v2.pricing_awards a where a.comparison_id=i.comparison_id and a.item_id=i.id),'selected_supplier_id',(select o.comparison_supplier_id from budget_v2.pricing_awards a join budget_v2.pricing_offers o on o.id=a.offer_id where a.comparison_id=i.comparison_id and a.item_id=i.id),
 'offers',(select coalesce(jsonb_agg(jsonb_build_object('id',o.id,'alternative_description',o.alternative_description,'price_note',o.price_note,'supplier_id',cs.id,'supplier_name',cs.supplier_name_snapshot,'gross_unit_price_sar',o.gross_unit_price_sar,'discount_percent',o.discount_percent,'net_unit_price_sar',o.net_unit_price_sar,'line_total_sar',case when o.id is null then null else round(o.net_unit_price_sar*i.quantity,2) end) order by cs.sort_order,(o.alternative_description is not null),o.id),'[]'::jsonb) from budget_v2.pricing_comparison_suppliers cs left join budget_v2.pricing_offers o on o.comparison_id=i.comparison_id and o.item_id=i.id and o.comparison_supplier_id=cs.id where cs.comparison_id=i.comparison_id)
 ) order by i.line_no),'[]'::jsonb) from budget_v2.pricing_items i where i.comparison_id=c.id))
 into v from budget_v2.pricing_comparisons c join auth.users u on u.id=c.created_by left join budget_v2.members m on m.user_id=c.created_by where c.id=p_comparison_id;
 if v is null then raise exception 'Comparison not found';end if;return v;
end$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_get_editable_unscoped(p_comparison_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$declare j jsonb;begin
 if not exists(select 1 from budget_v2.pricing_members where user_id=auth.uid() and active and can_edit) then raise exception 'Edit permission required';end if;
 select jsonb_build_object('id',c.id,'title',c.title,'comparison_date',c.comparison_date,'notes',c.notes,'status',c.status,
 'suppliers',(select coalesce(jsonb_agg(jsonb_build_object('name',cs.supplier_name_snapshot,'payment_terms',cs.payment_terms,'supply_terms',cs.supply_terms,'delivery_notes',cs.delivery_notes,'quote_attachment_path',cs.quote_attachment_path) order by cs.sort_order),'[]'::jsonb) from budget_v2.pricing_comparison_suppliers cs where cs.comparison_id=c.id),
 'items',(select coalesce(jsonb_agg(jsonb_build_object('item_code',i.item_code,'description',i.description,'quantity',i.quantity,'unit',i.unit,
 'award_supplier_index',(select cs.sort_order-1 from budget_v2.pricing_awards a join budget_v2.pricing_offers o on o.id=a.offer_id join budget_v2.pricing_comparison_suppliers cs on cs.id=o.comparison_supplier_id where a.comparison_id=i.comparison_id and a.item_id=i.id),
 'offers',(select coalesce(jsonb_agg(jsonb_build_object('supplier_index',cs.sort_order-1,'gross_unit_price_sar',o.gross_unit_price_sar,'discount_percent',o.discount_percent,'alternative_description',o.alternative_description,'price_note',o.price_note) order by cs.sort_order,(o.alternative_description is not null),o.id),'[]'::jsonb) from budget_v2.pricing_offers o join budget_v2.pricing_comparison_suppliers cs on cs.id=o.comparison_supplier_id where o.comparison_id=i.comparison_id and o.item_id=i.id)
 ) order by i.line_no),'[]'::jsonb) from budget_v2.pricing_items i where i.comparison_id=c.id))
 into j from budget_v2.pricing_comparisons c where c.id=p_comparison_id and c.created_by=auth.uid() and c.status in('draft','returned');
 if j is null then raise exception 'Comparison not found or is not editable';end if;return j;
end$function$;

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
  'stage',r.stage,'resume_stage',r.resume_stage,'version',r.position_version,'can_act',permission.can_act,
  'po_reference',case when access.supervisor then r.po_reference end,
  'offers',case when r.stage in ('purchasing','finance','issue','creator','completed') then (
   select coalesce(jsonb_agg(jsonb_build_object('id',o.id,'supplier',s.supplier_name_snapshot,
    'unit_price',o.net_unit_price_sar,'gross_unit_price',o.gross_unit_price_sar,
    'payment_terms',s.payment_terms,'alternative_description',o.alternative_description,'price_note',o.price_note) order by s.sort_order,(o.alternative_description is not null),o.id),'[]')
   from budget_v2.pricing_offers o join budget_v2.pricing_comparison_suppliers s
    on s.id=o.comparison_supplier_id and s.comparison_id=c.id
   where o.comparison_id=c.id and o.item_id=i.id
    and (r.stage not in ('issue','completed') or o.id=r.selected_offer_id)
  ) when r.stage='project' then (
   select coalesce(jsonb_agg(jsonb_build_object('id',o.id,'supplier','Supplier '||a.ordinal,
    'unit_price',o.net_unit_price_sar,'alternative_description',budget_v2.pricing_blind_alternative(c.id,o.alternative_description)) order by a.ordinal,(o.alternative_description is not null),o.id),'[]')
   from (select s.id,row_number() over(order by md5(c.id::text||':'||auth.uid()::text||':'||s.id::text)) as ordinal
    from budget_v2.pricing_comparison_suppliers s where s.comparison_id=c.id) a
   join budget_v2.pricing_offers o on o.comparison_supplier_id=a.id
   where o.comparison_id=c.id and o.item_id=i.id
  ) else '[]'::jsonb end,
  'history',(select coalesce(jsonb_agg(jsonb_build_object('stage',e.from_stage,'next_stage',e.to_stage,
   'action',e.action,'recommended_offer_id',case when r.stage<>'project' then e.event_data->'offer_id' end,'comment',case when not access.supervisor and r.stage='project' and e.from_stage is distinct from 'project'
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

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_project_manager_report(p_comparison_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare report jsonb;
begin
  with target as (
    select c.id,c.comparison_no,c.comparison_date
    from budget_v2.pricing_comparisons c
    where c.id=p_comparison_id and (
      (c.status in ('submitted','pending_approval') and budget_v2.pricing_project_manager_eligible(auth.uid())
       and budget_v2.project_manager_assigned_order(auth.uid(),c.target_order_id,c.project_id))
      or (c.status='line_workflow' and exists (
       select 1 from budget_v2.pricing_line_routes r where r.comparison_id=c.id and r.stage='project'
        and budget_v2.pricing_line_can_act(auth.uid(),r.item_id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor)
      )))

  ), aliases as (
    select s.id,s.supplier_name_snapshot,
           row_number() over (order by md5(t.id::text || ':' || auth.uid()::text || ':' || s.id::text)) as ordinal
    from target t join budget_v2.pricing_comparison_suppliers s on s.comparison_id=t.id
  )
  select jsonb_build_object(
    'number',t.comparison_no,'date',t.comparison_date,
    'suppliers',(select coalesce(jsonb_agg('Supplier ' || a.ordinal order by a.ordinal),'[]') from aliases a),
    'items',(select coalesce(jsonb_agg(jsonb_build_object(
      'id',i.id,'line',i.line_no,'item_code',i.item_code,
      'description',case when exists (
        select 1 from aliases a
        where nullif(btrim(a.supplier_name_snapshot),'') is not null
          and strpos(lower(i.description),lower(btrim(a.supplier_name_snapshot))) > 0
      ) then 'Description withheld for blind review' else i.description end,
      'quantity',i.quantity,'unit',i.unit,
      'offers',(select coalesce(jsonb_agg(jsonb_build_object(
        'id',o.id,'supplier',a.ordinal,'unit_price',o.net_unit_price_sar,
        'alternative_description',budget_v2.pricing_blind_alternative(t.id,o.alternative_description),
        'line_total',round(o.net_unit_price_sar*i.quantity,2)
      ) order by a.ordinal,(o.alternative_description is not null),o.id),'[]')
      from aliases a join budget_v2.pricing_offers o on o.comparison_supplier_id=a.id
      where o.comparison_id=t.id and o.item_id=i.id)
    ) order by i.line_no),'[]')
    from budget_v2.pricing_items i where i.comparison_id=t.id)
  ) into report from target t;
  if report is null then raise exception 'Comparison is unavailable for this project' using errcode='42501'; end if;
  return report;
end
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_completed_customer_order_lines(p_order_id bigint)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select coalesce(jsonb_agg(jsonb_build_object('comparison',c.comparison_no,'line',i.line_no,
  'item_code',case when o.alternative_description is null then i.item_code end,
  'description',coalesce(o.alternative_description,i.description),'alternative_description',o.alternative_description,
  'original_item_code',i.item_code,'original_description',i.description,'quantity',i.quantity,'unit',i.unit,
  'supplier',s.supplier_name_snapshot,'po_reference',r.po_reference) order by c.comparison_no,i.line_no),'[]')
 from budget_v2.pricing_line_routes r join budget_v2.pricing_comparisons c on c.id=r.comparison_id
 join budget_v2.pricing_items i on i.id=r.item_id
 join budget_v2.pricing_offers o on o.id=r.selected_offer_id
 join budget_v2.pricing_comparison_suppliers s on s.id=o.comparison_supplier_id
 where r.stage='completed' and c.target_order_id=p_order_id and c.status='approved'
 and budget_v2.can_access_pricing_department(c.department_id,'read')
 and exists(select 1 from budget_v2.pricing_members p where p.user_id=auth.uid() and p.active and p.can_read)
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_materials_for_customer_po(p_order_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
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
   where c.target_order_id=p_order_id and c.status in ('draft','submitted','pending_approval','returned','approved')
     and budget_v2.can_access_pricing_department(c.department_id,'read')
 ), materials as (
   select c.id comparison_id,c.comparison_no,c.title,c.comparison_date,c.status,c.department,c.issued_at,
     i.line_no,case when award.alternative_description is null then i.item_code end item_code,
     coalesce(award.alternative_description,i.description) description,award.alternative_description,
     i.item_code original_item_code,i.description original_description,i.quantity,i.unit,
     case when c.status='approved' then award.net_unit_price_sar else best.net_unit_price_sar end net_unit_price_sar,
     case when c.status='approved' then array[award.supplier_name] else best.supplier_names end supplier_names
   from visible c
   join budget_v2.pricing_items i on i.comparison_id=c.id
   left join lateral (
     select o.net_unit_price_sar, array_agg(distinct s.supplier_name_snapshot order by s.supplier_name_snapshot) supplier_names
     from budget_v2.pricing_offers o
     join budget_v2.pricing_comparison_suppliers s on s.id=o.comparison_supplier_id and s.comparison_id=c.id
     where c.status<>'approved' and o.comparison_id=c.id and o.item_id=i.id
       and o.net_unit_price_sar>=0 and o.alternative_description is null
     group by o.net_unit_price_sar
     order by o.net_unit_price_sar
     limit 1
   ) best on true
   left join lateral (
     select o.net_unit_price_sar, o.alternative_description, s.supplier_name_snapshot supplier_name
     from budget_v2.pricing_awards a
     join budget_v2.pricing_offers o on o.id=a.offer_id and o.comparison_id=c.id and o.item_id=i.id
     join budget_v2.pricing_comparison_suppliers s on s.id=o.comparison_supplier_id and s.comparison_id=c.id
     where c.status='approved' and a.comparison_id=c.id and a.item_id=i.id and o.net_unit_price_sar>=0
   ) award on true
   where (case when c.status='approved' then award.net_unit_price_sar else best.net_unit_price_sar end) is not null
     and (c.status not in ('approved','pending_approval') or c.purchasing_decisions is null or exists(
       select 1 from jsonb_array_elements(c.purchasing_decisions) decision
       where decision->>'item_id'=i.id::text and decision->>'decision'='accepted'
     ))
 )
 select jsonb_build_object(
  'in_pricing',coalesce(jsonb_agg(to_jsonb(m)||jsonb_build_object('line_total_sar',round(m.net_unit_price_sar*m.quantity,2))
   order by m.comparison_date desc,m.comparison_id desc,m.line_no) filter(where m.status<>'approved'),'[]'::jsonb),
  'approved',coalesce(jsonb_agg(to_jsonb(m)||jsonb_build_object('line_total_sar',round(m.net_unit_price_sar*m.quantity,2))
   order by m.comparison_date desc,m.comparison_id desc,m.line_no) filter(where m.status='approved'),'[]'::jsonb))
 into result from materials m;
 return result;
end
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_history()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$ declare v_items jsonb;v_suppliers jsonb;begin
 if not exists(select 1 from budget_v2.members m join budget_v2.pricing_members p using(user_id)
  where m.user_id=auth.uid() and m.active and p.active and p.can_read
  and (m.finance_admin and m.system_admin or exists(select 1 from budget_v2.member_department_access a where a.user_id=m.user_id and a.can_view))) then
  raise exception 'Shared history permission required'; end if;
 select coalesce(jsonb_agg(to_jsonb(x) order by x.comparison_date,x.comparison_no),'[]'::jsonb) into v_items from(
  select i.item_code,i.description,c.comparison_no,c.comparison_date,s.supplier_name_snapshot supplier_name
  from budget_v2.pricing_awards a join budget_v2.pricing_items i on i.id=a.item_id
  join budget_v2.pricing_comparisons c on c.id=a.comparison_id join budget_v2.pricing_offers o on o.id=a.offer_id
  join budget_v2.pricing_comparison_suppliers s on s.id=o.comparison_supplier_id where c.status='approved' and o.alternative_description is null
 )x;
 select coalesce(jsonb_agg(to_jsonb(y) order by y.name),'[]'::jsonb) into v_suppliers from(
  select s.id,s.name,count(distinct c.id) quote_count,count(distinct a.comparison_id) win_count,count(a.item_id) item_wins
  from budget_v2.pricing_suppliers s left join budget_v2.pricing_comparison_suppliers cs on cs.supplier_id=s.id
  left join budget_v2.pricing_comparisons c on c.id=cs.comparison_id and c.status='approved'
  left join budget_v2.pricing_offers o on o.comparison_supplier_id=cs.id and o.comparison_id=c.id
  left join budget_v2.pricing_awards a on a.offer_id=o.id and a.comparison_id=c.id group by s.id,s.name
 )y;
 return jsonb_build_object('item_history',v_items,'supplier_history',v_suppliers);
end $function$;

CREATE OR REPLACE FUNCTION public.budget_v2_shared_item_supplier_history()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$ declare v_items jsonb;v_suppliers jsonb;begin
 if not public.budget_v2_shared_history_access() then raise exception 'Shared item and supplier history permission required'; end if;
 select coalesce(jsonb_agg(to_jsonb(x) order by x.comparison_date,x.comparison_no),'[]'::jsonb) into v_items from(
  select i.item_code,i.description,c.comparison_no,c.comparison_date,s.supplier_name_snapshot supplier_name
  from budget_v2.pricing_awards a join budget_v2.pricing_items i on i.id=a.item_id
  join budget_v2.pricing_comparisons c on c.id=a.comparison_id join budget_v2.pricing_offers o on o.id=a.offer_id
  join budget_v2.pricing_comparison_suppliers s on s.id=o.comparison_supplier_id where c.status='approved' and o.alternative_description is null
 )x;
 select coalesce(jsonb_agg(to_jsonb(y) order by y.name),'[]'::jsonb) into v_suppliers from(
  select s.id,s.name,count(distinct c.id) quote_count,count(distinct a.comparison_id) win_count,count(a.item_id) item_wins
  from budget_v2.pricing_suppliers s left join budget_v2.pricing_comparison_suppliers cs on cs.supplier_id=s.id
  left join budget_v2.pricing_comparisons c on c.id=cs.comparison_id and c.status='approved'
  left join budget_v2.pricing_offers o on o.comparison_supplier_id=cs.id and o.comparison_id=c.id
  left join budget_v2.pricing_awards a on a.offer_id=o.id and a.comparison_id=c.id group by s.id,s.name
 )y;
 return jsonb_build_object('item_history',v_items,'supplier_history',v_suppliers);
end $function$;

notify pgrst,'reload schema';
