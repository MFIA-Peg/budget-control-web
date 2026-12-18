-- Additional authorization only. The existing RPC, RLS, ownership and
-- separation-of-duty checks still have to succeed. No portal grants are issued.
-- Only an explicit portal selection (or a descendant) starts enforcing that
-- portal. Revoking the final leaf must not restore legacy-only access.
create table pras_private.central_managed (
  member uuid references budget_v2.members(user_id),
  portal text check(portal in ('pras','budget','pricing')),
  primary key(member,portal)
);
alter table pras_private.central_managed enable row level security;
revoke all on pras_private.central_managed from public,anon,authenticated;
create function pras_private.enroll_central_member() returns trigger
language plpgsql security definer set search_path='' as $$
begin
  if split_part(new.path,'/',3)<>'' then
    insert into pras_private.central_managed(member,portal)
      values(new.member,split_part(new.path,'/',3)) on conflict do nothing;
  end if;
  return new;
end;
$$;
create trigger central_enroll after insert on pras_private.central_nodes
for each row execute function pras_private.enroll_central_member();

create function pras_private.check_central_action(
  p_portal text, p_role text, p_action text, p_center uuid,
  p_project bigint, p_department bigint
) returns void language plpgsql security definer set search_path='' as $$
declare
  actor uuid := auth.uid();
  company uuid;
  dept bigint;
begin
  if actor is null then raise exception 'Authentication required' using errcode='42501'; end if;
  if not exists(select from pras_private.central_managed where member=actor and portal=p_portal) then return; end if;
  if p_portal='pras' then
    select cc.company_id,cc.department_id into company,dept
      from pras_private.cost_centers cc where cc.id=p_center;
  elsif p_portal in ('budget','pricing') then
    select (array_agg(x.company_id))[1],min(x.department_id) into company,dept
    from (
      select distinct cc.company_id,cc.department_id
      from pras_private.projects pr
      join pras_private.project_cost_centers pc on pc.project_id=pr.id and pc.active
      join pras_private.cost_centers cc on cc.id=pc.cost_center_id
      join pras_private.departments d on d.id=cc.department_id
      where pr.shared_id=p_project and d.shared_id=p_department
    ) x having count(*)=1;
  end if;
  if not exists (
    select from pras_private.central_effective e
    where e.member=actor and e.company_id=company and e.department_id=dept::text
      and e.portal=p_portal and e.path=company::text||'/'||dept::text||'/'||
        p_portal||'/'||p_role||'/'||p_action
  ) then raise exception 'Action outside assigned scope' using errcode='42501'; end if;
end;
$$;

-- AFTER row checks see final values including changes made by earlier triggers.
-- Check both sides of a move; failure rolls back the entire caller transaction.
create function pras_private.guard_central_entry() returns trigger
language plpgsql security definer set search_path='' as $$
declare
  portal text := tg_argv[0];
  duty text := case when portal='pras' then 'creator' else 'entry' end;
  op text := case tg_op when 'INSERT' then 'add' when 'DELETE' then 'delete' else 'edit' end;
  row_data jsonb;
  center uuid;
  project bigint;
  department bigint;
begin
  if not exists(select from pras_private.central_managed m where m.member=auth.uid()
      and m.portal=tg_argv[0]) then return null; end if;
  if portal='pras' and tg_op='UPDATE' and (to_jsonb(new)->>'deleted_at') is distinct from (to_jsonb(old)->>'deleted_at') then
    op := case when (to_jsonb(new)->>'deleted_at') is null then 'add' else 'delete' end;
  end if;
  for row_data in
    select to_jsonb(old) where tg_op<>'INSERT'
    union all select to_jsonb(new) where tg_op<>'DELETE'
  loop
    if portal='pras' then
      center := (row_data->>'cost_center_id')::uuid;
    elsif tg_table_name in ('pricing_items','pricing_offers','pricing_comparison_suppliers') then
      select c.project_id,c.department_id into project,department
        from budget_v2.pricing_comparisons c where c.id=(row_data->>'comparison_id')::bigint;
      if row_data->>'target_department_id' is not null then
        perform pras_private.check_central_action(portal,duty,op,null,project,(row_data->>'target_department_id')::bigint);
      end if;
    else
      project := (row_data->>'project_id')::bigint;
      department := (row_data->>'department_id')::bigint;
    end if;
    perform pras_private.check_central_action(portal,duty,op,center,project,department);
  end loop;
  return null;
