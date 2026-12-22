-- Balance adjustment history no longer preloads every authorized company's
-- first 150 events. Preserve the previous workspace RPC for older clients.
-- Statement computations retain their existing complete ledger semantics;
-- index their source account/date and event joins.
begin;
create index if not exists pras_scale_adjustment_company_cursor on pras_private.balance_adjustments(company_id,created_at desc,id);
create index if not exists pras_scale_adjustment_owner_cursor on pras_private.balance_adjustments(company_id,submitted_by,created_at desc,id);
create index if not exists pras_scale_adjustment_state_cursor on pras_private.balance_adjustments(company_id,status,created_at desc,id);
create index if not exists pras_scale_adjustment_account_posted on pras_private.balance_adjustments(account_id,company_id,adjustment_on,approved_at) where approved_at is not null;
create index if not exists pras_scale_statement_receipts on pras_private.treasury_receipts(account_id,received_on,decided_at,id) where status='approved';
create index if not exists pras_scale_statement_payments on pras_private.payment_executions(account_id,executed_on,recorded_at,draft_id);
create index if not exists pras_scale_statement_payroll on pras_private.native_payroll_processing(account_id,company_id,paid_on,draft_id) where stage in ('paid','posted');
create index if not exists pras_scale_statement_payroll_event on pras_private.native_payroll_processing_events(draft_id,created_at) where stage='paid';
create index if not exists pras_scale_statement_funding_source on pras_private.cash_funding_requests(company_id,source_id,posted_at,id) where posted_at is not null;
create index if not exists pras_scale_statement_funding_destination on pras_private.cash_funding_requests(company_id,destination_id,posted_at,id) where posted_at is not null;

create function public.budget_v2_pras_balance_adjustment_directory()
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
 perform pras_private.cash_funding_verified(false);
 return coalesce((select jsonb_agg(jsonb_build_object('id',c.id,'name',c.name,
 'can_bank',false,'can_cash',access.cash,'can_finance',access.finance,'can_accounting',access.accounting,
 'accounts',coalesce((select jsonb_agg(jsonb_build_object('id',a.id,'label',a.label,'type',a.account_type,'balance',a.balance_sar::text,'opening_on',a.opening_on)
 order by a.account_type,a.label) from pras_private.treasury_accounts a where a.company_id=c.id and a.status='active'
 and access.cash),'[]'::jsonb),
 'rows','[]'::jsonb) order by c.name,c.id)
 from pras_private.companies c cross join lateral (
 select pras_private.central_opening_role(c.id,'treasury',false) cash,
 pras_private.central_opening_role(c.id,'finance',false) finance,
 pras_private.cash_funding_actor_role(auth.uid(),c.id,'accounting') accounting
 ) access where access.cash or access.finance or access.accounting),'[]'::jsonb);
end;
$$;
revoke all on function public.budget_v2_pras_balance_adjustment_directory() from public,anon,authenticated;
grant execute on function public.budget_v2_pras_balance_adjustment_directory() to authenticated;

create function public.budget_v2_pras_balance_adjustment_page(
 p_company uuid,p_query text default null,p_state text default 'all',
 p_before_at timestamptz default null,p_before_id uuid default null
) returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare cash boolean;finance boolean;accounting boolean;term text:=lower(btrim(coalesce(p_query,'')));
begin
 perform pras_private.cash_funding_verified(false);
 cash:=pras_private.central_opening_role(p_company,'treasury',false);
 finance:=pras_private.central_opening_role(p_company,'finance',false);
 accounting:=pras_private.cash_funding_actor_role(auth.uid(),p_company,'accounting');
 if not coalesce(cash or finance or accounting,false) then raise exception 'Balance adjustment page unavailable' using errcode='42501';end if;
 if length(term)>150 or p_state is null or p_state not in ('all','pending_finance','returned','accounting_queue','posted')
   or (p_before_at is null)<>(p_before_id is null) then raise exception 'Invalid adjustment filters' using errcode='22023';end if;
 return coalesce((select jsonb_agg(to_jsonb(r) order by r.created_at desc,r.id) from (
   select a.id,t.label,a.balance_before::text,a.target_sar::text,a.delta_sar::text,a.adjustment_on,a.evidence_on,a.evidence_reference,
    a.reason,a.status,a.created_at,a.decision_note,a.approved_at,a.accounting_reference,
    (select count(*) from pras_private.balance_adjustment_evidence e where e.adjustment_id=a.id) as attachment_count,
    finance and a.status='pending_finance' and (a.submitted_by<>auth.uid() or workspace_org_private.finance_solo_allowed(a.company_id,auth.uid())) as can_decide,
    accounting and a.status='accounting_queue' and (a.decided_by<>auth.uid() or workspace_org_private.finance_solo_allowed(a.company_id,auth.uid())) as can_post
   from pras_private.balance_adjustments a join pras_private.treasury_accounts t on t.id=a.account_id
   where a.company_id=p_company and t.company_id=p_company
     and (finance or a.submitted_by=auth.uid() or accounting and a.status in ('accounting_queue','posted'))
     and (p_state='all' or a.status=p_state)
     and (p_before_at is null or a.created_at<p_before_at or (a.created_at=p_before_at and a.id>p_before_id))
     and (term='' or strpos(lower(coalesce(a.evidence_reference,'')),term)>0
       or strpos(lower(coalesce(a.accounting_reference,'')),term)>0 or strpos(lower(coalesce(a.reason,'')),term)>0 or strpos(lower(t.label),term)>0)
   order by a.created_at desc,a.id limit 26
 )r),'[]'::jsonb);
end;
$$;
revoke all on function public.budget_v2_pras_balance_adjustment_page(uuid,text,text,timestamptz,uuid) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_balance_adjustment_page(uuid,text,text,timestamptz,uuid) to authenticated;
commit;
