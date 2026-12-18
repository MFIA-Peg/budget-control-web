-- Only explicitly authorized budget entry branches may create a monthly project.
create function budget_dashboard_private.creation_centers()
returns table(id uuid,company text,department text,center text)
language sql stable set search_path='' as $$
 select cc.id,c.name::text,sd.name::text,(cc.code||' · '||cc.name)::text
 from pras_private.cost_centers cc
 join budget_v2.shared_companies c on c.id=cc.company_id
 join pras_private.departments d on d.id=cc.department_id
 join budget_v2.departments sd on sd.id=d.shared_id
 join budget_dashboard_private.project_editors ed on ed.user_id=auth.uid()
 where budget_v2.can_access_budget_department(sd.id,'view')
 and budget_v2.can_access_budget_department(sd.id,'add')
 and central_read.allowed(c.id,d.id,'budget',false)
 and exists(select from pras_private.central_effective e where e.member=auth.uid()
 and e.company_id=c.id and e.department_id=d.id::text and e.portal='budget'
 and split_part(e.path,'/',4)='entry' and split_part(e.path,'/',5)='add')
$$;
revoke all on function budget_dashboard_private.creation_centers() from public,anon,authenticated;

create function public.budget_dashboard_project_entry(p_project jsonb default null)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
 chosen record;
 dep bigint;
 cust bigint;
 pid bigint;
 start_on date:=nullif(p_project->>'planned_start_date','')::date;
 end_on date:=nullif(p_project->>'planned_end_date','')::date;
begin
 if p_project is null then
  return (select coalesce(jsonb_agg(to_jsonb(x) order by company,department,center),'[]')
          from budget_dashboard_private.creation_centers() x);
 end if;
 select * into chosen from budget_dashboard_private.creation_centers() x
 where x.id=(p_project->>'center_id')::uuid;
 if not found then raise exception 'Center unavailable' using errcode='42501'; end if;
 if nullif(btrim(p_project->>'code'),'') is null or nullif(btrim(p_project->>'name'),'') is null
 or (start_on is null)<>(end_on is null) or end_on<start_on then
  raise exception 'Invalid project' using errcode='22023';
 end if;
 select id into strict cust from budget_control.customers where name=btrim(p_project->>'customer');
 -- Legacy display dimension only. Authority always follows the explicit center ID.
 insert into budget_control.departments(name) values(chosen.department) on conflict(name) do nothing;
 select id into strict dep from budget_control.departments where name=chosen.department;
 insert into budget_control.projects(code,name,department_id,customer_id,project_type,planned_start_date,planned_end_date)
 values(btrim(p_project->>'code'),btrim(p_project->>'name'),dep,cust,p_project->>'project_type',start_on,end_on)
 returning id into pid;
 insert into budget_dashboard_private.project_center(project_id,center_id) values(pid,chosen.id);
 if not budget_dashboard_private.in_scope(pid,'add') then
  raise exception 'Project denied' using errcode='42501';
 end if;
 return jsonb_build_object('id',pid::text);
end $$;
revoke all on function public.budget_dashboard_project_entry(jsonb) from public,anon;
grant execute on function public.budget_dashboard_project_entry(jsonb) to authenticated;
