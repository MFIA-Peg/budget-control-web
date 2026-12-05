alter table budget_v2.members
 add column removed_at timestamptz,
 add constraint removed_member_inactive check (removed_at is null or not active);

CREATE OR REPLACE FUNCTION public.budget_v2_members()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare out_json jsonb;
begin
 if not exists(select 1 from budget_v2.members where user_id=auth.uid() and active and (finance_admin or system_admin)) then
  raise exception 'Finance manager or system administrator permission required' using errcode='42501';
 end if;
 select coalesce(jsonb_agg(
  jsonb_build_object(
   'user_id',m.user_id,'username',coalesce(m.username,m.display_name),'display_name',m.display_name,'email',u.email,
   'active',m.active,'finance_admin',m.finance_admin,'system_admin',m.system_admin,'role_code',m.role_code,'self',m.user_id=auth.uid(),
   'budget_portal',m.active and (m.finance_admin or m.role_code<>'restricted'),
   'pricing_portal',m.active and coalesce(p.active and p.can_read and exists(select 1 from budget_v2.member_department_access a where a.user_id=m.user_id and a.can_view),false),
   'pricing_permissions',jsonb_build_object(
    'can_enter',coalesce(p.can_enter,false),'can_read',coalesce(p.can_read,false),'can_add',coalesce(p.can_add,false),
    'can_edit',coalesce(p.can_edit,false),'can_delete',coalesce(p.can_delete,false),'can_review',coalesce(p.can_review,false),'can_approve',coalesce(p.can_approve,false)
   ),
   'departments',(select coalesce(jsonb_agg(jsonb_build_object(
      'department_id',d.id,'department_name',d.name,'role_code',a.role_code,'can_view',a.can_view,
      'can_add',a.can_add,'can_edit',a.can_edit,'can_delete',a.can_delete,'can_review',a.can_review,
      'can_final_approve',a.can_final_approve,'can_export',a.can_export
   ) order by d.name),'[]'::jsonb) from budget_v2.member_department_access a join budget_v2.departments d on d.id=a.department_id where a.user_id=m.user_id)
  ) order by coalesce(m.username,m.display_name),u.email),'[]'::jsonb)
 into out_json
 from budget_v2.members m join auth.users u on u.id=m.user_id
 left join budget_v2.pricing_members p on p.user_id=m.user_id
 where m.removed_at is null;
 return out_json;
end
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_set_member_access(p_email text, p_name text, p_active boolean, p_finance boolean, p_system boolean, p_role text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare actor uuid:=auth.uid(); target uuid; old_active boolean; old_system boolean; admin_count int;
begin
 if not exists(select 1 from budget_v2.members where user_id=actor and active and (finance_admin or system_admin)) then
  raise exception 'Finance manager or system administrator permission required' using errcode='42501';
 end if;
 if nullif(btrim(p_name),'') is null or p_active is null or p_finance is null or p_system is null
  or p_role not in ('restricted','data_entry','reviewer','approver','report_viewer') then
  raise exception 'Provide a name, status, valid role and administrator settings';
 end if;
 select id into strict target from auth.users where lower(email)=lower(btrim(p_email)) and email_confirmed_at is not null;
 select active,system_admin into old_active,old_system from budget_v2.members where user_id=target;
 if exists(select 1 from budget_v2.members where user_id=target and removed_at is not null) then
  raise exception 'This user was removed and is retained for history';
 end if;
 if target=actor and (not p_active or (old_system and not p_system)) then
  raise exception 'You cannot remove or downgrade your own administrator access';
 end if;
 if old_active and old_system and (not p_active or not p_system) then
  select count(*) into admin_count from budget_v2.members where active and system_admin;
  if admin_count<=1 then raise exception 'At least one active system administrator must remain'; end if;
 end if;
 insert into budget_v2.members(user_id,display_name,username,active,finance_admin,system_admin,role_code)
 values(target,btrim(p_name),btrim(p_name),p_active,p_finance,p_system,p_role)
 on conflict(user_id) do update set display_name=excluded.display_name,username=excluded.username,active=excluded.active,
 finance_admin=excluded.finance_admin,system_admin=excluded.system_admin,role_code=excluded.role_code;
exception when no_data_found then raise exception 'No verified Supabase account matches that email';
 when too_many_rows then raise exception 'More than one verified account matches that email';
end
$function$;

create function budget_v2.remove_member(p_user_id uuid)
returns text
language plpgsql
set search_path to ''
as $function$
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
$function$;

revoke all on function budget_v2.remove_member(uuid) from public,anon,authenticated,service_role;

create function public.budget_v2_remove_member(p_user_id uuid)
returns text
language sql
security definer
set search_path to ''
as $function$
 select budget_v2.remove_member(p_user_id);
$function$;

revoke all on function public.budget_v2_remove_member(uuid) from public,anon,service_role;
grant execute on function public.budget_v2_remove_member(uuid) to authenticated;
