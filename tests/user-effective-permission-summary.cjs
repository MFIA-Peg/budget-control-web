const assert=require('node:assert/strict'),fs=require('node:fs'),path=require('node:path'),vm=require('node:vm');
const {PGlite}=require('@electric-sql/pglite');
const {JSDOM}=require('jsdom');
const root=path.resolve(__dirname,'..');
const nick='00000000-0000-0000-0000-000000000001',master='00000000-0000-0000-0000-000000000002',empty='00000000-0000-0000-0000-000000000003',co='00000000-0000-0000-0000-000000000011',co2='00000000-0000-0000-0000-000000000012';
(async()=>{
 const db=new PGlite();
 await db.exec(`
 create role anon;create role authenticated;
 create schema budget_v2;create schema pras_private;create schema workspace_org_private;
 create function budget_v2.require_workspace_system_admin() returns void language plpgsql as $$
 begin if current_setting('test.admin',true) is distinct from 'yes' then raise exception 'Admin only' using errcode='42501';end if;end $$;
 create table budget_v2.members(user_id uuid primary key,active boolean,system_admin boolean,removed_at timestamptz);
 create table budget_v2.shared_companies(id uuid,name text);
 create table pras_private.departments(id bigint,shared_id bigint,name text);
 create table pras_private.central_effective(member uuid,path text,company_id uuid,department_id text,portal text);
 create table pras_private.master_user_grants(member uuid,enabled boolean);
 create table workspace_org_private.operational_master_portal_scope(member uuid,company_id uuid);
 create table workspace_org_private.pricing_effective_assignments(member uuid,company_id uuid,department_id bigint,path text,role_code text,permission_code text,company text,department text);
 insert into budget_v2.members values ('${nick}',true,false,null),('${master}',true,false,null),('${empty}',true,false,null);
 insert into budget_v2.shared_companies values ('${co}','Power Energy'),('${co2}','Other');
 insert into pras_private.departments values (7,29,'Procurement'),(8,16,'Financial'),(9,50,'Operations');
 insert into pras_private.central_effective values
  ('${nick}','${co}/7/pras/creator/add','${co}','7','pras'),
  ('${nick}','${co}/7/pras/report/read','${co}','7','pras'),
  ('${master}','${co}/8/pras/accounting/post','${co}','8','pras'),
  ('${master}','${co}/7/budget/entry/add','${co}','7','budget'),
  ('${master}','${co}/9/budget/reviewer/review','${co}','9','budget');
 insert into workspace_org_private.pricing_effective_assignments values
  ('${nick}','${co}',29,'${co}/29/pricing/entry/issue','entry','issue','Power Energy','Procurement'),
  ('${nick}','${co}',29,'${co}/29/pricing/entry/add','entry','add','Power Energy','Procurement'),
  ('${master}','${co}',16,'${co}/16/pricing/reviewer/review','reviewer','review','Power Energy','Financial');
 insert into pras_private.master_user_grants values ('${master}',true);
 insert into workspace_org_private.operational_master_portal_scope values ('${master}','${co}');
 `);
 await db.exec(fs.readFileSync(path.join(root,'supabase/migrations/20261220113000_effective_user_permission_summary.sql'),'utf8'));
 const run=async(ids)=>(await db.query('select public.budget_v2_user_effective_permission_summary($1::uuid[]) as result',[ids])).rows[0].result;
 await assert.rejects(()=>run([nick]),e=>e.code==='42501');
 assert.equal((await db.query("select has_function_privilege('anon','public.budget_v2_user_effective_permission_summary(uuid[])','execute') as allowed")).rows[0].allowed,false);
 await db.exec("select set_config('test.admin','yes',false)");
 await assert.rejects(()=>run([nick,nick]),e=>e.code==='22023');
 assert.equal((await run([nick])).length,1);
 const summaries=await run([nick,master,empty]), n=summaries.find(x=>x.user_id===nick),m=summaries.find(x=>x.user_id===master);
 assert.equal(n.permissions.length,4);assert(n.permissions.every(x=>x.department_id==='29'&&x.company_id===co&&!x.role_code.includes('approver')));
 assert(m.pras_master&&m.operational_master);assert.equal(m.permissions.length,4);
 assert.equal(summaries.find(x=>x.user_id===empty).permissions.length,0);
 const html=fs.readFileSync(path.join(root,'user-admin.html'),'utf8');
 const actual=html.slice(html.indexOf('async function loadMemberPage('),html.indexOf('let scopedAssignmentTarget'));
 const dom=new JSDOM('<table><tbody id="rows"></tbody></table><button id="user-previous"></button><button id="user-next"></button><button id="user-page-retry"></button><div id="user-page-status"></div>');
 const users=[{display_name:'Nick',user_id:nick,email:'nick@example.test',active:true,role_code:'restricted'},{display_name:'Operational substitute',user_id:master,email:'master@example.test',active:true},{display_name:'Empty',user_id:empty,email:'empty@example.test',active:true}];
 let fail=false;
 const org={choices:[{id:co,name:'Power Energy',departments:[{id:29,name:'Procurement'},{id:16,name:'Financial'},{id:50,name:'Operations'}]}]};
 const context=vm.createContext({window:dom.window,document:dom.window.document,users,membersPerPage:20,memberPageRequest:0,memberPage:0,console,
 $:s=>dom.window.document.querySelector(s),esc:s=>String(s).replaceAll('&','&amp;').replaceAll('<','&lt;'),pagePermissions:async a=>a.map(()=>({})),
 rpc:async (fn,args)=>fn==='employee_home_read'?{...org,home:{company_id:co,department_id:args.p_user===master?16:29}}:fail?Promise.reject(Error('failure')):summaries,
 isSystemAdministrator:()=>false});
 vm.runInContext(fs.readFileSync(path.join(root,'user-permission-summary.js'),'utf8'),context);context.UserPermissionSummary=context.window.UserPermissionSummary;
 vm.runInContext(actual,context);await vm.runInContext('loadMemberPage(0)',context);
 const groups=dom.window.document.querySelectorAll('#rows .employee-summary-start');
 assert.equal(groups.length,3);
 assert.equal(groups[0].cells[0].textContent,'Nick');
 assert(groups[0].cells[2].textContent.includes('PRAS: Initiator'));
 assert(groups[0].cells[2].textContent.includes('Supplier Pricing: Procurement Officer'));
 assert(groups[0].cells[4].textContent.includes('Create payment request'));
 assert(groups[0].cells[4].textContent.includes('Issue Vendor PO'));
 assert(!groups[0].textContent.includes('No access'));assert.equal(groups[0].cells[0].rowSpan,1);
 assert(groups[1].textContent.includes('Operational Master'));assert(groups[1].cells[0].rowSpan>1);
 assert(groups[2].textContent.includes('No access'));
 fail=true;await vm.runInContext('loadMemberPage(0)',context);
 assert(dom.window.document.querySelector('#rows .employee-summary-start').textContent.includes('Permissions unavailable'));
 assert(!dom.window.document.querySelector('#rows .employee-summary-start').textContent.includes('No access'));
 assert(html.includes('employee-summary-start td{border-top:2px solid')&&html.includes('vertical-align:top'));
 for(const part of html.matchAll(/<script\b[^>]*>([\s\S]*?)<\/script>/g))if(part[1].trim())new vm.Script(part[1]);
 await db.close();dom.window.close();
 console.log('PASS: admin-only batch; exact portal/department grants; actual Users table renders Nick with both portals, Master groups, no false No access, unavailable state and role isolation');
})().catch(e=>{console.error(e.message,e.code);process.exit(1)});
