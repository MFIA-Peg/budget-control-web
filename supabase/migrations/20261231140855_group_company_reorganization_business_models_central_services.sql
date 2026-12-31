BEGIN;
-- Confirmed company reorganization. Existing IDs and financial amounts are preserved.
SET LOCAL lock_timeout='5s';
SET LOCAL statement_timeout='60s';

CREATE TABLE workspace_org_private.company_business_profile (
 company_id uuid PRIMARY KEY REFERENCES pras_private.companies(id),
 business_model text NOT NULL CHECK (business_model IN ('project_based','direct_sales','mixed')),
 service_company_id uuid REFERENCES pras_private.companies(id),
 service_anchor_department_id bigint,
 CHECK ((service_company_id IS NULL)=(service_anchor_department_id IS NULL)),
 CHECK (service_company_id IS NULL OR service_company_id<>company_id),
 FOREIGN KEY (company_id,service_anchor_department_id)
 REFERENCES workspace_org_private.company_departments(company_id,shared_department_id)
);
ALTER TABLE workspace_org_private.company_business_profile ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON workspace_org_private.company_business_profile FROM PUBLIC,anon,authenticated;
CREATE TABLE workspace_org_private.department_cost_centers (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), company_id uuid NOT NULL,
 department_id bigint NOT NULL, code text NOT NULL CHECK(length(code) BETWEEN 1 AND 60),
 name text NOT NULL CHECK(length(name) BETWEEN 1 AND 150),
 UNIQUE(company_id,department_id,code), UNIQUE(company_id,department_id,name),
 FOREIGN KEY (company_id,department_id) REFERENCES workspace_org_private.company_departments(company_id,shared_department_id)
);
ALTER TABLE workspace_org_private.department_cost_centers ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON workspace_org_private.department_cost_centers FROM PUBLIC,anon,authenticated;


-- Private, transactionally consistent reorganization audit. Never export business data into source control.
CREATE TABLE workspace_org_private.company_reorganization_audit (
 event_id text PRIMARY KEY, occurred_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 original_structure jsonb NOT NULL
);
ALTER TABLE workspace_org_private.company_reorganization_audit ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON workspace_org_private.company_reorganization_audit FROM PUBLIC,anon,authenticated;

CREATE TEMP TABLE reorg_move(shared_id bigint PRIMARY KEY, company_code text NOT NULL, native_id bigint, target_company uuid) ON COMMIT DROP;
INSERT INTO reorg_move(shared_id,company_code) SELECT d.id,x.company_code FROM (VALUES ('003','GIE'),('006','TS'),('009','PORTO'),('011','MAG'),('014','MAG'),('005','PEI-OMAN')) x(department_code,company_code) JOIN budget_v2.departments d ON d.code=x.department_code;

DO $reorg$
DECLARE peg uuid; actor uuid; n bigint; old_center uuid; src record; new_shared bigint; new_native bigint; mag uuid;
BEGIN
 SELECT id INTO STRICT peg FROM pras_private.companies WHERE code='PEG';
 SELECT member INTO STRICT actor FROM workspace_org_private.finance_solo_grants WHERE company_id=peg AND enabled;
 UPDATE pg_temp.reorg_move m SET native_id=d.id FROM pras_private.departments d WHERE d.shared_id=m.shared_id;
 IF EXISTS(SELECT 1 FROM pg_temp.reorg_move WHERE native_id IS NULL) OR
    (SELECT count(*) FROM workspace_org_private.company_departments x JOIN pg_temp.reorg_move m ON m.shared_id=x.shared_department_id WHERE x.company_id=peg)<>6
 THEN RAISE EXCEPTION 'Original organization changed'; END IF;
 -- Do not relabel any settled or pending financial transactions as another legal company.
 IF EXISTS(SELECT 1 FROM project_budget_live.erp_import_batch)
 OR EXISTS(SELECT 1 FROM project_budget_live.annual_baseline a JOIN pg_temp.reorg_move m ON m.shared_id=a.department_id)
 OR EXISTS(SELECT 1 FROM project_budget_live.annual_plan a JOIN pg_temp.reorg_move m ON m.shared_id=a.department_id)
 OR EXISTS(SELECT 1 FROM project_budget_live.annual_target a JOIN pg_temp.reorg_move m ON m.shared_id=a.department_id)
 OR EXISTS(SELECT 1 FROM project_budget_live.master_nonproject_amounts a JOIN pg_temp.reorg_move m ON m.shared_id=a.department_id)
 OR EXISTS(SELECT 1 FROM project_budget_live.budget_recycle_bin)
 OR EXISTS(SELECT 1 FROM project_budget_live.budgets b JOIN pg_temp.reorg_move m ON m.shared_id=b.workflow_owner_department_id WHERE b.stage<>'draft' OR b.workflow_company_id<>peg OR b.department_ids<>ARRAY[m.shared_id]::bigint[])
 OR EXISTS(SELECT 1 FROM budget_v2.pricing_comparisons b JOIN pg_temp.reorg_move m ON m.shared_id=b.department_id)
 OR EXISTS(SELECT 1 FROM pras_private.native_cash_requests a JOIN pg_temp.reorg_move m ON m.native_id IN(a.department_id,a.origin_department_id))
 OR EXISTS(SELECT 1 FROM pras_private.payment_drafts a JOIN pg_temp.reorg_move m ON m.native_id IN(a.origin_department_id,a.charged_department_id))
 OR EXISTS(SELECT 1 FROM pras_private.payment_drafts a JOIN pras_private.cost_centers cc ON cc.id=a.cost_center_id JOIN pg_temp.reorg_move m ON m.native_id=cc.department_id WHERE a.native_company_id IS NOT NULL OR EXISTS(SELECT 1 FROM pras_private.payment_request_submissions q WHERE q.draft_id=a.id))
 OR EXISTS(SELECT 1 FROM pras_private.cash_batches a JOIN pras_private.cost_centers cc ON cc.id=a.center_id JOIN pg_temp.reorg_move m ON m.native_id=cc.department_id)
 OR EXISTS(SELECT 1 FROM pras_private.payment_monthly_limits a JOIN pras_private.cost_centers cc ON cc.id=a.cost_center_id JOIN pg_temp.reorg_move m ON m.native_id=cc.department_id)
 OR EXISTS(SELECT 1 FROM pras_private.department_payment_budgets a JOIN pg_temp.reorg_move m ON m.native_id=a.department_id)
 OR EXISTS(SELECT 1 FROM pras_private.cash_funding_requests a JOIN pg_temp.reorg_move m ON m.native_id=a.department_id)
 OR EXISTS(SELECT 1 FROM project_budget_live.master_requests a JOIN pg_temp.reorg_move m ON m.shared_id=a.department_id WHERE a.state NOT IN ('approved','rejected'))
 OR EXISTS(SELECT 1 FROM budget_v2.orders o JOIN pg_temp.reorg_move m ON m.shared_id=o.primary_department_id WHERE o.closed_at IS NOT NULL OR cardinality(o.secondary_department_ids)>0)
 THEN RAISE EXCEPTION 'Financial or multi-department records require reconciliation before organization change'; END IF;

 INSERT INTO workspace_org_private.company_reorganization_audit(event_id,original_structure)
 SELECT '2026-12-31-group-split',jsonb_build_object(
 'department_membership',(SELECT jsonb_agg(to_jsonb(l)) FROM workspace_org_private.company_departments l JOIN pg_temp.reorg_move m ON m.shared_id=l.shared_department_id WHERE l.company_id=peg),
 'department_names',(SELECT jsonb_agg(to_jsonb(d)) FROM budget_v2.departments d JOIN pg_temp.reorg_move m ON m.shared_id=d.id),
 'payment_memberships',(SELECT jsonb_agg(to_jsonb(l)) FROM pras_private.payment_company_departments l JOIN pg_temp.reorg_move m ON m.native_id=l.department_id WHERE l.company_id=peg),
 'legacy_unsubmitted_payment_drafts',(SELECT jsonb_agg(a.id) FROM pras_private.payment_drafts a JOIN pras_private.cost_centers cc ON cc.id=a.cost_center_id JOIN pg_temp.reorg_move m ON m.native_id=cc.department_id),
 'native_cost_centers',(SELECT jsonb_agg(to_jsonb(l)) FROM pras_private.cost_centers l JOIN pg_temp.reorg_move m ON m.native_id=l.department_id WHERE l.company_id=peg),
 'home_organization',(SELECT jsonb_agg(to_jsonb(l)) FROM workspace_org_private.employee_home_org l JOIN pg_temp.reorg_move m ON m.shared_id=l.shared_department_id WHERE l.company_id=peg),
 'central_nodes',(SELECT jsonb_agg(to_jsonb(l)) FROM pras_private.central_nodes l JOIN pg_temp.reorg_move m ON m.native_id::text=split_part(l.path,'/',2) WHERE split_part(l.path,'/',1)=peg::text),
 'pricing_grants',(SELECT jsonb_agg(to_jsonb(l)) FROM workspace_org_private.pricing_assignment_grants l JOIN pg_temp.reorg_move m ON m.shared_id=l.shared_department_id WHERE l.company_id=peg),
 'drafts',(SELECT jsonb_agg(jsonb_build_object('id',b.id,'version',b.version,'stage',b.stage,'companyId',b.document->'companyId','companyName',b.document->'companyName','referenceCompanyName',b.document->'referenceCompanyName','workflow_company_id',b.workflow_company_id,'content_hash',md5((b.document-'companyId'-'companyName'-'referenceCompanyName')::text))) FROM project_budget_live.budgets b JOIN pg_temp.reorg_move m ON m.shared_id=b.workflow_owner_department_id),
 'mapping_before',(SELECT jsonb_agg(to_jsonb(l)) FROM project_budget_live.erp_mapping l WHERE l.company_id=peg AND l.kind='department'),
 'project_enrollment',(SELECT jsonb_agg(to_jsonb(l)) FROM workspace_org_private.shared_project_company_enrollment l WHERE l.company_id=peg));

 INSERT INTO pras_private.companies(code,name) VALUES
 ('GIE','Fabrication [GIE]'),('TS','Technical Solutions'),('PORTO','Porto Reviara'),('MAG','Mohammed AlGhawi Est'),('PEI-OMAN','PEI Oman');
 UPDATE pg_temp.reorg_move m SET target_company=c.id FROM pras_private.companies c WHERE c.code=m.company_code;
 SELECT id INTO STRICT mag FROM pras_private.companies WHERE code='MAG';

 -- Native and shared department IDs are deliberately retained (no duplicate projects).
 INSERT INTO workspace_org_private.company_departments(company_id,shared_department_id)
 SELECT target_company,shared_id FROM pg_temp.reorg_move;
 INSERT INTO pras_private.payment_company_departments(company_id,department_id,active)
 SELECT target_company,native_id,true FROM pg_temp.reorg_move;
 -- Re-parent home/explicit permissions. Company-level ancestors move only where there is a translated departmental node.
 INSERT INTO pras_private.central_nodes(member,path,changed_by)
 SELECT DISTINCT parent.member,m.target_company::text,parent.changed_by FROM pras_private.central_nodes parent
 JOIN pras_private.central_nodes child ON child.member=parent.member AND split_part(child.path,'/',1)=peg::text
 JOIN pg_temp.reorg_move m ON m.native_id::text=split_part(child.path,'/',2)
 WHERE parent.path=peg::text ON CONFLICT DO NOTHING;
 UPDATE pras_private.central_nodes x SET path=m.target_company::text||substr(x.path,length(peg::text)+1)
 FROM pg_temp.reorg_move m WHERE split_part(x.path,'/',1)=peg::text AND split_part(x.path,'/',2)=m.native_id::text;
 UPDATE workspace_org_private.pricing_assignment_grants x SET company_id=m.target_company FROM pg_temp.reorg_move m
 WHERE x.company_id=peg AND x.shared_department_id=m.shared_id;
 UPDATE workspace_org_private.employee_home_org x SET company_id=m.target_company FROM pg_temp.reorg_move m
 WHERE x.company_id=peg AND x.shared_department_id=m.shared_id;
 UPDATE pras_private.requester_departments x SET company_id=m.target_company FROM pg_temp.reorg_move m
 WHERE x.company_id=peg AND x.department_id=m.native_id;
 UPDATE pras_private.functional_assignments x SET company_id=m.target_company FROM pg_temp.reorg_move m
 WHERE x.company_id=peg AND x.department_id=m.native_id AND x.unit_id IS NULL;
 UPDATE workspace_org_private.shared_project_department_definition x SET company_id=m.target_company FROM pg_temp.reorg_move m
 WHERE x.company_id=peg AND x.primary_department_id=m.shared_id;
 UPDATE workspace_org_private.shared_project_company_enrollment x SET company_id=m.target_company FROM pg_temp.reorg_move m
 WHERE x.company_id=peg AND EXISTS(SELECT 1 FROM budget_v2.project_departments d WHERE d.project_id=x.project_id AND d.department_id=m.shared_id)
 AND NOT EXISTS(SELECT 1 FROM budget_v2.project_departments d WHERE d.project_id=x.project_id AND d.department_id<>m.shared_id);
 UPDATE pras_private.functional_assignments x SET company_id=m.target_company FROM pg_temp.reorg_move m
 WHERE x.company_id=peg AND x.unit_id IS NULL AND EXISTS(SELECT 1 FROM pras_private.payment_company_projects p WHERE p.company_id=peg AND p.project_id=x.project_id AND p.department_id=m.native_id);
 UPDATE pras_private.payment_company_projects x SET company_id=m.target_company FROM pg_temp.reorg_move m
 WHERE x.company_id=peg AND x.department_id=m.native_id;
 DELETE FROM pras_private.payment_company_departments l USING pg_temp.reorg_move m WHERE l.company_id=peg AND l.department_id=m.native_id;
 DELETE FROM workspace_org_private.company_departments l USING pg_temp.reorg_move m WHERE l.company_id=peg AND l.shared_department_id=m.shared_id;

 UPDATE budget_v2.departments SET name='Porto Reviara Jubai' WHERE code='009';
 UPDATE pras_private.departments SET name='Porto Reviara Jubai' WHERE shared_id=(SELECT id FROM budget_v2.departments WHERE code='009');
 FOR src IN SELECT * FROM (VALUES ('OMANI-SW','Omani Sweets'),('AGRIC','Agriculture')) s(code,name) LOOP
  INSERT INTO budget_v2.departments(code,name) VALUES(src.code,src.name) RETURNING id INTO new_shared;
  INSERT INTO pras_private.departments(code,name,shared_id) VALUES(src.code,src.name,new_shared) RETURNING id INTO new_native;
  INSERT INTO workspace_org_private.company_departments VALUES(mag,new_shared);
  INSERT INTO pras_private.payment_company_departments VALUES(mag,new_native,true);
 END LOOP;

 INSERT INTO workspace_org_private.company_business_profile(company_id,business_model,service_company_id,service_anchor_department_id)
 SELECT peg,'mixed',NULL,NULL UNION ALL
 SELECT c.id,CASE WHEN c.code IN ('PORTO','MAG') THEN 'direct_sales' ELSE 'mixed' END,peg,m.shared_id
 FROM pras_private.companies c JOIN pg_temp.reorg_move m ON c.id=m.target_company
 WHERE m.shared_id<>(SELECT id FROM budget_v2.departments WHERE code='014');

 -- Known analytical centers: no operational department copies, no assignment of projects to them.
 INSERT INTO workspace_org_private.department_cost_centers(company_id,department_id,code,name)
 SELECT m.target_company,m.shared_id,s.code,s.name
 FROM (VALUES ('003','GIE-WORKSHOP','Workshop'),('003','GIE-SITE','Site Operation'),
 ('006','TS-WORKSHOP','Workshop'),('006','TS-SITE','Site Operation'),
 ('009','PR-COFE','Cofe Bar'),('009','PR-SWEETS','Sweets Kitchen'),('009','PR-MAIN','Main Kitchen'),('009','PR-SHISHA','Shisha')) s(dep,code,name)
 JOIN budget_v2.departments d ON d.code=s.dep JOIN pg_temp.reorg_move m ON m.shared_id=d.id;

 -- The open draft retains its ID/content; only the owner company display and workflow scope change.
 INSERT INTO project_budget_live.cost_category_catalog(company_id,category_key,label,basis,enabled,sort_rank,updated_by)
 SELECT p.company_id,k.category_key,k.label,k.basis,k.enabled,k.sort_rank,k.updated_by
 FROM workspace_org_private.company_business_profile p CROSS JOIN project_budget_live.cost_category_catalog k
 WHERE p.service_company_id=peg AND k.company_id=peg;
 UPDATE project_budget_live.budgets b SET workflow_company_id=m.target_company,
 document=b.document||jsonb_build_object('companyId',m.target_company::text,'companyName',c.name,'referenceCompanyName',c.name),
 version=b.version+1,updated_at=clock_timestamp()
 FROM pg_temp.reorg_move m JOIN pras_private.companies c ON c.id=m.target_company
 WHERE b.workflow_company_id=peg AND b.workflow_owner_department_id=m.shared_id;

 -- Move only confirmed department-source aliases. Account classifications are copied as exact code+name mappings;
 -- no source-company alias is invented and no imported financial data exists to move.
 INSERT INTO project_budget_live.erp_mapping(company_id,kind,code,name,target,changed_by)
 SELECT p.company_id,k.kind,k.code,k.name,k.target,k.changed_by
 FROM workspace_org_private.company_business_profile p CROSS JOIN project_budget_live.erp_mapping k
 WHERE p.service_company_id=peg AND k.company_id=peg AND (k.kind IN ('account','main_account') OR (k.kind='project' AND k.target->>'scope' IN ('source','department') AND k.target->>'project_id' IS NULL));
 INSERT INTO project_budget_live.sales_revenue_account(company_id,code,name,kind,category,expense_flag,enabled)
 SELECT p.company_id,k.code,k.name,k.kind,k.category,k.expense_flag,k.enabled
 FROM workspace_org_private.company_business_profile p CROSS JOIN project_budget_live.sales_revenue_account k
 WHERE p.service_company_id=peg AND k.company_id=peg;
 UPDATE project_budget_live.erp_mapping k SET company_id=m.target_company
 FROM pg_temp.reorg_move m WHERE k.company_id=peg AND k.kind='department' AND k.target->>'department_id'=m.shared_id::text;
 UPDATE project_budget_live.erp_mapping k SET target=jsonb_set(k.target,'{department_id}',to_jsonb(d.id))
 FROM budget_v2.departments d WHERE k.company_id=mag AND k.kind='department' AND k.code='000012' AND d.code='OMANI-SW';
 INSERT INTO project_budget_live.erp_map_revision(company_id,version)
 SELECT company_id,1 FROM workspace_org_private.company_business_profile WHERE service_company_id=peg;
 UPDATE project_budget_live.erp_map_revision SET version=version+1 WHERE company_id=peg;
