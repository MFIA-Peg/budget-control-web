-- Shared directory: retain stable branch IDs, source department names from Shared Data.
create view budget_v2.shared_companies as select id,code,name from pras_private.companies;
revoke all on budget_v2.shared_companies from public,anon,authenticated;
create or replace view pras_private.central_centers as
 select distinct c.id company_id,c.name company,d.id::text department_id,sd.name department
 from budget_v2.shared_companies c join pras_private.cost_centers cc on cc.company_id=c.id
 join pras_private.departments d on d.id=cc.department_id
 join budget_v2.departments sd on sd.id=d.shared_id;

create function public.budget_v2_shared_companies() returns jsonb language plpgsql security definer set search_path='' as $$
begin
 perform pras_private.require_functional_admin();
 return (select coalesce(jsonb_agg(jsonb_build_array(code,name) order by name,id),'[]') from budget_v2.shared_companies);
end $$;
revoke all on function public.budget_v2_shared_companies() from public,anon;
grant execute on function public.budget_v2_shared_companies() to authenticated;

create function pras_private.pras_tree_catalog() returns jsonb language sql immutable set search_path='' as $$
 select '{"title":"إدارة المدفوعات · PRAS","roles":{"treasury":["مسؤول الخزينة","add","edit"],"bank":["مسؤول البنوك","upload","proof"],"creator":["مسؤول المشتريات","add","edit","delete"],"manager":["مدير القسم","review"],"project":["مدير المشروع","review"],"finance":["المدير المالي","approve"],"final":["المعمّد النهائي","approve"],"procurement":["مدير المشتريات","review"],"cash":["أمين العهدة","add","edit","delete"],"accounting":["المحاسب","post"],"report":["عرض التقارير","read","export"]}}'::jsonb
$$;
revoke all on function pras_private.pras_tree_catalog() from public,anon,authenticated;
create function project_budget_live.budget_tree_catalog() returns jsonb language sql immutable set search_path='' as $$
 select '{"title":"الموازنة","roles":{"entry":["مدخل بيانات","add","edit","delete"],"reviewer":["مراجع","review","return"],"approver":["المعتمد النهائي","approve"],"report":["عرض التقارير","read","export"]}}'::jsonb
$$;
revoke all on function project_budget_live.budget_tree_catalog() from public,anon,authenticated;
create function budget_v2.pricing_tree_catalog() returns jsonb language sql immutable set search_path='' as $$
 select '{"title":"تسعير المشتريات","roles":{"reviewer":["مراجع","review","return"],"issuer":["منشئ أوامر الشراء","issue"],"entry":["مدخل بيانات","add","edit","delete"],"approver":["المعتمد النهائي","approve"],"report":["عرض التقارير","read","export"]}}'::jsonb
$$;
revoke all on function budget_v2.pricing_tree_catalog() from public,anon,authenticated;
create or replace function pras_private.central_catalog() returns jsonb language sql immutable set search_path='' as $$
 select jsonb_build_object('catalog',jsonb_build_object('pras',pras_private.pras_tree_catalog(),
 'budget',project_budget_live.budget_tree_catalog(),'pricing',budget_v2.pricing_tree_catalog()),
 'labels','{"add":"إضافة","edit":"تعديل","delete":"حذف","review":"قبول المراجعة","approve":"اعتماد نهائي","post":"تسجيل القيد","upload":"رفع التحويل","proof":"إرفاق الإثبات","issue":"إنشاء أمر شراء","return":"إرجاع","export":"تصدير","read":"قراءة"}'::jsonb)
$$;

-- Explicit crosswalk only. Independent legacy numeric IDs are never joined by coincidence.
create table budget_dashboard_private.project_center(
 project_id bigint primary key references budget_control.projects(id),
 center_id uuid not null references pras_private.cost_centers(id)
);
alter table budget_dashboard_private.project_center enable row level security;
revoke all on budget_dashboard_private.project_center from public,anon,authenticated;
create function budget_dashboard_private.in_scope(pid bigint,act text default 'view')
returns boolean language sql stable set search_path='' as $$
 select exists(
 select from budget_dashboard_private.project_center x
 join pras_private.cost_centers cc on cc.id=x.center_id
 join pras_private.departments d on d.id=cc.department_id
 join budget_v2.departments sd on sd.id=d.shared_id
 join budget_dashboard_private.allowed_users u on u.user_id=auth.uid()
 where x.project_id=pid and budget_v2.can_access_budget_department(sd.id,'view')
 and central_read.allowed(cc.company_id,d.id,'budget',false)
 and (central_read.managed('budget') or not exists (
   select from pras_private.cost_centers other where other.department_id=d.id and other.company_id<>cc.company_id))
 and (act='view' or (budget_v2.can_access_budget_department(sd.id,act)
 and (not central_read.managed('budget') or exists(
 select from pras_private.central_effective e where e.member=u.user_id and e.company_id=cc.company_id
 and e.department_id=d.id::text and e.portal='budget' and split_part(e.path,'/',4)='entry'
 and split_part(e.path,'/',5)=act)))))
$$;
revoke all on function budget_dashboard_private.in_scope(bigint,text) from public,anon,authenticated;

