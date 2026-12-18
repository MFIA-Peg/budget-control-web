-- Capability definitions only. No existing selection or portal grant is changed.
alter function pras_private.central_catalog() rename to central_catalog_v1;
create function pras_private.central_catalog() returns jsonb
language sql immutable set search_path='' as $$
 select jsonb_set(jsonb_set(jsonb_set(jsonb_set(pras_private.central_catalog_v1(),
   '{catalog,pras,roles,report}', '["عرض التقارير","read","export"]'),
   '{catalog,budget,roles,report}', '["عرض التقارير","read","export"]'),
   '{catalog,pricing,roles,report}', '["عرض التقارير","read","export"]'),
   '{labels,read}', '"قراءة"')
$$;
revoke all on function pras_private.central_catalog() from public,anon,authenticated;
-- The view has an OID dependency on the original catalog. Rebind it explicitly.
create or replace view pras_private.central_paths as
 with leaves as (
   select array[c.company_id::text,c.department_id,p.key,r.key,a.value] parts
   from pras_private.central_centers c
   cross join jsonb_each(pras_private.central_catalog()->'catalog') p
   cross join lateral jsonb_each(p.value->'roles') r
   cross join lateral jsonb_array_elements_text(r.value - 0) a
 )
 select distinct array_to_string(parts[1:i],'/') path,i depth
 from leaves cross join generate_series(1,5) i;

create schema central_read;
revoke all on schema central_read from public,anon,authenticated;
create function central_read.managed() returns boolean language sql stable set search_path='' as $$
 select exists(select from pras_private.central_managed where member=auth.uid())
$$;

-- Both leaves must be active on the very same company/department branch.
create function central_read.allowed(c uuid,d bigint,portal_name text,download boolean)
returns boolean language sql stable set search_path='' as $$
 select (not download and not central_read.managed()) or (
   select count(*)=case when download then 2 else 1 end
   from pras_private.central_effective e
   where e.member=auth.uid() and e.company_id=c and e.department_id=d::text and e.portal=portal_name
     and split_part(e.path,'/',4)='report'
     and (split_part(e.path,'/',5)='read' or (download and split_part(e.path,'/',5)='export'))
 )
$$;

-- Resolve through maintained shared IDs. Department numbers alone are not tenant keys.
create function central_read.shared_scope(p bigint,ds bigint[],portal_name text,download boolean)
returns boolean language sql stable set search_path='' as $$
 select case when not download and not central_read.managed() then true
 when p is null or coalesce(cardinality(ds),0)=0 or array_position(ds,null) is not null then false
 else (
   select count(distinct cc.company_id)=1 and count(distinct d.shared_id)=(select count(distinct x) from unnest(ds) x)
    and bool_and(central_read.allowed(cc.company_id,cc.department_id,portal_name,download)
      and case when portal_name='budget' then budget_v2.can_access_budget_department(d.shared_id,'view')
        and (not download or budget_v2.can_access_budget_department(d.shared_id,'export'))
      else budget_v2.can_access_pricing_department(d.shared_id,'read')
        and (not download or budget_v2.can_access_pricing_department(d.shared_id,'export')) end)
   from pras_private.projects pr join pras_private.project_cost_centers pc on pc.project_id=pr.id and pc.active
   join pras_private.cost_centers cc on cc.id=pc.cost_center_id
   join pras_private.departments d on d.id=cc.department_id
   where pr.shared_id=p and d.shared_id=any(ds)
 ) end
$$;
create function central_read.budget_ok(source_id bigint,ds bigint[],download boolean)
returns boolean language sql stable set search_path='' as $$
 select central_read.shared_scope((select project_id from budget_v2.orders where id=source_id),
   project_budget_live.effective(ds,source_id),'budget',download)
$$;
create function central_read.pricing_ok(cid bigint,download boolean)
returns boolean language sql stable set search_path='' as $$
 select (not download and not central_read.managed()) or exists(
   select from budget_v2.pricing_comparisons c where c.id=cid and
     central_read.shared_scope(c.project_id,array[c.department_id] ||
       array(select distinct target_department_id from budget_v2.pricing_items
         where comparison_id=c.id and target_department_id is not null),'pricing',download)
     and (c.target_order_id is null or exists(select from budget_v2.orders o
       where o.id=c.target_order_id and o.project_id=c.project_id and
       central_read.shared_scope(c.project_id,array[c.department_id] || project_budget_live.shared_depts(o.id),'pricing',download)))
 )
$$;
create function central_read.draft_ok(did uuid,download boolean)
returns boolean language sql stable set search_path='' as $$
 select (not download and not central_read.managed()) or exists(
   select from pras_private.payment_drafts d join pras_private.cost_centers cc on cc.id=d.cost_center_id
   where d.id=did and d.deleted_at is null and central_read.allowed(cc.company_id,cc.department_id,'pras',download)
 )
$$;

