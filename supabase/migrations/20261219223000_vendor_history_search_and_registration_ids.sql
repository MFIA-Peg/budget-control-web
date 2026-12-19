begin;
alter table workspace_org_private.vendor_registration_requests add column commercial_registration text, add column tax_registration text, add column legal_registration_country text, add column tax_registration_status text;
alter table workspace_org_private.vendor_company_enrollment add column commercial_registration text, add column tax_registration text, add column legal_registration_country text, add column tax_registration_status text;
alter table workspace_org_private.vendor_contact_return_history add column prior_commercial_registration text, add column prior_tax_registration text, add column prior_legal_registration_country text, add column prior_tax_registration_status text;
alter table workspace_org_private.vendor_returned_bank_revisions add column prior_commercial_registration text, add column prior_tax_registration text, add column prior_legal_registration_country text, add column prior_tax_registration_status text;
alter table workspace_org_private.vendor_company_enrollment add column documents_verified boolean not null default false;
create table workspace_org_private.vendor_request_documents(
 request_id uuid not null references workspace_org_private.vendor_registration_requests(id),
 revision integer not null check(revision>0), kind text not null check(kind in('commercial','zakat','address','vat')),
 filename text, mime text, proof bytea, reason text,
 primary key(request_id,revision,kind),
 check((proof is not null and filename is not null and mime is not null and reason is null) or
       (proof is null and filename is null and mime is null and reason is not null))
);
alter table workspace_org_private.vendor_request_documents enable row level security;
revoke all on workspace_org_private.vendor_request_documents from public,anon,authenticated;
create function workspace_org_private.vendor_evidence_complete(p_request uuid,p_revision integer,p_country text,p_tax_status text)
returns boolean language sql stable set search_path='' as $$
 select (select count(*) from workspace_org_private.vendor_request_documents d where d.request_id=p_request
 and d.revision=p_revision and case
  when d.kind='commercial' then d.proof is not null
  when d.kind in('zakat','address') then d.proof is not null or (p_country<>'SA' and d.reason is not null)
  when d.kind='vat' then p_tax_status='registered' and d.proof is not null
  else false end)= case when p_tax_status='registered' then 4 else 3 end
$$;
revoke all on function workspace_org_private.vendor_evidence_complete(uuid,integer,text,text) from public,anon,authenticated;
create function workspace_org_private.vendor_stage_documents(p_id uuid,p_revision integer,p_country text,p_tax_status text,p_docs jsonb)
returns void language plpgsql set search_path='' as $$
declare k text; o jsonb; f text; m text; b bytea; reason_text text; old_doc workspace_org_private.vendor_request_documents;
begin
 if jsonb_typeof(p_docs) is distinct from 'object' or exists(select from jsonb_object_keys(p_docs) x where x not in ('commercial','zakat','address','vat'))
 then raise exception 'Attach the required supplier documents' using errcode='22023';end if;
 foreach k in array array['commercial','zakat','address','vat'] loop
  o:=p_docs->k;f:=null;m:=null;b:=null;reason_text:=null;
  if k='vat' and p_tax_status<>'registered' then
   if o is not null then raise exception 'VAT certificate only applies to registered suppliers' using errcode='22023';end if;
   continue;
  end if;
  if jsonb_typeof(o) is distinct from 'object' or exists(select from jsonb_object_keys(o) x where x not in ('filename','mime','content_base64','reason'))
  then raise exception 'Missing or invalid supplier document: %',k using errcode='22023';end if;
  reason_text:=nullif(btrim(o->>'reason'),'');
  if reason_text is not null then
   if p_country='SA' or k not in('zakat','address') or length(reason_text) not between 5 and 500 or (o- 'reason')<>'{}'::jsonb then
    raise exception 'Only foreign Zakat and National Address allow a not-applicable reason' using errcode='22023';end if;
  else
   f:=btrim(o->>'filename');m:=o->>'mime';
   if f is null or length(f) not between 1 and 120 or f !~ '^[^/\\[:cntrl:]]+$'
      or m is null or m not in ('application/pdf','image/jpeg','image/png')
      or coalesce(length(o->>'content_base64'),0) not between 8 and 2796204
   then raise exception 'Supplier documents must be a PDF, JPEG or PNG of at most 2 MiB: %',k using errcode='22023';end if;
   b:=pras_private.payment_execution_proof(o->>'content_base64',m);
   if b is null or octet_length(b) not between 1 and 2097152 then
    raise exception 'Supplier document exceeds 2 MiB or is invalid: %',k using errcode='22023'; end if;
  end if;
  select * into old_doc from workspace_org_private.vendor_request_documents d where d.request_id=p_id and d.revision=p_revision and d.kind=k;
  if found then
   if (old_doc.filename,old_doc.mime,old_doc.proof,old_doc.reason) is distinct from (f,m,b,reason_text)
   then raise exception 'These documents already exist; open the current request' using errcode='23505';end if;
  else
   insert into workspace_org_private.vendor_request_documents(request_id,revision,kind,filename,mime,proof,reason)
   values(p_id,p_revision,k,f,m,b,reason_text);
  end if;
 end loop;