end;
$$;

-- Workflow-only touches (version/timestamp) are not creator edits.
create trigger central_draft_entry after insert or delete or update of
  cost_center_id,purpose,currency,amount,due_date,beneficiary_id,payment_method,
  bank_account_id,project_id,deleted_at on pras_private.payment_drafts
for each row execute function pras_private.guard_central_entry('pras');
create trigger central_budget_change after insert or update or delete on budget_v2.budget_changes
for each row execute function pras_private.guard_central_entry('budget');
create trigger central_budget_cost after insert or update or delete on budget_v2.costs
for each row execute function pras_private.guard_central_entry('budget');
create trigger central_pricing_header after insert or delete or update of
  title,notes,comparison_date,project_id,department_id,target_order_id on budget_v2.pricing_comparisons
for each row execute function pras_private.guard_central_entry('pricing');
create trigger central_pricing_offers after insert or update or delete on budget_v2.pricing_offers
for each row execute function pras_private.guard_central_entry('pricing');
create trigger central_pricing_suppliers after insert or update or delete on budget_v2.pricing_comparison_suppliers
for each row execute function pras_private.guard_central_entry('pricing');
create trigger central_pricing_line after insert or delete or update of
  comparison_id,line_no,description,quantity,unit,target_department_id on budget_v2.pricing_items
for each row execute function pras_private.guard_central_entry('pricing');

create function pras_private.guard_central_review() returns trigger
language plpgsql security definer set search_path='' as $$
declare
  project bigint;
  department bigint;
  center uuid;
  duty text;
  op text;
begin
  if not exists(select from pras_private.central_managed m where m.member=auth.uid()
      and m.portal=case when tg_table_name='pricing_review_rounds' then 'pricing' else 'pras' end) then return null; end if;
  if tg_table_name='pricing_review_rounds' then
    select project_id,department_id into project,department from budget_v2.pricing_comparisons
      where id=new.comparison_id;
    if tg_op='UPDATE' and new.issued_at is distinct from old.issued_at and new.issued_at is not null then
      if auth.uid()=new.finance_id then raise exception 'Issuer must be independent' using errcode='42501'; end if;
      duty := 'issuer'; op := 'issue';
    elsif tg_op='INSERT' then
      duty := 'reviewer';
      op := case when new.purchasing_outcome='returned' then 'return' else 'review' end;
    else
      duty := 'approver';
      op := 'approve';
    end if;
    perform pras_private.check_central_action('pricing',duty,op,null,project,department);
  else
    select cost_center_id,project_id into center,project from pras_private.payment_drafts where id=new.draft_id;
    if new.event in ('manager_approved','manager_returned') then
      duty := case when project is null then 'manager' else 'project' end; op := 'review';
    elsif new.event='treasury_allocated' then
      duty := 'treasury'; op := 'add';
    elsif new.event='treasury_returned' then
      duty := 'treasury'; op := 'edit';
    elsif new.event in ('executive_first_approved','executive_second_approved','executive_first_returned','executive_second_returned') then
      duty := 'final'; op := 'approve';
    elsif new.event='bank_submission_confirmed' then
      duty := 'bank'; op := 'upload';
    elsif new.event='cash_payment_confirmed' then
      duty := 'cash'; op := 'add';
    elsif left(new.event,16)='bank_accounting_' then
      duty := 'accounting'; op := 'post';
    else return null;
    end if;
    perform pras_private.check_central_action('pras',duty,op,center,null,null);
  end if;
  return null;
end;
$$;
create trigger central_pricing_review after insert or update of finance_outcome,issued_at on budget_v2.pricing_review_rounds
for each row execute function pras_private.guard_central_review();
create trigger central_pras_review after insert on pras_private.payment_request_events
for each row execute function pras_private.guard_central_review();
revoke all on function pras_private.enroll_central_member(),
  pras_private.check_central_action(text,text,text,uuid,bigint,bigint),
  pras_private.guard_central_entry(),pras_private.guard_central_review() from public,anon,authenticated;

-- Decisions are checked independently of the data-entry controls.
create function pras_private.guard_central_decision() returns trigger
language plpgsql security definer set search_path='' as $$
declare
  project bigint;
  dept bigint;
  line_dept bigint;
  center uuid;
  duty text;
  op text;
  method text;
