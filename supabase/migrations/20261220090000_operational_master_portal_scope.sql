begin;
create table workspace_org_private.operational_master_portal_grants(
 member uuid not null references budget_v2.members(user_id) on delete cascade,
 company_id uuid not null,
 enabled boolean not null default false,
 changed_by uuid not null,
 changed_at timestamptz not null default now(),
 primary key (member,company_id)
);
alter table workspace_org_private.operational_master_portal_grants enable row level security;
revoke all on workspace_org_private.operational_master_portal_grants from public,anon,authenticated;

create view workspace_org_private.operational_master_portal_scope as
select g.member,g.company_id
from workspace_org_private.operational_master_portal_grants g
join pras_private.master_user_grants p using(member)
join budget_v2.members m on m.user_id=g.member
join workspace_org_private.employee_home_org h on h.user_id=g.member and h.company_id=g.company_id
where p.enabled and g.enabled and m.active and not m.system_admin
 and not coalesce(m.finance_admin,false) and m.removed_at is null;
revoke all on workspace_org_private.operational_master_portal_scope from public,anon,authenticated;

create or replace view pras_private.central_effective as
WITH manual AS (
         SELECT n.member,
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
                          WHERE b.member = n.member AND b.path = array_to_string((string_to_array(n.path, '/'::text))[1:i.i], '/'::text)))))
        )
 SELECT m.member,
    m.path,
    m.company_id,
    m.department_id,
    m.portal
   FROM manual m
  WHERE NOT (m.portal = 'pras'::text AND (split_part(m.path, '/'::text, 4) = ANY (ARRAY['finance'::text, 'final'::text])) AND (EXISTS ( SELECT 1
           FROM pras_private.master_user_grants g
          WHERE g.member = m.member AND g.enabled)))
  AND NOT (m.portal='budget' AND split_part(m.path,'/',4)='approver' AND EXISTS (
    SELECT 1 FROM workspace_org_private.operational_master_portal_scope x WHERE x.member=m.member AND x.company_id=m.company_id))
UNION
 SELECT g.member,
    (((((c.company_id::text || '/'::text) || c.department_id::text) || '/pras/'::text) || leaf.role_code) || '/'::text) || leaf.permission_code AS path,
    c.company_id,
    c.department_id::text AS department_id,
    'pras'::text AS portal
   FROM pras_private.master_user_grants g
     JOIN budget_v2.members m ON m.user_id = g.member
     CROSS JOIN pras_private.payment_company_departments c
     CROSS JOIN ( VALUES ('creator'::text,'add'::text), ('creator'::text,'edit'::text), ('creator'::text,'delete'::text), ('manager'::text,'review'::text), ('project'::text,'review'::text), ('bank'::text,'upload'::text), ('bank'::text,'proof'::text), ('treasury'::text,'add'::text), ('treasury'::text,'edit'::text), ('cash'::text,'add'::text), ('cash'::text,'edit'::text), ('cash'::text,'delete'::text), ('accounting'::text,'post'::text), ('report'::text,'read'::text), ('report'::text,'export'::text)) leaf(role_code, permission_code)
  WHERE g.enabled AND m.active AND NOT m.system_admin AND NOT COALESCE(m.finance_admin, false) AND m.removed_at IS NULL AND c.active
union
select g.member,p.path,c.company_id,c.department_id,c.portal
from workspace_org_private.operational_master_portal_scope g
join pras_private.central_portal_departments c on c.company_id=g.company_id and c.portal='budget'
join workspace_org_private.company_departments cd on cd.company_id=c.company_id
join pras_private.departments d on d.id::text=c.department_id and d.shared_id=cd.shared_department_id
cross join (values ('entry','add'),('entry','edit'),('entry','submit'),
 ('reviewer','review'),('reviewer','return'),('procurement_manager','review_second'),('procurement_manager','return'),
 ('report','read'),('report','export'),('actuals','enter')) duty(role_code,permission_code)
join pras_private.central_paths p
 on p.path=concat_ws('/',c.company_id,c.department_id,'budget',duty.role_code,duty.permission_code) and p.depth=5;

create or replace view workspace_org_private.pricing_effective_assignments as
SELECT g.member,
    g.company_id,
    g.shared_department_id AS department_id,
    c.path,
    c.role_code,
    c.permission_code,
    c.company,
    c.department
   FROM workspace_org_private.pricing_assignment_grants g
     JOIN workspace_org_private.pricing_assignment_choices c USING (company_id, shared_department_id, role_code, permission_code)
     JOIN budget_v2.members m ON m.user_id = g.member AND m.active AND NOT m.system_admin AND m.removed_at IS NULL
