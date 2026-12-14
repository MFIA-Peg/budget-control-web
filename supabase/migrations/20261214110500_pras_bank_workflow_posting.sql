-- The Accounting decision is separate from the executed bank movement.
create table pras_private.bank_accounting_review (
  draft_id uuid primary key references pras_private.payment_executions(draft_id),
  status text not null check(status in ('review','correction','posted')),
  version integer not null check(version>0),
  note text not null
);
alter table pras_private.bank_accounting_review enable row level security;
revoke all on pras_private.bank_accounting_review from public,anon,authenticated;

create function public.budget_v2_pras_bank_posting_queue(p_company uuid,p_page integer)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok()
    or (p_company is not null and not exists(select 1 from pras_private.beneficiary_review_roles
      where company_id=p_company and user_id=auth.uid() and role_code='accounting')) then
    raise exception 'Accounting or request owner access required' using errcode='42501';
  end if;
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.report_date desc,q.id) from (
    select d.id,s.reference,b.name as beneficiary,t.label as funding_account,e.amount_sar::text,
      e.payment_reference,e.executed_on as report_date,coalesce(a.status,'review') as stage,
      coalesce(a.version,0) as review_version,a.note
    from pras_private.payment_drafts d
    join pras_private.payment_request_submissions s on s.draft_id=d.id
    join pras_private.payment_executions e on e.draft_id=d.id
    join pras_private.treasury_accounts t on t.id=e.account_id
    left join pras_private.beneficiaries b on b.id=d.beneficiary_id
    left join pras_private.bank_accounting_review a on a.draft_id=d.id
    where d.payment_method='bank_transfer' and s.status='paid' and d.deleted_at is null
      and pras_private.functional_draft_allowed(d.id)
      and ((p_company is null and d.created_by=auth.uid() and a.status='correction')
        or (s.company_id=p_company and d.created_by<>auth.uid()))
    order by e.executed_on desc,d.id limit 26 offset p_page*25
  ) q),'[]'::jsonb);
end;
$$;

create function public.budget_v2_pras_decide_bank_posting(p_id uuid,p_version integer,p_action text,p_note text,
  p_name text default null,p_mime text default null,p_base64 text default null)
returns void language plpgsql security definer set search_path='' as $$
declare
  item record;
  result text;
  note text:=btrim(coalesce(p_note,''));
  verified_file bytea;
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then
    raise exception 'Verified Payments access required' using errcode='42501';
  end if;
  select d.created_by,s.company_id,s.budget_id,e.amount_sar,coalesce(a.status,'review') as stage,coalesce(a.version,0) as version
    into item from pras_private.payment_drafts d join pras_private.payment_request_submissions s on s.draft_id=d.id
    join pras_private.payment_executions e on e.draft_id=d.id left join pras_private.bank_accounting_review a on a.draft_id=d.id
    where d.id=p_id and d.deleted_at is null and d.payment_method='bank_transfer' and s.status='paid' for update of d;
  if not found or not pras_private.functional_draft_allowed(p_id) then raise exception 'Payment unavailable' using errcode='42501'; end if;
  -- Recheck the separate review row after taking the draft lock.
  select coalesce((select version from pras_private.bank_accounting_review where draft_id=p_id),0),
    coalesce((select status from pras_private.bank_accounting_review where draft_id=p_id),'review') into item.version,item.stage;
  if p_action='resubmit' then
    if item.created_by<>auth.uid() or item.stage<>'correction' then
      raise exception 'Only the creator may resubmit a returned file' using errcode='42501';
    end if;
    result:='review';
  elsif p_action in ('post','return') then
    if item.created_by=auth.uid() or item.stage<>'review' or not exists(
      select 1 from pras_private.beneficiary_review_roles where company_id=item.company_id and user_id=auth.uid() and role_code='accounting') then
      raise exception 'An independent Accounting reviewer is required' using errcode='42501';
    end if;
    result:=case when p_action='post' then 'posted' else 'correction' end;
  else raise exception 'Invalid Accounting action' using errcode='22023';
  end if;
  if item.version is distinct from p_version or length(note) not between 1 and 1000 then
    raise exception 'Enter the posting reference or correction note. Refresh if the request changed.' using errcode='22023';
  end if;
  if p_name is not null or p_mime is not null or p_base64 is not null then
    if p_action<>'resubmit' or p_name is null or length(btrim(p_name)) not between 1 and 160
      or p_name ~ '[[:cntrl:]/]' or strpos(p_name,chr(92))>0 then
      raise exception 'Choose a valid supporting document' using errcode='22023';
    end if;
    verified_file:=pras_private.payment_execution_proof(p_base64,p_mime);
    if (select coalesce(sum(octet_length(bytes)),0) from pras_private.payment_documents where draft_id=p_id)
      + octet_length(verified_file)>20971520 then
      raise exception 'The request supports up to 20 MB of retained documents' using errcode='22023';
    end if;
    insert into pras_private.payment_documents(id,draft_id,filename,mime,bytes,uploaded_by)
      values(gen_random_uuid(),p_id,btrim(p_name),p_mime,verified_file,auth.uid());
  end if;
  insert into pras_private.bank_accounting_review(draft_id,status,version,note)
    values(p_id,result,item.version+1,note)
    on conflict (draft_id) do update set status=excluded.status,version=excluded.version,note=excluded.note;
  insert into pras_private.payment_request_events(draft_id,event,actor_id,budget_id,amount_sar,note)
    values(p_id,'bank_accounting_'||result,auth.uid(),item.budget_id,item.amount_sar,note);