begin
  if not exists(select from pras_private.central_managed m where m.member=auth.uid()
      and m.portal=case when tg_table_name='budget_versions' then 'budget'
      when tg_table_name in ('pricing_line_route_events','pricing_comparisons') then 'pricing' else 'pras' end) then return null; end if;
  if tg_table_name='budget_versions' then
    if new.approved_at is null then return null; end if;
    if tg_op='UPDATE' and old.approved_at is not distinct from new.approved_at then return null; end if;
    -- An approval can cover multiple departments. Require all, not any.
    for dept in select distinct department_id from budget_v2.budget_changes
      where project_id=new.project_id and revision=new.revision
    loop
      perform pras_private.check_central_action('budget','approver','approve',null,new.project_id,dept);
    end loop;
    if not found then raise exception 'Unscoped approval' using errcode='42501'; end if;
  elsif tg_table_name='pricing_line_route_events' then
    if new.action='sent' then return null; end if;
    select c.project_id,c.department_id,i.target_department_id into project,dept,line_dept
      from budget_v2.pricing_items i join budget_v2.pricing_comparisons c on c.id=i.comparison_id
      where i.id=new.item_id;
    if new.action='resubmit' and new.from_stage='creator' then
      duty:='entry'; op:='edit';
    elsif new.action='issue' then
      duty:='issuer'; op:='issue';
    elsif new.from_stage='finance' then
      duty:='approver'; op:='approve';
    elsif new.action='return' then
      duty:='reviewer'; op:='return';
    elsif new.from_stage in ('project','purchasing') then
      duty:='reviewer'; op:='review';
    else raise exception 'Unmapped pricing decision' using errcode='42501';
    end if;
    perform pras_private.check_central_action('pricing',duty,op,null,project,dept);
    if line_dept is not null and line_dept is distinct from dept then
      perform pras_private.check_central_action('pricing',duty,op,null,project,line_dept);
    end if;
  elsif tg_table_name='pricing_comparisons' then
    if new.status='approved' and old.status is distinct from new.status then
      -- The line workflow closes the header after issuance. The issue
      -- event already checks the issuer; finance signed at the preceding stage.
      if old.status='line_workflow' and new.approved_by is distinct from auth.uid()
        and exists(select from budget_v2.pricing_line_routes r where r.comparison_id=new.id
          and r.stage='completed' and r.finance_actor=new.approved_by)
        and not exists(select from budget_v2.pricing_line_routes r where r.comparison_id=new.id
          and r.stage not in ('completed','cancelled')) then
        return null;
      end if;
      perform pras_private.check_central_action('pricing','approver','approve',null,new.project_id,new.department_id);
    end if;
  else
    select cost_center_id,payment_method into center,method from pras_private.payment_drafts where id=new.draft_id;
    if tg_table_name='payment_request_submissions' then
      if new.finance_by is null or new.finance_by is not distinct from old.finance_by then return null; end if;
      duty:='finance'; op:='approve';
    elsif method='cash' then
      duty:='cash'; op:='add';
    else
      duty:='bank'; op:='proof';
    end if;
    perform pras_private.check_central_action('pras',duty,op,center,null,null);
  end if;
  return null;
end;
$$;
revoke all on function pras_private.guard_central_decision() from public,anon,authenticated;
create trigger central_budget_approve after insert or update of approved_at on budget_v2.budget_versions
for each row execute function pras_private.guard_central_decision();
create trigger central_pricing_route after insert on budget_v2.pricing_line_route_events
for each row execute function pras_private.guard_central_decision();
create trigger central_pricing_approve after update of status on budget_v2.pricing_comparisons
for each row execute function pras_private.guard_central_decision();
create trigger central_pras_finance after update of finance_by on pras_private.payment_request_submissions
for each row execute function pras_private.guard_central_decision();
create trigger central_pras_proof after insert or update of proof_bytes on pras_private.payment_executions
for each row execute function pras_private.guard_central_decision();

create schema central_read;
revoke all on schema central_read from public,anon,authenticated;
create function central_read.managed(p_portal text) returns boolean language sql stable set search_path='' as $$
 select exists(select from pras_private.central_managed where member=auth.uid() and portal=p_portal)
$$;

