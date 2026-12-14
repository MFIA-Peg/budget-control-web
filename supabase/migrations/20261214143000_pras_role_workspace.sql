create function pras_private.cash_history_allowed(p_batch pras_private.cash_batches)
returns boolean language sql stable set search_path='' as $$
  select p_batch.status not in ('draft','deleted') and public.budget_v2_pras_access()
    and pras_private.review_mfa_ok()
    and (exists(select 1 from pras_private.cash_batch_events e where e.batch_id=p_batch.id and e.actor=auth.uid())
      or pras_private.admin_state()='ready')
$$;
alter table pras_private.cash_batches drop constraint cash_batches_status_check,
  add constraint cash_batches_status_check check(status in ('draft','manager','treasury','accounting_audit','finance','accounting_posting','posted','returned','deleted'));
create table pras_private.cash_request_revisions(
  batch_id uuid references pras_private.cash_batches(id),version integer,snapshot jsonb not null,primary key(batch_id,version)
);
alter table pras_private.cash_request_revisions enable row level security;
revoke all on pras_private.cash_request_revisions from public,anon,authenticated;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_creator_workspace(p_page integer,p_view text)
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
  if p_page is null or p_page < 0 or p_page > 100000 or p_view is null or p_view not in ('drafts','sent','returned') then
    raise exception 'Invalid page' using errcode = '22023';
  end if;

  select coalesce(jsonb_agg(to_jsonb(q) order by q.updated_at desc, q.id desc), '[]'::jsonb)
  into records from (
    select r.id, pras_private.payment_document_access(r.id) is not null as can_view_documents,r.cost_center_id,
      case when r.created_by=auth.uid() then r.third_party_original_id end as third_party_original_id,
      case when r.created_by=auth.uid() then r.third_party_reason end as third_party_reason,
      case when r.created_by=auth.uid() then (select name from pras_private.beneficiaries where id=r.third_party_original_id) end as third_party_original_name,
      r.project_id::text,r.project_name,r.purpose, r.amount::text as amount, r.currency, r.due_date,
      r.updated_at, r.version, r.created_by = auth.uid() and pras_private.functional_center_allowed(r.cost_center_id,r.project_id,'create','edit')
        and (s.status is null or s.status in ('withdrawn','returned')) as editable,
      r.created_by=auth.uid() and (s.status is null or s.status in ('withdrawn','returned'))
        and pras_private.functional_center_allowed(r.cost_center_id,r.project_id,'create',
          case when s.draft_id is null then 'new' else 'edit' end) as can_submit,
      r.created_by=auth.uid() and e.draft_id is null and (s.draft_id is null or s.status in ('returned','withdrawn')) and (administrator or pras_private.functional_managed()) and pras_private.functional_center_allowed(r.cost_center_id,r.project_id,'create','delete') as can_delete,
      coalesce(s.status,'draft') as request_status, s.reference as request_reference,
      case when administrator or r.created_by=auth.uid() then s.review_note end as request_note, s.executive_approval_required,s.fx_total_sar::text,
      case when administrator or r.created_by=auth.uid() then e.executed_on end as executed_on,
      case when administrator or r.created_by=auth.uid() then e.payment_reference end as execution_reference,
      case when administrator or r.created_by=auth.uid() then e.amount_sar::text end as paid_sar,
      s.status='paid' and r.created_by=auth.uid() as can_view_proof, s.covered_liquidity_sar::text as covered_liquidity_sar, r.created_by = auth.uid() and s.status='pending_finance' and pras_private.functional_center_allowed(r.cost_center_id,r.project_id,'create','edit') as can_withdraw,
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
    where r.deleted_at is null and r.created_by=auth.uid()
      and case p_view when 'drafts' then s.draft_id is null or s.status='withdrawn'
        when 'sent' then s.status not in ('withdrawn','returned')
        when 'returned' then s.status='returned' end
      and (administrator or (pras_private.requester_scope(cc.company_id,cc.department_id)
      and pras_private.functional_allowed(cc.company_id,cc.department_id,r.project_id,'create')
      and (r.created_by=auth.uid() or s.draft_id is not null)))
    order by r.updated_at desc, r.id desc
    limit 26 offset p_page * 25
  ) q;

  return jsonb_build_object(
    'state', access_state,
    'administrator', administrator,
    'scoped_roles', pras_private.functional_managed(),
    'drafts', records,
    'companies', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'code', code, 'name', name, 'executive_approval_enabled', executive_approval_enabled) order by name), '[]'::jsonb) from pras_private.companies where administrator or pras_private.requester_scope(id,null)),
    'departments', (select coalesce(jsonb_agg(jsonb_build_object('id', id::text, 'name', name) order by name), '[]'::jsonb) from budget_v2.departments where administrator),
    'project_options',(select coalesce(jsonb_agg(jsonb_build_object('center',l.cost_center_id,'id',p.id::text,'name',p.name,
        'can_create',pras_private.functional_center_allowed(l.cost_center_id,p.id,'create','new'),
        'can_edit',pras_private.functional_center_allowed(l.cost_center_id,p.id,'create','edit'))
      order by p.name,p.id),'[]'::jsonb) from pras_private.project_cost_centers l join budget_v2.projects p on p.id=l.project_id
      where l.active and pras_private.requester_center(l.cost_center_id)
        and pras_private.functional_center_allowed(l.cost_center_id,p.id,'create')),
    'cost_centers', (select coalesce(jsonb_agg(jsonb_build_object(
      'id', cc.id, 'company_id', cc.company_id, 'code', cc.code, 'name', cc.name, 'department_id', d.id::text, 'department', coalesce(d.name, cc.department_name), 'available', d.id is not null,
      'without_project',pras_private.functional_allowed(cc.company_id,cc.department_id,null,'create'),
      'can_create_without_project',pras_private.functional_allowed(cc.company_id,cc.department_id,null,'create','new'),
      'can_edit_without_project',pras_private.functional_allowed(cc.company_id,cc.department_id,null,'create','edit')
    ) order by cc.code), '[]'::jsonb) from pras_private.cost_centers cc left join budget_v2.departments d on d.id = cc.department_id
      where administrator or (d.id is not null and pras_private.requester_scope(cc.company_id,cc.department_id)))
  );
