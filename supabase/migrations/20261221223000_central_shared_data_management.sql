begin;
-- Independent, company-scoped master-data permission; never confers operating roles.
create table workspace_org_private.shared_data_grants (
 company_id uuid not null references pras_private.companies(id),
 member uuid not null references budget_v2.members(user_id) on delete cascade,
 register_group text not null check(register_group in ('customers','beneficiaries')),
 permission text not null check(permission in ('read','add','edit')),
 granted_by uuid not null, granted_at timestamptz not null default now(),
 primary key(company_id,member,register_group,permission)
);
create table workspace_org_private.shared_data_settings (
 company_id uuid primary key references pras_private.companies(id),
 temporary_vendor_edit boolean not null default false,
 updated_by uuid, updated_at timestamptz not null default now()
);
create table workspace_org_private.shared_data_events (
 id bigint generated always as identity primary key, company_id uuid not null,
 actor uuid not null, action text not null, register_group text not null,
 record_id text, occurred_at timestamptz not null default now(), context jsonb not null default '{}'::jsonb
);
alter table workspace_org_private.shared_data_grants enable row level security;
alter table workspace_org_private.shared_data_settings enable row level security;
alter table workspace_org_private.shared_data_events enable row level security;
revoke all on workspace_org_private.shared_data_grants,workspace_org_private.shared_data_settings,workspace_org_private.shared_data_events from public,anon,authenticated;

create function workspace_org_private.shared_data_session() returns boolean
language sql stable set search_path='' as $$
 select auth.uid() is not null and auth.jwt()->>'aal'='aal2'
 and exists(select from jsonb_array_elements(case when jsonb_typeof(auth.jwt()->'amr')='array' then auth.jwt()->'amr' else '[]'::jsonb end) a where a->>'method' in ('totp','mfa/totp'))
 and exists(select from budget_v2.members m join auth.users u on u.id=m.user_id join auth.sessions s on s.user_id=u.id
  where m.user_id=auth.uid() and m.active and m.removed_at is null and not m.system_admin
  and u.raw_app_meta_data->>'workspace_first_login_pending' is distinct from 'true'
  and s.id::text=lower(coalesce(auth.jwt()->>'session_id','')) and (s.not_after is null or s.not_after>now()))
$$;

create function workspace_org_private.shared_data_member_company(p_company uuid,p_member uuid) returns boolean
language sql stable set search_path='' as $$
 select exists(select from budget_v2.members m where m.user_id=p_member and m.active and m.removed_at is null and not m.system_admin)
 and (exists(select from workspace_org_private.employee_home_org h where h.user_id=p_member and h.company_id=p_company)
   or exists(select from pras_private.central_nodes n where n.member=p_member and n.path=p_company::text))
$$;

create function workspace_org_private.shared_data_finance(p_company uuid) returns boolean
language sql stable set search_path='' as $$
 select workspace_org_private.shared_data_session() and (
 workspace_org_private.finance_solo_allowed(p_company,auth.uid()) or
 exists(select from pras_private.central_effective e join pras_private.departments pd on pd.id::text=e.department_id
  join workspace_org_private.company_departments cd on cd.company_id=e.company_id and cd.shared_department_id=pd.shared_id
  join budget_v2.departments d on d.id=cd.shared_department_id
  where e.member=auth.uid() and e.company_id=p_company and lower(btrim(d.name))='financial'
  and ((e.portal='budget' and split_part(e.path,'/',4)='approver') or (e.portal='pras' and split_part(e.path,'/',4)='finance')) and split_part(e.path,'/',5)='approve'))
$$;

create function workspace_org_private.shared_data_can(p_company uuid,p_group text,p_action text) returns boolean
language sql stable set search_path='' as $$
 select coalesce(p_group in ('customers','beneficiaries') and p_action in ('read','add','edit')
  and exists(select from pras_private.companies where id=p_company)
  and workspace_org_private.shared_data_session()
  and (workspace_org_private.shared_data_finance(p_company) or
   (workspace_org_private.shared_data_member_company(p_company,auth.uid()) and exists(select from workspace_org_private.shared_data_grants g
     where g.company_id=p_company and g.member=auth.uid() and g.register_group=p_group and g.permission=p_action))),false)
$$;

create function workspace_org_private.shared_vendor_temporary_edit(p_company uuid) returns boolean
language sql stable set search_path='' as $$
 select coalesce((select s.temporary_vendor_edit from workspace_org_private.shared_data_settings s where s.company_id=p_company),false)
$$;

-- Temporary completion permitted only in the company explicitly enabled for MFIA's finance-operational work.
insert into workspace_org_private.shared_data_settings(company_id,temporary_vendor_edit)
 select distinct company_id,true from workspace_org_private.finance_solo_grants where enabled
 on conflict do nothing;

create function public.budget_v2_shared_data_access() returns jsonb language sql stable security definer set search_path='' as $$
 select coalesce(jsonb_agg(q.c order by q.c->>'name'),'[]'::jsonb) from (
 select jsonb_build_object('id',c.id,'name',c.name,'finance',workspace_org_private.shared_data_finance(c.id),
  'temporary_vendor_edit',workspace_org_private.shared_vendor_temporary_edit(c.id),
  'customers',jsonb_build_object('read',workspace_org_private.shared_data_can(c.id,'customers','read'),'add',workspace_org_private.shared_data_can(c.id,'customers','add'),'edit',workspace_org_private.shared_data_can(c.id,'customers','edit')),
  'beneficiaries',jsonb_build_object('read',workspace_org_private.shared_data_can(c.id,'beneficiaries','read'),'add',workspace_org_private.shared_data_can(c.id,'beneficiaries','add'),'edit',workspace_org_private.shared_data_can(c.id,'beneficiaries','edit'))) c
 from pras_private.companies c where workspace_org_private.shared_data_finance(c.id) or exists(
  select from workspace_org_private.shared_data_grants g where g.company_id=c.id and g.member=auth.uid() and workspace_org_private.shared_data_can(c.id,g.register_group,g.permission))
 ) q
$$;

create function public.budget_v2_shared_data_permission_directory(p_company uuid) returns jsonb
language plpgsql stable security definer set search_path='' as $$
begin
 if not workspace_org_private.shared_data_finance(p_company) then raise exception 'Finance Manager permission required' using errcode='42501';end if;
 return jsonb_build_object('temporary_vendor_edit',workspace_org_private.shared_vendor_temporary_edit(p_company),
 'members',coalesce((select jsonb_agg(jsonb_build_object('id',m.user_id,'name',m.display_name,'grants',
  coalesce((select jsonb_agg(g.register_group||'/'||g.permission order by g.register_group,g.permission) from workspace_org_private.shared_data_grants g
  where g.company_id=p_company and g.member=m.user_id),'[]'::jsonb)) order by m.display_name,m.user_id)
 from budget_v2.members m where m.user_id<>auth.uid() and workspace_org_private.shared_data_member_company(p_company,m.user_id)),'[]'::jsonb));
end $$;

create function public.budget_v2_shared_data_permission_save(p_company uuid,p_member uuid,p_grants text[],p_expected text[]) returns void
language plpgsql security definer set search_path='' as $$
declare old text[];
begin
 if not workspace_org_private.shared_data_finance(p_company) or auth.uid()=p_member or not workspace_org_private.shared_data_member_company(p_company,p_member)
 then raise exception 'Cannot assign this employee' using errcode='42501';end if;
 if p_grants is null or cardinality(p_grants)>6 or exists(select from unnest(p_grants) x where x is null or x not in ('customers/read','customers/add','customers/edit','beneficiaries/read','beneficiaries/add','beneficiaries/edit'))
 then raise exception 'Invalid Shared Data permission' using errcode='22023';end if;
 perform pg_advisory_xact_lock(hashtextextended('shared-data-acl:'||p_company||':'||p_member,0));
 select coalesce(array_agg(g.register_group||'/'||g.permission order by g.register_group,g.permission),'{}'::text[]) into old from workspace_org_private.shared_data_grants g where g.company_id=p_company and g.member=p_member;
 if old is distinct from coalesce(array(select distinct x from unnest(p_expected) x order by x),'{}'::text[]) then raise exception 'Permissions changed. Refresh before saving.' using errcode='40001';end if;
 delete from workspace_org_private.shared_data_grants where company_id=p_company and member=p_member;
 insert into workspace_org_private.shared_data_grants(company_id,member,register_group,permission,granted_by)
 select distinct p_company,p_member,split_part(x,'/',1),split_part(x,'/',2),auth.uid() from unnest(p_grants) x;
 insert into workspace_org_private.shared_data_events(company_id,actor,action,register_group,record_id,context)
 values(p_company,auth.uid(),'permissions','shared',p_member::text,jsonb_build_object('previous',old,'current',p_grants));
