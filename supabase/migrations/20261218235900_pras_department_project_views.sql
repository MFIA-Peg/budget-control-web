-- Remove center presentation from PRAS reports and payment provenance.
-- Existing stored snapshots and uploaded original documents are not altered.
-- For older snapshots the original department/project is unknown rather than inferred.
CREATE OR REPLACE FUNCTION public.budget_v2_pras_payment_report_by(p_company uuid, p_view text, p_from date, p_to date, p_page integer, p_dimension text, p_term text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  from_at timestamptz;
  until_at timestamptz;
begin
  perform pras_private.require_payment_report_access(p_company);
  if p_view is null or p_view not in ('outstanding','paid')
    or p_dimension is null or p_dimension not in ('all','account','beneficiary','department','project')
    or length(coalesce(p_term,''))>150 or p_page is null or p_page not between 0 and 100000 or p_from>p_to
    or p_from not between date '1900-01-01' and date '9999-12-31'
    or p_to not between date '1900-01-01' and date '9999-12-31' then
    raise exception 'Invalid payment report filters' using errcode='22023';
  end if;

  from_at := p_from::timestamp at time zone 'Asia/Riyadh';
  until_at := (p_to+1)::timestamp at time zone 'Asia/Riyadh';
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.report_date desc,q.id desc) from (
    select s.draft_id as id,s.reference,s.status,d.due_date,coalesce(e.amount_sar,s.fx_total_sar,d.amount)::text as amount_sar,
      department_row.name as department, d.project_name as project,b.name as beneficiary,a.label as funding_account,e.payment_reference,
      case when p_view='paid' then e.executed_on else (s.submitted_at at time zone 'Asia/Riyadh')::date end as report_date
    from pras_private.payment_request_submissions s
    join pras_private.payment_drafts d on d.id=s.draft_id
    join pras_private.cost_centers c on c.id=d.cost_center_id
    left join pras_private.departments department_row on department_row.id=c.department_id
    left join pras_private.beneficiaries b on b.id=d.beneficiary_id
    left join pras_private.payment_executions e on e.draft_id=s.draft_id
    left join pras_private.treasury_accounts a on a.id=s.treasury_account_id
    where s.company_id=p_company and
      (s.status='paid' or pras_private.can_read_outstanding_bank_payments(p_company)) and pras_private.functional_draft_allowed(d.id)
      and (p_dimension='all' or coalesce(btrim(p_term),'')='' or strpos(lower(coalesce(case p_dimension
        when 'account' then a.label when 'beneficiary' then b.name when 'department' then department_row.name
        when 'project' then d.project_name end,'')),lower(btrim(p_term)))>0)
      and (
      (p_view='paid' and s.status='paid' and e.executed_on is not null
        and (p_from is null or e.executed_on>=p_from) and (p_to is null or e.executed_on<=p_to))
      or (p_view='outstanding' and s.status in ('pending_finance','pending_treasury',
        'pending_executive','pending_executive_second','approved','returned')
        and (p_from is null or s.submitted_at>=from_at) and (p_to is null or s.submitted_at<until_at))
    )
    order by report_date desc,s.draft_id desc limit 26 offset 25*p_page
  )q),'[]'::jsonb);