end;
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_delete_unused_draft(p_id uuid, p_version integer)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare item pras_private.payment_drafts%rowtype;
begin
  perform pras_private.require_requester();
  select * into item from pras_private.payment_drafts where id=p_id and created_by=auth.uid()
    and deleted_at is null and version=p_version for update;
  if not found or not (pras_private.admin_state()='ready' or pras_private.functional_managed())
    or not pras_private.functional_center_allowed(item.cost_center_id,item.project_id,'create','delete')
    or exists(select 1 from pras_private.payment_request_submissions where draft_id=p_id and status not in ('returned','withdrawn'))
    or exists(select 1 from pras_private.payment_executions where draft_id=p_id) then
    raise exception 'Only an unpaid draft or returned request you have permission to delete can be removed' using errcode='42501';
  end if;
  update pras_private.payment_drafts set deleted_at=clock_timestamp(),updated_at=clock_timestamp(),version=version+1 where id=p_id;
end;
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_cash_batch_workspace(p_page integer, p_scope text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok()
    or p_page is null or p_page not between 0 and 100000 then
    raise exception 'Verified Payments access and a valid page are required' using errcode='42501';
  end if;
  return jsonb_build_object(
    'centers',coalesce((select jsonb_agg(jsonb_build_object('id',cc.id,'company',cc.company_id,
      'label',co.name||' · '||cc.code||' · '||cc.name,
      'projects',coalesce((select jsonb_agg(jsonb_build_object('id',p.id::text,'name',p.name) order by p.name)
        from pras_private.project_cost_centers l join budget_v2.projects p on p.id=l.project_id
        where l.cost_center_id=cc.id and l.active
          and pras_private.functional_center_allowed(cc.id,p.id,'create','new')),'[]'::jsonb),
      'without_project',pras_private.functional_center_allowed(cc.id,null,'create','new')
    ) order by co.name,cc.code)
    from pras_private.cost_centers cc join pras_private.companies co on co.id=cc.company_id
    where cc.department_id is not null and pras_private.requester_center(cc.id)
      and pras_private.functional_allowed(cc.company_id,cc.department_id,null,'create','new',true)), '[]'::jsonb),
    'batches',coalesce((select jsonb_agg(to_jsonb(q) order by q.created_at desc,q.id) from (
      select b.id,b.title,b.status,b.center_id,b.project_id,b.total_sar::text,b.version,b.note,b.created_at,
        (b.created_by=auth.uid() and b.status in ('draft','returned')) as editable,
        (b.created_by=auth.uid() and b.status in ('draft','returned')
          and not exists(select 1 from pras_private.cash_batch_events e where e.batch_id=b.id and e.status='accounting_audit')
          and pras_private.functional_center_allowed(b.center_id,b.project_id,'create','delete')) as can_delete,
        pras_private.cash_batch_role(b) as role,cc.name as center,p.name as project
      from pras_private.cash_batches b join pras_private.cost_centers cc on cc.id=b.center_id
      left join budget_v2.projects p on p.id=b.project_id
      where (pras_private.cash_batch_role(b) is not null
          or (p_scope='history' and pras_private.cash_history_allowed(b)))
        and ((p_scope='history' and b.status not in ('draft','deleted')) or p_scope is null
          or (b.created_by=auth.uid() and case p_scope when 'creator_drafts' then b.status='draft'
            when 'creator_sent' then b.status not in ('draft','returned') when 'creator_returned' then b.status='returned' else false end)
          or p_scope=case pras_private.cash_batch_role(b)
          when 'creator' then 'requests'
          when 'treasury' then 'cash'
          when 'manager' then case when b.project_id is null then 'department' else 'project' end
          when 'finance' then 'initial'
          when 'accounting' then case b.status when 'accounting_audit' then 'audit' when 'accounting_posting' then 'posting' end
        end)
      order by b.created_at desc,b.id limit 26 offset 25*p_page
    ) q),'[]'::jsonb));
end;
$function$;

CREATE OR REPLACE FUNCTION pras_private.cash_batch_role(p_batch pras_private.cash_batches)
 RETURNS text
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  select case
    when not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then null
    when p_batch.status='deleted' then null
    when p_batch.created_by=auth.uid() then 'creator'
    when p_batch.status='manager' and p_batch.manager_id=auth.uid() then 'manager'
    when p_batch.status='treasury' and p_batch.manager_id<>auth.uid()
      and pras_private.functional_center_allowed(p_batch.center_id,p_batch.project_id,'review','new')
      and exists(select 1 from pras_private.beneficiary_review_roles r where r.company_id=p_batch.company_id
        and r.user_id=auth.uid() and r.role_code='treasury') then 'treasury'
    when p_batch.status in ('accounting_audit','accounting_posting','posted') and p_batch.manager_id<>auth.uid()
      and pras_private.functional_center_allowed(p_batch.center_id,p_batch.project_id,null)
      and exists(select 1 from pras_private.beneficiary_review_roles r where r.company_id=p_batch.company_id
        and r.user_id=auth.uid() and r.role_code='accounting') then 'accounting'
    when p_batch.status='finance' and p_batch.manager_id<>auth.uid()
      and pras_private.functional_center_allowed(p_batch.center_id,p_batch.project_id,'initial_approval','new')
      and not exists(select 1 from pras_private.cash_batch_events e
        where e.batch_id=p_batch.id and e.status='finance' and e.actor=auth.uid())
      and exists(select 1 from pras_private.beneficiary_review_roles r where r.company_id=p_batch.company_id
        and r.user_id=auth.uid() and r.role_code='finance') then 'finance'
  end;
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_save_cash_request(p_id uuid,p_center uuid,p_project bigint,p_title text,p_lines jsonb,p_version integer,p_send boolean)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  paid_out boolean;
  center pras_private.cost_centers%rowtype;
  managers uuid[];
  previous pras_private.cash_batches%rowtype;
  next_status text;
  next_version integer;
  line record;
  attachment record;
  total numeric:=0;
  batch_title text:=nullif(btrim(p_title),'');
begin
  if p_id is null or p_send is null then raise exception 'Invalid cash draft' using errcode='22023'; end if;
  perform pg_advisory_xact_lock(hashtextextended(p_id::text,0));
  select * into previous from pras_private.cash_batches where id=p_id for update;
  if found and (previous.created_by<>auth.uid() or previous.status not in ('draft','returned')
    or previous.version is distinct from p_version
    or not pras_private.functional_center_allowed(previous.center_id,previous.project_id,'create','edit'))
    or not found and p_version is not null then
    raise exception 'This cash request cannot be edited' using errcode='42501';
  end if;
  paid_out:=exists(select 1 from pras_private.cash_batch_events e where e.batch_id=p_id and e.status='accounting_audit');
  next_status:=case when p_send and paid_out then 'accounting_audit' when p_send then 'manager'
    when previous.status='returned' then 'returned' else 'draft' end;
  next_version:=coalesce(previous.version,0)+1;
  select * into center from pras_private.cost_centers where id=p_center and department_id is not null;
  if not found then raise exception 'Choose a company cost center' using errcode='22023'; end if;
  perform pras_private.require_requester();
  if not pras_private.requester_center(center.id)
    or not pras_private.functional_center_allowed(center.id,p_project,'create',case when p_version is null then 'new' else 'edit' end) then
    raise exception 'This department or project is outside your request scope' using errcode='42501';
  end if;
  perform pras_private.payment_project_name(p_project,center.id);
  if p_id is null or batch_title is null or length(batch_title)>180 or jsonb_typeof(p_lines) is distinct from 'array'
    or octet_length(p_lines::text)>8388608 then
    raise exception 'Enter the batch title, movements and up to 6 MB of documents' using errcode='22023';
  end if;
  if jsonb_array_length(p_lines) not between 1 and 30 then
    raise exception 'Enter between 1 and 30 cash movements' using errcode='22023';
  end if;
  if paid_out then
    if previous.title is distinct from batch_title or previous.center_id is distinct from p_center or previous.project_id is distinct from p_project
      or exists (
        select 1 from (select * from pras_private.cash_batch_movements where batch_id=p_id) l
        full join jsonb_array_elements(p_lines) with ordinality v(data,n) on l.line=v.n
        where (l.movement_on is distinct from (v.data->>'movement_on')::date
            or l.beneficiary is distinct from btrim(v.data->>'beneficiary')
            or l.purpose is distinct from btrim(v.data->>'purpose')
            or l.amount_sar is distinct from (v.data->>'amount_sar')::numeric)
      ) then
      raise exception 'Cash has already been paid. Correct its supporting documents and keep the recorded movement details.' using errcode='22023';
    end if;
    managers:=array[previous.manager_id];
  elsif not p_send then
    managers:=array[coalesce(previous.manager_id,auth.uid())];
  elsif p_project is null then
    select array_agg(distinct a.user_id) into managers from pras_private.functional_assignments a
    join pras_private.functional_roles r on r.id=a.role_id and r.name='Department Manager'
    join budget_v2.members m on m.user_id=a.user_id
    where a.company_id=center.company_id and a.project_id is null
      and (a.department_id is null or a.department_id=center.department_id)
      and (a.unit_id is null or exists(select 1 from pras_private.management_unit_departments ud
        where ud.company_id=a.company_id and ud.unit_id=a.unit_id and ud.department_id=center.department_id))
      and a.user_id<>auth.uid() and m.active and m.removed_at is null
      and (m.system_admin or exists(select 1 from budget_v2.pras_portal_access x where x.user_id=m.user_id));
  else
    select array_agg(a.user_id) into managers from budget_v2.pricing_project_managers a
    join budget_v2.members m on m.user_id=a.user_id
    where a.project_id=p_project and a.user_id<>auth.uid() and m.active and m.removed_at is null
      and (m.system_admin or exists(select 1 from budget_v2.pras_portal_access x where x.user_id=m.user_id));
  end if;
  if cardinality(managers) is distinct from 1 then
    raise exception 'Assign exactly one independent manager with Payments access to this department or project' using errcode='22023';
  end if;
  select sum((v->>'amount_sar')::numeric) into total from jsonb_array_elements(p_lines) as v;
  if total is null or not(total>0 and total<1000000000000) then
    raise exception 'Enter valid movement amounts' using errcode='22023';
  end if;
  if previous.id is not null then
    insert into pras_private.cash_request_revisions(batch_id,version,snapshot)
      select p_id,previous.version,jsonb_build_object('header',to_jsonb(previous),'lines',(
        select jsonb_agg(to_jsonb(l)||jsonb_build_object('documents',(
          select jsonb_agg(to_jsonb(d)) from pras_private.cash_batch_documents d where d.batch_id=p_id and d.line=l.line
        ))) from pras_private.cash_batch_movements l where l.batch_id=p_id));
    delete from pras_private.cash_batch_documents where batch_id=p_id;
    delete from pras_private.cash_batch_movements where batch_id=p_id;
  end if;
  insert into pras_private.cash_batches(id,company_id,center_id,project_id,created_by,manager_id,title,status,total_sar,version,note)
    values(p_id,center.company_id,center.id,p_project,auth.uid(),managers[1],batch_title,next_status,total,next_version,case when p_send then null else previous.note end)
    on conflict(id) do update set company_id=excluded.company_id,center_id=excluded.center_id,project_id=excluded.project_id,
      manager_id=excluded.manager_id,title=excluded.title,status=excluded.status,total_sar=excluded.total_sar,version=excluded.version,note=excluded.note;
  for line in select * from jsonb_array_elements(p_lines) with ordinality as l(data,n) loop
    if length(btrim(coalesce(line.data->>'beneficiary',''))) not between 1 and 180
      or length(btrim(coalesce(line.data->>'purpose',''))) not between 1 and 1000
      or coalesce(line.data->>'amount_sar','') !~ '^[0-9]{1,12}(\.[0-9]{1,2})?$'
      or not coalesce(isfinite((line.data->>'movement_on')::date),false)
      or jsonb_typeof(line.data->'documents') is distinct from 'array'
      or jsonb_array_length(line.data->'documents') not between 1 and 3 then
      raise exception 'Complete movement % and attach 1 to 3 supporting documents',line.n using errcode='22023';
    end if;
    insert into pras_private.cash_batch_movements(batch_id,line,movement_on,beneficiary,purpose,amount_sar)
      values(p_id,line.n,(line.data->>'movement_on')::date,btrim(line.data->>'beneficiary'),
        btrim(line.data->>'purpose'),(line.data->>'amount_sar')::numeric);
    for attachment in select * from jsonb_array_elements(line.data->'documents') with ordinality as a(data,n) loop
      if length(btrim(coalesce(attachment.data->>'name',''))) not between 1 and 160
        or (attachment.data->>'name') ~ '[[:cntrl:]/]' or strpos(attachment.data->>'name',chr(92))>0 then
        raise exception 'Enter a valid attachment filename' using errcode='22023';
      end if;
      insert into pras_private.cash_batch_documents(batch_id,line,document_no,filename,mime,content)
        values(p_id,line.n,attachment.n,btrim(attachment.data->>'name'),attachment.data->>'mime',
          pras_private.payment_execution_proof(attachment.data->>'base64',attachment.data->>'mime'));
    end loop;
  end loop;
  insert into pras_private.cash_batch_events(batch_id,version,actor,status)
    values(p_id,next_version,auth.uid(),next_status);
end;
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_cash_batch_detail(p_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  item pras_private.cash_batches%rowtype;
begin
  select * into item from pras_private.cash_batches where id=p_id;
  if not found or (pras_private.cash_batch_role(item) is null and not pras_private.cash_history_allowed(item)) then
    raise exception 'This cash batch is unavailable to your account' using errcode='42501';
  end if;
  return jsonb_build_object('paid_out',exists(select 1 from pras_private.cash_batch_events e where e.batch_id=p_id and e.status='accounting_audit'),
    'center_id',item.center_id,'project_id',item.project_id,'title',item.title,'version',item.version,
    'events',coalesce((select jsonb_agg(jsonb_build_object('status',e.status,'note',e.note,'at',e.recorded_at,'actor',m.display_name) order by e.version)
      from pras_private.cash_batch_events e left join budget_v2.members m on m.user_id=e.actor where e.batch_id=p_id),'[]'::jsonb),'lines',coalesce((
    select jsonb_agg(to_jsonb(l) || jsonb_build_object('documents',coalesce((
      select jsonb_agg(jsonb_build_object('number',d.document_no,'filename',d.filename) order by d.document_no)
      from pras_private.cash_batch_documents d where d.batch_id=l.batch_id and d.line=l.line
    ),'[]'::jsonb)) order by l.line) from pras_private.cash_batch_movements l where l.batch_id=p_id
  ),'[]'::jsonb));
end;
$function$;
create function public.budget_v2_pras_delete_cash_request(p_id uuid,p_version integer)
returns void language plpgsql security definer set search_path='' as $$
declare b pras_private.cash_batches%rowtype;
begin
  perform pras_private.require_requester();
  select * into b from pras_private.cash_batches where id=p_id and created_by=auth.uid() and version=p_version
    and status in ('draft','returned') for update;
  if not found or exists(select 1 from pras_private.cash_batch_events e where e.batch_id=b.id and e.status='accounting_audit')
    or not pras_private.functional_center_allowed(b.center_id,b.project_id,'create','delete') then
    raise exception 'Only your unpaid draft or returned cash request can be deleted' using errcode='42501';
  end if;
  update pras_private.cash_batches set status='deleted',version=version+1 where id=p_id;
  insert into pras_private.cash_batch_events(batch_id,version,actor,status) values(p_id,b.version+1,auth.uid(),'deleted');
end;
$$;

revoke all on function public.budget_v2_pras_creator_workspace(integer,text),
  public.budget_v2_pras_save_cash_request(uuid,uuid,bigint,text,jsonb,integer,boolean),
  public.budget_v2_pras_delete_cash_request(uuid,integer) from public,anon;
grant execute on function public.budget_v2_pras_creator_workspace(integer,text),
  public.budget_v2_pras_save_cash_request(uuid,uuid,bigint,text,jsonb,integer,boolean),
  public.budget_v2_pras_delete_cash_request(uuid,integer) to authenticated;

create function public.budget_v2_pras_operational_tabs()
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare actor uuid:=auth.uid();
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then return '[]'::jsonb; end if;
  return (select coalesce(jsonb_agg(distinct tab),'[]'::jsonb) from (
    select 'requests' as tab where pras_private.requester_scope(null,null) or pras_private.admin_state()='ready'
    union all select 'reports'
    union all select case role_code when 'finance' then 'initial' when 'accounting' then 'accounting' else 'cash' end
      from pras_private.beneficiary_review_roles where user_id=actor and role_code in ('finance','treasury','accounting')
    union all select 'department' from pras_private.payment_line_managers where manager_id=actor
    union all select 'department' from pras_private.cash_batches where manager_id=actor and status='manager' and project_id is null
    union all select 'project' from budget_v2.pricing_project_managers where user_id=actor
    union all select 'department' from pras_private.functional_assignments a
      join pras_private.functional_roles r on r.id=a.role_id where a.user_id=actor and r.name='Department Manager'
    union all select 'project' from pras_private.cash_batches where manager_id=actor and status='manager' and project_id is not null
  ) tabs);
end;
$$;
revoke all on function public.budget_v2_pras_operational_tabs() from public,anon;
grant execute on function public.budget_v2_pras_operational_tabs() to authenticated;

create function public.budget_v2_pras_save_creator_bank_draft(
  p_id uuid,p_version integer,p_cost_center_id uuid,p_purpose text,p_currency text,
  p_amount numeric,p_due_date date,p_beneficiary_id uuid,p_payment_method text,p_bank_account_id uuid,
  p_project bigint,p_documents jsonb
) returns integer language plpgsql security definer set search_path='' as $$
declare version_saved integer; item jsonb;
begin
  if jsonb_typeof(p_documents) is distinct from 'array' or jsonb_array_length(p_documents)>3 then
    raise exception 'Attach up to three documents at a time' using errcode='22023';
  end if;
  version_saved:=public.budget_v2_pras_save_project_payment_draft(p_id,p_version,p_cost_center_id,p_purpose,p_currency,
    p_amount,p_due_date,p_beneficiary_id,p_payment_method,p_bank_account_id,p_project);
  for item in select value from jsonb_array_elements(p_documents) loop
    perform public.budget_v2_pras_add_payment_document(p_id,(item->>'p_id')::uuid,item->>'p_name',item->>'p_mime',item->>'p_base64');
  end loop;
  return version_saved;
end;
$$;
revoke all on function public.budget_v2_pras_save_creator_bank_draft(uuid,integer,uuid,text,text,numeric,date,uuid,text,uuid,bigint,jsonb) from public,anon;
grant execute on function public.budget_v2_pras_save_creator_bank_draft(uuid,integer,uuid,text,text,numeric,date,uuid,text,uuid,bigint,jsonb) to authenticated;
alter table pras_private.payment_request_submissions add column bank_operator_id uuid references budget_v2.members(user_id);

create function public.budget_v2_pras_bank_dispatch_choices(p_company uuid,p_id uuid)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  perform pras_private.treasury_require_role(p_company,'finance',false);
  if not exists(select 1 from pras_private.payment_request_submissions s join pras_private.payment_drafts d on d.id=s.draft_id
    where s.company_id=p_company and s.draft_id=p_id and d.payment_method='bank_transfer'
      and s.status in ('pending_finance','pending_treasury') and d.created_by<>auth.uid()
      and pras_private.functional_draft_allowed(d.id,'initial_approval')) then
    raise exception 'Bank request is unavailable for this Finance approval' using errcode='42501';
  end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id',m.user_id,'name',m.display_name) order by m.display_name,m.user_id)
    from pras_private.beneficiary_review_roles r join budget_v2.members m on m.user_id=r.user_id
    join pras_private.payment_request_submissions s on s.draft_id=p_id
    join pras_private.payment_drafts d on d.id=s.draft_id
    where r.company_id=p_company and r.role_code='treasury' and m.active and m.removed_at is null
      and (m.system_admin or exists(select 1 from budget_v2.pras_portal_access p where p.user_id=m.user_id))
      and m.user_id not in (d.created_by,auth.uid())
      and m.user_id is distinct from s.manager_id),'[]'::jsonb);
