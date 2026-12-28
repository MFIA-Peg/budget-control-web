-- Only the Budget portal's document metadata. No definition/department/financial table changes.
CREATE OR REPLACE FUNCTION project_budget_live.guard_budget_cost_centers()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE l text; k text; rows jsonb; r jsonb;
BEGIN
  IF TG_OP = 'UPDATE' AND NEW.document IS NOT DISTINCT FROM OLD.document THEN
    RETURN NEW;
  END IF;
  IF NEW.document ? 'costCenterMode' AND (jsonb_typeof(NEW.document->'costCenterMode') IS DISTINCT FROM 'string'
    OR NEW.document->>'costCenterMode' NOT IN ('main','subdivided')) THEN
    RAISE EXCEPTION 'Invalid Budget Cost Structure' USING ERRCODE='22023';
  END IF;
  FOR l IN SELECT unnest(ARRAY['plan','actual']) LOOP
    FOR k, rows IN SELECT key,value FROM jsonb_each(coalesce(NEW.document->'data'->l,'{}'::jsonb)) LOOP
      FOR r IN SELECT value FROM jsonb_array_elements(rows) LOOP
        IF r ? 'costCenter' THEN
          IF k='billing' OR NEW.document->>'costCenterMode'='main' OR jsonb_typeof(r->'costCenter') IS DISTINCT FROM 'string'
            OR coalesce(r->>'costCenter','') NOT IN ('maintenance','workshop','department_admin','installation','operations')
          THEN
            RAISE EXCEPTION 'Invalid Budget Cost Center; billing belongs to the main budget' USING ERRCODE='22023';
          END IF;
        END IF;
      END LOOP;
    END LOOP;
  END LOOP;
  FOR r IN SELECT value FROM jsonb_array_elements(coalesce(NEW.document->'constructionPurchases','[]'::jsonb)) LOOP
    IF r ? 'costCenter' AND (NEW.document->>'costCenterMode'='main' OR jsonb_typeof(r->'costCenter') IS DISTINCT FROM 'string'
       OR coalesce(r->>'costCenter','') NOT IN ('maintenance','workshop','department_admin','installation','operations'))
    THEN RAISE EXCEPTION 'Invalid asset purchase Budget Cost Center' USING ERRCODE='22023'; END IF;
  END LOOP;
  RETURN NEW;
END
$$;
REVOKE ALL ON FUNCTION project_budget_live.guard_budget_cost_centers() FROM PUBLIC, anon, authenticated;
