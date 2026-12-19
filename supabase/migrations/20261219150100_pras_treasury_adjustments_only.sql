begin;
create table if not exists pras_private.balance_adjustment_evidence(
 adjustment_id uuid not null references pras_private.balance_adjustments(id), slot integer not null check(slot between 1 and 3),
 file_name text not null, mime_type text not null check(mime_type in ('application/pdf','image/png','image/jpeg')),
 contents bytea not null check(octet_length(contents) between 1 and 2097152),
 primary key(adjustment_id,slot)
);
alter table pras_private.balance_adjustment_evidence enable row level security;
revoke all on pras_private.balance_adjustment_evidence from public,anon,authenticated;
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
    a.reason,a.status,a.created_at,a.decision_note,a.approved_at,a.accounting_reference,(select count(*) from pras_private.balance_adjustment_evidence e where e.adjustment_id=a.id) as attachment_count,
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

create or replace function public.budget_v2_pras_balance_adjustment_submit(p_id uuid,p_company uuid,p_account uuid,p_expected numeric,p_target numeric,p_evidence_on date,p_reference text,p_reason text,p_files jsonb)
returns void language plpgsql security definer set search_path='' as $$
declare a pras_private.treasury_accounts%rowtype; existing pras_private.balance_adjustments%rowtype; f jsonb; file_bytes bytea; total integer:=0; slot_number integer:=0; decoded jsonb:='[]'::jsonb;
begin
 perform pras_private.cash_funding_verified(true);
 if jsonb_typeof(p_files) is distinct from 'array' or jsonb_array_length(p_files) not between 1 and 3 then raise exception 'Attach one to three supporting documents' using errcode='22023';end if;
 for f in select value from jsonb_array_elements(p_files) loop
  if jsonb_typeof(f)<>'object' or length(coalesce(f->>'name','')) not between 1 and 120 or (f->>'name') ~ '[[:cntrl:]/\\\\]' or coalesce(f->>'mime','') not in ('application/pdf','image/png','image/jpeg') or length(coalesce(f->>'content','')) not between 1 and 2796210 then raise exception 'Invalid supporting document' using errcode='22023';end if;
  begin file_bytes:=decode(f->>'content','base64');exception when others then raise exception 'Invalid attachment encoding' using errcode='22023';end;
  if octet_length(file_bytes) not between 1 and 2097152 or not (case f->>'mime' when 'application/pdf' then substring(file_bytes from 1 for 5)=decode('255044462d','hex') when 'image/png' then substring(file_bytes from 1 for 8)=decode('89504e470d0a1a0a','hex') when 'image/jpeg' then substring(file_bytes from 1 for 3)=decode('ffd8ff','hex') else false end) then raise exception 'Invalid document type or size' using errcode='22023';end if;
  total:=total+octet_length(file_bytes);if total>5242880 then raise exception 'Total evidence size must not exceed 5 MB' using errcode='22023';end if;
  decoded:=decoded||jsonb_build_array(jsonb_build_object('name',f->>'name','mime',f->>'mime','hex',encode(file_bytes,'hex')));
 end loop;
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
  if existing.submitted_by=auth.uid() and existing.company_id=p_company and existing.account_id=p_account and existing.balance_before=p_expected and existing.target_sar=p_target and existing.evidence_on=p_evidence_on and existing.evidence_reference=btrim(p_reference) and existing.reason=btrim(p_reason) and (select coalesce(jsonb_agg(jsonb_build_object('name',e.file_name,'mime',e.mime_type,'hex',encode(e.contents,'hex')) order by e.slot),'[]'::jsonb) from pras_private.balance_adjustment_evidence e where e.adjustment_id=p_id)=decoded then return; end if;
  raise exception 'Request ID already used' using errcode='23505';
 end if;
 if a.balance_sar<>p_expected then raise exception 'Balance changed. Refresh and reconcile again.' using errcode='40001'; end if;
 insert into pras_private.balance_adjustments(id,company_id,account_id,balance_before,target_sar,evidence_on,evidence_reference,reason,status,submitted_by)
 values(p_id,p_company,p_account,p_expected,p_target,p_evidence_on,btrim(p_reference),btrim(p_reason),'pending_finance',auth.uid());
 for f in select value from jsonb_array_elements(decoded) loop
 slot_number:=slot_number+1;insert into pras_private.balance_adjustment_evidence(adjustment_id,slot,file_name,mime_type,contents) values(p_id,slot_number,f->>'name',f->>'mime',decode(f->>'hex','hex'));
 end loop;