end $$;

create function public.budget_v2_shared_data_temporary_vendor_edit(p_company uuid,p_enabled boolean) returns void
language plpgsql security definer set search_path='' as $$
begin
 if not workspace_org_private.shared_data_finance(p_company) or p_enabled is null then raise exception 'Finance Manager permission required' using errcode='42501';end if;
 insert into workspace_org_private.shared_data_settings(company_id,temporary_vendor_edit,updated_by)
 values(p_company,p_enabled,auth.uid()) on conflict(company_id) do update set temporary_vendor_edit=excluded.temporary_vendor_edit,updated_by=excluded.updated_by,updated_at=now();
 insert into workspace_org_private.shared_data_events(company_id,actor,action,register_group,context)
 values(p_company,auth.uid(),'temporary_vendor_edit','beneficiaries',jsonb_build_object('enabled',p_enabled));
end $$;

revoke all on function workspace_org_private.shared_data_session(),workspace_org_private.shared_data_member_company(uuid,uuid),workspace_org_private.shared_data_finance(uuid),workspace_org_private.shared_data_can(uuid,text,text),workspace_org_private.shared_vendor_temporary_edit(uuid) from public,anon,authenticated;
revoke all on function public.budget_v2_shared_data_access(),public.budget_v2_shared_data_permission_directory(uuid),public.budget_v2_shared_data_permission_save(uuid,uuid,text[],text[]),public.budget_v2_shared_data_temporary_vendor_edit(uuid,boolean) from public,anon,authenticated;
grant execute on function public.budget_v2_shared_data_access(),public.budget_v2_shared_data_permission_directory(uuid),public.budget_v2_shared_data_permission_save(uuid,uuid,text[],text[]),public.budget_v2_shared_data_temporary_vendor_edit(uuid,boolean) to authenticated;

-- Discovery reuses the existing batched request, not a separate network call.
do $copy$
declare f text;
begin
 f:=pg_get_functiondef('public.budget_v2_scoped_shared_data(text)'::regprocedure);
 execute replace(f,'public.budget_v2_scoped_shared_data(','public.budget_v2_scoped_shared_data_readonly_legacy(');
end $copy$;
revoke all on function public.budget_v2_scoped_shared_data_readonly_legacy(text) from public,anon,authenticated;
create or replace function public.budget_v2_scoped_shared_data(p_register text) returns jsonb
language plpgsql stable security definer set search_path='' as $$
begin
 if p_register='access' then return to_jsonb(exists(
   select from pras_private.companies c where workspace_org_private.shared_data_finance(c.id) or exists(
   select from workspace_org_private.shared_data_grants g where g.company_id=c.id and g.member=auth.uid() and workspace_org_private.shared_data_can(c.id,g.register_group,g.permission)))
   or public.budget_v2_scoped_shared_data_readonly_legacy('access')='true'::jsonb);end if;
 return public.budget_v2_scoped_shared_data_readonly_legacy(p_register);
end $$;
revoke all on function public.budget_v2_scoped_shared_data(text) from public,anon,authenticated;
grant execute on function public.budget_v2_scoped_shared_data(text) to authenticated;

-- Shared master permissions are independent of payment/approval grants. A
-- temporary completion exception is company-scoped and cannot create an ID.
create function workspace_org_private.vendor_operational_actor(p_company uuid,p_department bigint,p_role text,p_action text)
returns boolean language sql stable set search_path='' as $$
 select exists(select 1 from jsonb_to_recordset(public.budget_v2_my_pricing_assignments())
 as e(company_id uuid,department_id bigint,role_code text,permission_code text)
 where e.company_id=p_company and (p_department is null or e.department_id=p_department)
 and e.role_code=p_role and e.permission_code=p_action)
$$;
revoke all on function workspace_org_private.vendor_operational_actor(uuid,bigint,text,text) from public,anon,authenticated;
create or replace function workspace_org_private.vendor_actor(p_company uuid,p_department bigint,p_role text,p_action text)
returns boolean language sql stable set search_path='' as $$
 select workspace_org_private.vendor_operational_actor(p_company,p_department,p_role,p_action)
 or (p_role='entry' and p_action in ('add','edit') and (
   workspace_org_private.shared_data_can(p_company,'beneficiaries','add')
   or workspace_org_private.shared_data_can(p_company,'beneficiaries','edit'))
   and (p_department is null or exists(select from workspace_org_private.company_departments c
     join budget_v2.departments d on d.id=c.shared_department_id
     where c.company_id=p_company and c.shared_department_id=p_department and lower(btrim(d.name))='procurement')))
$$;
revoke all on function workspace_org_private.vendor_actor(uuid,bigint,text,text) from public,anon,authenticated;

create function workspace_org_private.vendor_temporary_editor(p_company uuid,p_department bigint)
returns boolean language sql stable set search_path='' as $$
 select coalesce(workspace_org_private.shared_vendor_temporary_edit(p_company),false) and exists(
   select from jsonb_to_recordset(public.budget_v2_my_pricing_assignments()) as g(company_id uuid,department_id bigint,role_code text,permission_code text)
   join workspace_org_private.company_departments c on c.company_id=g.company_id and c.shared_department_id=g.department_id
   join budget_v2.departments d on d.id=g.department_id and lower(btrim(d.name))='procurement'
   where g.company_id=p_company and (p_department is null or g.department_id=p_department)
   and g.role_code='entry' and g.permission_code='add')
$$;
revoke all on function workspace_org_private.vendor_temporary_editor(uuid,bigint) from public,anon,authenticated;

create function workspace_org_private.require_shared_vendor_write(p_company uuid,p_department bigint,p_supplier bigint,p_new boolean)
returns void language plpgsql stable set search_path='' as $$
begin
 perform budget_v2.require_operations_identity();
 if p_new is true or p_supplier is null then
   if coalesce(workspace_org_private.shared_data_can(p_company,'beneficiaries','add'),false) then return;end if;
   raise exception 'New supplier registration is available only in Shared Data to users with Add permission' using errcode='42501';
 end if;
 if not exists(select from budget_v2.pricing_suppliers s where s.id=p_supplier and s.is_active and
    (workspace_org_private.vendor_has_company_history(p_company,s.id) or exists(select from workspace_org_private.vendor_company_enrollment e where e.company_id=p_company and e.supplier_id=s.id))) then
   raise exception 'Choose an existing supplier for this company' using errcode='42501';
 end if;
 if coalesce(workspace_org_private.shared_data_can(p_company,'beneficiaries','edit'),false) or workspace_org_private.vendor_temporary_editor(p_company,p_department) then return; end if;
 raise exception 'Supplier update requires Shared Data Edit permission or the temporary completion exception' using errcode='42501';
end $$;
revoke all on function workspace_org_private.require_shared_vendor_write(uuid,bigint,bigint,boolean) from public,anon,authenticated;

create function public.budget_v2_shared_vendor_access()
returns jsonb language sql stable security definer set search_path='' as $$
 with capabilities as materialized (
 select c.id company_id,c.name company,
 workspace_org_private.shared_data_can(c.id,'beneficiaries','read') as shared_read,
 workspace_org_private.shared_data_can(c.id,'beneficiaries','add') as shared_add,
 workspace_org_private.shared_data_can(c.id,'beneficiaries','edit') as shared_edit
 from pras_private.companies c
 ), scoped as (select * from capabilities where shared_read or shared_add or shared_edit),
 procurement as (
 select s.*,min(d.id) department_id
 from scoped s join workspace_org_private.company_departments l on l.company_id=s.company_id
 join budget_v2.departments d on d.id=l.shared_department_id and lower(btrim(d.name))='procurement'
 group by s.company_id,s.company,s.shared_read,s.shared_add,s.shared_edit having count(distinct d.id)=1
 ), grants as (
 select s.company_id,s.company,p.department_id,'Procurement'::text department,
 case when p.department_id is not null and (s.shared_add or s.shared_edit) then 'entry' else 'shared' end role_code,
 case when p.department_id is not null and (s.shared_add or s.shared_edit) then 'add' else 'read' end permission_code,s.shared_read,s.shared_add,s.shared_edit
 from scoped s left join procurement p using(company_id)
 union all
 select s.company_id,s.company,g.department_id,g.department,g.role_code,g.permission_code,s.shared_read,s.shared_add,s.shared_edit
 from scoped s cross join jsonb_to_recordset(public.budget_v2_my_pricing_assignments()) as g(company_id uuid,department_id bigint,department text,role_code text,permission_code text)
 where g.company_id=s.company_id and g.role_code in ('reviewer','approver')
 )
 select coalesce(jsonb_agg(to_jsonb(g) order by g.company,g.role_code,g.department_id),'[]'::jsonb) from grants g
