const assert=require('node:assert/strict');
const fs=require('node:fs');
const path=require('node:path');
const {PGlite}=require('@electric-sql/pglite');
const migration=fs.readFileSync(path.resolve(__dirname,'../supabase/migrations/20261220135000_budget_intake_catalog_options.sql'),'utf8');
(async()=>{
 const db=new PGlite();
 try{
  await db.exec(`
   create role anon; create role authenticated;
   create schema auth; create schema workspace_org_private; create schema budget_v2;
   create schema project_budget_live; create schema workspace_operations_impl;
   create function auth.uid() returns uuid language sql stable as $$select current_setting('test.actor')::uuid$$;
   create table workspace_org_private.employee_home_org(user_id uuid,company_id uuid,shared_department_id bigint);
   create table workspace_org_private.company_departments(company_id uuid,shared_department_id bigint);
   create table budget_v2.departments(id bigint,name text);
   create table budget_v2.customers(id bigint,name text);
   create table budget_v2.projects(id bigint,name text,customer_id bigint,department_id bigint,start_date date,end_date date);
   create table budget_v2.orders(id bigint,order_number text,code text,project_id bigint,customer_id bigint,primary_department_id bigint,start_date date,end_date date);
   create table budget_v2.department_customers(customer_id bigint,department_id bigint);
   create table project_budget_live.budgets(source_order_id bigint);
   create table project_budget_live.master_requests(id uuid,company_id uuid,department_id bigint,state text,created_by uuid,department_reviewer uuid,created_at timestamptz,expected_snapshot jsonb);
   create function budget_v2.require_operations_identity() returns void language sql as $$ select $$;
   create function project_budget_live.workflow_actor_session() returns void language sql as $$ select $$;
   create function public.budget_v2_access() returns jsonb language sql as $$ select '{}'::jsonb $$;
   create function project_budget_live.master_scope(co uuid,dep bigint) returns boolean language sql as $$
    select exists(select from workspace_org_private.company_departments d where d.company_id=co and d.shared_department_id=dep) $$;
   create function project_budget_live.workflow_role_allowed(co uuid,dep bigint,r text,a text) returns boolean language sql as $$
    select r='entry' and auth.uid()::text like '%0001' and exists(select from workspace_org_private.employee_home_org e where e.user_id=auth.uid() and e.company_id=co and e.shared_department_id=dep) $$;
   create function project_budget_live.workflow_company_department(uuid,text) returns bigint language sql as $$ select 1::bigint $$;
   create function project_budget_live.shared_depts(oid bigint) returns bigint[] language sql as $$ select array(select primary_department_id from budget_v2.orders where id=oid) $$;
   create function project_budget_live.workflow_allowed_for_all(co uuid,deps bigint[],r text,a text) returns boolean language sql as $$
    select cardinality(deps)>0 and (select bool_and(project_budget_live.workflow_role_allowed(co,dep,r,a)) from unnest(deps) dep) $$;
   create function public.project_budget_master_workspace() returns jsonb language sql as $$ select '{}'::jsonb $$;
   revoke all on function public.project_budget_master_workspace() from public,anon;
   grant execute on function public.project_budget_master_workspace() to authenticated;
   insert into workspace_org_private.employee_home_org values
    ('00000000-0000-0000-0000-000000000001','00000000-0000-0000-0000-000000000011',1),
    ('00000000-0000-0000-0000-000000000002','00000000-0000-0000-0000-000000000011',1);
   insert into workspace_org_private.company_departments values
    ('00000000-0000-0000-0000-000000000011',1),('00000000-0000-0000-0000-000000000012',2);
   insert into budget_v2.departments values (1,'Fabrication'),(2,'Other Company');
   insert into budget_v2.customers values (10,'Customer Alpha'),(20,'Customer Beta');
   insert into budget_v2.department_customers values (10,1),(20,2);
   insert into budget_v2.projects values (11,'Project Alpha',10,1,null,null),(21,'Project Beta',20,2,null,null);
   insert into budget_v2.orders values (12,'PO-A','ERP-A',11,10,1,null,null),(22,'PO-B','ERP-B',21,20,2,null,null);
  `);
  await db.exec(migration);
  const results=async actor=>{
   await db.exec(`set test.actor='${actor}'`);
   const {rows:[r]}=await db.query('select public.project_budget_master_workspace() as master,workspace_operations_impl.project_budget_catalog() as catalog');
   return r;
  };
  const allowed=await results('00000000-0000-0000-0000-000000000001');
  assert.equal(allowed.master.department,'Fabrication');
  assert.deepEqual(allowed.master.customers.map(x=>x.id),[10]);
  assert.deepEqual(allowed.master.projects.map(x=>[x.id,x.customer_id]),[[11,10]]);
  assert.deepEqual(allowed.catalog.orders.map(x=>[x.id,x.customer_id,x.project_id,x.erp_code]),[[12,10,11,'ERP-A']]);
  const denied=await results('00000000-0000-0000-0000-000000000002');
  assert.deepEqual(denied.master.projects,[]);assert.deepEqual(denied.catalog.orders,[]);assert.equal(denied.master.department,null);
  const {rows:[acl]}=await db.query("select has_function_privilege('anon','public.project_budget_master_workspace()','execute') anon_exec,has_function_privilege('authenticated','public.project_budget_master_workspace()','execute') user_exec");
  assert.deepEqual(acl,{anon_exec:false,user_exec:true});
  console.log('PASS: catalog selection metadata is restricted to the existing company, department and initiator scope; unchanged RPC grants');
 }finally{await db.close();}
})().catch(e=>{console.error(e);process.exit(1)});