-- No reliable department on a company-wide statement: require every center.
create function central_read.whole_company(c uuid) returns boolean
language sql stable set search_path='' as $$
 select not central_read.managed() or coalesce((
   select bool_and(central_read.allowed(cc.company_id,cc.department_id,'pras',false))
   from pras_private.cost_centers cc where cc.company_id=c
 ),false)
$$;
create view central_read.cash_batches with (security_barrier=true) as
 select b.* from pras_private.cash_batches b
 where not central_read.managed() or exists(select from pras_private.cost_centers cc
   where cc.id=b.center_id and central_read.allowed(cc.company_id,cc.department_id,'pras',false));
create view central_read.cost_centers with (security_barrier=true) as
 select cc.* from pras_private.cost_centers cc
 where central_read.allowed(cc.company_id,cc.department_id,'pras',false);
create view central_read.companies with (security_barrier=true) as
 select c.* from pras_private.companies c where not central_read.managed()
   or exists(select from central_read.cost_centers cc where cc.company_id=c.id);

-- Restrict input sets before counting, aggregating or paging. Keep original policies.
create view central_read.payment_drafts with (security_barrier=true) as
 select d.* from pras_private.payment_drafts d where central_read.draft_ok(d.id,false);
create view central_read.payment_request_submissions with (security_barrier=true) as
 select s.* from pras_private.payment_request_submissions s where central_read.draft_ok(s.draft_id,false);
create view central_read.pricing_comparisons with (security_barrier=true) as
 select c.* from budget_v2.pricing_comparisons c where central_read.pricing_ok(c.id,false);
create view central_read.pricing_items with (security_barrier=true) as
 select i.* from budget_v2.pricing_items i where central_read.pricing_ok(i.comparison_id,false);
create view central_read.budgets with (security_barrier=true) as
 select b.* from project_budget_live.budgets b where central_read.budget_ok(b.source_order_id,b.department_ids,false);
-- Historical imports have no trustworthy project-to-company binding.
create view central_read.pricing_historical_purchases with (security_barrier=true) as
 select h.* from budget_v2.pricing_historical_purchases h where not central_read.managed();

