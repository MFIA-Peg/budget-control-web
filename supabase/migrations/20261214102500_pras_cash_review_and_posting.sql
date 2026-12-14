-- Legacy batches at Accounting Posting were already charged to spent_sar.
-- Verify that no such batches exist before this transition changes the reservation model.
do $$ begin
  if exists(select 1 from pras_private.cash_batches where status='accounting_posting') then
    raise exception 'Reconcile existing cash postings before applying workflow migration';
  end if;
end $$;

alter table pras_private.cash_batches drop constraint cash_batches_status_check,
  add constraint cash_batches_status_check check
    (status in ('manager','treasury','accounting_audit','finance','accounting_posting','posted','returned'));

CREATE OR REPLACE FUNCTION pras_private.cash_batch_role(p_batch pras_private.cash_batches)
 RETURNS text
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  select case
    when not public.budget_v2_pras_access() or not pras_private.review_mfa_ok() then null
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

CREATE OR REPLACE FUNCTION public.budget_v2_pras_submit_cash_batch(p_id uuid, p_center uuid, p_project bigint, p_title text, p_lines jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  center pras_private.cost_centers%rowtype;
  managers uuid[];
  line record;
  attachment record;
  total numeric:=0;
  batch_title text:=nullif(btrim(p_title),'');
begin
  select * into center from pras_private.cost_centers where id=p_center and department_id is not null;
  if not found then raise exception 'Choose a company cost center' using errcode='22023'; end if;
  perform pras_private.require_requester();
  if not pras_private.requester_center(center.id)
    or not pras_private.functional_center_allowed(center.id,p_project,'create','new') then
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
  if p_project is null then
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
  insert into pras_private.cash_batches(id,company_id,center_id,project_id,created_by,manager_id,title,status,total_sar)
    values(p_id,center.company_id,center.id,p_project,auth.uid(),managers[1],batch_title,'manager',total);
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
    values(p_id,1,auth.uid(),'manager');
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
      select b.id,b.title,b.status,b.total_sar::text,b.version,b.note,b.created_at,
        pras_private.cash_batch_role(b) as role,cc.name as center,p.name as project
      from pras_private.cash_batches b join pras_private.cost_centers cc on cc.id=b.center_id
      left join budget_v2.projects p on p.id=b.project_id
      where pras_private.cash_batch_role(b) is not null
        and (p_scope is null or p_scope=case pras_private.cash_batch_role(b)
          when 'creator' then 'requests'
          when 'treasury' then 'cash'
          when 'manager' then case when b.project_id is null then 'department' else 'project' end
          when 'finance' then 'initial'
          when 'accounting' then case when b.status='accounting_audit' then 'audit' else 'posting' end
        end)
      order by b.created_at desc,b.id limit 26 offset 25*p_page
    ) q),'[]'::jsonb));
end;
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_decide_cash_batch(p_id uuid, p_version integer, p_approved boolean, p_note text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  item pras_private.cash_batches%rowtype;
  actor_role text;
  next_status text;
  decision_note text:=nullif(btrim(p_note),'');
  budget record;
begin
  select * into item from pras_private.cash_batches where id=p_id for update;
  if not found then raise exception 'Cash batch unavailable' using errcode='42501'; end if;
  actor_role:=pras_private.cash_batch_role(item);
  if actor_role is null or actor_role='creator' or not pras_private.recent_review_totp()
    or item.status not in ('manager','treasury','accounting_audit','finance','accounting_posting') then
    raise exception 'Verified approval access is required at this stage' using errcode='42501';
  end if;
  if item.version is distinct from p_version then
    raise exception 'The cash batch changed. Refresh the queue.' using errcode='P0001';
  end if;
  if p_approved is null or length(decision_note)>1000 or (not p_approved and decision_note is null) then
    raise exception 'Enter a return reason of at most 1,000 characters' using errcode='22023';
  end if;
  if item.status='accounting_posting' and p_approved and decision_note is null then
    raise exception 'Enter the accounting posting reference' using errcode='22023';
  end if;
  next_status:=case when not p_approved then 'returned' when item.status='manager' then 'treasury'
    when item.status='treasury' then 'accounting_audit' when item.status='accounting_audit' then 'finance'
    when item.status='finance' then 'accounting_posting' else 'posted' end;
  if next_status='accounting_posting' then
    perform pras_private.require_approval_amount(item.company_id,auth.uid(),item.total_sar);
    for budget in select date_trunc('month',l.movement_on::timestamp)::date as period,sum(l.amount_sar) as amount
      from pras_private.cash_batch_movements l where l.batch_id=p_id group by 1 order by 1
    loop
      perform pras_private.require_open_fiscal_date(item.company_id,budget.period);
      update pras_private.payment_monthly_limits b set reserved_sar=b.reserved_sar+budget.amount
        where b.cost_center_id=item.center_id and b.period=budget.period
          and b.spent_sar+b.reserved_sar+budget.amount<=b.limit_sar;
      if not found then
        raise exception 'Insufficient approved payment budget for %',budget.period using errcode='22023';
      end if;
    end loop;
  end if;
  if item.status='accounting_posting' then
    for budget in select date_trunc('month',l.movement_on::timestamp)::date as period,sum(l.amount_sar) as amount
      from pras_private.cash_batch_movements l where l.batch_id=p_id group by 1 order by 1
    loop
      if p_approved then perform pras_private.require_open_fiscal_date(item.company_id,budget.period); end if;
      update pras_private.payment_monthly_limits b set reserved_sar=b.reserved_sar-budget.amount,
        spent_sar=b.spent_sar+case when p_approved then budget.amount else 0 end
        where b.cost_center_id=item.center_id and b.period=budget.period and b.reserved_sar>=budget.amount;
      if not found then raise exception 'The approved cash batch reservation could not be reconciled' using errcode='P0001'; end if;
    end loop;
  end if;
  update pras_private.cash_batches set status=next_status,version=version+1,note=decision_note where id=p_id;
  insert into pras_private.cash_batch_events(batch_id,version,actor,status,note)
    values(p_id,item.version+1,auth.uid(),next_status,decision_note);
end;
$function$;
