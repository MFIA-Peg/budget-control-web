-- Scale high-volume Payments views without changing action or evidence access.
-- The existing report RPC is routed through one private implementation; pages
-- are bounded independently of the optional filtered aggregate.
begin;
create index if not exists pras_scale_collection_company_cursor
  on pras_private.native_bank_collections(company_id,submitted_at desc,id desc);
create index if not exists pras_scale_collection_creator_cursor
  on pras_private.native_bank_collections(company_id,submitted_by,submitted_at desc,id desc);
create index if not exists pras_scale_collection_state_cursor
  on pras_private.native_bank_collections(company_id,state,submitted_at desc,id desc);
create index if not exists pras_scale_interbank_company_cursor
  on pras_private.native_interbank(company_id,created_at desc,id desc);
create index if not exists pras_scale_payroll_review_cursor
  on pras_private.native_payroll_reviews(company_id,submitted_at desc,draft_id)
  where status='pending_finance';
create index if not exists pras_scale_payment_execution_date
  on pras_private.payment_executions(executed_on desc,draft_id desc);
create index if not exists pras_scale_draft_creator_cursor
  on pras_private.payment_drafts(created_by,updated_at desc,id)
  where deleted_at is null;

-- Explicit role selection is a restriction on, never an expansion of, the
-- former union of role-based collection visibility. No evidence data selected.
create function public.budget_v2_pras_native_bank_collection_page(
  p_company uuid,p_role text,p_query text default null,p_state text default 'all',
  p_before_at timestamptz default null,p_before_id uuid default null
) returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare term text:=lower(btrim(coalesce(p_query,'')));
begin
  perform budget_v2.require_operations_identity();
  if not coalesce(case p_role
    when 'bank' then pras_private.native_collection_role(p_company,'bank','upload')
    when 'finance' then pras_private.native_collection_role(p_company,'finance','approve')
    when 'accounting' then pras_private.native_collection_role(p_company,'accounting','post')
    else false end,false) then
      raise exception 'Collection page unavailable' using errcode='42501';
  end if;
  if length(term)>150 or p_state is null or p_state not in ('all','finance','returned','accounting','posted')
    or (p_before_at is null)<>(p_before_id is null) then
    raise exception 'Invalid collection filters' using errcode='22023';
  end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.submitted_at desc,q.id desc) from (
    select x.id,x.received_on,x.amount_sar::text as amount_sar,x.state,x.payer,x.source_ref,
      x.statement_ref,x.submitted_at,a.label account_label
    from pras_private.native_bank_collections x
    join pras_private.treasury_accounts a on a.id=x.account_id and a.company_id=x.company_id
    where x.company_id=p_company
      and case p_role when 'bank' then x.submitted_by=auth.uid()
        when 'finance' then true
        when 'accounting' then x.state in ('accounting','posted') else false end
      and (p_state='all' or x.state=p_state)
      and (p_before_at is null or (x.submitted_at,x.id)<(p_before_at,p_before_id))
      and (term='' or strpos(lower(x.source_ref),term)>0 or strpos(lower(x.statement_ref),term)>0
        or strpos(lower(coalesce(x.payer,'')),term)>0 or strpos(lower(a.label),term)>0)
    order by x.submitted_at desc,x.id desc limit 26
  ) q),'[]'::jsonb);
end;
$$;
revoke all on function public.budget_v2_pras_native_bank_collection_page(uuid,text,text,text,timestamptz,uuid) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_native_bank_collection_page(uuid,text,text,text,timestamptz,uuid) to authenticated;

