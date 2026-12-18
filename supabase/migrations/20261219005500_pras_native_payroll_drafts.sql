-- Payroll is an aggregate-only bank draft, not a bank submission or employee
-- payroll register. No amount is exposed to another draft owner or department.
alter table pras_private.payment_drafts
  add column native_payment_kind text not null default 'direct',
  drop constraint pras_draft_scope_generation,
  add constraint pras_draft_scope_generation check(
    (native_payment_kind='direct' and
      ((native_company_id is null and origin_department_id is null and charged_department_id is null and cost_center_id is not null)
       or (native_company_id is not null and origin_department_id is not null and charged_department_id is not null and cost_center_id is null)))
    or (native_payment_kind='payroll' and native_company_id is not null and origin_department_id is not null
      and charged_department_id is null and project_id is null and project_name is null
      and cost_center_id is null and currency='SAR' and purpose='Payroll'
      and beneficiary_id is null and bank_account_id is null and payment_method is null)
  ),
  add unique(id,native_company_id);

create table pras_private.payroll_draft_allocations(
  draft_id uuid not null,
  company_id uuid not null,
  department_id bigint not null,
  amount_sar numeric(14,2) not null check(amount_sar>0 and amount_sar<1000000000000),
  primary key(draft_id,department_id),
  foreign key(draft_id,company_id) references pras_private.payment_drafts(id,native_company_id),
  foreign key(company_id,department_id)
    references pras_private.payment_company_departments(company_id,department_id)
);
alter table pras_private.payroll_draft_allocations enable row level security;
revoke all on pras_private.payroll_draft_allocations from public,anon,authenticated;

create or replace function pras_private.guard_native_draft_scope()
returns trigger language plpgsql set search_path='' as $$
declare
  target bigint;
  old_target bigint;
begin
  if tg_op='DELETE' then
    if old.native_company_id is not null then
      raise exception 'Native requests cannot be physically deleted' using errcode='42501';
    end if;
    return old;
  end if;
  if tg_op='UPDATE' and (old.native_company_id is not null or new.native_company_id is not null)
    and (old.native_company_id,old.origin_department_id,old.created_by,old.native_payment_kind) is distinct from
        (new.native_company_id,new.origin_department_id,new.created_by,new.native_payment_kind) then
    raise exception 'The originating company, department, requester and draft kind cannot change' using errcode='42501';
  end if;
  if new.native_company_id is null then return new; end if;
  target:=case when new.native_payment_kind='payroll' then new.origin_department_id else new.charged_department_id end;
  if tg_op='UPDATE' then
    old_target:=case when old.native_payment_kind='payroll' then old.origin_department_id else old.charged_department_id end;
  end if;
  if new.created_by is distinct from auth.uid() or new.deleted_at is not null
    or not pras_private.may_file_department_payment(new.native_company_id,new.origin_department_id,
      target,new.project_id,case when tg_op='INSERT' then 'add' else 'edit' end)
    or (tg_op='UPDATE' and not pras_private.may_file_department_payment(old.native_company_id,
      old.origin_department_id,old_target,old.project_id,'edit')) then
    raise exception 'This native request destination is outside your filing permission' using errcode='42501';
  end if;
  return new;
end;
$$;
drop trigger pras_native_draft_scope on pras_private.payment_drafts;
create trigger pras_native_draft_scope before insert or delete or update of native_company_id,
  origin_department_id,charged_department_id,native_payment_kind,project_id,created_by,deleted_at,purpose,amount,
  currency,due_date,beneficiary_id,payment_method,bank_account_id on pras_private.payment_drafts
for each row execute function pras_private.guard_native_draft_scope();

-- Defence in depth: even an older submit RPC cannot post a payroll draft.
create function pras_private.reject_payroll_draft_submission()
returns trigger language plpgsql set search_path='' as $$
begin
  if exists(select from pras_private.payment_drafts d where d.id=new.draft_id and d.native_payment_kind='payroll') then
    raise exception 'Payroll drafts cannot be submitted until allocation approvals are available' using errcode='42501';
  end if;
  return new;
end;
$$;
revoke all on function pras_private.reject_payroll_draft_submission() from public,anon,authenticated;
create trigger a_pras_no_payroll_draft_submission before insert or update on pras_private.payment_request_submissions
for each row execute function pras_private.reject_payroll_draft_submission();

create function public.budget_v2_pras_native_payroll_departments(p_company uuid,p_origin bigint,p_action text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  if not pras_private.may_file_department_payment(p_company,p_origin,p_origin,null,p_action) then
    raise exception 'Native payroll filing access is required for this company' using errcode='42501';
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object('department_id',a.department_id::text,'name',d.name)
      order by d.name,a.department_id)
    from pras_private.payment_company_departments a join pras_private.departments d on d.id=a.department_id
    where a.company_id=p_company and a.active
      and pras_private.may_file_department_payment(p_company,p_origin,a.department_id,null,p_action)
  ),'[]'::jsonb);
