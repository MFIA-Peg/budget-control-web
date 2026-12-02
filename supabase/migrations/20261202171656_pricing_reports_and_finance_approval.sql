
create or replace function public.budget_v2_pricing_access()
returns jsonb language sql stable security definer set search_path=''
as $$
 select jsonb_build_object(
  'can_enter', coalesce((select active from budget_v2.pricing_members where user_id=auth.uid()),false),
  'pricing_admin', coalesce((select active and role='pricing_admin' from budget_v2.pricing_members where user_id=auth.uid()),false),
  'can_approve', exists(
    select 1 from budget_v2.pricing_members pm
    join budget_v2.members m on m.user_id=pm.user_id
    where pm.user_id=auth.uid() and pm.active and pm.role='pricing_admin'
      and m.active and m.finance_admin and m.system_admin
  )
 );
$$;

create or replace function public.budget_v2_pricing_decide(p_comparison_id bigint,p_approve boolean,p_reason text default null)
returns jsonb language plpgsql security definer set search_path=''
as $$
declare v_user uuid:=auth.uid(); v_status text; v_creator uuid;
begin
 if v_user is null or not exists(
   select 1 from budget_v2.pricing_members pm
   join budget_v2.members m on m.user_id=pm.user_id
   where pm.user_id=v_user and pm.active and pm.role='pricing_admin'
     and m.active and m.finance_admin and m.system_admin
 ) then raise exception 'Finance and System Administrator approval permission required'; end if;
 if not p_approve and length(btrim(coalesce(p_reason,'')))=0 then raise exception 'A return reason is required'; end if;
 select status,created_by into v_status,v_creator from budget_v2.pricing_comparisons where id=p_comparison_id for update;
 if v_status is distinct from 'submitted' then raise exception 'Only submitted comparisons can be decided'; end if;
 if v_creator=v_user then raise exception 'A different Finance and System Administrator must decide this comparison'; end if;
 update budget_v2.pricing_comparisons set
  status=case when p_approve then 'approved' else 'returned' end,
  approved_by=case when p_approve then v_user else null end,
  approved_at=case when p_approve then now() else null end,
  returned_by=case when p_approve then null else v_user end,
  returned_at=case when p_approve then null else now() end,
  return_reason=case when p_approve then null else btrim(p_reason) end,updated_at=now()
 where id=p_comparison_id;
 insert into budget_v2.pricing_audit_log(actor,entity_type,entity_id,action,details)
 values(v_user,'comparison',p_comparison_id,case when p_approve then 'approved' else 'returned' end,
  jsonb_build_object('reason',nullif(btrim(coalesce(p_reason,'')),'')));
 return jsonb_build_object('id',p_comparison_id,'status',case when p_approve then 'approved' else 'returned' end);
end;
$$;

create or replace function public.budget_v2_pricing_pending()
returns jsonb language plpgsql stable security definer set search_path=''
as $$
declare v_user uuid:=auth.uid(); v_rows jsonb;
begin
 if not exists(
   select 1 from budget_v2.pricing_members pm
   join budget_v2.members m on m.user_id=pm.user_id
   where pm.user_id=v_user and pm.active and pm.role='pricing_admin'
     and m.active and m.finance_admin and m.system_admin
 ) then raise exception 'Finance and System Administrator permission required'; end if;
 select coalesce(jsonb_agg(jsonb_build_object(
  'id',c.id,'comparison_no',c.comparison_no,'title',c.title,'comparison_date',c.comparison_date,
  'created_by',c.created_by,'created_by_name',coalesce(m.display_name,u.email),'notes',c.notes,
  'items',(select coalesce(jsonb_agg(jsonb_build_object(
    'description',i.description,'quantity',i.quantity,'unit',i.unit,
    'award_supplier',s.supplier_name_snapshot,'gross_unit_price_sar',o.gross_unit_price_sar,
    'discount_percent',o.discount_percent,'net_unit_price_sar',o.net_unit_price_sar,
    'line_total_sar',round(o.net_unit_price_sar*i.quantity,2),'payment_terms',s.payment_terms
  ) order by i.line_no),'[]'::jsonb)
  from budget_v2.pricing_items i
  left join budget_v2.pricing_awards a on a.comparison_id=i.comparison_id and a.item_id=i.id
  left join budget_v2.pricing_offers o on o.id=a.offer_id
  left join budget_v2.pricing_comparison_suppliers s on s.id=o.comparison_supplier_id
  where i.comparison_id=c.id)
 ) order by c.submitted_at),'[]'::jsonb)
 into v_rows
 from budget_v2.pricing_comparisons c
 join auth.users u on u.id=c.created_by
 left join budget_v2.members m on m.user_id=c.created_by
 where c.status='submitted';
 return v_rows;
end;
$$;

