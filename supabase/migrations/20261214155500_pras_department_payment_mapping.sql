CREATE OR REPLACE FUNCTION pras_private.route_payment_to_manager()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare
  draft pras_private.payment_drafts%rowtype;
  candidates uuid[];
begin
  if new.status<>'pending_finance' then return new; end if;
  if tg_op='UPDATE' and old.status not in ('withdrawn','returned') then return new; end if;

  select * into strict draft from pras_private.payment_drafts where id=new.draft_id;
  if draft.payment_method='cash' then
    raise exception 'Cash payments must be submitted as one batch from the Cash Batches workspace' using errcode='22023';
  end if;
  if draft.project_id is null then
    select array_agg(distinct a.user_id) into candidates
    from pras_private.cost_centers cc
    join pras_private.functional_assignments a on a.company_id=cc.company_id
    join pras_private.functional_roles r on r.id=a.role_id and r.name='Department Manager'
    join budget_v2.members m on m.user_id=a.user_id
    where cc.id=draft.cost_center_id and a.company_id=new.company_id and a.project_id is null
      and (a.department_id is null or a.department_id=cc.department_id)
      and (a.unit_id is null or exists(
        select 1 from pras_private.management_unit_departments ud
        where ud.company_id=a.company_id and ud.unit_id=a.unit_id and ud.department_id=cc.department_id))
      and a.user_id<>draft.created_by and m.active and m.removed_at is null
      and (m.system_admin or exists(select 1 from budget_v2.pras_portal_access p where p.user_id=m.user_id));
    if candidates is null then
      select array_agg(a.manager_id) into candidates from pras_private.payment_line_managers a
      join budget_v2.members m on m.user_id=a.manager_id
      where a.company_id=new.company_id and a.requester_id=draft.created_by
        and m.active and m.removed_at is null and (m.system_admin or exists(
          select 1 from budget_v2.pras_portal_access p where p.user_id=m.user_id));
    end if;
  else
    select array_agg(a.user_id) into candidates from budget_v2.pricing_project_managers a
    join budget_v2.members m on m.user_id=a.user_id
    where a.project_id=draft.project_id and a.user_id<>draft.created_by
      and m.active and m.removed_at is null and (m.system_admin or exists(
        select 1 from budget_v2.pras_portal_access p where p.user_id=m.user_id));
  end if;
  if cardinality(candidates) is distinct from 1 or candidates[1]=auth.uid() then
    raise exception 'Assign one independent active manager with Payments access before submitting this request' using errcode='22023';
  end if;

  new.status:='pending_manager';
  new.manager_id:=candidates[1];
  new.manager_approved_at:=null;
  new.bank_operation:=null;
  new.bank_beneficiary_name:=null;
  return new;
end;
$function$;

-- Link existing managed departments to the payment workflow without setting any spending limits.
insert into pras_private.cost_centers(company_id,department_id,department_name,code,name,created_by)
select distinct on (a.company_id,d.id) a.company_id,d.id,d.name,
  case when length(d.id::text)<=12 then 'DEP-'||d.id else 'D-'||upper(substr(md5(d.id::text),1,12)) end,
  d.name,coalesce(a.changed_by,a.user_id)
from pras_private.functional_assignments a
join pras_private.functional_roles r on r.id=a.role_id and r.name='Department Manager'
join budget_v2.departments d on d.id=a.department_id
join budget_v2.members m on m.user_id=a.user_id
where a.project_id is null and m.active and m.removed_at is null
  and (m.system_admin or exists(select 1 from budget_v2.pras_portal_access p where p.user_id=m.user_id))
  and (a.unit_id is null or exists(
    select 1 from pras_private.management_unit_departments ud
    where ud.company_id=a.company_id and ud.unit_id=a.unit_id and ud.department_id=d.id))
  and not exists(select 1 from pras_private.cost_centers c where c.company_id=a.company_id and c.department_id=d.id)
order by a.company_id,d.id,a.changed_at desc,a.id
on conflict(company_id,code) do nothing;
