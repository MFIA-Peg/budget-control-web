
create table budget_v2.pricing_review_rounds (
 comparison_id bigint not null references budget_v2.pricing_comparisons(id) on delete cascade,
 submitted_at timestamptz not null,
 reviewer_id uuid not null,
 purchasing_decisions jsonb not null,
 purchasing_outcome text not null check(purchasing_outcome in ('forwarded','returned')),
 purchasing_note text not null,
 preliminary_at timestamptz,
 finance_id uuid,
 finance_decisions jsonb,
 finance_outcome text check(finance_outcome in ('approved','rejected','returned')),
 finance_note text,
 final_at timestamptz,
 po_reference text,
 issued_at timestamptz,
 primary key (comparison_id,submitted_at)
);
alter table budget_v2.pricing_review_rounds enable row level security;
revoke all on table budget_v2.pricing_review_rounds from public, anon, authenticated;

create function budget_v2.pricing_can_review_round(p_department bigint, p_creator uuid, p_assigned uuid[])
returns boolean language sql stable security definer set search_path to '' as $fn$
 select auth.uid() is not null and auth.uid()<>p_creator
 and exists(select 1 from budget_v2.members m join budget_v2.pricing_members p using(user_id)
  where m.user_id=auth.uid() and m.active and p.active and p.can_review and p.can_read)
 and budget_v2.can_access_pricing_department(p_department,'review')
 and (p_assigned is null or exists(select 1 from budget_v2.eligible_pricing_reviewers(p_department,p_creator) e
  where e.reviewer_id=auth.uid() and e.reviewer_id=any(p_assigned)))
$fn$;
revoke all on function budget_v2.pricing_can_review_round(bigint,uuid,uuid[]) from public, anon, authenticated;

create function budget_v2.pricing_can_finance_round(p_department bigint,p_creator uuid,p_reviewer uuid)
returns boolean language sql stable security definer set search_path to '' as $fn$
 select auth.uid() is not null and auth.uid()<>p_creator and auth.uid()<>p_reviewer
 and exists(select 1 from budget_v2.members m join budget_v2.pricing_members p using(user_id)
  where m.user_id=auth.uid() and m.active and m.finance_admin and p.active and p.can_approve and p.can_read)
 and budget_v2.can_access_pricing_department(p_department,'approve')
$fn$;
revoke all on function budget_v2.pricing_can_finance_round(bigint,uuid,uuid) from public, anon, authenticated;

create function budget_v2.pricing_validated_line_decisions(p_id bigint,p_expected bigint[],p_decisions jsonb)
returns jsonb language plpgsql stable set search_path to '' as $fn$
declare actual bigint[]; result jsonb;
begin
 if coalesce(cardinality(p_expected),0)=0 or jsonb_typeof(p_decisions) is distinct from 'array' then
  raise exception 'Choose a decision for every reviewable item';
 end if;
 if jsonb_array_length(p_decisions)<>cardinality(p_expected) then
  raise exception 'Choose a decision for every reviewable item';
 end if;
 if exists(select 1 from jsonb_array_elements(p_decisions) x
  where jsonb_typeof(x)<>'object' or coalesce(x->>'item_id','')!~'^[0-9]{1,18}$'
  or coalesce(x->>'decision','') not in ('accepted','rejected','returned')
  or length(btrim(coalesce(x->>'comment','')))>1000
  or (x->>'decision' in ('rejected','returned') and btrim(coalesce(x->>'comment',''))='')) then
  raise exception 'Invalid item decision. A comment is required for each rejection or return.';
 end if;
 select array_agg((x->>'item_id')::bigint order by (x->>'item_id')::bigint) into actual
 from jsonb_array_elements(p_decisions) x;
 if actual is distinct from p_expected then raise exception 'The item list changed. Reload and review again';end if;
 select jsonb_agg(jsonb_build_object('item_id',i.id,'line_no',i.line_no,'item_code',i.item_code,'description',i.description,
   'decision',x->>'decision','comment',btrim(coalesce(x->>'comment',''))) order by i.line_no) into result
 from jsonb_array_elements(p_decisions) x
 join budget_v2.pricing_items i on i.comparison_id=p_id and i.id=(x->>'item_id')::bigint;
 return result;
