begin;
create or replace function public.budget_v2_pras_balance_adjustment_workspace()
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
 perform pras_private.cash_funding_verified(false);
 return coalesce((select jsonb_agg(jsonb_build_object('id',c.id,'name',c.name,
 'can_bank',access.bank,'can_cash',access.cash,'can_finance',access.finance,'can_accounting',access.accounting,
 'accounts',coalesce((select jsonb_agg(jsonb_build_object('id',a.id,'label',a.label,'type',a.account_type,'balance',a.balance_sar::text,'opening_on',a.opening_on)
 order by a.account_type,a.label) from pras_private.treasury_accounts a where a.company_id=c.id and a.status='active'
 and access.cash),'[]'::jsonb),
 'rows',coalesce((select jsonb_agg(to_jsonb(r) order by r.created_at desc,r.id) from (
   select a.id,t.label,a.balance_before::text,a.target_sar::text,a.delta_sar::text,a.evidence_on,a.evidence_reference,
    a.reason,a.status,a.created_at,a.decision_note,a.approved_at,a.accounting_reference,
    access.finance and a.status='pending_finance' and a.submitted_by<>auth.uid() as can_decide,
    access.accounting and a.status='accounting_queue' and a.decided_by<>auth.uid() as can_post
   from pras_private.balance_adjustments a join pras_private.treasury_accounts t on t.id=a.account_id
   where a.company_id=c.id and (access.finance or a.submitted_by=auth.uid() or access.accounting and a.status in ('accounting_queue','posted'))
   order by a.created_at desc,a.id limit 150
 )r),'[]'::jsonb)) order by c.name,c.id)
 from pras_private.companies c cross join lateral (
 select false bank,
 pras_private.central_opening_role(c.id,'treasury',false) cash,
 pras_private.central_opening_role(c.id,'finance',false) finance,
 pras_private.cash_funding_actor_role(auth.uid(),c.id,'accounting') accounting
 ) access where access.bank or access.cash or access.finance or access.accounting),'[]'::jsonb);
end; $$;

create or replace function public.budget_v2_pras_balance_adjustment_submit(p_id uuid,p_company uuid,p_account uuid,p_expected numeric,p_target numeric,p_evidence_on date,p_reference text,p_reason text)
returns void language plpgsql security definer set search_path='' as $$
declare a pras_private.treasury_accounts%rowtype; existing pras_private.balance_adjustments%rowtype;
begin
 perform pras_private.cash_funding_verified(true);
 if p_id is null or p_target is null or p_expected is null or p_target<>round(p_target,2) or abs(p_target)>=1000000000000 or p_target=p_expected
 or p_evidence_on is null or p_evidence_on not between date '1900-01-01' and (now() at time zone 'Asia/Riyadh')::date
 or length(btrim(coalesce(p_reference,''))) not between 1 and 150 or length(btrim(coalesce(p_reason,''))) not between 1 and 1000
 then raise exception 'Enter a different verified balance, evidence date, reference, and reason' using errcode='22023'; end if;
 select * into a from pras_private.treasury_accounts where id=p_account and company_id=p_company and status='active' for update;
 if not found or not pras_private.central_opening_role(p_company,'treasury',true) then raise exception 'Verified Treasury Reviewer with Add is required to adjust an active account' using errcode='42501'; end if;
 if a.opening_on is null or p_evidence_on<a.opening_on then raise exception 'Evidence must be on or after the approved opening date' using errcode='22023'; end if;
 if a.account_type='cash' and p_target<0 then raise exception 'A cash box cannot be negative' using errcode='22023'; end if;
 select * into existing from pras_private.balance_adjustments where id=p_id;
 if found then
  if existing.submitted_by=auth.uid() and existing.company_id=p_company and existing.account_id=p_account and existing.balance_before=p_expected and existing.target_sar=p_target and existing.evidence_on=p_evidence_on and existing.evidence_reference=btrim(p_reference) and existing.reason=btrim(p_reason) then return; end if;
  raise exception 'Request ID already used' using errcode='23505';
 end if;
 if a.balance_sar<>p_expected then raise exception 'Balance changed. Refresh and reconcile again.' using errcode='40001'; end if;
 insert into pras_private.balance_adjustments(id,company_id,account_id,balance_before,target_sar,evidence_on,evidence_reference,reason,status,submitted_by)
 values(p_id,p_company,p_account,p_expected,p_target,p_evidence_on,btrim(p_reference),btrim(p_reason),'pending_finance',auth.uid());
end; $$;


commit;