end; $$;


create or replace function public.budget_v2_pras_balance_adjustment_decide(p_id uuid,p_company uuid,p_approve boolean,p_note text)
returns void language plpgsql security definer set search_path='' as $$
declare a pras_private.treasury_accounts%rowtype; r pras_private.balance_adjustments%rowtype; today date:=(now() at time zone 'Asia/Riyadh')::date;
begin
 perform pras_private.cash_funding_verified(true);
 if p_approve is null or not pras_private.central_opening_role(p_company,'finance',true) then raise exception 'Independent Finance Manager approval required' using errcode='42501'; end if;
 if length(btrim(coalesce(p_note,'')))>1000 or (not p_approve and length(btrim(coalesce(p_note,'')))=0) then raise exception 'Enter a return reason' using errcode='22023'; end if;
 select * into r from pras_private.balance_adjustments where id=p_id and company_id=p_company for update;
 if not found or r.submitted_by=auth.uid() or r.status<>'pending_finance' then raise exception 'An independent Finance Manager must review this pending adjustment' using errcode='42501'; end if;
 if not p_approve then
  update pras_private.balance_adjustments set status='returned',decided_by=auth.uid(),decided_at=now(),decision_note=btrim(p_note) where id=p_id;
  return;
 end if;
 if not exists(select 1 from pras_private.balance_adjustment_evidence where adjustment_id=r.id) then raise exception 'Supporting document missing. Return the adjustment for attachment.' using errcode='22023';end if;
 perform pras_private.lock_fiscal_company(p_company);
 perform pras_private.require_open_fiscal_date(p_company,today);
 if exists(select 1 from pras_private.approver_limits l where l.company_id=p_company and l.user_id=auth.uid() and l.limit_sar is not null and abs(r.delta_sar)>l.limit_sar) then raise exception 'Adjustment exceeds your approval limit' using errcode='22023'; end if;
 select * into a from pras_private.treasury_accounts where id=r.account_id and company_id=p_company and status='active' for update;
 if not found or a.balance_sar<>r.balance_before then raise exception 'Balance changed since submission. Return for reconciliation.' using errcode='40001'; end if;
 update pras_private.treasury_accounts set balance_sar=r.target_sar where id=a.id;
 insert into pras_private.treasury_account_events(account_id,event,actor_id,note)
 values(a.id,'balance_adjustment',auth.uid(),'Adjustment '||r.id::text||' · '||r.evidence_reference);
 update pras_private.balance_adjustments set status='accounting_queue',decided_by=auth.uid(),decided_at=now(),decision_note=nullif(btrim(coalesce(p_note,'')),''),approved_at=now() where id=r.id;
end; $$;

create or replace function public.budget_v2_pras_balance_adjustment_submit(p_id uuid,p_company uuid,p_account uuid,p_expected numeric,p_target numeric,p_evidence_on date,p_reference text,p_reason text)
returns void language plpgsql security definer set search_path='' as $$begin raise exception 'Supporting document required. Refresh PRAS.' using errcode='22023';end;$$;
create or replace function public.budget_v2_pras_balance_adjustment_evidence(p_id uuid,p_company uuid)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare r pras_private.balance_adjustments%rowtype;
begin
 perform pras_private.cash_funding_verified(false);
 select * into r from pras_private.balance_adjustments where id=p_id and company_id=p_company;
 if not found or not (r.submitted_by=auth.uid() or pras_private.central_opening_role(p_company,'finance',false) or (r.status in ('accounting_queue','posted') and pras_private.cash_funding_actor_role(auth.uid(),p_company,'accounting'))) then raise exception 'Supporting document access denied' using errcode='42501';end if;
 return coalesce((select jsonb_agg(jsonb_build_object('name',e.file_name,'mime',e.mime_type,'content',encode(e.contents,'base64')) order by e.slot) from pras_private.balance_adjustment_evidence e where e.adjustment_id=p_id),'[]'::jsonb);
end; $$;
revoke all on function public.budget_v2_pras_balance_adjustment_submit(uuid,uuid,uuid,numeric,numeric,date,text,text,jsonb),public.budget_v2_pras_balance_adjustment_evidence(uuid,uuid) from public,anon;
grant execute on function public.budget_v2_pras_balance_adjustment_submit(uuid,uuid,uuid,numeric,numeric,date,text,text,jsonb),public.budget_v2_pras_balance_adjustment_evidence(uuid,uuid) to authenticated;
commit;