end
$fn$;
revoke all on function budget_v2.pricing_validated_line_decisions(bigint,bigint[],jsonb) from public, anon, authenticated;

create function public.budget_v2_pricing_line_review_submit(p_comparison_id bigint,p_submitted_at timestamptz,p_decisions jsonb,
 p_award_terms_linked boolean,p_note text default null)
returns jsonb language plpgsql security definer set search_path to '' as $fn$
declare c budget_v2.pricing_comparisons%rowtype; lines jsonb; ids bigint[];
 accepted integer; rejected integer; returned integer; outcome text; summary text; note text;
begin
 select * into c from budget_v2.pricing_comparisons where id=p_comparison_id for update;
 if c.status is distinct from 'submitted' or c.submitted_at is null or c.submitted_at is distinct from p_submitted_at then
  raise exception 'This submission changed. Reload the report before reviewing';
 end if;
 if not budget_v2.pricing_can_review_round(c.department_id,c.created_by,c.reviewer_ids) then
  raise exception 'Assigned purchasing review permission required' using errcode='42501';
 end if;
 select array_agg(id order by id) into ids from budget_v2.pricing_items where comparison_id=c.id;
 lines:=budget_v2.pricing_validated_line_decisions(c.id,ids,p_decisions);
 select count(*) filter(where x->>'decision'='accepted'),count(*) filter(where x->>'decision'='rejected'),
  count(*) filter(where x->>'decision'='returned') into accepted,rejected,returned from jsonb_array_elements(lines) x;
 if accepted>0 and rejected>0 and returned=0 and p_award_terms_linked is null then
  raise exception 'Confirm whether the quote terms allow a partial purchase';
 end if;
 if exists(select 1 from jsonb_array_elements(lines) x where x->>'decision'='accepted' and not exists(
   select 1 from budget_v2.pricing_offers o where o.comparison_id=c.id and o.item_id=(x->>'item_id')::bigint)) then
  raise exception 'Each accepted item must have at least one supplier offer';
 end if;
 note:=nullif(btrim(coalesce(p_note,'')),'');
 if length(note)>1000 then raise exception 'Keep the overall review comment within 1000 characters';end if;
 outcome:=case when returned>0 or accepted=0 or (rejected>0 and p_award_terms_linked) then 'returned' else 'forwarded' end;
 summary:=case when outcome='forwarded' then 'Preliminary PO approval; sent to Finance Manager'
   when returned>0 then 'Purchasing returned items for revision'
   when accepted=0 then 'No items accepted; returned to creator'
   else 'Partial purchase would change the supplier terms; returned to creator' end
   ||format(' (%s accepted, %s rejected, %s returned).',accepted,rejected,returned)
   ||case when note is null then '' else ' '||note end;
 insert into budget_v2.pricing_review_rounds(comparison_id,submitted_at,reviewer_id,purchasing_decisions,purchasing_outcome,purchasing_note,preliminary_at)
 values(c.id,c.submitted_at,auth.uid(),lines,outcome,summary,case when outcome='forwarded' then now() end);
 perform public.budget_v2_pricing_review_decide(c.id,case when outcome='forwarded' then 'accepted' else 'returned' end,summary);
 return jsonb_build_object('outcome',outcome,'summary',summary);
end
$fn$;
revoke all on function public.budget_v2_pricing_line_review_submit(bigint,timestamptz,jsonb,boolean,text) from public, anon;
grant execute on function public.budget_v2_pricing_line_review_submit(bigint,timestamptz,jsonb,boolean,text) to authenticated;

create function public.budget_v2_pricing_line_finance_submit(p_comparison_id bigint,p_submitted_at timestamptz,p_decisions jsonb,
 p_awards jsonb default '[]'::jsonb,p_mapping_mode text default 'none',p_note text default null)
returns jsonb language plpgsql security definer set search_path to '' as $fn$
declare c budget_v2.pricing_comparisons%rowtype; round budget_v2.pricing_review_rounds%rowtype;
 ids bigint[]; award_ids bigint[]; lines jsonb; outcome text; summary text; note text;