end;
$$;
revoke all on function public.budget_v2_pras_native_payroll_departments(uuid,bigint,text) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_native_payroll_departments(uuid,bigint,text) to authenticated;

create function public.budget_v2_pras_save_native_payroll_draft(
  p_id uuid,p_version integer,p_company uuid,p_origin bigint,p_amount numeric,p_due_date date,p_allocations jsonb
) returns integer language plpgsql security definer set search_path='' as $$
declare
  actor uuid:=auth.uid();
  action text:=case when p_version is null then 'add' else 'edit' end;
  draft_row pras_private.payment_drafts%rowtype;
  saved integer;
  line_count integer;
  unique_count integer;
  total numeric;
  canonical jsonb;
  previous jsonb;
begin
  if not pras_private.may_file_department_payment(p_company,p_origin,p_origin,null,action) then
    raise exception 'Native payroll filing access is required for this company' using errcode='42501';
  end if;
  if p_id is null or p_due_date is null or not isfinite(p_due_date)
    or p_amount is null or not (p_amount>0 and p_amount<1000000000000) or round(p_amount,2)<>p_amount
    or jsonb_typeof(p_allocations) is distinct from 'array' or jsonb_array_length(p_allocations) not between 1 and 75 then
    raise exception 'Enter a positive exact SAR total and 1 to 75 department allocations' using errcode='22023';
  end if;
  if exists(select from jsonb_array_elements(p_allocations) x
     where jsonb_typeof(x) is distinct from 'object'
       or (case when jsonb_typeof(x)='object' then x-'department_id'-'amount_sar' end) is distinct from '{}'::jsonb
       or jsonb_typeof(x->'department_id') is distinct from 'string'
       or jsonb_typeof(x->'amount_sar') is distinct from 'string'
       or coalesce(x->>'department_id','') !~ '^[1-9][0-9]{0,17}$'
       or coalesce(x->>'amount_sar','') !~ '^[0-9]{1,12}(\.[0-9]{1,2})?$'
  ) then
    raise exception 'Payroll allocations are department totals in SAR only' using errcode='22023';
  end if;
  select count(*),count(distinct dept),sum(amount),
    jsonb_agg(jsonb_build_object('department_id',dept::text,'amount_sar',amount::text) order by dept)
   into line_count,unique_count,total,canonical
   from (select (x->>'department_id')::bigint dept,(x->>'amount_sar')::numeric(14,2) amount
         from jsonb_array_elements(p_allocations) x) q;
  if line_count<>unique_count or total<>p_amount or
    exists(select from jsonb_array_elements(canonical) x where (x->>'amount_sar')::numeric<=0) then
    raise exception 'Each department must be unique and its positive allocation must sum to the total' using errcode='22023';
  end if;
  if exists(select from jsonb_array_elements(canonical) x
    where not pras_private.may_file_department_payment(p_company,p_origin,(x->>'department_id')::bigint,null,action)) then
    raise exception 'A department is not authorized for this payroll draft' using errcode='42501';
  end if;

  perform pg_advisory_xact_lock(hashtextextended(p_id::text,0));
  select * into draft_row from pras_private.payment_drafts where id=p_id for update;
  if draft_row.id is not null and (draft_row.created_by is distinct from actor or draft_row.deleted_at is not null
       or draft_row.native_company_id is distinct from p_company or draft_row.origin_department_id is distinct from p_origin
       or draft_row.native_payment_kind is distinct from 'payroll') then
    raise exception 'This payroll draft is unavailable' using errcode='42501';
  end if;

  if p_version is null and draft_row.id is null then
    insert into pras_private.payment_drafts(id,native_company_id,origin_department_id,native_payment_kind,
      created_by,purpose,currency,amount,due_date)
    values(p_id,p_company,p_origin,'payroll',actor,'Payroll','SAR',p_amount,p_due_date) returning version into saved;
  elsif p_version is null and draft_row.version=1 and draft_row.amount=p_amount and draft_row.due_date=p_due_date then
    select jsonb_agg(jsonb_build_object('department_id',a.department_id::text,'amount_sar',a.amount_sar::text)
      order by a.department_id) into previous from pras_private.payroll_draft_allocations a where a.draft_id=p_id;
    if previous=canonical then return draft_row.version; end if;
  elsif p_version is not null and draft_row.id is not null and draft_row.version=p_version then
    if exists(select from pras_private.payroll_draft_allocations a where a.draft_id=p_id
      and not pras_private.may_file_department_payment(p_company,p_origin,a.department_id,null,'edit')) then
      raise exception 'A department is not authorized for this payroll draft' using errcode='42501';
    end if;
    update pras_private.payment_drafts set amount=p_amount,due_date=p_due_date,version=version+1,
      updated_at=clock_timestamp() where id=p_id returning version into saved;
  end if;

  if saved is null then raise exception 'This payroll draft changed. Reopen the latest version.' using errcode='P0001'; end if;
  delete from pras_private.payroll_draft_allocations where draft_id=p_id;
  insert into pras_private.payroll_draft_allocations(draft_id,company_id,department_id,amount_sar)
   select p_id,p_company,(x->>'department_id')::bigint,(x->>'amount_sar')::numeric
   from jsonb_array_elements(canonical) x;
  return saved;
