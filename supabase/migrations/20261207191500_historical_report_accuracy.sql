-- Consistent, permission-scoped source for all Historical Purchases reports.
-- Snapshot units remain separate unless they are known spelling aliases.
CREATE FUNCTION budget_v2.pricing_historical_report_source(p_filters jsonb)
RETURNS TABLE (
 id bigint,item_id bigint,item_code text,description text,unit text,
 supplier_key text,supplier_name text,supplier_snapshot text,purchase_date date,
 purchase_voucher_no text,quantity numeric,unit_price numeric,currency text,
 department_id bigint,department_name text,main_group_id bigint,main_group text,
 sub_group_id bigint,sub_group text,source_filename text,source_row integer
) LANGUAGE plpgsql STABLE SET search_path = '' AS $source$
DECLARE
 actor uuid := auth.uid();
 is_admin boolean;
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
 IF NOT is_admin AND NOT EXISTS (
  SELECT 1 FROM budget_v2.pricing_members pm WHERE pm.user_id=actor AND pm.active AND pm.can_read
 ) THEN RAISE EXCEPTION 'Supplier Pricing read permission required'; END IF;
 IF starts > ends THEN RAISE EXCEPTION 'The start date must be on or before the end date'; END IF;
 IF dept IS NOT NULL AND NOT is_admin AND NOT EXISTS (
  SELECT 1 FROM budget_v2.portal_department_permissions x
  WHERE x.user_id=actor AND x.portal_code='supplier_pricing' AND x.department_id=dept AND x.can_view
 ) THEN RAISE EXCEPTION 'Department access denied'; END IF;

 RETURN QUERY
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
 WHERE (is_admin OR EXISTS (
   SELECT 1 FROM budget_v2.portal_department_permissions x
   WHERE x.user_id=actor AND x.portal_code='supplier_pricing' AND x.department_id=h.department_id AND x.can_view
 ))
 AND (dept IS NULL OR h.department_id=dept)
 AND (starts IS NULL OR h.purchase_date>=starts)
 AND (ends IS NULL OR h.purchase_date<=ends)
 AND (main_id IS NULL OR i.main_group_id=main_id)
 AND (sub_id IS NULL OR i.sub_group_id=sub_id)
 AND (needle IS NULL OR strpos(lower(i.description),needle)>0 OR strpos(lower(i.item_code),needle)>0
      OR strpos(lower(h.supplier_name_snapshot),needle)>0 OR strpos(lower(s.name),needle)>0);
END
$source$;
REVOKE ALL ON FUNCTION budget_v2.pricing_historical_report_source(jsonb) FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_historical_reports_v2(p_filters jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $summary$
 WITH source AS MATERIALIZED (
  SELECT * FROM budget_v2.pricing_historical_report_source(p_filters)
 ), items AS (
  SELECT src.item_id,src.item_code,src.description,src.unit,src.main_group_id,src.main_group,src.sub_group_id,src.sub_group,
         src.currency,count(*) AS purchase_count,
         CASE WHEN src.unit IS NOT NULL THEN sum(src.quantity) END AS total_quantity,
         CASE WHEN src.unit IS NOT NULL THEN sum(src.quantity*src.unit_price)/nullif(sum(src.quantity),0) END AS average_unit_price,
         CASE WHEN src.unit IS NOT NULL THEN min(src.unit_price) END AS lowest_unit_price,
         sum(src.quantity*src.unit_price) AS total_purchase_value,
         min(src.purchase_date) AS first_purchase_date,max(src.purchase_date) AS latest_purchase_date
  FROM source src
  GROUP BY src.item_id,src.item_code,src.description,src.unit,src.main_group_id,src.main_group,src.sub_group_id,src.sub_group,src.currency
 ), suppliers AS (
  SELECT min(src.supplier_name) AS supplier_name,src.currency,count(*) AS purchase_count,
         count(DISTINCT src.item_id) AS item_count,sum(src.quantity*src.unit_price) AS total_purchase_value,
         min(src.purchase_date) AS first_purchase_date,max(src.purchase_date) AS latest_purchase_date
  FROM source src GROUP BY src.supplier_key,src.currency
 ), groups AS (
  SELECT src.main_group_id,src.main_group,src.sub_group_id,src.sub_group,src.currency,count(*) AS purchase_count,
         count(DISTINCT src.item_id) AS item_count,sum(src.quantity*src.unit_price) AS total_purchase_value
  FROM source src GROUP BY src.main_group_id,src.main_group,src.sub_group_id,src.sub_group,src.currency
 )
 SELECT jsonb_build_object(
   'metrics',(SELECT jsonb_build_object('rows',count(*),'items',count(DISTINCT src.item_id),
             'suppliers',count(DISTINCT src.supplier_key),'groups',count(DISTINCT src.main_group_id)) FROM source src),
   'items',coalesce((SELECT jsonb_agg(i ORDER BY i.description,i.item_id,i.currency,i.unit) FROM items i),'[]'::jsonb),
   'suppliers',coalesce((SELECT jsonb_agg(s ORDER BY s.supplier_name,s.currency) FROM suppliers s),'[]'::jsonb),
   'groups',coalesce((SELECT jsonb_agg(g ORDER BY g.main_group,g.sub_group,g.currency) FROM groups g),'[]'::jsonb)
 )
$summary$;

CREATE OR REPLACE FUNCTION public.budget_v2_pricing_historical_rows_v2(p_filters jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $detail$
 SELECT coalesce(jsonb_agg(q ORDER BY q.purchase_date DESC,q.id DESC),'[]'::jsonb)
 FROM (
  SELECT src.id,src.item_id,src.item_code,src.description,
         nullif(btrim(h.unit),'') AS unit,coalesce(nullif(btrim(src.supplier_snapshot),''),src.supplier_name) AS supplier_name,
         src.purchase_date,src.purchase_voucher_no,src.quantity,src.unit_price,src.quantity*src.unit_price AS total_purchase_value,
         src.currency,src.department_id,src.department_name,src.main_group_id,src.main_group,
         src.sub_group_id,src.sub_group,src.source_filename,src.source_row
  FROM budget_v2.pricing_historical_report_source(p_filters) src
  JOIN budget_v2.pricing_historical_purchases h ON h.id=src.id
  WHERE (p_filters->>'before_date' IS NULL AND p_filters->>'before_id' IS NULL)
     OR (src.purchase_date,src.id)<((p_filters->>'before_date')::date,(p_filters->>'before_id')::bigint)
  ORDER BY src.purchase_date DESC,src.id DESC
  LIMIT greatest(1,least(10000,coalesce((p_filters->>'page_size')::integer,10000)))
 ) q
$detail$;

REVOKE ALL ON FUNCTION public.budget_v2_pricing_historical_reports_v2(jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.budget_v2_pricing_historical_rows_v2(jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.budget_v2_pricing_historical_reports_v2(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.budget_v2_pricing_historical_rows_v2(jsonb) TO authenticated;
