begin;

create table budget_v2.pricing_project_managers (
  user_id uuid not null references budget_v2.members(user_id) on delete cascade,
  project_id bigint not null references budget_v2.projects(id) on delete cascade,
  assigned_at timestamptz not null default now(),
  primary key (user_id, project_id)
);
alter table budget_v2.pricing_project_managers enable row level security;
revoke all on budget_v2.pricing_project_managers from public, anon, authenticated;

create function budget_v2.pricing_project_manager_eligible(p_user_id uuid)
returns boolean language sql stable set search_path = '' as $$
  select exists (
    select 1 from budget_v2.members m
    where m.user_id = p_user_id and m.active and not (m.system_admin or m.finance_admin)
  ) and not exists (
    select 1 from budget_v2.pricing_members p where p.user_id = p_user_id and p.active
  )
$$;
revoke all on function budget_v2.pricing_project_manager_eligible(uuid) from public, anon, authenticated;

create function public.budget_v2_pricing_project_manager_access()
returns boolean language sql stable security definer set search_path = '' as $$
  select budget_v2.pricing_project_manager_eligible(auth.uid())
     and exists (select 1 from budget_v2.pricing_project_managers where user_id = auth.uid())
$$;

create function public.budget_v2_pricing_project_manager_permissions(
  p_user_id uuid default null, p_project_id bigint default null, p_grant boolean default null
)
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  if not exists (
    select 1 from budget_v2.members
    where user_id = auth.uid() and active and system_admin
  ) then raise exception 'System Administrator access required' using errcode = '42501'; end if;

  if p_grant is true then
    if not budget_v2.pricing_project_manager_eligible(p_user_id) then
      raise exception 'Use an active account without standard Supplier Pricing or administrator access';
    end if;
    insert into budget_v2.pricing_project_managers(user_id, project_id)
    values (p_user_id, p_project_id) on conflict do nothing;
  elsif p_grant is false then
    delete from budget_v2.pricing_project_managers where user_id = p_user_id and project_id = p_project_id;
  end if;

  return jsonb_build_object(
    'members', (select coalesce(jsonb_agg(jsonb_build_object('id',m.user_id,'name',m.display_name) order by m.display_name),'[]')
      from budget_v2.members m where budget_v2.pricing_project_manager_eligible(m.user_id)),
    'projects', (select coalesce(jsonb_agg(jsonb_build_object('id',p.id,'name',p.name) order by p.name),'[]')
      from budget_v2.projects p),
    'assignments', (select coalesce(jsonb_agg(jsonb_build_object(
      'user_id',a.user_id,'project_id',a.project_id,'member',m.display_name,'project',p.name,
      'eligible',budget_v2.pricing_project_manager_eligible(a.user_id)) order by m.display_name,p.name),'[]')
      from budget_v2.pricing_project_managers a
      join budget_v2.members m on m.user_id=a.user_id join budget_v2.projects p on p.id=a.project_id)
  );
end
$$;

create function public.budget_v2_pricing_project_manager_comparisons()
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'id',c.id,'number',c.comparison_no,'date',c.comparison_date,'project',p.name
  ) order by c.comparison_date desc,c.id desc),'[]')
  from budget_v2.pricing_project_managers a
  join budget_v2.pricing_comparisons c on c.project_id=a.project_id
  join budget_v2.projects p on p.id=c.project_id
  where a.user_id=auth.uid() and budget_v2.pricing_project_manager_eligible(auth.uid())
    and c.status in ('submitted','pending_approval')
$$;

create function public.budget_v2_pricing_project_manager_report(p_comparison_id bigint)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare report jsonb;
begin
  with target as (
    select c.id,c.comparison_no,c.comparison_date
    from budget_v2.pricing_comparisons c
    join budget_v2.pricing_project_managers a on a.project_id=c.project_id
    where c.id=p_comparison_id and a.user_id=auth.uid()
      and budget_v2.pricing_project_manager_eligible(auth.uid())
      and c.status in ('submitted','pending_approval')
  ), aliases as (
    select s.id,s.supplier_name_snapshot,
           row_number() over (order by md5(t.id::text || ':' || auth.uid()::text || ':' || s.id::text)) as ordinal
    from target t join budget_v2.pricing_comparison_suppliers s on s.comparison_id=t.id
  )
  select jsonb_build_object(
    'number',t.comparison_no,'date',t.comparison_date,
    'suppliers',(select coalesce(jsonb_agg('Supplier ' || a.ordinal order by a.ordinal),'[]') from aliases a),
    'items',(select coalesce(jsonb_agg(jsonb_build_object(
      'line',i.line_no,'item_code',i.item_code,
      'description',case when exists (
        select 1 from aliases a
        where nullif(btrim(a.supplier_name_snapshot),'') is not null
          and strpos(lower(i.description),lower(btrim(a.supplier_name_snapshot))) > 0
      ) then 'Description withheld for blind review' else i.description end,
      'quantity',i.quantity,'unit',i.unit,
      'offers',(select coalesce(jsonb_agg(jsonb_build_object(
        'supplier',a.ordinal,'unit_price',o.net_unit_price_sar,
        'line_total',round(o.net_unit_price_sar*i.quantity,2)
      ) order by a.ordinal),'[]')
      from aliases a join budget_v2.pricing_offers o on o.comparison_supplier_id=a.id
      where o.comparison_id=t.id and o.item_id=i.id)
    ) order by i.line_no),'[]')
    from budget_v2.pricing_items i where i.comparison_id=t.id)
  ) into report from target t;
  if report is null then raise exception 'Comparison is unavailable for this project' using errcode='42501'; end if;
  return report;
end
$$;

revoke all on function public.budget_v2_pricing_project_manager_access() from public, anon;
revoke all on function public.budget_v2_pricing_project_manager_permissions(uuid,bigint,boolean) from public, anon;
revoke all on function public.budget_v2_pricing_project_manager_comparisons() from public, anon;
revoke all on function public.budget_v2_pricing_project_manager_report(bigint) from public, anon;
grant execute on function public.budget_v2_pricing_project_manager_access() to authenticated;
grant execute on function public.budget_v2_pricing_project_manager_permissions(uuid,bigint,boolean) to authenticated;
grant execute on function public.budget_v2_pricing_project_manager_comparisons() to authenticated;
grant execute on function public.budget_v2_pricing_project_manager_report(bigint) to authenticated;
notify pgrst, 'reload schema';
commit;