create or replace function public.budget_v2_pricing_list_members()
returns jsonb language plpgsql stable security definer set search_path=''
as $$
declare v_user uuid:=auth.uid(); v_rows jsonb;
begin
 if not exists(
   select 1 from budget_v2.pricing_members pm
   join budget_v2.members m on m.user_id=pm.user_id
   where pm.user_id=v_user and pm.active and pm.role='pricing_admin'
     and m.active and m.finance_admin and m.system_admin
 ) then raise exception 'Finance and System Administrator permission required'; end if;
 select coalesce(jsonb_agg(jsonb_build_object(
  'user_id',pm.user_id,'email',u.email,'display_name',coalesce(m.display_name,u.email),
  'role',pm.role,'active',pm.active
 ) order by coalesce(m.display_name,u.email)),'[]'::jsonb)
 into v_rows from budget_v2.pricing_members pm
 join auth.users u on u.id=pm.user_id left join budget_v2.members m on m.user_id=pm.user_id;
 return v_rows;
end;
$$;

create or replace function public.budget_v2_pricing_save_member(p_email text,p_role text,p_active boolean)
returns jsonb language plpgsql security definer set search_path=''
as $$
declare v_user uuid:=auth.uid(); v_target uuid; v_old_role text; v_old_active boolean;
begin
 if not exists(
   select 1 from budget_v2.pricing_members pm
   join budget_v2.members m on m.user_id=pm.user_id
   where pm.user_id=v_user and pm.active and pm.role='pricing_admin'
     and m.active and m.finance_admin and m.system_admin
 ) then raise exception 'Finance and System Administrator permission required'; end if;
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
$$;

create or replace function public.budget_v2_pricing_my_comparisons()
returns jsonb language plpgsql stable security definer set search_path=''
as $$
declare v_user uuid:=auth.uid(); v_rows jsonb;
begin
 if not exists(select 1 from budget_v2.pricing_members where user_id=v_user and active) then
  raise exception 'No active Supplier Pricing permission';
 end if;
 select coalesce(jsonb_agg(jsonb_build_object(
  'id',id,'comparison_no',comparison_no,'title',title,'comparison_date',comparison_date,
  'status',status,'return_reason',return_reason,'submitted_at',submitted_at,'approved_at',approved_at
 ) order by created_at desc),'[]'::jsonb)
 into v_rows from budget_v2.pricing_comparisons;
 return v_rows;
end;
$$;

create or replace function public.budget_v2_pricing_get_report(p_comparison_id bigint)
returns jsonb language plpgsql stable security definer set search_path=''
as $$
declare v_user uuid:=auth.uid(); v_result jsonb;
begin
 if not exists(select 1 from budget_v2.pricing_members where user_id=v_user and active) then
  raise exception 'No active Supplier Pricing permission';
 end if;
 select jsonb_build_object(
  'id',c.id,'comparison_no',c.comparison_no,'title',c.title,'comparison_date',c.comparison_date,
  'status',c.status,'notes',c.notes,'created_by_name',coalesce(m.display_name,u.email),
  'approved_at',c.approved_at,
  'suppliers',(select coalesce(jsonb_agg(jsonb_build_object(
    'id',cs.id,'name',cs.supplier_name_snapshot,'payment_terms',cs.payment_terms
  ) order by cs.sort_order),'[]'::jsonb) from budget_v2.pricing_comparison_suppliers cs where cs.comparison_id=c.id),
  'items',(select coalesce(jsonb_agg(jsonb_build_object(
    'id',i.id,'line_no',i.line_no,'description',i.description,'quantity',i.quantity,'unit',i.unit,
    'selected_supplier_id',(select o.comparison_supplier_id from budget_v2.pricing_awards a
      join budget_v2.pricing_offers o on o.id=a.offer_id
      where a.comparison_id=i.comparison_id and a.item_id=i.id),
    'offers',(select coalesce(jsonb_agg(jsonb_build_object(
      'supplier_id',cs.id,'supplier_name',cs.supplier_name_snapshot,
      'gross_unit_price_sar',o.gross_unit_price_sar,'discount_percent',o.discount_percent,
      'net_unit_price_sar',o.net_unit_price_sar,
      'line_total_sar',case when o.id is null then null else round(o.net_unit_price_sar*i.quantity,2) end
    ) order by cs.sort_order),'[]'::jsonb)
    from budget_v2.pricing_comparison_suppliers cs
    left join budget_v2.pricing_offers o on o.comparison_id=i.comparison_id
      and o.item_id=i.id and o.comparison_supplier_id=cs.id
    where cs.comparison_id=i.comparison_id)
  ) order by i.line_no),'[]'::jsonb) from budget_v2.pricing_items i where i.comparison_id=c.id)
 ) into v_result
 from budget_v2.pricing_comparisons c
 join auth.users u on u.id=c.created_by
 left join budget_v2.members m on m.user_id=c.created_by
 where c.id=p_comparison_id;
 if v_result is null then raise exception 'Comparison not found'; end if;
 return v_result;
end;
$$;

revoke all on function public.budget_v2_pricing_get_report(bigint) from public;
grant execute on function public.budget_v2_pricing_get_report(bigint) to authenticated;
