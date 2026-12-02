-- Supplier pricing RPCs: staged for review; do not run against production yet.

create or replace function public.budget_v2_pricing_access()
returns jsonb language sql stable security definer set search_path = ''
as $function$
 select jsonb_build_object(
  'can_enter', coalesce((select active from budget_v2.pricing_members where user_id=auth.uid()),false),
  'pricing_admin', coalesce((select active and role='pricing_admin' from budget_v2.pricing_members where user_id=auth.uid()),false),
  'budget_access', coalesce((select active and (finance_admin or system_admin) from budget_v2.members where user_id=auth.uid()),false)
 );
$function$;

create or replace function budget_v2.pricing_write_comparison(p_payload jsonb,p_submit boolean)
returns jsonb language plpgsql security definer set search_path = ''
as $function$
declare
 v_user uuid := auth.uid(); v_role text; v_id bigint; v_no text; v_date date;
 v_supplier jsonb; v_item jsonb; v_offer jsonb; v_sid bigint; v_csid bigint;
 v_item_id bigint; v_offer_id bigint; v_item_no integer; v_supplier_no integer;
 v_award_no integer; v_offer_count integer; v_supplier_count integer;
begin
 if v_user is null then raise exception 'Authentication required'; end if;
 select role into v_role from budget_v2.pricing_members where user_id=v_user and active;
 if v_role is null then raise exception 'No active Supplier Pricing permission'; end if;
 if length(btrim(coalesce(p_payload->>'title','')))=0 then raise exception 'Comparison title is required'; end if;
 if jsonb_typeof(p_payload->'items') is distinct from 'array' or jsonb_array_length(p_payload->'items')=0 then raise exception 'At least one item is required'; end if;
 if jsonb_typeof(p_payload->'suppliers') is distinct from 'array' or jsonb_array_length(p_payload->'suppliers')=0 then raise exception 'At least one supplier is required'; end if;
 v_supplier_count := jsonb_array_length(p_payload->'suppliers');
 v_date := coalesce(nullif(p_payload->>'date','')::date,current_date);
 v_no := 'PR-'||to_char(v_date,'YYYYMMDD')||'-'||upper(substr(gen_random_uuid()::text,1,8));
 insert into budget_v2.pricing_comparisons(comparison_no,title,comparison_date,notes,status,created_by)
 values(v_no,left(btrim(p_payload->>'title'),300),v_date,nullif(p_payload->>'notes',''),case when p_submit then 'submitted' else 'draft' end,v_user) returning id into v_id;
 for v_supplier,v_supplier_no in select value,(ordinality-1)::integer from jsonb_array_elements(p_payload->'suppliers') with ordinality loop
  if length(btrim(coalesce(v_supplier->>'name','')))=0 then raise exception 'Supplier name is required'; end if;
  insert into budget_v2.pricing_suppliers(name,created_by) values(btrim(v_supplier->>'name'),v_user)
  on conflict (lower(btrim(name))) do update set updated_at=now() returning id into v_sid;
  insert into budget_v2.pricing_comparison_suppliers(comparison_id,supplier_id,supplier_name_snapshot,payment_terms)
  values(v_id,v_sid,btrim(v_supplier->>'name'),nullif(btrim(v_supplier->>'payment_terms'),'')) returning id into v_csid;
 end loop;
 for v_item,v_item_no in select value,ordinality::integer from jsonb_array_elements(p_payload->'items') with ordinality loop
  if length(btrim(coalesce(v_item->>'description','')))=0 or coalesce((v_item->>'quantity')::numeric,0)<=0 or length(btrim(coalesce(v_item->>'unit','')))=0 then
   raise exception 'Every item needs a description, positive quantity, and unit';
  end if;
  insert into budget_v2.pricing_items(comparison_id,line_no,description,model_year,quantity,unit)
  values(v_id,v_item_no,btrim(v_item->>'description'),nullif(v_item->>'model_year','')::integer,(v_item->>'quantity')::numeric,btrim(v_item->>'unit')) returning id into v_item_id;
  v_award_no := nullif(v_item->>'award_supplier_index','')::integer; v_offer_count := 0;
  for v_offer in select value from jsonb_array_elements(coalesce(v_item->'offers','[]'::jsonb)) loop
   select (ordinality-1)::integer into v_supplier_no from jsonb_array_elements(p_payload->'suppliers') with ordinality
    where lower(btrim(value->>'name'))=lower(btrim(v_offer->>'supplier_name'));
   if v_supplier_no is null then raise exception 'Offer supplier does not match a participant'; end if;
   select cs.id,s.id into v_csid,v_sid from budget_v2.pricing_comparison_suppliers cs
    join budget_v2.pricing_suppliers s on s.id=cs.supplier_id
    where cs.comparison_id=v_id and lower(btrim(s.name))=lower(btrim(v_offer->>'supplier_name'));
   insert into budget_v2.pricing_offers(comparison_id,item_id,comparison_supplier_id,gross_unit_price_sar,discount_percent,created_by)
   values(v_id,v_item_id,v_csid,(v_offer->>'gross_unit_price_sar')::numeric,coalesce(nullif(v_offer->>'discount_percent','')::numeric,0),v_user)
   returning id into v_offer_id;
   v_offer_count := v_offer_count+1;
   if v_award_no=v_supplier_no then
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

