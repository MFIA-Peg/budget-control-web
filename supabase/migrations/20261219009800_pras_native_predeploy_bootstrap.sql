-- Stage one: enable the new UI's native entry point before the Pages cutover.
-- Historical writes are not retired here: 20261219010000 runs only after the
-- new bundle is live and the release owner has verified the new entry point.
-- Native boot never invokes the historical center-based workspace. Only
-- the explicitly chosen historical view may call the old read endpoint.
create function public.budget_v2_pras_native_bootstrap()
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare administrative boolean:=pras_private.admin_state()='ready';
begin
  if not public.budget_v2_pras_access() then return jsonb_build_object('state','denied'); end if;
  if not pras_private.review_mfa_ok() then return jsonb_build_object('state','mfa_required'); end if;
  return jsonb_build_object('state','ready','administrator',administrative,'scoped_roles',true,
    'companies',coalesce((select jsonb_agg(jsonb_build_object('id',c.id,'code',c.code,'name',c.name) order by c.name,c.id)
      from pras_private.companies c where administrative or exists(
        select from pras_private.central_effective e where e.member=auth.uid() and e.company_id=c.id and e.portal='pras'
      ) or exists(select from pras_private.beneficiary_review_roles r where r.company_id=c.id and r.user_id=auth.uid())
    ),'[]'::jsonb));
end;
$$;
revoke all on function public.budget_v2_pras_native_bootstrap() from public,anon,authenticated;
grant execute on function public.budget_v2_pras_native_bootstrap() to authenticated;

create or replace function pras_private.require_payee_company(p_company uuid)
returns void language plpgsql stable set search_path='' as $$
begin
  if p_company is null or not public.budget_v2_pras_access() or not pras_private.review_mfa_ok()
    or not (pras_private.payee_bank_officer(p_company) or pras_private.requester_scope(p_company,null) or exists(
      select from pras_private.payment_company_departments cd
      where cd.company_id=p_company and cd.active and (
        pras_private.may_file_department_payment(p_company,cd.department_id,cd.department_id,null,'add')
        or pras_private.may_file_department_payment(p_company,cd.department_id,cd.department_id,null,'edit')
      )
    )) then raise exception 'Beneficiary access is required for this company' using errcode='42501'; end if;
end;
$$;


CREATE OR REPLACE FUNCTION public.budget_v2_pras_delete_admin_record(p_register text, p_id text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform pras_private.require_admin();
  if p_register='centers' then raise exception 'Historical PRAS dimensions are read only.' using errcode='42501'; end if;
  if p_id is null then raise exception 'Select a record' using errcode='22023'; end if;
  case p_register
    when 'companies' then
      perform 1 from pras_private.companies where id=p_id::uuid for update;
      if exists(select 1 from pras_private.fiscal_closure_events where company_id=p_id::uuid)
        or exists(select 1 from pras_private.approver_limit_events where company_id=p_id::uuid) then
        raise exception 'This company has financial control history and cannot be deleted' using errcode='23503';
      end if;
      delete from pras_private.companies where id=p_id::uuid;
    when 'centers' then
      delete from pras_private.cost_centers where id=p_id::uuid;
    when 'departments' then
      perform 1 from pras_private.departments where id=p_id::bigint for update;
      if exists(select 1 from pras_private.cost_centers where department_id=p_id::bigint)
        or exists(select 1 from pras_private.requester_departments where department_id=p_id::bigint) then
        raise exception 'This department is linked to PRAS cost centers or requester access' using errcode='23503';
      end if;
      delete from pras_private.departments where id=p_id::bigint;
    when 'projects' then
      perform 1 from pras_private.projects where id=p_id::bigint for update;
      if exists(select 1 from pras_private.project_cost_centers where project_id=p_id::bigint)
        or exists(select 1 from pras_private.payment_drafts where project_id=p_id::bigint) then
        raise exception 'This project is linked to PRAS cost centers or payment requests' using errcode='23503';
      end if;
      delete from pras_private.projects where id=p_id::bigint;
    else raise exception 'Invalid administration register' using errcode='22023';
  end case;
  if not found then raise exception 'This record is no longer available'; end if;
exception when foreign_key_violation then
  raise exception 'This record is linked or has history and cannot be deleted' using errcode='23503';
end;
$function$;