-- This is the existing report's exact authorization/data predicates, with
-- the reference search dimension added. Totals use numeric arithmetic only,
-- exclude unauthorized rows, and are requested only on filter changes.
create function pras_private.payment_report_page(
 p_company uuid,p_view text,p_from date,p_to date,p_page integer,p_dimension text,p_term text,p_include_totals boolean
) returns jsonb
language plpgsql stable set search_path='' as $$
declare allow_legacy boolean;
from_at timestamptz;
until_at timestamptz;
result jsonb;
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then
    raise exception 'Verified Payments access is required' using errcode='42501';
  end if;
  select exists(select from pras_private.beneficiary_review_roles r where r.company_id=p_company
    and r.user_id=auth.uid() and r.role_code in ('finance','treasury','accounting')) into allow_legacy;
  if allow_legacy then perform pras_private.require_payment_report_access(p_company); end if;
  if p_view is null or p_view not in ('outstanding','paid')
    or p_dimension is null or p_dimension not in ('all','account','beneficiary','department','project','reference')
    or length(coalesce(p_term,''))>150 or p_page is null or p_page not between 0 and 100000 or p_from>p_to
    or p_from not between date '1900-01-01' and date '9999-12-31'
    or p_to not between date '1900-01-01' and date '9999-12-31'
    or p_include_totals is null then
    raise exception 'Invalid payment report filters' using errcode='22023';
  end if;
  from_at:=p_from::timestamp at time zone 'Asia/Riyadh';
  until_at:=(p_to+1)::timestamp at time zone 'Asia/Riyadh';
  with filtered as not materialized (
    select s.draft_id as id,s.reference,s.status,d.due_date,
      coalesce(e.amount_sar,s.fx_total_sar,case when d.currency='SAR' then d.amount end) amount_numeric,
      d.currency,d.amount::text original_amount,
      department_row.name as department,d.project_name as project,b.name as beneficiary,a.label as funding_account,e.payment_reference,
      case when p_view='paid' then e.executed_on else (s.submitted_at at time zone 'Asia/Riyadh')::date end as report_date
    from pras_private.payment_request_submissions s
    join pras_private.payment_drafts d on d.id=s.draft_id
    left join pras_private.departments department_row on department_row.id=coalesce(d.charged_department_id,
      (select c.department_id from pras_private.cost_centers c where c.id=d.cost_center_id and c.company_id=s.company_id))
    left join pras_private.beneficiaries b on b.id=d.beneficiary_id
    left join pras_private.payment_executions e on e.draft_id=s.draft_id
    left join pras_private.treasury_accounts a on a.id=s.treasury_account_id
    where s.company_id=p_company and
      ((s.native_request and (pras_private.native_payment_role(d,'finance',array['approve'])
          or (s.status='paid' and pras_private.native_payment_role(d,'accounting',array['post'])))
        ) or (not s.native_request and allow_legacy and
          (s.status='paid' or pras_private.can_read_outstanding_bank_payments(p_company))))
      and pras_private.functional_draft_allowed(d.id)
      and (p_dimension='all' or coalesce(btrim(p_term),'')='' or strpos(lower(coalesce(case p_dimension
        when 'account' then a.label when 'beneficiary' then b.name when 'department' then department_row.name
        when 'project' then d.project_name when 'reference' then s.reference end,'')),lower(btrim(p_term)))>0)
      and (
      (p_view='paid' and s.status='paid' and e.executed_on is not null
        and (p_from is null or e.executed_on>=p_from) and (p_to is null or e.executed_on<=p_to))
      or (p_view='outstanding' and s.status in ('pending_finance','pending_treasury',
        'pending_executive','pending_executive_second','approved','returned')
        and (p_from is null or s.submitted_at>=from_at) and (p_to is null or s.submitted_at<until_at))
      )
  ), current_page as (
    select id,reference,status,due_date,amount_numeric::text as amount_sar,department,project,beneficiary,
      funding_account,payment_reference,report_date,currency,original_amount
    from filtered order by report_date desc,id desc limit 26 offset 25*p_page
  )
  select jsonb_build_object(
    'rows',coalesce((select jsonb_agg(to_jsonb(q) order by q.report_date desc,q.id desc) from current_page q),'[]'::jsonb),
    'totals',case when p_include_totals then (select jsonb_build_object(
      'count',count(*),'amount_sar',coalesce(sum(amount_numeric),0)::text,
      'unconverted_count',count(*) filter(where amount_numeric is null)) from filtered) end
  ) into result;
  return result;