$$;
revoke all on function public.budget_v2_shared_vendor_access() from public,anon,authenticated;
grant execute on function public.budget_v2_shared_vendor_access() to authenticated;

-- Gate all classified registration entry points without changing their bank
-- validation, version checks, sealed evidence, workflow or audit trail.
do $patch$
declare f text; a text; b text; fn regprocedure;
begin
 f:=pg_get_functiondef('public.budget_v2_vendor_request_submit_with_bank(uuid,bigint,uuid,text,text,text,text,bigint,integer,jsonb,text,text,text,text,jsonb)'::regprocedure);
 a:='perform budget_v2.require_operations_identity();';b:=a||$new$
 perform workspace_org_private.require_shared_vendor_write(p_company,p_department,p_supplier,p_supplier is null);$new$;
 if (length(f)-length(replace(f,a,'')))/length(a)<>1 then raise exception 'Unexpected vendor submit authorization anchor';end if;execute replace(f,a,b);

 for fn in select unnest(array[
 'public.budget_v2_vendor_request_resubmit_with_bank(uuid,uuid,integer,text,text,text,jsonb,text,text,text,text,jsonb)'::regprocedure,
 'public.budget_v2_vendor_contact_resubmit(uuid,uuid,integer,text,text,text,text,text,text,text,jsonb)'::regprocedure]) loop
 f:=pg_get_functiondef(fn);
 a:='perform budget_v2.require_operations_identity();';b:=a||$new$
 perform workspace_org_private.require_shared_vendor_write(p_company,
   (select q.department_id from workspace_org_private.vendor_registration_requests q where q.company_id=p_company and q.id=p_id),
   (select q.supplier_id from workspace_org_private.vendor_registration_requests q where q.company_id=p_company and q.id=p_id),
   coalesce((select q.intake_created_supplier from workspace_org_private.vendor_registration_requests q where q.company_id=p_company and q.id=p_id),true));$new$;
 if (length(f)-length(replace(f,a,'')))/length(a)<>1 then raise exception 'Unexpected vendor resubmission authorization anchor';end if;execute replace(f,a,b);
 end loop;
 -- The private legacy submit still performs its original downstream checks;
 -- only the externally callable classified route reaches it.
 f:=pg_get_functiondef('public.budget_v2_vendor_pricing_options(uuid)'::regprocedure);
 a:='if not (workspace_org_private.vendor_actor(p_company,null,''entry'',''add'') or workspace_org_private.vendor_actor(p_company,null,''entry'',''edit''))';
 b:='if not (workspace_org_private.vendor_operational_actor(p_company,null,''entry'',''add'') or workspace_org_private.vendor_operational_actor(p_company,null,''entry'',''edit'') or workspace_org_private.shared_data_can(p_company,''beneficiaries'',''read'') or workspace_org_private.shared_data_can(p_company,''beneficiaries'',''edit''))';
 if (length(f)-length(replace(f,a,'')))/length(a)<>1 then raise exception 'Unexpected vendor options scope anchor';end if;f:=replace(f,a,b);
 a:='begin';b:='declare completion_allowed boolean;begin';
 if (length(f)-length(replace(f,a,'')))/length(a)<>1 then raise exception 'Unexpected vendor options declaration';end if;f:=replace(f,a,b);
 a:='return (with departments as materialized (';
 b:='completion_allowed:=coalesce(workspace_org_private.vendor_temporary_editor(p_company,null),false);'||chr(10)||a;
 if (length(f)-length(replace(f,a,'')))/length(a)<>1 then raise exception 'Unexpected vendor options permission location';end if;f:=replace(f,a,b);
 a:= $old$'request_id',(select r.id$old$;
 b:= $new$'can_complete',completion_allowed and x.state in ('approved','needs_completion','returned') and not exists(select from workspace_org_private.vendor_registration_requests nr where nr.company_id=p_company and nr.supplier_id=x.id and nr.intake_created_supplier and nr.state='returned'), 'request_id',(select r.id$new$;
 if (length(f)-length(replace(f,a,'')))/length(a)<>1 then raise exception 'Unexpected vendor options projection';end if;execute replace(f,a,b);
 for fn in select unnest(array['public.budget_v2_vendor_company_catalog(uuid)'::regprocedure,'public.budget_v2_vendor_company_catalog(uuid,boolean)'::regprocedure]) loop
 f:=pg_get_functiondef(fn);
 a:='or workspace_org_private.vendor_actor(p_company,null,''approver'',''approve''))';
 b:='or workspace_org_private.vendor_operational_actor(p_company,null,''approver'',''approve'') or workspace_org_private.shared_data_can(p_company,''beneficiaries'',''read'') or workspace_org_private.shared_data_can(p_company,''beneficiaries'',''edit''))';
 if (length(f)-length(replace(f,a,'')))/length(a)<>1 then raise exception 'Unexpected vendor catalog scope anchor';end if;f:=replace(f,a,b);execute replace(f,'workspace_org_private.vendor_actor(','workspace_org_private.vendor_operational_actor(');
 end loop;
end $patch$;

-- Other beneficiaries are managed through the dedicated shared register, not
-- PRAS payment entry. Reading or editing does not grant bank officer rights.
create function public.budget_v2_pras_shared_payee_companies()
returns jsonb language sql stable security definer set search_path='' as $$
 select coalesce(jsonb_agg(jsonb_build_object('id',c.id,'code',c.code,'name',c.name,
 'can_add',workspace_org_private.shared_data_can(c.id,'beneficiaries','add'),
 'can_edit',workspace_org_private.shared_data_can(c.id,'beneficiaries','edit'),
 'bank_access',false) order by c.name),'[]'::jsonb)
 from pras_private.companies c where workspace_org_private.shared_data_can(c.id,'beneficiaries','read')
 or workspace_org_private.shared_data_can(c.id,'beneficiaries','add') or workspace_org_private.shared_data_can(c.id,'beneficiaries','edit')
$$;
revoke all on function public.budget_v2_pras_shared_payee_companies() from public,anon,authenticated;
grant execute on function public.budget_v2_pras_shared_payee_companies() to authenticated;

create function public.budget_v2_pras_shared_payee_registry(p_company uuid,p_query text,p_page integer)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare term text:=lower(btrim(coalesce(p_query,''))); may_edit boolean;
begin
 perform budget_v2.require_operations_identity();
 may_edit:=coalesce(workspace_org_private.shared_data_can(p_company,'beneficiaries','edit'),false);
 if not (may_edit or coalesce(workspace_org_private.shared_data_can(p_company,'beneficiaries','read'),false)) then
   return '[]'::jsonb; -- Add-only can register but cannot browse the register.
 end if;
 if length(term)>150 or p_page is null or p_page not between 0 and 100000 then
   raise exception 'Invalid registry search' using errcode='22023';end if;
 return coalesce((select jsonb_agg(to_jsonb(q) order by q.number desc) from (
 select b.id,b.beneficiary_no as number,'BEN-'||b.beneficiary_no as reference,b.name,b.beneficiary_type,b.status,
 b.document_expiry,b.version,b.payment_hold,b.document_expiry<(now() at time zone 'Asia/Riyadh')::date as expired,
 b.registration_policy->>'kind' as registration_kind,case when may_edit then b.registration_policy end as registration_policy,
 false as bank_access,may_edit as editable,false as deletable,
 case when may_edit then jsonb_build_object('phone',b.contact_phone,'alternate',b.alternate_phone,'email',b.contact_email) end as contact,
 case when may_edit then (select coalesce(jsonb_agg(jsonb_build_object('id',a.id,'bank',a.bank_name,'last_four',a.last_four,
  'currency',a.currency,'country',a.country,'registration_proof_pending',a.registration_proof_pending) order by a.replaces_id nulls first,a.updated_at,a.id),'[]'::jsonb)
  from pras_private.beneficiary_bank_accounts a where a.beneficiary_id=b.id and a.status='approved') end as accounts
 from pras_private.beneficiaries b where b.company_id=p_company and b.status<>'removed'
 and not exists(select from pras_private.canonical_vendor_beneficiaries l where l.company_id=p_company and l.beneficiary_id=b.id)
 and (term='' or strpos(lower(b.name),term)>0 or term in (b.beneficiary_no::text,'ben-'||b.beneficiary_no))
 order by b.beneficiary_no desc limit 26 offset 25*p_page
 )q),'[]'::jsonb);
end $$;
revoke all on function public.budget_v2_pras_shared_payee_registry(uuid,text,integer) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_shared_payee_registry(uuid,text,integer) to authenticated;

do $patch$
declare f text; a text; b text;
begin
 f:=pg_get_functiondef('public.budget_v2_pras_save_classified_payee(uuid,integer,uuid,jsonb,jsonb,jsonb)'::regprocedure);
 a:='perform pras_private.require_payee_company(p_company);';
 b:=$new$if not coalesce(workspace_org_private.shared_data_can(p_company,'beneficiaries',case when p_version is null then 'add' else 'edit' end),false) then
  raise exception 'Shared Data beneficiary registration permission is required' using errcode='42501';end if;$new$;
 if (length(f)-length(replace(f,a,'')))/length(a)<>1 then raise exception 'Unexpected payee scope anchor';end if;f:=replace(f,a,b);
 a:='(b.created_by<>auth.uid() and not pras_private.payee_bank_officer(p_company))';
 b:=$new$(not coalesce(workspace_org_private.shared_data_can(p_company,'beneficiaries','edit'),false) or exists(select from pras_private.canonical_vendor_beneficiaries l where l.company_id=p_company and l.beneficiary_id=b.id))$new$;
 if (length(f)-length(replace(f,a,'')))/length(a)<>1 then raise exception 'Unexpected payee owner anchor';end if;execute replace(f,a,b);
end $patch$;
-- Existing creator/treasury deletion route is retired along with operational
-- registry management. No cash or bank payment itself is modified.
revoke execute on function public.budget_v2_pras_remove_verified_payee(uuid,uuid,integer) from public,anon,authenticated;

-- One canonical project, one comparison department per transaction, multiple
-- participating departments in the company's project/Client PO catalog.
-- Existing project ownership and historical transaction links are not removed.
create table workspace_org_private.shared_project_department_definition (
 project_id bigint not null references budget_v2.projects(id),
 company_id uuid not null,
 primary_department_id bigint not null,
 updated_by uuid not null,
 updated_at timestamptz not null default clock_timestamp(),
 primary key(project_id,company_id),
 foreign key(company_id,primary_department_id)
  references workspace_org_private.company_departments(company_id,shared_department_id)
);
alter table workspace_org_private.shared_project_department_definition enable row level security;
revoke all on workspace_org_private.shared_project_department_definition from public,anon,authenticated;

-- A department must map to exactly one company; matching its name is never enough.
create function workspace_org_private.shared_department_company(p_department bigint)
returns uuid language sql stable set search_path='' as $$
 select case when count(*)=1 then (array_agg(x.company_id))[1] end
 from workspace_org_private.company_departments x
 join budget_v2.shared_companies c on c.id=x.company_id
 where x.shared_department_id=p_department
$$;
revoke all on function workspace_org_private.shared_department_company(bigint) from public,anon,authenticated;

-- Resolve the company of an existing order without conflating its participating
-- departments with a financial transaction's owner. Fail closed on ambiguity.
create function workspace_org_private.shared_project_order_company(p_order bigint)
returns uuid language sql stable set search_path='' as $$
 with ord as (
  select o.id,o.primary_department_id,p.department_id owner_department,o.secondary_department_ids
  from budget_v2.orders o join budget_v2.projects p on p.id=o.project_id where o.id=p_order
 ), departments as (
  select coalesce(primary_department_id,owner_department) id from ord
  union select unnest(secondary_department_ids) from ord
  union select d.department_id from budget_v2.order_departments d join ord o on d.order_id=o.id
 ), companies as (
  select workspace_org_private.shared_department_company(id) company
    from departments where id is not null
 )
 select case when count(*)>0 and count(*)=count(company) and count(distinct company)=1 then
  (array_agg(company))[1] end from companies
$$;
revoke all on function workspace_org_private.shared_project_order_company(bigint) from public,anon,authenticated;

-- Global projects have no legacy owner. Existing explicitly linked departments
-- and approved registration requests establish company identity, not the mere
-- fact that the project is global. Legacy projects retain their one owner.
create function workspace_org_private.shared_project_company_exists(p_company uuid,p_project bigint)
returns boolean language sql stable set search_path='' as $$
 select exists (
  select from budget_v2.projects p where p.id=p_project and
   (workspace_org_private.shared_department_company(p.department_id)=p_company
    or (p.budget_shared_global and p.department_id is null and (
       exists(select from workspace_org_private.shared_project_department_definition d
        where d.project_id=p.id and d.company_id=p_company)
       or exists(select from budget_v2.project_departments d where d.project_id=p.id
          and workspace_org_private.shared_department_company(d.department_id)=p_company)
       or exists(select from budget_v2.orders o where o.project_id=p.id
          and workspace_org_private.shared_project_order_company(o.id)=p_company)
       or exists(select from project_budget_live.master_requests r where r.kind='project'
          and r.state='approved' and r.canonical_id=p.id and r.company_id=p_company)
    )))
 )
$$;
revoke all on function workspace_org_private.shared_project_company_exists(uuid,bigint) from public,anon,authenticated;

create function workspace_org_private.shared_project_departments_model(p_company uuid,p_project bigint)
returns jsonb language plpgsql stable set search_path='' as $$
declare project budget_v2.projects%rowtype;
 primary_id bigint;
 primary_candidates bigint[];
 participants bigint[];
 choices jsonb;
begin
 select * into project from budget_v2.projects p where p.id=p_project;
 if not found or not workspace_org_private.shared_project_company_exists(p_company,p_project) then
  raise exception 'Project is outside this shared company' using errcode='42501';
 end if;
 select d.primary_department_id into primary_id
 from workspace_org_private.shared_project_department_definition d
 where d.project_id=p_project and d.company_id=p_company;
 primary_id:=coalesce(project.department_id,primary_id);
 -- Preserve the original native PRAS owner of a global project when it has
 -- already been linked. Native payment_company_projects remains singular.
 if primary_id is null then
  select d.shared_id into primary_id
  from pras_private.projects p
  join pras_private.payment_company_projects l on l.project_id=p.id
  join pras_private.departments d on d.id=l.department_id
  where p.shared_id=p_project and l.company_id=p_company
    and workspace_org_private.shared_department_company(d.shared_id)=p_company;
 end if;
 if primary_id is null then
  select array_agg(distinct o.primary_department_id) into primary_candidates
  from budget_v2.orders o where o.project_id=p_project and
   workspace_org_private.shared_project_order_company(o.id)=p_company and o.primary_department_id is not null;
  if cardinality(primary_candidates)=1 then primary_id:=primary_candidates[1]; end if;
 end if;
 select coalesce(array_agg(x.id order by x.id),'{}'::bigint[]) into participants from (
  select primary_id id where primary_id is not null
  union select d.department_id from budget_v2.project_departments d where d.project_id=p_project
    and workspace_org_private.shared_department_company(d.department_id)=p_company
  union select o.primary_department_id from budget_v2.orders o where o.project_id=p_project and
    workspace_org_private.shared_project_order_company(o.id)=p_company and o.primary_department_id is not null
  union select x.id from budget_v2.orders o cross join lateral unnest(o.secondary_department_ids) x(id)
    where o.project_id=p_project and workspace_org_private.shared_project_order_company(o.id)=p_company
  union select d.department_id from budget_v2.orders o join budget_v2.order_departments d on d.order_id=o.id
    where o.project_id=p_project and workspace_org_private.shared_project_order_company(o.id)=p_company
 ) x;
 select coalesce(jsonb_agg(jsonb_build_object('id',d.id,'name',d.name) order by d.name,d.id),'[]'::jsonb)
 into choices from budget_v2.departments d
 where workspace_org_private.shared_department_company(d.id)=p_company;
 return jsonb_build_object('project_id',p_project,'primary_department_id',primary_id,
  'primary_locked',primary_id is not null,'department_ids',to_jsonb(participants),'departments',choices);
end $$;
revoke all on function workspace_org_private.shared_project_departments_model(uuid,bigint) from public,anon,authenticated;

-- Called solely by checked Shared Data create/edit entry points. All mutations
-- run under the enclosing transaction. Existing participants are additive-only:
-- offboarding an existing participant needs a separate history-safe review.
create function workspace_org_private.shared_project_departments_apply(p_company uuid,p_project bigint,p_primary bigint,p_additional bigint[])
returns jsonb language plpgsql volatile set search_path='' as $$
declare project budget_v2.projects%rowtype;
 model jsonb;
 existing bigint[];
 requested bigint[];
 order_ids bigint[];
 open_order bigint;
 count_updated integer:=0;
begin
 if auth.uid() is null or p_company is null or p_primary is null or p_additional is null
    or array_position(p_additional,null::bigint) is not null
    or cardinality(p_additional)>500
 then raise exception 'Select a primary department and valid additional departments' using errcode='22023';end if;
 select * into project from budget_v2.projects p where p.id=p_project for update;
 if not found or project.customer_id is null or not workspace_org_private.shared_project_company_exists(p_company,p_project)
 then raise exception 'Project is outside this shared company' using errcode='42501';end if;
 model:=workspace_org_private.shared_project_departments_model(p_company,p_project);
 if model->>'primary_department_id' is not null and (model->>'primary_department_id')::bigint<>p_primary then
  raise exception 'Primary department is already recorded; historical ownership is preserved' using errcode='22023';
 end if;
 select array_agg(distinct id order by id) into requested from unnest(array[p_primary]||p_additional) u(id);
 if exists(select from unnest(requested) u(id)
   where workspace_org_private.shared_department_company(id) is distinct from p_company)
 then raise exception 'One or more departments are outside this company or ambiguous' using errcode='42501';end if;
 select coalesce(array_agg(value::bigint),'{}'::bigint[]) into existing
 from jsonb_array_elements_text(model->'department_ids') x(value);
 if not existing<@requested then
  raise exception 'Existing participants cannot be removed here; no historical links were changed' using errcode='22023';end if;

 -- Lock orders to serialize updates with other Shared Data edits. A global
 -- project may be explicitly shared by two companies, but an order cannot.
 perform 1 from budget_v2.orders o where o.project_id=p_project and o.closed_at is null
  order by o.id for update;
 if exists(
  select from budget_v2.orders o where o.project_id=p_project and o.closed_at is null
   and (workspace_org_private.shared_department_company(coalesce(o.primary_department_id,project.department_id))=p_company
     or exists(select from budget_v2.order_departments d where d.order_id=o.id
         and workspace_org_private.shared_department_company(d.department_id)=p_company)
     or exists(select from unnest(o.secondary_department_ids) x(id)
         where workspace_org_private.shared_department_company(x.id)=p_company))
   and workspace_org_private.shared_project_order_company(o.id) is distinct from p_company)
 then raise exception 'An open purchase order has ambiguous company participation; repair its mapping first' using errcode='42501';end if;
 select coalesce(array_agg(o.id order by o.id),'{}'::bigint[]) into order_ids
 from budget_v2.orders o where o.project_id=p_project and o.closed_at is null
   and workspace_org_private.shared_project_order_company(o.id)=p_company;
 if exists(select from budget_v2.orders o where o.id=any(order_ids)
   and o.customer_id<>project.customer_id)
 then raise exception 'A purchase order has a different customer; no links were changed' using errcode='22023';end if;

 insert into workspace_org_private.shared_project_department_definition(project_id,company_id,primary_department_id,updated_by)
 values(p_project,p_company,p_primary,auth.uid())
 on conflict(project_id,company_id) do update set updated_by=excluded.updated_by,updated_at=clock_timestamp();
 insert into budget_v2.project_departments(project_id,department_id)
 select p_project,id from unnest(requested) u(id) on conflict do nothing;
 insert into budget_v2.department_customers(department_id,customer_id)
 select id,project.customer_id from unnest(requested) u(id) on conflict do nothing;
 foreach open_order in array order_ids loop
  insert into budget_v2.order_departments(order_id,project_id,department_id)
   select open_order,p_project,id from unnest(requested) u(id) on conflict do nothing;
  update budget_v2.orders o set secondary_department_ids=array(
    select distinct id from unnest(o.secondary_department_ids||requested) u(id)
     where id is distinct from coalesce(o.primary_department_id,p_primary) order by id
  ) where o.id=open_order;
  count_updated:=count_updated+1;
 end loop;
 insert into workspace_org_private.shared_data_events(company_id,actor,action,register_group,record_id,context)
 values(p_company,auth.uid(),'project_participation','customers',p_project::text,
    jsonb_build_object('primary_department_id',p_primary,'previous_department_ids',to_jsonb(existing),
                       'department_ids',to_jsonb(requested),'open_orders_updated',count_updated));
 return workspace_org_private.shared_project_departments_model(p_company,p_project)
     ||jsonb_build_object('orders_updated',count_updated);
end $$;
revoke all on function workspace_org_private.shared_project_departments_apply(uuid,bigint,bigint,bigint[]) from public,anon,authenticated;

create function public.budget_v2_shared_project_departments(p_company uuid,p_project bigint)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
 if not (coalesce(workspace_org_private.shared_data_can(p_company,'customers','read'),false)
     or coalesce(workspace_org_private.shared_data_can(p_company,'customers','edit'),false))
 then raise exception 'Shared Data customer access is required' using errcode='42501';end if;
 return workspace_org_private.shared_project_departments_model(p_company,p_project);
end $$;
create function public.budget_v2_shared_project_departments_save(p_company uuid,p_project bigint,p_primary bigint,p_additional bigint[])
returns jsonb language plpgsql security definer set search_path='' as $$
begin
 if not coalesce(workspace_org_private.shared_data_can(p_company,'customers','edit'),false)
 then raise exception 'Shared Data customer edit permission is required' using errcode='42501';end if;
 return workspace_org_private.shared_project_departments_apply(p_company,p_project,p_primary,p_additional);
end $$;
revoke all on function public.budget_v2_shared_project_departments(uuid,bigint),public.budget_v2_shared_project_departments_save(uuid,bigint,bigint,bigint[]) from public,anon,authenticated;
grant execute on function public.budget_v2_shared_project_departments(uuid,bigint),public.budget_v2_shared_project_departments_save(uuid,bigint,bigint,bigint[]) to authenticated;

-- The existing writer already requires the order's department link. Resolve
-- explicit global project/company enrollment as well as a legacy primary owner.
-- Keep transaction permission checks unchanged.
CREATE OR REPLACE FUNCTION workspace_org_private.pricing_company_for_record(p_project bigint,p_department bigint)
 RETURNS uuid LANGUAGE sql STABLE SET search_path TO '' AS $function$
 with project as (select p.* from budget_v2.projects p where p.id=p_project),
 requested as (
  select workspace_org_private.shared_department_company(coalesce(p_department,(select department_id from project))) company
 ), global_companies as (
  select distinct d.company_id company from workspace_org_private.company_departments d
    where p_department is null and exists(select from project p where p.budget_shared_global
      and workspace_org_private.shared_project_company_exists(d.company_id,p.id))
 )
 select case
   when p_project is null then r.company
   when exists(select from project p where not p.budget_shared_global or p.department_id is not null)
   then case when exists(select from project p where workspace_org_private.shared_department_company(p.department_id)=r.company) then r.company end
   when r.company is not null and workspace_org_private.shared_project_company_exists(r.company,p_project) then r.company
   when p_department is null and (select count(*) from global_companies)=1 then (select company from global_companies)
 end from requested r
$function$;
-- Explicit project participation is a catalog association, not a grant to
-- other departments' comparisons. Keep independent visibility scoped to the
-- comparison and its actual item-routing departments on configured projects.
-- Legacy, nonconfigured orders retain the previous conservative scope.
CREATE OR REPLACE FUNCTION workspace_org_private.pricing_independent_visible(p_comparison bigint, p_download boolean)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 with scope as (
  select c.*,workspace_org_private.pricing_company_for_record(c.project_id,c.department_id) as company_id,
   array[c.department_id]||array(select distinct i.target_department_id from budget_v2.pricing_items i
       where i.comparison_id=c.id and i.target_department_id is not null)
   ||case when c.target_order_id is null or exists(
     select from workspace_org_private.shared_project_department_definition d
     where d.project_id=c.project_id and d.company_id=workspace_org_private.pricing_company_for_record(c.project_id,c.department_id)
     and exists(select from budget_v2.order_departments od where od.order_id=c.target_order_id and od.department_id=c.department_id)
   ) then array[]::bigint[] else coalesce(project_budget_live.shared_depts(c.target_order_id),array[null]::bigint[]) end as departments
  from budget_v2.pricing_comparisons c where c.id=p_comparison
 )
 select exists(
  select 1 from scope c where c.company_id is not null and p_download is not null
   and (workspace_org_private.finance_solo_allowed(c.company_id,auth.uid()) or not exists(select 1 from budget_v2.pricing_line_routes r
    where r.comparison_id=c.id and r.stage='project' and r.recipient_id=auth.uid()))
   and (workspace_org_private.finance_solo_allowed(c.company_id,auth.uid()) or not exists(select 1 from budget_v2.pricing_preliminary_reviews pr
    where pr.comparison_id=c.id and pr.recipient=auth.uid() and pr.recipient_role='project' and pr.state in ('in_review','awaiting_link')))
   and not exists(
     select 1 from unnest(c.departments) required(id)
     where workspace_org_private.pricing_company_for_record(c.project_id,required.id) is distinct from c.company_id
      or (not (not p_download and c.created_by=auth.uid() and public.budget_v2_my_pricing_assignments() @> '[{"portal":"pricing","role_code":"entry","permission_code":"add"}]'::jsonb and workspace_org_private.pricing_cross_department_officer(auth.uid(),c.company_id,required.id,'add')) and not exists(select 1 from jsonb_array_elements(public.budget_v2_my_pricing_assignments()) leaf
       where leaf->>'company_id'=c.company_id::text and leaf->>'department_id'=required.id::text
        and (leaf->>'permission_code'=case when p_download then 'export' else 'read' end
         or not p_download and c.created_by=auth.uid() and leaf->>'role_code'='entry'
           and leaf->>'permission_code' in('add','edit','submit'))))
   ))
$function$;

-- Central definitions only. Canonical IDs and historical links remain intact.
create function workspace_org_private.shared_data_company_department(p_company uuid,p_department bigint) returns boolean
language sql stable set search_path='' as $$
 select p_department is not null and (select count(*) from workspace_org_private.company_departments d where d.shared_department_id=p_department)=1
 and exists(select from workspace_org_private.company_departments d where d.company_id=p_company and d.shared_department_id=p_department)
$$;

create function workspace_org_private.shared_data_customer_in_company(p_company uuid,p_customer bigint) returns boolean
language sql stable set search_path='' as $$
 select exists(select from budget_v2.department_customers dc join workspace_org_private.company_departments d on d.shared_department_id=dc.department_id where dc.customer_id=p_customer and d.company_id=p_company and workspace_org_private.shared_data_company_department(p_company,dc.department_id))
$$;

create function workspace_org_private.shared_data_project_in_company(p_company uuid,p_project bigint) returns boolean
language sql stable set search_path='' as $$
 select exists(select from budget_v2.projects p where p.id=p_project and (
  workspace_org_private.shared_data_company_department(p_company,p.department_id)
  or exists(select from budget_v2.project_departments d where d.project_id=p.id and workspace_org_private.shared_data_company_department(p_company,d.department_id))
  or exists(select from budget_v2.orders o where o.project_id=p.id and workspace_org_private.shared_data_company_department(p_company,o.primary_department_id))))
$$;

create function public.budget_v2_shared_customer_workspace(p_company uuid) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare can_read boolean:=workspace_org_private.shared_data_can(p_company,'customers','read'); can_add boolean:=workspace_org_private.shared_data_can(p_company,'customers','add'); can_edit boolean:=workspace_org_private.shared_data_can(p_company,'customers','edit');
begin
 if not(can_read or can_add or can_edit) then raise exception 'Customer master-data access required' using errcode='42501';end if;
 return jsonb_build_object('can_read',can_read,'can_add',can_add,'can_edit',can_edit,
 'managers',case when workspace_org_private.shared_data_finance(p_company) then coalesce((select jsonb_agg(jsonb_build_object('id',m.user_id,'name',m.display_name) order by m.display_name,m.user_id) from budget_v2.members m where project_budget_live.master_pm_eligible(p_company,m.user_id)),'[]'::jsonb) else '[]'::jsonb end,
 'can_assign_manager',workspace_org_private.shared_data_finance(p_company),
 'departments',coalesce((select jsonb_agg(jsonb_build_object('id',d.id,'name',d.name) order by d.name) from budget_v2.departments d where workspace_org_private.shared_data_company_department(p_company,d.id)),'[]'::jsonb),
 'customer_lookup',coalesce((select jsonb_agg(jsonb_build_object('id',c.id,'name',c.name) order by c.name) from budget_v2.customers c where workspace_org_private.shared_data_customer_in_company(p_company,c.id)),'[]'::jsonb),
 'project_lookup',coalesce((select jsonb_agg(jsonb_build_object('id',p.id,'name',p.name,'customer_id',p.customer_id,'primary_department_id',p.department_id) order by p.name) from budget_v2.projects p where workspace_org_private.shared_data_project_in_company(p_company,p.id)),'[]'::jsonb),
 'customers',case when can_read then coalesce((select jsonb_agg(to_jsonb(c) order by c.name) from budget_v2.customers c where workspace_org_private.shared_data_customer_in_company(p_company,c.id)),'[]'::jsonb) else '[]'::jsonb end,
 'projects',case when can_read then coalesce((select jsonb_agg(to_jsonb(p)||jsonb_build_object('customer',c.name,'department_ids',array(select distinct t.d from (select p.department_id d union all select pd.department_id from budget_v2.project_departments pd where pd.project_id=p.id) t where workspace_org_private.shared_data_company_department(p_company,t.d) order by t.d)) order by p.name)
 from budget_v2.projects p join budget_v2.customers c on c.id=p.customer_id where workspace_org_private.shared_data_project_in_company(p_company,p.id)),'[]'::jsonb) else '[]'::jsonb end,
 'orders',case when can_read then coalesce((select jsonb_agg(to_jsonb(o)-'gross_value'-'vat_amount'||jsonb_build_object('project',p.name,'customer',c.name) order by o.order_number,o.id)
 from budget_v2.orders o join budget_v2.projects p on p.id=o.project_id join budget_v2.customers c on c.id=o.customer_id
 where workspace_org_private.shared_data_company_department(p_company,o.primary_department_id)),'[]'::jsonb) else '[]'::jsonb end);
end $$;

create function public.budget_v2_shared_customer_save(p_company uuid,p_kind text,p_id bigint,p_data jsonb) returns bigint
language plpgsql security definer set search_path='' as $$
declare target bigint:=p_id; cid bigint; pid bigint; primary_dept bigint; more bigint[]; project_depts bigint[];
 nm text; contact_phone text; email text; start_on date; end_on date; delivery_on date; final_on date; category text; billing text; po text; erp text; amount numeric; po_date date; status_text text; old_manager uuid; new_manager uuid; why text; member_model jsonb;
begin
 if not workspace_org_private.shared_data_can(p_company,'customers',case when p_id is null then 'add' else 'edit' end) then raise exception 'Customer master-data permission required' using errcode='42501';end if;
 if jsonb_typeof(p_data) is distinct from 'object' or octet_length(p_data::text)>10000 then raise exception 'Invalid record' using errcode='22023';end if;
 if p_id is not null and not workspace_org_private.shared_data_can(p_company,'customers','read') then raise exception 'Read permission required to edit an existing record' using errcode='42501';end if;
 if p_kind='customer' then
  nm:=regexp_replace(btrim(coalesce(p_data->>'name','')),'[[:space:]]+',' ','g');
  contact_phone:=nullif(btrim(p_data->>'phone'),''); email:=nullif(btrim(p_data->>'approved_email'),'');
  if length(nm) not between 1 and 180 or length(coalesce(contact_phone,''))>80 or length(coalesce(email,''))>254 or (email is not null and email !~ '^[^[:space:]@]+@[^[:space:]@]+[.][^[:space:]@]+$') then raise exception 'Enter a valid customer name and contact details' using errcode='22023';end if;
  perform pg_advisory_xact_lock(hashtextextended('shared-customer:'||project_budget_live.customer_identity(nm),0));
  if p_id is null then
   if exists(select from budget_v2.customers c where project_budget_live.customer_identity(c.name)=project_budget_live.customer_identity(nm)) then raise exception 'This customer already exists. Use the existing shared record or ask Finance.' using errcode='23505';end if;
   insert into budget_v2.customers(name,phone,approved_email,relationship_started_on) values(nm,contact_phone,email,nullif(p_data->>'relationship_started_on','')::date) returning id into target;
   insert into budget_v2.department_customers(department_id,customer_id)
    select d.shared_department_id,target from workspace_org_private.company_departments d where d.company_id=p_company and workspace_org_private.shared_data_company_department(p_company,d.shared_department_id) on conflict do nothing;
  else
   if not workspace_org_private.shared_data_customer_in_company(p_company,p_id) or exists(select from budget_v2.department_customers dc join workspace_org_private.company_departments d on d.shared_department_id=dc.department_id where dc.customer_id=p_id and d.company_id<>p_company and not workspace_org_private.shared_data_can(d.company_id,'customers','edit')) then raise exception 'Customer is outside the editable company scope' using errcode='42501';end if;
   if exists(select from budget_v2.customers c where c.id<>p_id and project_budget_live.customer_identity(c.name)=project_budget_live.customer_identity(nm)) then raise exception 'Customer name already exists' using errcode='23505';end if;
   update budget_v2.customers set name=nm,phone=contact_phone,approved_email=email,relationship_started_on=nullif(p_data->>'relationship_started_on','')::date where id=p_id;
   update pras_private.projects pp set customer=nm where exists(select from budget_v2.projects p where p.id=pp.shared_id and p.customer_id=p_id)
    and exists(select from pras_private.payment_company_projects l where l.project_id=pp.id and l.company_id=p_company);
  end if;
 elsif p_kind='project' then
  nm:=regexp_replace(btrim(coalesce(p_data->>'name','')),'[[:space:]]+',' ','g');cid:=nullif(p_data->>'customer_id','')::bigint;primary_dept:=nullif(p_data->>'primary_department_id','')::bigint;
  if length(nm) not between 1 and 180 or not workspace_org_private.shared_data_customer_in_company(p_company,cid) then raise exception 'Select an existing customer and enter a project name' using errcode='22023';end if;
  category:=nullif(p_data->>'cost_category','');billing:=nullif(p_data->>'billing_type','');
  start_on:=nullif(p_data->>'start_date','')::date;end_on:=nullif(p_data->>'end_date','')::date;delivery_on:=nullif(p_data->>'delivery_date','')::date;final_on:=nullif(p_data->>'final_payment_date','')::date;
  if start_on>end_on or coalesce(category,'') not in ('Build & Operate / Monthly Rental','Industrial Construction & Fabrication','Local or Imported Supply','Technical Services') or (billing is not null and billing not in ('milestones','monthly_rental','mixed')) then raise exception 'Check the project category and dates' using errcode='22023';end if;
  if not workspace_org_private.shared_data_company_department(p_company,primary_dept) then raise exception 'Choose a primary department in this company' using errcode='42501';end if;
  if jsonb_typeof(coalesce(p_data->'additional_department_ids','[]'::jsonb))<>'array' then raise exception 'Invalid project department list' using errcode='22023';end if;
  more:=array(select distinct value::bigint from jsonb_array_elements_text(coalesce(p_data->'additional_department_ids','[]'::jsonb)) where value::bigint<>primary_dept);
  if exists(select from unnest(more) d where not workspace_org_private.shared_data_company_department(p_company,d)) then raise exception 'Additional department outside company' using errcode='42501';end if;
  perform pg_advisory_xact_lock(hashtextextended('shared-project:'||cid||':'||lower(nm),0));
  if exists(select from budget_v2.projects p where p.id is distinct from p_id and p.customer_id=cid and lower(btrim(p.name))=lower(nm)) then raise exception 'This project already exists for this customer' using errcode='23505';end if;
  if p_id is null then
   insert into budget_v2.projects(name,customer_id,department_id,status,start_date,end_date,delivery_date,final_payment_date,cost_category,billing_type,budget_shared_global)
   values(nm,cid,primary_dept,'planned',start_on,end_on,delivery_on,final_on,category,billing,false) returning id into target;
   insert into budget_v2.project_departments(project_id,department_id) values(target,primary_dept) on conflict do nothing;
   insert into budget_v2.department_customers(department_id,customer_id) values(primary_dept,cid) on conflict do nothing;
   perform pras_private.link_approved_shared_project(p_company,primary_dept,target);
  else
   if not workspace_org_private.shared_data_project_in_company(p_company,p_id) or not exists(select from budget_v2.projects p where p.id=p_id and p.customer_id=cid)
    or exists(select from budget_v2.project_departments pd join workspace_org_private.company_departments d on d.shared_department_id=pd.department_id where pd.project_id=p_id and d.company_id<>p_company and not workspace_org_private.shared_data_can(d.company_id,'customers','edit'))
   then raise exception 'Cannot change project customer or company scope' using errcode='42501';end if;
   update budget_v2.projects set name=nm,start_date=start_on,end_date=end_on,delivery_date=delivery_on,final_payment_date=final_on,cost_category=category,billing_type=billing where id=p_id;
   update pras_private.projects pp set name=nm,start_date=start_on,end_date=end_on where pp.shared_id=p_id and exists(select from pras_private.payment_company_projects l where l.project_id=pp.id and l.company_id=p_company);
  end if;
  perform workspace_org_private.shared_project_departments_apply(p_company,target,primary_dept,more);
 elsif p_kind='order' then
  pid:=nullif(p_data->>'project_id','')::bigint;
  if not workspace_org_private.shared_data_project_in_company(p_company,pid) then raise exception 'Choose a project in this company' using errcode='42501';end if;
  select p.customer_id,p.department_id into cid,primary_dept from budget_v2.projects p where p.id=pid for update;
  member_model:=workspace_org_private.shared_project_departments_model(p_company,pid);
  primary_dept:=coalesce((member_model->>'primary_department_id')::bigint,primary_dept);
  if not workspace_org_private.shared_data_company_department(p_company,primary_dept) then raise exception 'Set the project primary department before adding an order' using errcode='22023';end if;
  project_depts:=array(select distinct value::bigint from jsonb_array_elements_text(member_model->'department_ids') where workspace_org_private.shared_data_company_department(p_company,value::bigint) order by value::bigint);
  po:=btrim(coalesce(p_data->>'order_number',''));erp:=btrim(coalesce(p_data->>'code',''));billing:=coalesce(nullif(p_data->>'billing_type',''),'milestones');
  start_on:=nullif(p_data->>'start_date','')::date;end_on:=nullif(p_data->>'end_date','')::date;po_date:=nullif(p_data->>'client_po_date','')::date;amount:=nullif(p_data->>'contract_value','')::numeric;
  if length(po) not between 1 and 120 or length(erp) not between 1 and 120 or billing not in ('milestones','monthly_rental','mixed') or start_on>end_on or (amount is not null and not(amount>=0 and amount<1000000000000)) then raise exception 'Check purchase order fields' using errcode='22023';end if;
  perform pg_advisory_xact_lock(hashtextextended('shared-cpr:'||pid,0));
  if exists(select from budget_v2.orders o where o.project_id=pid and o.id is distinct from p_id and (lower(btrim(o.order_number))=lower(po) or upper(btrim(o.code))=upper(erp))) then raise exception 'This PO or ERP code already exists for this project' using errcode='23505';end if;
  if p_id is null then
   insert into budget_v2.orders(project_id,customer_id,primary_department_id,secondary_department_ids,order_number,code,billing_type,start_date,end_date,client_po_date,contract_value)
   values(pid,cid,primary_dept,array_remove(project_depts,primary_dept),po,erp,billing,start_on,end_on,po_date,amount) returning id into target;
   insert into budget_v2.order_departments(order_id,project_id,department_id) select target,pid,d from unnest(project_depts) d on conflict do nothing;
  else
   if not exists(select from budget_v2.orders o where o.id=p_id and o.project_id=pid and o.closed_at is null and workspace_org_private.shared_project_order_company(o.id)=p_company) then raise exception 'Order is closed or outside company scope' using errcode='42501';end if;
   update budget_v2.orders set order_number=po,code=erp,billing_type=billing,start_date=start_on,end_date=end_on,client_po_date=po_date,contract_value=amount where id=p_id;
  end if;
  if p_data ? 'project_manager_id' then
   if not workspace_org_private.shared_data_finance(p_company) then raise exception 'Finance Manager assignment required' using errcode='42501';end if;
   select o.project_manager_id,o.primary_department_id into old_manager,primary_dept from budget_v2.orders o where o.id=target for update;
   if old_manager is distinct from nullif(p_data->>'expected_project_manager_id','')::uuid then raise exception 'Manager changed; reopen the order' using errcode='40001';end if;
   new_manager:=nullif(p_data->>'project_manager_id','')::uuid;why:=btrim(coalesce(p_data->>'manager_reason',''));
   if old_manager is distinct from new_manager then
    if length(why) not between 1 and 500 or (new_manager is not null and not project_budget_live.master_pm_eligible(p_company,new_manager)) then raise exception 'Select an eligible manager and give a reason' using errcode='22023';end if;
    update budget_v2.orders set project_manager_id=new_manager where id=target;
    insert into project_budget_live.master_manager_events(cpr_id,company_id,department_id,actor,prior_manager,assigned_manager,reason) values(target,p_company,primary_dept,auth.uid(),old_manager,new_manager,why);
   end if;
  end if;
 else raise exception 'Unknown customer record type' using errcode='22023';end if;
 insert into workspace_org_private.shared_data_events(company_id,actor,action,register_group,record_id,context)
 values(p_company,auth.uid(),case when p_id is null then 'add' else 'edit' end,'customers',target::text,jsonb_build_object('kind',p_kind));
 return target;
end $$;
revoke all on function workspace_org_private.shared_data_company_department(uuid,bigint),workspace_org_private.shared_data_customer_in_company(uuid,bigint),workspace_org_private.shared_data_project_in_company(uuid,bigint) from public,anon,authenticated;
revoke all on function public.budget_v2_shared_customer_workspace(uuid),public.budget_v2_shared_customer_save(uuid,text,bigint,jsonb) from public,anon,authenticated;
grant execute on function public.budget_v2_shared_customer_workspace(uuid),public.budget_v2_shared_customer_save(uuid,text,bigint,jsonb) to authenticated;

-- All existing master requests were already approved. Database authority for
-- definitions now resides in the dedicated Shared Data entry points, not Budget.
revoke execute on function public.project_budget_master_submit(uuid,text,jsonb) from public,anon,authenticated;
revoke execute on function public.project_budget_master_resubmit(uuid,integer,jsonb) from public,anon,authenticated;
revoke execute on function public.project_budget_master_revise(uuid,text,bigint,jsonb) from public,anon,authenticated;
revoke execute on function public.project_budget_master_pm_assign(bigint,uuid,uuid,text) from public,anon,authenticated;

create function public.budget_v2_shared_beneficiary_summary(p_company uuid) returns jsonb
language plpgsql stable security definer set search_path='' as $$
begin
 if not workspace_org_private.shared_data_can(p_company,'beneficiaries','read') then raise exception 'Beneficiary read permission required' using errcode='42501';end if;
 return coalesce((select jsonb_agg(jsonb_build_object('supplier_id',d.supplier_id,'beneficiary_id',d.beneficiary_id,
 'display_name',d.display_name,'party_type',d.party_type,'reference',d.reference,'registration_status',d.registration_status,'bank_status',d.bank_status)
 order by d.display_name,d.reference) from workspace_org_private.shared_beneficiary_directory d where d.company_id=p_company),'[]'::jsonb);
end $$;
revoke all on function public.budget_v2_shared_beneficiary_summary(uuid) from public,anon,authenticated;
grant execute on function public.budget_v2_shared_beneficiary_summary(uuid) to authenticated;

-- Budget reads only reference catalogs; former registration queues are no longer loaded.
CREATE OR REPLACE FUNCTION public.project_budget_master_workspace()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare co uuid; dept bigint; can_start boolean; can_edit boolean; add_depts bigint[]; edit_depts bigint[]; read_depts bigint[]; actor uuid:=auth.uid();
begin
 perform budget_v2.require_operations_identity();perform project_budget_live.workflow_actor_session();
 select company_id,shared_department_id into co,dept from workspace_org_private.employee_home_org where user_id=actor;
 select coalesce(array_agg(d.shared_department_id),'{}'::bigint[]) into add_depts from workspace_org_private.company_departments d
 where project_budget_live.master_scope(d.company_id,d.shared_department_id)
 and project_budget_live.workflow_role_allowed(d.company_id,d.shared_department_id,'entry','add')
 and project_budget_live.workflow_role_allowed(d.company_id,d.shared_department_id,'entry','submit');
 select coalesce(array_agg(d.shared_department_id),'{}'::bigint[]) into edit_depts from workspace_org_private.company_departments d
 where project_budget_live.master_scope(d.company_id,d.shared_department_id)
 and project_budget_live.workflow_role_allowed(d.company_id,d.shared_department_id,'entry','edit')
 and project_budget_live.workflow_role_allowed(d.company_id,d.shared_department_id,'entry','submit');
 select coalesce(array_agg(d.shared_department_id),'{}'::bigint[]) into read_depts from workspace_org_private.company_departments d
 where project_budget_live.master_scope(d.company_id,d.shared_department_id)
 and (project_budget_live.workflow_role_allowed(d.company_id,d.shared_department_id,'entry','add') or project_budget_live.workflow_role_allowed(d.company_id,d.shared_department_id,'entry','edit'));
 can_start:=cardinality(add_depts)>0;can_edit:=cardinality(edit_depts)>0;
 return jsonb_build_object('can_start',can_start,'can_edit',can_edit,
 'department',case when dept=any(read_depts) then (select name from budget_v2.departments where id=dept) end,
 'department_id',case when dept=any(read_depts) then dept end,
 'companies',project_budget_live.editor_companies(),
 'company_id',co,
 'departments',(select coalesce(jsonb_agg(jsonb_build_object('id',d.id,'name',d.name,'company_id',l.company_id,'can_start',d.id=any(add_depts),'can_edit',d.id=any(edit_depts),'can_create_budget',project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','add'),'can_edit_budget',project_budget_live.workflow_role_allowed(l.company_id,d.id,'entry','edit')) order by d.name),'[]') from budget_v2.departments d join workspace_org_private.company_departments l on l.shared_department_id=d.id where d.id=any(read_depts)),
 'company',case when cardinality(read_depts)>0 then (select c.name from pras_private.companies c where c.id=co) end,
 'revisable_projects','[]'::jsonb,'revisable_cprs','[]'::jsonb,
 'customers',case when cardinality(read_depts)>0 then (select coalesce(jsonb_agg(jsonb_build_object('id',c.id,'name',c.name,'department_id',m.department_id,'company_id',(select l.company_id from workspace_org_private.company_departments l where l.shared_department_id=m.department_id)) order by c.name,m.department_id),'[]') from budget_v2.customers c join budget_v2.department_customers m on m.customer_id=c.id where m.department_id=any(read_depts)) else '[]'::jsonb end,
 'projects',case when cardinality(read_depts)>0 then (select coalesce(jsonb_agg(jsonb_build_object('id',p.id,'name',p.name,'department_id',p.department_id,'company_id',(select l.company_id from workspace_org_private.company_departments l where l.shared_department_id=p.department_id),'customer_id',p.customer_id,'billing_type',p.billing_type,'cost_category',p.cost_category,'start_date',p.start_date,'end_date',p.end_date,'delivery_date',p.delivery_date,'final_payment_date',p.final_payment_date) order by p.name,p.id),'[]') from budget_v2.projects p where p.department_id=any(read_depts) and exists(select from budget_v2.department_customers m where m.customer_id=p.customer_id and m.department_id=p.department_id)) else '[]'::jsonb end,
 'requests','[]'::jsonb)||(project_budget_live.shared_reference_directory()-'shared_orders');
end;
$function$;
commit;
