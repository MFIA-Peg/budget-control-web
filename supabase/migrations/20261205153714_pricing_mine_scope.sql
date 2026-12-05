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
 select coalesce(jsonb_agg(x.value||case when p_scope='archive' then jsonb_build_object('archived_at',coalesce(closure.closed_at,c.approved_at,c.final_decided_at,c.updated_at),'po_issued',rd.issued_at is not null,'closure_note',closure.note) else '{}'::jsonb end order by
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