end;
$$;

create function public.budget_v2_pras_dispatch_bank_payment(p_company uuid,p_id uuid,p_version integer,
  p_account uuid,p_note text,p_payment_on date,p_operator uuid)
returns void language plpgsql security definer set search_path='' as $$
begin
  perform 1 from pras_private.payment_drafts where id=p_id for update;
  if p_operator is null or not exists(select 1 from jsonb_array_elements(
    public.budget_v2_pras_bank_dispatch_choices(p_company,p_id)) choice where choice->>'id'=p_operator::text) then
    raise exception 'Select an active bank officer assigned to the company' using errcode='22023';
  end if;
  perform public.budget_v2_pras_schedule_funded_payment(p_id,p_version,p_account,p_note,p_payment_on);
  update pras_private.payment_request_submissions set bank_operator_id=p_operator where draft_id=p_id and company_id=p_company;
  insert into pras_private.payment_request_events(draft_id,event,actor_id,budget_id,amount_sar,note)
    select s.draft_id,'bank_operator_assigned',auth.uid(),s.budget_id,s.reserved_sar,m.display_name
    from pras_private.payment_request_submissions s join budget_v2.members m on m.user_id=s.bank_operator_id where s.draft_id=p_id;
end;
$$;

create function pras_private.check_assigned_bank_operator() returns trigger
language plpgsql set search_path='' as $$
begin
  if new.bank_operator_id is not null and auth.uid() is distinct from new.bank_operator_id
    and ((new.treasury_by is not null and new.treasury_by is distinct from old.treasury_by)
      or (new.treasury_handoff_by is not null and new.treasury_handoff_by is distinct from old.treasury_handoff_by)) then
    raise exception 'Only the assigned bank officer may process this payment' using errcode='42501';
  end if;
  return new;
