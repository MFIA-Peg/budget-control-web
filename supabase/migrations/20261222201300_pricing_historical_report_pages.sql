-- Exact historical-report totals; selected aggregate page only, indexed purchase detail cursor.
begin;
create index if not exists pricing_history_page_date_id_idx on budget_v2.pricing_historical_purchases(purchase_date desc,id desc);
create index if not exists pricing_history_page_dept_date_id_idx on budget_v2.pricing_historical_purchases(department_id,purchase_date desc,id desc);
CREATE FUNCTION workspace_operations_impl.pricing_history_page_source(p_filters jsonb,p_before_date date,p_before_id bigint,p_limit integer)
 RETURNS TABLE(id bigint, item_id bigint, item_code text, description text, unit text, supplier_key text, supplier_name text, supplier_snapshot text, purchase_date date, purchase_voucher_no text, quantity numeric, unit_price numeric, currency text, department_id bigint, department_name text, main_group_id bigint, main_group text, sub_group_id bigint, sub_group text, source_filename text, source_row integer)
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE
 actor uuid := auth.uid();
 is_admin boolean;
 managed boolean:=central_read.managed('pricing');
 dept bigint := nullif(p_filters->>'department_id','')::bigint;
 starts date := nullif(p_filters->>'from_date','')::date;
 ends date := nullif(p_filters->>'to_date','')::date;
 main_id bigint := nullif(p_filters->>'main_group_id','')::bigint;
 sub_id bigint := nullif(p_filters->>'sub_group_id','')::bigint;
 needle text := nullif(lower(btrim(p_filters->>'search')),'');
BEGIN
 IF actor IS NULL THEN RAISE EXCEPTION 'Authentication required'; END IF;
 SELECT EXISTS (
  SELECT 1 FROM budget_v2.members m WHERE m.user_id=actor AND m.active
    AND (m.finance_admin OR m.system_admin)
 ) INTO is_admin;
 IF NOT is_admin AND NOT workspace_org_private.finance_solo_any() AND NOT EXISTS (
  SELECT 1 FROM budget_v2.pricing_members pm WHERE pm.user_id=actor AND pm.active AND pm.can_read
 ) THEN RAISE EXCEPTION 'Supplier Pricing read permission required'; END IF;
 IF starts > ends THEN RAISE EXCEPTION 'The start date must be on or before the end date'; END IF;
 IF dept IS NOT NULL AND NOT is_admin AND NOT workspace_org_private.finance_solo_pricing_department(dept) AND NOT EXISTS (
  SELECT 1 FROM budget_v2.portal_department_permissions x
  WHERE x.user_id=actor AND x.portal_code='supplier_pricing' AND x.department_id=dept AND x.can_view
 ) THEN RAISE EXCEPTION 'Department access denied'; END IF;

 RETURN QUERY
 WITH solo_departments AS MATERIALIZED (
  select distinct d.shared_department_id
  from workspace_org_private.company_departments d
  where workspace_org_private.finance_solo_pricing_department(d.shared_department_id)
 )
 SELECT h.id,h.item_id,i.item_code,i.description,
        CASE WHEN norm.unit_key IN ('pc','pcs','piece','pieces','piece (pc)') THEN 'Piece'
             ELSE norm.unit_key END,
        CASE WHEN h.supplier_id IS NOT NULL THEN 'id:'||h.supplier_id::text
             ELSE 'name:'||norm.supplier_key END,
        coalesce(nullif(btrim(s.name),''),nullif(btrim(h.supplier_name_snapshot),''),'Unknown supplier'),
        h.supplier_name_snapshot,h.purchase_date,h.purchase_voucher_no,h.quantity,h.unit_price,
        upper(btrim(h.currency)),h.department_id,d.name,
        i.main_group_id,mg.name,i.sub_group_id,sg.name,h.source_filename,h.source_row
 FROM budget_v2.pricing_historical_purchases h
 JOIN budget_v2.pricing_item_master i ON i.id=h.item_id
 LEFT JOIN budget_v2.pricing_suppliers s ON s.id=h.supplier_id
 LEFT JOIN budget_v2.departments d ON d.id=h.department_id
 LEFT JOIN budget_v2.pricing_item_groups mg ON mg.id=i.main_group_id
 LEFT JOIN budget_v2.pricing_item_groups sg ON sg.id=i.sub_group_id
 CROSS JOIN LATERAL (
  SELECT nullif(lower(regexp_replace(btrim(h.unit),'[[:space:]]+',' ','g')),'') AS unit_key,
         coalesce(nullif(lower(regexp_replace(btrim(h.supplier_name_snapshot),'[[:space:]]+',' ','g')),''),'unknown') AS supplier_key
 ) norm
 WHERE (not managed OR EXISTS (select 1 from solo_departments sd where sd.shared_department_id=h.department_id))
 AND (is_admin OR EXISTS (select 1 from solo_departments sd where sd.shared_department_id=h.department_id) OR EXISTS (
   SELECT 1 FROM budget_v2.portal_department_permissions x
   WHERE x.user_id=actor AND x.portal_code='supplier_pricing' AND x.department_id=h.department_id AND x.can_view
 ))
 AND (dept IS NULL OR h.department_id=dept)
 AND (starts IS NULL OR h.purchase_date>=starts)
 AND (ends IS NULL OR h.purchase_date<=ends)
 AND (main_id IS NULL OR i.main_group_id=main_id)
 AND (sub_id IS NULL OR i.sub_group_id=sub_id)
 AND (needle IS NULL OR strpos(lower(i.description),needle)>0 OR strpos(lower(i.item_code),needle)>0
      OR strpos(lower(h.supplier_name_snapshot),needle)>0 OR strpos(lower(s.name),needle)>0)
 AND (p_before_date is null or (h.purchase_date,h.id)<(p_before_date,p_before_id))
 -- Aggregate callers pass a null limit; do not sort the complete history.
 ORDER BY case when p_limit is not null then h.purchase_date end DESC,
          case when p_limit is not null then h.id end DESC
 LIMIT p_limit;
