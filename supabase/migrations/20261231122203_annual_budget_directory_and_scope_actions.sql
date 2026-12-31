-- Dedicated, read-only company choices use the same scopes as annual workspace.
CREATE FUNCTION public.project_budget_annual_company_directory()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE result jsonb;
BEGIN
 PERFORM project_budget_live.annual_identity();
 SELECT coalesce(jsonb_agg(jsonb_build_object('company_id',c.id,'name',c.name,
   'can_manage',project_budget_live.can_manage_cost_categories(c.id),
   'categories',project_budget_live.company_cost_categories(c.id)) ORDER BY c.name,c.id),'[]'::jsonb)
 INTO result FROM pras_private.companies c
 WHERE coalesce(project_budget_live.annual_read_company(c.id),false)
 OR EXISTS(SELECT 1 FROM workspace_org_private.company_departments d WHERE d.company_id=c.id
    AND project_budget_live.annual_department(c.id,d.shared_department_id)
    AND coalesce(project_budget_live.annual_read_department(c.id,d.shared_department_id),false));
 RETURN result;
END $$;
REVOKE ALL ON FUNCTION public.project_budget_annual_company_directory() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.project_budget_annual_company_directory() TO authenticated;

-- One atomic decision for saved baseline rows of the selected company/year/department.
-- Existing row-level authorization, version and workflow checks are unchanged.
CREATE FUNCTION public.project_budget_baseline_scope_action(p_company uuid,p_year integer,p_department bigint,p_rows jsonb,p_action text,p_reason text DEFAULT '')
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE item jsonb; row_id uuid; row_version integer; result jsonb:='[]'::jsonb;
BEGIN
 PERFORM project_budget_live.annual_identity();
 PERFORM project_budget_live.annual_validate_period(p_year,make_date(p_year,1,1));
 IF p_action IS NULL OR p_action NOT IN('submit','approve','return') OR
 jsonb_typeof(p_rows) IS DISTINCT FROM 'array' OR jsonb_array_length(p_rows) NOT BETWEEN 1 AND 1440 THEN
 RAISE EXCEPTION 'Invalid annual budget action';END IF;
 IF NOT coalesce(project_budget_live.annual_edit(p_company,p_department),false) THEN
 RAISE EXCEPTION 'Annual budget scope edit denied' USING ERRCODE='42501';END IF;
 IF (SELECT count(DISTINCT value->>'id') FROM jsonb_array_elements(p_rows))<>jsonb_array_length(p_rows) THEN
 RAISE EXCEPTION 'Duplicate or missing annual budget row';END IF;
 FOR item IN SELECT value FROM jsonb_array_elements(p_rows) ORDER BY value->>'id' LOOP
  row_id:=(item->>'id')::uuid;row_version:=(item->>'version')::integer;
  IF NOT EXISTS(SELECT FROM project_budget_live.annual_baseline b WHERE b.id=row_id AND b.company_id=p_company AND b.fiscal_year=p_year AND b.department_id IS NOT DISTINCT FROM p_department)
  THEN RAISE EXCEPTION 'Unknown or unauthorized annual scope row' USING ERRCODE='42501';END IF;
  result:=result||jsonb_build_array(public.project_budget_baseline_action(p_company,row_id,row_version,p_action,p_reason));
 END LOOP;
 RETURN jsonb_build_object('rows',result);
END $$;
REVOKE ALL ON FUNCTION public.project_budget_baseline_scope_action(uuid,integer,bigint,jsonb,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.project_budget_baseline_scope_action(uuid,integer,bigint,jsonb,text,text) TO authenticated;
