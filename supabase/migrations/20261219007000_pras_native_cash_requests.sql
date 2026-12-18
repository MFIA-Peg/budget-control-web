-- Independent native cash requests. No historic cash row, proof or budget is
-- converted. Cash payout and accounting posting are recorded after occurring
-- externally; this workflow does not send money or post to accounting itself.
create table pras_private.native_cash_requests (
  id uuid primary key,
  ledger_id uuid not null unique default gen_random_uuid(),
  company_id uuid not null,
  origin_department_id bigint not null,
  department_id bigint not null,
  project_id bigint,
  created_by uuid not null references budget_v2.members(user_id),
  manager_id uuid references budget_v2.members(user_id),
  title text not null check(length(btrim(title)) between 1 and 180),
  status text not null check(status in ('draft','manager','treasury','accounting_audit','finance','accounting_posting','posted','returned','deleted')),
  total_sar numeric(14,2) not null check(total_sar>0 and total_sar<1000000000000),
  version integer not null check(version>0),
  content_version integer not null check(content_version>0),
  paid_by uuid references budget_v2.members(user_id),
  paid_at timestamptz,
  note text,
  created_at timestamptz not null default clock_timestamp(),
  foreign key(company_id,origin_department_id) references pras_private.payment_company_departments(company_id,department_id),
  foreign key(company_id,department_id) references pras_private.payment_company_departments(company_id,department_id),
  foreign key(company_id,department_id,project_id) references pras_private.payment_company_projects(company_id,department_id,project_id),
  check((paid_at is null)=(paid_by is null)),
  check(status not in ('accounting_audit','finance','accounting_posting','posted') or paid_at is not null),
  check(status in ('draft','deleted') or manager_id is not null)
);
create index pras_native_cash_status_idx on pras_private.native_cash_requests(company_id,department_id,status,created_at,id);
create index pras_native_cash_owner_idx on pras_private.native_cash_requests(created_by,created_at,id);

create table pras_private.native_cash_content (
  request_id uuid references pras_private.native_cash_requests(id),
  revision integer,
  line integer,
  movement_on date not null check(isfinite(movement_on)),
  beneficiary text not null,
  purpose text not null,
  amount_sar numeric(14,2) not null check(amount_sar>0 and amount_sar<1000000000000),
  primary key(request_id,revision,line)
);
create table pras_private.native_cash_proofs (
  request_id uuid,
  revision integer,
  line integer,
  document_no integer,
  filename text not null,
  mime text not null,
  content bytea not null,
  primary key(request_id,revision,line,document_no),
  foreign key(request_id,revision,line) references pras_private.native_cash_content(request_id,revision,line)
);
create table pras_private.native_cash_events (
  request_id uuid references pras_private.native_cash_requests(id),
  version integer,
  actor_id uuid not null references budget_v2.members(user_id),
  from_status text,
  status text not null,
  content_version integer not null,
  request_snapshot jsonb,
  note text,
  recorded_at timestamptz not null default clock_timestamp(),
  primary key(request_id,version)
);
alter table pras_private.native_cash_requests enable row level security;
alter table pras_private.native_cash_content enable row level security;
alter table pras_private.native_cash_proofs enable row level security;
alter table pras_private.native_cash_events enable row level security;
revoke all on table pras_private.native_cash_requests,pras_private.native_cash_content,
  pras_private.native_cash_proofs,pras_private.native_cash_events from public,anon,authenticated;

create function pras_private.native_cash_has_permission(p_company uuid,p_department bigint,p_leaf text)
returns boolean language sql stable set search_path='' as $$
  select public.budget_v2_pras_access() and pras_private.review_mfa_ok() and exists(
    select from pras_private.central_effective e
    where e.member=auth.uid() and e.company_id=p_company and e.department_id=p_department::text
      and e.portal='pras' and e.path=p_company::text||'/'||p_department||'/pras/'||p_leaf
  );
$$;
revoke all on function pras_private.native_cash_has_permission(uuid,bigint,text) from public,anon,authenticated;