end;
$$;
revoke all on function pras_private.payment_report_page(uuid,text,date,date,integer,text,text,boolean) from public,anon,authenticated;

create function public.budget_v2_pras_payment_report_page(
 p_company uuid,p_view text,p_from date,p_to date,p_page integer,p_dimension text,p_term text,p_include_totals boolean
) returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  perform budget_v2.require_operations_identity();
  return pras_private.payment_report_page(p_company,p_view,p_from,p_to,p_page,p_dimension,p_term,p_include_totals);
end;
$$;
revoke all on function public.budget_v2_pras_payment_report_page(uuid,text,date,date,integer,text,text,boolean) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_payment_report_page(uuid,text,date,date,integer,text,text,boolean) to authenticated;

-- Preserve the old API contract and its session checks for existing clients.
create or replace function workspace_operations_impl.budget_v2_pras_payment_report_by(
 p_company uuid,p_view text,p_from date,p_to date,p_page integer,p_dimension text,p_term text
) returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  return coalesce((select jsonb_agg((row-'currency'-'original_amount')||
    jsonb_build_object('amount_sar',coalesce(nullif(row->'amount_sar','null'::jsonb),row->'original_amount')) order by ordinal)
    from jsonb_array_elements(pras_private.payment_report_page(p_company,p_view,p_from,p_to,p_page,p_dimension,p_term,false)->'rows')
      with ordinality q(row,ordinal)),'[]'::jsonb);
