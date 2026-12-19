begin;
create table workspace_org_private.vendor_contact_return_history(
 request_id uuid references workspace_org_private.vendor_registration_requests(id), request_revision integer,
 reviewer_by uuid, finance_by uuid, prior_note text, prior_decided_at timestamptz, resubmitted_at timestamptz not null default clock_timestamp(),
 primary key(request_id,request_revision)
);
alter table workspace_org_private.vendor_contact_return_history enable row level security;
revoke all on workspace_org_private.vendor_contact_return_history from public,anon,authenticated;
create function public.budget_v2_vendor_contact_resubmit(p_company uuid,p_id uuid,p_revision int,p_phone text,p_email text,p_currency text) returns void
language plpgsql security definer set search_path='' as $$
declare r workspace_org_private.vendor_registration_requests; ph text:=nullif(btrim(p_phone),''); em text:=nullif(btrim(p_email),''); cur text:=upper(btrim(p_currency));
begin
 perform budget_v2.require_operations_identity();
 select * into r from workspace_org_private.vendor_registration_requests x where x.id=p_id and x.company_id=p_company and x.created_by=auth.uid() for update;
 if not found or not workspace_org_private.vendor_actor(p_company,r.department_id,'entry','add') or r.state<>'returned' or r.expected_version<=0 or r.supplier_id is null then
  raise exception 'Returned contact change unavailable' using errcode='42501';end if;
 if r.request_revision is distinct from p_revision or not exists(select from workspace_org_private.vendor_company_enrollment e where e.company_id=p_company and e.supplier_id=r.supplier_id and e.version=r.expected_version) then
  raise exception 'Vendor record changed; reload before editing' using errcode='40001';end if;
 if length(ph)>70 or length(em)>200 or (em is not null and em !~ '^[^ @]+@[^ @]+$') or cur is null or cur !~ '^[A-Z]{3}$' then
  raise exception 'Invalid contact or currency' using errcode='22023';end if;
 insert into workspace_org_private.vendor_contact_return_history(request_id,request_revision,reviewer_by,finance_by,prior_note,prior_decided_at)
 values(r.id,r.request_revision,r.reviewer_by,r.finance_by,r.note,r.decided_at);
 update workspace_org_private.vendor_registration_requests set phone=ph,email=em,currency=cur,state='review',request_revision=r.request_revision+1,reviewer_by=null,finance_by=null,note=null,reviewed_at=null,decided_at=null where id=r.id;
end $$;
revoke all on function public.budget_v2_vendor_contact_resubmit(uuid,uuid,int,text,text,text) from public,anon;
grant execute on function public.budget_v2_vendor_contact_resubmit(uuid,uuid,int,text,text,text) to authenticated;
commit;