END
$function$;
revoke all on function workspace_operations_impl.pricing_history_page_source(jsonb,date,bigint,integer) from public,anon,authenticated;
create function public.budget_v2_pricing_history_report_page(p_filters jsonb default '{}'::jsonb,p_report text default 'items',p_limit integer default 100,p_offset integer default 0,p_before_date date default null,p_before_id bigint default null,p_metrics boolean default false)
returns jsonb language plpgsql stable security definer set search_path='' as $report$
declare result jsonb; metrics jsonb; order_sql text; aggregate_sql text;
begin
 perform budget_v2.require_operations_identity();
 if auth.uid() is null then raise exception 'Authentication required' using errcode='42501'; end if;
 if p_report is null or p_report not in ('items','suppliers','groups','purchases','metrics')
   or p_limit is null or p_limit not between 1 and 500 or p_offset is null or p_offset<0
   or length(coalesce(p_filters->>'search',''))>150
   or (p_before_date is null)<>(p_before_id is null)
   or (p_before_id is not null and p_before_id<=0)
   or (p_report='purchases' and p_offset<>0)
   or (p_report<>'purchases' and p_before_id is not null) then raise exception 'Invalid historical page' using errcode='22023'; end if;
 if p_report='metrics' or (p_metrics and p_report='purchases') then
  select jsonb_build_object('rows',count(*),'items',count(distinct src.item_id),'suppliers',count(distinct src.supplier_key),'groups',count(distinct src.main_group_id))
  into metrics from workspace_operations_impl.pricing_history_page_source(p_filters,null,null,null) src;
 end if;
 if p_report='metrics' then return jsonb_build_object('rows','[]'::jsonb,'has_more',false,'metrics',metrics); end if;
 if p_report='purchases' then
  with selected as materialized (
   select src.id,src.item_id,src.item_code,src.description,
    nullif(btrim(h.unit),'') unit,coalesce(nullif(btrim(src.supplier_snapshot),''),src.supplier_name) supplier_name,
    src.purchase_date,src.purchase_voucher_no,src.quantity,src.unit_price,src.quantity*src.unit_price total_purchase_value,
    src.currency,src.department_id,src.department_name,src.main_group_id,src.main_group,src.sub_group_id,src.sub_group,src.source_filename,src.source_row
   from workspace_operations_impl.pricing_history_page_source(p_filters,p_before_date,p_before_id,p_limit+1) src
   join budget_v2.pricing_historical_purchases h on h.id=src.id
  ), display as materialized (select * from selected order by purchase_date desc,id desc limit p_limit)
  select jsonb_build_object('rows',coalesce((select jsonb_agg(to_jsonb(d) order by purchase_date desc,id desc) from display d),'[]'::jsonb),
    'has_more',(select count(*)>p_limit from selected),
    'next_cursor',(select jsonb_build_object('purchase_date',purchase_date,'id',id::text) from display order by purchase_date,id limit 1))
  into result;
 else
  -- Only the selected aggregate is evaluated; dynamic text comes solely from these static branches.
  if p_report='items' then
   aggregate_sql := $items$SELECT src.item_id,src.item_code,src.description,src.unit,src.main_group_id,src.main_group,src.sub_group_id,src.sub_group,
         src.currency,count(*) AS purchase_count,
         CASE WHEN src.unit IS NOT NULL THEN sum(src.quantity) END AS total_quantity,
         CASE WHEN src.unit IS NOT NULL THEN sum(src.quantity*src.unit_price)/nullif(sum(src.quantity),0) END AS average_unit_price,
         CASE WHEN src.unit IS NOT NULL THEN min(src.unit_price) END AS lowest_unit_price,
         sum(src.quantity*src.unit_price) AS total_purchase_value,
         min(src.purchase_date) AS first_purchase_date,max(src.purchase_date) AS latest_purchase_date
  FROM source src
  GROUP BY src.item_id,src.item_code,src.description,src.unit,src.main_group_id,src.main_group,src.sub_group_id,src.sub_group,src.currency$items$;
   order_sql := 'description,item_id,currency,unit';
  elsif p_report='suppliers' then
   aggregate_sql := $suppliers$SELECT a.*, a.total_purchase_value/nullif(sum(a.total_purchase_value) over(partition by a.currency),0) purchase_share FROM (SELECT src.supplier_key,min(src.supplier_name) AS supplier_name,src.currency,count(*) AS purchase_count,
         count(DISTINCT src.item_id) AS item_count,sum(src.quantity*src.unit_price) AS total_purchase_value,
         min(src.purchase_date) AS first_purchase_date,max(src.purchase_date) AS latest_purchase_date
  FROM source src GROUP BY src.supplier_key,src.currency) a$suppliers$;
   order_sql := 'currency,total_purchase_value desc,supplier_name,supplier_key';
  else
   aggregate_sql := $groups$SELECT src.main_group_id,src.main_group,src.sub_group_id,src.sub_group,src.currency,count(*) AS purchase_count,
         count(DISTINCT src.item_id) AS item_count,sum(src.quantity*src.unit_price) AS total_purchase_value
  FROM source src GROUP BY src.main_group_id,src.main_group,src.sub_group_id,src.sub_group,src.currency$groups$;
   order_sql := 'main_group,sub_group,currency,main_group_id,sub_group_id';
  end if;
  execute 'with source as materialized (select * from workspace_operations_impl.pricing_history_page_source($1,null,null,null)), selected as materialized (select * from ('||aggregate_sql||') a order by '||order_sql||' offset $2 limit $3+1), display as (select * from selected order by '||order_sql||' limit $3) select jsonb_build_object(''rows'',coalesce((select jsonb_agg(to_jsonb(d) order by '||order_sql||') from display d),''[]''::jsonb),''has_more'',(select count(*)>$3 from selected),''metrics'',case when $4 then (select jsonb_build_object(''rows'',count(*),''items'',count(distinct src.item_id),''suppliers'',count(distinct src.supplier_key),''groups'',count(distinct src.main_group_id)) from source src) end)'
   into result using p_filters,p_offset,p_limit,p_metrics;
 end if;
 return case when p_report='purchases' then result||jsonb_build_object('metrics',metrics) else result end;
end $report$;
revoke all on function public.budget_v2_pricing_history_report_page(jsonb,text,integer,integer,date,bigint,boolean) from public,anon,authenticated;
grant execute on function public.budget_v2_pricing_history_report_page(jsonb,text,integer,integer,date,bigint,boolean) to authenticated;
commit;