end;
$$;
create trigger pras_assigned_bank_operator before update of treasury_by,treasury_handoff_by
  on pras_private.payment_request_submissions for each row execute function pras_private.check_assigned_bank_operator();

create function public.budget_v2_pras_bank_sent_queue(p_company uuid,p_page integer)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  perform pras_private.treasury_require_role(p_company,'treasury',false);
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.treasury_handoff_at desc,q.id) from (
    select d.id,s.reference,d.purpose,b.name as beneficiary,s.treasury_handoff_reference,s.treasury_handoff_at,
      coalesce(s.fx_total_sar,d.amount)::text as amount_sar
    from pras_private.payment_request_submissions s join pras_private.payment_drafts d on d.id=s.draft_id
    left join pras_private.beneficiaries b on b.id=d.beneficiary_id
    where s.company_id=p_company and d.payment_method='bank_transfer' and s.status='approved'
      and s.treasury_handoff_by=auth.uid() and s.bank_confirmed_at is null
    order by s.treasury_handoff_at desc,d.id limit 26 offset p_page*25
  )q),'[]'::jsonb);
end;
$$;
revoke all on function public.budget_v2_pras_bank_dispatch_choices(uuid,uuid),
  public.budget_v2_pras_dispatch_bank_payment(uuid,uuid,integer,uuid,text,date,uuid),
  public.budget_v2_pras_bank_sent_queue(uuid,integer) from public,anon;
