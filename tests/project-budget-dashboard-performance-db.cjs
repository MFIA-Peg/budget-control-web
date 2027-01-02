const {PGlite}=require('@electric-sql/pglite'),fs=require('node:fs'),path=require('node:path'),assert=require('node:assert/strict');
const root=path.resolve(__dirname,'..'),migration=fs.readFileSync(root+'/supabase/migrations/20270102132200_fast_budget_dashboard_startup.sql','utf8');
const c1='10000000-0000-0000-0000-000000000001',c2='10000000-0000-0000-0000-000000000002',c3='10000000-0000-0000-0000-000000000003';
(async()=>{const db=new PGlite();await db.waitReady;try{
 await db.exec(`create role anon;create role authenticated;create schema project_budget_live;create schema workspace_org_private;create schema budget_v2;
 create table workspace_org_private.company_departments(company_id uuid,shared_department_id bigint); create table budget_v2.departments(id bigint,name text);
 insert into workspace_org_private.company_departments values('${c1}',1),('${c2}',2); insert into budget_v2.departments values(1,'One'),(2,'Two');
 create function project_budget_live.annual_read_company(uuid) returns bool language sql stable as $$ select current_setting('test.actor',true) in ('finance','controller') and $1 in ('${c1}'::uuid,'${c2}'::uuid) $$;
 create function project_budget_live.master_finance_access(uuid) returns bool language sql stable as $$ select current_setting('test.actor',true)='finance' and $1='${c1}'::uuid $$;
 create function project_budget_live.controller_allowed(uuid) returns bool language sql stable as $$ select current_setting('test.actor',true)='controller' and $1='${c2}'::uuid $$;
 create function project_budget_live.annual_department(uuid,bigint) returns bool language sql stable as $$ select exists(select 1 from workspace_org_private.company_departments where company_id=$1 and shared_department_id=$2) $$;
 create function project_budget_live.workflow_role_allowed(uuid,bigint,text,text) returns bool language sql stable as $$ select false $$;
 create function project_budget_live.report_kinds(uuid,bigint[]) returns text[] language sql stable as $$ select case when current_setting('test.actor',true)='manager' and $1='${c1}'::uuid then array['department'] else array[]::text[] end $$;
 create function public.budget_v2_access() returns jsonb language sql stable security definer as $$ select jsonb_build_object('system_admin',current_setting('test.actor',true)='admin') $$;
 create function public.project_budget_catalog() returns jsonb language plpgsql stable security definer as $$ begin if current_setting('test.actor',true)='admin' then raise exception 'must not call';end if;return '{"access":{"can_view":true}}'::jsonb;end $$;
 create function project_budget_live.annual_scope_directory(uuid) returns jsonb language sql stable as $$ select '{}'::jsonb $$;
 create function public.project_budget_annual_company_directory() returns jsonb language sql stable security definer as $$ select jsonb_agg(project_budget_live.annual_scope_directory(c)) from unnest(array['${c1}'::uuid,'${c2}'::uuid]) c $$;
 create function public.project_budget_coverage_report(uuid,integer,bigint) returns jsonb language plpgsql stable security definer as $$ begin if not project_budget_live.annual_read_company($1) then raise exception 'denied' using errcode='42501';end if;return jsonb_build_object('companyId',$1,'year',$2,'totals',jsonb_build_object('securedCost',100));end $$;
`);
 await db.exec(migration);
 for(const role of ['finance','controller','manager','admin']){
 await db.query("select set_config('test.actor',$1,false)",[role]);
 const boot=(await db.query('select public.project_budget_dashboard_startup() j')).rows[0].j;
 if(role==='admin'){assert.equal(boot.access.system_admin,true);assert.equal(boot.catalog,undefined);continue;}
 assert.equal(boot.catalog.access.can_view,true);assert.equal(boot.directory[0].canImport,role==='finance');assert.equal(boot.directory[1].canImport,role==='controller');assert.equal(boot.directory[0].erpFinance,role==='finance');
 const group=(await db.query('select public.project_budget_group_coverage_report($1::uuid[],2027) j',[[c1,c2,c1,c3]])).rows[0].j;assert.equal(group.length,3);assert.equal(group[2].report,null);if(role==='manager')assert.equal(group[0].report,null);else for(const item of group.slice(0,2)){const single=(await db.query('select public.project_budget_coverage_report($1,2027,null) j',[item.company_id])).rows[0].j;assert.deepEqual(item.report,single);}
 console.log(role,'PASS unchanged report output, scope, import flags, denial');
 }
 const grants=(await db.query("select has_function_privilege('anon','public.project_budget_group_coverage_report(uuid[],integer)','execute') anon,has_function_privilege('authenticated','public.project_budget_group_coverage_report(uuid[],integer)','execute') auth,has_function_privilege('anon','public.project_budget_dashboard_startup()','execute') anon_start")).rows[0];assert.equal(grants.anon,false);assert.equal(grants.anon_start,false);assert.equal(grants.auth,true);console.log('PASS grants and bounded request');
 }finally{await db.close();}})().catch(e=>{console.error(e);process.exit(1)});
