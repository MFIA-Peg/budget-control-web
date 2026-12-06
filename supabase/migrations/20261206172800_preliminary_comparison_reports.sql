-- Shared comparison report shape with preliminary pricing's distinct access rules.
create function public.budget_v2_pricing_preliminary_report(p_comparison_id bigint default null)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
 v_actor uuid:=auth.uid();
 v_comparison budget_v2.pricing_comparisons;
 v_review budget_v2.pricing_preliminary_reviews;
 v_manage boolean;
 v_blind boolean;
 v_state text;
 v_report jsonb;
 v_controls jsonb:='{}';
 v_history jsonb:='[]';
begin
 if not exists(select 1 from budget_v2.members m where m.user_id=v_actor and m.active) then
  raise exception 'An active workflow account is required' using errcode='42501';
 end if;
 if p_comparison_id is null then
  return coalesce((
   select jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
    'id',c.id,'number',c.comparison_no,'date',c.comparison_date,'updated_at',coalesce(p.updated_at,c.updated_at),
    'state',coalesce(p.state,'draft'),'review_stage',p.recipient_role,'assigned_to_me',coalesce(allowed.reviewer,false),
    'department',d.name,'title',case when not access.blind then c.title end
   )) order by coalesce(p.updated_at,c.updated_at) desc,c.id desc)
   from budget_v2.pricing_comparisons c
   left join budget_v2.pricing_preliminary_reviews p on p.comparison_id=c.id
   left join budget_v2.departments d on d.id=c.department_id
   cross join lateral (
    select budget_v2.pricing_line_role(v_actor,'creator',c.project_id,c.department_id,c.created_by) as manager,
     (p.recipient=v_actor and p.state in ('in_review','awaiting_link')
      and budget_v2.pricing_preliminary_recipient(c,c.created_by,v_actor,p.recipient_role)) as reviewer
   ) allowed
   cross join lateral (select not allowed.manager and p.recipient_role='project' as blind) access
   where (c.is_preliminary or p.state='linked') and (allowed.manager or (c.is_preliminary and allowed.reviewer))
  ),'[]'::jsonb);
 end if;
 select * into v_comparison from budget_v2.pricing_comparisons c where c.id=p_comparison_id;
 if not found then raise exception 'This preliminary comparison is unavailable' using errcode='42501';end if;
 select * into v_review from budget_v2.pricing_preliminary_reviews p where p.comparison_id=v_comparison.id;
 v_state:=coalesce(v_review.state,'draft');
 v_manage:=budget_v2.pricing_line_role(v_actor,'creator',v_comparison.project_id,v_comparison.department_id,v_comparison.created_by);
 if not ((v_comparison.is_preliminary or v_state='linked') and (v_manage or coalesce(
  v_comparison.is_preliminary and v_review.recipient=v_actor and v_state in ('in_review','awaiting_link')
    and budget_v2.pricing_preliminary_recipient(v_comparison,v_comparison.created_by,v_actor,v_review.recipient_role),false))) then
   raise exception 'This preliminary comparison is unavailable' using errcode='42501';
 end if;
 v_blind:=not v_manage and v_review.recipient_role='project';
 if v_comparison.is_preliminary and v_state<>'draft' then
  -- Existing decision controls, including version checks, remain authoritative.
  v_controls:=public.budget_v2_pricing_preliminary_review('detail',p_comparison_id) - 'items';
 end if;
 begin
  v_history:=public.budget_v2_pricing_comparison_history(p_comparison_id);
 exception when insufficient_privilege then v_history:=null;
 end;
 with supplier_aliases as (
  select s.*,row_number() over (order by case when v_blind then md5(s.id::text||':'||v_actor::text) end,s.sort_order,s.id) seq
  from budget_v2.pricing_comparison_suppliers s where s.comparison_id=v_comparison.id
 ), suppliers as (
  select s.*,case when v_blind then s.seq else s.id end as display_id,
   case when v_blind then 'Supplier '||s.seq else s.supplier_name_snapshot end as display_name
  from supplier_aliases s
 )
 select jsonb_build_object(
  'comparison_no',v_comparison.comparison_no,'comparison_date',v_comparison.comparison_date,
  'is_preliminary',v_comparison.is_preliminary,'title',case when not v_blind then v_comparison.title end,
  'notes',case when not v_blind then v_comparison.notes end,'status',v_state,
  'created_by_name',case when not v_blind then (select m.display_name from budget_v2.members m where m.user_id=v_comparison.created_by) end,
  'suppliers',coalesce((select jsonb_agg(jsonb_build_object(
   'id',s.display_id,'name',s.display_name,'payment_terms',case when not v_blind then s.payment_terms end) order by s.seq)
   from suppliers s),'[]'),
  'items',coalesce((select jsonb_agg(jsonb_build_object(
    'id',i.id,'line_no',i.line_no,'item_code',i.item_code,
    'description',case when v_blind then budget_v2.pricing_blind_alternative(v_comparison.id,i.description) else i.description end,
    'quantity',i.quantity,'unit',i.unit,'offers',coalesce((
     select jsonb_agg(jsonb_build_object(
      'supplier_id',s.display_id,'supplier_name',s.display_name,'alternative_key',o.alternative_key,
      'alternative_description',case when v_blind then budget_v2.pricing_blind_alternative(v_comparison.id,o.alternative_description) else o.alternative_description end,
      'price_note',case when not v_blind then o.price_note end,
      'gross_unit_price_sar',case when not v_blind then o.gross_unit_price_sar end,
      'discount_percent',case when not v_blind then o.discount_percent end,
      'net_unit_price_sar',o.net_unit_price_sar,'line_total_sar',round(o.net_unit_price_sar*i.quantity,2)
     ) order by s.seq,o.id)
     from budget_v2.pricing_offers o join suppliers s on s.id=o.comparison_supplier_id where o.item_id=i.id
    ),'[]')) order by i.line_no)
    from budget_v2.pricing_items i where i.comparison_id=v_comparison.id),'[]')
 ) into v_report;
 return v_controls||jsonb_build_object('number',v_comparison.comparison_no,'title',v_report->>'title',
  'state',v_state,'blind',v_blind,'report',v_report,'history',v_history);
end
$$;
revoke all on function public.budget_v2_pricing_preliminary_report(bigint) from public,anon;
grant execute on function public.budget_v2_pricing_preliminary_report(bigint) to authenticated;
notify pgrst,'reload schema';
