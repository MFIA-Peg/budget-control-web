-- Keep central selections scoped. Never fan them out to legacy global grants.
create table pras_private.central_nodes (
  member uuid not null references budget_v2.members(user_id),
  path text not null,
  changed_by uuid not null,
  primary key(member,path)
);
alter table pras_private.central_nodes enable row level security;
revoke all on pras_private.central_nodes from public,anon,authenticated;

create function pras_private.central_catalog() returns jsonb
language sql immutable set search_path='' as $$
  select '{
 "catalog": {
  "pras": {
   "title": "إدارة المدفوعات · PRAS",
   "roles": {
    "treasury": [
     "مسؤول الخزينة",
     "add",
     "edit"
    ],
    "bank": [
     "مسؤول البنوك",
     "upload",
     "proof"
    ],
    "creator": [
     "مسؤول المشتريات",
     "add",
     "edit",
     "delete"
    ],
    "manager": [
     "مدير القسم",
     "review"
    ],
    "project": [
     "مدير المشروع",
     "review"
    ],
    "finance": [
     "المدير المالي",
     "approve"
    ],
    "final": [
     "المعمّد النهائي",
     "approve"
    ],
    "procurement": [
     "مدير المشتريات",
     "review"
    ],
    "cash": [
     "أمين العهدة",
     "add",
     "edit",
     "delete"
    ],
    "accounting": [
     "المحاسب",
     "post"
    ],
    "report": [
     "عرض التقارير",
     "read",
     "export"
    ]
   }
  },
  "pricing": {
   "title": "تسعير المشتريات",
   "roles": {
    "reviewer": [
     "مراجع",
     "review",
     "return"
    ],
    "issuer": [
     "منشئ أوامر الشراء",
     "issue"
    ],
    "entry": [
     "مدخل بيانات",
     "add",
     "edit",
     "delete"
    ],
    "approver": [
     "المعتمد النهائي",
     "approve"
    ],
    "report": [
     "عرض التقارير",
     "read",
     "export"
    ]
   }
  },
  "budget": {
   "title": "الموازنة",
   "roles": {
    "entry": [
     "مدخل بيانات",
     "add",
     "edit",
     "delete"
    ],
    "reviewer": [
     "مراجع",
     "review",
     "return"
    ],
    "approver": [
     "المعتمد النهائي",
     "approve"
    ],
    "report": [
     "عرض التقارير",
     "read",
     "export"
    ]
   }
  }
 },
 "labels": {
  "add": "إضافة",
  "edit": "تعديل",
  "delete": "حذف",
  "review": "قبول المراجعة",
  "approve": "اعتماد نهائي",
  "post": "تسجيل القيد",
  "upload": "رفع التحويل",
  "proof": "إرفاق الإثبات",
  "issue": "إنشاء أمر شراء",
  "return": "إرجاع",
  "export": "تصدير",
  "read": "قراءة"
 }
}'::jsonb
$$;

create view pras_private.central_centers as
 select distinct c.id company_id,c.name company,d.id::text department_id,d.name department
 from pras_private.companies c join pras_private.cost_centers cc on cc.company_id=c.id
 join pras_private.departments d on d.id=cc.department_id;

create view pras_private.central_paths as
 with leaves as (
   select array[c.company_id::text,c.department_id,p.key,r.key,a.value] parts
   from pras_private.central_centers c
   cross join jsonb_each(pras_private.central_catalog()->'catalog') p
   cross join lateral jsonb_each(p.value->'roles') r
   cross join lateral jsonb_array_elements_text(r.value - 0) a
 )
 select distinct array_to_string(parts[1:i],'/') path,i depth
 from leaves cross join generate_series(1,5) i;

-- Every ancestor must be explicitly present. Orphaned branches stay dormant.
create view pras_private.central_effective as
 select n.member,n.path,split_part(n.path,'/',1)::uuid company_id,
   split_part(n.path,'/',2) department_id,split_part(n.path,'/',3) portal
 from pras_private.central_nodes n join pras_private.central_paths p using(path)
 join budget_v2.members m on m.user_id=n.member
 where p.depth=5 and m.active and not m.system_admin and m.removed_at is null
 and not exists (
   select from generate_series(1,4) i where not exists (
     select from pras_private.central_nodes b where b.member=n.member
     and b.path=array_to_string((string_to_array(n.path,'/'))[1:i],'/')
   )
 );
revoke all on pras_private.central_centers,pras_private.central_paths,pras_private.central_effective from public,anon,authenticated;
revoke all on function pras_private.central_catalog() from public,anon,authenticated;

