-- A revision has its own number and a frozen snapshot of the rejected lines.
create table budget_v2.pricing_comparison_revisions (
 id bigint generated always as identity primary key,
 comparison_id bigint not null references budget_v2.pricing_comparisons(id) on delete restrict,
 revision_no integer not null check(revision_no>0),
 creator_id uuid not null,
 status text not null default 'draft' check(status in ('draft','reissued')),
 version integer not null default 1,
 original_rows jsonb not null,
 revised_rows jsonb not null,
 recipient_id uuid,
 reissued_at timestamptz,
 created_at timestamptz not null default now(),
 updated_at timestamptz not null default now(),
 unique(comparison_id,revision_no),
 unique(comparison_id,id)
);
create unique index pricing_one_open_revision on budget_v2.pricing_comparison_revisions(comparison_id) where status='draft';
alter table budget_v2.pricing_comparison_revisions enable row level security;
revoke all on table budget_v2.pricing_comparison_revisions from public,anon,authenticated;
alter table budget_v2.pricing_line_routes add column revision_id bigint;
alter table budget_v2.pricing_line_routes add constraint pricing_line_route_revision_fk
 foreign key(comparison_id,revision_id) references budget_v2.pricing_comparison_revisions(comparison_id,id);
create index pricing_line_route_revision_idx on budget_v2.pricing_line_routes(revision_id) where revision_id is not null;

-- Keep legacy reads available. Reissuing outside a numbered revision is no longer allowed.
alter function public.budget_v2_pricing_returned_item_revision(bigint,integer,text,jsonb,uuid) set schema budget_v2;
revoke all on function budget_v2.budget_v2_pricing_returned_item_revision(bigint,integer,text,jsonb,uuid) from public,anon,authenticated;
create function public.budget_v2_pricing_returned_item_revision(p_item_id bigint,p_version integer,p_action text,p_payload jsonb default null,p_recipient uuid default null)
returns jsonb language plpgsql security definer set search_path='' as $old$
begin
 if p_action is distinct from 'load' then raise exception 'Open the numbered comparison revision to reissue returned items.';end if;
 return budget_v2.budget_v2_pricing_returned_item_revision(p_item_id,p_version,'load');
end
$old$;
revoke all on function public.budget_v2_pricing_returned_item_revision(bigint,integer,text,jsonb,uuid) from public,anon;
grant execute on function public.budget_v2_pricing_returned_item_revision(bigint,integer,text,jsonb,uuid) to authenticated;

create function public.budget_v2_pricing_numbered_revision(
 p_comparison_id bigint,p_action text,p_revision_id bigint default null,p_version integer default null,
 p_rows jsonb default null,p_recipient uuid default null,p_comment text default null)
returns jsonb language plpgsql security definer set search_path='' as $revision$
declare actor uuid:=auth.uid(); c budget_v2.pricing_comparisons%rowtype; rev budget_v2.pricing_comparison_revisions%rowtype;
 captured jsonb; entry jsonb; initial jsonb; pinned jsonb; out_rows jsonb;
 choices jsonb:='[]'; available_revisions jsonb; dest text; next_no integer; rev_item bigint; note text;