create or replace function public.budget_v2_pricing_save_comparison(p_payload jsonb)
returns jsonb language sql security definer set search_path=''
as $function$ select budget_v2.pricing_write_comparison(p_payload,false); $function$;
create or replace function public.budget_v2_pricing_submit_comparison(p_payload jsonb)
returns jsonb language sql security definer set search_path=''
as $function$ select budget_v2.pricing_write_comparison(p_payload,true); $function$;

revoke all on function budget_v2.pricing_write_comparison(jsonb,boolean) from public,anon,authenticated;
revoke all on function public.budget_v2_pricing_access() from public,anon;
revoke all on function public.budget_v2_pricing_save_comparison(jsonb) from public,anon;
revoke all on function public.budget_v2_pricing_submit_comparison(jsonb) from public,anon;
grant execute on function public.budget_v2_pricing_access() to authenticated;
grant execute on function public.budget_v2_pricing_save_comparison(jsonb) to authenticated;
grant execute on function public.budget_v2_pricing_submit_comparison(jsonb) to authenticated;

create or replace function public.budget_v2_pricing_submit_saved(p_comparison_id bigint)
returns jsonb language plpgsql security definer set search_path=''
as $function$
declare v_user uuid:=auth.uid(); v_status text;
begin
 if not exists(select 1 from budget_v2.pricing_members where user_id=v_user and active) then raise exception 'No active Supplier Pricing permission'; end if;
 select status into v_status from budget_v2.pricing_comparisons where id=p_comparison_id and created_by=v_user;
 if v_status is distinct from 'draft' then raise exception 'Only your saved draft comparisons can be submitted'; end if;
 if exists(select 1 from budget_v2.pricing_items i where i.comparison_id=p_comparison_id and not exists(
   select 1 from budget_v2.pricing_awards a where a.comparison_id=i.comparison_id and a.item_id=i.id
 )) then raise exception 'Select a winning supplier for every item before submission'; end if;
 update budget_v2.pricing_comparisons set status='submitted',submitted_at=now(),updated_at=now() where id=p_comparison_id;
 insert into budget_v2.pricing_audit_log(actor,entity_type,entity_id,action) values(v_user,'comparison',p_comparison_id,'submitted');
 return jsonb_build_object('id',p_comparison_id,'status','submitted');
end;
$function$;
revoke all on function public.budget_v2_pricing_submit_saved(bigint) from public,anon;
grant execute on function public.budget_v2_pricing_submit_saved(bigint) to authenticated;

create or replace function public.budget_v2_pricing_list_members()
returns jsonb language plpgsql stable security definer set search_path=''
as $function$
declare v_user uuid:=auth.uid(); v_rows jsonb;
begin
 if not exists(select 1 from budget_v2.pricing_members where user_id=v_user and active and role='pricing_admin') then raise exception 'Pricing administrator permission required'; end if;
 select coalesce(jsonb_agg(jsonb_build_object(
   'user_id',pm.user_id,'email',u.email,'display_name',coalesce(m.display_name,u.email),
   'role',pm.role,'active',pm.active
 ) order by coalesce(m.display_name,u.email)), '[]'::jsonb)
 into v_rows from budget_v2.pricing_members pm
 join auth.users u on u.id=pm.user_id
 left join budget_v2.members m on m.user_id=pm.user_id;
 return v_rows;
end;
$function$;