begin
 select * into c from budget_v2.pricing_comparisons where id=p_comparison_id for update;
 if c.status is distinct from 'pending_approval' or c.submitted_at is distinct from p_submitted_at then
  raise exception 'This submission is no longer awaiting finance approval';
 end if;
 select * into round from budget_v2.pricing_review_rounds where comparison_id=c.id and submitted_at=c.submitted_at for update;
 if round.purchasing_outcome is distinct from 'forwarded' or round.preliminary_at is null or round.finance_outcome is not null then
  raise exception 'An active preliminary PO approval is required';
 end if;
 if not coalesce(budget_v2.pricing_can_finance_round(c.department_id,c.created_by,round.reviewer_id),false) then
  raise exception 'Finance Manager approval permission required' using errcode='42501';
 end if;
 select array_agg((x->>'item_id')::bigint order by (x->>'item_id')::bigint)
 into ids from jsonb_array_elements(round.purchasing_decisions) x where x->>'decision'='accepted';
 lines:=budget_v2.pricing_validated_line_decisions(c.id,ids,p_decisions);
 note:=nullif(btrim(coalesce(p_note,'')),'');
 if length(note)>1000 then raise exception 'Keep the overall finance comment within 1000 characters';end if;
 outcome:=case when exists(select 1 from jsonb_array_elements(lines) x where x->>'decision'='rejected') then 'rejected'
  when exists(select 1 from jsonb_array_elements(lines) x where x->>'decision'='returned') then 'returned' else 'approved' end;
 summary:=case outcome
  when 'approved' then format('Finance Manager approved %s item(s) for PO issuance; sent to Purchasing.',cardinality(ids))
  when 'rejected' then 'Finance Manager rejected the submission and returned it to the creator for a new action.'
  else 'Finance Manager returned the submission to the creator for revision.' end
  ||case when note is null then '' else ' '||note end;
 if outcome='approved' then
  if jsonb_typeof(p_awards) is distinct from 'array' or p_mapping_mode is null or p_mapping_mode not in ('none','estimated','actual') then
   raise exception 'Choose the suppliers and a valid Budget Control treatment';
  end if;
  if exists(select 1 from jsonb_array_elements(p_awards) x where coalesce(x->>'item_id','')!~'^[0-9]{1,18}$'
    or coalesce(x->>'supplier_index','')!~'^[0-9]{1,8}$') then raise exception 'Select one offered supplier for every accepted item';end if;
  select array_agg((x->>'item_id')::bigint order by (x->>'item_id')::bigint) into award_ids from jsonb_array_elements(p_awards) x;
  if award_ids is distinct from ids then raise exception 'Select one offered supplier for every accepted item only';end if;
 end if;
 update budget_v2.pricing_review_rounds set finance_id=auth.uid(),finance_decisions=lines,finance_outcome=outcome,finance_note=summary,final_at=now()
 where comparison_id=c.id and submitted_at=c.submitted_at;
 if outcome='approved' then
  perform public.budget_v2_pricing_finance_decide(c.id,true,null,p_mapping_mode,p_awards);
 else
  update budget_v2.pricing_comparisons set status='returned',final_decision=outcome,final_decision_reason=summary,
   final_decided_by=auth.uid(),final_decided_at=now(),returned_by=auth.uid(),returned_at=now(),return_reason=summary,
   approved_by=null,approved_at=null,updated_at=now() where id=c.id;
 end if;
 insert into budget_v2.pricing_audit_log(actor,entity_type,entity_id,action,details)
 values(auth.uid(),'comparison',c.id,'finance_line_'||outcome,jsonb_build_object('summary',summary,'purchase_order_authorized',outcome='approved'));
 return jsonb_build_object('outcome',outcome,'summary',summary);
end
$fn$;
revoke all on function public.budget_v2_pricing_line_finance_submit(bigint,timestamptz,jsonb,jsonb,text,text) from public, anon;
grant execute on function public.budget_v2_pricing_line_finance_submit(bigint,timestamptz,jsonb,jsonb,text,text) to authenticated;