create function public.budget_v2_tree_read(p_user uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare target text; nodes jsonb;
begin
  perform pras_private.require_functional_admin();
  select display_name into target from budget_v2.members
   where user_id=p_user and user_id<>auth.uid() and active and not system_admin and removed_at is null;
  if not found then raise exception 'Invalid target' using errcode='42501'; end if;
  select coalesce(jsonb_agg(path order by path),'[]') into nodes
    from pras_private.central_nodes join pras_private.central_paths using(path) where member=p_user;
  return pras_private.central_catalog() || jsonb_build_object(
    'name',target,'keys',nodes,'version',md5(nodes::text),
    'centers',coalesce((select jsonb_agg(to_jsonb(c) order by company,company_id,department,department_id)
      from pras_private.central_centers c),'[]'));
end;
$$;

create function public.budget_v2_tree_save(p_user uuid,p_version text,p_edits jsonb)
returns jsonb language plpgsql security definer set search_path='' as $$
declare snapshot jsonb;
begin
  perform pras_private.require_functional_admin();
  perform 1 from budget_v2.members where user_id=p_user for update;
  snapshot := public.budget_v2_tree_read(p_user);
  if p_version is distinct from snapshot->>'version' then
    raise exception 'Reload changed assignments' using errcode='40001';
  end if;
  if jsonb_typeof(p_edits) is distinct from 'array' or jsonb_array_length(p_edits)=0
    or jsonb_array_length(p_edits)<>(select count(distinct e->>'path') from jsonb_array_elements(p_edits) e)
    or exists(select from jsonb_array_elements(p_edits) e
      left join pras_private.central_paths p on p.path=e->>'path'
      where p.path is null or jsonb_typeof(e->'checked') is distinct from 'boolean')
  then raise exception 'Invalid tree edits' using errcode='22023'; end if;
  delete from pras_private.central_nodes n using jsonb_array_elements(p_edits) e
    where n.member=p_user and n.path=e->>'path' and e->'checked'='false'::jsonb;
  insert into pras_private.central_nodes(member,path,changed_by)
    select p_user,e->>'path',auth.uid() from jsonb_array_elements(p_edits) e
    where e->'checked'='true'::jsonb on conflict do nothing;

  -- No combined entry/review/approval or approval/execution in one branch.
  if exists (
    select from pras_private.central_effective where member=p_user
    group by company_id,department_id,portal
    having count(distinct case
      when split_part(path,'/',4) in ('creator','entry','cash','treasury') then 'entry'
      when split_part(path,'/',5) in ('review','return') then 'review'
      when split_part(path,'/',5)='approve' then 'approve'
      when split_part(path,'/',4) in ('issuer','bank') then 'execution'
      when split_part(path,'/',4)='accounting' then 'posting' end)>1
  ) then raise exception 'Conflicting duties' using errcode='23514'; end if;
  return public.budget_v2_tree_read(p_user);
end;
$$;
revoke all on function public.budget_v2_tree_read(uuid),public.budget_v2_tree_save(uuid,text,jsonb) from public,anon,authenticated;
grant execute on function public.budget_v2_tree_read(uuid),public.budget_v2_tree_save(uuid,text,jsonb) to authenticated;

-- Read-only onboarding projection. No backfill or changes to existing grants.
create function public.budget_v2_pras_onboarding_status()
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  perform pras_private.require_admin();
  return (select coalesce(jsonb_agg(jsonb_build_object(
    'id', c.id, 'name', c.name,
    'departments', exists(select from pras_private.cost_centers cc
      where cc.company_id=c.id and cc.department_id is not null),
    'banks', exists(select from pras_private.treasury_accounts t
      where t.company_id=c.id and t.status='active'),
    'budgets', exists(select from pras_private.project_cost_centers pc
      join pras_private.cost_centers cc on cc.id=pc.cost_center_id
      where cc.company_id=c.id and pc.active),
    'roles', exists(select from pras_private.functional_roles where permissions<>'{}'::jsonb),
    'policy', exists(select from pras_private.payment_approval_policy_events e where e.company_id=c.id),
    'assigned', exists(select from pras_private.central_effective e
      join budget_v2.pras_portal_access p on p.user_id=e.member
      where e.company_id=c.id and e.portal='pras' and split_part(e.path,'/',4)<>'report')
      or exists(select from pras_private.functional_assignments a
      join budget_v2.members m on m.user_id=a.user_id
      join budget_v2.pras_portal_access p on p.user_id=m.user_id
      where a.company_id=c.id and m.active and m.removed_at is null and not m.system_admin
        and exists(select from pras_private.functional_roles r where r.id=a.role_id and r.permissions<>'{}'::jsonb))
  ) order by c.name,c.id),'[]'::jsonb) from pras_private.companies c);
end;
$$;
revoke all on function public.budget_v2_pras_onboarding_status() from public,anon,authenticated;
grant execute on function public.budget_v2_pras_onboarding_status() to authenticated;
