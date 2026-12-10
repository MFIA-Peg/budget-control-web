create table pras_private.payment_documents (
  id uuid primary key,
  draft_id uuid not null references pras_private.payment_drafts(id),
  filename text not null check (length(filename) between 1 and 160),
  mime text not null check (mime in ('application/pdf','image/png','image/jpeg')),
  bytes bytea not null check (octet_length(bytes) between 16 and 2097152),
  uploaded_by uuid not null references budget_v2.members(user_id),
  uploaded_at timestamptz not null default clock_timestamp(),
  withdrawn_at timestamptz
);
create index pras_payment_document_draft_idx on pras_private.payment_documents(draft_id,uploaded_at,id);
alter table pras_private.payment_documents enable row level security;
revoke all on table pras_private.payment_documents from public,anon,authenticated;

create function pras_private.payment_document_access(p_draft uuid)
returns text language sql stable set search_path = '' as $$
  select case
    when not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then null
    when d.created_by=auth.uid() and (pras_private.admin_state()='ready' or pras_private.requester_center(d.cost_center_id))
      then case when s.status is null or s.status in ('returned','withdrawn') then 'edit' else 'view' end
    when s.status is not null and exists (
      select 1 from pras_private.beneficiary_review_roles r where r.company_id=s.company_id and r.user_id=auth.uid() and (
        r.role_code='finance'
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
$$;

create function public.budget_v2_pras_payment_documents(p_draft uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare access text:=pras_private.payment_document_access(p_draft);
begin
  if access is null then raise exception 'Supporting documents are unavailable for this request' using errcode='42501'; end if;
  return jsonb_build_object('editable',access='edit','items',coalesce((
    select jsonb_agg(jsonb_build_object('id',d.id,'name',d.filename,'size',octet_length(d.bytes),'uploaded_at',d.uploaded_at)
      order by d.uploaded_at,d.id)
    from pras_private.payment_documents d where d.draft_id=p_draft and d.withdrawn_at is null
  ),'[]'::jsonb));
end;
$$;

create function public.budget_v2_pras_read_payment_document(p_draft uuid,p_id uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare result jsonb;
begin
  if pras_private.payment_document_access(p_draft) is null then
    raise exception 'Supporting documents are unavailable for this request' using errcode='42501';
  end if;
  select jsonb_build_object('name',filename,'mime',mime,'content',encode(bytes,'base64')) into result
    from pras_private.payment_documents where draft_id=p_draft and id=p_id and withdrawn_at is null;
  if not found then raise exception 'This supporting document is unavailable' using errcode='22023'; end if;
  return result;
end;
$$;

create function public.budget_v2_pras_add_payment_document(p_draft uuid,p_id uuid,p_name text,p_mime text,p_base64 text)
returns void language plpgsql security definer set search_path = '' as $$
declare label text:=btrim(p_name); content bytea; retained bigint; attached integer;
begin
  perform 1 from pras_private.payment_drafts where id=p_draft and created_by=auth.uid() for update;
  if not found or pras_private.payment_document_access(p_draft) is distinct from 'edit' then
    raise exception 'The request owner can attach documents while editing the draft' using errcode='42501';
  end if;
  if p_id is null or label is null or length(label) not between 1 and 160 or label ~ '[[:cntrl:]/]' or strpos(label,chr(92))>0
    or p_mime is null or not coalesce(case p_mime
      when 'application/pdf' then lower(label) like '%.pdf'
      when 'image/png' then lower(label) like '%.png'
      when 'image/jpeg' then lower(label) like '%.jpg' or lower(label) like '%.jpeg'
      else false end,false) then
    raise exception 'Choose a PDF, PNG or JPEG file with a valid filename' using errcode='22023';
  end if;
  begin
    content:=pras_private.payment_execution_proof(p_base64,p_mime);
  exception when data_exception then
    raise exception 'The supporting document must be a valid PDF, PNG or JPEG up to 2 MB' using errcode='22023';
  end;
  if exists(select 1 from pras_private.payment_documents d where d.id=p_id and d.draft_id=p_draft and d.withdrawn_at is null
    and d.filename=label and d.mime=p_mime and d.bytes=content) then return; end if;
  select coalesce(sum(octet_length(bytes)),0),count(*) filter (where withdrawn_at is null)
    into retained,attached from pras_private.payment_documents where draft_id=p_draft;
  if attached>=5 or retained+octet_length(content)>20971520 then
    raise exception 'The request supports five active files and up to 20 MB of retained documents' using errcode='22023';
  end if;
  insert into pras_private.payment_documents(id,draft_id,filename,mime,bytes,uploaded_by)
    values(p_id,p_draft,label,p_mime,content,auth.uid());
end;
$$;

create function public.budget_v2_pras_remove_payment_document(p_draft uuid,p_id uuid)
returns void language plpgsql security definer set search_path = '' as $$
begin
  perform 1 from pras_private.payment_drafts where id=p_draft and created_by=auth.uid() for update;
  if not found or pras_private.payment_document_access(p_draft) is distinct from 'edit' then
    raise exception 'Documents can be removed only while editing your own draft' using errcode='42501';
  end if;
  update pras_private.payment_documents set withdrawn_at=clock_timestamp()
    where draft_id=p_draft and id=p_id and withdrawn_at is null;
end;
$$;

revoke all on function pras_private.payment_document_access(uuid),public.budget_v2_pras_payment_documents(uuid),
  public.budget_v2_pras_read_payment_document(uuid,uuid),public.budget_v2_pras_add_payment_document(uuid,uuid,text,text,text),
  public.budget_v2_pras_remove_payment_document(uuid,uuid) from public,anon,authenticated;
grant execute on function public.budget_v2_pras_payment_documents(uuid),public.budget_v2_pras_read_payment_document(uuid,uuid),
  public.budget_v2_pras_add_payment_document(uuid,uuid,text,text,text),public.budget_v2_pras_remove_payment_document(uuid,uuid) to authenticated;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_draft_workspace(p_page integer DEFAULT 0)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  access_state text := pras_private.admin_state();
  records jsonb;
  administrator boolean := access_state='ready';
begin
  if access_state='landing' and pras_private.requester_scope(null,null) then
    access_state := case when pras_private.review_mfa_ok() then 'ready' else 'mfa_required' end;
  end if;
  if access_state <> 'ready' then
    return jsonb_build_object('state', access_state);
  end if;
  if p_page is null or p_page < 0 or p_page > 100000 then
    raise exception 'Invalid page' using errcode = '22023';
  end if;

  select coalesce(jsonb_agg(to_jsonb(q) order by q.updated_at desc, q.id desc), '[]'::jsonb)
  into records from (
    select r.id, pras_private.payment_document_access(r.id) is not null as can_view_documents,r.cost_center_id, r.project_id::text,r.project_name,r.purpose, r.amount::text as amount, r.currency, r.due_date,
      r.updated_at, r.version, r.created_by = auth.uid() and (s.status is null or s.status in ('withdrawn','returned')) as editable,
      coalesce(s.status,'draft') as request_status, s.reference as request_reference,
      case when administrator or r.created_by=auth.uid() then s.review_note end as request_note, s.executive_approval_required,s.fx_total_sar::text,
      case when administrator or r.created_by=auth.uid() then e.executed_on end as executed_on,
      case when administrator or r.created_by=auth.uid() then e.payment_reference end as execution_reference,
      case when administrator or r.created_by=auth.uid() then e.amount_sar::text end as paid_sar,
      s.status='paid' and r.created_by=auth.uid() as can_view_proof, s.covered_liquidity_sar::text as covered_liquidity_sar, r.created_by = auth.uid() and s.status='pending_finance' as can_withdraw,
      c.id as company_id, c.code as company_code, cc.code as cost_center_code,
      r.beneficiary_id, b.name as beneficiary_name, b.beneficiary_no::text as beneficiary_no,
      r.payment_method, r.bank_account_id, a.bank_name as payment_bank_name, case when administrator or r.created_by=auth.uid() then a.last_four end as payment_bank_last_four,
      case
        when s.status='paid' or r.payment_method is null then null
        when b.payment_hold then 'This beneficiary is on payment hold.'
        when b.status is distinct from 'approved' or b.document_expiry < (now() at time zone 'Asia/Riyadh')::date
          then 'Beneficiary approval or documents must be renewed.'
        when r.payment_method='bank_transfer' and (a.status is distinct from 'approved' or a.currency is distinct from r.currency)
          then 'Select an approved account for the payment currency.'
      end as payment_warning
    from pras_private.payment_drafts r
    join pras_private.cost_centers cc on cc.id = r.cost_center_id
    join pras_private.companies c on c.id = cc.company_id
    left join pras_private.beneficiaries b on b.id = r.beneficiary_id
    left join pras_private.beneficiary_bank_accounts a on a.id = r.bank_account_id
    left join pras_private.payment_request_submissions s on s.draft_id=r.id
    left join pras_private.payment_executions e on e.draft_id=r.id
    where administrator or (pras_private.requester_scope(cc.company_id,cc.department_id)
      and (r.created_by=auth.uid() or s.draft_id is not null))
    order by r.updated_at desc, r.id desc
    limit 26 offset p_page * 25
  ) q;

  return jsonb_build_object(
    'state', access_state,
    'administrator', administrator,
    'drafts', records,
    'companies', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'code', code, 'name', name, 'executive_approval_enabled', executive_approval_enabled) order by name), '[]'::jsonb) from pras_private.companies where administrator or pras_private.requester_scope(id,null)),
    'departments', (select coalesce(jsonb_agg(jsonb_build_object('id', id::text, 'name', name) order by name), '[]'::jsonb) from budget_v2.departments where administrator),
    'project_options',(select coalesce(jsonb_agg(jsonb_build_object('center',l.cost_center_id,'id',p.id::text,'name',p.name)
      order by p.name,p.id),'[]'::jsonb) from pras_private.project_cost_centers l join budget_v2.projects p on p.id=l.project_id
      where l.active and pras_private.requester_center(l.cost_center_id)),
    'cost_centers', (select coalesce(jsonb_agg(jsonb_build_object(
      'id', cc.id, 'company_id', cc.company_id, 'code', cc.code, 'name', cc.name, 'department_id', d.id::text, 'department', coalesce(d.name, cc.department_name), 'available', d.id is not null
    ) order by cc.code), '[]'::jsonb) from pras_private.cost_centers cc left join budget_v2.departments d on d.id = cc.department_id
      where administrator or (d.id is not null and pras_private.requester_scope(cc.company_id,cc.department_id)))
  );
end;
$function$;