begin
 if p_action is null or p_action not in ('open','read','save','reissue') then raise exception 'Invalid comparison revision action';end if;
 -- Serializes creation and reissue with all normal route movements in this comparison.
 if p_action='read' then
  select * into c from budget_v2.pricing_comparisons c0 where c0.id=p_comparison_id;
 else
  select * into c from budget_v2.pricing_comparisons c0 where c0.id=p_comparison_id for update;
 end if;
 if actor is null or c.created_by is distinct from actor or c.target_order_id is null or c.is_preliminary
  or not coalesce(budget_v2.pricing_line_role(actor,'creator',c.project_id,c.department_id,c.created_by),false)
 then raise exception 'Only the authorized creator can open this comparison revision' using errcode='42501';end if;

 if p_action='open' then
  select * into rev from budget_v2.pricing_comparison_revisions x where x.comparison_id=c.id and x.status='draft';
  if rev.id is null then
   if c.status is distinct from 'line_workflow' then raise exception 'This comparison does not have returned items';end if;
   select coalesce(jsonb_agg(jsonb_build_object('item_id',i.id,'line',i.line_no,'position_version',r.position_version,
    'included',true,'code',i.item_code,'description',i.description,'unit',i.unit,'quantity',i.quantity,
    'return_note',reason.comment,'offers',budget_v2.pricing_returned_offer_snapshot(c.id,i.id),
    'confirm_item_new',false) order by i.line_no),'[]'::jsonb)
   into captured from budget_v2.pricing_line_routes r
   join budget_v2.pricing_items i on i.id=r.item_id and i.comparison_id=r.comparison_id
   left join lateral (select e.comment from budget_v2.pricing_line_route_events e
    where e.item_id=i.id and e.action='return' and e.to_stage='creator' order by e.id desc limit 1) reason on true
   where r.comparison_id=c.id and r.stage='creator'
    and budget_v2.pricing_line_can_act(actor,i.id,'creator',c.project_id,c.department_id,c.created_by,r.finance_actor);
   if jsonb_array_length(captured)<1 then raise exception 'There are no returned items to revise';end if;
   select coalesce(max(x.revision_no),0)+1 into next_no from budget_v2.pricing_comparison_revisions x where x.comparison_id=c.id;
   insert into budget_v2.pricing_comparison_revisions(comparison_id,revision_no,creator_id,original_rows,revised_rows)
    values(c.id,next_no,actor,captured,captured) returning * into rev;
  end if;
 else
  select * into rev from budget_v2.pricing_comparison_revisions x where x.id=p_revision_id and x.comparison_id=c.id and x.creator_id=actor;
 end if;
 if rev.id is null then raise exception 'This revision is unavailable' using errcode='42501';end if;

 if p_action in ('save','reissue') then
  if rev.status<>'draft' or rev.version is distinct from p_version then
   raise exception 'This revision changed. Reload it before continuing.';end if;
  if jsonb_typeof(p_rows) is distinct from 'array' or octet_length(p_rows::text)>2500000
  then raise exception 'The revision rows are invalid or too large';end if;
  if jsonb_array_length(p_rows)<>jsonb_array_length(rev.original_rows)
  then raise exception 'Every returned line must remain represented in the revision';end if;
  if exists(select 1 from jsonb_array_elements(p_rows) x group by x->>'item_id' having count(*)<>1)
  then raise exception 'The revision cannot contain duplicate returned lines';end if;
  out_rows:='[]'::jsonb;
  for entry in select value from jsonb_array_elements(p_rows) loop
   select o.value into initial from jsonb_array_elements(rev.original_rows) o where o.value->>'item_id'=entry->>'item_id';
   if initial is null or jsonb_typeof(entry->'included') is distinct from 'boolean'
    or jsonb_typeof(entry->'offers') is distinct from 'array' then raise exception 'Only the returned items captured in this revision may be edited';end if;
   if jsonb_array_length(entry->'offers')>100 then raise exception 'An item may have up to 100 supplier quotes';end if;
   pinned:=jsonb_build_object('item_id',initial->'item_id','line',initial->'line','position_version',initial->'position_version',
    'return_note',initial->'return_note','included',entry->'included','code',entry->>'code','description',entry->>'description',
    'quantity',entry->>'quantity','unit',entry->>'unit','confirm_item_new',entry->'confirm_item_new','offers',entry->'offers');
   out_rows:=out_rows||jsonb_build_array(pinned);
  end loop;
  if p_action='reissue' then
   note:=nullif(btrim(p_comment),'');
   if p_recipient is null or note is null or length(note)>2000 then raise exception 'Choose the reviewer and enter a revision note.';end if;
   if not exists(select 1 from jsonb_array_elements(out_rows) x where x->'included'='true'::jsonb)
   then raise exception 'Include at least one returned item in this revision';end if;
   for entry in select value from jsonb_array_elements(out_rows) where value->'included'='true'::jsonb order by (value->>'line')::int loop
    rev_item:=(entry->>'item_id')::bigint;
    -- All included rows advance as one transaction, or none do.
    perform budget_v2.budget_v2_pricing_returned_item_revision(rev_item,(entry->>'position_version')::int,
      'resubmit',entry||jsonb_build_object('comment','R#'||lpad(rev.revision_no::text,greatest(3,length(rev.revision_no::text)),'0')||' · '||left(note,1980)),p_recipient);
    update budget_v2.pricing_line_routes set revision_id=rev.id where item_id=rev_item and comparison_id=c.id;
   end loop;
  end if;
  update budget_v2.pricing_comparison_revisions x set revised_rows=out_rows,version=x.version+1,updated_at=now(),
   status=case when p_action='reissue' then 'reissued' else x.status end,
   recipient_id=case when p_action='reissue' then p_recipient else x.recipient_id end,
   reissued_at=case when p_action='reissue' then now() else x.reissued_at end
  where x.id=rev.id returning * into rev;
 end if;
 if rev.status='draft' then
  dest:=budget_v2.pricing_returned_first_stage(c);
  select coalesce(jsonb_agg(jsonb_build_object('id',m.user_id,'name',m.display_name) order by m.display_name,m.user_id),'[]'::jsonb)
  into choices from budget_v2.members m where budget_v2.pricing_initial_recipient(c,dest,m.user_id,actor)
   and (dest<>'project' or budget_v2.project_manager_assigned_order(m.user_id,c.target_order_id,c.project_id));
 end if;
 select coalesce(jsonb_agg(jsonb_build_object('id',x.id,'number',x.revision_no,'status',x.status)
  order by x.revision_no desc),'[]'::jsonb) into available_revisions
 from budget_v2.pricing_comparison_revisions x where x.comparison_id=c.id and x.creator_id=actor;
 return jsonb_build_object('id',rev.id,'number',rev.revision_no,'comparison',c.comparison_no,'status',rev.status,
  'version',rev.version,'rows',rev.revised_rows,'original_rows',rev.original_rows,'stage',dest,'recipients',choices,'revisions',available_revisions,
  'reissued_at',rev.reissued_at);
