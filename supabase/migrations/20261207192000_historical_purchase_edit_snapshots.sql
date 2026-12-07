-- Historical purchase edits must update the transaction-level values used in the reports.
CREATE OR REPLACE FUNCTION public.budget_v2_pricing_update_history_row(p_row_id bigint, p_patch jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_user uuid:=auth.uid(); v_admin boolean:=false; v_dept bigint; v_item bigint; v_main bigint; v_sub bigint; v_old_supplier text; v_supplier_id bigint; v_supplier_name text;
begin
  if v_user is null then raise exception 'Authentication required'; end if;
  select coalesce(m.finance_admin,false) or coalesce(m.system_admin,false) into v_admin from budget_v2.members m where m.user_id=v_user and m.active;
  v_admin:=coalesce(v_admin,false);
  select department_id,item_id,supplier_name_snapshot,supplier_id into v_dept,v_item,v_old_supplier,v_supplier_id from budget_v2.pricing_historical_purchases where id=p_row_id for update;
  if not found then raise exception 'Historical purchase row not found'; end if;
  if not v_admin and (v_dept is null or not exists(select 1 from budget_v2.portal_department_permissions x where x.user_id=v_user and x.portal_code='supplier_pricing' and x.department_id=v_dept and x.can_edit)) then raise exception 'You cannot edit this department’s historical prices'; end if;
  v_main:=nullif(p_patch->>'main_group_id','')::bigint;
  v_sub:=nullif(p_patch->>'sub_group_id','')::bigint;
  if v_sub is not null and (v_main is null or not exists(select 1 from budget_v2.pricing_item_groups s where s.id=v_sub and s.parent_group_id=v_main)) then raise exception 'Select a sub-group under the selected main group'; end if;
  v_supplier_name:=coalesce(nullif(btrim(p_patch->>'supplier_name'),''),v_old_supplier);
  if lower(btrim(v_supplier_name)) is distinct from lower(btrim(v_old_supplier)) then
    -- Keep free-form historical snapshots, but never attribute them to a different supplier's ID.
    select s.id into v_supplier_id from budget_v2.pricing_suppliers s
    where lower(btrim(s.name))=lower(btrim(v_supplier_name)) order by s.id limit 1;
  end if;
  update budget_v2.pricing_item_master set
    item_code=nullif(btrim(p_patch->>'item_code'),''),
    description=coalesce(nullif(btrim(p_patch->>'description'),''),description),
    main_group_id=v_main,sub_group_id=v_sub,updated_by=v_user,updated_at=now()
  where id=v_item;
  update budget_v2.pricing_historical_purchases set
    supplier_id=v_supplier_id,supplier_name_snapshot=v_supplier_name,
    unit=case when p_patch ? 'unit' then nullif(btrim(p_patch->>'unit'),'') else unit end,
    purchase_date=coalesce(nullif(p_patch->>'purchase_date','')::date,purchase_date),
    purchase_voucher_no=nullif(btrim(p_patch->>'purchase_voucher_no'),''),
    quantity=coalesce(nullif(p_patch->>'quantity','')::numeric,quantity),
    unit_price=coalesce(nullif(p_patch->>'unit_price','')::numeric,unit_price),
    currency=upper(coalesce(nullif(btrim(p_patch->>'currency'),''),currency)),
    updated_by=v_user,updated_at=now()
  where id=p_row_id;
  return jsonb_build_object('success',true);
end
$function$
;