END $reorg$;
CREATE OR REPLACE VIEW pras_private.central_centers AS
 SELECT DISTINCT c.id AS company_id,c.name AS company,d.id::text AS department_id,sd.name AS department
 FROM budget_v2.shared_companies c JOIN pras_private.cost_centers cc ON cc.company_id=c.id
 JOIN pras_private.departments d ON d.id=cc.department_id
 JOIN budget_v2.departments sd ON sd.id=d.shared_id
 JOIN workspace_org_private.company_departments l ON l.company_id=c.id AND l.shared_department_id=sd.id;

CREATE OR REPLACE VIEW pras_private.central_portal_departments AS
SELECT DISTINCT c.company_id,
    c.company,
    c.department_id,
    c.department,
    p.key AS portal
   FROM (pras_private.central_centers c
     CROSS JOIN jsonb_each((pras_private.central_catalog() -> 'catalog'::text)) p(key, value))
  WHERE (p.key <> 'pras'::text)
UNION
 SELECT co.id AS company_id,
    co.name AS company,
    (d.id)::text AS department_id,
    d.name AS department,
    'pras'::text AS portal
   FROM ((pras_private.payment_company_departments pd
     JOIN pras_private.companies co ON ((co.id = pd.company_id)))
     JOIN pras_private.departments d ON ((d.id = pd.department_id)))
  WHERE pd.active
UNION
 SELECT l.company_id,
    co.name AS company,
    (d.id)::text AS department_id,
    sd.name AS department,
    'budget'::text AS portal
   FROM (((workspace_org_private.company_departments l
     JOIN budget_v2.shared_companies co ON ((co.id = l.company_id)))
     JOIN budget_v2.departments sd ON ((sd.id = l.shared_department_id)))
     JOIN pras_private.departments d ON ((d.shared_id = l.shared_department_id)))
  WHERE ((NOT (EXISTS ( SELECT 1
           FROM pras_private.departments x
          WHERE ((x.shared_id = d.shared_id) AND (x.id <> d.id))))));

CREATE OR REPLACE FUNCTION project_budget_live.workflow_company_department(p_company uuid,p_purpose text)
RETURNS bigint LANGUAGE sql STABLE SET search_path='' AS $fn$
 SELECT coalesce(
  (SELECT p.service_anchor_department_id FROM workspace_org_private.company_business_profile p WHERE p.company_id=p_company AND p.service_company_id IS NOT NULL AND p_purpose IN ('finance','procurement')),
  (SELECT CASE WHEN count(*)=1 THEN min(s.shared_department_id) END FROM workspace_org_private.company_departments s JOIN budget_v2.departments d ON d.id=s.shared_department_id WHERE s.company_id=p_company AND ((p_purpose='procurement' AND lower(btrim(d.name))='procurement') OR (p_purpose='finance' AND lower(btrim(d.name)) IN ('finance','financial')))))
$fn$;