create or replace function public.budget_v2_pricing_save_member(p_email text,p_role text,p_active boolean)
returns jsonb language plpgsql security definer set search_path=''
as $function$
declare v_user uuid:=auth.uid(); v_target uuid; v_old_role text; v_old_active boolean;
begin
 if not exists(select 1 from budget_v2.pricing_members where user_id=v_user and active and role='pricing_admin') then raise exception 'Pricing administrator permission required'; end if;
 if p_role not in ('purchasing_rep','pricing_admin') then raise exception 'Invalid pricing role'; end if;
 select id into v_target from auth.users where lower(email)=lower(btrim(p_email)) limit 1;
 if v_target is null then raise exception 'Create the user authentication account before granting access'; end if;
 select role,active into v_old_role,v_old_active from budget_v2.pricing_members where user_id=v_target;
 if v_target=v_user and (p_role<>'pricing_admin' or not p_active) then raise exception 'You cannot remove your own Pricing administrator access'; end if;
 if v_old_role='pricing_admin' and v_old_active and (p_role<>'pricing_admin' or not p_active)
    and not exists(select 1 from budget_v2.pricing_members where active and role='pricing_admin' and user_id<>v_target) then
  raise exception 'At least one active Pricing administrator must remain';
 end if;
 insert into budget_v2.pricing_members(user_id,role,active,created_by)
 values(v_target,p_role,p_active,v_user)
 on conflict(user_id) do update set role=excluded.role,active=excluded.active,updated_at=now();
 insert into budget_v2.pricing_audit_log(actor,entity_type,entity_id,action,details)
 values(v_user,'pricing_member',null,'permission_changed',jsonb_build_object('email',lower(btrim(p_email)),'role',p_role,'active',p_active));
 return jsonb_build_object('user_id',v_target,'role',p_role,'active',p_active);
end;
$function$;

revoke all on function public.budget_v2_pricing_list_members() from public,anon;
revoke all on function public.budget_v2_pricing_save_member(text,text,boolean) from public,anon;
grant execute on function public.budget_v2_pricing_list_members() to authenticated;
grant execute on function public.budget_v2_pricing_save_member(text,text,boolean) to authenticated;

create or replace function public.budget_v2_pricing_decide(p_comparison_id bigint,p_approve boolean,p_reason text default null)
returns jsonb language plpgsql security definer set search_path=''
as $function$
declare v_user uuid:=auth.uid(); v_status text; v_creator uuid;
begin
 if not exists(select 1 from budget_v2.pricing_members where user_id=v_user and active and role='pricing_admin') then raise exception 'Pricing administrator permission required'; end if;
 if not p_approve and length(btrim(coalesce(p_reason,'')))=0 then raise exception 'A return reason is required'; end if;
 select status,created_by into v_status,v_creator from budget_v2.pricing_comparisons where id=p_comparison_id for update;
 if v_status is distinct from 'submitted' then raise exception 'Only submitted comparisons can be decided'; end if;
 if v_creator=v_user then raise exception 'A different Pricing administrator must decide this comparison'; end if;
 update budget_v2.pricing_comparisons set status=case when p_approve then 'approved' else 'returned' end,
  approved_by=case when p_approve then v_user else null end,approved_at=case when p_approve then now() else null end,
  returned_by=case when p_approve then null else v_user end,returned_at=case when p_approve then null else now() end,
  return_reason=case when p_approve then null else btrim(p_reason) end,updated_at=now()
 where id=p_comparison_id;
 insert into budget_v2.pricing_audit_log(actor,entity_type,entity_id,action,details)
 values(v_user,'comparison',p_comparison_id,case when p_approve then 'approved' else 'returned' end,
  jsonb_build_object('reason',nullif(btrim(coalesce(p_reason,'')),'')));
 return jsonb_build_object('id',p_comparison_id,'status',case when p_approve then 'approved' else 'returned' end);
end;
$function$;

create or replace function public.budget_v2_pricing_pending()
returns jsonb language plpgsql stable security definer set search_path=''
as $function$
declare v_user uuid:=auth.uid(); v_rows jsonb;
begin
 if not exists(select 1 from budget_v2.pricing_members where user_id=v_user and active and role='pricing_admin') then raise exception 'Pricing administrator permission required'; end if;
 select coalesce(jsonb_agg(jsonb_build_object(
  'id',c.id,'comparison_no',c.comparison_no,'title',c.title,'comparison_date',c.comparison_date,
  'created_by',c.created_by,'created_by_name',coalesce(m.display_name,u.email),'notes',c.notes,
  'items',(select coalesce(jsonb_agg(jsonb_build_object(
    'description',i.description,'quantity',i.quantity,'unit',i.unit,'model_year',i.model_year,
    'award_supplier',s.supplier_name_snapshot,'gross_unit_price_sar',o.gross_unit_price_sar,
    'discount_percent',o.discount_percent,'net_unit_price_sar',o.net_unit_price_sar,
    'line_total_sar',round(o.net_unit_price_sar*i.quantity,2),'payment_terms',s.payment_terms
  ) order by i.line_no),'[]'::jsonb)
  from budget_v2.pricing_items i
  left join budget_v2.pricing_awards a on a.comparison_id=i.comparison_id and a.item_id=i.id
  left join budget_v2.pricing_offers o on o.id=a.offer_id
  left join budget_v2.pricing_comparison_suppliers s on s.id=o.comparison_supplier_id
  where i.comparison_id=c.id)
 ) order by c.submitted_at), '[]'::jsonb)
 into v_rows
 from budget_v2.pricing_comparisons c
 join auth.users u on u.id=c.created_by left join budget_v2.members m on m.user_id=c.created_by
 where c.status='submitted';
 return v_rows;
