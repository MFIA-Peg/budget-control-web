-- Use the audit send timestamp: preliminary pricing never gets a purchasing submission timestamp.
create function public.budget_v2_pricing_my_preliminary_submissions()
returns jsonb language sql stable security definer set search_path='' as $$
 with sent as (
  select distinct on (a.entity_id) a.entity_id,a.created_at,a.details
  from budget_v2.pricing_audit_log a
  where a.actor=auth.uid() and a.entity_type='comparison' and a.action='preliminary_review_send'
  order by a.entity_id,a.created_at desc,a.id desc
 )
 select coalesce(jsonb_agg(jsonb_build_object(
   'id',c.id,'comparison_no',c.comparison_no,'title',c.title,'submitted_at',s.created_at,
   'status',r.state,'kind','preliminary','sent_to',coalesce(nullif(btrim(m.display_name),''),m.username),
   'decision_note',r.review_note
 ) order by s.created_at desc,c.id desc),'[]'::jsonb)
 from sent s
 join budget_v2.pricing_comparisons c on c.id=s.entity_id
 join budget_v2.pricing_preliminary_reviews r on r.comparison_id=c.id
 left join budget_v2.members m on m.user_id::text=s.details->>'recipient'
 where budget_v2.pricing_line_role(auth.uid(),'creator',c.project_id,c.department_id,c.created_by)
$$;
revoke all on function public.budget_v2_pricing_my_preliminary_submissions() from public,anon;
grant execute on function public.budget_v2_pricing_my_preliminary_submissions() to authenticated;
notify pgrst,'reload schema';
