begin;
-- Preserve the full permission expressions, but avoid repeated SQL-function inlining/planning.
CREATE OR REPLACE FUNCTION pras_private.may_file_department_payment(p_company uuid, p_origin bigint, p_department bigint, p_project bigint, p_action text)
 RETURNS boolean
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
begin
 return pras_private.may_file_department_payment_strict(p_company,p_origin,p_department,p_project,p_action)
 OR coalesce(p_origin<>p_department AND p_action IN ('add','edit')
  AND public.budget_v2_pras_access() AND pras_private.review_mfa_ok()
  AND EXISTS (
    SELECT 1 FROM budget_v2.members m
    JOIN pras_private.payment_company_departments o ON o.company_id=p_company AND o.department_id=p_origin AND o.active
    JOIN pras_private.payment_company_departments t ON t.company_id=p_company AND t.department_id=p_department AND t.active
    JOIN pras_private.central_effective e ON e.member=m.user_id AND e.company_id=p_company AND e.department_id=p_origin::text AND e.portal='pras'
      AND e.path=p_company::text||'/'||p_origin::text||'/pras/creator/'||p_action
    WHERE m.user_id=auth.uid() AND m.active AND NOT m.system_admin AND NOT coalesce(m.finance_admin,false) AND m.removed_at IS NULL
      AND EXISTS (SELECT 1 FROM workspace_org_private.pricing_effective_assignments a
          JOIN workspace_org_private.pricing_assignment_grants g ON g.member=a.member AND g.company_id=a.company_id
             AND g.shared_department_id=a.department_id AND g.role_code=a.role_code AND g.permission_code=a.permission_code
          WHERE a.member=m.user_id AND a.company_id=p_company AND a.role_code='entry' AND a.permission_code='add')
      AND (p_project IS NULL OR EXISTS (SELECT 1 FROM pras_private.payment_company_projects x JOIN pras_private.projects p ON p.id=x.project_id
          WHERE x.company_id=p_company AND x.department_id=p_department AND x.project_id=p_project AND p.status IN ('planned','active')))
  ),false);
end;
$function$;

CREATE OR REPLACE FUNCTION pras_private.native_collection_role(c uuid, r text, a text)
 RETURNS boolean
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
begin
 return public.budget_v2_pras_access() and pras_private.review_mfa_ok()
 and exists(select from budget_v2.members m where m.user_id=auth.uid() and m.active and not m.system_admin and m.removed_at is null)
 and exists(select from pras_private.central_effective e join pras_private.payment_company_departments d
 on d.company_id=e.company_id and d.department_id::text=e.department_id and d.active
 where e.company_id=c and e.member=auth.uid() and e.portal='pras'
 and e.path=c::text||'/'||e.department_id||'/pras/'||r||'/'||a);
end;
$function$;

CREATE OR REPLACE FUNCTION pras_private.native_payment_role(p_draft pras_private.payment_drafts, p_role text, p_actions text[])
 RETURNS boolean
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
begin
 return p_draft.native_company_id is not null and public.budget_v2_pras_access()
    and pras_private.review_mfa_ok() and (
    case when p_role='procurement' then
      coalesce('review'=any(p_actions),false)
      and pras_private.procurement_manager_can_review(auth.uid(),p_draft.native_company_id,p_draft.charged_department_id)
    else exists(
      select from pras_private.central_effective e
      where e.member=auth.uid() and e.company_id=p_draft.native_company_id and e.portal='pras'
        and e.department_id=p_draft.charged_department_id::text
        and e.path=any(array(select p_draft.native_company_id::text||'/'||
          p_draft.charged_department_id::text||'/pras/'||p_role||'/'||action from unnest(p_actions) action))
    ) end);
end;
$function$;

CREATE OR REPLACE FUNCTION pras_private.requester_scope(p_company uuid, p_department bigint)
 RETURNS boolean
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
begin
 return exists (
    select 1 from budget_v2.members m where m.user_id=auth.uid() and m.active and m.removed_at is null
      and (m.system_admin
        or (pras_private.functional_managed() and public.budget_v2_pras_access()
          and pras_private.functional_allowed(p_company,p_department,null,'create',null,true))
        or (not pras_private.functional_managed() and exists (
        select 1 from pras_private.requester_departments r join budget_v2.pras_portal_access p on p.user_id=r.user_id
        where r.user_id=m.user_id and (p_company is null or r.company_id=p_company)
          and (p_department is null or r.department_id=p_department)
      )))
  );
end;
$function$;

CREATE OR REPLACE FUNCTION pras_private.native_interbank_role(c uuid, r text, a text)
 RETURNS boolean
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
begin
 return public.budget_v2_pras_access() and pras_private.review_mfa_ok()
 and exists(select from budget_v2.members m where m.user_id=auth.uid() and m.active
   and m.removed_at is null and not m.system_admin)
 and exists(select from pras_private.central_effective e
   join pras_private.payment_company_departments d on d.company_id=e.company_id and d.department_id::text=e.department_id and d.active
   where e.company_id=c and e.member=auth.uid() and e.portal='pras'
   and e.path=c::text||'/'||e.department_id||'/pras/'||r||'/'||a);