end;
$function$;
revoke all on function public.budget_v2_pricing_decide(bigint,boolean,text) from public,anon;
revoke all on function public.budget_v2_pricing_pending() from public,anon;
grant execute on function public.budget_v2_pricing_decide(bigint,boolean,text) to authenticated;
grant execute on function public.budget_v2_pricing_pending() to authenticated;

create or replace function public.budget_v2_pricing_approved()
returns jsonb language plpgsql stable security definer set search_path=''
as $function$
declare v_user uuid:=auth.uid(); v_rows jsonb;
begin
 if not exists(select 1 from budget_v2.pricing_members where user_id=v_user and active) then raise exception 'No active Supplier Pricing permission'; end if;
 select coalesce(jsonb_agg(jsonb_build_object(
  'id',c.id,'comparison_no',c.comparison_no,'title',c.title,'comparison_date',c.comparison_date,
  'items',(select coalesce(jsonb_agg(jsonb_build_object('id',i.id,'description',i.description,'quantity',i.quantity,'unit',i.unit,
   'net_unit_price_sar',o.net_unit_price_sar,'line_total_sar',round(o.net_unit_price_sar*i.quantity,2),
   'supplier_name',s.supplier_name_snapshot) order by i.line_no),'[]'::jsonb)
   from budget_v2.pricing_items i join budget_v2.pricing_awards a on a.comparison_id=i.comparison_id and a.item_id=i.id
   join budget_v2.pricing_offers o on o.id=a.offer_id join budget_v2.pricing_comparison_suppliers s on s.id=o.comparison_supplier_id
   where i.comparison_id=c.id)
 ) order by c.approved_at desc),'[]'::jsonb)
 into v_rows from budget_v2.pricing_comparisons c where c.status='approved';
 return v_rows;
end;
$function$;

create or replace function public.budget_v2_pricing_transfer_options()
returns jsonb language plpgsql stable security definer set search_path=''
as $function$
declare v_user uuid:=auth.uid(); v_orders jsonb; v_departments jsonb; v_categories jsonb;
begin
 perform budget_v2.require_finance_admin();
 select coalesce(jsonb_agg(jsonb_build_object(
  'order_id',o.id,'order_code',o.code,'project_id',p.id,'project_name',p.name,'revision',draft.revision
 ) order by p.name,o.code),'[]'::jsonb)
 into v_orders
 from budget_v2.orders o join budget_v2.projects p on p.id=o.project_id
 join lateral (select coalesce(max(revision) filter(where approved_at is not null),-1)+1 as revision from budget_v2.budget_versions where project_id=p.id) nxt on true
 join budget_v2.budget_versions draft on draft.project_id=p.id and draft.revision=nxt.revision and draft.approved_at is null
 where o.closed_at is null;
 select coalesce(jsonb_agg(jsonb_build_object('id',id,'name',name) order by name),'[]'::jsonb) into v_departments from budget_v2.departments;
 select coalesce(jsonb_agg(jsonb_build_object('code',code,'name',name) order by name),'[]'::jsonb) into v_categories from budget_v2.categories;
 return jsonb_build_object('orders',v_orders,'departments',v_departments,'categories',v_categories);
end;
$function$;

create or replace function public.budget_v2_pricing_transfer(p_comparison_id bigint,p_order_id bigint,p_revision integer,p_lines jsonb)
returns jsonb language plpgsql security definer set search_path=''
as $function$
declare v_user uuid:=auth.uid(); v_project bigint; v_transfer bigint; v_item_count integer; v_line_count integer;
 r record; v_existing numeric; v_amount numeric; v_budget_date date;