create function public.budget_v2_pricing_line_workflow(p_comparison_id bigint)
returns jsonb language plpgsql stable security definer set search_path to '' as $fn$
declare c budget_v2.pricing_comparisons%rowtype; rd budget_v2.pricing_review_rounds%rowtype; has_review boolean;
begin
 select * into c from budget_v2.pricing_comparisons where id=p_comparison_id;
 if c.id is null or not exists(select 1 from budget_v2.members m join budget_v2.pricing_members p using(user_id)
    where m.user_id=auth.uid() and m.active and p.active and p.can_read)
    or not budget_v2.can_access_pricing_department(c.department_id,'read') then
  raise exception 'Comparison not found or access is not permitted' using errcode='42501';
 end if;
 select * into rd from budget_v2.pricing_review_rounds where comparison_id=c.id and submitted_at=c.submitted_at;
 has_review:=found;
 if has_review and not coalesce(auth.uid()=c.created_by or auth.uid()=rd.reviewer_id
  or budget_v2.pricing_can_finance_round(c.department_id,c.created_by,rd.reviewer_id),false) then
  rd:=null;
 end if;
 return jsonb_build_object('submitted_at',c.submitted_at,'has_line_review',has_review,'can_review',c.status='submitted'
    and budget_v2.pricing_can_review_round(c.department_id,c.created_by,c.reviewer_ids),
    'can_finance',c.status='pending_approval' and rd.preliminary_at is not null
    and budget_v2.pricing_can_finance_round(c.department_id,c.created_by,rd.reviewer_id),
    'purchasing_decisions',rd.purchasing_decisions,'purchasing_note',rd.purchasing_note,'preliminary_at',rd.preliminary_at,
    'finance_decisions',rd.finance_decisions,'finance_outcome',rd.finance_outcome,'finance_note',rd.finance_note,
    'po_reference',rd.po_reference,'issued_at',rd.issued_at);
end
$fn$;
revoke all on function public.budget_v2_pricing_line_workflow(bigint) from public, anon;
grant execute on function public.budget_v2_pricing_line_workflow(bigint) to authenticated;

create function public.budget_v2_pricing_po_issuance_queue()
returns jsonb language sql stable security definer set search_path to '' as $fn$
 select coalesce(jsonb_agg(jsonb_build_object(
  'id',c.id,'title',c.title,'comparison_no',c.comparison_no,'final_at',rd.final_at,'submitted_at',rd.submitted_at,
  'items',(select coalesce(jsonb_agg(jsonb_build_object('line_no',i.line_no,'item_code',i.item_code,'description',i.description,
    'supplier',s.supplier_name_snapshot,'quantity',i.quantity,'unit',i.unit,'unit_price',o.net_unit_price_sar,
    'line_total',round(o.net_unit_price_sar*i.quantity,2)) order by i.line_no),'[]'::jsonb)
   from budget_v2.pricing_awards a join budget_v2.pricing_items i on (i.comparison_id,i.id)=(a.comparison_id,a.item_id)
   join budget_v2.pricing_offers o on o.id=a.offer_id join budget_v2.pricing_comparison_suppliers s on s.id=o.comparison_supplier_id
   where a.comparison_id=c.id and exists(select 1 from jsonb_array_elements(rd.purchasing_decisions) x
      where x->>'decision'='accepted' and (x->>'item_id')::bigint=i.id))
 ) order by rd.final_at),'[]'::jsonb)
 from budget_v2.pricing_comparisons c join budget_v2.pricing_review_rounds rd on (rd.comparison_id,rd.submitted_at)=(c.id,c.submitted_at)
 where c.status='approved' and rd.finance_outcome='approved' and rd.issued_at is null and rd.reviewer_id=auth.uid()
 and budget_v2.pricing_can_review_round(c.department_id,c.created_by,c.reviewer_ids)
$fn$;
revoke all on function public.budget_v2_pricing_po_issuance_queue() from public, anon;
grant execute on function public.budget_v2_pricing_po_issuance_queue() to authenticated;

