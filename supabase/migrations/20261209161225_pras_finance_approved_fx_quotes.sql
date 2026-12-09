create table pras_private.fx_rate_quotes (
  id uuid primary key,
  company_id uuid not null references pras_private.companies(id),
  currency text not null check (currency ~ '^[A-Z]{3}$' and currency<>'SAR'),
  quote_date date not null check (isfinite(quote_date)),
  sar_per_unit numeric(16,8) not null check (sar_per_unit>0 and sar_per_unit<100000000),
  source_reference text not null check (length(source_reference) between 1 and 250),
  status text not null default 'pending_finance' check (status in ('pending_finance','approved','returned')),
  submitted_by uuid not null references budget_v2.members(user_id),
  submitted_at timestamptz not null default clock_timestamp(),
  decided_by uuid references budget_v2.members(user_id),
  decided_at timestamptz,
  note text,
  check (decided_by is null or decided_by<>submitted_by)
);
create unique index pras_pending_fx_quote_idx on pras_private.fx_rate_quotes(company_id,currency,quote_date) where status='pending_finance';
create index pras_fx_company_queue_idx on pras_private.fx_rate_quotes(company_id,quote_date desc,submitted_at desc,id desc);
alter table pras_private.fx_rate_quotes enable row level security;
revoke all on table pras_private.fx_rate_quotes from public,anon,authenticated;

create function public.budget_v2_pras_submit_fx_rate(p_company uuid,p_id uuid,p_currency text,p_date date,p_rate numeric,p_source text)
returns void language plpgsql security definer set search_path = '' as $$
declare code text:=upper(btrim(p_currency)); source text:=btrim(p_source);
begin
  perform pras_private.treasury_require_role(p_company,'treasury',true);
  if p_id is null or code is null or code !~ '^[A-Z]{3}$' or code='SAR'
    or p_date is null or p_date not between date '1900-01-01' and (now() at time zone 'Asia/Riyadh')::date
    or p_rate is null or not(p_rate>0 and p_rate<100000000) or p_rate<>round(p_rate,8)
    or coalesce(length(source),0) not between 1 and 250 then
    raise exception 'Enter a foreign currency, a valid quote date, a positive SAR rate and a market source' using errcode='22023';
  end if;
  insert into pras_private.fx_rate_quotes(id,company_id,currency,quote_date,sar_per_unit,source_reference,submitted_by)
    values(p_id,p_company,code,p_date,p_rate,source,auth.uid()) on conflict do nothing;
  if not found and not exists(select 1 from pras_private.fx_rate_quotes where id=p_id and company_id=p_company and submitted_by=auth.uid()
    and (currency,quote_date,sar_per_unit,source_reference)=(code,p_date,p_rate,source)) then
    raise exception 'A quote for this currency and date is already awaiting Finance review' using errcode='23505';
  end if;
end;
$$;

create function public.budget_v2_pras_decide_fx_rate(p_company uuid,p_id uuid,p_approve boolean,p_note text)
returns void language plpgsql security definer set search_path = '' as $$
declare note_text text:=nullif(btrim(p_note),''); result text;
begin
  perform pras_private.treasury_require_role(p_company,'finance',true);
  if p_approve is null or (not p_approve and note_text is null) or length(note_text)>500 then
    raise exception 'Provide a decision and a reason when returning a quote' using errcode='22023';
  end if;
  result:=case when p_approve then 'approved' else 'returned' end;
  update pras_private.fx_rate_quotes set status=result,decided_by=auth.uid(),decided_at=clock_timestamp(),note=note_text
    where id=p_id and company_id=p_company and submitted_by<>auth.uid() and status='pending_finance';
  if not found and not exists(select 1 from pras_private.fx_rate_quotes
    where id=p_id and company_id=p_company and decided_by=auth.uid() and status=result and note is not distinct from note_text) then
    raise exception 'This quote changed or requires an independent Finance approver' using errcode='42501';
  end if;
end;
$$;