CREATE VIEW workspace_org_private.group_central_local AS
WITH verified_solo AS MATERIALIZED (
         SELECT g.member,
            g.company_id
           FROM workspace_org_private.finance_solo_grants g
          WHERE (g.enabled AND (g.member = ( SELECT auth.uid() AS uid)) AND workspace_org_private.finance_solo_allowed(g.company_id, g.member))
        ), manual AS (
         SELECT n.member,
            n.path,
            (split_part(n.path, '/'::text, 1))::uuid AS company_id,
            split_part(n.path, '/'::text, 2) AS department_id,
            split_part(n.path, '/'::text, 3) AS portal
           FROM ((pras_private.central_nodes n
             JOIN pras_private.central_paths p USING (path))
             JOIN budget_v2.members m ON ((m.user_id = n.member)))
          WHERE ((p.depth = 5) AND m.active AND (NOT m.system_admin) AND (m.removed_at IS NULL) AND (NOT (EXISTS ( SELECT
                   FROM generate_series(1, 4) i(i)
                  WHERE (NOT (EXISTS ( SELECT
                           FROM pras_private.central_nodes b
                          WHERE ((b.member = n.member) AND (b.path = array_to_string((string_to_array(n.path, '/'::text))[1:i.i], '/'::text))))))))))
        ), controller_scope AS MATERIALIZED (
         SELECT DISTINCT m.member,
            m.company_id
           FROM ((manual m
             JOIN workspace_org_private.employee_home_org h ON (((h.user_id = m.member) AND (h.company_id = m.company_id))))
             JOIN pras_private.departments hd ON ((((hd.id)::text = m.department_id) AND (hd.shared_id = h.shared_department_id))))
          WHERE ((m.portal = 'budget'::text) AND (split_part(m.path, '/'::text, 4) = 'controller'::text) AND (split_part(m.path, '/'::text, 5) = 'manage_company'::text))
        )
 SELECT m.member,
    m.path,
    m.company_id,
    m.department_id,
    m.portal
   FROM manual m
  WHERE (((m.portal <> 'budget'::text) OR (split_part(m.path, '/'::text, 4) <> 'controller'::text) OR (EXISTS ( SELECT
           FROM controller_scope x
          WHERE ((x.member = m.member) AND (x.company_id = m.company_id))))) AND (NOT ((m.portal = 'pras'::text) AND (split_part(m.path, '/'::text, 4) = ANY (ARRAY['finance'::text, 'final'::text])) AND (EXISTS ( SELECT 1
           FROM pras_private.master_user_grants g
          WHERE ((g.member = m.member) AND g.enabled))))) AND (NOT ((m.portal = 'budget'::text) AND (split_part(m.path, '/'::text, 4) = 'approver'::text) AND (EXISTS ( SELECT 1
           FROM workspace_org_private.operational_master_portal_scope x
          WHERE ((x.member = m.member) AND (x.company_id = m.company_id)))))))
UNION
 SELECT g.member,
    (((((((c.company_id)::text || '/'::text) || (c.department_id)::text) || '/pras/'::text) || leaf.role_code) || '/'::text) || leaf.permission_code) AS path,
    c.company_id,
    (c.department_id)::text AS department_id,
    'pras'::text AS portal
   FROM (((pras_private.master_user_grants g
     JOIN budget_v2.members m ON ((m.user_id = g.member)))
     CROSS JOIN pras_private.payment_company_departments c)
     CROSS JOIN ( VALUES ('creator'::text,'add'::text), ('creator'::text,'edit'::text), ('creator'::text,'delete'::text), ('manager'::text,'review'::text), ('project'::text,'review'::text), ('bank'::text,'upload'::text), ('bank'::text,'proof'::text), ('treasury'::text,'add'::text), ('treasury'::text,'edit'::text), ('cash'::text,'add'::text), ('cash'::text,'edit'::text), ('cash'::text,'delete'::text), ('accounting'::text,'post'::text), ('report'::text,'read'::text), ('report'::text,'export'::text)) leaf(role_code, permission_code))
  WHERE (g.enabled AND m.active AND (NOT m.system_admin) AND (NOT COALESCE(m.finance_admin, false)) AND (m.removed_at IS NULL) AND c.active)
UNION
 SELECT g.member,
    p.path,
    c.company_id,
    c.department_id,
    c.portal
   FROM (((((workspace_org_private.operational_master_portal_scope g
     JOIN pras_private.central_portal_departments c ON (((c.company_id = g.company_id) AND (c.portal = 'budget'::text))))
     JOIN workspace_org_private.company_departments cd ON ((cd.company_id = c.company_id)))
     JOIN pras_private.departments d ON ((((d.id)::text = c.department_id) AND (d.shared_id = cd.shared_department_id))))
     CROSS JOIN ( VALUES ('entry'::text,'add'::text), ('entry'::text,'edit'::text), ('entry'::text,'submit'::text), ('reviewer'::text,'review'::text), ('reviewer'::text,'return'::text), ('procurement_manager'::text,'review_second'::text), ('procurement_manager'::text,'return'::text), ('report'::text,'read'::text), ('report'::text,'export'::text), ('actuals'::text,'enter'::text)) duty(role_code, permission_code))
     JOIN pras_private.central_paths p ON (((p.path = concat_ws('/'::text, c.company_id, c.department_id, 'budget', duty.role_code, duty.permission_code)) AND (p.depth = 5))))
UNION
 SELECT g.member,
    p.path,
    c.company_id,
    c.department_id,
    c.portal
   FROM ((verified_solo g
     JOIN pras_private.central_portal_departments c ON (((c.company_id = g.company_id) AND (c.portal = ANY (ARRAY['budget'::text, 'pras'::text])))))
     JOIN pras_private.central_paths p ON (((p.depth = 5) AND (split_part(p.path, '/'::text, 1) = (g.company_id)::text) AND (split_part(p.path, '/'::text, 2) = c.department_id) AND (split_part(p.path, '/'::text, 3) = c.portal) AND (split_part(p.path, '/'::text, 4) <> 'controller'::text))))
UNION
 SELECT g.member,
    p.path,
    c.company_id,
    c.department_id,
    c.portal
   FROM (((((controller_scope g
     JOIN pras_private.central_portal_departments c ON (((c.company_id = g.company_id) AND (c.portal = 'budget'::text))))
     JOIN pras_private.departments d ON (((d.id)::text = c.department_id)))
     JOIN workspace_org_private.company_departments cd ON (((cd.company_id = g.company_id) AND (cd.shared_department_id = d.shared_id))))
     CROSS JOIN ( VALUES ('entry'::text,'add'::text), ('entry'::text,'edit'::text), ('entry'::text,'submit'::text), ('actuals'::text,'enter'::text), ('report'::text,'request_comparison'::text), ('report'::text,'department_comparison'::text), ('report'::text,'customer_comparison'::text), ('report'::text,'project_comparison'::text), ('report'::text,'company_comparison'::text)) duty(role_code, permission_code))
     JOIN pras_private.central_paths p ON (((p.depth = 5) AND (p.path = concat_ws('/'::text, c.company_id, c.department_id, 'budget', duty.role_code, duty.permission_code)))));

REVOKE ALL ON workspace_org_private.group_central_local FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE VIEW pras_private.central_effective AS
 SELECT member,path,company_id,department_id,portal FROM workspace_org_private.group_central_local
 UNION
 SELECT e.member,concat_ws('/',p.company_id,d.id,e.portal,CASE WHEN e.portal='pras' AND split_part(e.path,'/',4)='manager' AND source.shared_id=project_budget_live.workflow_company_department(e.company_id,'procurement') THEN 'procurement' ELSE split_part(e.path,'/',4) END,split_part(e.path,'/',5)),p.company_id,d.id::text,e.portal
 FROM workspace_org_private.group_central_local e
 JOIN workspace_org_private.company_business_profile p ON p.service_company_id=e.company_id
 JOIN pras_private.departments source ON source.id::text=e.department_id
 JOIN workspace_org_private.company_departments l ON l.company_id=p.company_id
 JOIN pras_private.departments d ON d.shared_id=l.shared_department_id
 JOIN pras_private.central_paths valid ON valid.depth=5 AND valid.path=concat_ws('/',p.company_id,d.id,e.portal,CASE WHEN e.portal='pras' AND split_part(e.path,'/',4)='manager' AND source.shared_id=project_budget_live.workflow_company_department(e.company_id,'procurement') THEN 'procurement' ELSE split_part(e.path,'/',4) END,split_part(e.path,'/',5))
 WHERE
 (source.shared_id=project_budget_live.workflow_company_department(e.company_id,'finance') AND
   ((e.portal='budget' AND split_part(e.path,'/',4) IN ('entry','approver','actuals','report')) OR
    (e.portal='pras' AND split_part(e.path,'/',4) IN ('finance','bank','treasury','accounting','report'))))
 OR
 (source.shared_id=project_budget_live.workflow_company_department(e.company_id,'procurement') AND
   ((e.portal='budget' AND split_part(e.path,'/',4) IN ('controller','entry','procurement_manager','actuals','report')) OR
    (e.portal='pras' AND ((split_part(e.path,'/',4) IN ('creator','procurement','report')) OR (split_part(e.path,'/',4)='manager' AND split_part(e.path,'/',5)='review')))))
;

CREATE VIEW workspace_org_private.group_pricing_local AS
WITH verified_solo AS MATERIALIZED (
         SELECT g.member,
            g.company_id
           FROM workspace_org_private.finance_solo_grants g
          WHERE (g.enabled AND (g.member = ( SELECT auth.uid() AS uid)) AND workspace_org_private.finance_solo_allowed(g.company_id, g.member))
        )
 SELECT g.member,
    g.company_id,
    g.shared_department_id AS department_id,
    c.path,
    c.role_code,
    c.permission_code,
    c.company,
    c.department
   FROM ((workspace_org_private.pricing_assignment_grants g
     JOIN workspace_org_private.pricing_assignment_choices c USING (company_id, shared_department_id, role_code, permission_code))
     JOIN budget_v2.members m ON (((m.user_id = g.member) AND m.active AND (NOT m.system_admin) AND (m.removed_at IS NULL))))
  WHERE (NOT ((g.role_code = 'approver'::text) AND (EXISTS ( SELECT 1
           FROM workspace_org_private.operational_master_portal_scope x
          WHERE ((x.member = g.member) AND (x.company_id = g.company_id))))))
UNION
 SELECT g.member,
    c.company_id,
    c.shared_department_id AS department_id,
    c.path,
    c.role_code,
    c.permission_code,
    c.company,
    c.department
   FROM ((workspace_org_private.operational_master_portal_scope g
     JOIN workspace_org_private.pricing_assignment_choices c ON ((c.company_id = g.company_id)))
     JOIN workspace_org_private.company_departments cd ON (((cd.company_id = c.company_id) AND (cd.shared_department_id = c.shared_department_id))))
  WHERE (((c.role_code = 'entry'::text) AND (c.permission_code = 'add'::text)) OR ((c.role_code = 'entry'::text) AND (c.permission_code = 'edit'::text)) OR ((c.role_code = 'entry'::text) AND (c.permission_code = 'delete'::text)) OR ((c.role_code = 'entry'::text) AND (c.permission_code = 'submit'::text)) OR ((c.role_code = 'entry'::text) AND (c.permission_code = 'issue'::text)) OR ((c.role_code = 'entry'::text) AND (c.permission_code = 'read'::text)) OR ((c.role_code = 'entry'::text) AND (c.permission_code = 'export'::text)) OR ((c.role_code = 'reviewer'::text) AND (c.permission_code = 'review'::text)) OR ((c.role_code = 'reviewer'::text) AND (c.permission_code = 'return'::text)) OR ((c.role_code = 'reviewer'::text) AND (c.permission_code = 'technical_review'::text)) OR ((c.role_code = 'reviewer'::text) AND (c.permission_code = 'read'::text)) OR ((c.role_code = 'reviewer'::text) AND (c.permission_code = 'export'::text)) OR ((c.role_code = 'project_manager'::text) AND (c.permission_code = 'technical_review'::text)))
UNION
 SELECT g.member,
    c.company_id,
    c.shared_department_id AS department_id,
    c.path,
    c.role_code,
    c.permission_code,
    c.company,
    c.department
   FROM ((verified_solo g
     JOIN workspace_org_private.pricing_assignment_choices c ON ((c.company_id = g.company_id)))
     JOIN workspace_org_private.company_departments d ON (((d.company_id = c.company_id) AND (d.shared_department_id = c.shared_department_id))));