-- Preserve existing function owners, editor checks and validation. Abort on definition drift.
do $patch$
declare src text;
begin
 src:=replace(pg_get_functiondef('budget_dashboard_private.read_projects()'::regprocedure),chr(13),'');
 if cardinality(string_to_array(src,$old$LEFT JOIN order_totals AS o ON o.project_id = p.id$old$))<>2 then raise exception 'Unexpected read_projects() definition'; end if;
 src:=replace(src,$old$LEFT JOIN order_totals AS o ON o.project_id = p.id$old$,$new$LEFT JOIN order_totals AS o ON o.project_id = p.id WHERE budget_dashboard_private.in_scope(p.id)$new$);
 if cardinality(string_to_array(src,$old$d.name AS department,$old$))<>2 then raise exception 'Unexpected read_projects() definition'; end if;
 src:=replace(src,$old$d.name AS department,$old$,$new$(select sd.name from budget_dashboard_private.project_center x join pras_private.cost_centers cc on cc.id=x.center_id join pras_private.departments pd on pd.id=cc.department_id join budget_v2.departments sd on sd.id=pd.shared_id where x.project_id=p.id) AS department,$new$);
 execute src;
 src:=replace(pg_get_functiondef('budget_dashboard_private.manage_monthly_budget(text,jsonb)'::regprocedure),chr(13),'');
 if cardinality(string_to_array(src,$old$ORDER BY code) FROM budget_control.projects$old$))<>2 then raise exception 'Unexpected manage_monthly_budget(text,jsonb) definition'; end if;
 src:=replace(src,$old$ORDER BY code) FROM budget_control.projects$old$,$new$ORDER BY code) FROM budget_control.projects WHERE budget_dashboard_private.in_scope(id)$new$);
 if cardinality(string_to_array(src,$old$FROM budget_control.monthly_budget
            )$old$))<>2 then raise exception 'Unexpected manage_monthly_budget(text,jsonb) definition'; end if;
 src:=replace(src,$old$FROM budget_control.monthly_budget
            )$old$,$new$FROM budget_control.monthly_budget WHERE budget_dashboard_private.in_scope(project_id)
            )$new$);
 if cardinality(string_to_array(src,$old$WHERE id = v_project FOR UPDATE$old$))<>2 then raise exception 'Unexpected manage_monthly_budget(text,jsonb) definition'; end if;
 src:=replace(src,$old$WHERE id = v_project FOR UPDATE$old$,$new$WHERE id = v_project AND budget_dashboard_private.in_scope(id) FOR UPDATE$new$);
 if cardinality(string_to_array(src,$old$v_exists := FOUND;$old$))<>2 then raise exception 'Unexpected manage_monthly_budget(text,jsonb) definition'; end if;
 src:=replace(src,$old$v_exists := FOUND;$old$,$new$v_exists := FOUND; IF NOT budget_dashboard_private.in_scope(v_project,case when v_exists then 'edit' else 'add' end) THEN RAISE EXCEPTION 'Access denied' USING ERRCODE='42501'; END IF;$new$);
 execute src;
 src:=replace(pg_get_functiondef('budget_dashboard_private.manage_projects(text,jsonb)'::regprocedure),chr(13),'');
 if cardinality(string_to_array(src,$old$FROM budget_control.projects AS p$old$))<>2 then raise exception 'Unexpected manage_projects(text,jsonb) definition'; end if;
 src:=replace(src,$old$FROM budget_control.projects AS p$old$,$new$FROM budget_control.projects AS p WHERE budget_dashboard_private.in_scope(p.id)$new$);
 if cardinality(string_to_array(src,$old$FROM budget_control.departments AS d$old$))<>2 then raise exception 'Unexpected manage_projects(text,jsonb) definition'; end if;
 src:=replace(src,$old$FROM budget_control.departments AS d$old$,$new$FROM budget_control.departments AS d WHERE EXISTS (select from budget_control.projects sp where sp.department_id=d.id and budget_dashboard_private.in_scope(sp.id))$new$);
 if cardinality(string_to_array(src,$old$FROM budget_control.customers AS c$old$))<>2 then raise exception 'Unexpected manage_projects(text,jsonb) definition'; end if;
 src:=replace(src,$old$FROM budget_control.customers AS c$old$,$new$FROM budget_control.customers AS c WHERE EXISTS (select from budget_control.projects sp where sp.customer_id=c.id and budget_dashboard_private.in_scope(sp.id))$new$);
 if cardinality(string_to_array(src,$old$IF project_id IS NULL THEN$old$))<>2 then raise exception 'Unexpected manage_projects(text,jsonb) definition'; end if;
 src:=replace(src,$old$IF project_id IS NULL THEN$old$,$new$IF project_id IS NULL OR NOT budget_dashboard_private.in_scope(project_id,'edit') OR NOT EXISTS(select from budget_control.projects pp where pp.id=project_id and pp.department_id=v_department_id and pp.customer_id=v_customer_id) THEN RAISE EXCEPTION 'Unmapped project or denied' USING ERRCODE='42501'; END IF;
IF project_id IS NULL THEN$new$);
 execute src;
 src:=replace(pg_get_functiondef('budget_dashboard_private.import_monthly(jsonb,boolean)'::regprocedure),chr(13),'');
 if cardinality(string_to_array(src,$old$where code = btrim(r->>'project');$old$))<>2 then raise exception 'Unexpected import_monthly(jsonb,boolean) definition'; end if;
 src:=replace(src,$old$where code = btrim(r->>'project');$old$,$new$where code = btrim(r->>'project') and budget_dashboard_private.in_scope(id,'add') and budget_dashboard_private.in_scope(id,'edit');$new$);
 execute src;
end $patch$;
