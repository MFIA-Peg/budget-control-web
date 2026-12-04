create function public.budget_v2_pricing_sent_comparisons()
 returns jsonb
 language plpgsql
 stable security definer
 set search_path to ''
as $function$
declare
 actor uuid := auth.uid();
 results jsonb;
begin
 if actor is null or not coalesce((public.budget_v2_pricing_access() #>> '{permissions,can_read}')::boolean, false) then
  raise exception 'Supplier Pricing read permission is required' using errcode = '42501';
 end if;

 select coalesce(jsonb_agg(jsonb_build_object(
  'id', c.id,
  'comparison_no', c.comparison_no,
  'title', c.title,
  'submitted_at', c.submitted_at,
  'status', c.status,
  'review_decision', case when c.reviewed_at >= c.submitted_at then c.review_decision end,
  'final_decision', case when c.final_decided_at >= c.submitted_at then c.final_decision end
 ) order by c.submitted_at desc, c.id desc), '[]'::jsonb)
 into results
 from budget_v2.pricing_comparisons c
 where c.created_by = actor
   and c.submitted_at is not null
   and c.status <> 'draft'
   and budget_v2.can_access_pricing_department(c.department_id, 'read');

 return results;
end;
$function$;

revoke all on function public.budget_v2_pricing_sent_comparisons() from public, anon;
grant execute on function public.budget_v2_pricing_sent_comparisons() to authenticated;
