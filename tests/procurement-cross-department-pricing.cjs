const assert=require('node:assert/strict'),fs=require('node:fs'),path=require('node:path'),vm=require('node:vm');
const {PGlite}=require('@electric-sql/pglite');
(async()=>{
 const db=new PGlite(),u='00000000-0000-0000-0000-000000000001',other='00000000-0000-0000-0000-000000000002',fin='00000000-0000-0000-0000-000000000003',synthetic='00000000-0000-0000-0000-000000000004',co='00000000-0000-0000-0000-000000000011',foreign='00000000-0000-0000-0000-000000000012';
 await db.exec(`
 create role anon;create role authenticated;create schema auth;create schema budget_v2;create schema pras_private;create schema workspace_org_private;create schema workspace_operations_impl;create schema project_budget_live;create schema central_read;
 create function auth.uid() returns uuid language sql stable as $$ select nullif(current_setting('test.actor',true),'')::uuid $$;
 create table budget_v2.members(user_id uuid,active bool,system_admin bool,finance_admin bool,removed_at timestamptz,display_name text,username text);
 create table budget_v2.pricing_members(user_id uuid,active bool,can_read bool,can_add bool,can_edit bool);
 create table budget_v2.member_department_access(user_id uuid,can_view bool);
 create table pras_private.departments(id bigint,shared_id bigint);
 create table workspace_org_private.company_departments(company_id uuid,shared_department_id bigint);
 create table workspace_org_private.pricing_assignment_grants(member uuid,company_id uuid,shared_department_id bigint,role_code text,permission_code text);
 create table workspace_org_private.pricing_effective_assignments(member uuid,company_id uuid,department_id bigint,role_code text,permission_code text);
 create view workspace_org_private.pricing_workflow_leaves as select e.member,e.company_id,d.id::text department_id,'pricing'::text portal,concat_ws('/',e.company_id,d.id,'pricing',e.role_code,e.permission_code) path from workspace_org_private.pricing_effective_assignments e join pras_private.departments d on d.shared_id=e.department_id;
 create view workspace_org_private.pricing_workflow_choices as select distinct c.company_id,d.id::text department_id,'pricing'::text portal from workspace_org_private.company_departments c join pras_private.departments d on d.shared_id=c.shared_department_id;
 create table budget_v2.departments(id bigint,name text);
 create table budget_v2.customers(id bigint,name text);
 create table budget_v2.projects(id bigint,name text,customer_id bigint,department_id bigint);
 create table budget_v2.project_departments(project_id bigint,department_id bigint);
 create table budget_v2.department_customers(customer_id bigint,department_id bigint);
 create table budget_v2.orders(id bigint,code text,project_id bigint,customer_id bigint,primary_department_id bigint,order_number text);
 create table budget_v2.order_departments(order_id bigint,department_id bigint);
 create table budget_v2.pricing_comparisons(comparison_date date,notes text,approved_at timestamptz,is_preliminary bool default false,updated_at timestamptz,reviewer_ids uuid[],id bigint,project_id bigint,department_id bigint,created_by uuid,status text,target_order_id bigint,review_decision text,review_recommendation text,final_decision text,final_decision_reason text,reviewed_at timestamptz,final_decided_at timestamptz,created_at timestamptz,comparison_no text,title text,submitted_at timestamptz,return_reason text);
 create table budget_v2.pricing_items(id bigint,comparison_id bigint,target_department_id bigint,item_code text,description text,quantity numeric,unit text,line_no int);
 create table budget_v2.pricing_line_routes(item_id bigint,comparison_id bigint,stage text,recipient_id uuid,updated_at timestamptz,po_reference text);
 create table budget_v2.pricing_preliminary_reviews(comparison_id bigint,recipient uuid,recipient_role text,state text,updated_at timestamptz);
 create table budget_v2.pricing_review_rounds(comparison_id bigint,submitted_at timestamptz,po_reference text,finance_outcome text,preliminary_at timestamptz,finance_note text,purchasing_note text,issued_at timestamptz);
 create table budget_v2.pricing_comparison_revisions(id bigint,comparison_id bigint,revision_no integer,status text,creator_id uuid);
 create table budget_v2.pricing_item_master(item_code text,description text,unit text,main_group_id bigint,sub_group_id bigint,active bool);
 create table budget_v2.pricing_item_groups(id bigint,name text,parent_group_id bigint,active bool);
 create table budget_v2.pricing_suppliers(name text,is_active bool);
 create table budget_v2.categories(code text,name text);
 create table budget_v2.pricing_comparison_suppliers(id bigint,comparison_id bigint,supplier_id bigint,supplier_name_snapshot text,sort_order int,payment_terms text,supply_terms text,delivery_notes text,quote_attachment_path text);
 create table budget_v2.pricing_awards(comparison_id bigint,item_id bigint,offer_id bigint);
 create table budget_v2.pricing_offers(id bigint,comparison_id bigint,item_id bigint,comparison_supplier_id bigint,gross_unit_price_sar numeric,discount_percent numeric,alternative_key uuid,alternative_description text,price_note text);
 create table budget_v2.pricing_audit_log(id bigint,details jsonb,created_at timestamptz,entity_type text,entity_id bigint,action text);
 create function budget_v2.pricing_workflow_supervisor(uuid) returns boolean language sql stable as $$ select false $$;
 create function budget_v2.pricing_current_comparison_progress(bigint,boolean) returns jsonb language sql stable as $$select '{}'::jsonb$$;
 create function workspace_org_private.pricing_company_for_record(prj bigint,dept bigint) returns uuid language sql stable as $$
  select case when count(*)=1 then min(company_id::text)::uuid end from workspace_org_private.company_departments d
  where shared_department_id=dept and (prj is null or exists(select 1 from budget_v2.projects p join workspace_org_private.company_departments o on o.shared_department_id=p.department_id and o.company_id=d.company_id where p.id=prj))
 $$;
 create function public.budget_v2_my_pricing_assignments() returns jsonb language sql stable as $$
 select coalesce(jsonb_agg(to_jsonb(e)||jsonb_build_object('portal','pricing')),'[]'::jsonb)
 from workspace_org_private.pricing_effective_assignments e where member=auth.uid() and current_setting('test.mfa',true)='yes' $$;
 create function budget_v2.can_access_pricing_department(d bigint,permission text) returns boolean language sql stable as $$ select coalesce(auth.uid()='${u}'::uuid and d=1,false) $$;
 create function project_budget_live.shared_depts(o bigint) returns bigint[] language sql stable as $$select array_agg(department_id) from budget_v2.order_departments where order_id=o$$;
 create function central_read.pricing_items() returns setof budget_v2.pricing_items language sql stable as $$select * from budget_v2.pricing_items$$;
 create function central_read.pricing_comparisons() returns setof budget_v2.pricing_comparisons language sql stable as $$select * from budget_v2.pricing_comparisons where created_by=auth.uid()$$;
 create function public.budget_v2_pricing_my_comparisons_unscoped() returns jsonb language sql stable as $$ select coalesce(jsonb_agg(jsonb_build_object('id',id)),'[]') from central_read.pricing_comparisons() $$;
 create function public.budget_v2_pricing_get_editable_unscoped(bigint) returns jsonb language sql stable as $$select '{}'::jsonb$$;
 create function public.budget_v2_pricing_save_supplier_terms_unscoped(bigint,jsonb) returns jsonb language sql stable as $$select '{}'::jsonb$$;
 create function public.budget_v2_pricing_master_data() returns jsonb language sql stable as $$select '{}'::jsonb$$;
 insert into budget_v2.members values ('${u}',true,false,false,null,'Officer','officer'),('${other}',true,false,false,null,'Other','other'),('${fin}',true,false,false,null,'Finance','finance'),('${synthetic}',true,false,false,null,'Synthetic','synthetic');
 insert into budget_v2.pricing_members values('${other}',true,true,true,true);
 insert into budget_v2.member_department_access values('${u}',true);
 insert into pras_private.departments values(10,1),(20,2),(30,3),(40,4);
 insert into workspace_org_private.company_departments values('${co}',1),('${co}',2),('${foreign}',3),('${co}',4);
 insert into budget_v2.departments values(1,'Procurement'),(2,'Operations'),(3,'Foreign'),(4,'Financial');
 insert into budget_v2.customers values(1,'Home client'),(2,'Operations client'),(3,'Foreign client');
 insert into budget_v2.projects values(1,'Home project',1,1),(2,'Operations project',2,2),(3,'Foreign project',3,3);
 insert into budget_v2.orders values(1,'ERP1',1,1,1,'PO1'),(2,'ERP2',2,2,2,'PO2'),(3,'ERP3',3,3,3,'PO3');
 insert into budget_v2.order_departments values(1,1),(2,2),(3,3);
 insert into workspace_org_private.pricing_assignment_grants select '${u}'::uuid,'${co}'::uuid,1,'entry',p from unnest(array['add','edit','submit','issue','export']) x(p);
 insert into workspace_org_private.pricing_effective_assignments select member,company_id,shared_department_id,role_code,permission_code from workspace_org_private.pricing_assignment_grants;
 insert into workspace_org_private.pricing_assignment_grants values('${fin}','${co}',4,'approver','approve'),('${fin}','${co}',4,'approver','return');
 insert into workspace_org_private.pricing_effective_assignments values('${fin}','${co}',4,'approver','approve'),('${fin}','${co}',4,'approver','return'),('${synthetic}','${co}',1,'entry','add');
 insert into budget_v2.pricing_comparisons(id,project_id,department_id,created_by,status,target_order_id,created_at,submitted_at,title)
 values(100,2,2,'${u}','draft',2,now(),now(),'Own cross department'),(101,2,2,'${other}','line_workflow',2,now(),now(),'Another employee');
 insert into budget_v2.pricing_comparisons(id,project_id,department_id,created_by,status,target_order_id) values(102,3,3,'${u}','draft',3);
 insert into budget_v2.pricing_items(id,comparison_id,target_department_id) values(1000,101,2);
 insert into budget_v2.pricing_line_routes(item_id,comparison_id,stage,recipient_id,updated_at) values(1000,101,'finance','${fin}',now());
 `);
 const migration=fs.readFileSync(path.join(__dirname,'../supabase/migrations/20261220114000_procurement_cross_department_operations.sql'),'utf8');
 await db.exec('begin;'+migration.split('-- PRICING SECTION')[1].split('-- PRAS SECTION')[0]+'commit;');
 await db.exec(`create function workspace_org_private.pricing_scope_matches(p_project bigint,p_dept bigint,p_permission text,p_status text,p_owner uuid,p_outcome text,p_issued boolean) returns boolean language sql stable as $$
 select workspace_org_private.pricing_officer_can(workspace_org_private.pricing_company_for_record(p_project,p_dept),d.id::text,p_permission,p_status,p_owner,p_outcome,p_issued) from pras_private.departments d where d.shared_id=p_dept $$;
 create function public.budget_v2_pricing_my_submissions() returns jsonb language sql stable as $$select workspace_operations_impl.budget_v2_pricing_my_submissions()$$;
 create function public.budget_v2_pricing_my_comparisons() returns jsonb language sql stable as $$select workspace_operations_impl.budget_v2_pricing_my_comparisons()$$;
 `);
 await db.exec("create or replace function public.budget_v2_pricing_master_data() returns jsonb language sql stable as $$select workspace_operations_impl.budget_v2_pricing_master_data()$$;create or replace function central_read.pricing_comparisons() returns setof budget_v2.pricing_comparisons language sql stable as $$select * from budget_v2.pricing_comparisons c where workspace_org_private.pricing_independent_visible(c.id,false)$$;");
 await db.exec(`create function workspace_org_private.pricing_scoped_finance_line_action(p_item bigint,p_permission text) returns boolean language sql stable set search_path='' as $fixture$
 select exists (
  select 1 from budget_v2.pricing_line_routes r
  join budget_v2.pricing_items i on i.id=r.item_id and i.comparison_id=r.comparison_id
  join budget_v2.pricing_comparisons c on c.id=r.comparison_id
  cross join lateral (select workspace_org_private.pricing_company_for_record(c.project_id,c.department_id) company_id) org
  where r.item_id=p_item and r.recipient_id=auth.uid() and r.stage='finance' and c.status='line_workflow'
   and c.created_by<>auth.uid() and p_permission in('approve','return')
   and workspace_org_private.pricing_company_for_record(c.project_id,coalesce(i.target_department_id,c.department_id))=org.company_id
   and workspace_org_private.pricing_has_scoped_action(auth.uid(),org.company_id,c.department_id,'pricing','approver',p_permission)
   and workspace_org_private.pricing_has_scoped_action(auth.uid(),org.company_id,coalesce(i.target_department_id,c.department_id),'pricing','approver',p_permission)
 )
$fixture$;`);
 const q=async(sql,params=[])=> (await db.query(sql,params)).rows;
 const actor=async(id)=>q("select set_config('test.actor',$1,false),set_config('test.mfa','yes',false)",[id]);
 const cross=async(actorId,company,dept,permission)=>(await q('select workspace_org_private.pricing_cross_department_officer($1,$2,$3,$4) v',[actorId,company,dept,permission]))[0].v;
 await actor(u);
 assert.equal(await cross(u,co,2,'add'),true);assert.equal(await cross(u,co,2,'issue'),true);
 assert.equal(await cross(u,co,2,'export'),false);assert.equal(await cross(u,foreign,3,'add'),false);assert.equal(await cross(synthetic,co,2,'add'),false);
 const officer=async(permission,status,creator,outcome,issued)=>(await q('select workspace_org_private.pricing_officer_can($1,$2,$3,$4,$5,$6,$7) v',[co,'20',permission,status,creator,outcome,issued]))[0].v;
 assert.equal(await officer('add','new',u,null,false),true);assert.equal(await officer('add','new',other,null,false),false);
 assert.equal(await officer('edit','draft',u,null,false),true);assert.equal(await officer('edit','draft',other,null,false),false);
 assert.equal(await officer('issue','approved',u,'approved',false),true);assert.equal(await officer('issue','draft',u,null,false),false);assert.equal(await officer('issue','approved',u,'approved',true),false);
 const scope=async(role,permission)=>(await q('select workspace_org_private.pricing_has_scoped_action($1,$2,2,$3,$4,$5) v',[u,co,'pricing',role,permission]))[0].v;
 assert.equal(await scope('entry','submit'),true);assert.equal(await scope('approver','approve'),false);assert.equal(await scope('reviewer','review'),false);
 const m=(await q('select workspace_operations_impl.budget_v2_pricing_master_data() v'))[0].v;assert.deepEqual(m.departments.map(x=>x.id).sort(),[1,2,4]);assert.equal(m.departments.find(x=>x.id===2).company_id,co);assert.deepEqual(m.orders.map(x=>x.id).sort(),[1,2]);
 const tender=(await q('select workspace_operations_impl.budget_v2_pricing_tender_catalog() v'))[0].v;assert.deepEqual(tender.orders.find(x=>x.id===2).department_ids,[2]);
 const visible=async(id,download)=> (await q('select workspace_org_private.pricing_independent_visible($1,$2) v',[id,download]))[0].v;
 assert.equal(await visible(100,false),true);assert.equal(await visible(100,true),false);assert.equal(await visible(101,false),false);assert.equal(await visible(102,false),false);
 assert.deepEqual((await q('select workspace_operations_impl.budget_v2_pricing_my_comparisons() v'))[0].v.map(x=>x.id),[100]);
 assert.deepEqual((await q('select workspace_operations_impl.budget_v2_pricing_my_submissions() v'))[0].v.map(x=>x.id),[100]);
 assert.equal((await q('select workspace_operations_impl.budget_v2_pricing_categories() v'))[0].v.length,0);
 assert.deepEqual((await q("select workspace_operations_impl.budget_v2_pricing_workspace_list('mine_all') v"))[0].v.map(x=>x.id),[100]);
 await assert.rejects(()=>q("select workspace_operations_impl.budget_v2_pricing_workspace_list('all')"),e=>e.code==='42501');
 await q('select workspace_operations_impl.budget_v2_pricing_get_editable(100)');
 await assert.rejects(()=>q('select workspace_operations_impl.budget_v2_pricing_get_editable(101)'));
 await q("select workspace_operations_impl.budget_v2_pricing_save_supplier_terms(100,'[]')");
 await assert.rejects(()=>q("select workspace_operations_impl.budget_v2_pricing_save_supplier_terms(101,'[]')"));
 await actor(other);
 await q("update budget_v2.pricing_line_routes set stage='purchasing',recipient_id=$1",[other]);
 const next=async(stage,id)=>(await q('select workspace_org_private.pricing_next_role_eligible(1000,$1,$2) v',[stage,id]))[0].v;
 assert.equal(await next('finance',fin),true);assert.equal(await next('finance',u),false);
 await actor(fin);await q("update budget_v2.pricing_line_routes set stage='finance',recipient_id=$1",[fin]);
 const finScope=async(permission)=>(await q('select workspace_org_private.pricing_has_scoped_action($1,$2,2,$3,$4,$5) v',[fin,co,'pricing','approver',permission]))[0].v;
 assert.equal(await finScope('approve'),true);assert.equal(await finScope('return'),true);assert.equal(await finScope('export'),false);
 const finAction=async(action)=>(await q('select workspace_org_private.pricing_scoped_finance_line_action(1000,$1) v',[action]))[0].v;
 assert.equal(await finAction('approve'),true);assert.equal(await finAction('return'),true);
 await q('update budget_v2.pricing_line_routes set recipient_id=$1',[u]);assert.equal(await finAction('approve'),false);
 await q('update budget_v2.pricing_line_routes set recipient_id=$1',[fin]);
 await q('update budget_v2.pricing_comparisons set created_by=$1 where id=101',[fin]);assert.equal(await finAction('approve'),false);
 await q('update budget_v2.pricing_comparisons set created_by=$1 where id=101',[other]);
 
 assert.equal((await q('select workspace_org_private.pricing_finance_company_duty($1,$2,3,$3) v',[fin,foreign,'approve']))[0].v,false);
 assert.equal(await visible(101,true),false);
 assert.equal(await next('issue',u),true);assert.equal(await next('issue',fin),false);assert.equal(await next('issue',synthetic),false);
 await actor(u);await q("delete from workspace_org_private.pricing_effective_assignments where member=$1 and permission_code='submit'",[u]);assert.equal(await scope('entry','submit'),false);
 await q("select set_config('test.mfa','no',false)");assert.equal(await officer('add','new',u,null,false),false);
 // Exercise exact browser vendor refresh path with a selected cross-department.
 const html=fs.readFileSync(path.join(__dirname,'../supplier-pricing.html'),'utf8');
 const snippet=html.slice(html.indexOf('let canonicalVendors='),html.indexOf('const chooseVendorScope='));
 const calls=[],selected={value:'2'};
 const ctx=vm.createContext({q:()=>selected,pricingMaster:{departments:[{id:2,company_id:co},{id:3,company_id:foreign}]},rpc:async(name,args)=>{calls.push([name,args]);return name==='my_pricing_assignments'?[{department_id:1,company_id:co,role_code:'entry',permission_code:'add'}]:[];},render:()=>{}});
 vm.runInContext(snippet,ctx);await vm.runInContext('refreshCanonicalVendors()',ctx);
 assert.equal(calls[1][1].p_company,co);selected.value='3';await assert.rejects(()=>vm.runInContext('refreshCanonicalVendors()',ctx));
 await db.close();console.log('PASS: pricing catalog across own company, own comparison create/edit/submit/list, named issuer after Finance approval, no third-party read/export/finance/review, no revoked action or other-company vendor lookup; actual named Finance approval/return, not self-approval');
})().catch(e=>{console.error(e.message,e.code);process.exit(1)});