create function public.budget_v2_pricing_record_issued_po(p_comparison_id bigint,p_submitted_at timestamptz,p_reference text)
returns jsonb language plpgsql security definer set search_path to '' as $fn$
declare c budget_v2.pricing_comparisons%rowtype; rd budget_v2.pricing_review_rounds%rowtype; ref text;
begin
 select * into c from budget_v2.pricing_comparisons where id=p_comparison_id for update;
 if c.status is distinct from 'approved' or c.submitted_at is distinct from p_submitted_at then
  raise exception 'No current authorization for PO issuance';
 end if;
 select * into rd from budget_v2.pricing_review_rounds where comparison_id=c.id and submitted_at=c.submitted_at for update;
 if rd.finance_outcome is distinct from 'approved' or rd.issued_at is not null or auth.uid() is distinct from rd.reviewer_id
  or not coalesce(budget_v2.pricing_can_review_round(c.department_id,c.created_by,c.reviewer_ids),false) then
  raise exception 'No open PO authorization assigned to you' using errcode='42501';
 end if;
 ref:=btrim(coalesce(p_reference,''));
 if length(ref) not between 1 and 100 then raise exception 'Enter the already issued PO reference (1–100 characters)';end if;
 update budget_v2.pricing_review_rounds set po_reference=ref,issued_at=now() where comparison_id=c.id and submitted_at=c.submitted_at;
 insert into budget_v2.pricing_audit_log(actor,entity_type,entity_id,action,details)
 values(auth.uid(),'comparison',c.id,'purchase_order_issuance_recorded',jsonb_build_object('po_reference',ref));
 return jsonb_build_object('po_reference',ref);