-- Both leaves must be active on the very same company/department branch.
create function central_read.allowed(c uuid,d bigint,portal_name text,download boolean)
returns boolean language sql stable set search_path='' as $$
 select (not download and not central_read.managed(portal_name)) or (
   select count(*)=case when download then 2 else 1 end
   from pras_private.central_effective e
   where e.member=auth.uid() and e.company_id=c and e.department_id=d::text and e.portal=portal_name
     and split_part(e.path,'/',4)='report'
     and (split_part(e.path,'/',5)='read' or (download and split_part(e.path,'/',5)='export'))
 )
$$;

-- Resolve through maintained shared IDs. Department numbers alone are not tenant keys.
create function central_read.shared_scope(p bigint,ds bigint[],portal_name text,download boolean)
returns boolean language sql stable set search_path='' as $$
 select case when not download and not central_read.managed(portal_name) then true
 when p is null or coalesce(cardinality(ds),0)=0 or array_position(ds,null) is not null then false
 else (
   select count(distinct cc.company_id)=1 and count(distinct d.shared_id)=(select count(distinct x) from unnest(ds) x)
    and bool_and(central_read.allowed(cc.company_id,cc.department_id,portal_name,download)
      and case when portal_name='budget' then budget_v2.can_access_budget_department(d.shared_id,'view')
        and (not download or budget_v2.can_access_budget_department(d.shared_id,'export'))
      else budget_v2.can_access_pricing_department(d.shared_id,'read')
        and (not download or budget_v2.can_access_pricing_department(d.shared_id,'export')) end)
   from pras_private.projects pr join pras_private.project_cost_centers pc on pc.project_id=pr.id and pc.active
   join pras_private.cost_centers cc on cc.id=pc.cost_center_id
   join pras_private.departments d on d.id=cc.department_id
   where pr.shared_id=p and d.shared_id=any(ds)
 ) end
$$;
create function central_read.budget_ok(source_id bigint,ds bigint[],download boolean)
returns boolean language sql stable set search_path='' as $$
 select central_read.shared_scope((select project_id from budget_v2.orders where id=source_id),
   project_budget_live.effective(ds,source_id),'budget',download)
$$;
create function central_read.pricing_ok(cid bigint,download boolean)
returns boolean language sql stable set search_path='' as $$
 select (not download and not central_read.managed('pricing')) or exists(
   select from budget_v2.pricing_comparisons c where c.id=cid and
     central_read.shared_scope(c.project_id,array[c.department_id] ||
       array(select distinct target_department_id from budget_v2.pricing_items
         where comparison_id=c.id and target_department_id is not null),'pricing',download)
     and (c.target_order_id is null or exists(select from budget_v2.orders o
       where o.id=c.target_order_id and o.project_id=c.project_id and
       central_read.shared_scope(c.project_id,array[c.department_id] || project_budget_live.shared_depts(o.id),'pricing',download)))
 )
$$;
create function central_read.draft_ok(did uuid,download boolean)
returns boolean language sql stable set search_path='' as $$
 select (not download and not central_read.managed('pras')) or exists(
   select from pras_private.payment_drafts d join pras_private.cost_centers cc on cc.id=d.cost_center_id
   where d.id=did and d.deleted_at is null and central_read.allowed(cc.company_id,cc.department_id,'pras',download)
 )
$$;

-- No reliable department on a company-wide statement: require every center.
create function central_read.whole_company(c uuid) returns boolean
language sql stable set search_path='' as $$
 select not central_read.managed('pras') or coalesce((
   select bool_and(central_read.allowed(cc.company_id,cc.department_id,'pras',false))
   from pras_private.cost_centers cc where cc.company_id=c
 ),false)
$$;
create view central_read.cash_batches with (security_barrier=true) as
 select b.* from pras_private.cash_batches b
 where not central_read.managed('pras') or exists(select from pras_private.cost_centers cc
   where cc.id=b.center_id and central_read.allowed(cc.company_id,cc.department_id,'pras',false));
create view central_read.cost_centers with (security_barrier=true) as
 select cc.* from pras_private.cost_centers cc
 where central_read.allowed(cc.company_id,cc.department_id,'pras',false);
create view central_read.companies with (security_barrier=true) as
 select c.* from pras_private.companies c where not central_read.managed('pras')
   or exists(select from central_read.cost_centers cc where cc.company_id=c.id);

-- Restrict input sets before counting, aggregating or paging. Keep original policies.
create view central_read.payment_drafts with (security_barrier=true) as
 select d.* from pras_private.payment_drafts d where central_read.draft_ok(d.id,false);
