-- The creator's selector uses the same native authorization as draft writes.
-- Results are directory names/identifiers only, with no budget or payment data.
create function public.budget_v2_pras_native_filing_origins()
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then
    raise exception 'Verified Payments access is required' using errcode='42501';
  end if;
  return coalesce((
    select jsonb_agg(to_jsonb(q) order by q.company_name,q.department_name,q.department_id)
    from (
      select a.company_id,c.code as company_code,c.name as company_name,a.department_id::text,
        d.name as department_name,
        pras_private.may_file_department_payment(a.company_id,a.department_id,a.department_id,null,'add') as can_add,
        pras_private.may_file_department_payment(a.company_id,a.department_id,a.department_id,null,'edit') as can_edit
      from pras_private.payment_company_departments a
      join pras_private.companies c on c.id=a.company_id
      join pras_private.departments d on d.id=a.department_id
      where a.active
    ) q where q.can_add or q.can_edit
  ),'[]'::jsonb);
end;
$$;
revoke all on function public.budget_v2_pras_native_filing_origins() from public,anon,authenticated;
grant execute on function public.budget_v2_pras_native_filing_origins() to authenticated;

create function public.budget_v2_pras_native_filing_choices(p_company uuid,p_origin bigint,p_action text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then
    raise exception 'Verified Payments access is required' using errcode='42501';
  end if;
  if p_action is distinct from 'add' and p_action is distinct from 'edit' then
    raise exception 'Invalid filing action' using errcode='22023';
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'department_id',q.department_id::text,'department_name',q.name,
      'can_file_without_project',q.can_operating,'projects',q.projects) order by q.name,q.department_id)
    from (
      select t.department_id,d.name,
        pras_private.may_file_department_payment(p_company,p_origin,t.department_id,null,p_action) as can_operating,
        coalesce((
          select jsonb_agg(jsonb_build_object('id',x.project_id::text,'name',p.name) order by p.name,x.project_id)
          from pras_private.payment_company_projects x
          join pras_private.projects p on p.id=x.project_id
          where x.company_id=t.company_id and x.department_id=t.department_id
            and pras_private.may_file_department_payment(p_company,p_origin,t.department_id,x.project_id,p_action)
        ),'[]'::jsonb) as projects
      from pras_private.payment_company_departments t join pras_private.departments d on d.id=t.department_id
      where t.company_id=p_company and t.active
    ) q where q.can_operating or jsonb_array_length(q.projects)>0
  ),'[]'::jsonb);
end;
$$;
revoke all on function public.budget_v2_pras_native_filing_choices(uuid,bigint,text) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_native_filing_choices(uuid,bigint,text) to authenticated;

-- Present verified labels to the draft owner without deriving department from historical fields.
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
        d.native_company_id as company_id,d.origin_department_id::text,
        d.charged_department_id::text, d.project_id::text, d.project_name,
        dep.name as department,co.code as company_code,d.beneficiary_id,d.bank_account_id,
        ben.name as beneficiary_name,bank.bank_name as payment_bank_name,bank.last_four as payment_bank_last_four,
        pras_private.payment_document_access(d.id) is not null as can_view_documents,
        pras_private.may_file_department_payment(d.native_company_id,d.origin_department_id,
          d.charged_department_id,d.project_id,'edit') as editable
      from pras_private.payment_drafts d
      join pras_private.departments dep on dep.id=d.charged_department_id
      join pras_private.companies co on co.id=d.native_company_id
      left join pras_private.beneficiaries ben on ben.id=d.beneficiary_id and ben.company_id=d.native_company_id
      left join pras_private.beneficiary_bank_accounts bank on bank.id=d.bank_account_id and bank.beneficiary_id=ben.id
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

-- Native draft payee pickers retain company confinement, holds/expiry and
-- approved bank-account currency checks. They never return contact details,
-- full account identifiers, documents or records from a different company.
create function public.budget_v2_pras_native_draft_beneficiaries(
  p_company uuid,p_origin bigint,p_action text,p_query text,p_page integer
) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
  term text:=lower(regexp_replace(btrim(coalesce(p_query,'')),'[[:space:]]+',' ','g'));
  reference_query text:=regexp_replace(translate(term,'٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹','01234567890123456789'),
    '^(ben[[:space:]#-]*)?0*','');
begin
  if not pras_private.may_file_department_payment(p_company,p_origin,p_origin,null,p_action) then
    raise exception 'Native filing access is required for this company' using errcode='42501';
  end if;
  if p_page is null or p_page not between 0 and 100000 or length(term)>150 then
    raise exception 'Invalid beneficiary search' using errcode='22023';
  end if;
  return coalesce((
    select jsonb_agg(to_jsonb(q) order by q.number desc) from (
      select b.id,b.name,b.status,b.beneficiary_no as number,'BEN-'||b.beneficiary_no as reference
      from pras_private.beneficiaries b
      where b.company_id=p_company and b.status='approved' and not b.payment_hold
        and (b.document_expiry is null or b.document_expiry >= (now() at time zone 'Asia/Riyadh')::date)
        and (term='' or strpos(lower(regexp_replace(b.name,'[[:space:]]+',' ','g')),term)>0
            or reference_query=b.beneficiary_no::text)
      order by b.beneficiary_no desc limit 26 offset 25*p_page
    ) q
  ),'[]'::jsonb);
end;
$$;
revoke all on function public.budget_v2_pras_native_draft_beneficiaries(uuid,bigint,text,text,integer)
  from public,anon,authenticated;
grant execute on function public.budget_v2_pras_native_draft_beneficiaries(uuid,bigint,text,text,integer) to authenticated;

create function public.budget_v2_pras_native_draft_payment_options(
  p_company uuid,p_origin bigint,p_action text,p_beneficiary_id uuid,p_currency text
) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare eligible boolean;
begin
  if not pras_private.may_file_department_payment(p_company,p_origin,p_origin,null,p_action) then
    raise exception 'Native filing access is required for this company' using errcode='42501';
  end if;
  select exists(
    select from pras_private.beneficiaries b where b.id=p_beneficiary_id and b.company_id=p_company
      and b.status='approved' and not b.payment_hold
      and (b.document_expiry is null or b.document_expiry >= (now() at time zone 'Asia/Riyadh')::date)
  ) into eligible;
  return jsonb_build_object(
    'eligible',eligible,
    'account_currencies',case when eligible then coalesce((
      select jsonb_agg(distinct a.currency order by a.currency)
      from pras_private.beneficiary_bank_accounts a where a.beneficiary_id=p_beneficiary_id and a.status='approved'
    ),'[]'::jsonb) else '[]'::jsonb end,
    'accounts',case when eligible then coalesce((
      select jsonb_agg(jsonb_build_object('id',a.id,'bank_name',a.bank_name,'last_four',a.last_four)
                        order by a.bank_name,a.last_four,a.id)
      from pras_private.beneficiary_bank_accounts a where a.beneficiary_id=p_beneficiary_id
        and a.status='approved' and a.currency=p_currency
    ),'[]'::jsonb) else '[]'::jsonb end
  );
end;
$$;
revoke all on function public.budget_v2_pras_native_draft_payment_options(uuid,bigint,text,uuid,text)
  from public,anon,authenticated;
grant execute on function public.budget_v2_pras_native_draft_payment_options(uuid,bigint,text,uuid,text) to authenticated;