end;
$$;
revoke all on function public.budget_v2_pras_save_native_payroll_draft(uuid,integer,uuid,bigint,numeric,date,jsonb)
  from public,anon,authenticated;
grant execute on function public.budget_v2_pras_save_native_payroll_draft(uuid,integer,uuid,bigint,numeric,date,jsonb)
  to authenticated;

create function pras_private.native_payroll_draft_scope(
  p_draft uuid,p_company uuid,p_origin bigint,p_action text
) returns boolean language sql stable set search_path='' as $$
  select pras_private.may_file_department_payment(p_company,p_origin,p_origin,null,p_action)
    and exists(select from pras_private.payroll_draft_allocations a where a.draft_id=p_draft)
    and not exists(select from pras_private.payroll_draft_allocations a where a.draft_id=p_draft
      and (a.company_id is distinct from p_company
         or not pras_private.may_file_department_payment(p_company,p_origin,a.department_id,null,p_action)));
$$;
revoke all on function pras_private.native_payroll_draft_scope(uuid,uuid,bigint,text) from public,anon,authenticated;

create or replace function public.budget_v2_pras_native_bank_drafts(p_page integer default 0)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then
    raise exception 'Verified Payments access is required' using errcode='42501';
  end if;
  if p_page is null or p_page not between 0 and 100000 then
    raise exception 'Invalid draft page' using errcode='22023';
  end if;
  return coalesce((
    select jsonb_agg(to_jsonb(q) order by q.updated_at desc,q.id) from (
      select d.id,d.version,d.purpose,d.due_date,d.amount::text,d.currency,d.updated_at,
        d.native_company_id as company_id,d.origin_department_id::text,d.native_payment_kind as request_kind,
        d.charged_department_id::text,d.project_id::text,d.project_name,
        dep.name as department,co.code as company_code,d.beneficiary_id,d.bank_account_id,
        ben.name as beneficiary_name,bank.bank_name as payment_bank_name,bank.last_four as payment_bank_last_four,
        case when d.native_payment_kind='direct' then pras_private.payment_document_access(d.id) is not null
          else false end as can_view_documents,
        scope.can_edit as editable,
        case when d.native_payment_kind='payroll' then (
          select jsonb_agg(jsonb_build_object('department_id',a.department_id::text,'amount_sar',a.amount_sar::text)
            order by a.department_id)
          from pras_private.payroll_draft_allocations a where a.draft_id=d.id
        ) end as payroll_allocations
      from pras_private.payment_drafts d
      left join pras_private.departments dep on dep.id=d.charged_department_id
      join pras_private.companies co on co.id=d.native_company_id
      left join pras_private.beneficiaries ben on ben.id=d.beneficiary_id and ben.company_id=d.native_company_id
      left join pras_private.beneficiary_bank_accounts bank on bank.id=d.bank_account_id and bank.beneficiary_id=ben.id
      left join pras_private.payment_request_submissions s on s.draft_id=d.id
      cross join lateral (
        select case when d.native_payment_kind='payroll' then
          pras_private.native_payroll_draft_scope(d.id,d.native_company_id,d.origin_department_id,'add')
          else pras_private.may_file_department_payment(d.native_company_id,d.origin_department_id,
                 d.charged_department_id,d.project_id,'add') end as can_add,
         case when d.native_payment_kind='payroll' then
          pras_private.native_payroll_draft_scope(d.id,d.native_company_id,d.origin_department_id,'edit')
          else pras_private.may_file_department_payment(d.native_company_id,d.origin_department_id,
                 d.charged_department_id,d.project_id,'edit') end as can_edit
      ) scope
      where d.native_company_id is not null and d.created_by=auth.uid() and d.deleted_at is null
        and (s.status is null or s.status in ('returned','withdrawn'))
        and (scope.can_add or scope.can_edit)
      order by d.updated_at desc,d.id limit 26 offset p_page*25
    ) q
  ),'[]'::jsonb);
end;
$$;
