-- Additional authorization only. The existing RPC, RLS, ownership and
-- separation-of-duty checks still have to succeed. No portal grants are issued.
-- The first saved selection enrolls a member across all three portals. Keep
-- enrollment even after the last checkbox is cleared (no legacy fallback).
create table pras_private.central_managed (
  member uuid primary key references budget_v2.members(user_id)
);
alter table pras_private.central_managed enable row level security;
revoke all on pras_private.central_managed from public, anon, authenticated;

create function pras_private.enroll_central_member() returns trigger
language plpgsql security definer set search_path='' as $$
begin
  insert into pras_private.central_managed(member) values(new.member) on conflict do nothing;
  return new;
end;
$$;
create trigger central_enroll after insert on pras_private.central_nodes
for each row execute function pras_private.enroll_central_member();
insert into pras_private.central_managed select distinct member from pras_private.central_nodes
on conflict do nothing;

-- Never use a client-supplied company or infer a shared department by name
-- or by numeric coincidence. Multiple matches are not an authorization.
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
  if not exists(select from pras_private.central_managed where member=actor) then return; end if;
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
  if not exists(select from pras_private.central_managed where member=auth.uid()) then return null; end if;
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
  if not exists(select from pras_private.central_managed where member=auth.uid()) then return null; end if;
  if tg_table_name='pricing_review_rounds' then
    select project_id,department_id into project,department from budget_v2.pricing_comparisons
      where id=new.comparison_id;
    if tg_op='INSERT' then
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
create trigger central_pricing_review after insert or update of finance_outcome on budget_v2.pricing_review_rounds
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
  if not exists(select from pras_private.central_managed where member=auth.uid()) then return null; end if;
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