create function pras_private.native_cash_manager_candidates(p_request pras_private.native_cash_requests)
returns setof uuid language sql stable set search_path='' as $$
  select distinct e.member from pras_private.central_effective e
  where e.company_id=p_request.company_id and e.department_id=p_request.department_id::text
    and e.portal='pras' and e.member<>p_request.created_by and
    e.path=p_request.company_id::text||'/'||p_request.department_id||'/pras/'||
      case when p_request.project_id is null then 'manager/review' else 'project/review' end
    and (p_request.project_id is null or exists(select from pras_private.project_manager_assignments p
      where p.company_id=p_request.company_id and p.project_id=p_request.project_id and p.user_id=e.member));
$$;
revoke all on function pras_private.native_cash_manager_candidates(pras_private.native_cash_requests) from public,anon,authenticated;

create function pras_private.native_cash_actor_role(b pras_private.native_cash_requests)
returns text language sql stable set search_path='' as $$
  select case
    when not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() or b.status='deleted' then null
    when b.created_by=auth.uid() then 'creator'
    when b.status='manager' and b.manager_id=auth.uid() and exists(
      select from pras_private.native_cash_manager_candidates(b) a where a=auth.uid()) then 'manager'
    when b.status='treasury' and b.manager_id<>auth.uid() and b.paid_at is null
      and (pras_private.native_cash_has_permission(b.company_id,b.department_id,'cash/add')
        or pras_private.native_cash_has_permission(b.company_id,b.department_id,'treasury/add')) then 'treasury'
    when b.status in ('accounting_audit','accounting_posting','posted') and b.manager_id<>auth.uid()
      and b.paid_by is distinct from auth.uid()
      and pras_private.native_cash_has_permission(b.company_id,b.department_id,'accounting/post')
      and not exists(select from pras_private.native_cash_events e where e.request_id=b.id
        and e.from_status='finance' and e.status='accounting_posting' and e.actor_id=auth.uid()) then 'accounting'
    when b.status='finance' and b.manager_id<>auth.uid() and b.paid_by is distinct from auth.uid()
      and pras_private.native_cash_has_permission(b.company_id,b.department_id,'finance/approve')
      and not exists(select from pras_private.native_cash_events e where e.request_id=b.id
        and e.from_status='accounting_audit' and e.status='finance' and e.actor_id=auth.uid()) then 'finance'
  end;
$$;
revoke all on function pras_private.native_cash_actor_role(pras_private.native_cash_requests) from public,anon,authenticated;

create function pras_private.native_cash_history_allowed(b pras_private.native_cash_requests)
returns boolean language sql stable set search_path='' as $$
  select b.status not in ('draft','deleted') and (
    pras_private.native_cash_has_permission(b.company_id,b.department_id,'report/read')
    or (public.budget_v2_pras_access() and pras_private.review_mfa_ok() and (
      pras_private.admin_state()='ready' or exists(select from pras_private.native_cash_events e
        where e.request_id=b.id and e.actor_id=auth.uid()))));
$$;
revoke all on function pras_private.native_cash_history_allowed(pras_private.native_cash_requests) from public,anon,authenticated;

-- A report-only role can see scoped report data, but cannot open the underlying
-- proof bytes. Prior actors need a currently assigned workflow permission.
create function pras_private.native_cash_proof_allowed(b pras_private.native_cash_requests)
returns boolean language sql stable set search_path='' as $$
  select pras_private.native_cash_actor_role(b) is not null
    or (b.status not in ('draft','deleted') and exists(
      select from pras_private.native_cash_events e where e.request_id=b.id and e.actor_id=auth.uid()
      and case e.from_status
        when 'manager' then exists(select from pras_private.native_cash_manager_candidates(b) a where a=auth.uid())
        when 'treasury' then pras_private.native_cash_has_permission(b.company_id,b.department_id,'cash/add')
          or pras_private.native_cash_has_permission(b.company_id,b.department_id,'treasury/add')
        when 'accounting_audit' then pras_private.native_cash_has_permission(b.company_id,b.department_id,'accounting/post')
        when 'accounting_posting' then pras_private.native_cash_has_permission(b.company_id,b.department_id,'accounting/post')
        when 'finance' then pras_private.native_cash_has_permission(b.company_id,b.department_id,'finance/approve')
        else false end));
