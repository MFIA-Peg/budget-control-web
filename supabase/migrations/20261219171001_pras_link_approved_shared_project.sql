-- Canonical approved Budget project to PRAS operational link; no new role grant.
create or replace function pras_private.link_approved_shared_project(p_company uuid,p_shared_department bigint,p_shared_project bigint)
returns boolean language plpgsql set search_path='' as $$
declare d bigint; matches integer; pid bigint; shared_proj budget_v2.projects%rowtype; customer_name text; actual_department bigint;
begin
 if auth.uid() is null then raise exception 'Authentication required' using errcode='42501';end if;
 select * into shared_proj from budget_v2.projects where id=p_shared_project and department_id=p_shared_department for update;
 if not found then raise exception 'Approved shared project and department do not match' using errcode='22023';end if;
 select count(*),min(a.department_id) into matches,d from pras_private.payment_company_departments a
 join pras_private.departments dep on dep.id=a.department_id
 where a.company_id=p_company and a.active and dep.shared_id=p_shared_department;
 if matches=0 then return false;end if;
 if matches<>1 then raise exception 'Ambiguous company/department mapping for PRAS' using errcode='42501';end if;
 select c.name into customer_name from budget_v2.customers c where c.id=shared_proj.customer_id;
 select p.id,p.department_id into pid,actual_department from pras_private.projects p where p.shared_id=p_shared_project for update;
 if not found then
  insert into pras_private.projects(shared_id,name,department_id,customer,start_date,end_date,status)
  values(p_shared_project,shared_proj.name,d,customer_name,shared_proj.start_date,shared_proj.end_date,shared_proj.status) returning id into pid;
 elsif actual_department is distinct from d then
  raise exception 'Existing PRAS project has a different owning department; no records moved' using errcode='42501';
 end if;
 if exists(select 1 from pras_private.payment_company_projects l where l.project_id=pid and (l.company_id<>p_company or l.department_id<>d)) then
  raise exception 'Existing PRAS project has a different company or department; no records moved' using errcode='42501';end if;
 update pras_private.projects set name=shared_proj.name,customer=customer_name,start_date=shared_proj.start_date,end_date=shared_proj.end_date,status=shared_proj.status where id=pid;
 insert into pras_private.project_departments(project_id,department_id) values(pid,d) on conflict do nothing;
 insert into pras_private.payment_company_projects(company_id,department_id,project_id) values(p_company,d,pid) on conflict do nothing;
 if found then insert into pras_private.native_payment_organization_events(company_id,department_id,project_id,action,actor_id)
 values(p_company,d,pid,'project_added',auth.uid());end if;
 return true;
end; $$;
revoke all on function pras_private.link_approved_shared_project(uuid,bigint,bigint) from public,anon,authenticated;
