begin;
create table if not exists pras_private.master_user_grants (
 member uuid primary key references budget_v2.members(user_id) on delete cascade,
 enabled boolean not null default false,
 changed_by uuid not null,
 changed_at timestamptz not null default now()
);
create table if not exists pras_private.master_user_grant_events(
 id bigint generated always as identity primary key, member uuid not null, enabled boolean not null,
 actor_id uuid not null, changed_at timestamptz not null default now()
);
revoke all on pras_private.master_user_grants,pras_private.master_user_grant_events from public,anon,authenticated;
alter table pras_private.master_user_grants enable row level security;
alter table pras_private.master_user_grant_events enable row level security;

create or replace view pras_private.central_effective as
with manual as (SELECT n.member,
    n.path,
    split_part(n.path, '/'::text, 1)::uuid AS company_id,
    split_part(n.path, '/'::text, 2) AS department_id,
    split_part(n.path, '/'::text, 3) AS portal
   FROM pras_private.central_nodes n
     JOIN pras_private.central_paths p USING (path)
     JOIN budget_v2.members m ON m.user_id = n.member
  WHERE p.depth = 5 AND m.active AND NOT m.system_admin AND m.removed_at IS NULL AND NOT (EXISTS ( SELECT
           FROM generate_series(1, 4) i(i)
          WHERE NOT (EXISTS ( SELECT
                   FROM pras_private.central_nodes b
                  WHERE b.member = n.member AND b.path = array_to_string((string_to_array(n.path, '/'::text))[1:i.i], '/'::text))))))
select m.member,m.path,m.company_id,m.department_id,m.portal from manual m
where not (m.portal='pras' and split_part(m.path,'/',4) in ('finance','final')
 and exists(select 1 from pras_private.master_user_grants g where g.member=m.member and g.enabled))
union
select g.member, c.company_id::text||'/'||c.department_id||'/pras/'||leaf.role_code||'/'||leaf.permission_code,
 c.company_id,c.department_id,c.portal
from pras_private.master_user_grants g join budget_v2.members m on m.user_id=g.member
cross join pras_private.central_portal_departments c
cross join (values
 ('creator','add'),('creator','edit'),('creator','delete'),
 ('manager','review'),('project','review'),
 ('bank','upload'),('bank','proof'),('treasury','add'),('treasury','edit'),
 ('cash','add'),('cash','edit'),('cash','delete'),('accounting','post'),
 ('report','read'),('report','export')
) leaf(role_code,permission_code)
where g.enabled and m.active and not m.system_admin and not coalesce(m.finance_admin,false) and m.removed_at is null and c.portal='pras';

create or replace function public.budget_v2_pras_master_user_read(p_user uuid)
returns boolean language plpgsql stable security definer set search_path='' as $$
begin
 perform budget_v2.require_workspace_system_admin();
 if not exists(select 1 from budget_v2.members where user_id=p_user and active and removed_at is null) then raise exception 'Invalid user' using errcode='42501'; end if;
 return coalesce((select enabled from pras_private.master_user_grants where member=p_user),false);
end; $$;
create or replace function public.budget_v2_pras_master_user_save(p_user uuid,p_enabled boolean,p_expected boolean)
returns boolean language plpgsql security definer set search_path='' as $$
declare target budget_v2.members%rowtype; prior boolean;
begin
 perform budget_v2.require_workspace_system_admin();
 select * into target from budget_v2.members where user_id=p_user and active and removed_at is null and user_id<>auth.uid() for update;
 if not found or target.system_admin or p_enabled is null or p_expected is null then raise exception 'Select an active, separate non-administrator user' using errcode='42501'; end if;
 prior:=coalesce((select enabled from pras_private.master_user_grants where member=p_user),false);
 if prior<>p_expected then raise exception 'Account changed. Reload user details.' using errcode='40001'; end if;
 if p_enabled and (coalesce(target.finance_admin,false)
  or exists(select 1 from pras_private.central_effective e where e.member=p_user and e.portal='pras' and split_part(e.path,'/',4) in ('finance','final'))
  or exists(select 1 from pras_private.beneficiary_review_roles r where r.user_id=p_user and r.role_code in ('finance','executive_first','executive_second')))
 then raise exception 'Master User must be a separate account without Finance or Final Approval' using errcode='23514'; end if;
 if prior=p_enabled then return prior; end if;
 insert into pras_private.master_user_grants(member,enabled,changed_by) values(p_user,p_enabled,auth.uid())
 on conflict(member) do update set enabled=excluded.enabled,changed_by=excluded.changed_by,changed_at=now();
 insert into pras_private.master_user_grant_events(member,enabled,actor_id) values(p_user,p_enabled,auth.uid());
 return p_enabled;
end; $$;
revoke all on function public.budget_v2_pras_master_user_read(uuid),public.budget_v2_pras_master_user_save(uuid,boolean,boolean) from public,anon;
grant execute on function public.budget_v2_pras_master_user_read(uuid),public.budget_v2_pras_master_user_save(uuid,boolean,boolean) to authenticated;
commit;