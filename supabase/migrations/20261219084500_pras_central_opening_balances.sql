-- Opening balances only. Keep old Treasury access and payment RPCs unchanged.
create function pras_private.central_opening_role(p_company uuid,p_role text,p_write boolean)
returns boolean language sql stable security invoker set search_path='' as $$
 select coalesce(public.budget_v2_pras_access() and pras_private.review_mfa_ok()
 and (not p_write or pras_private.recent_review_totp())
 and exists(select 1 from pras_private.central_effective e
   where e.member=auth.uid() and e.company_id=p_company and e.portal='pras'
     and split_part(e.path,'/',4)=p_role
     and split_part(e.path,'/',5)=case p_role when 'treasury' then 'add' when 'finance' then 'approve' end),false);
$$;
revoke all on function pras_private.central_opening_role(uuid,text,boolean) from public,anon,authenticated;

create function public.budget_v2_pras_central_opening_worklist()
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
 perform budget_v2.require_operations_identity();
 return coalesce((select jsonb_agg(jsonb_build_object('id',c.id,'name',c.name,
   'can_submit',access.submit,'can_approve',access.approve,'accounts',coalesce((
     select jsonb_agg(jsonb_build_object('id',a.id,'label',a.label,'type',a.account_type,'status',a.status,
       'opening_sar',case when a.status='pending_finance' and access.approve then a.opening_sar::text end,
       'minimum_sar',case when a.status='pending_finance' and access.approve then a.minimum_sar::text end,
       'evidence',case when a.status='pending_finance' and access.approve then a.evidence_reference end,
       'return_reason',case when a.status='returned' and a.created_by=auth.uid() and access.submit then a.decision_note end,
       'can_decide',access.approve and a.status='pending_finance' and a.created_by<>auth.uid()) order by a.account_type,a.label,a.id)
     from pras_private.treasury_accounts a where a.company_id=c.id and
        ((access.submit and (a.status='defined' or (a.status='returned' and a.created_by=auth.uid()))) or (access.approve and a.status='pending_finance'))
   ),'[]'::jsonb)) order by c.name,c.id)
 from pras_private.companies c
 cross join lateral (select pras_private.central_opening_role(c.id,'treasury',false) submit,
   pras_private.central_opening_role(c.id,'finance',false) approve) access
 where access.submit or access.approve),'[]'::jsonb);
end; $$;

create function public.budget_v2_pras_central_submit_opening(p_company uuid,p_id uuid,p_opening numeric,p_minimum numeric,p_evidence text)
returns void language plpgsql security definer set search_path='' as $$
declare account pras_private.treasury_accounts%rowtype;
 company pras_private.companies%rowtype; account_limit integer;
 evidence text:=btrim(coalesce(p_evidence,''));
begin
 perform budget_v2.require_operations_identity();
 if not pras_private.central_opening_role(p_company,'treasury',true) then
  raise exception 'Sign in as a verified Treasury Reviewer with Add for this company' using errcode='42501';
 end if;
 if p_id is null or length(evidence) not between 1 and 150 or p_opening is null
   or not(p_opening>=0 and p_opening<1000000000000) or p_opening<>round(p_opening,2)
   or p_minimum is null or not(p_minimum>=0 and p_minimum<1000000000000) or p_minimum<>round(p_minimum,2) then
  raise exception 'Enter a valid opening balance, minimum balance, and evidence reference' using errcode='22023';
 end if;
 select * into company from pras_private.companies where id=p_company for update;
 select * into account from pras_private.treasury_accounts where id=p_id and company_id=p_company for update;
 if not found then raise exception 'Select an account defined for this company' using errcode='42501'; end if;
 if account.status='pending_finance' and account.created_by=auth.uid()
  and (account.opening_sar,account.minimum_sar,account.evidence_reference)=(p_opening,p_minimum,evidence) then return; end if;
 if not (account.status='defined' or (account.status='returned' and account.created_by=auth.uid())) then raise exception 'This account no longer awaits its opening balance. Refresh the list.' using errcode='P0001'; end if;
 account_limit:=case account.account_type when 'bank' then company.bank_account_limit else company.cash_box_limit end;
 if account_limit is not null and (select count(*) from pras_private.treasury_accounts
   where company_id=p_company and account_type=account.account_type and status in ('pending_finance','active'))>=account_limit then
  raise exception 'The company has reached its limit for this Treasury account type' using errcode='22023';
 end if;
 update pras_private.treasury_accounts set opening_sar=p_opening,minimum_sar=p_minimum,evidence_reference=evidence,
  created_by=auth.uid(),status='pending_finance',definition_submission_id=p_id,finance_by=null,decision_note=null
  where id=p_id and company_id=p_company and (status='defined' or (status='returned' and created_by=auth.uid()));
 if not found then raise exception 'This account changed. Refresh the list.' using errcode='P0001'; end if;
 insert into pras_private.treasury_account_events(account_id,event,actor_id) values(p_id,'submitted',auth.uid());
end; $$;

create function public.budget_v2_pras_central_decide_opening(p_company uuid,p_id uuid,p_approve boolean,p_note text)
returns void language plpgsql security definer set search_path='' as $$
declare note text:=btrim(coalesce(p_note,''));
begin
 perform budget_v2.require_operations_identity();
 if not pras_private.central_opening_role(p_company,'finance',true) then
   raise exception 'Sign in as a verified Finance Manager with Final Approval for this company' using errcode='42501';
 end if;
 if p_approve is null or length(note)>1000 or (not p_approve and note='') then
  raise exception 'Enter a return reason, or approve the opening balance' using errcode='22023';
 end if;
 update pras_private.treasury_accounts set status=case when p_approve then 'active' else 'returned' end,
  balance_sar=case when p_approve then opening_sar else 0 end, finance_by=auth.uid(),decision_note=nullif(note,'')
 where id=p_id and company_id=p_company and status='pending_finance' and created_by<>auth.uid();
 if not found then raise exception 'An independent Finance Manager must review a pending account for this company' using errcode='42501'; end if;
 insert into pras_private.treasury_account_events(account_id,event,actor_id,note)
 values(p_id,case when p_approve then 'approved' else 'returned' end,auth.uid(),nullif(note,''));
end; $$;
revoke all on function public.budget_v2_pras_central_opening_worklist(),
 public.budget_v2_pras_central_submit_opening(uuid,uuid,numeric,numeric,text),
 public.budget_v2_pras_central_decide_opening(uuid,uuid,boolean,text) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_central_opening_worklist(),
 public.budget_v2_pras_central_submit_opening(uuid,uuid,numeric,numeric,text),
 public.budget_v2_pras_central_decide_opening(uuid,uuid,boolean,text) to authenticated;