create view central_read.payment_request_submissions with (security_barrier=true) as
 select s.* from pras_private.payment_request_submissions s where central_read.draft_ok(s.draft_id,false);
create view central_read.pricing_comparisons with (security_barrier=true) as
 select c.* from budget_v2.pricing_comparisons c where central_read.pricing_ok(c.id,false);
create view central_read.pricing_items with (security_barrier=true) as
 select i.* from budget_v2.pricing_items i where central_read.pricing_ok(i.comparison_id,false);
create view central_read.budgets with (security_barrier=true) as
 select b.* from project_budget_live.budgets b where central_read.budget_ok(b.source_order_id,b.department_ids,false);
-- Historical imports have no trustworthy project-to-company binding.
create view central_read.pricing_historical_purchases with (security_barrier=true) as
 select h.* from budget_v2.pricing_historical_purchases h where not central_read.managed('pricing');

-- Preserve composite row types for the workflow helpers that accept a table row.
do $types$
declare r record;
begin
 for r in select * from (values
   ('pras_private','payment_drafts'),('pras_private','payment_request_submissions'),
   ('pras_private','companies'),('pras_private','cost_centers'),('pras_private','cash_batches'),
   ('budget_v2','pricing_comparisons'),('budget_v2','pricing_items'),
   ('budget_v2','pricing_historical_purchases'),('project_budget_live','budgets')
 ) as t(ns,rel) loop
   execute format('create function central_read.%I() returns setof %I.%I language sql stable
     set search_path='''' as %L',r.rel,r.ns,r.rel,'select * from central_read.'||quote_ident(r.rel));
 end loop;
end
$types$;

-- Reuse installed application definitions, including all existing access checks.
-- Only read-only portal routines, never the action/approval RPCs.
do $patch$
declare r record; src text; revised text;
begin
 for r in
   select p.oid,p.proname from pg_proc p join pg_namespace n on n.oid=p.pronamespace
   where p.prokind='f' and p.proowner=(select proowner from pg_proc where oid='public.budget_v2_pras_payment_report_by(uuid,text,date,date,integer,text,text)'::regprocedure) and (
     (n.nspname='public' and p.prosecdef and p.provolatile='s' and
      (p.proname like 'budget_v2_pras_%' or p.proname like 'budget_v2_pricing_%'
       or p.proname in ('project_budget_list','project_budget_on_behalf_history','project_budget_catalog',
                         'budget_v2_can_access_pricing_file','budget_v2_shared_item_supplier_history')))
     or (n.nspname='public' and p.proname in ('budget_v2_pricing_historical_reports','budget_v2_pricing_historical_rows'))
     or (n.nspname='budget_v2' and p.proname='pricing_historical_report_source')
     or (n.nspname='pras_private' and p.proname='require_payment_provenance_access')
   )
 loop
   src:=pg_get_functiondef(r.oid);
   revised:=regexp_replace(src,
     '\m(from|join)([[:space:]]+)(pras_private|budget_v2|project_budget_live)\.(cash_batches|payment_drafts|payment_request_submissions|pricing_comparisons|pricing_items|pricing_historical_purchases|budgets)\M',
     '\1\2central_read.\4()','gi');
   if r.proname like 'budget_v2_pras_%' then
     revised:=regexp_replace(revised,'\m(from|join)([[:space:]]+)pras_private\.(companies|cost_centers)\M','\1\2central_read.\3()','gi');
   end if;
   if r.proname='budget_v2_pricing_history' then
     revised:=replace(revised,'group by s.id,s.name','where not central_read.managed(''pricing'') or c.id is not null group by s.id,s.name');
   elsif r.proname in ('budget_v2_pras_treasury_statement','budget_v2_pras_treasury_receipts','budget_v2_pras_transfers') then
     revised:=regexp_replace(revised,'\mbegin\M',
       'begin if not central_read.whole_company(p_company) then raise exception ''Company scope required'' using errcode=''42501''; end if;','i');
   elsif r.proname='project_budget_catalog' then
     revised:=replace(revised,'WHERE nullif(btrim(o.order_number)',
       'WHERE central_read.budget_ok(o.id,array[]::bigint[],false) AND nullif(btrim(o.order_number)');
   elsif r.proname='budget_v2_pricing_issuer_full_print' then
     revised:=replace(revised,'where c0.id=r.comparison_id;',
       'where c0.id=r.comparison_id and (not central_read.managed(''pricing'') or central_read.pricing_ok(c0.id,true));');
   elsif r.proname='require_payment_provenance_access' then
     revised:=replace(revised,'if not pras_private.review_mfa_ok()',
       'if not central_read.draft_ok(p_draft,false) or not pras_private.review_mfa_ok()');
   elsif r.proname in ('budget_v2_pras_payment_documents','budget_v2_pras_read_payment_document') then
     revised:=regexp_replace(revised,'\mbegin\M',
       'begin if not central_read.draft_ok(p_draft,false) then raise exception ''Document unavailable'' using errcode=''42501''; end if;','i');
   end if;
   if src<>revised then execute revised; end if;
 end loop;
 -- Fail installation on drift rather than leave a primary report unfiltered.
 if exists (
   select from (values
     ('budget_v2_pras_payment_report','central_read.payment_drafts'),
     ('budget_v2_pras_payment_report_by','central_read.payment_drafts'),
     ('budget_v2_pras_payment_report_history','central_read.payment_request_submissions'),
     ('project_budget_list','central_read.budgets'),
     ('project_budget_on_behalf_history','central_read.budgets'),
     ('budget_v2_pricing_workspace_list','central_read.pricing_comparisons'),
     ('budget_v2_pricing_my_comparisons','central_read.pricing_comparisons'),
     ('budget_v2_pricing_get_report','central_read.pricing_comparisons'),
     ('budget_v2_pricing_report_details','central_read.pricing_comparisons'),
     ('budget_v2_pricing_issuer_full_print','central_read.pricing_ok(c0.id,true)')
   ) required(name,fragment)
   where not exists(select from pg_proc p where p.pronamespace='public'::regnamespace
     and p.proname=required.name and strpos(p.prosrc,required.fragment)>0)
 ) then raise exception 'Unexpected report definition; review scope filters'; end if;
end
$patch$;

-- A separate export interface requires explicit read AND export capabilities.
-- Reuse the existing report RPCs (including ownership, membership and MFA).
create function public.budget_v2_scoped_export(p_portal text,p_company uuid default null,
 p_page integer default 0,p_after uuid default null,p_view text default 'outstanding')
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare data jsonb; filtered jsonb; cursor_id text;
begin
 if not central_read.managed(p_portal) or p_page is null or p_page not between 0 and 100000 then
   raise exception 'Export unavailable' using errcode='42501';
 end if;
 if p_portal='pras' then
   data:=public.budget_v2_pras_payment_report_by(p_company,p_view,null,null,p_page,'all','');
   select jsonb_agg(x order by n) into filtered
     from jsonb_array_elements(data) with ordinality r(x,n)
     where n<=25 and central_read.draft_ok((x->>'id')::uuid,true);
   if jsonb_array_length(data)>25 then cursor_id:=(p_page+1)::text; end if;
 elsif p_portal='budget' then
   perform project_budget_live.require_member();
   select jsonb_build_object('records',coalesce(jsonb_agg(project_budget_live.pack(b) order by b.id),'[]'::jsonb))
   into data from (
     select * from project_budget_live.budgets t
     where t.stage<>'archived' and (p_after is null or t.id>p_after)
       and central_read.budget_ok(t.source_order_id,t.department_ids,true)
     order by t.id limit 50
   ) b;
   filtered:=data->'records';
   if jsonb_array_length(filtered)=50 then cursor_id:=filtered->49->>'id'; end if;
 elsif p_portal='pricing' then
   data:=public.budget_v2_pricing_my_comparisons();
   select jsonb_agg(x order by n) into filtered from jsonb_array_elements(data) with ordinality r(x,n)
    where central_read.pricing_ok((x->>'id')::bigint,true);
 else
   raise exception 'Unknown export' using errcode='22023';
 end if;
 return jsonb_build_object('records',coalesce(filtered,'[]'::jsonb),'next',cursor_id);
end;
$$;
revoke all on all functions in schema central_read from public,anon,authenticated;
revoke all on all tables in schema central_read from public,anon,authenticated;
revoke all on function public.budget_v2_scoped_export(text,uuid,integer,uuid,text) from public,anon,authenticated;
grant execute on function public.budget_v2_scoped_export(text,uuid,integer,uuid,text) to authenticated;