REVOKE ALL ON workspace_org_private.group_pricing_local FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE VIEW workspace_org_private.pricing_effective_assignments AS
 SELECT member,company_id,department_id,path,role_code,permission_code,company,department FROM workspace_org_private.group_pricing_local
 UNION
 SELECT e.member,p.company_id,d.id,concat_ws('/',p.company_id,d.id,'pricing',e.role_code,e.permission_code),e.role_code,e.permission_code,c.name,d.name
 FROM workspace_org_private.group_pricing_local e
 JOIN workspace_org_private.company_business_profile p ON p.service_company_id=e.company_id
 JOIN workspace_org_private.company_departments l ON l.company_id=p.company_id
 JOIN budget_v2.departments d ON d.id=l.shared_department_id
 JOIN pras_private.companies c ON c.id=p.company_id
 WHERE (e.department_id=project_budget_live.workflow_company_department(e.company_id,'finance') AND e.role_code='approver' AND e.permission_code IN ('approve','return','read','export'))
 OR (e.department_id=project_budget_live.workflow_company_department(e.company_id,'procurement') AND
 ((e.role_code='entry' AND e.permission_code IN ('add','edit','delete','submit','issue','read','export')) OR
 (d.id=p.service_anchor_department_id AND e.role_code='reviewer' AND e.permission_code IN ('review','return','read','export'))))
;