$$;
revoke all on function pras_private.native_cash_proof_allowed(pras_private.native_cash_requests) from public,anon,authenticated;

create function public.budget_v2_pras_save_native_cash(
  p_id uuid,p_version integer,p_company uuid,p_origin bigint,p_department bigint,p_project bigint,p_title text,p_lines jsonb,p_send boolean
) returns integer language plpgsql security definer set search_path='' as $$
declare
  old pras_private.native_cash_requests%rowtype;
  item pras_private.native_cash_requests%rowtype;
  detail record;
  proof record;
  proof_bytes bytea;
  total_bytes numeric:=0;
  total_amount numeric:=0;
  managers uuid[];
  safe_title text:=btrim(p_title);
begin
  if p_id is null or p_send is null or length(coalesce(safe_title,'')) not between 1 and 180
    or jsonb_typeof(p_lines) is distinct from 'array' or octet_length(p_lines::text)>8400000 then
    raise exception 'Enter valid cash details with up to 6 MB of documents' using errcode='22023';
  end if;
  if jsonb_array_length(p_lines) not between 1 and 30 then
    raise exception 'Enter between 1 and 30 cash movements' using errcode='22023';
  end if;
  if not pras_private.may_file_department_payment(p_company,p_origin,p_department,p_project,
    case when p_version is null then 'add' else 'edit' end) then
    raise exception 'This department or project is outside your filing scope' using errcode='42501';
  end if;
  perform pg_advisory_xact_lock(hashtextextended(p_id::text,0));
  select * into old from pras_private.native_cash_requests b where b.id=p_id for update;
  if old.id is not null and (old.created_by is distinct from auth.uid() or old.company_id is distinct from p_company
    or old.origin_department_id is distinct from p_origin or old.status not in ('draft','returned')
    or not pras_private.may_file_department_payment(old.company_id,old.origin_department_id,old.department_id,old.project_id,'edit')) then
    raise exception 'This native cash payment is not editable' using errcode='42501';
  end if;
  if old.version is distinct from p_version then raise exception 'This cash request changed. Reopen it.' using errcode='P0001'; end if;
  for detail in select value line_data,ordinality n from jsonb_array_elements(p_lines) with ordinality loop
    if length(btrim(coalesce(detail.line_data->>'beneficiary',''))) not between 1 and 180
      or length(btrim(coalesce(detail.line_data->>'purpose',''))) not between 1 and 1000
      or coalesce(detail.line_data->>'amount_sar','') !~ '^[0-9]{1,12}(\.[0-9]{1,2})?$'
      or not coalesce(isfinite((detail.line_data->>'movement_on')::date),false)
      or jsonb_typeof(detail.line_data->'documents') is distinct from 'array' then
      raise exception 'Enter valid movement details on line %',detail.n using errcode='22023';
    end if;
    if (detail.line_data->>'amount_sar')::numeric<=0 or jsonb_array_length(detail.line_data->'documents')>3
      or (p_send and jsonb_array_length(detail.line_data->'documents')<1) then
      raise exception 'Enter a positive amount and attach 1 to 3 documents before sending movement %',detail.n using errcode='22023';
    end if;
    total_amount:=total_amount+(detail.line_data->>'amount_sar')::numeric;
    if p_send and old.paid_at is null then
      perform pras_private.require_open_fiscal_date(p_company,(detail.line_data->>'movement_on')::date);
    end if;
  end loop;
  if total_amount>=1000000000000 then raise exception 'Cash total exceeds the allowed range' using errcode='22023'; end if;

  if old.paid_at is not null and ((old.title,old.department_id,old.project_id) is distinct from (safe_title,p_department,p_project)
    or exists (select from (
      select l.line,l.movement_on,l.beneficiary,l.purpose,l.amount_sar from pras_private.native_cash_content l
      where l.request_id=p_id and l.revision=old.content_version
    ) l full join jsonb_array_elements(p_lines) with ordinality z(data,n) on l.line=z.n
    where (l.movement_on,l.beneficiary,l.purpose,l.amount_sar) is distinct from
      ((z.data->>'movement_on')::date,btrim(z.data->>'beneficiary'),btrim(z.data->>'purpose'),(z.data->>'amount_sar')::numeric))) then
    raise exception 'Cash was already paid. Only supporting documents can be corrected.' using errcode='22023';
  end if;

  item:=old;
  item.id:=p_id; item.company_id:=p_company; item.origin_department_id:=p_origin;
  item.department_id:=p_department; item.project_id:=p_project; item.created_by:=auth.uid();
  item.title:=safe_title; item.total_sar:=total_amount;
  item.version:=coalesce(old.version,0)+1; item.content_version:=coalesce(old.content_version,0)+1;
  item.status:=case when p_send and old.paid_at is not null then 'accounting_audit'
    when p_send then 'manager' when old.status='returned' then 'returned' else 'draft' end;
  if item.status='manager' then
    select array_agg(a) into managers from pras_private.native_cash_manager_candidates(item) a;
    if cardinality(managers) is distinct from 1 then
      raise exception 'Assign exactly one independent manager for this department or project' using errcode='22023';
    end if;
    item.manager_id:=managers[1];
  end if;
  insert into pras_private.native_cash_requests(id,company_id,origin_department_id,department_id,project_id,created_by,
    manager_id,title,status,total_sar,version,content_version,paid_by,paid_at,note)
  values(item.id,item.company_id,item.origin_department_id,item.department_id,item.project_id,item.created_by,
    item.manager_id,item.title,item.status,item.total_sar,item.version,item.content_version,item.paid_by,item.paid_at,
    case when not p_send then old.note end)
  on conflict(id) do update set department_id=excluded.department_id,project_id=excluded.project_id,
    manager_id=excluded.manager_id,title=excluded.title,status=excluded.status,total_sar=excluded.total_sar,
    version=excluded.version,content_version=excluded.content_version,note=excluded.note;

  for detail in select value line_data,ordinality n from jsonb_array_elements(p_lines) with ordinality loop
    insert into pras_private.native_cash_content values(p_id,item.content_version,detail.n,
      (detail.line_data->>'movement_on')::date,btrim(detail.line_data->>'beneficiary'),
      btrim(detail.line_data->>'purpose'),(detail.line_data->>'amount_sar')::numeric);
    for proof in select value proof_data,ordinality n from jsonb_array_elements(detail.line_data->'documents') with ordinality loop
      if length(btrim(coalesce(proof.proof_data->>'name',''))) not between 1 and 160
        or (proof.proof_data->>'name')~'[[:cntrl:]/]' or strpos(proof.proof_data->>'name',chr(92))>0 then
        raise exception 'Enter a valid attachment filename' using errcode='22023';
      end if;
      proof_bytes:=pras_private.payment_execution_proof(proof.proof_data->>'base64',proof.proof_data->>'mime');
      total_bytes:=total_bytes+octet_length(proof_bytes);
      if total_bytes>6000000 then raise exception 'Cash documents are limited to 6 MB per request' using errcode='22023';end if;
      insert into pras_private.native_cash_proofs values(p_id,item.content_version,detail.n,proof.n,
        btrim(proof.proof_data->>'name'),proof.proof_data->>'mime',proof_bytes);
    end loop;
  end loop;
  insert into pras_private.native_cash_events(request_id,version,actor_id,from_status,status,content_version,request_snapshot)
  values(p_id,item.version,auth.uid(),old.status,item.status,item.content_version,
    jsonb_build_object('company_id',p_company,'origin_department_id',p_origin,'department_id',p_department,
      'project_id',p_project,'title',safe_title,'total_sar',total_amount::text));
  return item.version;