end;
$$;
CREATE OR REPLACE FUNCTION pras_private.native_bank_workspace_search(p_page integer, p_view text,p_query text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then
    raise exception 'Verified Payments access is required' using errcode='42501';
  end if;
  if p_page is null or p_page not between 0 and 100000 or p_view is null
    or p_view not in ('drafts','sent','returned') or length(coalesce(p_query,''))>150 then
    raise exception 'Invalid payment workspace view' using errcode='22023';
  end if;
  return coalesce((
    select jsonb_agg(to_jsonb(q) order by q.updated_at desc,q.id) from (
      select d.id,d.version,d.purpose,d.due_date,d.amount::text,d.currency,d.updated_at,
        d.native_company_id as company_id,co.code as company_code,d.origin_department_id::text,
        d.charged_department_id::text,d.project_id::text,d.project_name,dep.name as department,
        d.beneficiary_id,d.bank_account_id,b.name as beneficiary_name,a.bank_name as payment_bank_name,
        a.last_four as payment_bank_last_four,coalesce(a.registration_proof_pending,false) as registration_proof_pending,d.payment_method,d.native_payment_kind as request_kind,
        case when d.native_payment_kind='payroll' then (
          select jsonb_agg(jsonb_build_object('department_id',a.department_id::text,'amount_sar',a.amount_sar::text)
            order by a.department_id)
          from pras_private.payroll_draft_allocations a where a.draft_id=d.id
        ) end as payroll_allocations,
        coalesce(case wp.stage when 'funded' then 'pending_treasury' when 'handed_off' then 'approved'
          when 'bank_verified' then 'approved' when 'paid' then 'paid' when 'posted' then 'paid' end,
          pr.status,s.status,'draft') as request_status,coalesce(pr.reference,s.reference) as request_reference,
        case when pr.status='returned' then coalesce(pr.finance_return_note,(
          select l.return_note from pras_private.native_payroll_review_lines l
          where l.draft_id=pr.draft_id and l.attempt=pr.attempt and l.status='returned'
        )) else s.review_note end as request_note,
        d.native_payment_kind='payroll' and (pr.status is null or pr.status='returned') and
          pras_private.native_payroll_draft_scope(d.id,d.native_company_id,d.origin_department_id,
            case when pr.status is null then 'add' else 'edit' end) as can_submit_payroll,
        s.executive_approval_required,s.fx_total_sar::text,s.covered_liquidity_sar::text,
        coalesce(e.executed_on,wp.paid_on) as executed_on,
        coalesce(e.payment_reference,wp.bank_reference) as execution_reference,
        coalesce(e.amount_sar,case when wp.paid_on is not null then pr.total_sar end)::text as paid_sar,
        pras_private.payment_document_access(d.id) is not null as can_view_documents,
        coalesce(s.status='paid',false) as can_view_proof,
        (s.status is null or s.status='returned') and case when d.native_payment_kind='payroll' then
          (pr.status is null or pr.status='returned') and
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
      left join lateral (
        select r.draft_id,r.attempt,r.status,r.reference,r.finance_return_note,r.total_sar from pras_private.native_payroll_reviews r
        where r.draft_id=d.id and d.native_payment_kind='payroll' order by r.attempt desc limit 1
      ) pr on true
      left join pras_private.native_payroll_processing wp on wp.draft_id=pr.draft_id and wp.attempt=pr.attempt
      left join pras_private.beneficiaries b on b.id=d.beneficiary_id and b.company_id=co.id
      left join pras_private.beneficiary_bank_accounts a on a.id=d.bank_account_id and a.beneficiary_id=b.id
      left join pras_private.payment_executions e on e.draft_id=d.id
      where d.created_by=auth.uid() and d.deleted_at is null
        and (coalesce(btrim(p_query),'')='' or strpos(lower(coalesce(pr.reference,s.reference,'')),lower(btrim(p_query)))>0
          or strpos(lower(coalesce(d.purpose,'')),lower(btrim(p_query)))>0
          or strpos(lower(coalesce(d.project_name,'')),lower(btrim(p_query)))>0
          or strpos(lower(coalesce(b.name,'')),lower(btrim(p_query)))>0
          or strpos(lower(coalesce(dep.name,'')),lower(btrim(p_query)))>0
          or strpos(lower(d.id::text),lower(btrim(p_query)))>0)
        and (d.native_payment_kind<>'payroll' or
          pras_private.native_payroll_draft_scope(d.id,d.native_company_id,d.origin_department_id,'add')
          or pras_private.native_payroll_draft_scope(d.id,d.native_company_id,d.origin_department_id,'edit'))
        and case p_view when 'drafts' then s.draft_id is null and pr.draft_id is null
          when 'returned' then s.status='returned' or pr.status='returned'
          when 'sent' then (s.draft_id is not null or pr.draft_id is not null)
            and coalesce(pr.status,s.status)<>'returned' end
      order by d.updated_at desc,d.id limit 26 offset p_page*25
    ) q
  ),'[]'::jsonb);
end;
$function$
;
revoke all on function pras_private.native_bank_workspace_search(integer,text,text) from public,anon,authenticated;
create function public.budget_v2_pras_native_bank_workspace_search(p_page integer,p_view text,p_query text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  perform budget_v2.require_operations_identity();
  return pras_private.native_bank_workspace_search(p_page,p_view,p_query);
end;
$$;
revoke all on function public.budget_v2_pras_native_bank_workspace_search(integer,text,text) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_native_bank_workspace_search(integer,text,text) to authenticated;
CREATE OR REPLACE FUNCTION public.budget_v2_pras_native_cash_funding_directory()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare admin boolean;
begin
 select coalesce((select m.system_admin from budget_v2.members m where m.user_id=auth.uid() and m.active and m.removed_at is null),false) into admin;
 if admin then perform budget_v2.require_workspace_system_admin(); else perform pras_private.cash_funding_verified(false); end if;
 return jsonb_build_object('administrator',admin,'companies',coalesce((
  select jsonb_agg(jsonb_build_object('id',c.id,'name',c.name,'can_bank',x.bank,'can_finance',x.finance,'can_cash',x.cash,
   'can_accounting',x.accounting,'can_treasury',x.treasury,'can_admin',admin,'can_final',x.final,'can_manager',x.manager,
   'can_bank_create',not admin and pras_private.cash_funding_actor_role(auth.uid(),c.id,'bank'),
   'departments',coalesce((select jsonb_agg(jsonb_build_object('id',d.id,'name',d.name) order by d.name)
    from pras_private.payment_company_departments a join pras_private.departments d on d.id=a.department_id
    where a.company_id=c.id and a.active and (x.treasury or exists(select 1 from pras_private.central_effective e
       where e.member=auth.uid() and e.company_id=c.id and e.department_id=d.id::text and e.portal='pras'
          and split_part(e.path,'/',4)='cash' and split_part(e.path,'/',5)='add'))),'[]'::jsonb),
   'projects',coalesce((select jsonb_agg(jsonb_build_object('id',p.id,'name',p.name,'department_id',a.department_id) order by p.name)
    from pras_private.payment_company_projects a join pras_private.projects p on p.id=a.project_id
    where a.company_id=c.id and p.status in ('planned','active')),'[]'::jsonb),
   'batches','[]'::jsonb,
   'accounts',coalesce((select jsonb_agg(jsonb_build_object('id',a.id,'label',a.label,'kind',a.account_type,
      'mine',coalesce(h.holder_id=auth.uid(),false),'holder_id',case when admin then h.holder_id end) order by a.label)
     from pras_private.treasury_accounts a left join pras_private.cash_funding_holders h on h.account_id=a.id
     where a.company_id=c.id and (admin and a.account_type='cash' or not admin and a.status='active' and
       ((a.account_type='cash' and h.holder_id is not null) or (a.account_type='bank' and (x.bank or x.cash))))),'[]'::jsonb),
   'holders',case when admin then coalesce((select jsonb_agg(jsonb_build_object('id',m.user_id,'name',coalesce(m.display_name,m.username)) order by coalesce(m.display_name,m.username))
     from budget_v2.members m where m.active and not m.system_admin and m.removed_at is null
       and pras_private.cash_funding_actor_role(m.user_id,c.id,'cash')),'[]'::jsonb) else '[]'::jsonb end,
   'rows','[]'::jsonb
   ) order by c.name,c.id)
  from pras_private.companies c cross join lateral (
   select not admin and (pras_private.cash_funding_actor_role(auth.uid(),c.id,'bank') or pras_private.cash_funding_actor_role(auth.uid(),c.id,'bank_proof')) bank,
   not admin and pras_private.cash_funding_actor_role(auth.uid(),c.id,'finance') finance,
   not admin and pras_private.cash_funding_actor_role(auth.uid(),c.id,'cash') cash,
   not admin and pras_private.cash_funding_actor_role(auth.uid(),c.id,'accounting') accounting,
   not admin and pras_private.cash_funding_actor_role(auth.uid(),c.id,'treasury') treasury,
   not admin and pras_private.cash_funding_actor_role(auth.uid(),c.id,'final') final,
   not admin and exists(select 1 from pras_private.central_effective e where e.company_id=c.id and e.member=auth.uid()
    and e.portal='pras' and split_part(e.path,'/',4) in ('manager','project') and split_part(e.path,'/',5)='review') manager
  ) x where admin or x.bank or x.finance or x.cash or x.accounting or x.treasury or x.final or x.manager
 ),'[]'::jsonb));
end; $function$
;
revoke all on function public.budget_v2_pras_native_cash_funding_directory() from public,anon,authenticated;
grant execute on function public.budget_v2_pras_native_cash_funding_directory() to authenticated;
create index if not exists pras_scale_cash_funding_company_date on pras_private.cash_funding_requests(company_id,created_at desc,id);
create function public.budget_v2_pras_native_cash_funding_page(p_company uuid,p_page integer,p_query text default null) returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare bank boolean;finance boolean;cash boolean;accounting boolean;treasury boolean;final boolean;manager boolean;
term text:=lower(btrim(coalesce(p_query,'')));
begin
 perform pras_private.cash_funding_verified(false);
 if p_page is null or p_page not between 0 and 100000 or length(term)>150 then raise exception 'Invalid cash funding filters' using errcode='22023';end if;
 select (pras_private.cash_funding_actor_role(auth.uid(),p_company,'bank') or pras_private.cash_funding_actor_role(auth.uid(),p_company,'bank_proof')),
  pras_private.cash_funding_actor_role(auth.uid(),p_company,'finance'),pras_private.cash_funding_actor_role(auth.uid(),p_company,'cash'),
  pras_private.cash_funding_actor_role(auth.uid(),p_company,'accounting'),pras_private.cash_funding_actor_role(auth.uid(),p_company,'treasury'),
  pras_private.cash_funding_actor_role(auth.uid(),p_company,'final'),exists(select 1 from pras_private.central_effective e where e.company_id=p_company and e.member=auth.uid()
    and e.portal='pras' and split_part(e.path,'/',4) in ('manager','project') and split_part(e.path,'/',5)='review')
 into bank,finance,cash,accounting,treasury,final,manager;
 if not coalesce(bank or finance or cash or accounting or treasury or final or manager,false) then raise exception 'Cash funding queue unavailable' using errcode='42501';end if;
 return coalesce((select jsonb_agg(to_jsonb(detail) order by detail.actionable desc,detail.created_at desc,detail.id) from (
     select r.id,r.route,r.status,r.version,r.amount_sar::text,r.reference,r.batch_reference,r.bank_reference,r.created_at,
       r.beneficiary,r.source_description,r.proof_reference,r.policy_mode,r.accounting_reference,
       source.label source_label,dest.label destination_label,r.proof_version is not null has_proof, a.actions, cardinality(a.actions)>0 actionable
     from pras_private.cash_funding_requests r left join pras_private.treasury_accounts source on source.id=r.source_id
     join pras_private.treasury_accounts dest on dest.id=r.destination_id
     cross join lateral (select pras_private.cash_funding_actions(r) actions) a
     where r.company_id=p_company and (cardinality(a.actions)>0 or finance
        or accounting and r.status in ('accounting_queue','posted')
        or r.created_by=auth.uid() or bank and r.route='bank' and r.bank_entered_by=auth.uid()
        or final and r.route='bank' and r.policy_mode in ('external','portal') and r.status in ('final_approve','bank_proof','accounting_queue','posted')
        or cash and auth.uid() in (r.source_holder,r.destination_holder))
     and (term='' or strpos(lower(coalesce(r.reference,'')),term)>0 or strpos(lower(coalesce(r.bank_reference,'')),term)>0
       or strpos(lower(coalesce(r.beneficiary,'')),term)>0 or strpos(lower(coalesce(r.source_description,'')),term)>0)
     order by cardinality(a.actions)>0 desc,r.created_at desc,r.id limit 26 offset 25*p_page) detail),'[]'::jsonb);
end;
$$;
revoke all on function public.budget_v2_pras_native_cash_funding_page(uuid,integer,text) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_native_cash_funding_page(uuid,integer,text) to authenticated;
create index if not exists pras_scale_cash_batch_picker on pras_private.native_cash_requests(company_id,created_by,status,title,id);
create function public.budget_v2_pras_native_cash_funding_batches(p_company uuid,p_query text,p_id uuid)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare term text:=lower(btrim(coalesce(p_query,'')));
begin
 perform pras_private.cash_funding_verified(false);
 if length(term)>150 or (p_company is null and p_id is null) then raise exception 'Invalid batch search' using errcode='22023';end if;
 if p_company is not null and not coalesce(pras_private.cash_funding_actor_role(auth.uid(),p_company,'cash'),false) then raise exception 'Batch picker unavailable' using errcode='42501';end if;
 return coalesce((select jsonb_agg(to_jsonb(q) order by q.name,q.id) from (
  select b.id,b.company_id,b.title name,b.department_id,b.project_id,b.status
  from pras_private.native_cash_requests b where b.created_by=auth.uid() and b.status in ('draft','returned')
    and (p_company is null or b.company_id=p_company) and pras_private.cash_funding_actor_role(auth.uid(),b.company_id,'cash')
    and (p_id is null or b.id=p_id) and (term='' or strpos(lower(b.title),term)>0 or strpos(lower(b.id::text),term)>0)
  order by b.title,b.id limit 26
 ) q),'[]'::jsonb);
end;
$$;
revoke all on function public.budget_v2_pras_native_cash_funding_batches(uuid,text,uuid) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_native_cash_funding_batches(uuid,text,uuid) to authenticated;
commit;