grant execute on function public.budget_v2_pras_bank_dispatch_choices(uuid,uuid),
  public.budget_v2_pras_dispatch_bank_payment(uuid,uuid,integer,uuid,text,date,uuid),
  public.budget_v2_pras_bank_sent_queue(uuid,integer) to authenticated;

CREATE OR REPLACE FUNCTION pras_private.payment_execution_actor(p_actor uuid, p_creator uuid, p_request pras_private.payment_request_submissions)
 RETURNS boolean
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  select p_actor is not null and (p_request.bank_operator_id is null or p_request.bank_operator_id=p_actor) and not exists (
    select 1 from unnest(array[p_creator,p_request.finance_by,p_request.funding_selected_by,
      p_request.executive_first_by,p_request.executive_second_by]) actor where actor=p_actor
  );
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_treasury_payment_queue(p_company uuid, p_page integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform pras_private.treasury_require_role(p_company,'treasury',false);
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.submitted_at,q.id) from (
    select d.id,d.version,(select b.name from pras_private.beneficiaries b where b.id=d.third_party_original_id) as third_party_original,d.purpose,d.payment_method,coalesce(s.fx_total_sar,d.amount)::text as amount_sar,d.currency,d.amount::text as original_amount,s.fx_estimated_fee::text,s.reference,s.submitted_at,a.label as account_label,s.executive_approval_required,
      greatest(a.balance_sar+pras_private.overdraft_limit(a.id,(now() at time zone 'Asia/Riyadh')::date)-a.minimum_sar-a.reserved_sar,0)::text as available_sar,
      a.status='active' and d.created_by<>auth.uid() and s.finance_by is distinct from auth.uid()
        and s.funding_selected_by is distinct from auth.uid() as actionable,
      pras_private.functional_draft_allowed(d.id,'review','new') as can_approve,
      pras_private.functional_draft_allowed(d.id,'review','edit') as can_return
    from pras_private.payment_request_submissions s join pras_private.payment_drafts d on d.id=s.draft_id
    join pras_private.treasury_accounts a on a.id=s.treasury_account_id
    where s.company_id=p_company and pras_private.functional_draft_allowed(d.id,'review') and s.status='pending_treasury' and (s.bank_operator_id is null or s.bank_operator_id=auth.uid())
    order by s.submitted_at,d.id limit 26 offset 25*p_page
  )q),'[]'::jsonb);
