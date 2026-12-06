-- Show names only to a comparison owner or workflow supervisor.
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
 select coalesce(jsonb_agg(x.value||jsonb_build_object('created_by_current_user',c.created_by=auth.uid(),'is_preliminary',c.is_preliminary,'preliminary_review_state',pre.state,'current_recipients',coalesce(targets.names,'[]'::jsonb))||case when p_scope='archive' then jsonb_build_object('archived_at',coalesce(closure.closed_at,c.approved_at,c.final_decided_at,c.updated_at),'po_issued',rd.issued_at is not null,'closure_note',closure.note) else '{}'::jsonb end order by
   case when p_scope='archive' then coalesce(closure.closed_at,c.approved_at,c.final_decided_at,c.updated_at) end desc nulls last,
   x.ordinality),'[]'::jsonb)
 into result
 from jsonb_array_elements(visible) with ordinality x(value,ordinality)
 join budget_v2.pricing_comparisons c on c.id=(x.value->>'id')::bigint
 left join budget_v2.pricing_preliminary_reviews pre on c.id=pre.comparison_id and c.is_preliminary
 left join budget_v2.pricing_review_rounds rd on (rd.comparison_id,rd.submitted_at)=(c.id,c.submitted_at)
 left join lateral (
   select jsonb_agg(jsonb_build_object('name',names.display,'sent_at',names.sent_at) order by names.display,names.sent_at) as names
   from (
    select coalesce(nullif(btrim(m.display_name),''),nullif(btrim(m.username),'')) as display,max(people.sent_at) as sent_at
    from (
     select pre.recipient as id,pre.updated_at as sent_at where pre.state='in_review'
     union all
     select r.recipient_id,r.updated_at from budget_v2.pricing_line_routes r
     where not c.is_preliminary and c.status='line_workflow' and r.comparison_id=c.id
       and r.stage in ('project','purchasing','finance','issue')
     union all
     select unnest(c.reviewer_ids),c.submitted_at where not c.is_preliminary and c.status='submitted'
    ) people
    join budget_v2.members m on m.user_id=people.id and m.active
    where c.created_by=auth.uid() or budget_v2.pricing_workflow_supervisor(auth.uid())
    group by m.user_id,m.display_name,m.username
   ) names
   where names.display is not null
 ) targets on p_scope in ('active','mine')
 left join lateral (
   select a.details->>'reason' as note,a.created_at as closed_at from budget_v2.pricing_audit_log a
   where p_scope='archive' and a.entity_type='comparison' and a.entity_id=c.id and a.action='pricing_creator_closed_rejected'
   order by a.id desc limit 1
 ) closure on true
 where coalesce(pre.state,'') not in ('archived','budget_reference')
   and (p_scope<>'mine' or c.created_by=auth.uid())
   and (p_scope='archive')=(c.status in ('approved','rejected'));
 return result;
end
$function$;
notify pgrst,'reload schema';