end;
$function$;
CREATE OR REPLACE FUNCTION pras_private.may_file_department_payment_strict(p_company uuid, p_origin bigint, p_department bigint, p_project bigint, p_action text)
 RETURNS boolean
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
begin
 return coalesce(p_action in ('add','edit') and public.budget_v2_pras_access() and pras_private.review_mfa_ok()
    and exists (
      select from budget_v2.members m
      join pras_private.payment_company_departments origin on origin.company_id=p_company
        and origin.department_id=p_origin and origin.active
      join pras_private.payment_company_departments target on target.company_id=p_company
        and target.department_id=p_department and target.active
      join pras_private.central_effective e on e.member=m.user_id and e.company_id=p_company
        and e.department_id=p_origin::text and e.portal='pras'
        and e.path=p_company::text||'/'||p_origin::text||'/pras/creator/'||p_action
      where m.user_id=auth.uid() and m.active and m.removed_at is null
        and (p_project is null or exists (
          select from pras_private.payment_company_projects a join pras_private.projects p on p.id=a.project_id
          where a.company_id=p_company and a.department_id=p_department and a.project_id=p_project
            and p.status in ('planned','active')
        ))
        and (p_origin=p_department or exists (
          select from pras_private.payment_filing_delegations g
          where g.member=m.user_id and g.company_id=p_company and g.origin_department_id=p_origin
            and g.charged_department_id=p_department and g.project_id is not distinct from p_project
        ))
    ),false);
end;
$function$;

-- Lightweight Home access checks: no expensive project catalog or operational data transfer.
create function public.budget_v2_workspace_home_discovery() returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare pricing jsonb:='{"can_enter":false}'; assigned jsonb:='[]'; legacy_shared boolean:=false; scoped_shared jsonb:='false'; pm boolean:=false; issuer boolean:=false; pras boolean:=false; budget boolean:=false; monitor boolean:=false;
begin
 perform budget_v2.require_operations_identity();
 begin pricing:=public.budget_v2_pricing_access(); exception when others then null; end;
 begin assigned:=public.budget_v2_my_pricing_assignments(); exception when others then null; end;
 begin legacy_shared:=public.budget_v2_shared_history_access(); exception when others then null; end;
 begin scoped_shared:=public.budget_v2_scoped_shared_data('access'); exception when others then null; end;
 begin pm:=public.budget_v2_pricing_project_manager_access(); exception when others then null; end;
 begin issuer:=public.budget_v2_pricing_line_inbox_access(); exception when others then null; end;
 begin pras:=public.budget_v2_pras_access(); exception when others then null; end;
 begin perform project_budget_live.workflow_actor_session();budget:=true; exception when others then null; end;
 begin monitor:=public.budget_v2_workflow_monitoring_access(); exception when others then null; end;
 return jsonb_build_array(pricing,assigned,legacy_shared,scoped_shared,pm,issuer,pras,budget,monitor);
end $$;
revoke all on function public.budget_v2_workspace_home_discovery() from public,anon,authenticated;
grant execute on function public.budget_v2_workspace_home_discovery() to authenticated;

-- No full worklist is needed when its actionable states have no rows.
-- Existing authorizations, row limits, and actionability logic remain unchanged.
do $patch$
declare f text; old text; replacement text;
begin
 f:=pg_get_functiondef('pras_private.personal_core_actionable_ids()'::regprocedure);
 old:='jsonb_array_elements(public.budget_v2_pras_central_opening_worklist())';
 replacement:='jsonb_array_elements(case when exists(select from pras_private.treasury_accounts a where a.status in (''pending_finance'',''returned'')) then public.budget_v2_pras_central_opening_worklist() else ''[]''::jsonb end)';
 if strpos(f,old)=0 then raise exception 'Opening count changed'; end if; f:=replace(f,old,replacement);
 old:='jsonb_array_elements(public.budget_v2_pras_balance_adjustment_workspace())';
 replacement:='jsonb_array_elements(case when exists(select from pras_private.balance_adjustments a where a.status in (''pending_finance'',''accounting_queue'')) then public.budget_v2_pras_balance_adjustment_workspace() else ''[]''::jsonb end)';
 if strpos(f,old)=0 then raise exception 'Adjustment count changed'; end if; execute replace(f,old,replacement);
 f:=pg_get_functiondef('pras_private.personal_final_bank_actionable_ids()'::regprocedure);
 old:='foreach lane in array';
 replacement:='if not exists(select from pras_private.payment_request_submissions s join pras_private.payment_drafts d on d.id=s.draft_id where s.native_request and s.single_external_bank_executive and s.bank_confirmed_at is not null and s.status=''approved'' and d.payment_method=''bank_transfer'' and d.deleted_at is null) then return; end if; foreach lane in array';
 if strpos(f,old)=0 then raise exception 'Final bank counter changed'; end if; execute replace(f,old,replacement);
end $patch$;
notify pgrst,'reload schema';
commit;