end
$revision$;
revoke all on function public.budget_v2_pricing_numbered_revision(bigint,text,bigint,integer,jsonb,uuid,text) from public,anon;
grant execute on function public.budget_v2_pricing_numbered_revision(bigint,text,bigint,integer,jsonb,uuid,text) to authenticated;


CREATE OR REPLACE FUNCTION public.budget_v2_pricing_line_inbox()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select coalesce(jsonb_agg(jsonb_build_object(
  'item_id',i.id,'line',i.line_no,'code',i.item_code,'description',
  case when r.stage='project' and exists(
   select 1 from budget_v2.pricing_comparison_suppliers s where s.comparison_id=c.id
    and nullif(btrim(s.supplier_name_snapshot),'') is not null
    and strpos(lower(i.description),lower(btrim(s.supplier_name_snapshot)))>0
  ) then 'Description withheld for blind review' else i.description end,
  'quantity',i.quantity,'unit',i.unit,'comparison',c.comparison_no,'comparison_id',c.id,
  'revision_id',r.revision_id,'revision_no',revision.revision_no,
  'stage',r.stage,'resume_stage',r.resume_stage,'version',r.position_version,'can_act',permission.can_act,
  'po_reference',case when access.supervisor then r.po_reference end,
  'offers',case when r.stage in ('purchasing','finance','issue','creator','completed') then (
   select coalesce(jsonb_agg(jsonb_build_object('id',o.id,'supplier',s.supplier_name_snapshot,
    'unit_price',o.net_unit_price_sar,'gross_unit_price',o.gross_unit_price_sar,
    'payment_terms',s.payment_terms,'alternative_key',o.alternative_key,'alternative_description',o.alternative_description,'price_note',o.price_note) order by (o.alternative_key is not null),case when o.alternative_key is null then s.sort_order end,o.id,s.sort_order),'[]')
   from budget_v2.pricing_offers o join budget_v2.pricing_comparison_suppliers s
    on s.id=o.comparison_supplier_id and s.comparison_id=c.id
   where o.comparison_id=c.id and o.item_id=i.id
    and (r.stage not in ('issue','completed') or o.id=r.selected_offer_id)
  ) when r.stage='project' then (
   select coalesce(jsonb_agg(jsonb_build_object('id',o.id,'supplier','Supplier '||a.ordinal,
    'unit_price',o.net_unit_price_sar,'alternative_key',o.alternative_key,'alternative_description',budget_v2.pricing_blind_alternative(c.id,o.alternative_description)) order by (o.alternative_key is not null),case when o.alternative_key is null then a.ordinal end,o.id,a.ordinal),'[]')
   from (select s.id,row_number() over(order by md5(c.id::text||':'||auth.uid()::text||':'||s.id::text)) as ordinal
    from budget_v2.pricing_comparison_suppliers s where s.comparison_id=c.id) a
   join budget_v2.pricing_offers o on o.comparison_supplier_id=a.id
   where o.comparison_id=c.id and o.item_id=i.id
  ) else '[]'::jsonb end,
  'history',(select coalesce(jsonb_agg(jsonb_build_object('stage',e.from_stage,'next_stage',e.to_stage,
   'action',e.action,'recommended_offer_id',case when r.stage<>'project' then e.event_data->'offer_id' end,'comment',case when not access.supervisor and r.stage='project' and e.from_stage is distinct from 'project'
    then null else e.comment end,'date',e.recorded_at,
   'actor',case when access.supervisor then m.display_name end,
   'reference',case when access.supervisor then e.event_data->>'po_reference' end) order by e.id),'[]')
   from budget_v2.pricing_line_route_events e left join budget_v2.members m on m.user_id=e.actor_id where e.item_id=i.id)
 ) order by c.comparison_no,i.line_no),'[]')
 from budget_v2.pricing_line_routes r join budget_v2.pricing_items i on i.id=r.item_id
 join budget_v2.pricing_comparisons c on c.id=r.comparison_id
 left join budget_v2.pricing_comparison_revisions revision on revision.id=r.revision_id
 cross join (select budget_v2.pricing_workflow_supervisor(auth.uid()) as supervisor) access
 cross join lateral (select budget_v2.pricing_line_can_act(auth.uid(),i.id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor) as can_act) permission
 where access.supervisor or permission.can_act
$function$;
notify pgrst,'reload schema';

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
  'latest_revision',history.latest,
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
 left join lateral (
  select jsonb_build_object('id',r.id,'number',r.revision_no,'status',r.status) as latest
  from budget_v2.pricing_comparison_revisions r where r.comparison_id=c.id and r.creator_id=actor
  order by r.revision_no desc limit 1
 ) history on true
 where c.created_by=actor and c.submitted_at is not null
  and budget_v2.can_access_pricing_department(c.department_id,'read');
 return submissions;
end $function$;
notify pgrst,'reload schema';
