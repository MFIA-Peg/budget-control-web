-- Native bank request lists never derive department or project from legacy fields.
create function public.budget_v2_pras_native_bank_workspace(p_page integer,p_view text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then
    raise exception 'Verified Payments access is required' using errcode='42501';
  end if;
  if p_page is null or p_page not between 0 and 100000 or p_view is null
    or p_view not in ('drafts','sent','returned') then
    raise exception 'Invalid payment workspace view' using errcode='22023';
  end if;
  return coalesce((
    select jsonb_agg(to_jsonb(q) order by q.updated_at desc,q.id) from (
      select d.id,d.version,d.purpose,d.due_date,d.amount::text,d.currency,d.updated_at,
        d.native_company_id as company_id,co.code as company_code,d.origin_department_id::text,
        d.charged_department_id::text,d.project_id::text,d.project_name,dep.name as department,
        d.beneficiary_id,d.bank_account_id,b.name as beneficiary_name,a.bank_name as payment_bank_name,
        a.last_four as payment_bank_last_four,d.payment_method,d.native_payment_kind as request_kind,
        case when d.native_payment_kind='payroll' then (
          select jsonb_agg(jsonb_build_object('department_id',a.department_id::text,'amount_sar',a.amount_sar::text)
            order by a.department_id)
          from pras_private.payroll_draft_allocations a where a.draft_id=d.id
        ) end as payroll_allocations,
        coalesce(s.status,'draft') as request_status,s.reference as request_reference,s.review_note as request_note,
        s.executive_approval_required,s.fx_total_sar::text,s.covered_liquidity_sar::text,
        e.executed_on,e.payment_reference as execution_reference,e.amount_sar::text as paid_sar,
        pras_private.payment_document_access(d.id) is not null as can_view_documents,
        s.status='paid' as can_view_proof,
        (s.status is null or s.status='returned') and case when d.native_payment_kind='payroll' then
          pras_private.native_payroll_draft_scope(d.id,d.native_company_id,d.origin_department_id,'edit')
          else pras_private.may_file_department_payment(
            d.native_company_id,d.origin_department_id,d.charged_department_id,d.project_id,'edit') end as editable,
        coalesce(to_jsonb(d)->>'native_payment_kind','direct')<>'payroll' and d.payment_method='bank_transfer'
          and (s.status is null or s.status='returned') and pras_private.may_file_department_payment(
          d.native_company_id,d.origin_department_id,d.charged_department_id,d.project_id,
          case when s.status is null then 'add' else 'edit' end) as can_submit
      from pras_private.payment_drafts d
      join pras_private.companies co on co.id=d.native_company_id
      left join pras_private.departments dep on dep.id=d.charged_department_id
      left join pras_private.payment_request_submissions s on s.draft_id=d.id and s.native_request
      left join pras_private.beneficiaries b on b.id=d.beneficiary_id and b.company_id=co.id
      left join pras_private.beneficiary_bank_accounts a on a.id=d.bank_account_id and a.beneficiary_id=b.id
      left join pras_private.payment_executions e on e.draft_id=d.id
      where d.created_by=auth.uid() and d.deleted_at is null
        and (d.native_payment_kind<>'payroll' or
          pras_private.native_payroll_draft_scope(d.id,d.native_company_id,d.origin_department_id,'add')
          or pras_private.native_payroll_draft_scope(d.id,d.native_company_id,d.origin_department_id,'edit'))
        and case p_view when 'drafts' then s.draft_id is null
          when 'returned' then s.status='returned'
          when 'sent' then s.draft_id is not null and s.status<>'returned' end
      order by d.updated_at desc,d.id limit 26 offset p_page*25
    ) q
  ),'[]'::jsonb);
end;
$$;
revoke all on function public.budget_v2_pras_native_bank_workspace(integer,text) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_native_bank_workspace(integer,text) to authenticated;

create function public.budget_v2_pras_native_bank_quote(p_id uuid)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
  d pras_private.payment_drafts%rowtype;
  status_now text;
begin
  select * into d from pras_private.payment_drafts
  where id=p_id and native_company_id is not null and created_by=auth.uid() and deleted_at is null;
  select s.status into status_now from pras_private.payment_request_submissions s where s.draft_id=p_id and s.native_request;
  if d.id is null or (status_now is not null and status_now<>'returned')
    or not pras_private.may_file_department_payment(d.native_company_id,d.origin_department_id,d.charged_department_id,
      d.project_id,case when status_now is null then 'add' else 'edit' end) then
    raise exception 'This native draft is unavailable' using errcode='42501';
  end if;
  return (select jsonb_build_object('id',q.id,'rate',q.sar_per_unit::text,'date',q.quote_date,
    'source',q.source_reference,'principal_sar',round(d.amount*q.sar_per_unit,2)::text)
    from pras_private.latest_payment_quote(d.native_company_id,d.currency) q);
end;
$$;
revoke all on function public.budget_v2_pras_native_bank_quote(uuid) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_native_bank_quote(uuid) to authenticated;

-- Department managers see read-only advisories for charged projects. It does
-- not grant approval or access to the project request, payee or attachments.
create function public.budget_v2_pras_department_project_budget_notices()
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then
    raise exception 'Verified Payments access is required' using errcode='42501';
  end if;
  return coalesce((
    select jsonb_agg(to_jsonb(q)-'submitted_at' order by q.submitted_at desc,q.reference) from (
      select s.reference,s.submitted_at,d.project_name as project,dep.name as department,adv.advisory
      from pras_private.payment_request_submissions s join pras_private.payment_drafts d on d.id=s.draft_id
      join pras_private.departments dep on dep.id=d.charged_department_id
      cross join lateral (
        select pras_private.native_payment_budget_advisory(s.company_id,d.charged_department_id,d.project_id,
          'operating',date_trunc('month',d.due_date::timestamp)::date,d.id,coalesce(s.fx_total_sar,d.amount)) as advisory
      ) adv
      where s.native_request and d.project_id is not null and d.deleted_at is null
        and s.status in ('pending_manager','pending_finance','pending_treasury','approved')
        and d.created_by<>auth.uid() and pras_private.native_payment_role(d,'manager',array['review'])
        and adv.advisory->>'state' in ('over_budget','missing_budget')
      order by s.submitted_at desc,s.reference limit 25
    ) q
  ),'[]'::jsonb);
end;
$$;
revoke all on function public.budget_v2_pras_department_project_budget_notices() from public,anon,authenticated;
grant execute on function public.budget_v2_pras_department_project_budget_notices() to authenticated;
