-- Tagged training data is created on demand; applying this migration alone inserts no records.
CREATE SCHEMA training_demo;
REVOKE ALL ON SCHEMA training_demo FROM PUBLIC, anon, authenticated;
CREATE TABLE training_demo.batch(
 singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
 token uuid UNIQUE NOT NULL,
 department_id bigint NOT NULL,
 customer_id bigint NOT NULL,
 project_id bigint NOT NULL,
 order_id bigint NOT NULL,
 seed_budget uuid NOT NULL,
 seed_comparison bigint NOT NULL,
 supplier_ids bigint[] NOT NULL,
 item_ids bigint[] NOT NULL,
 item_codes text[] NOT NULL,
 created_by uuid NOT NULL,
 created_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE training_demo.batch ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON training_demo.batch FROM PUBLIC, anon, authenticated;

CREATE FUNCTION public.budget_v2_training_demo(p_action text DEFAULT 'status',p_department bigint DEFAULT NULL,p_batch uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $fn$
DECLARE
 me uuid:=auth.uid(); b training_demo.batch%ROWTYPE; d text; code text;
 tok uuid; prefix text; cid bigint; pid bigint; oid bigint; cmp bigint; bid uuid;
 sid bigint; iid bigint; csid bigint; sids bigint[]:='{}'; mids bigint[]:='{}'; lines bigint[]:='{}'; comps bigint[]; bids uuid[];
 codes text[]:='{}'; j int; k int; label text; a date; f date; e date; doc jsonb;
BEGIN
 IF me IS NULL OR NOT EXISTS(SELECT 1 FROM budget_v2.members m WHERE m.user_id=me AND m.active AND m.system_admin)
 OR EXISTS(SELECT 1 FROM auth.users u WHERE u.id=me AND u.raw_app_meta_data->>'workspace_first_login_pending'='true')
 THEN RAISE EXCEPTION 'System administrator access is required.' USING ERRCODE='42501'; END IF;
 IF p_action NOT IN ('status','create','delete') OR p_action IS NULL THEN RAISE EXCEPTION 'Invalid demo action'; END IF;
 IF p_action<>'status' THEN PERFORM pg_advisory_xact_lock(67096208); END IF;
 SELECT * INTO b FROM training_demo.batch;
 IF p_action='status' THEN
  IF b.token IS NULL THEN RETURN jsonb_build_object('active',false); END IF;
  RETURN jsonb_build_object('active',true,'token',b.token,'department',(SELECT name FROM budget_v2.departments WHERE id=b.department_id),'order',(SELECT order_number FROM budget_v2.orders WHERE id=b.order_id),'comparison',(SELECT comparison_no FROM budget_v2.pricing_comparisons WHERE id=b.seed_comparison),'createdAt',b.created_at,'budgets',(SELECT count(*) FROM project_budget_live.budgets WHERE source_order_id=b.order_id),'comparisons',(SELECT count(*) FROM budget_v2.pricing_comparisons WHERE target_order_id=b.order_id));
 END IF;
 IF p_action='create' THEN
  IF b.token IS NOT NULL THEN RAISE EXCEPTION 'There is already an active demo batch.'; END IF;
  SELECT name INTO d FROM budget_v2.departments WHERE id=p_department FOR KEY SHARE;
  IF d IS NULL THEN RAISE EXCEPTION 'Choose a training department.'; END IF;
  tok:=gen_random_uuid(); prefix:='DEMO-'||upper(substr(replace(tok::text,'-',''),1,10));
  a:=current_date-14; f:=current_date-2; e:=current_date+60;
  INSERT INTO budget_v2.customers(name) VALUES(prefix||' · Industrial Client') RETURNING id INTO cid;
  INSERT INTO budget_v2.department_customers(department_id,customer_id) VALUES(p_department,cid) ON CONFLICT DO NOTHING;
  INSERT INTO budget_v2.projects(name,department_id,customer_id,start_date,end_date,status) VALUES(prefix||' · Pump Station Retrofit',p_department,cid,a,e,'active') RETURNING id INTO pid;
  INSERT INTO budget_v2.project_departments(project_id,department_id) VALUES(pid,p_department) ON CONFLICT DO NOTHING;
  INSERT INTO budget_v2.orders(project_id,code,customer_id,primary_department_id,order_number,start_date,end_date,billing_type,contract_value)
   VALUES(pid,prefix,cid,p_department,prefix||'-PO',a,e,'milestones',120000) RETURNING id INTO oid;
  INSERT INTO budget_v2.order_departments(order_id,project_id,department_id) VALUES(oid,pid,p_department) ON CONFLICT DO NOTHING;
  doc:=jsonb_build_object('orderStatus','Purchase order received','po',prefix||'-PO','poDate',a,
   'customer',prefix||' · Industrial Client','project',prefix||' · Pump Station Retrofit','department',d,'type','Industrial Construction & Fabrication',
   'projectStart',a,'projectEnd',e,'advancePct',10,'retentionPct',5,'data',jsonb_build_object(
    'plan',jsonb_build_object(
     'materials',jsonb_build_array(jsonb_build_object('mode','Monthly','date',to_char(a,'YYYY-MM'),'amount',50000,'department',d,'class','Variable OPEX','item','Pump station piping')),
     'labor',jsonb_build_array(jsonb_build_object('mode','Monthly','date',to_char(a+30,'YYYY-MM'),'amount',30000,'department',d,'class','Variable OPEX','item','Installation labor')),
     'billing',jsonb_build_array(
      jsonb_build_object('kind','Advance expected','invoice',prefix||'-PLAN-ADV','date',a,'due',a+3,'gross',12000),
      jsonb_build_object('kind','Invoice','invoice',prefix||'-PLAN-01','date',f,'due',f+15,'gross',60000,'advance',6000,'hold',5,'retentionDue',e+30),
      jsonb_build_object('kind','Invoice','invoice',prefix||'-PLAN-02','date',e,'due',e+15,'gross',60000,'advance',6000,'hold',5,'retentionDue',e+30))),
    'actual',jsonb_build_object(
     'materials',jsonb_build_array(jsonb_build_object('mode','Monthly','date',to_char(a,'YYYY-MM'),'amount',33000,'department',d,'class','Variable OPEX','item','Piping delivered','source',prefix||'-COST-01')),
     'labor',jsonb_build_array(jsonb_build_object('mode','Monthly','date',to_char(f,'YYYY-MM'),'amount',16000,'department',d,'class','Variable OPEX','item','Installation labor','source',prefix||'-COST-02')),
     'billing',jsonb_build_array(
      jsonb_build_object('kind','Issued advance invoice','invoice',prefix||'-ADV','date',a,'gross',12000),
      jsonb_build_object('kind','Advance received','invoice',prefix||'-RCPT-ADV','link',prefix||'-ADV','date',a+3,'gross',12000),
      jsonb_build_object('kind','Issued invoice','invoice',prefix||'-INV-01','date',f,'gross',60000,'retentionAmount',3000,'retentionDue',e+30),
      jsonb_build_object('kind','Actual receipt','invoice',prefix||'-RCPT-01','link',prefix||'-INV-01','date',current_date,'gross',45000)))));
  PERFORM project_budget_live.validate_document(doc,ARRAY[p_department]);
  bid:=gen_random_uuid();
  INSERT INTO project_budget_live.budgets(id,temporary_ref,source_order_id,order_key,department_ids,document,created_by)
   VALUES(bid,'EST-'||upper(substr(replace(bid::text,'-',''),1,10)),oid,project_budget_live.norm(prefix||'-PO'),ARRAY[p_department],doc,me);
  INSERT INTO project_budget_live.events(budget_id,version,action,actor) VALUES(bid,1,'demo_seed',me);
  INSERT INTO budget_v2.pricing_comparisons(comparison_no,title,comparison_date,notes,target_order_id,created_by,project_id,customer_id,department_id,is_preliminary)
   VALUES(prefix||'-CMP',prefix||' · Pump station materials',current_date,'Training only. Do not send orders to suppliers or attach real documents.',oid,me,pid,cid,p_department,false) RETURNING id INTO cmp;
  FOR j IN 1..2 LOOP
   label:=prefix||CASE j WHEN 1 THEN ' · CPVC Pipe, 2 in' ELSE ' · Stainless Steel Flange, 2 in' END;
   codes:=array_append(codes,prefix||'-I'||j);
   INSERT INTO budget_v2.pricing_item_master(item_code,description,unit,created_by,updated_by) VALUES(codes[j],label,'Piece (PC)',me,me) RETURNING id INTO iid;
   mids:=array_append(mids,iid);
   INSERT INTO budget_v2.pricing_items(comparison_id,line_no,description,quantity,unit,item_code,target_department_id)
    VALUES(cmp,j,label,CASE j WHEN 1 THEN 120 ELSE 60 END,'Piece (PC)',codes[j],p_department) RETURNING id INTO iid;
   lines:=array_append(lines,iid);
  END LOOP;
  FOR j IN 1..2 LOOP
   label:=prefix||CASE j WHEN 1 THEN ' · Supplier A' ELSE ' · Supplier B' END;
   INSERT INTO budget_v2.pricing_suppliers(name,created_by,updated_by) VALUES(label,me,me) RETURNING id INTO sid;
   sids:=array_append(sids,sid);
   INSERT INTO budget_v2.pricing_comparison_suppliers(comparison_id,supplier_id,sort_order,supplier_name_snapshot,payment_terms,offer_valid_until,delivery_notes)
    VALUES(cmp,sid,j,label,CASE j WHEN 1 THEN '30 days' ELSE '45 days' END,current_date+30,CASE j WHEN 1 THEN '5 working days' ELSE '8 working days' END) RETURNING id INTO csid;
   FOR k IN 1..2 LOOP
    INSERT INTO budget_v2.pricing_offers(comparison_id,item_id,comparison_supplier_id,gross_unit_price_sar,created_by,price_note)
     VALUES(cmp,lines[k],csid,CASE WHEN j=1 AND k=1 THEN 105 WHEN j=1 THEN 215 WHEN k=1 THEN 111 ELSE 199 END,me,'Training quote');
   END LOOP;
  END LOOP;
  INSERT INTO training_demo.batch(token,department_id,customer_id,project_id,order_id,seed_budget,seed_comparison,supplier_ids,item_ids,item_codes,created_by)
   VALUES(tok,p_department,cid,pid,oid,bid,cmp,sids,mids,codes,me);
  RETURN public.budget_v2_training_demo('status');
 END IF;
 IF b.token IS NULL OR p_batch IS DISTINCT FROM b.token THEN RAISE EXCEPTION 'The demo batch changed. Refresh before deleting.'; END IF;
 -- Wait for existing edits, and prevent new references while validating the batch.
 PERFORM 1 FROM budget_v2.customers WHERE id=b.customer_id FOR UPDATE;
 PERFORM 1 FROM budget_v2.projects WHERE id=b.project_id FOR UPDATE;
 PERFORM 1 FROM budget_v2.orders WHERE id=b.order_id FOR UPDATE;
 PERFORM 1 FROM budget_v2.pricing_suppliers WHERE id=ANY(b.supplier_ids) FOR UPDATE;
 PERFORM 1 FROM budget_v2.pricing_item_master WHERE id=ANY(b.item_ids) FOR UPDATE;
 PERFORM 1 FROM budget_v2.pricing_comparisons WHERE target_order_id=b.order_id OR id=b.seed_comparison FOR UPDATE;
 SELECT coalesce(array_agg(id),'{}'::bigint[]) INTO comps FROM budget_v2.pricing_comparisons WHERE target_order_id=b.order_id OR id=b.seed_comparison;
 PERFORM 1 FROM project_budget_live.budgets WHERE source_order_id=b.order_id OR id=b.seed_budget FOR UPDATE;
 SELECT coalesce(array_agg(id),'{}'::uuid[]) INTO bids FROM project_budget_live.budgets WHERE source_order_id=b.order_id OR id=b.seed_budget;
 IF EXISTS(SELECT 1 FROM budget_v2.orders WHERE id<>b.order_id AND (project_id=b.project_id OR customer_id=b.customer_id))
 OR EXISTS(SELECT 1 FROM budget_v2.projects WHERE id<>b.project_id AND customer_id=b.customer_id)
 OR EXISTS(SELECT 1 FROM budget_v2.pricing_comparisons WHERE (project_id=b.project_id OR customer_id=b.customer_id) AND NOT id=ANY(comps))
 OR EXISTS(SELECT 1 FROM budget_v2.pricing_comparisons WHERE id=ANY(comps) AND (target_order_id IS DISTINCT FROM b.order_id OR project_id IS DISTINCT FROM b.project_id OR customer_id IS DISTINCT FROM b.customer_id OR is_preliminary))
 OR EXISTS(SELECT 1 FROM project_budget_live.budgets WHERE id=ANY(bids) AND ((source_order_id IS NOT NULL AND source_order_id<>b.order_id) OR NOT department_ids <@ ARRAY[b.department_id]))
 OR EXISTS(SELECT 1 FROM budget_v2.pricing_comparison_suppliers WHERE supplier_id=ANY(b.supplier_ids) AND NOT comparison_id=ANY(comps))
 OR EXISTS(SELECT 1 FROM budget_v2.pricing_items WHERE item_code=ANY(b.item_codes) AND NOT comparison_id=ANY(comps))
 OR EXISTS(SELECT 1 FROM budget_v2.pricing_historical_purchases WHERE supplier_id=ANY(b.supplier_ids) OR item_id=ANY(b.item_ids))
 OR EXISTS(SELECT 1 FROM budget_v2.pricing_budget_links WHERE comparison_id=ANY(comps) AND (order_id IS DISTINCT FROM b.order_id OR project_id IS DISTINCT FROM b.project_id))
 OR EXISTS(SELECT 1 FROM budget_v2.costs WHERE project_id=b.project_id AND order_id<>b.order_id)
 OR EXISTS(SELECT 1 FROM budget_v2.budget_changes WHERE project_id=b.project_id AND order_id<>b.order_id)
 THEN RAISE EXCEPTION 'Demo data is linked outside its training batch. Nothing was deleted.'; END IF;
 IF EXISTS (SELECT 1 FROM budget_v2.pricing_comparison_suppliers WHERE comparison_id=ANY(comps) AND (nullif(quote_file_path,'') IS NOT NULL OR nullif(quote_attachment_path,'') IS NOT NULL))
 THEN RAISE EXCEPTION 'Remove attachments from the demo comparison before deleting the batch. Nothing was deleted.'; END IF;
 DELETE FROM project_budget_live.events WHERE budget_id=ANY(bids);
 DELETE FROM project_budget_live.detail_keys WHERE budget_id=ANY(bids);
 DELETE FROM project_budget_live.budgets WHERE id=ANY(bids);
 DELETE FROM budget_v2.pricing_ui_drafts WHERE split_part(draft_key,':',1) IN ('preliminary','legacy','workflow','project-review') AND split_part(draft_key,':',2)=ANY(ARRAY(SELECT unnest(comps)::text));
 DELETE FROM budget_v2.pricing_line_route_events WHERE item_id IN (SELECT item_id FROM budget_v2.pricing_line_routes WHERE comparison_id=ANY(comps));
 DELETE FROM budget_v2.pricing_line_routes WHERE comparison_id=ANY(comps);
 DELETE FROM budget_v2.pricing_comparison_revisions WHERE comparison_id=ANY(comps);
 DELETE FROM budget_v2.pricing_comparisons WHERE id=ANY(comps);
 DELETE FROM budget_v2.costs WHERE project_id=b.project_id AND order_id=b.order_id;
 DELETE FROM budget_v2.budget_changes WHERE project_id=b.project_id AND order_id=b.order_id;
 DELETE FROM budget_v2.budget_versions WHERE project_id=b.project_id;
 DELETE FROM budget_v2.order_departments WHERE order_id=b.order_id AND project_id=b.project_id;
 DELETE FROM budget_v2.orders WHERE id=b.order_id;
 DELETE FROM budget_v2.project_departments WHERE project_id=b.project_id;
 DELETE FROM budget_v2.projects WHERE id=b.project_id;
 DELETE FROM budget_v2.department_customers WHERE customer_id=b.customer_id;
 DELETE FROM budget_v2.customers WHERE id=b.customer_id;
 DELETE FROM budget_v2.pricing_suppliers WHERE id=ANY(b.supplier_ids);
 DELETE FROM budget_v2.pricing_item_master WHERE id=ANY(b.item_ids);
 DELETE FROM training_demo.batch WHERE token=b.token;
 RETURN jsonb_build_object('active',false,'deleted',true,'budgets',cardinality(bids),'comparisons',cardinality(comps));
END $fn$;
REVOKE ALL ON FUNCTION public.budget_v2_training_demo(text,bigint,uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.budget_v2_training_demo(text,bigint,uuid) TO authenticated;