end;
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_payment_execution_stage_queue(p_company uuid, p_page integer, p_stage text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform pras_private.treasury_require_role(p_company,'treasury',false);
  if p_stage is null or p_stage not in ('treasury','proof') or p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.paid,q.submitted_at,q.id) from (
    select d.id,d.version,(select b.name from pras_private.beneficiaries b where b.id=d.third_party_original_id) as third_party_original,
      d.third_party_reason,(select filename from pras_private.payment_documents where id=d.third_party_document_id) as third_party_authorization,d.purpose,coalesce(e.amount_sar,s.fx_total_sar,d.amount)::text as amount_sar,d.currency,d.amount::text as original_amount,s.fx_estimated_fee::text,s.fx_rate_tol::text,s.fx_fee_tol::text,q.sar_per_unit::text as approved_rate,e.actual_fx_rate::text,e.actual_fx_fee::text,s.reference,s.submitted_at,s.scheduled_payment_on,s.treasury_handoff_reference,s.treasury_handoff_at,s.bank_confirmed_at,d.payment_method,
      s.status='paid' as paid,e.executed_on,e.record_number,e.payment_reference,
      b.name as beneficiary,a.label as funding_account,s.movement_type,bank.last_four as beneficiary_last_four,
      greatest(coalesce(s.fx_total_sar,d.amount)-greatest(a.balance_sar+pras_private.overdraft_limit(a.id,(now() at time zone 'Asia/Riyadh')::date)-a.minimum_sar-a.reserved_sar+s.covered_liquidity_sar,0),0)::text as shortfall_sar,
      pras_private.payment_execution_actor(auth.uid(),d.created_by,s) as actionable,
      pras_private.functional_draft_allowed(d.id,'review','new') as can_approve,
      pras_private.functional_draft_allowed(d.id,'review','edit') as can_return,
      (b.payment_hold or b.status is distinct from 'approved' or coalesce(b.document_expiry < (now() at time zone 'Asia/Riyadh')::date,false)
       or a.status is distinct from 'active' or (d.payment_method='bank_transfer' and bank.status is distinct from 'approved')) as destination_blocked,b.payment_hold as beneficiary_on_hold
    from pras_private.payment_request_submissions s
    join pras_private.payment_drafts d on d.id=s.draft_id
    join pras_private.beneficiaries b on b.id=d.beneficiary_id
    join pras_private.treasury_accounts a on a.id=s.treasury_account_id
    left join pras_private.beneficiary_bank_accounts bank on bank.id=d.bank_account_id
    left join pras_private.payment_executions e on e.draft_id=d.id
    left join pras_private.fx_rate_quotes q on q.id=s.fx_quote_id
    where s.company_id=p_company and (s.bank_operator_id is null or s.bank_operator_id=auth.uid()) and pras_private.functional_draft_allowed(d.id,'review') and s.status in ('approved','paid')
    and ((p_stage='treasury' and s.status='approved' and s.treasury_handoff_at is null)
      or (p_stage='proof' and (s.status='approved' and (s.treasury_handoff_at is not null
        and (d.payment_method='cash' or s.bank_confirmed_at is not null)))))
    order by s.status='paid',s.submitted_at,d.id limit 26 offset 25*p_page
  )q),'[]'::jsonb);