begin
 perform budget_v2.require_finance_admin();
 if not exists(select 1 from budget_v2.pricing_members where user_id=v_user and active) then raise exception 'Supplier Pricing permission required'; end if;
 if jsonb_typeof(p_lines) is distinct from 'array' then raise exception 'Budget mappings are required'; end if;
 select project_id into v_project from budget_v2.orders where id=p_order_id and closed_at is null;
 if v_project is null then raise exception 'Open target purchase order not found'; end if;
 if not exists(select 1 from budget_v2.pricing_comparisons where id=p_comparison_id and status='approved') then raise exception 'Only approved comparisons can be transferred'; end if;
 if not exists(select 1 from budget_v2.budget_versions where project_id=v_project and revision=p_revision and approved_at is null)
    or p_revision<>coalesce((select max(revision)+1 from budget_v2.budget_versions where project_id=v_project and approved_at is not null),0) then
  raise exception 'Target project must have its current unapproved Budget revision open';
 end if;
 select count(*) into v_item_count from budget_v2.pricing_items where comparison_id=p_comparison_id;
 select count(*) into v_line_count from jsonb_array_elements(p_lines);
 if v_line_count<>v_item_count then raise exception 'Provide one Budget mapping for every comparison item'; end if;
 if exists(select 1 from (select (x->>'item_id')::bigint id,count(*) n from jsonb_array_elements(p_lines) x group by 1 having count(*)>1) d) then raise exception 'Duplicate item mapping'; end if;
 if exists(
  select 1 from jsonb_array_elements(p_lines) x
  left join budget_v2.pricing_items i on i.id=(x->>'item_id')::bigint and i.comparison_id=p_comparison_id
  left join budget_v2.order_departments od on od.order_id=p_order_id and od.project_id=v_project and od.department_id=(x->>'department_id')::bigint
  left join budget_v2.categories cat on cat.code=x->>'category_code'
  where i.id is null or od.order_id is null or cat.code is null or nullif(x->>'budget_date','') is null
 ) then raise exception 'Invalid item, department, cost category, or Budget date mapping'; end if;
 insert into budget_v2.pricing_budget_transfers(comparison_id,target_order_id,target_project_id,target_revision,transferred_by)
 values(p_comparison_id,p_order_id,v_project,p_revision,v_user) returning id into v_transfer;
 insert into budget_v2.pricing_budget_transfer_lines(transfer_id,comparison_id,item_id,award_offer_id,target_department_id,target_category_code,target_budget_date,amount_sar)
 select v_transfer,p_comparison_id,i.id,a.offer_id,(x->>'department_id')::bigint,x->>'category_code',(x->>'budget_date')::date,round(o.net_unit_price_sar*i.quantity,2)
 from jsonb_array_elements(p_lines) x
 join budget_v2.pricing_items i on i.id=(x->>'item_id')::bigint and i.comparison_id=p_comparison_id
 join budget_v2.pricing_awards a on a.comparison_id=i.comparison_id and a.item_id=i.id
 join budget_v2.pricing_offers o on o.id=a.offer_id;
 for r in select target_department_id,target_category_code,target_budget_date,sum(amount_sar) amount
  from budget_v2.pricing_budget_transfer_lines where transfer_id=v_transfer
  group by target_department_id,target_category_code,target_budget_date
 loop
  select coalesce(change_amount,0) into v_existing from budget_v2.budget_changes
   where project_id=v_project and revision=p_revision and order_id=p_order_id and department_id=r.target_department_id
    and category_code=r.target_category_code and budget_date=r.target_budget_date;
  perform public.budget_v2_save_budget_line(v_project,p_revision,p_order_id,r.target_department_id,r.target_category_code,r.target_budget_date,coalesce(v_existing,0)+r.amount);
 end loop;
 insert into budget_v2.pricing_audit_log(actor,entity_type,entity_id,action,details)
 values(v_user,'budget_transfer',v_transfer,'created',jsonb_build_object('comparison_id',p_comparison_id,'order_id',p_order_id,'project_id',v_project,'revision',p_revision));
 return jsonb_build_object('transfer_id',v_transfer,'project_id',v_project,'revision',p_revision,'status','draft_created');
end;
$function$;
revoke all on function public.budget_v2_pricing_approved() from public,anon;
revoke all on function public.budget_v2_pricing_transfer_options() from public,anon;
revoke all on function public.budget_v2_pricing_transfer(bigint,bigint,integer,jsonb) from public,anon;
grant execute on function public.budget_v2_pricing_approved() to authenticated;
grant execute on function public.budget_v2_pricing_transfer_options() to authenticated;
grant execute on function public.budget_v2_pricing_transfer(bigint,bigint,integer,jsonb) to authenticated;