CREATE OR REPLACE FUNCTION workspace_org_private.shared_data_finance(p_company uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 select workspace_org_private.shared_data_session() and (
 workspace_org_private.finance_solo_allowed(p_company,auth.uid()) or
 exists(select from pras_private.central_effective e join pras_private.departments pd on pd.id::text=e.department_id
  join workspace_org_private.company_departments cd on cd.company_id=e.company_id and cd.shared_department_id=pd.shared_id
  join budget_v2.departments d on d.id=cd.shared_department_id
  where e.member=auth.uid() and e.company_id=p_company and d.id=project_budget_live.workflow_company_department(p_company,'finance')
  and ((e.portal='budget' and split_part(e.path,'/',4)='approver') or (e.portal='pras' and split_part(e.path,'/',4)='finance')) and split_part(e.path,'/',5)='approve'))
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_shared_vendor_access()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 with capabilities as materialized (
 select c.id company_id,c.name company,
 workspace_org_private.shared_data_can(c.id,'beneficiaries','read') as shared_read,
 workspace_org_private.shared_data_can(c.id,'beneficiaries','add') as shared_add,
 workspace_org_private.shared_data_can(c.id,'beneficiaries','edit') as shared_edit
 from pras_private.companies c
 ), scoped as (select * from capabilities where shared_read or shared_add or shared_edit),
 procurement as (
 select s.*,min(d.id) department_id
 from scoped s join workspace_org_private.company_departments l on l.company_id=s.company_id
 join budget_v2.departments d on d.id=l.shared_department_id and d.id=project_budget_live.workflow_company_department(s.company_id,'procurement')
 group by s.company_id,s.company,s.shared_read,s.shared_add,s.shared_edit having count(distinct d.id)=1
 ), grants as (
 select s.company_id,s.company,p.department_id,'Procurement'::text department,
 case when p.department_id is not null and (s.shared_add or s.shared_edit) then 'entry' else 'shared' end role_code,
 case when p.department_id is not null and (s.shared_add or s.shared_edit) then 'add' else 'read' end permission_code,s.shared_read,s.shared_add,s.shared_edit
 from scoped s left join procurement p using(company_id)
 union all
 select s.company_id,s.company,g.department_id,g.department,g.role_code,g.permission_code,s.shared_read,s.shared_add,s.shared_edit
 from scoped s cross join jsonb_to_recordset(public.budget_v2_my_pricing_assignments()) as g(company_id uuid,department_id bigint,department text,role_code text,permission_code text)
 where g.company_id=s.company_id and g.role_code in ('reviewer','approver')
 )
 select coalesce(jsonb_agg(to_jsonb(g) order by g.company,g.role_code,g.department_id),'[]'::jsonb) from grants g
$function$;

CREATE OR REPLACE FUNCTION public.budget_v2_vendor_request_submit(p_company uuid, p_department bigint, p_id uuid, p_name text, p_phone text, p_email text, p_currency text, p_supplier bigint DEFAULT NULL::bigint, p_expected_version integer DEFAULT 0)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare n text:=btrim(p_name); ph text:=nullif(btrim(p_phone),''); em text:=nullif(btrim(p_email),''); curr text:=upper(btrim(p_currency)); v int;
begin
 perform budget_v2.require_operations_identity();
 if not workspace_org_private.vendor_actor(p_company,p_department,'entry','add') or not exists(
 select 1 from workspace_org_private.company_departments c join budget_v2.departments d on d.id=c.shared_department_id
 where c.company_id=p_company and c.shared_department_id=p_department and d.id=project_budget_live.workflow_company_department(p_company,'procurement')
 ) then raise exception 'Procurement Officer access required' using errcode='42501';end if;
 if p_id is null or coalesce(length(n),0) not between 1 and 200 or p_expected_version is null or p_expected_version<0 or
 length(ph)>70 or length(em)>200 or (em is not null and em !~ '^[^ @]+@[^ @]+$') or curr is null or curr !~ '^[A-Z]{3}$'
 then raise exception 'Invalid vendor details or currency' using errcode='22023';end if;
 if p_supplier is not null then
  if not exists(select 1 from budget_v2.pricing_suppliers s where s.id=p_supplier and s.is_active and s.name=n)
  then raise exception 'Choose the exact existing vendor identity' using errcode='22023';end if;
  select version into v from workspace_org_private.vendor_company_enrollment e where e.company_id=p_company and e.supplier_id=p_supplier;
  if coalesce(v,0)<>p_expected_version then raise exception 'Reload the current vendor details' using errcode='40001';end if;
 elsif p_expected_version<>0 or exists(select 1 from budget_v2.pricing_suppliers s where lower(btrim(s.name))=lower(n)) then
  raise exception 'A vendor with this name exists; submit its explicit canonical ID for enrollment' using errcode='23505';
 end if;
 insert into workspace_org_private.vendor_registration_requests(id,company_id,department_id,supplier_id,expected_version,vendor_name,phone,email,currency,created_by)
 values(p_id,p_company,p_department,p_supplier,p_expected_version,n,ph,em,curr,auth.uid());
end $function$;

CREATE OR REPLACE FUNCTION public.budget_v2_vendor_search_historical(p_company uuid, p_department bigint, p_name text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare t text:=btrim(p_name);
begin
 perform budget_v2.require_operations_identity();
 if p_department is null or not workspace_org_private.vendor_actor(p_company,p_department,'entry','add') or not exists(
   select from workspace_org_private.company_departments c join budget_v2.departments d on d.id=c.shared_department_id
   where c.company_id=p_company and c.shared_department_id=p_department and d.id=project_budget_live.workflow_company_department(p_company,'procurement')) then
 raise exception 'Scoped Procurement Officer access required' using errcode='42501'; end if;
 if t is null or length(t)<2 or length(t)>150 then return '[]'::jsonb;end if;
 return (select coalesce(jsonb_agg(jsonb_build_object('id',q.id::text,'name',q.name) order by q.name,q.id),'[]'::jsonb)
 from (select s.id,s.name from budget_v2.pricing_suppliers s where s.is_active and strpos(lower(s.name),lower(t))>0
 and workspace_org_private.vendor_has_company_history(p_company,s.id)
 and not exists(select from workspace_org_private.vendor_company_enrollment e where e.company_id=p_company and e.supplier_id=s.id)
 and not exists(select from workspace_org_private.vendor_registration_requests r where r.company_id=p_company and r.supplier_id=s.id and r.state in('review','finance','returned'))
 order by s.name,s.id limit 40) q);
end $function$;

CREATE OR REPLACE FUNCTION workspace_org_private.pricing_assigned_review_action(p_item bigint, p_actor uuid, p_project bigint, p_department bigint, p_creator uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 select exists (
  select 1 from budget_v2.pricing_line_routes r join budget_v2.pricing_items i on i.id=r.item_id
  join budget_v2.pricing_comparisons c on c.id=i.comparison_id and c.id=r.comparison_id
  cross join lateral (select workspace_org_private.pricing_company_for_record(c.project_id,c.department_id) company_id) loc
  join workspace_org_private.company_departments m on m.company_id=loc.company_id
  join budget_v2.departments d on d.id=m.shared_department_id and d.id=project_budget_live.workflow_company_department(loc.company_id,'procurement')
  where r.item_id=p_item and r.stage='purchasing' and (r.recipient_id=p_actor or workspace_org_private.finance_solo_pricing_item(p_item,p_actor))
    and c.status='line_workflow' and p_actor=auth.uid() and (p_actor<>c.created_by or workspace_org_private.finance_solo_pricing_item(p_item,p_actor))
    and c.created_by=p_creator and c.project_id is not distinct from p_project and c.department_id=p_department
    and workspace_org_private.pricing_company_for_record(c.project_id,coalesce(i.target_department_id,c.department_id))=loc.company_id
    and not exists (select 1 from workspace_org_private.company_departments other
      join budget_v2.departments alt on alt.id=other.shared_department_id and alt.id=project_budget_live.workflow_company_department(loc.company_id,'procurement')
      where other.company_id=loc.company_id and other.shared_department_id<>m.shared_department_id)
    and workspace_org_private.pricing_has_scoped_action(p_actor,loc.company_id,m.shared_department_id,'pricing','reviewer','review')
 )
$function$;

CREATE OR REPLACE FUNCTION workspace_org_private.pricing_may_return_assigned_line(p_item bigint)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 select exists (
  select 1 from budget_v2.pricing_line_routes r
  join budget_v2.pricing_comparisons c on c.id=r.comparison_id
  cross join lateral (select workspace_org_private.pricing_company_for_record(c.project_id,c.department_id) company_id) org
  where r.item_id=p_item and (r.recipient_id=auth.uid() or workspace_org_private.finance_solo_pricing_item(p_item,auth.uid()))
  and case r.stage
    when 'finance' then workspace_org_private.pricing_scoped_finance_line_action(p_item,'return')
    when 'project' then workspace_org_private.pricing_assigned_technical_action(p_item,auth.uid(),c.project_id,c.department_id,c.created_by)
    when 'purchasing' then workspace_org_private.pricing_assigned_review_action(p_item,auth.uid(),c.project_id,c.department_id,c.created_by)
      and exists(select 1 from workspace_org_private.company_departments cd join budget_v2.departments d on d.id=cd.shared_department_id
         where cd.company_id=org.company_id and d.id=project_budget_live.workflow_company_department(org.company_id,'procurement')
         and workspace_org_private.pricing_has_scoped_action(auth.uid(),org.company_id,cd.shared_department_id,'pricing','reviewer','return'))
    else false end
 )
$function$;

CREATE OR REPLACE FUNCTION workspace_org_private.pricing_preliminary_assigned_reviewer(p_comparison bigint, p_recipient uuid, p_role text, p_state text)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 select exists (
 select 1 from budget_v2.pricing_comparisons c
 cross join lateral (select workspace_org_private.pricing_company_for_record(c.project_id,c.department_id) company_id) org
 cross join lateral (select case when p_role='project' then c.department_id else (
   select case when count(*)=1 then min(cd.shared_department_id) end
   from workspace_org_private.company_departments cd join budget_v2.departments d on d.id=cd.shared_department_id
   where cd.company_id=org.company_id and d.id=project_budget_live.workflow_company_department(org.company_id,'procurement')
 ) end department_id) assigned
 where c.id=p_comparison and c.is_preliminary and c.target_order_id is null and c.status='draft'
  and ((p_recipient=auth.uid() and p_recipient<>c.created_by) or workspace_org_private.finance_solo_allowed(org.company_id,auth.uid()))
  and p_role in('project','purchasing') and p_state in('in_review','awaiting_link')
  and workspace_org_private.pricing_has_scoped_action(auth.uid(),org.company_id,assigned.department_id,'pricing','reviewer',
    case p_role when 'project' then 'technical_review' else 'review' end)
 )
$function$;

CREATE OR REPLACE FUNCTION workspace_org_private.pricing_submittable_reviewers(p_comparison_id bigint)
 RETURNS TABLE(user_id uuid, display_name text)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 with scope as (
  select c.*,workspace_org_private.pricing_company_for_record(c.project_id,c.department_id) company_id
  from budget_v2.pricing_comparisons c where c.id=p_comparison_id
   and workspace_org_private.pricing_can_submit_comparison(c.id)
 ), eligible_department as (
  select cd.company_id,min(cd.shared_department_id) procurement_id
  from workspace_org_private.company_departments cd join scope c on c.company_id=cd.company_id
  join budget_v2.departments d on d.id=cd.shared_department_id
  where d.id=project_budget_live.workflow_company_department(cd.company_id,'procurement')
  group by cd.company_id having count(*)=1
 )
 select distinct m.user_id,m.display_name
 from scope c join eligible_department p using(company_id)
 join pras_private.departments d on d.shared_id=p.procurement_id
 join workspace_org_private.pricing_workflow_leaves e on e.company_id=c.company_id
   and e.department_id=d.id::text and e.portal='pricing'
   and split_part(e.path,'/',4)='reviewer' and split_part(e.path,'/',5)='review'
 join workspace_org_private.pricing_workflow_choices valid on valid.company_id=e.company_id and valid.department_id=e.department_id and valid.portal=e.portal
 join budget_v2.members m on m.user_id=e.member and m.active and not m.system_admin and m.removed_at is null
 where (m.user_id<>c.created_by or exists(select from workspace_org_private.finance_solo_scope f where f.member=m.user_id and f.company_id=c.company_id)) and workspace_org_private.pricing_company_for_record(c.project_id,p.procurement_id)=c.company_id
$function$;

CREATE OR REPLACE FUNCTION workspace_org_private.pricing_next_role_eligible(p_item bigint, p_stage text, p_candidate uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 with context as (
  select r.stage current_stage,r.recipient_id current_recipient,c.created_by owner,c.department_id source_department,
    c.project_id,i.target_department_id,
    workspace_org_private.pricing_company_for_record(c.project_id,c.department_id) company_id
  from budget_v2.pricing_items i join budget_v2.pricing_comparisons c on c.id=i.comparison_id
  join budget_v2.pricing_line_routes r on r.item_id=i.id and r.comparison_id=c.id
  where i.id=p_item and c.status='line_workflow' and (r.recipient_id=auth.uid() or workspace_org_private.finance_solo_pricing_item(p_item,auth.uid()))
    and ((r.stage='project' and p_stage='purchasing') or (r.stage='purchasing' and p_stage='finance') or (r.stage='finance' and p_stage='issue'))
 ), scopes as (
  select c.*,
   case when p_stage='purchasing' then array[(
     select case when count(*)=1 then min(reg.shared_department_id) end
     from workspace_org_private.company_departments reg join budget_v2.departments d on d.id=reg.shared_department_id
     where reg.company_id=c.company_id and d.id=project_budget_live.workflow_company_department(reg.company_id,'procurement'))]
    else array[c.source_department,coalesce(c.target_department_id,c.source_department)] end recipient_departments
  from context c
 )
 select exists(
  select 1 from scopes s join budget_v2.members m on m.user_id=p_candidate and m.active and not m.system_admin and m.removed_at is null
   where s.company_id is not null and ((p_stage='issue' or p_candidate<>s.owner) and p_candidate<>s.current_recipient
     or exists(select 1 from workspace_org_private.finance_solo_scope f where f.member=p_candidate and f.company_id=s.company_id))
     and workspace_org_private.pricing_company_for_record(s.project_id,coalesce(s.target_department_id,s.source_department))=s.company_id
     and not exists (select from unnest(s.recipient_departments) requested(dept) where
        workspace_org_private.pricing_company_for_record(s.project_id,requested.dept) is distinct from s.company_id
        or (not ((p_stage='issue' and workspace_org_private.pricing_cross_department_officer(p_candidate,s.company_id,requested.dept,'issue')) or (p_stage='finance' and workspace_org_private.pricing_finance_company_duty(p_candidate,s.company_id,requested.dept,'approve'))) and not exists (
         select 1 from workspace_org_private.pricing_workflow_leaves leaf
         join workspace_org_private.pricing_workflow_choices available using(company_id,department_id,portal)
         join pras_private.departments d on d.id::text=leaf.department_id and d.shared_id=requested.dept
         where leaf.member=p_candidate and leaf.company_id=s.company_id and leaf.portal='pricing'
          and split_part(leaf.path,'/',4)=case p_stage when 'finance' then 'approver' when 'issue' then 'entry' else 'reviewer' end
          and split_part(leaf.path,'/',5)=case p_stage when 'finance' then 'approve' when 'issue' then 'issue' else 'review' end
        ))))
$function$;

CREATE OR REPLACE FUNCTION workspace_org_private.vendor_actor(p_company uuid, p_department bigint, p_role text, p_action text)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 select workspace_org_private.vendor_operational_actor(p_company,p_department,p_role,p_action)
 or (p_role='entry' and p_action in ('add','edit') and (
   workspace_org_private.shared_data_can(p_company,'beneficiaries','add')
   or workspace_org_private.shared_data_can(p_company,'beneficiaries','edit'))
   and (p_department is null or exists(select from workspace_org_private.company_departments c
     join budget_v2.departments d on d.id=c.shared_department_id
     where c.company_id=p_company and c.shared_department_id=p_department and d.id=project_budget_live.workflow_company_department(p_company,'procurement'))))
$function$;

CREATE OR REPLACE FUNCTION workspace_org_private.vendor_temporary_editor(p_company uuid, p_department bigint)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 select coalesce(workspace_org_private.shared_vendor_temporary_edit(p_company),false) and exists(
   select from jsonb_to_recordset(public.budget_v2_my_pricing_assignments()) as g(company_id uuid,department_id bigint,role_code text,permission_code text)
   join workspace_org_private.company_departments c on c.company_id=g.company_id and c.shared_department_id=g.department_id
   join budget_v2.departments d on d.id=g.department_id and d.id=project_budget_live.workflow_company_department(g.company_id,'procurement')
   where g.company_id=p_company and (p_department is null or g.department_id=p_department)
   and g.role_code='entry' and g.permission_code='add')
$function$;

CREATE OR REPLACE FUNCTION workspace_org_private.pricing_finance_company_duty(p_actor uuid, p_company uuid, p_department bigint, p_permission text)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 select coalesce(p_company=workspace_org_private.pricing_company_for_record(null,p_department)
  and p_permission in ('approve','return')
  and exists(select 1 from budget_v2.members m where m.user_id=p_actor and m.active and not m.system_admin and m.removed_at is null)
  and (exists(select 1 from workspace_org_private.company_business_profile p join workspace_org_private.pricing_effective_assignments e on e.company_id=p.company_id and e.department_id=p_department where p.company_id=p_company and p.service_company_id is not null and e.member=p_actor and e.role_code='approver' and e.permission_code=p_permission) or exists(select 1 from workspace_org_private.pricing_assignment_grants g join workspace_org_private.pricing_effective_assignments e
    on e.member=g.member and e.company_id=g.company_id and e.department_id=g.shared_department_id and e.role_code=g.role_code and e.permission_code=g.permission_code
    join budget_v2.departments d on d.id=g.shared_department_id
    where g.member=p_actor and g.company_id=p_company and g.role_code='approver' and g.permission_code=p_permission
      and lower(btrim(d.name))='financial'
      and workspace_org_private.pricing_company_for_record(null,d.id)=p_company)),false)
$function$;

CREATE OR REPLACE FUNCTION workspace_org_private.pricing_cross_department_officer(p_actor uuid, p_company uuid, p_department bigint, p_permission text)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 select coalesce(p_company=workspace_org_private.pricing_company_for_record(null,p_department)
  and p_permission in ('add','edit','submit','issue')
  and exists(select 1 from budget_v2.members m where m.user_id=p_actor and m.active and not m.system_admin
    and not coalesce(m.finance_admin,false) and m.removed_at is null)
  and (exists(select 1 from workspace_org_private.company_business_profile p join workspace_org_private.pricing_effective_assignments e on e.company_id=p.company_id and e.department_id=p_department where p.company_id=p_company and p.service_company_id is not null and e.member=p_actor and e.role_code='entry' and e.permission_code=p_permission and exists(select 1 from workspace_org_private.pricing_effective_assignments z where z.member=e.member and z.company_id=e.company_id and z.department_id=e.department_id and z.role_code='entry' and z.permission_code='add')) or exists(select 1 from workspace_org_private.pricing_assignment_grants g
    join workspace_org_private.pricing_effective_assignments e on e.member=g.member and e.company_id=g.company_id
      and e.department_id=g.shared_department_id and e.role_code=g.role_code and e.permission_code=g.permission_code
    where g.member=p_actor and g.company_id=p_company and g.role_code='entry' and g.permission_code='add'
      and exists(select 1 from workspace_org_private.pricing_assignment_grants x
        join workspace_org_private.pricing_effective_assignments y on y.member=x.member and y.company_id=x.company_id
          and y.department_id=x.shared_department_id and y.role_code=x.role_code and y.permission_code=x.permission_code
        where x.member=g.member and x.company_id=g.company_id and x.shared_department_id=g.shared_department_id
          and x.role_code='entry' and x.permission_code=p_permission))),false)
$function$;

CREATE OR REPLACE FUNCTION pras_private.procurement_manager_can_review(p_actor uuid, p_company uuid, p_department bigint)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 select exists (select 1 from workspace_org_private.company_business_profile p join pras_private.central_effective e on e.company_id=p.company_id and e.department_id=p_department::text where p.company_id=p_company and p.service_company_id IS NOT NULL and e.member=p_actor and e.portal='pras' and e.path=concat_ws('/',p_company,p_department,'pras','procurement','review')) or exists (
   select 1 from pras_private.central_effective e
   join pras_private.departments d on d.id::text=e.department_id
   join workspace_org_private.company_departments link
     on link.company_id=e.company_id and link.shared_department_id=d.shared_id
   join budget_v2.departments shared on shared.id=link.shared_department_id
   where e.member=p_actor and e.company_id=p_company and e.department_id=p_department::text
      and e.portal='pras' and e.path=p_company::text||'/'||p_department::text||'/pras/manager/review'
      and lower(btrim(shared.name))='procurement'
      and 1=(select count(*) from workspace_org_private.company_departments links
               join budget_v2.departments names on names.id=links.shared_department_id
               where links.company_id=p_company and lower(btrim(names.name))='procurement')
 );
$function$;

CREATE OR REPLACE FUNCTION public.project_budget_annual_company_directory()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE result jsonb:='[]'::jsonb; c record; access jsonb;
BEGIN
 PERFORM project_budget_live.annual_identity();
 FOR c IN SELECT id,name FROM pras_private.companies ORDER BY name,id LOOP
  access:=project_budget_live.annual_scope_directory(c.id);
  IF (access->>'canCompany')::boolean OR jsonb_array_length(access->'departments')>0 THEN
   result:=result||jsonb_build_array(access||jsonb_build_object('company_id',c.id,'name',c.name,
    'businessModel',coalesce((select business_model from workspace_org_private.company_business_profile p where p.company_id=c.id),'mixed'),'centralCostCenters',coalesce((select jsonb_agg(jsonb_build_object('id',cc.id,'code',cc.code,'name',cc.name,'departmentId',d.id) order by cc.name) from workspace_org_private.department_cost_centers cc join budget_v2.departments d on d.id=cc.department_id where cc.company_id=c.id and exists(select 1 from jsonb_array_elements(access->'departments') u where (u->>'id')::bigint=d.id and (u->>'canRead')::boolean)),'[]'::jsonb),'can_manage',project_budget_live.can_manage_cost_categories(c.id),'categories',project_budget_live.company_cost_categories(c.id)));
  END IF;
 END LOOP;RETURN result;
END $function$;

CREATE FUNCTION project_budget_live.guard_company_activity() RETURNS trigger LANGUAGE plpgsql SET search_path='' AS $f$
BEGIN
 IF EXISTS(SELECT 1 FROM workspace_org_private.company_business_profile c WHERE c.company_id=NEW.workflow_company_id AND c.business_model='direct_sales') THEN
  RAISE EXCEPTION 'This company uses Direct Sales, not Project Budgets' USING ERRCODE='22023';
 END IF;
 RETURN NEW;
END $f$;

REVOKE ALL ON FUNCTION project_budget_live.guard_company_activity() FROM PUBLIC,anon,authenticated;

CREATE TRIGGER budget_company_activity_guard BEFORE INSERT OR UPDATE OF workflow_company_id ON project_budget_live.budgets FOR EACH ROW EXECUTE FUNCTION project_budget_live.guard_company_activity();

CREATE OR REPLACE FUNCTION workspace_admin_impl.budget_v2_pras_admin_records(p_register text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare records jsonb;
begin
  perform pras_private.require_admin();
  if p_register='departments' then
    select jsonb_agg(jsonb_build_object('id',d.id,'name',d.name,'code',d.code) order by d.name,d.id)
      into records from pras_private.departments d;
  elsif p_register='projects' then
    select jsonb_agg((to_jsonb(p)-'shared_id')||jsonb_build_object('department',d.name) order by p.name,p.id)
      into records from pras_private.projects p left join pras_private.departments d on d.id=p.department_id;
  elsif p_register='companies' then
    select jsonb_agg(jsonb_build_object('id',c.id,'code',c.code,'name',c.name,'business_model',coalesce(p.business_model,'mixed')) order by c.name,c.id)
      into records from central_read.companies() c LEFT JOIN workspace_org_private.company_business_profile p ON p.company_id=c.id;
  elsif p_register='centers' then
    select jsonb_agg(jsonb_build_object('id',c.id,'code',c.code,'name',c.name,'company_id',c.company_id,
        'company',a.name,'department_id',c.department_id,'department',coalesce(d.name,c.department_name),
        'department_missing',d.id is null,'in_use',
        exists(select 1 from central_read.payment_drafts() r where r.cost_center_id=c.id)
          or exists(select 1 from pras_private.project_cost_centers p where p.cost_center_id=c.id)
          or exists(select 1 from pras_private.payment_monthly_limits b where b.cost_center_id=c.id)
      ) order by a.name,c.code,c.id) into records
    from central_read.cost_centers() c join central_read.companies() a on a.id=c.company_id
    left join pras_private.departments d on d.id=c.department_id;
  else
    raise exception 'Invalid administration register' using errcode='22023';
  end if;

  return jsonb_build_object('records',coalesce(records,'[]'::jsonb),
    'companies',(select coalesce(jsonb_agg(jsonb_build_object('id',id,'name',name) order by name),'[]'::jsonb)
      from central_read.companies()),
    'departments',(select coalesce(jsonb_agg(jsonb_build_object('id',id,'name',name) order by name),'[]'::jsonb)
      from pras_private.departments));
end;
$function$;

CREATE OR REPLACE FUNCTION workspace_admin_impl.budget_v2_pras_save_admin_record(p_register text, p_id text, p_data jsonb, p_expected jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  entry_code text:=upper(btrim(coalesce(p_data->>'code','')));
  entry_name text:=btrim(coalesce(p_data->>'name',''));
  center pras_private.cost_centers%rowtype;
  company uuid;
  department bigint;
  department_label text;
  project_status text:=coalesce(nullif(p_data->>'status',''),'planned');
  project_start date:=nullif(p_data->>'start_date','')::date;
  project_end date:=nullif(p_data->>'end_date','')::date;
begin
  perform pras_private.require_admin();
  if p_register='centers' then
    raise exception 'Historical PRAS dimensions are read only. Use Company Departments and Projects.' using errcode='42501';
  end if;
  if p_register in ('departments','projects') and length(entry_name) not between 1 and 150 then
    raise exception 'Enter a name between 1 and 150 characters' using errcode='22023';
  end if;
  if p_register='departments' then
    if p_id is null then
      insert into pras_private.departments(name,code) values(entry_name,nullif(entry_code,''));
    else
      update pras_private.departments set name=entry_name,code=nullif(entry_code,'') where id=p_id::bigint;
      if not found then raise exception 'This department is no longer available' using errcode='P0001'; end if;
    end if;
    return;
  end if;
  if p_register='projects' then
    if project_status not in ('planned','active','on_hold','completed','cancelled') or project_end<project_start then
      raise exception 'Check the project status and dates' using errcode='22023';
    end if;
    if p_id is null then
      department:=nullif(p_data->>'department_id','')::bigint;
      if department is null then raise exception 'Select a department' using errcode='22023'; end if;
      insert into pras_private.projects(name,department_id,customer,status,start_date,end_date)
        values(entry_name,department,nullif(btrim(p_data->>'customer'),''),project_status,project_start,project_end);
    else
      update pras_private.projects set name=entry_name,customer=nullif(btrim(p_data->>'customer'),''),status=project_status,
        start_date=project_start,end_date=project_end where id=p_id::bigint;
      if not found then raise exception 'This project is no longer available' using errcode='P0001'; end if;
    end if;
    return;
  end if;

  if p_register not in ('companies','centers') or p_register is null
    or entry_code !~ '^[A-Z0-9][A-Z0-9-]{1,15}$' or length(entry_name) not between 1 and 150 then
    raise exception 'Enter a valid code and name' using errcode='22023';
  end if;
  if p_register='companies' then
    if coalesce(p_data->>'business_model','') NOT IN ('mixed','direct_sales','project_based') then RAISE EXCEPTION 'Select Business Model' using errcode='22023'; end if;
    if p_id is null then
      perform public.budget_v2_pras_create_company(entry_code,entry_name);
      INSERT INTO workspace_org_private.company_business_profile(company_id,business_model) SELECT id,p_data->>'business_model' FROM pras_private.companies WHERE code=entry_code;
    else
      update pras_private.companies set code=entry_code,name=entry_name
        where id=p_id::uuid and code=p_expected->>'code' and name=p_expected->>'name' AND coalesce((SELECT business_model FROM workspace_org_private.company_business_profile WHERE company_id=p_id::uuid),'mixed')=coalesce(p_expected->>'business_model','mixed');
      if not found then raise exception 'This company changed. Refresh the list and try again.'; end if;
      IF p_data->>'business_model'='direct_sales' AND EXISTS(SELECT 1 FROM project_budget_live.budgets WHERE workflow_company_id=p_id::uuid) THEN RAISE EXCEPTION 'Existing project budgets must be resolved before choosing Direct Sales'; END IF;
      INSERT INTO workspace_org_private.company_business_profile(company_id,business_model) VALUES(p_id::uuid,p_data->>'business_model') ON CONFLICT(company_id) DO UPDATE SET business_model=excluded.business_model;
    end if;
    return;
  end if;

  company:=nullif(p_data->>'company_id','')::uuid;
  department:=nullif(p_data->>'department_id','')::bigint;
  if company is null or department is null then raise exception 'Select a company and department' using errcode='22023'; end if;
  if p_id is null then
    perform 1 from pras_private.departments where id=department for key share;
    if not found then raise exception 'Select an available department' using errcode='22023'; end if;
    perform public.budget_v2_pras_create_cost_center(company,department,entry_code,entry_name);
    return;
  end if;

  select * into center from pras_private.cost_centers where id=p_id::uuid for update;
  if not found or center.code is distinct from p_expected->>'code' or center.name is distinct from p_expected->>'name'
    or center.company_id::text is distinct from p_expected->>'company_id'
    or center.department_id::text is distinct from p_expected->>'department_id' then
    raise exception 'This cost center changed. Refresh the list and try again.';
  end if;

  if company<>center.company_id or department<>center.department_id then
    if exists(select 1 from pras_private.payment_drafts where cost_center_id=center.id)
      or exists(select 1 from pras_private.project_cost_centers where cost_center_id=center.id)
      or exists(select 1 from pras_private.payment_monthly_limits where cost_center_id=center.id) then
      raise exception 'A cost center linked to a request, project or budget cannot change its company or department' using errcode='23503';
    end if;
    select name into department_label from pras_private.departments where id=department for key share;
    if not found then raise exception 'Select an available department' using errcode='22023'; end if;
  else
    department_label:=center.department_name;
  end if;
  update pras_private.cost_centers set company_id=company,department_id=department,
    department_name=department_label,code=entry_code,name=entry_name where id=center.id;
exception when unique_violation then
  raise exception 'This code or name is already in use' using errcode='23505';
when foreign_key_violation then
  raise exception 'The company, department or record is linked or unavailable' using errcode='23503';
end;
$function$;

-- Every operational department has exactly one company; analytical centers are not department memberships.
CREATE UNIQUE INDEX company_departments_single_operating_owner ON workspace_org_private.company_departments(shared_department_id);
CREATE UNIQUE INDEX payment_company_departments_single_active_owner ON pras_private.payment_company_departments(department_id) WHERE active;

CREATE OR REPLACE FUNCTION public.budget_v2_pras_native_organization_departments(p_company uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $fn$
BEGIN
 PERFORM pras_private.require_admin();
 IF NOT EXISTS(SELECT 1 FROM pras_private.companies c WHERE c.id=p_company) THEN RAISE EXCEPTION 'Select an available company' USING ERRCODE='22023'; END IF;
 RETURN jsonb_build_object(
 'businessModel',coalesce((SELECT business_model FROM workspace_org_private.company_business_profile WHERE company_id=p_company),'mixed'),
 'department_choices',coalesce((SELECT jsonb_agg(jsonb_build_object('id',d.id::text,'name',d.name) ORDER BY d.name,d.id)
 FROM pras_private.departments d WHERE NOT EXISTS(SELECT 1 FROM pras_private.payment_company_departments x WHERE x.department_id=d.id AND x.active)
 AND NOT EXISTS(SELECT 1 FROM workspace_org_private.company_departments x WHERE x.shared_department_id=d.shared_id AND x.company_id<>p_company)),'[]'),
 'linked_departments',coalesce((SELECT jsonb_agg(jsonb_build_object('id',d.id::text,'name',d.name,'active',x.active,
 'costCenters',coalesce((SELECT jsonb_agg(jsonb_build_object('id',a.id,'code',a.code,'name',a.name) ORDER BY a.name) FROM workspace_org_private.department_cost_centers a WHERE a.company_id=p_company AND a.department_id=d.shared_id),'[]')) ORDER BY d.name,d.id)
 FROM pras_private.payment_company_departments x JOIN pras_private.departments d ON d.id=x.department_id WHERE x.company_id=p_company),'[]'));
END $fn$;

-- Only scoped company/department analytical center codes are accepted. Existing Budget-only categories remain backward compatible.
CREATE FUNCTION project_budget_live.shared_center_valid(p_company uuid,p_department bigint,p_value text) RETURNS boolean
LANGUAGE sql STABLE SET search_path='' AS $fn$
 SELECT coalesce(p_value IN ('maintenance','workshop','department_admin','installation','operations') OR EXISTS(
 SELECT 1 FROM workspace_org_private.department_cost_centers c WHERE c.company_id=p_company AND c.department_id=p_department AND p_value='shared:'||c.id::text),false)
$fn$;
REVOKE ALL ON FUNCTION project_budget_live.shared_center_valid(uuid,bigint,text) FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION project_budget_live.guard_budget_cost_centers() RETURNS trigger
LANGUAGE plpgsql SET search_path='' AS $fn$
DECLARE l text; k text; rows jsonb; r jsonb;
BEGIN
 IF TG_OP='UPDATE' AND NEW.document IS NOT DISTINCT FROM OLD.document THEN RETURN NEW; END IF;
 IF NEW.document ? 'costCenterMode' AND (jsonb_typeof(NEW.document->'costCenterMode') IS DISTINCT FROM 'string'
 OR NEW.document->>'costCenterMode' NOT IN ('main','subdivided')) THEN RAISE EXCEPTION 'Invalid Budget Cost Structure' USING ERRCODE='22023'; END IF;
 FOR l IN SELECT unnest(ARRAY['plan','actual']) LOOP
  FOR k,rows IN SELECT key,value FROM jsonb_each(coalesce(NEW.document->'data'->l,'{}'::jsonb)) LOOP
   FOR r IN SELECT value FROM jsonb_array_elements(rows) LOOP
    IF r ? 'costCenter' AND (k='billing' OR NEW.document->>'costCenterMode'='main' OR jsonb_typeof(r->'costCenter') IS DISTINCT FROM 'string'
       OR NOT project_budget_live.shared_center_valid(NEW.workflow_company_id,NEW.workflow_owner_department_id,r->>'costCenter')) THEN
     RAISE EXCEPTION 'Invalid Budget Cost Center; billing belongs to the main budget' USING ERRCODE='22023'; END IF;
   END LOOP;
  END LOOP;
 END LOOP;
 FOR r IN SELECT value FROM jsonb_array_elements(coalesce(NEW.document->'constructionPurchases','[]'::jsonb)) LOOP
 IF r ? 'costCenter' AND (NEW.document->>'costCenterMode'='main' OR jsonb_typeof(r->'costCenter') IS DISTINCT FROM 'string' OR NOT project_budget_live.shared_center_valid(NEW.workflow_company_id,NEW.workflow_owner_department_id,r->>'costCenter')) THEN
  RAISE EXCEPTION 'Invalid asset purchase Budget Cost Center' USING ERRCODE='22023'; END IF;
 END LOOP;
 RETURN NEW;
END $fn$;

CREATE OR REPLACE FUNCTION workspace_org_private.shared_data_can(p_company uuid,p_group text,p_action text)
RETURNS boolean LANGUAGE sql STABLE SET search_path='' AS $fn$
 SELECT coalesce(p_group in ('customers','beneficiaries') and p_action in ('read','add','edit')
  and exists(select from pras_private.companies where id=p_company)
  and workspace_org_private.shared_data_session()
  and (workspace_org_private.shared_data_finance(p_company) or
   (workspace_org_private.shared_data_member_company(p_company,auth.uid()) and exists(select from workspace_org_private.shared_data_grants g
     where g.company_id=p_company and g.member=auth.uid() and g.register_group=p_group and g.permission=p_action))
   or exists(select 1 from workspace_org_private.company_business_profile p JOIN workspace_org_private.shared_data_grants g ON g.company_id=p.service_company_id
     join workspace_org_private.employee_home_org h on h.user_id=g.member and h.company_id=g.company_id
     where p.company_id=p_company and g.member=auth.uid() and g.register_group=p_group and g.permission=p_action
     and h.shared_department_id=project_budget_live.workflow_company_department(g.company_id,'procurement'))),false)
$fn$;

CREATE OR REPLACE FUNCTION public.project_budget_catalog()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $fn$
DECLARE result jsonb; structure jsonb;
BEGIN
 PERFORM budget_v2.require_operations_identity();
 result:=workspace_operations_impl.project_budget_catalog();
 WITH visible AS (
 SELECT DISTINCT (d->>'id')::bigint dept, NULLIF(d->>'company_id','')::uuid company
 FROM jsonb_array_elements(CASE WHEN jsonb_typeof(result->'departments')='array' THEN result->'departments' ELSE '[]'::jsonb END) d
 WHERE d->>'id' ~ '^[0-9]+$'
 ), companies AS (SELECT DISTINCT l.company_id FROM visible v JOIN workspace_org_private.company_departments l ON l.shared_department_id=v.dept AND (v.company IS NULL OR v.company=l.company_id))
 SELECT coalesce(jsonb_agg(jsonb_build_object('company_id',c.company_id,'businessModel',coalesce(p.business_model,'mixed'),'centralCostCenters',
 (SELECT coalesce(jsonb_agg(jsonb_build_object('id',a.id,'code',a.code,'name',a.name,'departmentId',a.department_id) ORDER BY a.name),'[]'::jsonb)
 FROM workspace_org_private.department_cost_centers a JOIN visible v ON v.dept=a.department_id AND (v.company IS NULL OR v.company=a.company_id)
 WHERE a.company_id=c.company_id))), '[]') INTO structure FROM companies c LEFT JOIN workspace_org_private.company_business_profile p ON p.company_id=c.company_id;
 RETURN result || jsonb_build_object('budget_recycle_companies',to_jsonb(project_budget_live.recycle_bin_companies()),'company_structure',structure);
END $fn$;

-- Revenue for direct-sales companies is classified by verified department, not a fabricated project.
CREATE OR REPLACE FUNCTION project_budget_live.erp_project_revenue_dimension(p_company uuid, r jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE a project_budget_live.erp_mapping%rowtype;d project_budget_live.erp_mapping%rowtype;p project_budget_live.erp_mapping%rowtype;
 category text:=project_budget_live.erp_norm(r->>'account_category');flag text:=project_budget_live.erp_norm(r->>'expense_flag');
 cost_key text;cost_role text; issue text;dept bigint;proj bigint;allowed_depts bigint[];candidate_project bigint;candidate_count bigint;candidate_depts bigint[];scope text;dept_code text:=btrim(coalesce(r->>'department_code',''));dept_name text:=btrim(coalesce(r->>'department_name',''));project_code text:=btrim(coalesce(r->>'project_code',''));project_name text:=btrim(coalesce(r->>'project_name',''));
BEGIN
 cost_key:='revenue';cost_role:='non_operating';
 IF project_budget_live.erp_norm(dept_code)<>'' OR project_budget_live.erp_norm(dept_name)<>'' THEN
  SELECT * INTO d FROM project_budget_live.erp_mapping WHERE company_id=p_company AND kind='department' AND code=dept_code;
  IF d.code IS NULL OR project_budget_live.erp_norm(d.name)<>project_budget_live.erp_norm(dept_name) THEN issue:='department_mapping_required';
  ELSIF d.target->>'scope'='company' THEN dept:=NULL;
  ELSE dept:=(d.target->>'department_id')::bigint;IF NOT coalesce(project_budget_live.master_scope(p_company,dept),false) THEN issue:='department_scope_changed';END IF;END IF;
 END IF;
 IF issue IS NULL AND d.target->>'scope'='company' AND d.target->>'override_project'='true' THEN
  scope:='company';dept:=NULL;proj:=NULL;
 ELSIF project_budget_live.erp_norm(project_code)<>'' OR project_budget_live.erp_norm(project_name)<>'' THEN
  SELECT * INTO p FROM project_budget_live.erp_mapping WHERE company_id=p_company AND kind='project' AND code=project_code;
  -- A new project can inherit an explicit, unique ERP identity already stored in the official customer order code. No fuzzy matching and no production project creation.
  IF p.code IS NULL AND issue IS NULL AND project_code ~ '^[0-9]+$' AND project_budget_live.erp_norm(project_name)<>'' THEN
   WITH matches AS (
    SELECT DISTINCT o.project_id,ad.dept_id department_id FROM budget_v2.orders o
    CROSS JOIN LATERAL regexp_match(btrim(coalesce(o.code,'')),'^([0-9]+)([[:space:]]*:[[:space:]]*|[[:space:]]*-[[:space:]]*|[[:space:]]+)(.+)$') rx(parts)
    CROSS JOIN LATERAL unnest(array_prepend(o.primary_department_id,coalesce(o.secondary_department_ids,'{}'::bigint[]))) AS ad(dept_id)
    WHERE ltrim(substring(btrim(o.code) FROM '^([0-9]+)'), '0')=ltrim(project_code,'0') AND ltrim(rx.parts[1],'0')=ltrim(project_code,'0') AND project_budget_live.erp_norm(rx.parts[3])=project_budget_live.erp_norm(project_name)
     AND COALESCE(project_budget_live.erp_project_scope_ok(p_company,ad.dept_id,o.project_id),false)
   ) SELECT count(DISTINCT project_id),min(project_id),array_agg(DISTINCT department_id ORDER BY department_id) INTO candidate_count,candidate_project,candidate_depts FROM matches;
   IF candidate_count=1 AND cardinality(candidate_depts)>0 THEN
    p.code:=project_code;p.name:=project_name;p.target:=jsonb_build_object('scope','project','project_id',candidate_project,'department_ids',candidate_depts);
   END IF;
  END IF;
  IF p.code IS NULL OR project_budget_live.erp_norm(p.name)<>project_budget_live.erp_norm(project_name) THEN issue:=coalesce(issue,'project_mapping_required');
  ELSIF issue IS NULL THEN
   scope:=p.target->>'scope';
   IF scope='source' THEN scope:=CASE WHEN dept IS NULL THEN 'company' ELSE 'department' END;proj:=NULL;
   ELSIF scope='company' THEN dept:=NULL;proj:=NULL;
   ELSIF scope='project' THEN
    SELECT array_agg(v::bigint ORDER BY v::bigint) INTO allowed_depts FROM jsonb_array_elements_text(p.target->'department_ids') v;
    proj:=(p.target->>'project_id')::bigint;
    IF dept IS NULL THEN
      IF cardinality(allowed_depts)=1 THEN dept:=allowed_depts[1];ELSE issue:='project_department_ambiguous';END IF;
    ELSIF NOT COALESCE(dept=ANY(allowed_depts),false) THEN issue:='project_department_conflict';END IF;
    IF issue IS NULL AND NOT COALESCE(project_budget_live.erp_project_scope_ok(p_company,dept,proj),false) THEN issue:='project_scope_changed';END IF;
   ELSE
    IF p.target->>'use_source_department'='true' THEN
      IF dept IS NULL THEN issue:='overhead_department_required';END IF;
    ELSE
      IF dept IS NOT NULL AND dept IS DISTINCT FROM (p.target->>'department_id')::bigint THEN issue:='project_department_conflict';END IF;
      dept:=(p.target->>'department_id')::bigint;
    END IF;proj:=NULL;
    IF issue IS NULL AND NOT COALESCE(project_budget_live.master_scope(p_company,dept),false) THEN issue:='department_scope_changed';END IF;
   END IF;
  END IF;
 ELSE scope:=CASE WHEN dept IS NULL THEN 'company' ELSE 'department' END;END IF;
 IF issue IS NULL AND scope='department' AND dept IS NOT NULL
 AND project_budget_live.erp_norm(project_code)='' AND project_budget_live.erp_norm(project_name)=''
 AND EXISTS(SELECT 1 FROM workspace_org_private.company_business_profile cp WHERE cp.company_id=p_company AND cp.business_model='direct_sales')
 THEN RETURN jsonb_build_object('scope','sales','department_id',dept,'project_id',NULL,'cost_key','revenue','cost_role','non_operating'); END IF;
 IF issue IS NOT NULL OR scope IS DISTINCT FROM 'project' THEN RETURN jsonb_build_object('scope','exception','issue','project_revenue_'||coalesce(issue,'project_mapping_required')); END IF;
 RETURN jsonb_build_object('scope',scope,'department_id',dept,'project_id',proj,'cost_key',cost_key,'cost_role',cost_role);
END $function$;
CREATE OR REPLACE FUNCTION project_budget_live.erp_classify(p_company uuid, r jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE s project_budget_live.sales_reference%rowtype; a project_budget_live.sales_revenue_account%rowtype; old jsonb; d project_budget_live.erp_mapping%rowtype;
 cat text:=project_budget_live.erp_norm(r->>'account_category'); flag text:=project_budget_live.erp_norm(r->>'expense_flag'); source_code text:=btrim(coalesce(r->>'project_code',''));
BEGIN
 SELECT * INTO s FROM project_budget_live.sales_reference WHERE company_id=p_company AND sales_reference.code=ltrim(source_code,'0');
 IF NOT FOUND THEN
  SELECT * INTO a FROM project_budget_live.sales_revenue_account WHERE company_id=p_company AND code=r->>'account_code';
  IF FOUND THEN
   old:=project_budget_live.erp_classify_without_sales(p_company,r||jsonb_build_object('project_code','','project_name','','department_code','','department_name',''));
   IF NOT a.enabled OR project_budget_live.erp_norm(a.name) IS DISTINCT FROM project_budget_live.erp_norm(r->>'account_name') OR a.category IS DISTINCT FROM cat OR a.expense_flag IS DISTINCT FROM flag OR old->>'scope' IS DISTINCT FROM 'ignore' THEN RETURN jsonb_build_object('scope','exception','issue','project_revenue_account_conflict'); END IF;
   RETURN project_budget_live.erp_project_revenue_dimension(p_company,r);
  ELSIF cat='revenue' THEN RETURN jsonb_build_object('scope','exception','issue','project_revenue_mapping_required'); END IF;
  old:=project_budget_live.erp_classify_without_sales(p_company,r);
  IF old->>'scope'='department' AND old->>'cost_role'='direct'
     AND project_budget_live.erp_norm(r->>'project_code')='' AND project_budget_live.erp_norm(r->>'project_name')=''
     AND EXISTS(SELECT 1 FROM workspace_org_private.company_business_profile cp WHERE cp.company_id=p_company AND cp.business_model='direct_sales')
  THEN RETURN old||jsonb_build_object('scope','sales');END IF;
  RETURN old;
 END IF;
 -- Disabled references must not silently fall back to a project or department.
 -- Non-cost/non-revenue balance sheet lines are ignored before dimension checks.
 old:=project_budget_live.erp_classify_without_sales(p_company,r||jsonb_build_object('project_code','','project_name','','department_code','','department_name',''));
 SELECT * INTO a FROM project_budget_live.sales_revenue_account WHERE company_id=p_company AND sales_revenue_account.code=r->>'account_code';
 IF old->>'scope'='ignore' AND a.code IS NULL AND cat<>'revenue' THEN RETURN old; END IF;
 -- Previously approved corporate-cost override takes precedence over project/sales dimensions.
 -- It is not a revenue override: exact sales revenue/account mismatches still stay unresolved.
 IF a.code IS NULL AND cat<>'revenue' AND old->>'scope'='company' AND old->>'cost_key' IS NOT NULL THEN
  SELECT * INTO d FROM project_budget_live.erp_mapping WHERE company_id=p_company AND kind='department' AND erp_mapping.code=btrim(r->>'department_code');
  IF d.code IS NOT NULL AND project_budget_live.erp_norm(d.name)=project_budget_live.erp_norm(r->>'department_name') AND d.target->>'scope'='company' AND d.target->>'override_project'='true' THEN
   RETURN project_budget_live.erp_classify_without_sales(p_company,r);
  END IF;
 END IF;
 IF NOT s.enabled OR project_budget_live.erp_norm(s.name)<>project_budget_live.erp_norm(r->>'project_name') OR EXISTS(SELECT FROM project_budget_live.erp_mapping m WHERE m.company_id=p_company AND m.kind='project' AND ltrim(m.code,'0')=s.code AND m.target->>'scope'='project') OR EXISTS(SELECT FROM budget_v2.orders o CROSS JOIN LATERAL unnest(array_prepend(o.primary_department_id,coalesce(o.secondary_department_ids,'{}'::bigint[]))) dd(dept) WHERE ltrim(substring(btrim(o.code) FROM '^([0-9]+)'),'0')=s.code AND project_budget_live.erp_project_scope_ok(p_company,dd.dept,o.project_id)) THEN RETURN jsonb_build_object('scope','exception','issue',CASE WHEN a.code IS NOT NULL OR cat='revenue' THEN 'sales_revenue_reference_mismatch' ELSE 'sales_reference_mismatch' END);END IF;
 IF NOT coalesce(project_budget_live.master_scope(p_company,s.department_id),false) THEN RETURN jsonb_build_object('scope','exception','issue',CASE WHEN a.code IS NOT NULL OR cat='revenue' THEN 'sales_revenue_department_scope_changed' ELSE 'sales_department_scope_changed' END);END IF;
 IF project_budget_live.erp_norm(r->>'department_code')<>'' OR project_budget_live.erp_norm(r->>'department_name')<>'' THEN
  SELECT * INTO d FROM project_budget_live.erp_mapping WHERE company_id=p_company AND kind='department' AND erp_mapping.code=btrim(r->>'department_code');
  IF d.code IS NULL OR project_budget_live.erp_norm(d.name)<>project_budget_live.erp_norm(r->>'department_name') OR d.target->>'scope' IS DISTINCT FROM 'department' OR (d.target->>'department_id')::bigint IS DISTINCT FROM s.department_id THEN RETURN jsonb_build_object('scope','exception','issue',CASE WHEN a.code IS NOT NULL OR cat='revenue' THEN 'sales_revenue_department_conflict' ELSE 'sales_department_conflict' END); END IF;
 END IF;
 IF a.code IS NOT NULL THEN
  IF NOT a.enabled OR project_budget_live.erp_norm(a.name)<>project_budget_live.erp_norm(r->>'account_name') OR a.category IS DISTINCT FROM cat OR a.expense_flag IS DISTINCT FROM flag OR old->>'scope' IS DISTINCT FROM 'ignore' THEN RETURN jsonb_build_object('scope','exception','issue','sales_revenue_account_conflict'); END IF;
  RETURN jsonb_build_object('scope','sales','department_id',s.department_id,'project_id',NULL,'cost_key','revenue','cost_role','non_operating');
 ELSIF cat='revenue' THEN RETURN jsonb_build_object('scope','exception','issue','sales_revenue_mapping_required');
 ELSIF old->>'scope'='exception' THEN RETURN old;
 END IF;
 RETURN old||jsonb_build_object('scope',CASE WHEN old->>'cost_role'='direct' THEN 'sales' ELSE 'department' END,'department_id',s.department_id,'project_id',NULL);
END $function$;
DO $verify$
DECLARE peg uuid; gie uuid; fab bigint; snapshot jsonb; raw record;
BEGIN
 SELECT id INTO STRICT peg FROM pras_private.companies WHERE code='PEG';
 SELECT id INTO STRICT gie FROM pras_private.companies WHERE code='GIE';
 SELECT id INTO STRICT fab FROM budget_v2.departments WHERE code='003';
 SELECT original_structure INTO STRICT snapshot FROM workspace_org_private.company_reorganization_audit WHERE event_id='2026-12-31-group-split';
 IF (SELECT count(*) FROM pras_private.companies)<>6 OR (SELECT count(*) FROM workspace_org_private.company_business_profile WHERE business_model='direct_sales')<>2 THEN RAISE EXCEPTION 'Unexpected company profile count';END IF;
 IF EXISTS(SELECT 1 FROM workspace_org_private.company_departments GROUP BY shared_department_id HAVING count(*)<>1) THEN RAISE EXCEPTION 'Ambiguous company owner';END IF;
 IF EXISTS(SELECT 1 FROM budget_v2.orders o WHERE o.primary_department_id=fab AND workspace_org_private.shared_project_order_company(o.id) IS DISTINCT FROM gie) THEN RAISE EXCEPTION 'Fabrication order owner not preserved';END IF;
 IF (SELECT count(*) FROM budget_v2.orders WHERE primary_department_id=fab)<>10 THEN RAISE EXCEPTION 'Project order count changed'; END IF;
 IF (SELECT count(*) FROM workspace_org_private.department_cost_centers WHERE code IN ('GIE-WORKSHOP','GIE-SITE','TS-WORKSHOP','TS-SITE','PR-COFE','PR-SWEETS','PR-MAIN','PR-SHISHA'))<>8 THEN RAISE EXCEPTION 'Incorrect centers';END IF;
 FOR raw IN SELECT value old FROM jsonb_array_elements(coalesce(snapshot->'drafts','[]')) LOOP
  IF NOT EXISTS(SELECT 1 FROM project_budget_live.budgets b WHERE b.id=(raw.old->>'id')::uuid AND b.workflow_company_id=gie AND md5((b.document-'companyId'-'companyName'-'referenceCompanyName')::text)=raw.old->>'content_hash' AND b.stage='draft') THEN
   RAISE EXCEPTION 'Budget content changed or wrong owner';
  END IF;
 END LOOP;
 IF EXISTS(SELECT 1 FROM project_budget_live.erp_import_batch) THEN RAISE EXCEPTION 'Unexpected actual import records';END IF;
 IF EXISTS(SELECT 1 FROM project_budget_live.erp_mapping m WHERE m.kind='department' AND m.target->>'scope'='department' AND NOT project_budget_live.master_scope(m.company_id,(m.target->>'department_id')::bigint)) THEN RAISE EXCEPTION 'Invalid actual classification after split';END IF;
END $verify$;

COMMIT;
