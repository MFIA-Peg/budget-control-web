begin;
create table workspace_org_private.vendor_company_enrollment(
 company_id uuid not null references pras_private.companies(id),
 supplier_id bigint not null references budget_v2.pricing_suppliers(id), phone text,email text,currency text not null check(currency~'^[A-Z]{3}$'),
 version int not null default 1, approved_by uuid not null, approved_at timestamptz not null default clock_timestamp(),
 primary key(company_id,supplier_id)
);
create table workspace_org_private.vendor_registration_requests(
 id uuid primary key, company_id uuid not null, department_id bigint not null,
 supplier_id bigint references budget_v2.pricing_suppliers(id), expected_version int not null default 0,
 vendor_name text not null, phone text,email text,currency text not null check(currency~'^[A-Z]{3}$'),
 state text not null default 'review' check(state in('review','finance','returned','approved')),
 created_by uuid not null, reviewer_by uuid, finance_by uuid, note text,
 created_at timestamptz not null default clock_timestamp(), reviewed_at timestamptz, decided_at timestamptz
);
alter table workspace_org_private.vendor_company_enrollment enable row level security;
alter table workspace_org_private.vendor_registration_requests enable row level security;
revoke all on workspace_org_private.vendor_company_enrollment,workspace_org_private.vendor_registration_requests from public,anon,authenticated;
create function workspace_org_private.vendor_actor(p_company uuid,p_department bigint,p_role text,p_action text) returns boolean
language sql stable set search_path='' as $$
 select exists(select 1 from jsonb_to_recordset(public.budget_v2_my_pricing_assignments())
 as e(company_id uuid,department_id bigint,role_code text,permission_code text)
 where e.company_id=p_company and (p_department is null or e.department_id=p_department)
 and e.role_code=p_role and e.permission_code=p_action)
$$;
revoke all on function workspace_org_private.vendor_actor(uuid,bigint,text,text) from public,anon,authenticated;
create function public.budget_v2_vendor_request_submit(p_company uuid,p_department bigint,p_id uuid,p_name text,p_phone text,p_email text,p_currency text,p_supplier bigint default null,p_expected_version int default 0) returns void
language plpgsql security definer set search_path='' as $$
declare n text:=btrim(p_name); ph text:=nullif(btrim(p_phone),''); em text:=nullif(btrim(p_email),''); curr text:=upper(btrim(p_currency)); v int;
begin
 perform budget_v2.require_operations_identity();
 if not workspace_org_private.vendor_actor(p_company,p_department,'entry','add') or not exists(
 select 1 from workspace_org_private.company_departments c join budget_v2.departments d on d.id=c.shared_department_id
 where c.company_id=p_company and c.shared_department_id=p_department and lower(btrim(d.name))='procurement'
 ) then raise exception 'Procurement Officer access required' using errcode='42501';end if;
 if p_id is null or coalesce(length(n),0) not between 1 and 200 or p_expected_version is null or p_expected_version<0 or
 length(ph)>70 or length(em)>200 or (em is not null and em !~ '^[^ @]+@[^ @]+$') or curr is null or curr !~ '^[A-Z]{3}$'
 then raise exception 'Invalid vendor details or currency' using errcode='22023';end if;
 if p_supplier is not null then
  if not exists(select 1 from budget_v2.pricing_suppliers s where s.id=p_supplier and s.is_active and s.name=n)
  then raise exception 'Choose the exact existing vendor identity' using errcode='22023';end if;
  select version into v from workspace_org_private.vendor_company_enrollment e where e.company_id=p_company and e.supplier_id=p_supplier;
  if coalesce(v,0)<>p_expected_version then raise exception 'Reload the current vendor details' using errcode='40001';end if;
 elsif p_expected_version<>0 or exists(select 1 from budget_v2.pricing_suppliers s where lower(btrim(s.name))=lower(n)) then
  raise exception 'A vendor with this name exists; submit its explicit canonical ID for enrollment' using errcode='23505';
 end if;
 insert into workspace_org_private.vendor_registration_requests(id,company_id,department_id,supplier_id,expected_version,vendor_name,phone,email,currency,created_by)
 values(p_id,p_company,p_department,p_supplier,p_expected_version,n,ph,em,curr,auth.uid());
end $$;
create function public.budget_v2_vendor_request_decide(p_company uuid,p_id uuid,p_action text,p_note text default null) returns bigint
language plpgsql security definer set search_path='' as $$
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
  insert into workspace_org_private.vendor_company_enrollment(company_id,supplier_id,phone,email,currency,approved_by)
  values(p_company,sid,r.phone,r.email,r.currency,actor);
 else
  update workspace_org_private.vendor_company_enrollment set phone=r.phone,email=r.email,currency=r.currency,version=v+1,
   approved_by=actor,approved_at=clock_timestamp() where company_id=p_company and supplier_id=sid;
 end if;
 update workspace_org_private.vendor_registration_requests set supplier_id=sid,state='approved',finance_by=actor,decided_at=clock_timestamp(),note=note_value where id=r.id;
 return sid;
end $$;
create function public.budget_v2_vendor_request_queue(p_company uuid) returns jsonb language sql stable security definer set search_path='' as $$
 select coalesce(jsonb_agg(to_jsonb(q) order by q.created_at desc),'[]'::jsonb) from (
 select r.* from workspace_org_private.vendor_registration_requests r where r.company_id=p_company
 and ((r.created_by=auth.uid() and workspace_org_private.vendor_actor(p_company,r.department_id,'entry','add'))
 or workspace_org_private.vendor_actor(p_company,r.department_id,'reviewer','review')
 or (r.state in('finance','approved','returned') and workspace_org_private.vendor_actor(p_company,null,'approver','approve')))
 order by r.created_at desc limit 100) q
$$;
create function public.budget_v2_vendor_company_catalog(p_company uuid) returns jsonb language sql stable security definer set search_path='' as $$
 select coalesce(jsonb_agg(jsonb_build_object('id',s.id::text,'name',s.name,'currency',e.currency,'phone',e.phone,'email',e.email,'version',e.version) order by s.name),'[]'::jsonb)
 from workspace_org_private.vendor_company_enrollment e join budget_v2.pricing_suppliers s on s.id=e.supplier_id and s.is_active
 where e.company_id=p_company and (workspace_org_private.vendor_actor(p_company,null,'entry','add')
 or workspace_org_private.vendor_actor(p_company,null,'entry','edit') or workspace_org_private.vendor_actor(p_company,null,'approver','approve'))
$$;
revoke all on function public.budget_v2_vendor_request_submit(uuid,bigint,uuid,text,text,text,text,bigint,int),public.budget_v2_vendor_request_decide(uuid,uuid,text,text),public.budget_v2_vendor_request_queue(uuid),public.budget_v2_vendor_company_catalog(uuid) from public,anon;
grant execute on function public.budget_v2_vendor_request_submit(uuid,bigint,uuid,text,text,text,text,bigint,int),public.budget_v2_vendor_request_decide(uuid,uuid,text,text),public.budget_v2_vendor_request_queue(uuid),public.budget_v2_vendor_company_catalog(uuid) to authenticated;
commit;