end;
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_bank_authorization_queue(p_company uuid, p_page integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform pras_private.treasury_require_role(p_company,'finance',false);
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.submitted_at,q.id) from (
    select d.id,d.version,s.reference,d.purpose,b.name as beneficiary,a.label as funding_account,operator.display_name as bank_operator,
      s.treasury_handoff_reference,s.bank_operation,s.bank_beneficiary_name,s.scheduled_payment_on,s.submitted_at,coalesce(s.fx_total_sar,d.amount) as amount_sar
    from pras_private.payment_request_submissions s join pras_private.payment_drafts d on d.id=s.draft_id
    join pras_private.beneficiaries b on b.id=d.beneficiary_id
    join pras_private.treasury_accounts a on a.id=s.treasury_account_id
    left join budget_v2.members operator on operator.user_id=s.bank_operator_id
    where s.company_id=p_company and s.status='approved' and d.payment_method='bank_transfer'
      and s.treasury_handoff_at is not null and s.bank_confirmed_at is null and (s.manager_id is null or s.bank_operation is not null)
    order by s.submitted_at,d.id limit 26 offset 25*p_page
  )q),'[]'::jsonb);
end;
$function$;

create function public.budget_v2_pras_bank_posting_action_queue(p_company uuid,p_page integer)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  if p_company is null or not public.budget_v2_pras_access() or not pras_private.review_mfa_ok()
    or (p_company is not null and not exists(select 1 from pras_private.beneficiary_review_roles
      where company_id=p_company and user_id=auth.uid() and role_code='accounting')) then
    raise exception 'Accounting or request owner access required' using errcode='42501';
  end if;
  if p_page is null or p_page not between 0 and 100000 then raise exception 'Invalid page' using errcode='22023'; end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.report_date desc,q.id) from (
    select d.id,s.reference,b.name as beneficiary,t.label as funding_account,e.amount_sar::text,
      e.payment_reference,e.executed_on as report_date,coalesce(a.status,'review') as stage,
      coalesce(a.version,0) as review_version,a.note
    from pras_private.payment_drafts d
    join pras_private.payment_request_submissions s on s.draft_id=d.id
    join pras_private.payment_executions e on e.draft_id=d.id
    join pras_private.treasury_accounts t on t.id=e.account_id
    left join pras_private.beneficiaries b on b.id=d.beneficiary_id
    left join pras_private.bank_accounting_review a on a.draft_id=d.id
    where d.payment_method='bank_transfer' and s.status='paid' and d.deleted_at is null
      and pras_private.functional_draft_allowed(d.id)
      and s.company_id=p_company and d.created_by<>auth.uid()
      and coalesce(a.status,'review')='review'
    order by e.executed_on desc,d.id limit 26 offset p_page*25
  ) q),'[]'::jsonb);
end;
$$;
revoke all on function public.budget_v2_pras_bank_posting_action_queue(uuid,integer) from public,anon;
grant execute on function public.budget_v2_pras_bank_posting_action_queue(uuid,integer) to authenticated;
