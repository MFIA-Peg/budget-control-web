-- Native direct-bank drafts. Historical draft rows retain their prior schema
-- and may not be converted silently. No native submit or funding is enabled here.
alter table pras_private.payment_drafts
  alter column cost_center_id drop not null,
  add column native_company_id uuid,
  add column origin_department_id bigint,
  add column charged_department_id bigint,
  add constraint pras_draft_scope_generation check (
    (native_company_id is null and origin_department_id is null and charged_department_id is null and cost_center_id is not null)
    or (native_company_id is not null and origin_department_id is not null and charged_department_id is not null and cost_center_id is null)
  ),
  add foreign key(native_company_id,origin_department_id)
    references pras_private.payment_company_departments(company_id,department_id),
  add foreign key(native_company_id,charged_department_id)
    references pras_private.payment_company_departments(company_id,department_id),
  add foreign key(native_company_id,charged_department_id,project_id)
    references pras_private.payment_company_projects(company_id,department_id,project_id);
create index pras_native_creator_drafts_idx on pras_private.payment_drafts(created_by,updated_at desc,id)
  where native_company_id is not null and deleted_at is null;

create function pras_private.guard_native_draft_scope()
returns trigger language plpgsql set search_path='' as $$
begin
  if tg_op='DELETE' then
    if old.native_company_id is not null then
      raise exception 'Native requests cannot be physically deleted' using errcode='42501';
    end if;
    return old;
  end if;
  if tg_op='UPDATE' and (old.native_company_id is not null or new.native_company_id is not null)
    and (old.native_company_id,old.origin_department_id,old.created_by) is distinct from
        (new.native_company_id,new.origin_department_id,new.created_by) then
    raise exception 'The originating company, department and requester cannot change' using errcode='42501';
  end if;
  if new.native_company_id is null then return new; end if;
  if new.created_by is distinct from auth.uid() or new.deleted_at is not null
    or not pras_private.may_file_department_payment(new.native_company_id,new.origin_department_id,
      new.charged_department_id,new.project_id,case when tg_op='INSERT' then 'add' else 'edit' end)
    or (tg_op='UPDATE' and not pras_private.may_file_department_payment(old.native_company_id,
      old.origin_department_id,old.charged_department_id,old.project_id,'edit')) then
    raise exception 'This native request destination is outside your filing permission' using errcode='42501';
  end if;
  return new;
end;
$$;
revoke all on function pras_private.guard_native_draft_scope() from public,anon,authenticated;
create trigger pras_native_draft_scope before insert or delete or update of native_company_id,
  origin_department_id,charged_department_id,project_id,created_by,deleted_at,purpose,amount,currency,
  due_date,beneficiary_id,payment_method,bank_account_id on pras_private.payment_drafts
for each row execute function pras_private.guard_native_draft_scope();

create function public.budget_v2_pras_save_native_bank_draft(
  p_id uuid,p_version integer,p_company uuid,p_origin bigint,p_department bigint,p_project bigint,
  p_purpose text,p_currency text,p_amount numeric,p_due_date date,p_beneficiary uuid,
  p_bank_account uuid,p_documents jsonb
) returns integer language plpgsql security definer set search_path='' as $$
declare
  actor uuid:=auth.uid();
  clean_purpose text:=btrim(p_purpose);
  clean_currency text:=upper(btrim(p_currency));
  project_label text;
  payment_method_value text;
  draft_row pras_private.payment_drafts%rowtype;
  saved integer;
  item jsonb;
