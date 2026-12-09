create function pras_private.require_payment_report_access(p_company uuid)
returns void
language plpgsql stable
set search_path = ''
as $$
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then
    raise exception 'A verified PRAS session is required' using errcode='42501';
  end if;
  if not exists (
    select 1 from pras_private.beneficiary_review_roles
    where company_id=p_company and user_id=auth.uid() and role_code in ('finance','treasury')
  ) then
    raise exception 'Payment reports require an assigned Finance or Treasury role for this company' using errcode='42501';
  end if;
end;
$$;

create function public.budget_v2_pras_payment_report(p_company uuid,p_view text,p_from date,p_to date,p_page integer)
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
declare
  from_at timestamptz;
  until_at timestamptz;
begin
  perform pras_private.require_payment_report_access(p_company);
  if p_view is null or p_view not in ('outstanding','paid')
    or p_page is null or p_page not between 0 and 100000 or p_from>p_to
    or p_from not between date '1900-01-01' and date '9999-12-31'
    or p_to not between date '1900-01-01' and date '9999-12-31' then
    raise exception 'Invalid payment report filters' using errcode='22023';
  end if;

  from_at := p_from::timestamp at time zone 'Asia/Riyadh';
  until_at := (p_to+1)::timestamp at time zone 'Asia/Riyadh';
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.report_date desc,q.id desc) from (
    select s.draft_id as id,s.reference,s.status,d.due_date,coalesce(e.amount_sar,d.amount)::text as amount_sar,
      c.code as cost_center,b.name as beneficiary,e.payment_reference,
      case when p_view='paid' then e.executed_on else (s.submitted_at at time zone 'Asia/Riyadh')::date end as report_date
    from pras_private.payment_request_submissions s
    join pras_private.payment_drafts d on d.id=s.draft_id
    join pras_private.cost_centers c on c.id=d.cost_center_id
    left join pras_private.beneficiaries b on b.id=d.beneficiary_id
    left join pras_private.payment_executions e on e.draft_id=s.draft_id
    where s.company_id=p_company and (
      (p_view='paid' and s.status='paid' and e.executed_on is not null
        and (p_from is null or e.executed_on>=p_from) and (p_to is null or e.executed_on<=p_to))
      or (p_view='outstanding' and s.status in ('pending_finance','pending_treasury',
        'pending_executive','pending_executive_second','approved','returned')
        and (p_from is null or s.submitted_at>=from_at) and (p_to is null or s.submitted_at<until_at))
    )
    order by report_date desc,s.draft_id desc limit 26 offset 25*p_page
  )q),'[]'::jsonb);
end;
$$;

create function public.budget_v2_pras_payment_report_history(p_company uuid,p_id uuid,p_before bigint)
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
begin
  perform pras_private.require_payment_report_access(p_company);
  return coalesce((select jsonb_agg(to_jsonb(q)-'sort_id' order by q.sort_id desc) from (
    select e.id as sort_id,e.id::text as cursor,e.event,e.recorded_at,e.note
    from pras_private.payment_request_events e
    join pras_private.payment_request_submissions s on s.draft_id=e.draft_id
    where s.company_id=p_company and e.draft_id=p_id and (p_before is null or e.id<p_before)
    order by e.id desc limit 26
  )q),'[]'::jsonb);
end;
$$;

revoke all on function pras_private.require_payment_report_access(uuid) from public,anon,authenticated;
revoke all on function public.budget_v2_pras_payment_report(uuid,text,date,date,integer),
  public.budget_v2_pras_payment_report_history(uuid,uuid,bigint) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_payment_report(uuid,text,date,date,integer),
  public.budget_v2_pras_payment_report_history(uuid,uuid,bigint) to authenticated;