end $$;
revoke all on function workspace_org_private.vendor_stage_documents(uuid,integer,text,text,jsonb) from public,anon,authenticated;
create function public.budget_v2_vendor_open_registration_evidence(p_company uuid,p_id uuid,p_kind text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare r workspace_org_private.vendor_registration_requests; d workspace_org_private.vendor_request_documents;
begin
 perform budget_v2.require_operations_identity();
 select * into r from workspace_org_private.vendor_registration_requests x where x.id=p_id and x.company_id=p_company;
 if not found or not ((r.created_by=auth.uid() and workspace_org_private.vendor_actor(p_company,r.department_id,'entry','add'))
  or workspace_org_private.vendor_actor(p_company,r.department_id,'reviewer','review')
  or (r.state in('finance','returned','approved') and workspace_org_private.vendor_actor(p_company,null,'approver','approve')))
 then raise exception 'Vendor document access denied' using errcode='42501';end if;
 select * into d from workspace_org_private.vendor_request_documents x where x.request_id=p_id and x.revision=r.request_revision and x.kind=p_kind;
 if not found then raise exception 'No document recorded';end if;
 return jsonb_build_object('filename',d.filename,'mime',d.mime,'content_base64',encode(d.proof,'base64'),'reason',d.reason);
end $$;
revoke all on function public.budget_v2_vendor_open_registration_evidence(uuid,uuid,text) from public,anon,authenticated;
grant execute on function public.budget_v2_vendor_open_registration_evidence(uuid,uuid,text) to authenticated;
create function workspace_org_private.vendor_registration_identifier(p_value text)
returns text language plpgsql immutable set search_path='' as $$
declare v text:=nullif(btrim(p_value),'');
begin
 if v is not null and (length(v)>40 or v !~ '^[A-Za-z0-9][A-Za-z0-9 ./-]*$')
 then raise exception 'Enter a valid commercial or tax registration identifier' using errcode='22023';end if;
 return v;
end $$;
revoke all on function workspace_org_private.vendor_registration_identifier(text) from public,anon,authenticated;
create function workspace_org_private.vendor_details_complete(p_phone text,p_email text,p_country text,p_cr text,p_tax_status text,p_tax text)
returns boolean language sql immutable set search_path='' as $$
 select coalesce(
  p_phone ~ '^[+]?[0-9() .-]{5,30}$' and p_phone ~ '[0-9]' and
  length(p_email) between 3 and 200 and p_email ~ '^[^@[:space:]]+@[^@[:space:]]+[.][^@[:space:]]+$' and
  p_country ~ '^[A-Z]{2}$' and p_cr ~ '^[A-Za-z0-9][A-Za-z0-9 ./-]{0,39}$' and
  case p_tax_status when 'registered' then p_tax ~ '^[A-Za-z0-9][A-Za-z0-9 ./-]{0,39}$'
  when 'not_registered' then p_tax is null when 'not_applicable' then p_tax is null else false end,false)
$$;
revoke all on function workspace_org_private.vendor_details_complete(text,text,text,text,text,text) from public,anon,authenticated;
create function workspace_org_private.vendor_has_company_history(p_company uuid,p_supplier bigint)
returns boolean language sql stable set search_path='' as $$
 select exists(select from budget_v2.pricing_historical_purchases h
  where h.supplier_id=p_supplier and workspace_org_private.pricing_company_for_record(null,h.department_id)=p_company)
$$;
revoke all on function workspace_org_private.vendor_has_company_history(uuid,bigint) from public,anon,authenticated;
create function public.budget_v2_vendor_search_historical(p_company uuid,p_department bigint,p_name text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare t text:=btrim(p_name);
begin
 perform budget_v2.require_operations_identity();
 if p_department is null or not workspace_org_private.vendor_actor(p_company,p_department,'entry','add') or not exists(
   select from workspace_org_private.company_departments c join budget_v2.departments d on d.id=c.shared_department_id
   where c.company_id=p_company and c.shared_department_id=p_department and lower(btrim(d.name))='procurement') then
 raise exception 'Scoped Procurement Officer access required' using errcode='42501'; end if;
 if t is null or length(t)<2 or length(t)>150 then return '[]'::jsonb;end if;
 return (select coalesce(jsonb_agg(jsonb_build_object('id',q.id::text,'name',q.name) order by q.name,q.id),'[]'::jsonb)
 from (select s.id,s.name from budget_v2.pricing_suppliers s where s.is_active and strpos(lower(s.name),lower(t))>0
 and workspace_org_private.vendor_has_company_history(p_company,s.id)
 and not exists(select from workspace_org_private.vendor_company_enrollment e where e.company_id=p_company and e.supplier_id=s.id)
 and not exists(select from workspace_org_private.vendor_registration_requests r where r.company_id=p_company and r.supplier_id=s.id and r.state in('review','finance','returned'))
 order by s.name,s.id limit 40) q);
end $$;
revoke all on function public.budget_v2_vendor_search_historical(uuid,bigint,text) from public,anon,authenticated;
grant execute on function public.budget_v2_vendor_search_historical(uuid,bigint,text) to authenticated;
CREATE OR REPLACE FUNCTION public.budget_v2_vendor_company_catalog(p_company uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select coalesce(jsonb_agg(jsonb_build_object('id',s.id::text,'name',s.name,'currency',e.currency,'phone',e.phone,'email',e.email,'version',e.version,'commercial_registration',e.commercial_registration,'tax_registration',e.tax_registration,'legal_registration_country',e.legal_registration_country,'tax_registration_status',e.tax_registration_status,'pricing_eligible',workspace_org_private.vendor_details_complete(e.phone,e.email,e.legal_registration_country,e.commercial_registration,e.tax_registration_status,e.tax_registration) and e.documents_verified) order by s.name),'[]'::jsonb)
 from workspace_org_private.vendor_company_enrollment e join budget_v2.pricing_suppliers s on s.id=e.supplier_id and s.is_active
 where e.company_id=p_company and workspace_org_private.vendor_details_complete(e.phone,e.email,e.legal_registration_country,e.commercial_registration,e.tax_registration_status,e.tax_registration) and e.documents_verified and (workspace_org_private.vendor_actor(p_company,null,'entry','add')
 or workspace_org_private.vendor_actor(p_company,null,'entry','edit') or workspace_org_private.vendor_actor(p_company,null,'approver','approve'))
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_vendor_company_catalog(p_company uuid,p_include_incomplete boolean)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select coalesce(jsonb_agg(jsonb_build_object('id',s.id::text,'name',s.name,'currency',e.currency,'phone',e.phone,'email',e.email,'version',e.version,'commercial_registration',e.commercial_registration,'tax_registration',e.tax_registration,'legal_registration_country',e.legal_registration_country,'tax_registration_status',e.tax_registration_status,'pricing_eligible',workspace_org_private.vendor_details_complete(e.phone,e.email,e.legal_registration_country,e.commercial_registration,e.tax_registration_status,e.tax_registration) and e.documents_verified) order by s.name),'[]'::jsonb)
 from workspace_org_private.vendor_company_enrollment e join budget_v2.pricing_suppliers s on s.id=e.supplier_id and s.is_active
 where e.company_id=p_company and (p_include_incomplete is true or workspace_org_private.vendor_details_complete(e.phone,e.email,e.legal_registration_country,e.commercial_registration,e.tax_registration_status,e.tax_registration) and e.documents_verified) and (workspace_org_private.vendor_actor(p_company,null,'entry','add')
 or workspace_org_private.vendor_actor(p_company,null,'entry','edit') or workspace_org_private.vendor_actor(p_company,null,'approver','approve'))
$function$;

revoke all on function public.budget_v2_vendor_company_catalog(uuid,boolean) from public,anon,authenticated;
grant execute on function public.budget_v2_vendor_company_catalog(uuid,boolean) to authenticated;
;
CREATE OR REPLACE FUNCTION public.budget_v2_vendor_contact_resubmit(p_company uuid, p_id uuid, p_revision integer, p_phone text, p_email text, p_currency text, p_commercial_registration text, p_tax_registration text, p_legal_registration_country text, p_tax_registration_status text, p_documents jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r workspace_org_private.vendor_registration_requests; ph text:=nullif(btrim(p_phone),''); em text:=nullif(btrim(p_email),''); cur text:=upper(btrim(p_currency));
 cr text; tx text; lc text; ts text;
begin
 perform budget_v2.require_operations_identity();
 cr:=workspace_org_private.vendor_registration_identifier(p_commercial_registration);
 tx:=workspace_org_private.vendor_registration_identifier(p_tax_registration);
 lc:=upper(btrim(p_legal_registration_country)); ts:=btrim(p_tax_registration_status);
 if not workspace_org_private.vendor_details_complete(btrim(p_phone),btrim(p_email),lc,cr,ts,tx)
 then raise exception 'Complete phone, email, legal registration country, business registration and tax status; provide the tax number only if registered' using errcode='22023'; end if;
 select * into r from workspace_org_private.vendor_registration_requests x where x.id=p_id and x.company_id=p_company and x.created_by=auth.uid() for update;
 if not found or not workspace_org_private.vendor_actor(p_company,r.department_id,'entry','add') or r.state<>'returned' or r.expected_version<=0 or r.supplier_id is null then
  raise exception 'Returned contact change unavailable' using errcode='42501';end if;
 if r.request_revision is distinct from p_revision or not exists(select from workspace_org_private.vendor_company_enrollment e where e.company_id=p_company and e.supplier_id=r.supplier_id and e.version=r.expected_version) then
  raise exception 'Vendor record changed; reload before editing' using errcode='40001';end if;
 if length(ph)>70 or length(em)>200 or (em is not null and em !~ '^[^ @]+@[^ @]+$') or cur is null or cur !~ '^[A-Z]{3}$' then
  raise exception 'Invalid contact or currency' using errcode='22023';end if;
 insert into workspace_org_private.vendor_contact_return_history(request_id,request_revision,reviewer_by,finance_by,prior_note,prior_decided_at,prior_commercial_registration,prior_tax_registration,prior_legal_registration_country,prior_tax_registration_status)
 values(r.id,r.request_revision,r.reviewer_by,r.finance_by,r.note,r.decided_at,r.commercial_registration,r.tax_registration,r.legal_registration_country,r.tax_registration_status);
 perform workspace_org_private.vendor_stage_documents(p_id,r.request_revision+1,lc,ts,p_documents);
 update workspace_org_private.vendor_registration_requests set commercial_registration=cr,tax_registration=tx,legal_registration_country=lc,tax_registration_status=ts,phone=ph,email=em,currency=cur,state='review',request_revision=r.request_revision+1,reviewer_by=null,finance_by=null,note=null,reviewed_at=null,decided_at=null where id=r.id;
end $function$
;
revoke all on function public.budget_v2_vendor_contact_resubmit(uuid,uuid,integer,text,text,text) from public,anon,authenticated;
revoke all on function public.budget_v2_vendor_contact_resubmit(uuid,uuid,integer,text,text,text,text,text,text,text,jsonb) from public,anon,authenticated;
grant execute on function public.budget_v2_vendor_contact_resubmit(uuid,uuid,integer,text,text,text,text,text,text,text,jsonb) to authenticated;
CREATE OR REPLACE FUNCTION public.budget_v2_vendor_request_decide(p_company uuid, p_id uuid, p_action text, p_note text DEFAULT NULL::text)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r workspace_org_private.vendor_registration_requests; sid bigint; v int; note_value text:=nullif(btrim(p_note),''); actor uuid:=auth.uid();
begin
 perform budget_v2.require_operations_identity();
 if not (workspace_org_private.vendor_actor(p_company,null,'reviewer','review') or workspace_org_private.vendor_actor(p_company,null,'approver','approve'))
 then raise exception 'Vendor decision access required' using errcode='42501';end if;
 select * into r from workspace_org_private.vendor_registration_requests x where x.id=p_id and x.company_id=p_company for update;
 if not found or actor=r.created_by then raise exception 'Independent vendor decision required' using errcode='42501';end if;
 if p_action is null or p_action not in ('review','approve','return') or length(note_value)>500 or (p_action='return' and note_value is null)
 then raise exception 'Invalid vendor decision' using errcode='22023';end if;
 if r.state='review' and p_action in ('review','return') and workspace_org_private.vendor_actor(p_company,r.department_id,'reviewer','review') then
  update workspace_org_private.vendor_registration_requests set state=case p_action when 'review' then 'finance' else 'returned' end,
   reviewer_by=actor,reviewed_at=clock_timestamp(),note=note_value where id=r.id;return null;
 end if;
 if r.state<>'finance' or p_action not in('approve','return') or actor=r.reviewer_by or not workspace_org_private.vendor_actor(p_company,null,'approver','approve') then
  raise exception 'Independent Finance approval follows Procurement review' using errcode='42501';end if;
 if p_action='return' then
  update workspace_org_private.vendor_registration_requests set state='returned',finance_by=actor,decided_at=clock_timestamp(),note=note_value where id=r.id;return null;
 end if;
 if not workspace_org_private.vendor_details_complete(r.phone,r.email,r.legal_registration_country,r.commercial_registration,r.tax_registration_status,r.tax_registration) then raise exception 'Return this request for complete supplier details before approval' using errcode='22023';end if;
 if not workspace_org_private.vendor_evidence_complete(r.id,r.request_revision,r.legal_registration_country,r.tax_registration_status) then raise exception 'Return this request for the required supplier documents before approval' using errcode='22023';end if;
 sid:=r.supplier_id;
 if sid is null then
  insert into budget_v2.pricing_suppliers(name,phone,email,created_by) values(r.vendor_name,r.phone,r.email,r.created_by) returning id into sid;
 else
  perform 1 from budget_v2.pricing_suppliers s where s.id=sid and s.is_active and s.name=r.vendor_name for update;
  if not found then raise exception 'Vendor identity changed; submit again' using errcode='40001';end if;
 end if;
 select version into v from workspace_org_private.vendor_company_enrollment e where e.company_id=p_company and e.supplier_id=sid for update;
 if coalesce(v,0)<>r.expected_version then raise exception 'Vendor details changed; submit again' using errcode='40001';end if;
 if v is null then
  insert into workspace_org_private.vendor_company_enrollment(company_id,supplier_id,phone,email,currency,approved_by,commercial_registration,tax_registration,legal_registration_country,tax_registration_status,documents_verified)
  values(p_company,sid,r.phone,r.email,r.currency,actor,r.commercial_registration,r.tax_registration,r.legal_registration_country,r.tax_registration_status,true);
 else
  update workspace_org_private.vendor_company_enrollment set phone=r.phone,email=r.email,currency=r.currency,commercial_registration=r.commercial_registration,tax_registration=r.tax_registration,legal_registration_country=r.legal_registration_country,tax_registration_status=r.tax_registration_status,documents_verified=true,version=v+1,
   approved_by=actor,approved_at=clock_timestamp() where company_id=p_company and supplier_id=sid;
 end if;
 update workspace_org_private.vendor_registration_requests set supplier_id=sid,state='approved',finance_by=actor,decided_at=clock_timestamp(),note=note_value where id=r.id;
 return sid;
end $function$
;
CREATE OR REPLACE FUNCTION public.budget_v2_vendor_request_resubmit_with_bank(p_company uuid, p_id uuid, p_revision integer, p_phone text, p_email text, p_currency text, p_bank jsonb, p_commercial_registration text, p_tax_registration text, p_legal_registration_country text, p_tax_registration_status text, p_documents jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r workspace_org_private.vendor_registration_requests; old_bank workspace_org_private.vendor_sealed_bank;
 proof bytea; payload jsonb; sec uuid; v_phone text:=nullif(btrim(p_phone),''); v_email text:=nullif(btrim(p_email),''); curr text:=upper(btrim(p_currency));
 allow_keys text[]:=array['bank','holder','country','currency','bic','intermediary','intermediary_bic','kind','number','account_number','proof_name','proof_mime','proof_base64'];
 cr text; tx text; lc text; ts text;
begin
 perform budget_v2.require_operations_identity();
 cr:=workspace_org_private.vendor_registration_identifier(p_commercial_registration);
 tx:=workspace_org_private.vendor_registration_identifier(p_tax_registration);
 lc:=upper(btrim(p_legal_registration_country)); ts:=btrim(p_tax_registration_status);
 if not workspace_org_private.vendor_details_complete(btrim(p_phone),btrim(p_email),lc,cr,ts,tx)
 then raise exception 'Complete phone, email, legal registration country, business registration and tax status; provide the tax number only if registered' using errcode='22023'; end if;
 select * into r from workspace_org_private.vendor_registration_requests v where v.id=p_id and v.company_id=p_company for update;
 if not found or r.created_by is distinct from auth.uid() or
 not coalesce(workspace_org_private.vendor_actor(p_company,r.department_id,'entry','add'),false) then
   raise exception 'Only the assigned submitting Procurement Officer may correct this request' using errcode='42501';
 end if;
 if r.request_revision is distinct from p_revision or r.state<>'returned' or r.expected_version<>0 then
   raise exception 'Reload the returned initial registration before resubmitting' using errcode='40001';
 end if;
 if (v_phone is not null and (v_phone !~ '^[+]?[0-9() .-]{5,30}$' or v_phone !~ '[0-9]')) or
 (v_email is not null and (length(v_email)>200 or v_email !~ '^[^@[:space:]]+@[^@[:space:]]+[.][^@[:space:]]+$'))
 or curr is null or curr !~ '^[A-Z]{3}$' or jsonb_typeof(p_bank) is distinct from 'object'
 or exists(select from jsonb_object_keys(p_bank) k where not(k=any(allow_keys))) then
   raise exception 'Check contact, currency and bank proof' using errcode='22023';
 end if;
 perform workspace_org_private.validate_vendor_bank_stage(p_id,p_bank);
 proof:=pras_private.payment_execution_proof(p_bank->>'proof_base64',p_bank->>'proof_mime');
 payload:=p_bank-array['proof_name','proof_mime','proof_base64'];
 select * into strict old_bank from workspace_org_private.vendor_sealed_bank b where b.request_id=p_id and b.secret_id is not null for update;
 insert into workspace_org_private.vendor_returned_bank_revisions(
  request_id,request_revision,created_by,reviewer_by,finance_by,returned_note,reviewed_at,decided_at,proof_sha256,prior_last_four,prior_commercial_registration,prior_tax_registration,prior_legal_registration_country,prior_tax_registration_status)
 values(p_id,r.request_revision,r.created_by,r.reviewer_by,r.finance_by,r.note,r.reviewed_at,r.decided_at,
  pg_catalog.sha256(old_bank.proof_bytes),old_bank.last_four,r.commercial_registration,r.tax_registration,r.legal_registration_country,r.tax_registration_status);
 sec:=vault.create_secret(payload::text,null,'Sealed vendor bank intake',null);
 update workspace_org_private.vendor_sealed_bank set secret_id=sec,
   last_four=right(regexp_replace(upper(p_bank->>'number'),'[[:space:]-]','','g'),4),
   proof_bytes=proof,proof_name=p_bank->>'proof_name',proof_mime=p_bank->>'proof_mime',sealed_at=clock_timestamp()
 where request_id=p_id;
 perform workspace_org_private.vendor_stage_documents(p_id,r.request_revision+1,lc,ts,p_documents);
 update workspace_org_private.vendor_registration_requests set commercial_registration=cr,tax_registration=tx,legal_registration_country=lc,tax_registration_status=ts,phone=v_phone,email=v_email,currency=curr,request_revision=r.request_revision+1,
   state='review',reviewer_by=null,finance_by=null,note=null,reviewed_at=null,decided_at=null where id=p_id;
 delete from vault.secrets where id=old_bank.secret_id;
end $function$
;
revoke all on function public.budget_v2_vendor_request_resubmit_with_bank(uuid,uuid,integer,text,text,text,jsonb) from public,anon,authenticated;
revoke all on function public.budget_v2_vendor_request_resubmit_with_bank(uuid,uuid,integer,text,text,text,jsonb,text,text,text,text,jsonb) from public,anon,authenticated;
grant execute on function public.budget_v2_vendor_request_resubmit_with_bank(uuid,uuid,integer,text,text,text,jsonb,text,text,text,text,jsonb) to authenticated;
CREATE OR REPLACE FUNCTION public.budget_v2_vendor_request_submit_with_bank(p_company uuid, p_department bigint, p_id uuid, p_name text, p_phone text, p_email text, p_currency text, p_supplier bigint, p_expected_version integer, p_bank jsonb, p_commercial_registration text, p_tax_registration text, p_legal_registration_country text, p_tax_registration_status text, p_documents jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare sealed uuid; proof bytea; bank_payload jsonb; old_req workspace_org_private.vendor_registration_requests; prior workspace_org_private.vendor_sealed_bank; old_payload jsonb; allow_keys text[]:=array['bank','holder','country','currency','bic','intermediary','intermediary_bic','kind','number','account_number','proof_name','proof_mime','proof_base64'];
 cr text; tx text; lc text; ts text;
begin
 -- Serialize retries and require identical data; do not replace snapshots.
 perform budget_v2.require_operations_identity();
 cr:=workspace_org_private.vendor_registration_identifier(p_commercial_registration);
 tx:=workspace_org_private.vendor_registration_identifier(p_tax_registration);
 lc:=upper(btrim(p_legal_registration_country)); ts:=btrim(p_tax_registration_status);
 if not workspace_org_private.vendor_details_complete(btrim(p_phone),btrim(p_email),lc,cr,ts,tx)
 then raise exception 'Complete phone, email, legal registration country, business registration and tax status; provide the tax number only if registered' using errcode='22023'; end if;
 if not coalesce(workspace_org_private.vendor_actor(p_company,p_department,'entry','add'),false) then
  raise exception 'Procurement Officer access required' using errcode='42501'; end if;
 perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('vendor-bank-intake:'||p_id::text,0));
 if p_expected_version=0 then
   if p_bank is null or jsonb_typeof(p_bank) is distinct from 'object' then raise exception 'Initial bank ownership proof is required' using errcode='22023'; end if;
   if length(btrim(p_name))>150 or (nullif(btrim(p_phone),'') is not null and
     (btrim(p_phone) !~ '^[+]?[0-9() .-]{5,30}$' or btrim(p_phone) !~ '[0-9]'))
     or (nullif(btrim(p_email),'') is not null and (length(btrim(p_email))>254 or
       btrim(p_email) !~ '^[^@[:space:]]+@[^@[:space:]]+[.][^@[:space:]]+$')) then
     raise exception 'Check the beneficiary name and contact details' using errcode='22023';
   end if;
   if exists(select from jsonb_object_keys(p_bank) k where not(k=any(allow_keys))) then raise exception 'Invalid initial bank data' using errcode='22023';end if;
   perform workspace_org_private.validate_vendor_bank_stage(p_id,p_bank);
   proof:=pras_private.payment_execution_proof(p_bank->>'proof_base64',p_bank->>'proof_mime');
   bank_payload:=p_bank-array['proof_name','proof_mime','proof_base64'];
 elsif p_bank is not null then
   raise exception 'Later account changes use verified payee administration' using errcode='22023';
 end if;
 if p_expected_version=0 and p_supplier is not null then
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('vendor-history:'||p_company::text||':'||p_supplier::text,0));
 end if;
 select * into old_req from workspace_org_private.vendor_registration_requests r where r.id=p_id for update;
 if found then
   if old_req.created_by is distinct from auth.uid() or
    (old_req.company_id,old_req.department_id,old_req.supplier_id,old_req.expected_version,old_req.vendor_name,old_req.phone,old_req.email,old_req.currency,old_req.commercial_registration,old_req.tax_registration,old_req.legal_registration_country,old_req.tax_registration_status)
    is distinct from (p_company,p_department,p_supplier,p_expected_version,btrim(p_name),nullif(btrim(p_phone),''),nullif(btrim(p_email),''),upper(btrim(p_currency)),cr,tx,lc,ts) then
      raise exception 'Vendor request ID is already used; open the existing request' using errcode='23505';
   end if;
   perform workspace_org_private.vendor_stage_documents(p_id,old_req.request_revision,lc,ts,p_documents);
   if p_expected_version>0 then return; end if;
   select * into prior from workspace_org_private.vendor_sealed_bank t where t.request_id=p_id;
   select v.decrypted_secret::jsonb into old_payload from vault.decrypted_secrets v where v.id=prior.secret_id;
   if old_payload is distinct from bank_payload or prior.proof_bytes is distinct from proof
     or prior.proof_name is distinct from p_bank->>'proof_name' or prior.proof_mime is distinct from p_bank->>'proof_mime' then
      raise exception 'Vendor bank request already exists; open its review record' using errcode='23505';
   end if;
   return;
 end if;
 if p_expected_version=0 and p_supplier is not null and not workspace_org_private.vendor_has_company_history(p_company,p_supplier) then
   raise exception 'Select a historical supplier from this company' using errcode='42501';end if;
 if p_expected_version=0 and p_supplier is not null and exists(select from workspace_org_private.vendor_registration_requests r where r.company_id=p_company and r.supplier_id=p_supplier and r.state in('review','finance','returned')) then
   raise exception 'There is already an open request for this historical vendor' using errcode='23505';end if;
 perform public.budget_v2_vendor_request_submit(p_company,p_department,p_id,p_name,p_phone,p_email,p_currency,p_supplier,p_expected_version);
 perform workspace_org_private.vendor_stage_documents(p_id,1,lc,ts,p_documents);
 update workspace_org_private.vendor_registration_requests set commercial_registration=cr,tax_registration=tx,legal_registration_country=lc,tax_registration_status=ts where id=p_id;
 if p_expected_version>0 then return;end if;
 sealed:=vault.create_secret(bank_payload::text,null,'Sealed vendor bank intake',null);
 insert into workspace_org_private.vendor_sealed_bank(request_id,secret_id,last_four,staged_by,proof_bytes,proof_name,proof_mime)
 values(p_id,sealed,right(regexp_replace(upper(p_bank->>'number'),'[[:space:]-]','','g'),4),auth.uid(),proof,p_bank->>'proof_name',p_bank->>'proof_mime');
end $function$
;
revoke all on function public.budget_v2_vendor_request_submit_with_bank(uuid,bigint,uuid,text,text,text,text,bigint,integer,jsonb) from public,anon,authenticated;
revoke all on function public.budget_v2_vendor_request_submit_with_bank(uuid,bigint,uuid,text,text,text,text,bigint,integer,jsonb,text,text,text,text,jsonb) from public,anon,authenticated;
grant execute on function public.budget_v2_vendor_request_submit_with_bank(uuid,bigint,uuid,text,text,text,text,bigint,integer,jsonb,text,text,text,text,jsonb) to authenticated;
CREATE OR REPLACE FUNCTION budget_v2.pricing_write_comparison(p_payload jsonb, p_submit boolean)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
 v_user uuid := auth.uid(); v_role text; v_id bigint; v_no text; v_date date; v_requested_id bigint; v_old_status text; v_creator uuid;
 v_supplier jsonb; v_item jsonb; v_offer jsonb; v_sid bigint; v_csid bigint;
 v_item_id bigint; v_offer_id bigint; v_item_no integer; v_supplier_no integer;
 v_award_no integer; v_offer_count integer; v_supplier_count integer;
 v_alternative text; v_price_note text; v_alternative_key uuid;
 v_variant_schema text:=p_payload->>'offer_variant_schema';
 v_scoped boolean:=workspace_org_private.pricing_uses_scoped_roles(); v_target_dept bigint; v_target_project bigint; v_company uuid; v_previous jsonb:='{}'::jsonb;
begin
 if v_user is null then raise exception 'Authentication required'; end if;
 if v_variant_schema is not null and v_variant_schema not in ('1','2') then
   raise exception 'Reload the comparison editor; unsupported offer variant schema';
 end if;
 if v_scoped then
  v_target_dept:=nullif(p_payload->>'department_id','')::bigint;
  if p_submit then raise exception 'Submit through the verified workflow' using errcode='42501'; end if;
  if nullif(p_payload->>'order_id','') is not null then
   select project_id into v_target_project from budget_v2.orders o where o.id=(p_payload->>'order_id')::bigint
   and (o.primary_department_id=v_target_dept or exists(select from budget_v2.order_departments od where od.order_id=o.id and od.department_id=v_target_dept));
   if not found or v_target_project is null then raise exception 'No accessible purchase request' using errcode='42501'; end if;
  end if;
  if nullif(p_payload->>'comparison_id','') is not null then
   select c.created_by,c.status,c.project_id into v_creator,v_old_status,v_target_project
   from budget_v2.pricing_comparisons c where c.id=(p_payload->>'comparison_id')::bigint
   and c.department_id=v_target_dept and c.created_by=v_user
   and c.target_order_id is not distinct from nullif(p_payload->>'order_id','')::bigint for update;
   if not found then raise exception 'No accessible comparison' using errcode='42501';end if;
  else v_creator:=v_user;v_old_status:='new';end if;
  if not coalesce(workspace_org_private.pricing_scope_matches(v_target_project,v_target_dept,
   case when v_old_status='new' then 'add' else 'edit' end,v_old_status,v_creator,null,false),false)
  then raise exception 'This comparison is outside the assigned scope' using errcode='42501';end if;
  v_role:='scoped_entry';
 else
  select role into v_role from budget_v2.pricing_members where user_id=v_user and active;
 end if;
 if v_role is null then raise exception 'No active Supplier Pricing permission' using errcode='42501'; end if;
 if v_scoped then
  v_company:=workspace_org_private.pricing_company_for_record(v_target_project,v_target_dept);
  if v_company is null then raise exception 'Comparison company is ambiguous' using errcode='42501';end if;
 end if;
 if length(btrim(coalesce(p_payload->>'title','')))=0 then raise exception 'Comparison title is required'; end if;
 if jsonb_typeof(p_payload->'items') is distinct from 'array' or jsonb_array_length(p_payload->'items')=0 then raise exception 'At least one item is required'; end if;
 if jsonb_typeof(p_payload->'suppliers') is distinct from 'array' or jsonb_array_length(p_payload->'suppliers')=0 then raise exception 'At least one supplier is required'; end if;
 perform budget_v2.pricing_reconcile_shared_masters(p_payload);
 v_supplier_count := jsonb_array_length(p_payload->'suppliers');
 if exists(select value->>'supplier_id' from jsonb_array_elements(p_payload->'suppliers') group by 1 having count(*)>1) then raise exception 'Supplier names must be unique within a comparison'; end if;
 v_date := coalesce(nullif(p_payload->>'date','')::date,current_date);
 v_requested_id := nullif(p_payload->>'comparison_id','')::bigint;
 if v_requested_id is null then
  v_no := 'PR-'||to_char(v_date,'YYYYMMDD')||'-'||upper(substr(gen_random_uuid()::text,1,8));
  insert into budget_v2.pricing_comparisons(comparison_no,title,comparison_date,notes,status,created_by,submitted_at)
  values(v_no,left(btrim(p_payload->>'title'),300),v_date,nullif(p_payload->>'notes',''),case when p_submit then 'submitted' else 'draft' end,v_user,case when p_submit then now() else null end) returning id into v_id;
  if v_scoped then update budget_v2.pricing_comparisons set department_id=v_target_dept where id=v_id; end if;
 else
  select status,created_by,comparison_no into v_old_status,v_creator,v_no
  from budget_v2.pricing_comparisons where id=v_requested_id for update;
  if v_creator is distinct from v_user or v_old_status not in ('draft','returned') then
   raise exception 'Only your own draft or returned comparison can be edited';
  end if;
  if v_variant_schema is distinct from '2' and exists (
    select 1 from budget_v2.pricing_offers o where o.comparison_id=v_requested_id and
    (o.alternative_key is not null or (v_variant_schema is distinct from '1' and o.price_note is not null))
  ) then raise exception 'Reload the updated comparison editor before changing alternatives or price notes';end if;
  v_id := v_requested_id;
  update budget_v2.pricing_comparisons set title=left(btrim(p_payload->>'title'),300),comparison_date=v_date,
   notes=nullif(p_payload->>'notes',''),status=case when p_submit then 'submitted' else 'draft' end,
   submitted_at=case when p_submit then now() else null end,returned_by=null,returned_at=null,return_reason=null,
   updated_at=now() where id=v_id;
  if exists(select 1
    from budget_v2.pricing_comparison_suppliers cs
    join jsonb_array_elements(p_payload->'suppliers') proposed(supplier)
      on lower(btrim(proposed.supplier->>'name'))=lower(btrim(cs.supplier_name_snapshot))
    where cs.comparison_id=v_id and cs.quote_discount_sar>0
     and not (proposed.supplier ? 'quote_discount_sar' and proposed.supplier ? 'quote_discount_mode')) then
    raise exception 'Reload this comparison before changing suppliers with a saved quote discount';
  end if;
  delete from budget_v2.pricing_awards where comparison_id=v_id;
  delete from budget_v2.pricing_offers where comparison_id=v_id;
  delete from budget_v2.pricing_items where comparison_id=v_id;
  select coalesce(jsonb_object_agg(cs.supplier_id::text,cs.supplier_name_snapshot),'{}'::jsonb) into v_previous
  from budget_v2.pricing_comparison_suppliers cs where cs.comparison_id=v_id and cs.supplier_id is not null;
  delete from budget_v2.pricing_comparison_suppliers where comparison_id=v_id;
 end if;
 for v_supplier,v_supplier_no in select value,(ordinality-1)::integer from jsonb_array_elements(p_payload->'suppliers') with ordinality loop
  if length(btrim(coalesce(v_supplier->>'name','')))=0 then raise exception 'Supplier name is required'; end if;
  if coalesce(v_supplier->>'supplier_id','') !~ '^[1-9][0-9]{0,18}$'
   or coalesce(v_supplier->>'confirm_master_new','false')<>'false' or v_supplier?'master_details'
  then raise exception 'Choose an approved canonical vendor ID' using errcode='22023';end if;
  v_sid:=(v_supplier->>'supplier_id')::bigint;
  if not exists(select from budget_v2.pricing_suppliers x join workspace_org_private.vendor_company_enrollment e on e.supplier_id=x.id
   where x.id=v_sid and x.is_active and e.company_id=v_company and workspace_org_private.vendor_details_complete(e.phone,e.email,e.legal_registration_country,e.commercial_registration,e.tax_registration_status,e.tax_registration) and e.documents_verified
   and (x.name=btrim(v_supplier->>'name') or (v_previous->>(v_sid::text))=btrim(v_supplier->>'name')))
  then raise exception 'Vendor is not approved for this comparison company' using errcode='42501';end if;
  if v_supplier->>'quote_discount_sar' is not null and
   ((v_supplier->>'quote_discount_sar') !~ '^[0-9]{1,13}([.][0-9]{1,2})?$'
    or ((v_supplier->>'quote_discount_sar')::numeric>0 and coalesce(v_supplier->>'quote_discount_mode','') not in ('proportional','full_quote_only'))) then
   raise exception 'Enter a valid SAR quote discount and its supplier condition';
  end if;
  insert into budget_v2.pricing_comparison_suppliers(comparison_id,supplier_id,sort_order,supplier_name_snapshot,payment_terms,quote_discount_sar,quote_discount_mode)
  values(v_id,v_sid,v_supplier_no+1,btrim(v_supplier->>'name'),nullif(btrim(v_supplier->>'payment_terms'),''),
    coalesce((v_supplier->>'quote_discount_sar')::numeric,0),coalesce(nullif(v_supplier->>'quote_discount_mode',''),'full_quote_only')) returning id into v_csid;
 end loop;
 for v_item,v_item_no in select value,ordinality::integer from jsonb_array_elements(p_payload->'items') with ordinality loop
  if length(btrim(coalesce(v_item->>'description','')))=0 or coalesce((v_item->>'quantity')::numeric,0)<=0 or length(btrim(coalesce(v_item->>'unit','')))=0 then
   raise exception 'Every item needs a description, positive quantity, and unit';
  end if;
  insert into budget_v2.pricing_items(comparison_id,line_no,item_code,description,model_year,quantity,unit)
  values(v_id,v_item_no,nullif(btrim(v_item->>'item_code'),''),btrim(v_item->>'description'),nullif(v_item->>'model_year','')::integer,(v_item->>'quantity')::numeric,btrim(v_item->>'unit')) returning id into v_item_id;
  v_award_no := nullif(v_item->>'award_supplier_index','')::integer; v_offer_count := 0;
  for v_offer in select value from jsonb_array_elements(coalesce(v_item->'offers','[]'::jsonb)) loop
   select (ordinality-1)::integer into v_supplier_no from jsonb_array_elements(p_payload->'suppliers') with ordinality
    where value->>'supplier_id'=v_offer->>'supplier_id';
   if v_supplier_no is null then raise exception 'Offer supplier does not match a participant'; end if;
   select cs.id,s.id into v_csid,v_sid from budget_v2.pricing_comparison_suppliers cs
    join budget_v2.pricing_suppliers s on s.id=cs.supplier_id
    where cs.comparison_id=v_id and cs.supplier_id::text=v_offer->>'supplier_id';
   if coalesce(jsonb_typeof(v_offer->'alternative_description'),'null') not in ('null','string')
      or coalesce(jsonb_typeof(v_offer->'price_note'),'null') not in ('null','string') then
     raise exception 'Alternative specifications and price notes must be text';end if;
   v_alternative:=nullif(btrim(v_offer->>'alternative_description'),'');
   v_price_note:=nullif(btrim(v_offer->>'price_note'),'');
   if v_offer ? 'alternative_description' and v_offer->'alternative_description'<>'null'::jsonb and v_alternative is null
     then raise exception 'Enter the alternative specifications';end if;
   if char_length(v_alternative)>400 or char_length(v_price_note)>600 then
     raise exception 'Maximum 400 characters for alternative specifications and 600 for a price note';end if;
   v_alternative_key:=null;
   if v_alternative is null then
     if v_offer->>'alternative_key' is not null then
       raise exception 'An original offer cannot have an alternative row key';end if;
   else
     if p_submit then
       raise exception 'Save this comparison as a draft and send it through the item-by-item workflow';end if;
     if v_variant_schema='2' then
       if coalesce(jsonb_typeof(v_offer->'alternative_key'),'null')<>'string' or
          coalesce(v_offer->>'alternative_key','') !~* '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$' then
         raise exception 'Each alternative offer needs a valid alternative row key';end if;
       v_alternative_key:=(v_offer->>'alternative_key')::uuid;
       if exists(select 1 from budget_v2.pricing_offers o where o.comparison_id=v_id and o.item_id=v_item_id
         and o.alternative_key=v_alternative_key and o.alternative_description is distinct from v_alternative) then
         raise exception 'Quotes on the same alternative row must use the same specifications';end if;
     elsif v_variant_schema='1' and v_offer->>'alternative_key' is null then
       if exists(select 1 from budget_v2.pricing_offers o where o.comparison_id=v_id and o.item_id=v_item_id
         and o.comparison_supplier_id=v_csid and o.alternative_key is not null) then
         raise exception 'Reload the editor to add multiple alternatives for one supplier';end if;
       v_alternative_key:=gen_random_uuid();
     else
       raise exception 'Reload the updated comparison editor before saving an alternative offer';
     end if;
   end if;
   if exists(select 1 from budget_v2.pricing_offers o where o.comparison_id=v_id and o.item_id=v_item_id
      and o.comparison_supplier_id=v_csid and o.alternative_key is not distinct from v_alternative_key)
     then raise exception 'A supplier can quote each item or alternative row only once';end if;
   insert into budget_v2.pricing_offers(comparison_id,item_id,comparison_supplier_id,gross_unit_price_sar,discount_percent,created_by,alternative_description,price_note,alternative_key,quote_basis_qty)
   values(v_id,v_item_id,v_csid,(v_offer->>'gross_unit_price_sar')::numeric,coalesce(nullif(v_offer->>'discount_percent','')::numeric,0),v_user,v_alternative,v_price_note,v_alternative_key,(v_item->>'quantity')::numeric)
   returning id into v_offer_id;
   v_offer_count := v_offer_count+1;
   if v_award_no=v_supplier_no and v_alternative is null then
    insert into budget_v2.pricing_awards(comparison_id,item_id,offer_id,selected_by) values(v_id,v_item_id,v_offer_id,v_user);
   end if;
  end loop;
  if p_submit and (v_offer_count=0 or v_award_no is null or not exists(select 1 from budget_v2.pricing_awards a where a.comparison_id=v_id and a.item_id=v_item_id)) then
   raise exception 'Every item needs offers and a selected winning supplier before submission';
  end if;
 end loop;
 if exists(
  select 1 from budget_v2.pricing_comparison_suppliers cs where cs.comparison_id=v_id
    and cs.quote_discount_sar>coalesce((select sum(round(o.net_unit_price_sar*i.quantity,2))
     from budget_v2.pricing_offers o join budget_v2.pricing_items i on i.id=o.item_id
     where o.comparison_supplier_id=cs.id and o.alternative_key is null and o.alternative_description is null),0)
 ) then raise exception 'Quote discount exceeds the supplier subtotal of original items';end if;
 insert into budget_v2.pricing_audit_log(actor,entity_type,entity_id,action,details)
 values(v_user,'comparison',v_id,case when p_submit then 'submitted' else 'created' end,
  jsonb_build_object('comparison_no',v_no,'item_count',v_item_no,'supplier_count',v_supplier_count));
 return jsonb_build_object('id',v_id,'comparison_no',v_no,'status',case when p_submit then 'submitted' else 'draft' end);
end;
$function$;
;
CREATE OR REPLACE FUNCTION workspace_org_private.vendor_assert_comparison_enrolled(p_comparison bigint)
 RETURNS void
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
declare company uuid;
begin
 select workspace_org_private.pricing_company_for_record(c.project_id,c.department_id) into company
 from budget_v2.pricing_comparisons c where c.id=p_comparison;
 if company is null or not exists(select from budget_v2.pricing_comparison_suppliers cs where cs.comparison_id=p_comparison) or exists(
 select 1 from budget_v2.pricing_comparison_suppliers cs where cs.comparison_id=p_comparison and not exists(
  select 1 from workspace_org_private.vendor_company_enrollment e join budget_v2.pricing_suppliers s on s.id=e.supplier_id and s.is_active
  where e.company_id=company and e.supplier_id=cs.supplier_id and workspace_org_private.vendor_details_complete(e.phone,e.email,e.legal_registration_country,e.commercial_registration,e.tax_registration_status,e.tax_registration) and e.documents_verified))
 then raise exception 'All comparison vendors must be approved for the comparison company before workflow or issuance' using errcode='42501';end if;
end $function$
;
revoke all on function public.budget_v2_vendor_request_submit(uuid,bigint,uuid,text,text,text,text,bigint,integer) from public,anon,authenticated;
commit;