begin
  if not pras_private.may_file_department_payment(p_company,p_origin,p_department,p_project,
    case when p_version is null then 'add' else 'edit' end) then
    raise exception 'This native request destination is outside your filing permission' using errcode='42501';
  end if;
  if p_id is null or length(coalesce(clean_purpose,'')) not between 1 and 1000
    or clean_currency is null or clean_currency !~ '^[A-Z]{3}$'
    or p_amount is null or not (p_amount>0 and p_amount<1000000000000) or round(p_amount,2)<>p_amount
    or p_due_date is null or not isfinite(p_due_date)
    or jsonb_typeof(p_documents) is distinct from 'array' or jsonb_array_length(p_documents)>3
    or (p_bank_account is not null and p_beneficiary is null) then
    raise exception 'Enter valid draft details and no more than three new attachments' using errcode='22023';
  end if;

  perform pg_advisory_xact_lock(hashtextextended(p_id::text,0));
  select * into draft_row from pras_private.payment_drafts where id=p_id for update;
  if draft_row.id is not null and (
       draft_row.created_by is distinct from actor or draft_row.deleted_at is not null
       or draft_row.native_company_id is distinct from p_company or draft_row.origin_department_id is distinct from p_origin
       or exists(select from pras_private.payment_request_submissions s where s.draft_id=p_id
           and s.status not in ('returned','withdrawn'))
  ) then
    raise exception 'This draft is unavailable' using errcode='42501';
  end if;

  if p_project is not null then
    select p.name into strict project_label from pras_private.projects p where p.id=p_project;
  end if;
  payment_method_value:=case when p_bank_account is not null then 'bank_transfer' end;

  if p_version is null and draft_row.id is null then
    insert into pras_private.payment_drafts(id,native_company_id,origin_department_id,charged_department_id,
      created_by,purpose,currency,amount,due_date,beneficiary_id,payment_method,bank_account_id,project_id,project_name)
    values(p_id,p_company,p_origin,p_department,actor,clean_purpose,clean_currency,p_amount,p_due_date,
      p_beneficiary,payment_method_value,p_bank_account,p_project,project_label)
    returning version into saved;
  elsif p_version is null and draft_row.version=1 and
     (draft_row.charged_department_id,draft_row.project_id,draft_row.purpose,draft_row.currency,draft_row.amount,
      draft_row.due_date,draft_row.beneficiary_id,draft_row.bank_account_id)
      is not distinct from (p_department,p_project,clean_purpose,clean_currency,p_amount,p_due_date,
      p_beneficiary,p_bank_account) then
    saved:=draft_row.version; -- Idempotent retry of a successful initial save.
  elsif p_version is not null and draft_row.id is not null and draft_row.version=p_version then
    update pras_private.payment_drafts
    set charged_department_id=p_department,project_id=p_project,project_name=project_label,
      purpose=clean_purpose,currency=clean_currency,amount=p_amount,due_date=p_due_date,
      beneficiary_id=p_beneficiary,payment_method=payment_method_value,bank_account_id=p_bank_account,
      version=version+1,updated_at=clock_timestamp()
    where id=p_id returning version into saved;
  end if;

  if saved is null then raise exception 'This draft changed. Reopen the latest version.' using errcode='P0001'; end if;
  for item in select value from jsonb_array_elements(p_documents) loop
    perform public.budget_v2_pras_add_payment_document(p_id,(item->>'p_id')::uuid,
      item->>'p_name',item->>'p_mime',item->>'p_base64');
  end loop;
  return saved;
end;
$$;
revoke all on function public.budget_v2_pras_save_native_bank_draft(uuid,integer,uuid,bigint,bigint,bigint,text,text,numeric,date,uuid,uuid,jsonb)
  from public,anon,authenticated;
grant execute on function public.budget_v2_pras_save_native_bank_draft(uuid,integer,uuid,bigint,bigint,bigint,text,text,numeric,date,uuid,uuid,jsonb)
  to authenticated;


create or replace function pras_private.guard_central_entry() returns trigger
language plpgsql security definer set search_path='' as $$
declare
  portal text := tg_argv[0];
  duty text := case when portal='pras' then 'creator' else 'entry' end;
  op text := case tg_op when 'INSERT' then 'add' when 'DELETE' then 'delete' else 'edit' end;
  row_data jsonb;
  center uuid;
  project bigint;
  department bigint;
begin
  if not exists(select from pras_private.central_managed m where m.member=auth.uid()
      and m.portal=tg_argv[0]) then return null; end if;
  if portal='pras' and tg_op='UPDATE' and (to_jsonb(new)->>'deleted_at') is distinct from (to_jsonb(old)->>'deleted_at') then
    op := case when (to_jsonb(new)->>'deleted_at') is null then 'add' else 'delete' end;
  end if;
  for row_data in
    select to_jsonb(old) where tg_op<>'INSERT'
    union all select to_jsonb(new) where tg_op<>'DELETE'
  loop
    if portal='pras' and row_data->>'native_company_id' is not null then
      continue; -- guard_native_draft_scope independently enforces native authority on both sides.
    elsif portal='pras' then
      center := (row_data->>'cost_center_id')::uuid;
    elsif tg_table_name in ('pricing_items','pricing_offers','pricing_comparison_suppliers') then
      select c.project_id,c.department_id into project,department
        from budget_v2.pricing_comparisons c where c.id=(row_data->>'comparison_id')::bigint;
      if row_data->>'target_department_id' is not null then
        perform pras_private.check_central_action(portal,duty,op,null,project,(row_data->>'target_department_id')::bigint);
      end if;
    else
      project := (row_data->>'project_id')::bigint;
      department := (row_data->>'department_id')::bigint;
    end if;
    perform pras_private.check_central_action(portal,duty,op,center,project,department);
  end loop;
  return null;
end;
$$;

create or replace function pras_private.check_payment_beneficiary()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.beneficiary_id is not null and not exists (
    select 1 from pras_private.beneficiaries b

    where b.id = new.beneficiary_id and b.company_id=coalesce(new.native_company_id,
      (select cc.company_id from pras_private.cost_centers cc where cc.id=new.cost_center_id))
      and (b.status in ('pending_treasury', 'pending_finance', 'approved')
        or (b.status = 'returned' and tg_op = 'UPDATE' and old.beneficiary_id = new.beneficiary_id))
      and (b.document_expiry is null or b.document_expiry >= (now() at time zone 'Asia/Riyadh')::date)
  ) then
    raise exception 'Choose a beneficiary from the selected company with current documents and a submitted registration, or leave the draft unlinked' using errcode = '22023';
  end if;
  return new;
end;
$$;

