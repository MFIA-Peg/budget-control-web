-- Snapshot of current routed item states; the existing owner and department guards remain unchanged.
CREATE OR REPLACE FUNCTION public.budget_v2_pricing_my_submissions()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare actor uuid:=auth.uid(); submissions jsonb;
begin
 if not exists (
  select 1 from budget_v2.pricing_members p join budget_v2.members m using(user_id)
  where p.user_id=actor and p.active and m.active and p.can_read
    and (p.can_add or p.can_edit or m.system_admin)
 ) then raise exception 'Supplier Pricing data entry permission required' using errcode='42501'; end if;
 select coalesce(jsonb_agg(jsonb_build_object(
  'id',c.id,'comparison_no',c.comparison_no,'title',c.title,'submitted_at',c.submitted_at,
  'status',c.status,'review_decision',c.review_decision,'po_reference',rd.po_reference,
  'finance_outcome',rd.finance_outcome,'preliminary_at',rd.preliminary_at,
  'line_workflow_summary',case when rd.finance_note is not null then rd.finance_note else rd.purchasing_note end,
  'line_progress',coalesce(progress.by_stage,'{}'::jsonb),
  'line_progress_at',progress.latest_at,
  'line_recipients',coalesce(targets.names,'[]'::jsonb),
  'decision_note',case c.status
   when 'returned' then coalesce(c.return_reason,c.final_decision_reason,c.review_recommendation)
   when 'rejected' then c.final_decision_reason
   when 'pending_approval' then c.review_recommendation
  end
 ) order by c.submitted_at desc,c.id desc),'[]'::jsonb)
 into submissions
 from budget_v2.pricing_comparisons c
 left join budget_v2.pricing_review_rounds rd on (rd.comparison_id,rd.submitted_at)=(c.id,c.submitted_at)
 left join lateral (
  select jsonb_object_agg(grouped.stage,grouped.item_count) as by_stage,max(grouped.updated_at) as latest_at
  from (
   select r.stage,count(*) as item_count,max(r.updated_at) as updated_at
   from budget_v2.pricing_line_routes r
   where r.comparison_id=c.id
   group by r.stage
  ) grouped
 ) progress on true
 left join lateral (
  select jsonb_agg(person.name order by person.name) as names
  from (
   select distinct coalesce(nullif(btrim(m.display_name),''),nullif(btrim(m.username),'')) as name
   from budget_v2.pricing_line_routes r
   join budget_v2.members m on m.user_id=r.recipient_id and m.active
   where r.comparison_id=c.id and r.stage in ('project','purchasing','finance','issue')
  ) person where person.name is not null
 ) targets on true
 where c.created_by=actor and c.submitted_at is not null
  and budget_v2.can_access_pricing_department(c.department_id,'read');
 return submissions;
end $function$;
notify pgrst,'reload schema';