-- Preserve composite row types for the workflow helpers that accept a table row.
do $types$
declare r record;
begin
 for r in select * from (values
   ('pras_private','payment_drafts'),('pras_private','payment_request_submissions'),
   ('pras_private','companies'),('pras_private','cost_centers'),('pras_private','cash_batches'),
   ('budget_v2','pricing_comparisons'),('budget_v2','pricing_items'),
   ('budget_v2','pricing_historical_purchases'),('project_budget_live','budgets')
 ) as t(ns,rel) loop
   execute format('create function central_read.%I() returns setof %I.%I language sql stable
     set search_path='''' as %L',r.rel,r.ns,r.rel,'select * from central_read.'||quote_ident(r.rel));
 end loop;
end
$types$;

-- Reuse installed application definitions, including all existing access checks.
-- Only read-only portal routines, never the action/approval RPCs.
do $patch$
declare r record; src text; revised text;
begin
 for r in
   select p.oid,p.proname from pg_proc p join pg_namespace n on n.oid=p.pronamespace
   where p.prokind='f' and p.proowner=(select proowner from pg_proc where oid='public.budget_v2_pras_payment_report_by(uuid,text,date,date,integer,text,text)'::regprocedure) and (
     (n.nspname='public' and p.prosecdef and p.provolatile='s' and
      (p.proname like 'budget_v2_pras_%' or p.proname like 'budget_v2_pricing_%'
       or p.proname in ('project_budget_list','project_budget_on_behalf_history','project_budget_catalog',
                         'budget_v2_can_access_pricing_file','budget_v2_shared_item_supplier_history')))
     or (n.nspname='public' and p.proname in ('budget_v2_pricing_historical_reports','budget_v2_pricing_historical_rows'))
     or (n.nspname='budget_v2' and p.proname='pricing_historical_report_source')
     or (n.nspname='pras_private' and p.proname='require_payment_provenance_access')
   )
 loop
   src:=pg_get_functiondef(r.oid);
   revised:=regexp_replace(src,
     '\m(from|join)([[:space:]]+)(pras_private|budget_v2|project_budget_live)\.(cash_batches|payment_drafts|payment_request_submissions|pricing_comparisons|pricing_items|pricing_historical_purchases|budgets)\M',
     '\1\2central_read.\4()','gi');
   if r.proname like 'budget_v2_pras_%' then
     revised:=regexp_replace(revised,'\m(from|join)([[:space:]]+)pras_private\.(companies|cost_centers)\M','\1\2central_read.\3()','gi');
   end if;
   if r.proname='budget_v2_pricing_history' then
     revised:=replace(revised,'group by s.id,s.name','where not central_read.managed() or c.id is not null group by s.id,s.name');
   elsif r.proname in ('budget_v2_pras_treasury_statement','budget_v2_pras_treasury_receipts','budget_v2_pras_transfers') then
     revised:=regexp_replace(revised,'\mbegin\M',
       'begin if not central_read.whole_company(p_company) then raise exception ''Company scope required'' using errcode=''42501''; end if;','i');
   elsif r.proname='project_budget_catalog' then
     revised:=replace(revised,'WHERE nullif(btrim(o.order_number)',
       'WHERE central_read.budget_ok(o.id,array[]::bigint[],false) AND nullif(btrim(o.order_number)');
   elsif r.proname='budget_v2_pricing_issuer_full_print' then
     revised:=replace(revised,'where c0.id=r.comparison_id;',
       'where c0.id=r.comparison_id and (not central_read.managed() or central_read.pricing_ok(c0.id,true));');
   elsif r.proname='require_payment_provenance_access' then
     revised:=replace(revised,'if not pras_private.review_mfa_ok()',
       'if not central_read.draft_ok(p_draft,false) or not pras_private.review_mfa_ok()');
   elsif r.proname in ('budget_v2_pras_payment_documents','budget_v2_pras_read_payment_document') then
     revised:=regexp_replace(revised,'\mbegin\M',
       'begin if not central_read.draft_ok(p_draft,false) then raise exception ''Document unavailable'' using errcode=''42501''; end if;','i');
   end if;
   if src<>revised then execute revised; end if;
 end loop;
 -- Fail installation on drift rather than leave a primary report unfiltered.
 if exists (
   select from (values
     ('budget_v2_pras_payment_report','central_read.payment_drafts'),
     ('budget_v2_pras_payment_report_by','central_read.payment_drafts'),
     ('budget_v2_pras_payment_report_history','central_read.payment_request_submissions'),
     ('project_budget_list','central_read.budgets'),
     ('project_budget_on_behalf_history','central_read.budgets'),
     ('budget_v2_pricing_workspace_list','central_read.pricing_comparisons'),
     ('budget_v2_pricing_my_comparisons','central_read.pricing_comparisons'),
     ('budget_v2_pricing_get_report','central_read.pricing_comparisons'),
     ('budget_v2_pricing_report_details','central_read.pricing_comparisons'),
     ('budget_v2_pricing_issuer_full_print','central_read.pricing_ok(c0.id,true)')
   ) required(name,fragment)
   where not exists(select from pg_proc p where p.pronamespace='public'::regnamespace
     and p.proname=required.name and strpos(p.prosrc,required.fragment)>0)
 ) then raise exception 'Unexpected report definition; review scope filters'; end if;
end
$patch$;

-- A separate export interface requires explicit read AND export capabilities.
-- Reuse the existing report RPCs (including ownership, membership and MFA).
create function public.budget_v2_scoped_export(p_portal text,p_company uuid default null,
 p_page integer default 0,p_after uuid default null,p_view text default 'outstanding')
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare data jsonb; filtered jsonb; cursor_id text;
begin
 if not central_read.managed() or p_page is null or p_page not between 0 and 100000 then
   raise exception 'Export unavailable' using errcode='42501';
 end if;
 if p_portal='pras' then
   data:=public.budget_v2_pras_payment_report_by(p_company,p_view,null,null,p_page,'all','');
   select jsonb_agg(x order by n) into filtered
     from jsonb_array_elements(data) with ordinality r(x,n)
     where n<=25 and central_read.draft_ok((x->>'id')::uuid,true);
   if jsonb_array_length(data)>25 then cursor_id:=(p_page+1)::text; end if;
 elsif p_portal='budget' then
   perform project_budget_live.require_member();
   select jsonb_build_object('records',coalesce(jsonb_agg(project_budget_live.pack(b) order by b.id),'[]'::jsonb))
   into data from (
     select * from project_budget_live.budgets t
     where t.stage<>'archived' and (p_after is null or t.id>p_after)
       and central_read.budget_ok(t.source_order_id,t.department_ids,true)
     order by t.id limit 50
   ) b;
   filtered:=data->'records';
   if jsonb_array_length(filtered)=50 then cursor_id:=filtered->49->>'id'; end if;
 elsif p_portal='pricing' then
   data:=public.budget_v2_pricing_my_comparisons();
   select jsonb_agg(x order by n) into filtered from jsonb_array_elements(data) with ordinality r(x,n)
    where central_read.pricing_ok((x->>'id')::bigint,true);
 else
   raise exception 'Unknown export' using errcode='22023';
 end if;
 return jsonb_build_object('records',coalesce(filtered,'[]'::jsonb),'next',cursor_id);
end;
$$;
revoke all on all functions in schema central_read from public,anon,authenticated;
revoke all on all tables in schema central_read from public,anon,authenticated;
revoke all on function public.budget_v2_scoped_export(text,uuid,integer,uuid,text) from public,anon,authenticated;
grant execute on function public.budget_v2_scoped_export(text,uuid,integer,uuid,text) to authenticated;
