create or replace function budget_v2.pricing_reconcile_shared_masters(p_payload jsonb)
returns void language plpgsql security invoker set search_path to '' as $fn$
declare row_data jsonb; actor uuid:=auth.uid(); code_value text; name_value text;
 normalized_code text; normalized_name text; canonical_name text; ordinal integer;
 details jsonb; main_id bigint; sub_id bigint; phone_value text; email_value text; unit_value text;
begin
 if actor is null then raise exception 'Authentication required' using errcode='42501'; end if;
 -- Prevent concurrent admin edits/imports from introducing a second normalized identity.
 if exists(select 1 from jsonb_array_elements(p_payload->'items') e where e->'confirm_master_new'='true'::jsonb) then
  lock table budget_v2.pricing_item_master in share row exclusive mode;
 end if;
 if exists(select 1 from jsonb_array_elements(p_payload->'suppliers') e where e->'confirm_master_new'='true'::jsonb) then
  lock table budget_v2.pricing_suppliers in share row exclusive mode;
 end if;
 for row_data,ordinal in select value,ordinality::integer from jsonb_array_elements(p_payload->'items') with ordinality loop
  code_value:=btrim(row_data->>'item_code'); name_value:=btrim(row_data->>'description');
  normalized_code:=budget_v2.pricing_catalog_identity(code_value); normalized_name:=budget_v2.pricing_catalog_identity(name_value);
  if normalized_code is null or normalized_name is null or length(code_value)>150 or length(name_value)>400 then
   raise exception 'Item line % needs a code (up to 150 characters) and name (up to 400 characters).',ordinal;
  end if;
  perform 1 from budget_v2.pricing_item_master m where m.active and budget_v2.pricing_catalog_identity(m.item_code)=normalized_code
   and budget_v2.pricing_catalog_identity(m.description)=normalized_name for share;
  if found then continue; end if;
  if exists(select 1 from budget_v2.pricing_item_master m where budget_v2.pricing_catalog_identity(m.item_code)=normalized_code
   or budget_v2.pricing_catalog_identity(m.description)=normalized_name) then
   raise exception 'Item line % has a code/name conflict with the shared catalog. Reconfirm the pair or select the existing catalog item.',ordinal;
  end if;
  if row_data->'confirm_master_new' is distinct from 'true'::jsonb then
   raise exception 'Confirm item line % as new before saving.',ordinal;
  end if;
  details:=row_data->'master_details';
  unit_value:=nullif(btrim(row_data->>'unit'),'');
  if details is not null and jsonb_typeof(details) is distinct from 'object' then
   raise exception 'Invalid master-data details for item line %.',ordinal;
  end if;
  if length(unit_value)>50 then raise exception 'Unit must be at most 50 characters.';end if;
  main_id:=nullif(details->>'main_group_id','')::bigint;
  sub_id:=nullif(details->>'sub_group_id','')::bigint;
  if main_id is not null then
   perform 1 from budget_v2.pricing_item_groups g where g.id=main_id and g.active and g.parent_group_id is null for share;
   if not found then raise exception 'Select an active main group for item line %.',ordinal;end if;
  end if;
  if sub_id is not null then
   perform 1 from budget_v2.pricing_item_groups g where g.id=sub_id and g.active and g.parent_group_id=main_id for share;
   if not found then raise exception 'Select a valid active sub-group for item line %.',ordinal;end if;
  end if;
  insert into budget_v2.pricing_item_master(item_code,description,unit,main_group_id,sub_group_id,created_by)
   values(code_value,name_value,unit_value,main_id,sub_id,actor);
 end loop;
 for row_data,ordinal in select value,ordinality::integer from jsonb_array_elements(p_payload->'suppliers') with ordinality loop
  name_value:=btrim(row_data->>'name'); normalized_name:=budget_v2.pricing_catalog_identity(name_value);
  if normalized_name is null or length(name_value)>300 then raise exception 'Supplier % needs a name (up to 300 characters).',ordinal;end if;
  select s.name into canonical_name from budget_v2.pricing_suppliers s where s.is_active and lower(btrim(s.name))=lower(name_value) for share;
  if found then continue;end if;
  if exists(select 1 from budget_v2.pricing_suppliers s where budget_v2.pricing_catalog_identity(s.name)=normalized_name) then
   raise exception 'Supplier % matches a shared or inactive record. Select the existing supplier or ask the administrator.',ordinal;
  end if;
  if row_data->'confirm_master_new' is distinct from 'true'::jsonb then
   raise exception 'Confirm supplier % as new before saving.',ordinal;
  end if;
  details:=row_data->'master_details';
  if details is not null and jsonb_typeof(details) is distinct from 'object' then
   raise exception 'Invalid master-data details for supplier %.',ordinal;
  end if;
  phone_value:=nullif(btrim(details->>'phone'),'');
  email_value:=nullif(btrim(details->>'email'),'');
  if length(phone_value)>80 then raise exception 'Supplier phone must be at most 80 characters.';end if;
  if length(email_value)>254 or email_value !~ '^[^[:space:]@]+@[^[:space:]@]+[.][^[:space:]@]+$' then
   raise exception 'Enter a valid email address for supplier %.',ordinal;
  end if;
  insert into budget_v2.pricing_suppliers(name,phone,email,created_by)
   values(name_value,phone_value,email_value,actor);
 end loop;
end
$fn$;
revoke all on function budget_v2.pricing_reconcile_shared_masters(jsonb) from public, anon, authenticated;


-- Classification metadata uses the same permissions and filters as the creator catalog.
CREATE OR REPLACE FUNCTION public.budget_v2_pricing_tender_catalog()
 RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path TO ''
AS $function$
declare master jsonb;
begin
 master:=public.budget_v2_pricing_master_data();
 return jsonb_build_object(
 'orders',coalesce((select jsonb_agg(j.value || jsonb_build_object('order_number',o.order_number,'department_ids',array(select distinct x.id from (select o.primary_department_id as id union all select od.department_id from budget_v2.order_departments od where od.order_id=o.id) x where x.id is not null and budget_v2.can_access_pricing_department(x.id,'read'))))
 from jsonb_array_elements(master->'orders') j join budget_v2.orders o on o.id=(j.value->>'id')::bigint),'[]'::jsonb),
 'items',coalesce((select jsonb_agg(jsonb_build_object('item_code',i.item_code,'description',i.description,'unit',i.unit,'main_group',g.name,'sub_group',s.name) order by i.item_code)
 from budget_v2.pricing_item_master i left join budget_v2.pricing_item_groups g on g.id=i.main_group_id left join budget_v2.pricing_item_groups s on s.id=i.sub_group_id where i.active and i.item_code is not null),'[]'::jsonb),
 'suppliers',coalesce((select jsonb_agg(s.name order by s.name) from budget_v2.pricing_suppliers s where s.is_active),'[]'::jsonb),
 'item_groups',coalesce((select jsonb_agg(jsonb_build_object('id',id,'name',name,'parent_group_id',parent_group_id) order by name)
 from budget_v2.pricing_item_groups where active),'[]'::jsonb));
end $function$;
notify pgrst,'reload schema';