end;
$$;

create function public.budget_v2_pras_decide_native_cash(p_id uuid,p_version integer,p_approved boolean,p_note text)
returns text language plpgsql security definer set search_path='' as $$
declare
  item pras_private.native_cash_requests%rowtype;
  role_name text;
  next_status text;
  note_text text:=nullif(btrim(p_note),'');
  month record;
  budget_line uuid;
begin
  select * into item from pras_private.native_cash_requests where id=p_id for update;
  role_name:=pras_private.native_cash_actor_role(item);
  if item.id is null or role_name is null or role_name='creator' or not pras_private.recent_review_totp()
    or item.status not in ('manager','treasury','accounting_audit','finance','accounting_posting') then
    raise exception 'Verified cash approval access required for this stage' using errcode='42501';
  end if;
  if item.version is distinct from p_version then raise exception 'This cash request changed. Reopen it.' using errcode='P0001'; end if;
  if p_approved is null or length(note_text)>1000 or (not p_approved and note_text is null)
    or (p_approved and item.status='accounting_posting' and note_text is null) then
    raise exception 'Enter a return reason or the accounting posting reference' using errcode='22023';
  end if;
  next_status:=case when not p_approved then 'returned' when item.status='manager' then 'treasury'
    when item.status='treasury' then 'accounting_audit' when item.status='accounting_audit' then 'finance'
    when item.status='finance' then 'accounting_posting' else 'posted' end;
  if item.status='finance' and p_approved then
    perform pras_private.require_approval_amount(item.company_id,auth.uid(),item.total_sar);
  end if;
  for month in select date_trunc('month',l.movement_on::timestamp)::date period,sum(l.amount_sar) amount
      from pras_private.native_cash_content l where l.request_id=p_id and l.revision=item.content_version group by 1 order by 1
  loop
    if p_approved and item.status in ('manager','treasury','finance','accounting_posting') then
      perform pras_private.require_open_fiscal_date(item.company_id,month.period);
    end if;
    if next_status='accounting_posting' then
      insert into pras_private.department_payment_budgets(company_id,department_id,project_id,kind,period)
      values(item.company_id,item.department_id,item.project_id,'operating',month.period) on conflict do nothing;
    end if;
    if next_status='accounting_posting' or item.status='accounting_posting' then
      select b.id into strict budget_line from pras_private.department_payment_budgets b
      where b.company_id=item.company_id and b.department_id=item.department_id
        and b.project_id is not distinct from item.project_id and b.kind='operating' and b.period=month.period for update;
      if next_status='accounting_posting' then
        insert into pras_private.department_payment_budget_allocations as a(request_id,budget_id,amount_sar,state)
        values(item.ledger_id,budget_line,month.amount,'reserved')
        on conflict(request_id,budget_id) do update set amount_sar=excluded.amount_sar,state='reserved' where a.state='released';
      else
        update pras_private.department_payment_budget_allocations
          set state=case when p_approved then 'posted' else 'released' end
          where request_id=item.ledger_id and budget_id=budget_line and state='reserved' and amount_sar=month.amount;
      end if;
      if not found then raise exception 'Cash budget amounts could not be reconciled' using errcode='P0001'; end if;
    end if;
  end loop;
  update pras_private.native_cash_requests set status=next_status,version=version+1,note=note_text,
    paid_at=case when item.status='treasury' and p_approved then clock_timestamp() else item.paid_at end,
    paid_by=case when item.status='treasury' and p_approved then auth.uid() else item.paid_by end where id=p_id;
  insert into pras_private.native_cash_events(request_id,version,actor_id,from_status,status,content_version,note)
    values(p_id,item.version+1,auth.uid(),item.status,next_status,item.content_version,note_text);
  return next_status;