end;
$function$
;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_payment_backup_queue(p_company uuid, p_page integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if not pras_private.payment_backup_company(p_company) then raise exception 'Verified backup access is required in this company' using errcode='42501'; end if;
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.updated_at desc,q.id) from (
    select d.id,d.version,d.purpose,d.amount::text as amount,d.currency,d.payment_method,d.updated_at,
      case when s.status='pending_treasury' and s.treasury_account_id is null then 'finance_funding'
        else coalesce(s.status,'draft') end as stage,s.reference, m.display_name as requester,
      d.due_date,department_row.name as department,d.project_name as project,b.name as beneficiary,a.label as current_funding_account,
      dest.bank_name as destination_bank,dest.last_four as destination_last_four,
      case when s.status='pending_finance' or (s.status='pending_treasury' and s.treasury_account_id is null) then coalesce((
        select jsonb_agg(jsonb_build_object('id',a.id,'label',a.label) order by a.label,a.id)
        from pras_private.treasury_accounts a where a.company_id=p_company and a.status='active'
          and a.account_type=case d.payment_method when 'cash' then 'cash' when 'bank_transfer' then 'bank' end
      ),'[]'::jsonb) else '[]'::jsonb end as funding_accounts
    from pras_private.payment_drafts d join pras_private.cost_centers c on c.id=d.cost_center_id
    left join pras_private.departments department_row on department_row.id=c.department_id
    left join pras_private.payment_request_submissions s on s.draft_id=d.id
    left join budget_v2.members m on m.user_id=d.created_by
    left join pras_private.beneficiaries b on b.id=d.beneficiary_id and b.company_id=c.company_id
    left join pras_private.treasury_accounts a on a.id=s.treasury_account_id and a.company_id=c.company_id
    left join pras_private.beneficiary_bank_accounts dest on dest.id=d.bank_account_id and dest.beneficiary_id=b.id
    where d.deleted_at is null and c.company_id=p_company and pras_private.functional_draft_allowed(d.id) and (s.company_id=p_company or s.draft_id is null)
      and coalesce(s.status,'draft') in ('draft','withdrawn','returned','pending_finance','pending_treasury','pending_executive','pending_executive_second','approved')
      and case coalesce(s.status,'draft')
        when 'draft' then d.created_by<>auth.uid()
        when 'returned' then d.created_by<>auth.uid()
        when 'withdrawn' then d.created_by<>auth.uid()
        when 'pending_finance' then d.created_by<>auth.uid() and not pras_private.payment_backup_submitter(d.id)
        when 'pending_treasury' then (case when s.treasury_account_id is null then d.created_by<>auth.uid()
          else not coalesce(auth.uid() in (d.created_by,s.finance_by,s.funding_selected_by),false) end)
          and not pras_private.payment_backup_submitter(d.id)
        when 'approved' then pras_private.payment_execution_actor(auth.uid(),d.created_by,s) and not pras_private.payment_backup_submitter(d.id)
        else pras_private.payment_executive_independent(auth.uid(),d.created_by,s) and not pras_private.payment_backup_submitter(d.id)
      end
    order by d.updated_at desc,d.id limit 26 offset 25*p_page
  ) q),'[]'::jsonb);
end;
$function$
;

create or replace function pras_private.capture_payment_first_submission() returns trigger
language plpgsql security definer set search_path='' as $$
begin
  if new.event<>'submitted' or exists(
    select 1 from pras_private.payment_request_events e
    where e.draft_id=new.draft_id and e.event in ('submitted','resubmitted') and e.id<>new.id
  ) then return new; end if;
  insert into pras_private.payment_first_submissions(draft_id,snapshot,document_ids)
  select d.id,jsonb_build_object('reference',s.reference,'submitted_at',new.recorded_at,
    'initiator',m.display_name,'amount',to_jsonb(d)->'amount',
    'currency',coalesce(to_jsonb(d)->'currency',to_jsonb(d)->'currency_code'),
    'beneficiary',b.name,
    'purpose',to_jsonb(d)->'purpose','company_id',s.company_id,'department',department_row.name,'project',d.project_name),
    coalesce((select array_agg(a.id order by a.uploaded_at,a.id) from pras_private.payment_documents a
      where a.draft_id=d.id and a.withdrawn_at is null),'{}'::uuid[])
  from pras_private.payment_drafts d join pras_private.payment_request_submissions s on s.draft_id=d.id
  left join pras_private.cost_centers c on c.id=d.cost_center_id and c.company_id=s.company_id
  left join pras_private.departments department_row on department_row.id=c.department_id
  left join pras_private.beneficiaries b on b.id=d.beneficiary_id and b.company_id=s.company_id
  left join budget_v2.members m on m.user_id=new.actor_id where d.id=new.draft_id
  on conflict(draft_id) do nothing;
  return new;
end $$;
create or replace function public.budget_v2_pras_payment_provenance(p_draft uuid) returns jsonb
language plpgsql stable security definer set search_path='' as $$
begin
  perform pras_private.require_payment_provenance_access(p_draft);
  return jsonb_build_object('original',(
    select (s.snapshot-'cost_center_id')||jsonb_build_object('attachments',coalesce((select jsonb_agg(jsonb_build_object('id',d.id,'name',d.filename) order by a.ord)
      from unnest(s.document_ids) with ordinality a(id,ord) join pras_private.payment_documents d on d.id=a.id and d.draft_id=s.draft_id),'[]'))
    from pras_private.payment_first_submissions s where s.draft_id=p_draft),
    'events',coalesce((select jsonb_agg(jsonb_build_object('event',e.event,'recorded_at',e.recorded_at,'actor',m.display_name) order by e.id)
      from pras_private.payment_request_events e left join budget_v2.members m on m.user_id=e.actor_id
      where e.draft_id=p_draft),'[]'));
end $$;
