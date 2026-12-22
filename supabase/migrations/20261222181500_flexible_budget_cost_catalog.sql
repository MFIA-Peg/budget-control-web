-- Cost categories remain stable identities; company template changes affect new use only.
create table project_budget_live.cost_category_catalog (
 company_id uuid not null references pras_private.companies(id) on delete restrict,
 category_key text not null,
 label text not null check(length(btrim(label)) between 1 and 100),
 basis text not null check(basis in ('builtin','amount','quantity')),
 enabled boolean not null default true,
 sort_rank integer not null check(sort_rank between 1 and 10000),
 updated_by uuid not null,
 updated_at timestamptz not null default clock_timestamp(),
 primary key(company_id,category_key),
 check((basis='builtin' and category_key in ('materials','labor','equipment','services','contract','assets','supplies','administrative'))
   or (basis in ('amount','quantity') and category_key ~ ('^custom_'||basis||'_[0-9a-f]{32}$')))
);
create unique index budget_custom_cost_identifier on project_budget_live.cost_category_catalog(category_key) where basis<>'builtin';
create unique index budget_cost_label_per_company on project_budget_live.cost_category_catalog(company_id,lower(btrim(label)));
alter table project_budget_live.cost_category_catalog enable row level security;
revoke all on project_budget_live.cost_category_catalog from public,anon,authenticated;

create function project_budget_live.default_cost_categories()
returns table(category_key text,label text,rank integer) language sql immutable set search_path='' as $$
 values ('materials','Materials Used',1),('labor','Direct Labor',2),('equipment','Rented Machinery & Equipment',3),
 ('services','Logistics & Other Services',4),('contract','Subcontractors',5),('assets','Project Assets',6),
 ('supplies','Tools, Safety & Consumables',7),('administrative','Administrative & General Costs',8)
$$;
revoke all on function project_budget_live.default_cost_categories() from public,anon,authenticated;

create function project_budget_live.company_cost_categories(p_company uuid) returns jsonb
language sql stable set search_path='' as $$
 select coalesce(jsonb_agg(to_jsonb(q) order by q.rank,q.label,q.category_key),'[]'::jsonb) from (
  select p_company company_id,d.category_key,coalesce(c.label,d.label) label,'builtin'::text basis,coalesce(c.enabled,true) enabled,coalesce(c.sort_rank,d.rank) rank
  from project_budget_live.default_cost_categories() d left join project_budget_live.cost_category_catalog c
   on c.company_id=p_company and c.category_key=d.category_key
  union all
  select c.company_id,c.category_key,c.label,c.basis,c.enabled,c.sort_rank from project_budget_live.cost_category_catalog c
   where c.company_id=p_company and c.basis<>'builtin'
 ) q
$$;
revoke all on function project_budget_live.company_cost_categories(uuid) from public,anon,authenticated;

-- Management is specifically a Budget Finance role, not a PRAS-only Finance role.
create function project_budget_live.can_manage_cost_categories(p_company uuid) returns boolean
language sql stable set search_path='' as $$
 select coalesce(workspace_org_private.shared_data_finance(p_company)
   and project_budget_live.workflow_role_allowed(p_company,project_budget_live.workflow_company_department(p_company,'finance'),'approver','approve'),false)
$$;
revoke all on function project_budget_live.can_manage_cost_categories(uuid) from public,anon,authenticated;

create function project_budget_live.cost_category_directory() returns jsonb
language sql stable set search_path='' as $$
 select coalesce(jsonb_agg(jsonb_build_object('company_id',c.id,'name',c.name,'can_manage',project_budget_live.can_manage_cost_categories(c.id),
 'categories',project_budget_live.company_cost_categories(c.id)) order by c.name,c.id),'[]'::jsonb)
 from pras_private.companies c
 where project_budget_live.can_manage_cost_categories(c.id)
 or exists(select from pras_private.central_effective e join pras_private.departments d on d.id::text=e.department_id
            join workspace_org_private.company_departments s on s.company_id=e.company_id and s.shared_department_id=d.shared_id
            where e.member=auth.uid() and e.company_id=c.id and e.portal='budget')
$$;
revoke all on function project_budget_live.cost_category_directory() from public,anon,authenticated;
-- Include the small configuration in the existing catalog RPC: no new startup request.
do $$
declare definition text:=pg_get_functiondef('workspace_operations_impl.project_budget_catalog()'::regprocedure);
begin
 if position('RETURN' in upper(definition))=0 or position('return jsonb_build_object(' in definition)=0 then
  raise exception 'Budget catalog shape changed; review flexible category migration';
 end if;
 definition:=replace(definition,'return jsonb_build_object(', 'return jsonb_build_object(''cost_category_directory'',project_budget_live.cost_category_directory(),');
 execute definition;
end $$;

