CREATE OR REPLACE FUNCTION budget_v2.remove_member(p_user_id uuid)
 RETURNS text
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare
 actor_id uuid := auth.uid();
 removed_on timestamptz;
 keep_history boolean;
begin
 if actor_id is null or not exists (
  select 1 from auth.sessions s
  where s.user_id=actor_id and s.id::text=auth.jwt()->>'session_id'
    and (s.not_after is null or s.not_after>now())
 ) then
  raise exception 'Sign in again before removing a user' using errcode='42501';
 end if;

 perform 1 from budget_v2.members m
 where m.user_id=actor_id and m.active and m.system_admin
 for share;
 if not found then
  raise exception 'System Administrator permission required' using errcode='42501';
 end if;
 if p_user_id is null or p_user_id=actor_id then
  raise exception 'Choose another user. You cannot remove your own account';
 end if;

 select m.removed_at into removed_on from budget_v2.members m
 where m.user_id=p_user_id for update;
 if not found then
  return 'deleted';
 end if;
 if removed_on is not null then
  return 'retained_for_history';
 end if;

 -- Foreign keys guard the remaining operational records during the delete.
 -- Check older references without foreign keys and Storage object ownership explicitly.
 select
  exists(select 1 from budget_v2.budget_admin_audit where actor=p_user_id)
  or exists(select 1 from budget_v2.pricing_comparisons where p_user_id=any(reviewer_ids))
  or exists(select 1 from budget_v2.pricing_review_rounds where reviewer_id=p_user_id or finance_id=p_user_id)
  or exists(select 1 from budget_v2.pricing_line_routes where finance_actor=p_user_id)
  or exists(select 1 from budget_v2.pricing_line_route_events e where e.actor_id=p_user_id)
  -- Preserve distinct project-budget and shared master-data records that do not have a member foreign key.
  or exists(select 1 from project_budget_live.budgets where p_user_id in (created_by,submitted_by,reviewed_by,approved_by,procurement_reviewed_by,solo_finance_actor))
  or exists(select 1 from project_budget_live.master_requests where p_user_id in (created_by,department_reviewer,finance_reviewer))
  or exists(select 1 from workspace_org_private.finance_solo_grant_events where actor=p_user_id or member=p_user_id)
  or exists(select 1 from storage.objects where owner_id=p_user_id::text or owner=p_user_id)
 into keep_history;

 delete from budget_dashboard_private.allowed_users where user_id=p_user_id;
 delete from budget_dashboard_private.project_editors where user_id=p_user_id;

 if not keep_history then
  begin
   delete from budget_v2.members where user_id=p_user_id;
   delete from auth.users where id=p_user_id;
  exception when foreign_key_violation then
   keep_history:=true;
  end;
 end if;

 if keep_history then
  update budget_v2.members set active=false,removed_at=now() where user_id=p_user_id;
  update budget_v2.pricing_members set active=false where user_id=p_user_id;
  delete from budget_v2.member_department_access where user_id=p_user_id;
  delete from budget_v2.portal_department_permissions where user_id=p_user_id;
  delete from budget_v2.pricing_po_issuers where user_id=p_user_id;
  delete from budget_v2.pricing_project_managers where user_id=p_user_id;

  update auth.users set banned_until='9999-12-31 23:59:59+00'::timestamptz,updated_at=now() where id=p_user_id;
  delete from auth.sessions where user_id=p_user_id;
 end if;

 insert into budget_v2.budget_admin_audit(actor,action,original_lines)
 values(actor_id,'remove_member',jsonb_build_object(
  'user_id',p_user_id,'retained_for_history',keep_history));
 return case when keep_history then 'retained_for_history' else 'deleted' end;
end
$function$
;
