begin;
create or replace view pras_private.central_effective as WITH manual AS (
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
  WHERE g.enabled AND m.active AND NOT m.system_admin AND NOT COALESCE(m.finance_admin, false) AND m.removed_at IS NULL AND c.active;
create or replace function pras_private.master_company_scope(p_actor uuid,p_company uuid)
returns boolean language sql stable set search_path='' as $$
 select exists(select 1 from pras_private.master_user_grants g join budget_v2.members m on m.user_id=g.member
    where g.member=p_actor and g.enabled and m.active and not m.system_admin and not coalesce(m.finance_admin,false) and m.removed_at is null)
 and exists(select 1 from pras_private.payment_company_departments d where d.company_id=p_company and d.active)
$$;
revoke all on function pras_private.master_company_scope(uuid,uuid) from public,anon,authenticated;

create or replace function pras_private.central_opening_role(p_company uuid,p_role text,p_write boolean)
returns boolean language plpgsql stable set search_path='' as $$
begin
 if not coalesce(pras_private.review_mfa_ok() and (not p_write or pras_private.recent_review_totp()),false) then return false;end if;
 if pras_private.master_company_scope(auth.uid(),p_company) then return coalesce(p_role in ('bank','treasury'),false);end if;
 return exists(select 1 from pras_private.central_effective e
 join pras_private.payment_company_departments d on d.company_id=e.company_id and d.department_id::text=e.department_id and d.active
 where e.member=auth.uid() and e.company_id=p_company and e.portal='pras' and split_part(e.path,'/',4)=p_role
 and split_part(e.path,'/',5)=case p_role when 'treasury' then 'add' when 'finance' then 'approve' when 'bank' then 'upload' end);
end;$$;

create or replace function pras_private.cash_funding_actor_role(p_actor uuid,p_company uuid,p_role text)
returns boolean language plpgsql stable set search_path='' as $$
begin
 if pras_private.master_company_scope(p_actor,p_company) then return coalesce(p_role in ('bank','bank_proof','cash','accounting','treasury'),false);end if;
 return exists(select 1 from pras_private.central_effective e where e.member=p_actor and e.company_id=p_company and e.portal='pras'
   and split_part(e.path,'/',4)||'/'||split_part(e.path,'/',5)=case p_role when 'bank' then 'bank/upload' when 'bank_proof' then 'bank/proof' when 'final' then 'final/approve' when 'finance' then 'finance/approve' when 'cash' then 'cash/add' when 'accounting' then 'accounting/post' when 'treasury' then 'treasury/add' end);
end;$$;

create or replace function public.budget_v2_pras_access()
returns boolean language plpgsql stable security definer set search_path='' as $$
begin
 if exists(select 1 from pras_private.master_user_grants g join budget_v2.members m on m.user_id=g.member
  where g.member=auth.uid() and g.enabled and m.active and not m.system_admin and not coalesce(m.finance_admin,false) and m.removed_at is null
  and exists(select 1 from pras_private.payment_company_departments d where d.active)) then return true;end if;
 return exists(select from budget_v2.members m where m.user_id=auth.uid() and m.active and m.removed_at is null and
  (m.system_admin or exists(select from budget_v2.pras_portal_access legacy where legacy.user_id=m.user_id) or exists(
  select from pras_private.central_effective e join pras_private.payment_company_departments d on d.company_id=e.company_id
   and d.department_id::text=e.department_id and d.active where e.member=m.user_id and e.portal='pras')));
end;$$;
commit;