create function public.project_budget_manage_cost_category(p_company uuid,p_action text,p_key text default null,p_label text default null,p_basis text default null,p_enabled boolean default null)
returns jsonb language plpgsql security definer set search_path='' as $$
declare chosen record; neighbor record; k text; trimmed text:=btrim(p_label); current_categories jsonb;
begin
 perform project_budget_live.workflow_actor_session();
 if not project_budget_live.can_manage_cost_categories(p_company) then raise exception 'Finance Manager permission required' using errcode='42501'; end if;
 perform pg_advisory_xact_lock(pg_catalog.hashtextextended('budget-cost-category:'||p_company::text,0));
 current_categories:=project_budget_live.company_cost_categories(p_company);
 if p_action in ('add','rename') then
  if (p_action='add' and (p_basis not in ('amount','quantity') or p_basis is null)) or trimmed is null or length(trimmed) not between 1 and 100 or trimmed ~ '[[:cntrl:]]' then
    raise exception 'Enter a category name and select the calculation method' using errcode='22023';
  end if;
  if exists(select from project_budget_live.default_cost_categories() d where lower(d.label)=lower(trimmed) and (p_action='add' or d.category_key is distinct from p_key))
   or exists(select from jsonb_to_recordset(current_categories) as q(category_key text,label text) where lower(q.label)=lower(trimmed) and (p_action='add' or q.category_key is distinct from p_key))
   or lower(trimmed) in ('billing & collections','administrative costs','financing costs','contingency reserve','total direct costs','total project costs','unbudgeted costs') then
     raise exception 'Choose a distinct cost category name' using errcode='23505';
  end if;
 end if;
 if p_action='add' then
  if (select count(*) from project_budget_live.cost_category_catalog where company_id=p_company and basis<>'builtin')>=100 then
   raise exception 'This company already has 100 custom cost categories' using errcode='22023';
  end if;
  k:='custom_'||p_basis||'_'||replace(gen_random_uuid()::text,'-','');
  insert into project_budget_live.cost_category_catalog(company_id,category_key,label,basis,sort_rank,updated_by)
   values(p_company,k,trimmed,p_basis,(select coalesce(max(q.rank),8)+1 from jsonb_to_recordset(current_categories) as q(rank integer)),auth.uid());
 elsif p_action='set_enabled' and p_enabled is not null then
  select * into chosen from jsonb_to_recordset(current_categories) q(category_key text,label text,basis text,enabled boolean,rank integer) where q.category_key=p_key;
  if found then
   insert into project_budget_live.cost_category_catalog(company_id,category_key,label,basis,enabled,sort_rank,updated_by)
    values(p_company,p_key,chosen.label,chosen.basis,p_enabled,chosen.rank,auth.uid())
   on conflict(company_id,category_key) do update set enabled=excluded.enabled,updated_by=excluded.updated_by,updated_at=clock_timestamp();
  else raise exception 'Category not found in this company' using errcode='42501'; end if;
 elsif p_action='rename' then
  select * into chosen from jsonb_to_recordset(current_categories) q(category_key text,label text,basis text,enabled boolean,rank integer) where q.category_key=p_key;
  if not found then raise exception 'Category not found in this company' using errcode='42501'; end if;
  insert into project_budget_live.cost_category_catalog(company_id,category_key,label,basis,enabled,sort_rank,updated_by)
   values(p_company,p_key,trimmed,chosen.basis,chosen.enabled,chosen.rank,auth.uid())
  on conflict(company_id,category_key) do update set label=excluded.label,updated_by=excluded.updated_by,updated_at=clock_timestamp();
 elsif p_action in ('move_up','move_down') then
  select * into chosen from jsonb_to_recordset(current_categories) q(category_key text,label text,basis text,enabled boolean,rank integer) where q.category_key=p_key;
  if not found then raise exception 'Category not found in this company' using errcode='42501'; end if;
  select * into neighbor from jsonb_to_recordset(current_categories) q(category_key text,label text,basis text,enabled boolean,rank integer)
    where (p_action='move_up' and q.rank<chosen.rank) or (p_action='move_down' and q.rank>chosen.rank)
    order by case when p_action='move_up' then -q.rank else q.rank end limit 1;
  if found then
   insert into project_budget_live.cost_category_catalog(company_id,category_key,label,basis,enabled,sort_rank,updated_by)
    values(p_company,p_key,chosen.label,chosen.basis,chosen.enabled,neighbor.rank,auth.uid()),
          (p_company,neighbor.category_key,neighbor.label,neighbor.basis,neighbor.enabled,chosen.rank,auth.uid())
   on conflict(company_id,category_key) do update set sort_rank=excluded.sort_rank,updated_by=excluded.updated_by,updated_at=clock_timestamp();
  end if;
 else raise exception 'Unsupported category action' using errcode='22023'; end if;
 return project_budget_live.cost_category_directory();
end $$;
revoke all on function public.project_budget_manage_cost_category(uuid,text,text,text,text,boolean) from public,anon,authenticated;
grant execute on function public.project_budget_manage_cost_category(uuid,text,text,text,text,boolean) to authenticated;

