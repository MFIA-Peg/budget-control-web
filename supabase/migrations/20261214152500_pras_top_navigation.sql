create function public.budget_v2_pras_role_navigation_access()
returns boolean
language sql stable security definer set search_path='' as $$
  select public.budget_v2_pras_access() and pras_private.review_mfa_ok()
    and (exists(select 1 from budget_v2.members m
      where m.user_id=auth.uid() and m.active and m.removed_at is null and m.finance_admin)
      or exists(select 1 from pras_private.beneficiary_review_roles r
        where r.user_id=auth.uid() and r.role_code='finance'))
$$;

create function public.budget_v2_pras_finance_stage_overview(p_company uuid,p_stage text)
returns jsonb
language plpgsql stable security definer set search_path='' as $$
begin
  if p_company is null or not public.budget_v2_pras_role_navigation_access()
    or (pras_private.admin_state()<>'ready' and not exists(
      select 1 from pras_private.beneficiary_review_roles r
      where r.company_id=p_company and r.user_id=auth.uid() and r.role_code='finance'))
  then
    raise exception 'Finance oversight is unavailable for this company' using errcode='42501';
  end if;
  if p_stage is null or p_stage not in (
    'project/review','department/review','initial/queue','initial/authorization','handoff/incoming','handoff/sent',
    'cash/cash','final/queue','accounting/audit','accounting/posting','accounting/records'
  ) then
    raise exception 'Select a payment stage' using errcode='22023';
  end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.date,q.reference) from (
    select * from (
      select s.reference,d.purpose as title,d.currency,d.amount::text as amount,
        coalesce(s.scheduled_payment_on,d.due_date) as date
      from pras_private.payment_request_submissions s
      join pras_private.payment_drafts d on d.id=s.draft_id
      left join pras_private.bank_accounting_review a on a.draft_id=d.id
      where s.company_id=p_company and d.deleted_at is null and d.payment_method='bank_transfer'
        and pras_private.functional_draft_allowed(d.id)
        and case p_stage
          when 'project/review' then s.status='pending_manager' and d.project_id is not null
          when 'department/review' then s.status='pending_manager' and d.project_id is null
          when 'initial/queue' then s.status='pending_finance'
          when 'initial/authorization' then s.status='approved' and s.treasury_handoff_at is not null and s.bank_confirmed_at is null
          when 'handoff/incoming' then s.status='pending_treasury' or (s.status='approved' and s.treasury_handoff_at is null)
          when 'handoff/sent' then s.status='approved' and s.treasury_handoff_at is not null
          when 'final/queue' then s.status in ('pending_executive','pending_executive_second')
          when 'accounting/records' then s.status='paid' and coalesce(a.status,'review')='review'
          else false
        end
      union all
      select upper(left(b.id::text,8)),b.title,'SAR',b.total_sar::text,b.created_at::date
      from pras_private.cash_batches b
      where b.company_id=p_company and pras_private.functional_center_allowed(b.center_id,b.project_id,null)
        and case p_stage
          when 'project/review' then b.status='manager' and b.project_id is not null
          when 'department/review' then b.status='manager' and b.project_id is null
          when 'initial/queue' then b.status='finance'
          when 'cash/cash' then b.status='treasury'
          when 'accounting/audit' then b.status='accounting_audit'
          when 'accounting/posting' then b.status='accounting_posting'
          else false
        end
    ) combined order by date,reference limit 50
  )q),'[]'::jsonb);
end;
$$;

revoke all on function public.budget_v2_pras_role_navigation_access(),
  public.budget_v2_pras_finance_stage_overview(uuid,text) from public,anon;
grant execute on function public.budget_v2_pras_role_navigation_access(),
  public.budget_v2_pras_finance_stage_overview(uuid,text) to authenticated;