where not (g.role_code='approver' and exists (select 1 from workspace_org_private.operational_master_portal_scope x
 where x.member=g.member and x.company_id=g.company_id))
union
select g.member,c.company_id,c.shared_department_id as department_id,c.path,c.role_code,c.permission_code,c.company,c.department
from workspace_org_private.operational_master_portal_scope g
join workspace_org_private.pricing_assignment_choices c on c.company_id=g.company_id
join workspace_org_private.company_departments cd on cd.company_id=c.company_id and cd.shared_department_id=c.shared_department_id
where (c.role_code,c.permission_code) in (
 ('entry','add'),('entry','edit'),('entry','delete'),('entry','submit'),('entry','issue'),('entry','read'),('entry','export'),
 ('reviewer','review'),('reviewer','return'),('reviewer','technical_review'),('reviewer','read'),('reviewer','export'),
 ('project_manager','technical_review'));
create table workspace_org_private.operational_master_portal_grant_events(
 id bigint generated always as identity primary key,
 member uuid not null, company_id uuid not null, enabled boolean not null,
 actor_id uuid not null, changed_at timestamptz not null default now()
);
alter table workspace_org_private.operational_master_portal_grant_events enable row level security;
revoke all on workspace_org_private.operational_master_portal_grant_events from public,anon,authenticated;

create function public.budget_v2_operational_master_portals_read(p_user uuid)
returns jsonb language plpgsql stable security definer set search_path='' as $master$
declare co uuid; available boolean; enabled boolean;
begin
 perform budget_v2.require_workspace_system_admin();
 select h.company_id into co
 from workspace_org_private.employee_home_org h join budget_v2.members m on m.user_id=h.user_id
 where h.user_id=p_user and m.active and not m.system_admin and not coalesce(m.finance_admin,false)
   and m.removed_at is null and h.user_id<>auth.uid();
 if not found then return jsonb_build_object('available',false,'enabled',false); end if;
 select exists(select 1 from pras_private.master_user_grants p where p.member=p_user and p.enabled)
   into available;
 select coalesce(g.enabled,false) into enabled from workspace_org_private.operational_master_portal_grants g
 where g.member=p_user and g.company_id=co;
 return jsonb_build_object('company_id',co,'available',available,'enabled',coalesce(enabled,false));
end $master$;

create function public.budget_v2_operational_master_portals_save(p_user uuid,p_company uuid,p_enabled boolean,p_expected boolean)
returns jsonb language plpgsql security definer set search_path='' as $master$
declare prior jsonb;
begin
 perform budget_v2.require_workspace_system_admin();
 perform 1 from budget_v2.members where user_id=p_user and user_id<>auth.uid() and active
  and not system_admin and not coalesce(finance_admin,false) and removed_at is null for update;
 if not found or p_company is null or p_enabled is null or p_expected is null then
  raise exception 'Select an active, separate PRAS Master account' using errcode='42501';
 end if;
 prior:=public.budget_v2_operational_master_portals_read(p_user);
 if (prior->>'company_id')::uuid is distinct from p_company
  or (prior->>'enabled')::boolean is distinct from p_expected then
  raise exception 'Account scope changed. Reload user details.' using errcode='40001';
 end if;
 if p_enabled and ((prior->>'available')::boolean is not true or exists (
   select 1 from pras_private.central_effective e
   where e.member=p_user and e.company_id=p_company and e.portal='budget' and split_part(e.path,'/',4)='approver')
   or exists (select 1 from workspace_org_private.pricing_assignment_grants g
   where g.member=p_user and g.company_id=p_company and g.role_code='approver')) then
  raise exception 'Operational coverage requires PRAS Master and no Finance role' using errcode='23514';
 end if;
 if p_enabled=p_expected then return prior; end if;
 insert into workspace_org_private.operational_master_portal_grants(member,company_id,enabled,changed_by)
 values (p_user,p_company,p_enabled,auth.uid())
 on conflict(member,company_id) do update set enabled=excluded.enabled,changed_by=excluded.changed_by,changed_at=now();
 insert into workspace_org_private.operational_master_portal_grant_events(member,company_id,enabled,actor_id)
 values (p_user,p_company,p_enabled,auth.uid());
 return public.budget_v2_operational_master_portals_read(p_user);
end $master$;
revoke all on function public.budget_v2_operational_master_portals_read(uuid),
 public.budget_v2_operational_master_portals_save(uuid,uuid,boolean,boolean) from public,anon;
grant execute on function public.budget_v2_operational_master_portals_read(uuid),
 public.budget_v2_operational_master_portals_save(uuid,uuid,boolean,boolean) to authenticated;
commit;