create function public.budget_v2_pras_fx_rates(p_company uuid,p_page integer)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare assigned text;
begin
  select role_code into assigned from pras_private.beneficiary_review_roles
    where company_id=p_company and user_id=auth.uid() and role_code in ('finance','treasury');
  perform pras_private.treasury_require_role(p_company,assigned,false);
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid quote page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.reviewed,q.quote_date desc,q.submitted_at desc,q.id desc) from (
    select f.id,f.quote_date,f.submitted_at,f.currency,f.sar_per_unit::text,f.source_reference,f.status,f.note,
      f.status<>'pending_finance' as reviewed,
      assigned='finance' and f.status='pending_finance' and f.submitted_by<>auth.uid() as actionable,
      f.status='approved' and not exists(select 1 from pras_private.fx_rate_quotes newer
        where newer.company_id=f.company_id and newer.currency=f.currency and newer.quote_date=f.quote_date
        and newer.status='approved' and (newer.decided_at,newer.id)>(f.decided_at,f.id)) as current_quote
    from pras_private.fx_rate_quotes f where f.company_id=p_company
    order by reviewed,f.quote_date desc,f.submitted_at desc,f.id desc limit 26 offset p_page*25
  )q),'[]'::jsonb);
end;
$$;

revoke all on function public.budget_v2_pras_submit_fx_rate(uuid,uuid,text,date,numeric,text),
  public.budget_v2_pras_decide_fx_rate(uuid,uuid,boolean,text),public.budget_v2_pras_fx_rates(uuid,integer) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_submit_fx_rate(uuid,uuid,text,date,numeric,text),
  public.budget_v2_pras_decide_fx_rate(uuid,uuid,boolean,text),public.budget_v2_pras_fx_rates(uuid,integer) to authenticated;

create or replace function public.budget_v2_pras_reviewer_work(p_company uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare assigned text; actor uuid:=auth.uid();
begin
  select role_code into assigned from pras_private.beneficiary_review_roles where company_id=p_company and user_id=actor;
  perform pras_private.treasury_require_role(p_company,assigned,false);
  return jsonb_build_object(
    'payments',(select count(*) from pras_private.payment_request_submissions s join pras_private.payment_drafts d on d.id=s.draft_id
      where s.company_id=p_company and d.created_by<>actor and (
        (assigned='finance' and (s.status='pending_finance' or (s.status='pending_treasury' and s.treasury_account_id is null)))
        or (assigned='treasury' and s.status='pending_treasury' and s.treasury_account_id is not null and s.finance_by is distinct from actor)
        or (assigned='executive_first' and s.status='pending_executive' and s.finance_by is distinct from actor and s.treasury_by is distinct from actor)
        or (assigned='executive_second' and s.status='pending_executive_second' and s.finance_by is distinct from actor
          and s.treasury_by is distinct from actor and s.executive_first_by is distinct from actor)
      )),
    'execution',(select count(*) from pras_private.payment_request_submissions s join pras_private.payment_drafts d on d.id=s.draft_id
      where assigned='treasury' and s.company_id=p_company and s.status='approved'
        and pras_private.payment_execution_actor(actor,d.created_by,s)),
    'transfers',(select count(*) from pras_private.treasury_transfers t where t.company_id=p_company
      and t.status=case assigned when 'finance' then 'pending_finance' when 'executive_first' then 'pending_executive_first'
        when 'executive_second' then 'pending_executive_second' when 'treasury' then 'approved' end
      and (assigned='treasury' or t.created_by<>actor)
      and t.finance_by is distinct from actor and t.first_by is distinct from actor and t.second_by is distinct from actor),
    'fx_rates',(select count(*) from pras_private.fx_rate_quotes f where assigned='finance' and f.company_id=p_company
      and f.status='pending_finance' and f.submitted_by<>actor),
    'cash_receipts',(select count(*) from pras_private.treasury_receipts r join pras_private.treasury_accounts a on a.id=r.account_id
      where assigned='finance' and a.company_id=p_company and r.status='pending_finance' and r.submitted_by<>actor),
    'opening_balances',(select count(*) from pras_private.treasury_accounts a
      where assigned='finance' and a.company_id=p_company and a.status='pending_finance' and a.created_by<>actor),
    'beneficiaries',(select count(*) from pras_private.beneficiaries b where b.company_id=p_company and b.created_by<>actor
      and ((assigned='treasury' and b.status='pending_treasury') or
        (assigned='finance' and b.status='pending_finance' and b.treasury_verified_by is distinct from actor))),
    'bank_accounts',(select count(*) from pras_private.beneficiary_bank_accounts a join pras_private.beneficiaries b on b.id=a.beneficiary_id
      where b.company_id=p_company and a.status=pras_private.bank_stage(assigned) and a.created_by<>actor
        and a.treasury_by is distinct from actor and a.finance_by is distinct from actor)
  );
end;
$$;
