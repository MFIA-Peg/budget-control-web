-- Independent shared budgeting module. No existing budget, pricing or authentication tables are changed.
CREATE SCHEMA project_budget_live;
REVOKE ALL ON SCHEMA project_budget_live FROM PUBLIC, anon, authenticated;
CREATE TABLE project_budget_live.budgets (
 id uuid PRIMARY KEY,
 temporary_ref text NOT NULL UNIQUE CHECK (temporary_ref ~ '^EST-[A-Z0-9]{10}$'),
 source_order_id bigint UNIQUE REFERENCES budget_v2.orders(id) ON DELETE RESTRICT,
 order_key text UNIQUE,
 department_ids bigint[] NOT NULL CHECK(cardinality(department_ids)>0),
 document jsonb NOT NULL CHECK(jsonb_typeof(document)='object'),
 version int NOT NULL DEFAULT 1 CHECK(version>0),
 stage text NOT NULL DEFAULT 'draft' CHECK(stage IN ('draft','submitted','reviewed','approved','archived')),
 created_by uuid NOT NULL DEFAULT auth.uid(),
 submitted_by uuid,
 reviewed_by uuid,
 approved_by uuid,
 updated_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE TABLE project_budget_live.events (
 id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
 budget_id uuid NOT NULL REFERENCES project_budget_live.budgets(id),
 version int NOT NULL,
 action text NOT NULL,
 actor uuid NOT NULL DEFAULT auth.uid(),
 at timestamptz NOT NULL DEFAULT clock_timestamp(),
 snapshot jsonb
);
CREATE TABLE project_budget_live.detail_keys (
 budget_id uuid NOT NULL REFERENCES project_budget_live.budgets(id),
 key text NOT NULL UNIQUE,
 PRIMARY KEY(budget_id,key)
);
ALTER TABLE project_budget_live.budgets ENABLE ROW LEVEL SECURITY;
ALTER TABLE project_budget_live.events ENABLE ROW LEVEL SECURITY;
ALTER TABLE project_budget_live.detail_keys ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON ALL TABLES IN SCHEMA project_budget_live FROM PUBLIC, anon, authenticated;
CREATE INDEX project_budget_live_events_budget ON project_budget_live.events(budget_id,id);
CREATE FUNCTION project_budget_live.norm(s text) RETURNS text LANGUAGE sql IMMUTABLE SET search_path='' AS $$
 SELECT lower(regexp_replace(btrim(coalesce(s,'')), '[[:space:]]+', ' ', 'g'))
$$;
CREATE FUNCTION project_budget_live.num(v text) RETURNS numeric LANGUAGE plpgsql IMMUTABLE SET search_path='' AS $$
BEGIN
 IF nullif(v,'') IS NULL THEN RETURN 0; END IF;
 IF length(v)>35 OR v !~ '^[0-9]+([.][0-9]+)?([eE][+-]?[0-9]{1,2})?$' THEN RAISE EXCEPTION 'Enter a valid non-negative number'; END IF;
 IF v::numeric>1000000000000 THEN RAISE EXCEPTION 'Amount or quantity is too large'; END IF;
 RETURN v::numeric;
END $$;
CREATE FUNCTION project_budget_live.dt(v text) RETURNS date LANGUAGE plpgsql IMMUTABLE SET search_path='' AS $$
BEGIN
 IF nullif(v,'') IS NULL THEN RETURN NULL; END IF;
 IF v !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN RAISE EXCEPTION 'Use dates in YYYY-MM-DD format'; END IF;
 RETURN v::date;
END $$;
CREATE FUNCTION project_budget_live.shared_depts(p_id bigint) RETURNS bigint[] LANGUAGE sql STABLE SET search_path='' AS $$
 SELECT coalesce(array_agg(DISTINCT t.dept ORDER BY t.dept) FILTER(WHERE t.dept IS NOT NULL), '{}'::bigint[])
 FROM budget_v2.orders o LEFT JOIN budget_v2.projects p ON p.id=o.project_id
 CROSS JOIN LATERAL (
   SELECT coalesce(o.primary_department_id,p.department_id) dept
   UNION SELECT unnest(coalesce(o.secondary_department_ids,'{}'::bigint[]))
   UNION SELECT department_id FROM budget_v2.order_departments WHERE order_id=o.id
 ) t WHERE o.id=p_id
$$;
CREATE FUNCTION project_budget_live.all_allowed(ds bigint[], act text) RETURNS boolean LANGUAGE sql STABLE SET search_path='' AS $$
 SELECT auth.uid() IS NOT NULL AND cardinality(ds)>0 AND NOT EXISTS(
   SELECT 1 FROM unnest(ds) d WHERE d IS NULL OR NOT budget_v2.can_access_budget_department(d,act))
$$;
CREATE FUNCTION project_budget_live.effective(d bigint[],source bigint) RETURNS bigint[] LANGUAGE sql STABLE SET search_path='' AS $$
 SELECT array(SELECT DISTINCT x FROM unnest(d || project_budget_live.shared_depts(source)) x ORDER BY x)
$$;
CREATE FUNCTION project_budget_live.dept(value text) RETURNS bigint LANGUAGE plpgsql STABLE SET search_path='' AS $$
DECLARE found bigint; n int;
BEGIN
 SELECT min(d.id), count(*) INTO found,n FROM budget_v2.departments d WHERE project_budget_live.norm(d.name)=project_budget_live.norm(value);
 IF n<>1 THEN RAISE EXCEPTION 'Choose an existing, unambiguous department from Shared Data'; END IF;
 RETURN found;
END $$;
CREATE FUNCTION project_budget_live.is_system_admin() RETURNS boolean LANGUAGE sql STABLE SET search_path='' AS $$
 SELECT EXISTS(SELECT 1 FROM budget_v2.members m WHERE m.user_id=auth.uid() AND m.active AND m.system_admin)
$$;
CREATE FUNCTION project_budget_live.amount(category text,r jsonb) RETURNS numeric LANGUAGE plpgsql IMMUTABLE SET search_path='' AS $$
DECLARE a date; b date; nd int; days_count numeric; divisor numeric; factor numeric; k numeric; mode text;
BEGIN
 mode:=r->>'mode';
 IF mode IN ('Monthly','Weekly') THEN
   IF mode='Monthly' THEN a:=project_budget_live.dt((r->>'date')||'-01'); ELSE a:=project_budget_live.dt(r->>'date'); END IF;
   IF a IS NULL THEN RAISE EXCEPTION 'Missing cost period'; END IF;
   RETURN round(project_budget_live.num(r->>'amount'),2);
 END IF;
 IF mode IS DISTINCT FROM 'Detailed' THEN RAISE EXCEPTION 'Invalid cost entry mode'; END IF;
 IF nullif(btrim(coalesce(r->>'item',r->>'job')),'') IS NULL THEN RAISE EXCEPTION 'Detailed cost description required'; END IF;
 IF category IN ('materials','services','supplies') THEN
   IF project_budget_live.dt(r->>'date') IS NULL THEN RAISE EXCEPTION 'Cost date required'; END IF;
   RETURN round(project_budget_live.num(r->>'qty')*project_budget_live.num(r->>'rate'),2);
 END IF;
 a:=project_budget_live.dt(r->>'start'); b:=project_budget_live.dt(r->>'end'); nd:=b-a+1;
 IF nd IS NULL OR nd NOT BETWEEN 1 AND 36600 THEN RAISE EXCEPTION 'Invalid cost dates'; END IF;
 IF category='contract' THEN RETURN round(project_budget_live.num(r->>'amount'),2); END IF;
 IF category='equipment' THEN
  k:=project_budget_live.num(r->>'daily');
  IF k=0 THEN k:=project_budget_live.num(r->>'monthly')/nullif(project_budget_live.num(r->>'divisor'),0); END IF;
  RETURN round(nd*k,2);
 END IF;
 IF category='labor' THEN
  divisor:=project_budget_live.num(r->>'divisor');
  IF nullif(r->>'days','') IS NOT NULL THEN days_count:=project_budget_live.num(r->>'days');
  ELSE SELECT count(*) INTO days_count FROM generate_series(0,nd-1) g WHERE CASE coalesce(nullif(r->>'pattern',''),'Sun–Thu')
    WHEN 'Sun–Thu' THEN extract(dow from a+g) NOT IN (5,6) WHEN 'Mon–Fri' THEN extract(dow from a+g) NOT IN (0,6) ELSE true END; END IF;
  IF days_count>nd THEN RAISE EXCEPTION 'Workday override exceeds date range'; END IF;
  RETURN round((project_budget_live.num(r->>'monthly')/nullif(divisor,0))*days_count*(1+project_budget_live.num(r->>'benefits')/100),2);
 END IF;
 IF category='assets' THEN
  divisor:=project_budget_live.num(r->>'life');
  IF divisor=0 OR project_budget_live.num(r->>'residual')>project_budget_live.num(r->>'cost') OR project_budget_live.num(r->>'allocation')>100 THEN RAISE EXCEPTION 'Invalid depreciation inputs'; END IF;
  SELECT sum((least(b,(s+interval '1 month - 1 day')::date)-greatest(a,s::date)+1)::numeric / extract(day from s+interval '1 month - 1 day')) INTO factor
  FROM generate_series(date_trunc('month',a::timestamp),date_trunc('month',b::timestamp),interval '1 month') s;
  RETURN round((project_budget_live.num(r->>'cost')-project_budget_live.num(r->>'residual'))/divisor * least(divisor,factor) * coalesce(nullif(r->>'allocation','')::numeric,100)/100,2);
 END IF;
 RAISE EXCEPTION 'Unsupported cost category';
END $$;
CREATE FUNCTION project_budget_live.detail_key(l text,k text,r jsonb,a numeric) RETURNS text LANGUAGE sql IMMUTABLE SET search_path='' AS $$
 SELECT jsonb_build_array(l,project_budget_live.norm(CASE l WHEN 'actual' THEN r->>'source' ELSE r->>'lineRef' END),
 coalesce(nullif(r->>'date',''),r->>'start'),project_budget_live.norm(coalesce(r->>'item',r->>'job')),k,round(a,2))::text
$$;
CREATE FUNCTION project_budget_live.validate_billing(lane text, rs jsonb) RETURNS void LANGUAGE plpgsql SET search_path='' AS $$
DECLARE r jsonb; tx_date date; due date; effective_due date; k text; ref text; link text; states jsonb:='{}'::jsonb; st jsonb;
 gross numeric; held numeric; recovering numeric; credit numeric; cash numeric; open_amount numeric; pool numeric:=0; inc numeric;
BEGIN
 IF jsonb_array_length(rs)>500 THEN RAISE EXCEPTION 'A billing register is limited to 500 entries'; END IF;
 IF EXISTS(SELECT 1 FROM jsonb_array_elements(rs) x GROUP BY project_budget_live.norm(x->>'invoice') HAVING count(*)>1) THEN RAISE EXCEPTION 'Invoice and receipt references must be unique'; END IF;
 FOR r IN SELECT value FROM jsonb_array_elements(rs) LOOP
   k:=coalesce(r->>'kind','');ref:=project_budget_live.norm(r->>'invoice');gross:=round(project_budget_live.num(r->>'gross'),2);
   tx_date:=project_budget_live.dt(r->>'date');
   IF ref='' OR length(ref)>300 OR (k<>'Apply advance' AND gross<=0) THEN RAISE EXCEPTION 'Enter a valid billing reference and amount'; END IF;
   IF lane='plan' THEN
     IF k NOT IN ('Invoice','Advance expected','Retention release') THEN RAISE EXCEPTION 'Invalid planned billing type'; END IF;
     IF k='Invoice' THEN
       held:=round(gross*project_budget_live.num(r->>'hold')/100,2);
       recovering:=round(project_budget_live.num(r->>'advance'),2);
       due:=project_budget_live.dt(r->>'retentionDue');
       effective_due:=project_budget_live.dt(r->>'due');
       IF effective_due IS NULL AND r->>'basis'='After invoice' THEN effective_due:=tx_date+project_budget_live.num(r->>'creditDays')::int;
       ELSIF effective_due IS NULL AND r->>'basis'='After milestone' THEN effective_due:=project_budget_live.dt(r->>'milestone')+project_budget_live.num(r->>'creditDays')::int; END IF;
       IF tx_date IS NULL OR held+recovering>gross OR due<tx_date OR effective_due<tx_date THEN RAISE EXCEPTION 'Invalid planned invoice dates, retention or advance recovery'; END IF;
     ELSIF k='Advance expected' THEN
       due:=project_budget_live.dt(r->>'due');
       IF coalesce(due,tx_date) IS NULL OR due<tx_date THEN RAISE EXCEPTION 'Invalid advance date'; END IF;
     ELSIF r ? 'due' THEN PERFORM project_budget_live.dt(r->>'due'); END IF;
     CONTINUE;
   END IF;
   IF tx_date IS NULL OR k NOT IN ('Issued invoice','Issued advance invoice','Actual receipt','Advance received','Retention collected','Apply advance') THEN RAISE EXCEPTION 'Invalid actual billing type or date'; END IF;
   IF k IN ('Issued invoice','Issued advance invoice') THEN
     held:=CASE WHEN k='Issued advance invoice' THEN 0 WHEN nullif(r->>'retentionAmount','') IS NOT NULL THEN project_budget_live.num(r->>'retentionAmount') ELSE gross*project_budget_live.num(r->>'hold')/100 END;
     held:=round(held,2);due:=project_budget_live.dt(r->>'retentionDue');
     IF held>gross OR due<tx_date THEN RAISE EXCEPTION 'Invalid actual invoice retention'; END IF;
     states:=jsonb_set(states,ARRAY[ref],jsonb_build_object('kind',k,'date',tx_date,'gross',gross,'held',held,'cash',0,'applied',0,'retention_paid',0));
   END IF;
 END LOOP;
 IF lane='plan' THEN RETURN; END IF;
 FOR r IN SELECT x.value FROM jsonb_array_elements(rs) WITH ORDINALITY x(value,ord)
   WHERE x.value->>'kind' NOT IN ('Issued invoice','Issued advance invoice')
   ORDER BY x.value->>'date',CASE WHEN (states->project_budget_live.norm(x.value->>'link')->>'kind')='Issued advance invoice' AND x.value->>'kind' IN ('Actual receipt','Advance received') THEN 0 ELSE 1 END,x.ord
 LOOP
   k:=r->>'kind';link:=project_budget_live.norm(r->>'link');st:=states->link;
   IF st IS NULL OR project_budget_live.dt(r->>'date') < project_budget_live.dt(st->>'date') THEN RAISE EXCEPTION 'Each collection must link to a valid invoice dated on or before the collection'; END IF;
   cash:=round(project_budget_live.num(r->>'gross'),2);
   gross:=(st->>'gross')::numeric;held:=(st->>'held')::numeric;
   IF st->>'kind'='Issued advance invoice' THEN
     inc:=(st->>'cash')::numeric+cash;
     IF k NOT IN ('Actual receipt','Advance received') OR inc>gross THEN RAISE EXCEPTION 'Advance collection exceeds or does not match its invoice'; END IF;
     pool:=pool+cash;st:=jsonb_set(st,'{cash}',to_jsonb(inc));
   ELSIF k='Retention collected' THEN
     inc:=(st->>'retention_paid')::numeric+cash;
     IF inc>held THEN RAISE EXCEPTION 'Retention collection exceeds retained amount'; END IF;
     st:=jsonb_set(st,'{retention_paid}',to_jsonb(inc));
   ELSE
     IF k='Advance received' THEN RAISE EXCEPTION 'Link advance receipts to an advance invoice'; END IF;
     IF k='Apply advance' THEN cash:=0; END IF;
     open_amount:=gross-held-(st->>'cash')::numeric-(st->>'applied')::numeric;
     IF cash>open_amount THEN RAISE EXCEPTION 'Collection exceeds the remaining invoice balance'; END IF;
     credit:=least(pool,open_amount-cash);
     IF k='Apply advance' AND credit<=0 THEN RAISE EXCEPTION 'No collected advance is available'; END IF;
     pool:=pool-credit;
     st:=jsonb_set(jsonb_set(st,'{cash}',to_jsonb((st->>'cash')::numeric+cash)),'{applied}',to_jsonb((st->>'applied')::numeric+credit));
   END IF;
   states:=jsonb_set(states,ARRAY[link],st);
 END LOOP;
END $$;


CREATE FUNCTION project_budget_live.validate_document(doc jsonb, base_ids bigint[]) RETURNS bigint[] LANGUAGE plpgsql SET search_path='' AS $$
DECLARE l text; cat text; rows jsonb; r jsonb; existing bigint[]:=base_ids; d bigint; amt numeric; tx jsonb; line_count int:=0;
BEGIN
 existing:=existing||project_budget_live.dept(doc->>'department');
 IF EXISTS(SELECT 1 FROM jsonb_each(coalesce(doc->'rates','{}'::jsonb)) a CROSS JOIN LATERAL jsonb_each(a.value) v WHERE project_budget_live.num(v.value#>>'{}')>100) THEN RAISE EXCEPTION 'Project overhead rates cannot exceed 100%%'; END IF;
 IF EXISTS(SELECT 1 FROM jsonb_each(coalesce(doc->'departmentAllocation','{}'::jsonb)) v WHERE project_budget_live.num(v.value#>>'{}')>100) THEN RAISE EXCEPTION 'Department allocations cannot exceed 100%%'; END IF;
 IF (doc ? 'rates' AND jsonb_typeof(doc->'rates') IS DISTINCT FROM 'object') OR (doc ? 'departmentAllocation' AND jsonb_typeof(doc->'departmentAllocation') IS DISTINCT FROM 'object') THEN RAISE EXCEPTION 'Invalid budget percentages'; END IF;
 IF jsonb_typeof(doc->'data') IS DISTINCT FROM 'object' THEN RAISE EXCEPTION 'Invalid budget data'; END IF;
 FOR l IN SELECT unnest(ARRAY['plan','actual']) LOOP
  IF jsonb_typeof(doc->'data'->l) IS DISTINCT FROM 'object' THEN RAISE EXCEPTION 'Invalid budget entry set'; END IF;
  FOR cat,rows IN SELECT key,value FROM jsonb_each(doc->'data'->l) LOOP
   IF cat NOT IN ('materials','labor','equipment','services','contract','assets','supplies','billing') OR jsonb_typeof(rows)<>'array' THEN RAISE EXCEPTION 'Invalid cost category or row set'; END IF;
   line_count:=line_count+jsonb_array_length(rows);
   IF line_count>2000 THEN RAISE EXCEPTION 'This budget is above the current 2,000 row limit'; END IF;
   IF cat='billing' THEN
     PERFORM project_budget_live.validate_billing(l,rows);
   ELSE
     IF (SELECT count(DISTINCT ((x->>'mode')='Detailed')) FROM jsonb_array_elements(rows) x)>1 THEN RAISE EXCEPTION 'A cost category cannot mix summary and detailed entries'; END IF;
     FOR r IN SELECT value FROM jsonb_array_elements(rows) LOOP
       d:=project_budget_live.dept(r->>'department');existing:=array_append(existing,d);
       amt:=project_budget_live.amount(cat,r);
       IF amt IS NULL OR amt<=0 OR coalesce(r->>'class','') NOT IN ('Fixed OPEX','Variable OPEX','CAPEX / investment') THEN RAISE EXCEPTION 'Each cost requires a valid class and positive amount'; END IF;
       IF l='actual' AND project_budget_live.norm(r->>'source')='' THEN RAISE EXCEPTION 'An actual cost must have a posting reference'; END IF;
     END LOOP;
   END IF;
  END LOOP;
 END LOOP;
 FOR r IN SELECT value FROM jsonb_array_elements(coalesce(doc->'allocationDepartments','[]'::jsonb)) LOOP
  existing:=array_append(existing,project_budget_live.dept(r#>>'{}'));
 END LOOP;
 RETURN ARRAY(SELECT DISTINCT x FROM unnest(existing) x ORDER BY x);
END $$;
CREATE FUNCTION project_budget_live.replace_keys(p_id uuid,doc jsonb) RETURNS void LANGUAGE plpgsql SET search_path='' AS $$
DECLARE l text; k text; r jsonb; rows jsonb; amount numeric;
BEGIN
 DELETE FROM project_budget_live.detail_keys WHERE budget_id=p_id;
 FOR l IN SELECT unnest(ARRAY['plan','actual']) LOOP
  FOR k,rows IN SELECT key,value FROM jsonb_each(doc->'data'->l) WHERE key<>'billing' LOOP
   FOR r IN SELECT value FROM jsonb_array_elements(rows) WHERE value->>'mode'='Detailed' LOOP
    IF project_budget_live.norm(CASE l WHEN 'actual' THEN r->>'source' ELSE r->>'lineRef' END)<>'' THEN
     amount:=project_budget_live.amount(k,r);
     INSERT INTO project_budget_live.detail_keys VALUES (p_id,project_budget_live.detail_key(l,k,r,amount));
    END IF;
   END LOOP;
  END LOOP;
 END LOOP;
EXCEPTION WHEN unique_violation THEN RAISE EXCEPTION 'A detailed cost duplicates reference, date, description, category and amount' USING ERRCODE='23505';
END $$;
CREATE FUNCTION project_budget_live.pack(b project_budget_live.budgets) RETURNS jsonb LANGUAGE sql STABLE SET search_path='' AS $$
 SELECT b.document || jsonb_build_object('id',b.id,'ref',b.temporary_ref,'sharedOrderId',b.source_order_id,'version',b.version,'workflow',b.stage,'updatedAt',b.updated_at,
 'mayEdit',project_budget_live.all_allowed(project_budget_live.effective(b.department_ids,b.source_order_id),'edit'),
 'mayReview',project_budget_live.all_allowed(project_budget_live.effective(b.department_ids,b.source_order_id),'review') AND auth.uid() IS DISTINCT FROM b.submitted_by,
 'mayApprove',project_budget_live.all_allowed(project_budget_live.effective(b.department_ids,b.source_order_id),'approve') AND auth.uid() IS DISTINCT FROM b.submitted_by AND auth.uid() IS DISTINCT FROM b.reviewed_by,
 'mayReopen',project_budget_live.all_allowed(project_budget_live.effective(b.department_ids,b.source_order_id),'approve'),
 'mayArchive',project_budget_live.is_system_admin())
$$;
CREATE FUNCTION project_budget_live.require_member() RETURNS void LANGUAGE plpgsql STABLE SET search_path='' AS $$
BEGIN
 PERFORM budget_v2.require_budget_view();
 IF EXISTS(SELECT 1 FROM auth.users u WHERE u.id=auth.uid() AND u.raw_app_meta_data->>'workspace_first_login_pending'='true') THEN
   RAISE EXCEPTION 'Complete your first-login password change at Workspace Home' USING ERRCODE='42501';
 END IF;
END $$;
CREATE FUNCTION public.project_budget_catalog() RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE depts jsonb; orders jsonb; caps jsonb;
BEGIN
 PERFORM project_budget_live.require_member();
 caps:=public.budget_v2_access();
 SELECT coalesce(jsonb_agg(jsonb_build_object('name',d.name) ORDER BY d.name),'[]'::jsonb) INTO depts
 FROM budget_v2.departments d WHERE budget_v2.can_access_budget_department(d.id,'view');
 SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY x.po),'[]'::jsonb) INTO orders FROM (
 SELECT o.id,o.order_number po,coalesce(c.name,'') customer,p.name project,d.name department,to_char(o.start_date,'YYYY-MM-DD') project_start,to_char(o.end_date,'YYYY-MM-DD') project_end
 FROM budget_v2.orders o JOIN budget_v2.projects p ON p.id=o.project_id JOIN budget_v2.departments d ON d.id=coalesce(o.primary_department_id,p.department_id)
 LEFT JOIN budget_v2.customers c ON c.id=coalesce(o.customer_id,p.customer_id)
 WHERE nullif(btrim(o.order_number),'') IS NOT NULL AND project_budget_live.all_allowed(project_budget_live.shared_depts(o.id),'view')
 ) x;
 RETURN jsonb_build_object('access',caps,'departments',depts,'orders',orders);
END $$;
CREATE FUNCTION public.project_budget_list(p_after uuid DEFAULT NULL,p_limit integer DEFAULT 25) RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE output jsonb; lim int:=least(50,greatest(1,coalesce(p_limit,25)));
BEGIN
 PERFORM project_budget_live.require_member();
 SELECT coalesce(jsonb_agg(project_budget_live.pack(q) ORDER BY q.id),'[]'::jsonb) INTO output FROM (
  SELECT b.* FROM project_budget_live.budgets b WHERE b.stage<>'archived' AND (p_after IS NULL OR b.id>p_after)
   AND project_budget_live.all_allowed(project_budget_live.effective(b.department_ids,b.source_order_id),'view') ORDER BY b.id LIMIT lim
 ) q;
 RETURN jsonb_build_object('records',output,'after',CASE WHEN jsonb_array_length(output)=lim THEN output->(lim-1)->>'id' END);
END $$;
CREATE FUNCTION public.project_budget_action(p_id uuid,p_version int,p_action text,p_payload jsonb DEFAULT NULL) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE old project_budget_live.budgets; saved project_budget_live.budgets; doc jsonb; o record; ids bigint[]; current_ids bigint[]; source_id bigint; po_key text; ref text;
 plan_delta boolean; actual_delta boolean; has_record boolean; action_text text;
BEGIN
 PERFORM project_budget_live.require_member();
 SELECT * INTO old FROM project_budget_live.budgets b WHERE b.id=p_id FOR UPDATE;has_record:=FOUND;
 IF has_record THEN
  current_ids:=project_budget_live.effective(old.department_ids,old.source_order_id);
  IF old.stage='archived' OR NOT project_budget_live.all_allowed(current_ids,'view') THEN RAISE EXCEPTION 'Budget is not available' USING ERRCODE='42501'; END IF;
  IF p_version IS DISTINCT FROM old.version THEN RAISE EXCEPTION 'This budget changed in another session. Reload before saving.' USING ERRCODE='40001'; END IF;
 ELSIF p_action IS DISTINCT FROM 'save' OR p_version IS DISTINCT FROM 0 THEN RAISE EXCEPTION 'Budget is not available' USING ERRCODE='42501';
 END IF;
 IF p_action='save' THEN
  IF p_id IS NULL OR jsonb_typeof(p_payload) IS DISTINCT FROM 'object' OR octet_length(p_payload::text)>1500000 THEN RAISE EXCEPTION 'Invalid budget payload'; END IF;
  ref:=CASE WHEN has_record THEN old.temporary_ref ELSE upper(p_payload->>'ref') END;
  doc:=p_payload - ARRAY['id','ref','sharedOrderId','version','workflow','updatedAt','mayEdit','mayReview','mayApprove','mayReopen','mayArchive','createdBy','sample','approvedBudget'];
  IF coalesce(doc->>'type','') NOT IN ('Build & Operate / Monthly Rental','Industrial Construction & Fabrication','Local or Imported Supply','Technical Services') THEN RAISE EXCEPTION 'Choose a project type'; END IF;
  IF length(coalesce(doc->>'customer',''))>300 OR length(coalesce(doc->>'project',''))>300 THEN RAISE EXCEPTION 'Project and customer names are too long'; END IF;
  IF doc->>'orderStatus'='Purchase order received' THEN
   source_id:=nullif(p_payload->>'sharedOrderId','')::bigint;
   SELECT a.order_number,p.name project,coalesce(c.name,'') customer,d.name department INTO o
   FROM budget_v2.orders a JOIN budget_v2.projects p ON p.id=a.project_id JOIN budget_v2.departments d ON d.id=coalesce(a.primary_department_id,p.department_id)
   LEFT JOIN budget_v2.customers c ON c.id=coalesce(a.customer_id,p.customer_id) WHERE a.id=source_id;
   IF NOT FOUND OR project_budget_live.norm(o.order_number)='' OR NOT project_budget_live.all_allowed(project_budget_live.shared_depts(source_id),'view') THEN RAISE EXCEPTION 'Choose an accessible client purchase order from Shared Data' USING ERRCODE='42501'; END IF;
   IF project_budget_live.dt(doc->>'poDate') IS NULL THEN RAISE EXCEPTION 'Client purchase order date is required'; END IF;
   po_key:=project_budget_live.norm(o.order_number);
   doc:=doc||jsonb_build_object('po',o.order_number,'customer',o.customer,'project',o.project,'department',o.department);
  ELSIF doc->>'orderStatus'='Preliminary — awaiting purchase order' THEN
   IF has_record AND old.source_order_id IS NOT NULL THEN RAISE EXCEPTION 'A linked client purchase order cannot be removed from this budget'; END IF;
   doc:=doc||jsonb_build_object('po','','poDate','');
  ELSE RAISE EXCEPTION 'Choose a valid purchase order status'; END IF;
  IF btrim(coalesce(doc->>'customer',''))='' OR btrim(coalesce(doc->>'project',''))='' THEN RAISE EXCEPTION 'Customer and project are required'; END IF;
  IF project_budget_live.dt(doc->>'projectEnd')<project_budget_live.dt(doc->>'projectStart') OR project_budget_live.num(doc->>'advancePct')+project_budget_live.num(doc->>'retentionPct')>100 THEN RAISE EXCEPTION 'Project dates or budget rates are invalid'; END IF;
  ids:=project_budget_live.validate_document(doc,project_budget_live.shared_depts(source_id));
  IF NOT project_budget_live.all_allowed(ids,'view') OR NOT project_budget_live.all_allowed(ids,CASE WHEN has_record THEN 'edit' ELSE 'add' END) OR (has_record AND NOT project_budget_live.all_allowed(current_ids,'edit')) THEN RAISE EXCEPTION 'Editing requires access to every department on the budget' USING ERRCODE='42501'; END IF;
  IF has_record AND old.source_order_id IS NOT NULL AND old.source_order_id IS DISTINCT FROM source_id THEN RAISE EXCEPTION 'The linked client purchase order cannot be changed'; END IF;
  IF has_record THEN
   actual_delta:=doc->'data'->'actual' IS DISTINCT FROM old.document->'data'->'actual' OR doc->'rates'->'actual' IS DISTINCT FROM old.document->'rates'->'actual';
   plan_delta:=((doc #- '{data,actual}') - 'rates') IS DISTINCT FROM ((old.document #- '{data,actual}') - 'rates') OR doc->'rates'->'plan' IS DISTINCT FROM old.document->'rates'->'plan';
   IF plan_delta AND old.stage<>'draft' THEN RAISE EXCEPTION 'Return the plan to Draft before editing it'; END IF;
   UPDATE project_budget_live.budgets SET document=doc,source_order_id=source_id,order_key=po_key,department_ids=ids,version=version+1,updated_at=clock_timestamp() WHERE id=p_id RETURNING * INTO saved;
  ELSE
   INSERT INTO project_budget_live.budgets(id,temporary_ref,source_order_id,order_key,department_ids,document) VALUES(p_id,ref,source_id,po_key,ids,doc) RETURNING * INTO saved;
  END IF;
  PERFORM project_budget_live.replace_keys(p_id,doc);
 ELSE
  IF p_action='submit' AND old.stage='draft' AND project_budget_live.all_allowed(current_ids,'edit') THEN
   IF NOT EXISTS(SELECT 1 FROM jsonb_each(old.document->'data'->'plan') j WHERE j.key<>'billing' AND jsonb_array_length(j.value)>0) THEN RAISE EXCEPTION 'Save planned costs before submitting'; END IF;
   UPDATE project_budget_live.budgets SET stage='submitted',submitted_by=auth.uid(),reviewed_by=NULL,approved_by=NULL WHERE id=p_id;
  ELSIF p_action='review' AND old.stage='submitted' AND auth.uid() IS DISTINCT FROM old.submitted_by AND project_budget_live.all_allowed(current_ids,'review') THEN
   UPDATE project_budget_live.budgets SET stage='reviewed',reviewed_by=auth.uid() WHERE id=p_id;
  ELSIF p_action='approve' AND old.stage='reviewed' AND auth.uid() IS DISTINCT FROM old.submitted_by AND auth.uid() IS DISTINCT FROM old.reviewed_by AND project_budget_live.all_allowed(current_ids,'approve') THEN
   UPDATE project_budget_live.budgets SET stage='approved',approved_by=auth.uid() WHERE id=p_id;
  ELSIF p_action='return' AND old.stage IN ('submitted','reviewed') AND (project_budget_live.all_allowed(current_ids,'review') OR project_budget_live.all_allowed(current_ids,'approve')) THEN
   UPDATE project_budget_live.budgets SET stage='draft',submitted_by=NULL,reviewed_by=NULL,approved_by=NULL WHERE id=p_id;
  ELSIF p_action='reopen' AND old.stage='approved' AND project_budget_live.all_allowed(current_ids,'approve') THEN
   UPDATE project_budget_live.budgets SET stage='draft',submitted_by=NULL,reviewed_by=NULL,approved_by=NULL WHERE id=p_id;
  ELSIF p_action='archive' AND old.stage='draft' AND project_budget_live.is_system_admin() THEN
   UPDATE project_budget_live.budgets SET stage='archived',source_order_id=NULL,order_key=NULL WHERE id=p_id;
   DELETE FROM project_budget_live.detail_keys WHERE budget_id=p_id;
  ELSE RAISE EXCEPTION 'This workflow action is not available to this user' USING ERRCODE='42501';
  END IF;
  UPDATE project_budget_live.budgets SET version=version+1,updated_at=clock_timestamp() WHERE id=p_id RETURNING * INTO saved;
 END IF;
 INSERT INTO project_budget_live.events(budget_id,version,action,snapshot) VALUES(p_id,saved.version,p_action,CASE WHEN p_action IN ('approve','archive') THEN saved.document END);
 RETURN project_budget_live.pack(saved);
END $$;
REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA project_budget_live FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.project_budget_catalog(), public.project_budget_list(uuid,integer), public.project_budget_action(uuid,int,text,jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.project_budget_catalog(), public.project_budget_list(uuid,integer), public.project_budget_action(uuid,int,text,jsonb) TO authenticated;