end;
$$;

create function public.budget_v2_pras_delete_native_cash(p_id uuid,p_version integer)
returns void language plpgsql security definer set search_path='' as $$
declare item pras_private.native_cash_requests%rowtype;
begin
  select * into item from pras_private.native_cash_requests where id=p_id and created_by=auth.uid()
    and status in ('draft','returned') and paid_at is null for update;
  if not found or not pras_private.native_cash_has_permission(item.company_id,item.origin_department_id,'creator/delete')
    or not pras_private.may_file_department_payment(item.company_id,item.origin_department_id,item.department_id,item.project_id,'edit') then
    raise exception 'Only your unpaid cash draft may be removed' using errcode='42501';
  end if;
  if item.version is distinct from p_version then raise exception 'This cash request changed. Reopen it.' using errcode='P0001'; end if;
  update pras_private.native_cash_requests set status='deleted',version=version+1 where id=p_id;
  insert into pras_private.native_cash_events(request_id,version,actor_id,from_status,status,content_version)
    values(p_id,item.version+1,auth.uid(),item.status,'deleted',item.content_version);
end;
$$;

create function public.budget_v2_pras_native_cash_workspace(p_page integer,p_scope text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok()
    or p_page is null or p_page not between 0 and 100000
    or p_scope is null or p_scope not in ('creator_drafts','creator_sent','creator_returned','department','project','cash','audit','initial','posting','history') then
    raise exception 'Verified PRAS access and valid scope required' using errcode='42501';
  end if;
  return coalesce((select jsonb_agg(to_jsonb(q) order by q.created_at desc,q.id) from (
    select b.id,b.title,b.status,b.version,b.total_sar::text,b.note,b.created_at,d.name as department,p.name as project,
      true as native,
      (r.name='creator' and b.status in ('draft','returned') and
        pras_private.may_file_department_payment(b.company_id,b.origin_department_id,b.department_id,b.project_id,'edit')) as editable,
      (r.name='creator' and b.status in ('draft','returned') and b.paid_at is null
        and pras_private.native_cash_has_permission(b.company_id,b.origin_department_id,'creator/delete')
        and pras_private.may_file_department_payment(b.company_id,b.origin_department_id,b.department_id,b.project_id,'edit')) as can_delete,
      pras_private.native_cash_proof_allowed(b) as can_open_documents,
      r.name as role,
      case when r.name in ('manager','finance') and not (r.name='manager' and b.project_id is not null) then (
        select coalesce(jsonb_agg(pras_private.native_payment_budget_advisory(b.company_id,b.department_id,b.project_id,
          'operating',m.period,b.ledger_id,m.amount) || jsonb_build_object('period',m.period) order by m.period),'[]')
        from (select date_trunc('month',l.movement_on::timestamp)::date period,sum(l.amount_sar) amount
          from pras_private.native_cash_content l
          where l.request_id=b.id and l.revision=b.content_version group by 1) m
      ) end as budget_advisory
    from pras_private.native_cash_requests b
    join pras_private.departments d on d.id=b.department_id
    left join pras_private.projects p on p.id=b.project_id
    cross join lateral (select pras_private.native_cash_actor_role(b) as name) r
    where (r.name is not null or (p_scope='history' and pras_private.native_cash_history_allowed(b))) and
      case p_scope
        when 'creator_drafts' then r.name='creator' and b.status='draft'
        when 'creator_sent' then r.name='creator' and b.status not in ('draft','returned','deleted')
        when 'creator_returned' then r.name='creator' and b.status='returned'
        when 'department' then r.name='manager' and b.project_id is null
        when 'project' then r.name='manager' and b.project_id is not null
        when 'cash' then r.name='treasury'
        when 'audit' then r.name='accounting' and b.status='accounting_audit'
        when 'initial' then r.name='finance'
        when 'posting' then r.name='accounting' and b.status='accounting_posting'
        when 'history' then b.status not in ('draft','deleted')
      end
    order by b.created_at desc,b.id limit 26 offset p_page*25
  ) q),'[]');
end;
$$;

create function pras_private.require_native_cash_detail(p_id uuid)
returns pras_private.native_cash_requests language plpgsql stable set search_path='' as $$
declare item pras_private.native_cash_requests%rowtype;
begin
  select * into item from pras_private.native_cash_requests where id=p_id;
  if not found or (pras_private.native_cash_actor_role(item) is null and not pras_private.native_cash_history_allowed(item)) then
    raise exception 'This native cash request is unavailable' using errcode='42501';
  end if;
  return item;
end;
$$;
revoke all on function pras_private.require_native_cash_detail(uuid) from public,anon,authenticated;

create function public.budget_v2_pras_native_cash_detail(p_id uuid)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare item pras_private.native_cash_requests:=pras_private.require_native_cash_detail(p_id);
begin
  return jsonb_build_object('company_id',item.company_id,'origin_department_id',item.origin_department_id::text,
    'department_id',item.department_id::text,'project_id',item.project_id::text,'title',item.title,
    'version',item.version,'paid_out',item.paid_at is not null,'status',item.status,
    'events',coalesce((select jsonb_agg(jsonb_build_object('status',e.status,'note',e.note,'at',e.recorded_at,'actor',m.display_name) order by e.version)
      from pras_private.native_cash_events e left join budget_v2.members m on m.user_id=e.actor_id where e.request_id=p_id),'[]'),
    'lines',coalesce((select jsonb_agg(jsonb_build_object(
      'line',l.line,'movement_on',l.movement_on,'beneficiary',l.beneficiary,'purpose',l.purpose,'amount_sar',l.amount_sar::text,
      'documents',coalesce((select jsonb_agg(jsonb_build_object('number',d.document_no,'filename',d.filename) order by d.document_no)
        from pras_private.native_cash_proofs d where d.request_id=p_id and d.revision=l.revision and d.line=l.line),'[]')) order by l.line)
      from pras_private.native_cash_content l where l.request_id=p_id and l.revision=item.content_version),'[]'));
end;
$$;

create function public.budget_v2_pras_native_cash_document(p_id uuid,p_line integer,p_document integer)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare item pras_private.native_cash_requests:=pras_private.require_native_cash_detail(p_id);
result jsonb;
begin
  if not pras_private.native_cash_proof_allowed(item) then
    raise exception 'This native cash document is unavailable' using errcode='42501';
  end if;
  select jsonb_build_object('filename',d.filename,'mime',d.mime,'base64',encode(d.content,'base64')) into result
  from pras_private.native_cash_proofs d where d.request_id=p_id and d.revision=item.content_version
    and d.line=p_line and d.document_no=p_document;
  if result is null then raise exception 'This native cash document is unavailable' using errcode='42501'; end if;
  return result;
end;
$$;

revoke all on function public.budget_v2_pras_save_native_cash(uuid,integer,uuid,bigint,bigint,bigint,text,jsonb,boolean),
  public.budget_v2_pras_decide_native_cash(uuid,integer,boolean,text),
  public.budget_v2_pras_delete_native_cash(uuid,integer),public.budget_v2_pras_native_cash_workspace(integer,text),
  public.budget_v2_pras_native_cash_detail(uuid),public.budget_v2_pras_native_cash_document(uuid,integer,integer)
  from public,anon,authenticated;
grant execute on function public.budget_v2_pras_save_native_cash(uuid,integer,uuid,bigint,bigint,bigint,text,jsonb,boolean),
  public.budget_v2_pras_decide_native_cash(uuid,integer,boolean,text),
  public.budget_v2_pras_delete_native_cash(uuid,integer),public.budget_v2_pras_native_cash_workspace(integer,text),
  public.budget_v2_pras_native_cash_detail(uuid),public.budget_v2_pras_native_cash_document(uuid,integer,integer)
  to authenticated;

create function public.budget_v2_pras_native_cash_tabs()
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  if not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then return '[]'; end if;
  return coalesce((select jsonb_agg(distinct q.tab) from (
    select case split_part(e.path,'/',4)
      when 'creator' then 'requests' when 'manager' then 'department' when 'project' then 'project'
      when 'treasury' then 'cash' when 'cash' then 'cash' when 'finance' then 'initial'
      when 'accounting' then 'accounting' when 'report' then 'reports' end as tab
    from pras_private.central_effective e where e.member=auth.uid() and e.portal='pras'
      and split_part(e.path,'/',5) in ('add','edit','review','approve','post','read')
    union all select 'reports' where pras_private.admin_state()='ready'
  ) q where q.tab is not null),'[]');
end;
$$;
revoke all on function public.budget_v2_pras_native_cash_tabs() from public,anon,authenticated;
grant execute on function public.budget_v2_pras_native_cash_tabs() to authenticated;
