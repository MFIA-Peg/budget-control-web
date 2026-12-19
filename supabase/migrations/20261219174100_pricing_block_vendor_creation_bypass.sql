CREATE OR REPLACE FUNCTION budget_v2.pricing_reconcile_shared_masters(p_payload jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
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
  raise exception 'Register vendors through the Vendor approval workflow' using errcode='42501';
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
end
$function$;
