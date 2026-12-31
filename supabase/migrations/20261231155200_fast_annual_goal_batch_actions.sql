BEGIN;
-- Evaluate the same department edit and finance approval scope once per bounded annual batch.
CREATE OR REPLACE FUNCTION public.project_budget_baseline_save(p_company uuid, p_year integer, p_rows jsonb, p_force_draft boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE j jsonb; oldrow project_budget_live.annual_baseline; newrow project_budget_live.annual_baseline; d bigint; m date; k text;c text; a numeric; sr text; rid uuid; finance boolean; scope jsonb; enabled_keys text[]; catalog_keys text[]; funding numeric; annual_rate numeric; outrows jsonb:='[]';
BEGIN
 PERFORM project_budget_live.annual_identity();
 IF jsonb_typeof(p_rows) IS DISTINCT FROM 'array' OR jsonb_array_length(p_rows) NOT BETWEEN 1 AND 1440 THEN RAISE EXCEPTION 'Enter 1–1440 monthly rows';END IF;
 scope:=project_budget_live.annual_scope_directory(p_company);
 finance:=coalesce((scope->>'canFinance')::boolean,false) AND NOT coalesce(p_force_draft,false);
 catalog_keys:=project_budget_live.report_catalog_keys(p_company);
 SELECT array_agg(x->>'category_key') INTO enabled_keys FROM jsonb_array_elements(project_budget_live.company_cost_categories(p_company)) x WHERE coalesce((x->>'enabled')::boolean,false);
 FOR j IN SELECT value FROM jsonb_array_elements(p_rows) LOOP
  d:=nullif(j->>'departmentId','')::bigint;m:=(j->>'month')::date;k:=j->>'kind';c:=btrim(j->>'category');a:=(j->>'amount')::numeric;sr:=coalesce(btrim(j->>'sourceRef'),'');rid:=nullif(j->>'id','')::uuid;
  funding:=NULLIF(j->>'fundingBasis','')::numeric;annual_rate:=NULLIF(j->>'financeRate','')::numeric;
  IF funding IS NOT NULL OR annual_rate IS NOT NULL THEN
   IF c IS DISTINCT FROM 'custom_quantity_2082f98dc01e17e46774bb69cb298bc3' OR k IS DISTINCT FROM 'cost' OR funding IS NULL OR annual_rate IS NULL
    OR funding<0 OR funding>9999999999999999.99 OR funding<>round(funding,2)
    OR annual_rate<0 OR annual_rate>1000 OR annual_rate<>round(annual_rate,6) THEN RAISE EXCEPTION 'Enter a valid funded balance and annual financing rate';END IF;
   a:=round(funding*annual_rate/1200,2);
  END IF;
  PERFORM project_budget_live.annual_validate_period(p_year,m);
  IF d IS NULL THEN RAISE EXCEPTION 'Company annual goals are calculated from department goals; choose a department' USING ERRCODE='22023';END IF;
  IF NOT EXISTS(SELECT 1 FROM jsonb_array_elements(scope->'departments') x WHERE (x->>'id')::bigint=d AND (x->>'canEdit')::boolean) THEN RAISE EXCEPTION 'Annual plan edit permission required' USING ERRCODE='42501';END IF;
  IF k IS NULL OR k NOT IN('revenue','cost','capital')
   OR c IS NULL OR (CASE WHEN k='revenue' THEN c<>'revenue' WHEN k='capital' THEN c<>'capital_asset_additions' ELSE c='capital_asset_additions' OR NOT(c=ANY(catalog_keys)) END)
   OR (rid IS NULL AND k='cost' AND NOT coalesce(c=ANY(enabled_keys),false))
   OR a IS NULL OR a<0 OR a<>round(a,2) OR a>9999999999999999.99 OR length(sr)>250 THEN RAISE EXCEPTION 'Invalid annual plan amount, scope or category';END IF;
  IF rid IS NULL THEN
   INSERT INTO project_budget_live.annual_baseline(company_id,fiscal_year,department_id,month,kind,category,amount_sar,source_ref,status,approved_by,funding_basis_sar,annual_finance_rate)
    VALUES(p_company,p_year,d,m,k,c,a,sr,CASE WHEN finance THEN 'approved' ELSE 'draft' END,CASE WHEN finance THEN auth.uid() END,funding,annual_rate) RETURNING * INTO newrow;
   PERFORM project_budget_live.baseline_event(p_company,'plan',newrow.id,CASE WHEN finance THEN 'finance_direct' ELSE 'draft' END,'',NULL,to_jsonb(newrow));
  ELSE
   SELECT * INTO oldrow FROM project_budget_live.annual_baseline x WHERE x.id=rid AND x.company_id=p_company AND x.fiscal_year=p_year FOR UPDATE;
   IF NOT FOUND OR oldrow.department_id IS DISTINCT FROM d THEN RAISE EXCEPTION 'Unknown or unauthorized annual row' USING ERRCODE='42501';END IF;
   IF oldrow.version IS DISTINCT FROM (j->>'version')::integer THEN RAISE EXCEPTION 'Row changed; refresh';END IF;
   IF oldrow.status NOT IN('draft','returned') THEN RAISE EXCEPTION 'Approved or submitted annual budget cannot be edited';END IF;
   IF oldrow.month<>m OR oldrow.kind<>k OR oldrow.category<>c THEN RAISE EXCEPTION 'Scope and category cannot change on an existing row';END IF;
   IF oldrow.funding_basis_sar IS NOT NULL AND funding IS NULL THEN RAISE EXCEPTION 'A calculated financing row requires the funding basis and annual rate';END IF;
  UPDATE project_budget_live.annual_baseline SET funding_basis_sar=funding,annual_finance_rate=annual_rate,amount_sar=a,source_ref=sr,status=CASE WHEN finance THEN 'approved' ELSE 'draft' END,approved_by=CASE WHEN finance THEN auth.uid() END,version=version+1,updated_by=auth.uid(),updated_at=clock_timestamp() WHERE id=rid RETURNING * INTO newrow;
   PERFORM project_budget_live.baseline_event(p_company,'plan',newrow.id,CASE WHEN finance THEN 'finance_direct' ELSE 'edit' END,'',to_jsonb(oldrow),to_jsonb(newrow));
  END IF;
  outrows:=outrows||jsonb_build_array(project_budget_live.baseline_json(newrow));
 END LOOP;
 RETURN jsonb_build_object('rows',outrows);
END $function$
;
CREATE OR REPLACE FUNCTION public.project_budget_baseline_scope_action(p_company uuid,p_year integer,p_department bigint,p_rows jsonb,p_action text,p_reason text DEFAULT '') RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $f$
DECLARE item jsonb; row_id uuid; row_version integer; result jsonb:='[]'; scope jsonb; finance boolean; o project_budget_live.annual_baseline; n project_budget_live.annual_baseline; st text;
BEGIN
 PERFORM project_budget_live.annual_identity();
 PERFORM project_budget_live.annual_validate_period(p_year,make_date(p_year,1,1));
 IF p_action IS NULL OR p_action NOT IN('submit','approve','return') OR jsonb_typeof(p_rows) IS DISTINCT FROM 'array' OR jsonb_array_length(p_rows) NOT BETWEEN 1 AND 1440 THEN RAISE EXCEPTION 'Invalid annual budget action';END IF;
 IF p_department IS NULL THEN RAISE EXCEPTION 'Company annual goals are read-only rollups' USING ERRCODE='22023';END IF;
 scope:=project_budget_live.annual_scope_directory(p_company);finance:=coalesce((scope->>'canFinance')::boolean,false);
 IF NOT EXISTS(SELECT 1 FROM jsonb_array_elements(scope->'departments') x WHERE (x->>'id')::bigint=p_department AND (x->>'canEdit')::boolean) THEN RAISE EXCEPTION 'Annual budget scope edit denied' USING ERRCODE='42501';END IF;
 IF (SELECT count(DISTINCT value->>'id') FROM jsonb_array_elements(p_rows))<>jsonb_array_length(p_rows) THEN RAISE EXCEPTION 'Duplicate or missing annual budget row';END IF;
 FOR item IN SELECT value FROM jsonb_array_elements(p_rows) ORDER BY value->>'id' LOOP
  row_id:=(item->>'id')::uuid;row_version:=(item->>'version')::integer;
  SELECT * INTO o FROM project_budget_live.annual_baseline b WHERE b.id=row_id AND b.company_id=p_company AND b.fiscal_year=p_year AND b.department_id=p_department FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Unknown or unauthorized annual scope row' USING ERRCODE='42501';END IF;
  IF row_version IS DISTINCT FROM o.version THEN RAISE EXCEPTION 'Row changed; refresh';END IF;
  IF p_action='submit' AND o.status IN('draft','returned') THEN st:='submitted';
  ELSIF p_action='approve' AND o.status='submitted' AND finance THEN st:='approved';
  ELSIF p_action='return' AND o.status='submitted' AND finance AND length(btrim(coalesce(p_reason,'')))>0 THEN st:='returned';
  ELSE RAISE EXCEPTION 'Invalid or unauthorized annual plan action' USING ERRCODE='42501';END IF;
  UPDATE project_budget_live.annual_baseline SET status=st,approved_by=CASE WHEN st='approved' THEN auth.uid() END,version=version+1,updated_by=auth.uid(),updated_at=clock_timestamp() WHERE id=row_id RETURNING * INTO n;
  PERFORM project_budget_live.baseline_event(p_company,'plan',row_id,p_action,p_reason,to_jsonb(o),to_jsonb(n));
  result:=result||jsonb_build_array(project_budget_live.baseline_json(n));
 END LOOP;
 RETURN jsonb_build_object('rows',result);
END $f$;
COMMIT;
