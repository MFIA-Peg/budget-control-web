-- Make existing company departments eligible; never create an employee grant or a cost center.
do $f$
declare tenant uuid;
begin
 select id into strict tenant from budget_v2.shared_companies where name='Power Energy Gulf Company';
 if (select count(*) from workspace_org_private.company_departments where company_id=tenant)<>12
 or exists(select 1 from workspace_org_private.company_departments l
   left join pras_private.departments d on d.shared_id=l.shared_department_id
   where l.company_id=tenant group by l.shared_department_id having count(d.id)<>1)
 then raise exception 'Company directory changed; review the department scope';end if;
 -- Do not activate dormant grants by expanding the department registry.
 if exists(select 1 from pras_private.central_nodes n where split_part(n.path,'/',1)=tenant::text and split_part(n.path,'/',3) in ('budget','pras'))
 or exists(select 1 from pras_private.functional_assignments a join budget_v2.members m on m.user_id=a.user_id
   where m.active and not m.system_admin and m.removed_at is null and (a.company_id is null or a.company_id=tenant))
 or exists(select 1 from budget_v2.portal_department_permissions a join budget_v2.members m on m.user_id=a.user_id
   where m.active and not m.system_admin and m.removed_at is null and a.portal_code='budget'
   and (a.can_view or a.can_add or a.can_edit or a.can_delete or a.can_review or a.can_final_approve or a.can_export))
 or exists(select 1 from budget_v2.member_department_access a join budget_v2.members m on m.user_id=a.user_id
   where m.active and not m.system_admin and m.removed_at is null and a.can_view)
 then raise exception 'Existing assignments require separate review; no scope changed';end if;
 insert into pras_private.payment_company_departments(company_id,department_id,active)
 select l.company_id,d.id,true from workspace_org_private.company_departments l
 join pras_private.departments d on d.shared_id=l.shared_department_id where l.company_id=tenant
 on conflict (company_id,department_id) do update set active=true where not pras_private.payment_company_departments.active;
end
$f$;
-- Preserve the existing projections, then make Budget assignments independent
-- of whether a cost center has already been created for a directory department.
create or replace view pras_private.central_portal_departments as
 select distinct c.company_id,c.company,c.department_id,c.department,p.key as portal
 from pras_private.central_centers c cross join jsonb_each(pras_private.central_catalog()->'catalog') p(key,value)
 where p.key<>'pras'
 union
 select co.id,co.name,d.id::text,d.name,'pras'::text
 from pras_private.payment_company_departments pd
 join pras_private.companies co on co.id=pd.company_id
 join pras_private.departments d on d.id=pd.department_id
 where pd.active
 union
 select l.company_id,co.name,d.id::text,sd.name,'budget'::text
 from workspace_org_private.company_departments l
 join budget_v2.shared_companies co on co.id=l.company_id
 join budget_v2.departments sd on sd.id=l.shared_department_id
 join pras_private.departments d on d.shared_id=l.shared_department_id
 where co.name='Power Energy Gulf Company'
 and not exists(select 1 from pras_private.departments x where x.shared_id=d.shared_id and x.id<>d.id);