end;
$$;

create function public.budget_v2_pras_return_bank_to_creator(p_company uuid,p_id uuid,p_version integer,
  p_stage text,p_note text,p_unpaid boolean)
returns void language plpgsql security definer set search_path='' as $$
declare
  d pras_private.payment_drafts%rowtype;
  s pras_private.payment_request_submissions%rowtype;
  note text:=btrim(coalesce(p_note,''));
begin
  if p_stage is null or p_stage not in ('allocation','prepare','authorize','execute') or p_unpaid is distinct from true
    or length(note) not between 1 and 1000 then
    raise exception 'Enter a reason and confirm that the bank payment has not been made and no submission can still execute' using errcode='22023';
  end if;
  perform pras_private.treasury_require_role(p_company,case when p_stage='authorize' then 'finance' else 'treasury' end,true);
  select * into d from pras_private.payment_drafts where id=p_id and deleted_at is null for update;
  select * into s from pras_private.payment_request_submissions where draft_id=p_id and company_id=p_company for update;
  if not found or d.payment_method is distinct from 'bank_transfer' or d.created_by=auth.uid()
    or not pras_private.functional_draft_allowed(p_id) or pras_private.payment_backup_submitter(p_id)
    or (p_stage in ('prepare','execute') and not pras_private.payment_execution_actor(auth.uid(),d.created_by,s))
    or (p_stage='allocation' and (coalesce(auth.uid() in (s.finance_by,s.funding_selected_by),false)
      or not pras_private.functional_draft_allowed(p_id,'review','edit')))
    or (p_stage='authorize' and auth.uid()=s.treasury_handoff_by) then
    raise exception 'An independent assigned reviewer is required' using errcode='42501';
  end if;
  if d.version is distinct from p_version or s.status<>(case when p_stage='allocation' then 'pending_treasury' else 'approved' end)
    or p_stage='prepare' and s.treasury_handoff_at is not null
    or p_stage='authorize' and (s.treasury_handoff_at is null or s.bank_confirmed_at is not null)
    or p_stage='execute' and s.bank_confirmed_at is null
    or exists(select 1 from pras_private.payment_executions where draft_id=p_id) then
    raise exception 'This request no longer awaits the selected stage' using errcode='P0001';
  end if;
  update pras_private.payment_monthly_limits set reserved_sar=reserved_sar-s.reserved_sar
    where id=s.budget_id and reserved_sar>=s.reserved_sar;
  if not found then raise exception 'Budget reservation is inconsistent' using errcode='P0001'; end if;
  if p_stage<>'allocation' then
    update pras_private.treasury_accounts set reserved_sar=reserved_sar-s.covered_liquidity_sar
      where id=s.treasury_account_id and company_id=p_company and reserved_sar>=s.covered_liquidity_sar;
    if not found then raise exception 'Treasury reservation is inconsistent' using errcode='P0001'; end if;
  end if;
  update pras_private.payment_request_submissions set status='returned',reserved_sar=0,treasury_account_id=null,
    funding_selected_by=null,treasury_by=null,movement_type=null,covered_liquidity_sar=null,finance_by=null,
    executive_first_by=null,executive_second_by=null,scheduled_payment_on=null,manager_approved_at=null,
    treasury_handoff_reference=null,treasury_handoff_by=null,treasury_handoff_at=null,bank_confirmed_by=null,
    bank_confirmed_at=null,bank_operation=null,bank_beneficiary_name=null,review_note=note where draft_id=p_id;
  update pras_private.payment_drafts set version=version+1,updated_at=clock_timestamp() where id=p_id;
  insert into pras_private.payment_request_events(draft_id,event,actor_id,budget_id,amount_sar,note)
    values(p_id,'bank_returned_to_creator',auth.uid(),s.budget_id,s.reserved_sar,note);
end;
$$;

revoke all on function public.budget_v2_pras_bank_posting_queue(uuid,integer),
  public.budget_v2_pras_decide_bank_posting(uuid,integer,text,text,text,text,text),
  public.budget_v2_pras_return_bank_to_creator(uuid,uuid,integer,text,text,boolean) from public,anon;
grant execute on function public.budget_v2_pras_bank_posting_queue(uuid,integer),
  public.budget_v2_pras_decide_bank_posting(uuid,integer,text,text,text,text,text),
  public.budget_v2_pras_return_bank_to_creator(uuid,uuid,integer,text,text,boolean) to authenticated;