end
$fn$;
revoke all on function public.budget_v2_pricing_record_issued_po(bigint,timestamptz,text) from public, anon;
grant execute on function public.budget_v2_pricing_record_issued_po(bigint,timestamptz,text) to authenticated;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_review_decide(p_comparison_id bigint, p_decision text, p_recommendation text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$ declare u uuid:=auth.uid();d bigint;creator uuid;st text; assigned uuid[];begin
 if p_decision not in('accepted','returned') then raise exception 'Choose accept or return to data entry';end if;
 if length(btrim(coalesce(p_recommendation,'')))=0 then raise exception 'Reviewer recommendation or return reason is required';end if;
 if not exists(select 1 from budget_v2.members m join budget_v2.pricing_members p using(user_id)
  where m.user_id=u and m.active and p.active and p.can_review) then raise exception 'Pricing review permission required';end if;
 select department_id,created_by,status,reviewer_ids into d,creator,st,assigned from budget_v2.pricing_comparisons where id=p_comparison_id for update;
 if st is distinct from 'submitted' then raise exception 'Only submissions awaiting review can be reviewed';end if;
 if creator=u then raise exception 'The data entry user cannot review their own comparison';end if;
 if not budget_v2.can_access_pricing_department(d,'review') then raise exception 'Department review permission required';end if;
 if assigned is not null and not exists(
  select 1 from budget_v2.eligible_pricing_reviewers(d,creator) e
  where e.reviewer_id=u and e.reviewer_id=any(assigned)
 ) then raise exception 'This comparison was assigned to other reviewers' using errcode='42501'; end if;
 if not exists(select 1 from budget_v2.pricing_review_rounds rd join budget_v2.pricing_comparisons c on (c.id,c.submitted_at)=(rd.comparison_id,rd.submitted_at)
  where c.id=p_comparison_id and rd.reviewer_id=u
  and rd.purchasing_outcome=case when p_decision='accepted' then 'forwarded' else 'returned' end) then
  raise exception 'Open the comparison report and record a decision for each line';
 end if;
 update budget_v2.pricing_comparisons set
  status=case when p_decision='accepted' then 'pending_approval' else 'returned' end,
  review_decision=p_decision,review_recommendation=btrim(p_recommendation),reviewed_by=u,reviewed_at=now(),
  returned_by=case when p_decision='returned' then u else null end,
  returned_at=case when p_decision='returned' then now() else null end,
  return_reason=case when p_decision='returned' then btrim(p_recommendation) else null end,
  updated_at=now()
 where id=p_comparison_id;
 insert into budget_v2.pricing_audit_log(actor,entity_type,entity_id,action,details)
 values(u,'comparison',p_comparison_id,case when p_decision='accepted' then 'review_accepted' else 'review_returned' end,
 jsonb_build_object('recommendation',btrim(p_recommendation)));
 return jsonb_build_object('id',p_comparison_id,'status',case when p_decision='accepted' then 'pending_approval' else 'returned' end,'review_decision',p_decision);
end
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_finance_decide(p_comparison_id bigint, p_approve boolean, p_reason text DEFAULT NULL::text, p_mapping_mode text DEFAULT 'none'::text, p_awards jsonb DEFAULT '[]'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$declare u uuid:=auth.uid();creator uuid;st text;x jsonb;it bigint;si integer;ofid bigint;r record;v_revision integer;v_amount numeric;v_cost_id bigint;v_comparison_no text;v_department bigint;v_reviewer uuid; v_submitted_at timestamptz; v_round budget_v2.pricing_review_rounds%rowtype; v_scope bigint[]; begin if not exists(select 1 from budget_v2.members m join budget_v2.pricing_members pm on pm.user_id=m.user_id where m.user_id=u and m.active and pm.active and pm.can_approve) then raise exception 'Assigned final approval permission required';end if;if not p_approve and length(btrim(coalesce(p_reason,'')))=0 then raise exception 'A return reason is required';end if;if p_mapping_mode not in('estimated','actual','none') then raise exception 'Select budget link';end if;select status,created_by,comparison_no,department_id,reviewed_by,submitted_at into st,creator,v_comparison_no,v_department,v_reviewer,v_submitted_at from budget_v2.pricing_comparisons where id=p_comparison_id for update;if st is distinct from 'pending_approval' then raise exception 'Only reviewer-accepted comparisons can receive a final decision';end if;if creator=u or v_reviewer=u then raise exception 'Final approver must differ from the data entry user and reviewer';end if;if not budget_v2.can_access_pricing_department(v_department,'approve') then raise exception 'Department final approval permission required';end if;
 select * into v_round from budget_v2.pricing_review_rounds where comparison_id=p_comparison_id and submitted_at=v_submitted_at;
 if found then
  if p_approve is not true or v_round.finance_outcome is distinct from 'approved' or v_round.finance_id is distinct from u then
   raise exception 'Use the Finance Manager line review to decide this comparison';
  end if;
  select array_agg((candidate.line->>'item_id')::bigint) into v_scope
  from jsonb_array_elements(v_round.purchasing_decisions) candidate(line) where candidate.line->>'decision'='accepted';
  if coalesce(cardinality(v_scope),0)=0 then raise exception 'No purchasing-approved items';end if;
  delete from budget_v2.pricing_awards where comparison_id=p_comparison_id and item_id<>all(v_scope);
 end if;
 if p_approve then for x in select value from jsonb_array_elements(coalesce(p_awards,'[]'::jsonb)) loop it:=(x->>'item_id')::bigint;si:=(x->>'supplier_index')::integer;if v_scope is not null and not coalesce(it=any(v_scope),false) then raise exception 'Only purchasing-approved items may be awarded';end if;ofid:=null;select o.id into ofid from budget_v2.pricing_offers o join budget_v2.pricing_comparison_suppliers cs on cs.id=o.comparison_supplier_id where o.comparison_id=p_comparison_id and o.item_id=it and cs.sort_order=si+1;if ofid is null then raise exception 'Select an offered supplier for every item';end if;delete from budget_v2.pricing_awards where comparison_id=p_comparison_id and item_id=it;insert into budget_v2.pricing_awards(comparison_id,item_id,offer_id,selected_by,reason) values(p_comparison_id,it,ofid,u,nullif(x->>'reason',''));end loop;if exists(select 1 from budget_v2.pricing_items i where i.comparison_id=p_comparison_id and (v_scope is null or i.id=any(v_scope)) and not exists(select 1 from budget_v2.pricing_awards a where a.comparison_id=i.comparison_id and a.item_id=i.id)) then raise exception 'Select an offered supplier for every item';end if;update budget_v2.pricing_comparisons set status='approved',approved_by=u,approved_at=now(),final_decision='approved',final_decision_reason=null,final_decided_by=u,final_decided_at=now(),budget_mapping_mode=p_mapping_mode,budget_linked_at=case when p_mapping_mode='none' then null else now() end,updated_at=now() where id=p_comparison_id;delete from budget_v2.pricing_budget_links where comparison_id=p_comparison_id;
 if p_mapping_mode in('estimated','actual') then
  if not exists(select 1 from budget_v2.pricing_comparisons c where c.id=p_comparison_id and c.project_id is not null and c.target_order_id is not null and coalesce(c.department_id,(select p.department_id from budget_v2.projects p where p.id=c.project_id)) is not null) then
   raise exception 'Choose a project, department and customer purchase order before linking to Budget Control';
  end if;
  if exists(select 1 from budget_v2.pricing_comparisons c join budget_v2.pricing_items i on i.comparison_id=c.id
   where c.id=p_comparison_id and (v_scope is null or i.id=any(v_scope)) and not exists(select 1 from budget_v2.order_departments od where od.order_id=c.target_order_id and od.project_id=c.project_id and od.department_id=coalesce(i.target_department_id,c.department_id,(select p.department_id from budget_v2.projects p where p.id=c.project_id)))) then
   raise exception 'The selected purchase order, project and department are not linked in Budget Control';
  end if;
  insert into budget_v2.pricing_budget_links(comparison_id,item_id,project_id,customer_id,department_id,order_id,link_type,supplier_name,quantity,unit_price_sar,line_total_sar,category_code,budget_date,approved_by)
   select c.id,i.id,c.project_id,c.customer_id,coalesce(i.target_department_id,c.department_id,(select p.department_id from budget_v2.projects p where p.id=c.project_id)),c.target_order_id,p_mapping_mode,cs.supplier_name_snapshot,i.quantity,o.net_unit_price_sar,round(o.net_unit_price_sar*i.quantity,2),coalesce(i.category_code,'MAT'),coalesce(i.budget_date,c.comparison_date),u
   from budget_v2.pricing_comparisons c join budget_v2.pricing_items i on i.comparison_id=c.id join budget_v2.pricing_awards a on a.comparison_id=c.id and a.item_id=i.id join budget_v2.pricing_offers o on o.id=a.offer_id join budget_v2.pricing_comparison_suppliers cs on cs.id=o.comparison_supplier_id where c.id=p_comparison_id;
  if p_mapping_mode='actual' then
   for r in select l.id link_id,l.project_id,l.order_id,l.department_id,l.category_code,l.budget_date,l.item_id,l.quantity,l.unit_price_sar,l.line_total_sar,l.supplier_name,i.item_code,i.description
    from budget_v2.pricing_budget_links l join budget_v2.pricing_items i on i.id=l.item_id where l.comparison_id=p_comparison_id order by i.line_no loop
    insert into budget_v2.costs(project_id,order_id,department_id,category_code,transaction_date,subcategory,transaction_type,reference,description,amount)
    values(r.project_id,r.order_id,r.department_id,r.category_code,r.budget_date,coalesce(r.item_code,'Supplier Pricing Item'),'Supplier Pricing Award',v_comparison_no,
      r.description||' | Supplier: '||r.supplier_name,r.line_total_sar) returning id into v_cost_id;
    update budget_v2.pricing_budget_links set linked_cost_id=v_cost_id where id=r.link_id;
   end loop;
  else
   for r in select l.project_id,l.order_id,l.department_id,l.category_code,l.budget_date,sum(l.line_total_sar) line_total
    from budget_v2.pricing_budget_links l where l.comparison_id=p_comparison_id
    group by l.project_id,l.order_id,l.department_id,l.category_code,l.budget_date loop
    select coalesce(max(revision)+1,0) into v_revision from budget_v2.budget_versions where project_id=r.project_id and approved_at is not null;
    select coalesce((select change_amount from budget_v2.budget_changes where project_id=r.project_id and revision=v_revision and order_id=r.order_id and department_id=r.department_id and category_code=r.category_code and budget_date=r.budget_date),0) into v_amount;
    perform public.budget_v2_save_budget_line(r.project_id,v_revision,r.order_id,r.department_id,r.category_code,r.budget_date,v_amount+r.line_total);
   end loop;
  end if;
 end if;else update budget_v2.pricing_comparisons set status='returned',returned_by=u,returned_at=now(),return_reason=btrim(p_reason),updated_at=now() where id=p_comparison_id;end if;insert into budget_v2.pricing_audit_log(actor,entity_type,entity_id,action,details) values(u,'comparison',p_comparison_id,case when p_approve then 'approved' else 'returned' end,jsonb_build_object('reason',nullif(btrim(coalesce(p_reason,'')),''),'budget_mapping_mode',case when p_approve then p_mapping_mode end));return jsonb_build_object('id',p_comparison_id,'status',case when p_approve then 'approved' else 'returned' end);end$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_final_decide(p_comparison_id bigint, p_decision text, p_reason text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$ declare u uuid:=auth.uid();d bigint;creator uuid;reviewer uuid;st text;begin
 if p_decision not in('approved','rejected','returned') then raise exception 'Choose approve, reject, or return for changes';end if;
 if p_decision<>'approved' and length(btrim(coalesce(p_reason,'')))=0 then raise exception 'A reason is required for rejection or return';end if;
 if not exists(select 1 from budget_v2.members m join budget_v2.pricing_members p using(user_id)
  where m.user_id=u and m.active and p.active and p.can_approve) then raise exception 'Final approval permission required';end if;
 select department_id,created_by,reviewed_by,status into d,creator,reviewer,st from budget_v2.pricing_comparisons where id=p_comparison_id for update;
 if st is distinct from 'pending_approval' then raise exception 'Only reviewer-accepted comparisons can receive final decisions';end if;
 if creator=u or reviewer=u then raise exception 'Final approver must be different from the data entry user and reviewer';end if;
 if not budget_v2.can_access_pricing_department(d,'approve') then raise exception 'Department final approval permission required';end if;
 if exists(select 1 from budget_v2.pricing_review_rounds rd join budget_v2.pricing_comparisons c on (c.id,c.submitted_at)=(rd.comparison_id,rd.submitted_at)
   where c.id=p_comparison_id) then raise exception 'Use the Finance Manager line review to decide this comparison';end if;
 update budget_v2.pricing_comparisons set
  status=case p_decision when 'approved' then 'approved' when 'rejected' then 'rejected' else 'returned' end,
  final_decision=p_decision,final_decision_reason=nullif(btrim(coalesce(p_reason,'')),''),
  final_decided_by=u,final_decided_at=now(),
  approved_by=case when p_decision='approved' then u else null end,
  approved_at=case when p_decision='approved' then now() else null end,
  returned_by=case when p_decision='returned' then u else null end,
  returned_at=case when p_decision='returned' then now() else null end,
  return_reason=case when p_decision='returned' then btrim(p_reason) else null end,
  updated_at=now()
 where id=p_comparison_id;
 insert into budget_v2.pricing_audit_log(actor,entity_type,entity_id,action,details)
 values(u,'comparison',p_comparison_id,'final_'||p_decision,jsonb_build_object('reason',nullif(btrim(coalesce(p_reason,'')),'')));
 return jsonb_build_object('id',p_comparison_id,'status',case p_decision when 'approved' then 'approved' when 'rejected' then 'rejected' else 'returned' end,'final_decision',p_decision);
end
$function$;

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
  'decision_note',case c.status
   when 'returned' then coalesce(c.return_reason,c.final_decision_reason,c.review_recommendation)
   when 'rejected' then c.final_decision_reason
   when 'pending_approval' then c.review_recommendation
  end
 ) order by c.submitted_at desc,c.id desc),'[]'::jsonb)
 into submissions
 from budget_v2.pricing_comparisons c
 left join budget_v2.pricing_review_rounds rd on (rd.comparison_id,rd.submitted_at)=(c.id,c.submitted_at)
 where c.created_by=actor and c.submitted_at is not null
  and budget_v2.can_access_pricing_department(c.department_id,'read');
 return submissions;
end $function$;