-- The formula is encoded in a server-generated immutable key, never a client expression.
-- Preserve all built-in validation/calculation, including existing legacy rows.
do $$
declare definition text;
begin
 definition:=pg_get_functiondef('project_budget_live.amount(text,jsonb)'::regprocedure);
 if position('IF category=''administrative'' THEN' in definition)=0 or position('IF category IN (''materials'',''services'',''supplies'') THEN' in definition)=0 then raise exception 'Budget cost amount shape changed';end if;
 definition:=replace(definition,'IF category=''administrative'' THEN','IF category=''administrative'' OR category ~ ''^custom_amount_[0-9a-f]{32}$'' THEN');
 definition:=replace(definition,'IF category IN (''materials'',''services'',''supplies'') THEN','IF category IN (''materials'',''services'',''supplies'') OR category ~ ''^custom_quantity_[0-9a-f]{32}$'' THEN');
 execute definition;
 definition:=pg_get_functiondef('project_budget_live.validate_document(jsonb,bigint[])'::regprocedure);
 if position('cat NOT IN (''materials'',''labor'',''equipment'',''services'',''contract'',''assets'',''supplies'',''administrative'',''billing'')' in definition)=0 then raise exception 'Budget document shape changed';end if;
 definition:=replace(definition,'cat NOT IN (''materials'',''labor'',''equipment'',''services'',''contract'',''assets'',''supplies'',''administrative'',''billing'')','(cat NOT IN (''materials'',''labor'',''equipment'',''services'',''contract'',''assets'',''supplies'',''administrative'',''billing'') AND cat !~ ''^custom_(amount|quantity)_[0-9a-f]{32}$'')');
 execute definition;
 definition:=pg_get_functiondef('project_budget_live.patch_actuals_only(jsonb,jsonb)'::regprocedure);
 if position('x.key not in (''materials'',''labor'',''equipment'',''services'',''contract'',''assets'',''supplies'',''administrative'')' in definition)=0 then raise exception 'Actual cost patch shape changed';end if;
 definition:=replace(definition,'x.key not in (''materials'',''labor'',''equipment'',''services'',''contract'',''assets'',''supplies'',''administrative'')','(x.key not in (''materials'',''labor'',''equipment'',''services'',''contract'',''assets'',''supplies'',''administrative'') AND x.key !~ ''^custom_(amount|quantity)_[0-9a-f]{32}$'')');
 execute definition;
end $$;

-- Authoritative company/category check on every budget document write; checks old
-- selected/used keys so disabling a category never invalidates a saved budget.
create function project_budget_live.check_flexible_cost_categories() returns trigger
language plpgsql set search_path='' as $$
declare k text; active boolean; prior jsonb:='{}'::jsonb; selected jsonb:=new.document->'selectedCostCategories';
 prior_used boolean; known boolean;
begin
 if tg_op='UPDATE' then prior:=old.document; end if;
 if selected is not null and (
   jsonb_typeof(selected) is distinct from 'array' or jsonb_array_length(selected)>108
   or exists(select from jsonb_array_elements(selected) e where jsonb_typeof(e)<>'string')
   or (select count(*) from jsonb_array_elements_text(selected))<>(select count(distinct value) from jsonb_array_elements_text(selected))
 ) then raise exception 'Invalid budget cost category selection' using errcode='22023';end if;
 for k in
  select key from jsonb_each(coalesce(new.document->'data'->'plan','{}'::jsonb)) where key<>'billing'
  union select key from jsonb_each(coalesce(new.document->'data'->'actual','{}'::jsonb)) where key<>'billing'
  union select value from jsonb_array_elements_text(coalesce(selected,'[]'::jsonb))
 loop
  known:=k in (select d.category_key from project_budget_live.default_cost_categories() d);
  if known then
    active:=coalesce((select enabled from project_budget_live.cost_category_catalog where company_id=new.workflow_company_id and category_key=k),true);
  else
    select c.enabled into active from project_budget_live.cost_category_catalog c where c.company_id=new.workflow_company_id and c.category_key=k and c.basis<>'builtin';
    known:=found;
  end if;
  if not known then raise exception 'Cost category is unavailable in the budget company' using errcode='42501';end if;
  prior_used:=coalesce(prior->'selectedCostCategories' ? k,false)
    or coalesce(jsonb_array_length(prior->'data'->'plan'->k),0)>0
    or coalesce(jsonb_array_length(prior->'data'->'actual'->k),0)>0;
  if not active and not prior_used and (coalesce(selected ? k,false)
   or coalesce(jsonb_array_length(new.document->'data'->'plan'->k),0)>0
   or coalesce(jsonb_array_length(new.document->'data'->'actual'->k),0)>0) then
   raise exception 'Cost category is disabled for new use in this company' using errcode='22023';
  end if;
  if selected is not null and not selected ? k and coalesce(jsonb_array_length(new.document->'data'->'plan'->k),0)>0 then
   raise exception 'A populated estimate must remain selected in its budget' using errcode='22023';
  end if;
 end loop;
 return new;
end $$;
revoke all on function project_budget_live.check_flexible_cost_categories() from public,anon,authenticated;
create trigger budget_check_flexible_categories before insert or update of document on project_budget_live.budgets
for each row execute function project_budget_live.check_flexible_cost_categories();