create or replace function pras_private.check_payment_destination()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.payment_method is null then return new; end if;

  perform 1 from pras_private.beneficiaries b

  where b.id=new.beneficiary_id and b.company_id=coalesce(new.native_company_id,
    (select c.company_id from pras_private.cost_centers c where c.id=new.cost_center_id)) and b.status='approved'
    and (b.document_expiry is null or b.document_expiry >= (now() at time zone 'Asia/Riyadh')::date)
  for share of b;
  if not found then
    raise exception 'Choose an approved beneficiary with current documents for this company' using errcode='22023';
  end if;

  if new.payment_method='bank_transfer' then
    perform 1 from pras_private.beneficiary_bank_accounts a where a.id=new.bank_account_id
      and a.beneficiary_id=new.beneficiary_id and a.status='approved' and a.currency=new.currency
    for share of a;
    if not found then
      raise exception 'Choose an approved bank account for the beneficiary and payment currency' using errcode='22023';
    end if;
  end if;
  return new;
end;
$$;

CREATE OR REPLACE FUNCTION pras_private.payment_document_access(p_draft uuid)
 RETURNS text
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  select case
    when not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then null
    when d.deleted_at is not null then null
    when d.native_company_id is not null then
      case when d.created_by=auth.uid() and (s.status is null or s.status in ('returned','withdrawn'))
        and (pras_private.may_file_department_payment(d.native_company_id,d.origin_department_id,
               d.charged_department_id,d.project_id,'edit')
          or (d.version=1 and s.draft_id is null and pras_private.may_file_department_payment(d.native_company_id,
               d.origin_department_id,d.charged_department_id,d.project_id,'add')))
        then 'edit' end
    when s.status='pending_manager' and s.manager_id=auth.uid() then 'view'
    when not pras_private.functional_draft_allowed(d.id) then null
    when d.created_by=auth.uid() and (pras_private.admin_state()='ready' or pras_private.requester_center(d.cost_center_id))
      then case when (s.status is null or s.status in ('returned','withdrawn'))
        and (pras_private.functional_draft_allowed(d.id,'create','edit')
          or (d.version=1 and s.draft_id is null and pras_private.functional_draft_allowed(d.id,'create','new'))) then 'edit' else 'view' end
    when s.status is not null and exists (
      select 1 from pras_private.beneficiary_review_roles r where r.company_id=s.company_id and r.user_id=auth.uid() and (
        r.role_code='finance'
        or (r.role_code='accounting' and s.status='paid')
        or (r.role_code='treasury' and s.status in ('pending_treasury','pending_executive','pending_executive_second','approved','paid'))
        or (s.executive_approval_required and r.role_code='executive_first'
          and s.status in ('pending_executive','pending_executive_second','approved','paid'))
        or (s.executive_approval_required and r.role_code='executive_second'
          and s.status in ('pending_executive_second','approved','paid'))
      )
    ) then 'view'
    when d.created_by<>auth.uid() and not pras_private.payment_backup_submitter(d.id)
      and s.company_id=(select cc.company_id from pras_private.cost_centers cc where cc.id=d.cost_center_id)
      and pras_private.payment_backup_company(s.company_id) and case s.status
        when 'pending_finance' then true
        when 'pending_treasury' then s.treasury_account_id is null
          or not coalesce(auth.uid() in (s.finance_by,s.funding_selected_by),false)
        when 'approved' then pras_private.payment_execution_actor(auth.uid(),d.created_by,s)
        when 'pending_executive' then pras_private.payment_executive_independent(auth.uid(),d.created_by,s)
        when 'pending_executive_second' then pras_private.payment_executive_independent(auth.uid(),d.created_by,s)
        else false end then 'view'
  end
  from pras_private.payment_drafts d left join pras_private.payment_request_submissions s on s.draft_id=d.id where d.id=p_draft;
$function$
;

create function public.budget_v2_pras_native_bank_drafts(p_page integer default 0)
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
        d.native_company_id as company_id,d.origin_department_id::text,
        d.charged_department_id::text, d.project_id::text, d.project_name,
        dep.name as department,d.beneficiary_id,d.bank_account_id,
        pras_private.may_file_department_payment(d.native_company_id,d.origin_department_id,
          d.charged_department_id,d.project_id,'edit') as editable
      from pras_private.payment_drafts d
      join pras_private.departments dep on dep.id=d.charged_department_id
      left join pras_private.payment_request_submissions s on s.draft_id=d.id
      where d.native_company_id is not null and d.created_by=auth.uid() and d.deleted_at is null
        and (s.status is null or s.status in ('returned','withdrawn'))
        and (pras_private.may_file_department_payment(d.native_company_id,d.origin_department_id,
               d.charged_department_id,d.project_id,'add') or
             pras_private.may_file_department_payment(d.native_company_id,d.origin_department_id,
               d.charged_department_id,d.project_id,'edit'))
      order by d.updated_at desc,d.id limit 26 offset p_page*25
    ) q
  ),'[]'::jsonb);
end;
$$;
revoke all on function public.budget_v2_pras_native_bank_drafts(integer) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_native_bank_drafts(integer) to authenticated;
