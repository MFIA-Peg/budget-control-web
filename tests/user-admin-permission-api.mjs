import assert from 'node:assert/strict';
import {execFileSync} from 'node:child_process';
import {randomUUID} from 'node:crypto';
import {readFileSync} from 'node:fs';
import {join} from 'node:path';
import {setTimeout as delay} from 'node:timers/promises';
import {test} from 'node:test';

const workspace = process.env.RUNNER_TEMP && join(process.env.RUNNER_TEMP, 'budget-prelaunch');
const allowLocalStack = process.env.GITHUB_ACTIONS === 'true' && workspace;
const migration = name => readFileSync(new URL('../supabase/migrations/'+name, import.meta.url), 'utf8');
const password = 'Aa9!'+randomUUID();
const managerEmail = 'manager@example.com';
const memberEmail = 'member@example.com';
const secondEmail = 'second@example.com';

function settings(){
 const result=JSON.parse(execFileSync('supabase',['status','--output','json'],{cwd:workspace,encoding:'utf8',stdio:['ignore','pipe','ignore']}));
 const api=new URL(result.API_URL);
 assert.ok(['127.0.0.1','localhost'].includes(api.hostname),'Expected a loopback Supabase API');
 assert.ok(result.ANON_KEY && result.SERVICE_ROLE_KEY,'Expected disposable local keys');
 return {api:api.origin,anon:result.ANON_KEY,service:result.SERVICE_ROLE_KEY};
}

async function post(api,path,key,body,bearer){
 const response=await fetch(api+path,{
  method:'POST',
  headers:{apikey:key,Authorization:'Bearer '+(bearer??key),'Content-Type':'application/json'},
  body:JSON.stringify(body),
  signal:AbortSignal.timeout(10000),
 });
 return {status:response.status,body:await response.json().catch(()=>null)};
}

function applySql(sql){
 execFileSync('docker',['exec','-i','supabase_db_budget-prelaunch','psql','-X','-U','postgres','-v','ON_ERROR_STOP=1'],
  {input:sql,stdio:['pipe','ignore','inherit']});
}

test('disposable Supabase enforces user administration and Budget permissions over REST',{skip:!allowLocalStack},async(t)=>{
 const {api,anon,service}=settings();
 const users={};
 for(const email of [managerEmail,memberEmail,secondEmail]){
  const created=await post(api,'/auth/v1/admin/users',service,{email,password,email_confirm:true});
  assert.ok([200,201].includes(created.status),'Local Auth user creation returned '+created.status);
  const id=created.body?.id??created.body?.user?.id;
  assert.match(id,/^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i);
  users[email]=id;
 }
 applySql(`
  begin;
  create schema budget_v2;
  create table budget_v2.members(user_id uuid, active bool, finance_admin bool, system_admin bool);
  create table budget_v2.departments(id bigint, name text);
  create table budget_v2.customers(id bigint primary key, name text);
  create table budget_v2.projects(id bigint primary key, department_id bigint, customer_id bigint, name text);
  create table budget_v2.orders(id bigint primary key, project_id bigint, project_manager_id uuid, primary_department_id bigint,
   customer_id bigint, secondary_department_ids bigint[], start_date date, end_date date, order_number text);
  create table budget_v2.order_departments(order_id bigint, department_id bigint);
  create table budget_v2.pricing_po_issuers(user_id uuid, department_id bigint);
  create table budget_v2.portal_department_permissions(user_id uuid, portal_code text, department_id bigint, role_code text,
   can_view bool, can_add bool, can_edit bool, can_delete bool, can_review bool, can_final_approve bool, can_export bool);
  insert into budget_v2.members values ('${users[managerEmail]}',true,true,false),('${users[memberEmail]}',true,false,false),('${users[secondEmail]}',true,false,false);
  insert into budget_v2.departments values (1,'Operations'),(2,'Services');
  insert into budget_v2.portal_department_permissions(user_id,portal_code,department_id,role_code,can_view)
   values ('${users[memberEmail]}','budget',1,'data_entry',true),('${users[secondEmail]}','budget',2,'reviewer',true);
  ${migration('20261206080333_show_user_technical_and_issuer_departments.sql')}
  create function budget_v2.require_budget_view() returns void language plpgsql stable as $$
  begin
   if not exists(select 1 from budget_v2.members m where m.user_id=auth.uid() and m.active and (m.finance_admin or m.system_admin))
    and not exists(select 1 from budget_v2.portal_department_permissions a join budget_v2.members m on m.user_id=a.user_id and m.active
     where a.user_id=auth.uid() and a.portal_code='budget' and a.can_view) then
    raise exception 'Budget department view permission required' using errcode='42501';
   end if;
  end$$;
  create function budget_v2.can_access_budget_department(p_department bigint,p_action text) returns bool language sql stable as $$
   select exists(select 1 from budget_v2.members m where m.user_id=auth.uid() and m.active and (m.finance_admin or m.system_admin))
   or exists(select 1 from budget_v2.portal_department_permissions a join budget_v2.members m on m.user_id=a.user_id and m.active
   where a.user_id=auth.uid() and a.portal_code='budget' and a.department_id=p_department and
   case p_action when 'view' then a.can_view when 'add' then a.can_add when 'edit' then a.can_edit
   when 'delete' then a.can_delete when 'review' then a.can_review when 'approve' then a.can_final_approve when 'export' then a.can_export else false end)$$;
  create function public.budget_v2_access() returns jsonb language sql as $$select '{}'::jsonb$$;
  insert into budget_v2.customers values (1,'Synthetic Customer');
  insert into budget_v2.projects values (11,1,1,'Operations only'),(22,2,1,'Services only');
  insert into budget_v2.orders (id,project_id,primary_department_id,customer_id,secondary_department_ids,order_number)
   values (11,11,1,1,'{}','PO-OPS'),(22,22,2,1,'{}','PO-SVC'),(33,11,1,1,'{2}','PO-JOINT');
  ${migration('20261207181704_project_budget_live.sql')}
  insert into project_budget_live.budgets(id,temporary_ref,source_order_id,department_ids,document,created_by)
   values ('30000000-0000-0000-0000-000000000011','EST-SYNTH00011',11,'{1}','{}','${users[memberEmail]}'),
          ('30000000-0000-0000-0000-000000000022','EST-SYNTH00022',22,'{2}','{}','${users[secondEmail]}'),
          ('30000000-0000-0000-0000-000000000033','EST-SYNTH00033',33,'{1}','{}','${users[managerEmail]}');
  notify pgrst, 'reload schema';
  commit;
 `);
 const tokens={};
 for(const email of [managerEmail,memberEmail,secondEmail]){
  const login=await post(api,'/auth/v1/token?grant_type=password',anon,{email,password});
  assert.equal(login.status,200,'Local Auth password sign-in');
  assert.ok(typeof login.body?.access_token==='string','Expected an Auth access token');
  tokens[email]=login.body.access_token;
 }
 const legacy='user_portal_department_permissions';
 const batchFunction='user_portal_department_permissions_batch';
 const rpcUrl=name=>'/rest/v1/rpc/budget_v2_'+name;
 const screen=readFileSync(new URL('../user-admin.html',import.meta.url),'utf8');
 const begin=screen.indexOf('async function pagePermissions(members)');
 const end=screen.indexOf('async function loadMemberPage(',begin);
 assert.ok(begin>=0&&end>begin,'Expected the live User Administration permissions loader');
 const makePagePermissions=new Function('rpc',screen.slice(begin,end)+'\nreturn pagePermissions;');
 const calls=[];
 const pagePermissions=makePagePermissions(async(name,body)=>{
  const response=await post(api,rpcUrl(name),anon,body,tokens[managerEmail]);
  calls.push({name,status:response.status,code:response.body?.code});
  if(response.status!==200)throw Object.assign(new Error('Permissions request failed'),{code:response.body?.code});
  return response.body;
 });
 const verifiedEmails=[secondEmail,memberEmail];
 const members=[secondEmail,'absent@example.com',memberEmail].map(email=>({email}));
 const readLegacy=email=>post(api,rpcUrl(legacy),anon,{p_email:email},tokens[managerEmail]);
 const baseline=[];
 for(const email of verifiedEmails){
  let response;
  for(let attempt=0;attempt<6;attempt++){
   response=await readLegacy(email);
   if(response.body?.code!=='PGRST202')break;
   await delay(1000);
  }
  assert.equal(response.status,200,'The existing permissions endpoint is available before migration');
  baseline.push(response.body);
 }
 const expected=[baseline[0],null,baseline[1]];
 await t.test('the new permissions loader falls back before the additive migration',async()=>{
  assert.deepEqual(await pagePermissions(members),expected);
  assert.deepEqual(calls.map(call=>call.name),[batchFunction,legacy,legacy,legacy]);
  assert.equal(calls[0].status,404);
  assert.equal(calls[0].code,'PGRST202');
  console.log('Release rehearsal: the new loader used the previous permissions RPC before migration.');
 });
 applySql(`begin;
 ${migration('20261212100000_user_admin_permission_pages.sql')}
 notify pgrst, 'reload schema';
 commit;`);
 const endpoint='/rest/v1/rpc/budget_v2_user_portal_department_permissions_batch';
 const batch=(emails,token)=>post(api,endpoint,anon,{p_emails:emails},token);
 let allowed;
 for(let attempt=0;attempt<6;attempt++){
  allowed=await batch([secondEmail,'absent@example.com',memberEmail],tokens[managerEmail]);
  if(allowed.body?.code!=='PGRST202')break;
  await delay(1000);
 }
 assert.equal(allowed.status,200,'Manager request returned '+allowed.body?.code);
 assert.deepEqual(allowed.body.map(entry=>entry?.budget.find(row=>row.can_view)?.department_name??null),
  ['Services',null,'Operations']);
 await t.test('the new and previous permissions loaders both work after the migration',async()=>{
  calls.length=0;
  assert.deepEqual(await pagePermissions(members),expected);
  assert.deepEqual(calls.map(call=>call.name),[batchFunction]);
  assert.equal(calls[0].status,200);
  const rollback=await Promise.all(verifiedEmails.map(readLegacy));
  assert.ok(rollback.every(response=>response.status===200));
  assert.deepEqual(rollback.map(response=>response.body),baseline);
  const denied=await post(api,rpcUrl(legacy),anon,{p_email:memberEmail},tokens[memberEmail]);
  assert.equal(denied.status,403,'The previous endpoint retains its role guard');
  assert.equal(denied.body.code,'42501');
  console.log('Rollback rehearsal: legacy permissions remain identical after the additive migration, with role checks intact.');
 });
 const staff=await batch([memberEmail],tokens[memberEmail]);
 assert.equal(staff.status,403);
 assert.equal(staff.body.code,'42501');
 const unauthenticated=await batch([memberEmail]);
 assert.ok([401,403].includes(unauthenticated.status));
 assert.equal(unauthenticated.body.code,'42501');
 const fullPage=await batch(Array(20).fill(memberEmail),tokens[managerEmail]);
 assert.equal(fullPage.status,200);
 assert.equal(fullPage.body.length,20);
 const oversized=await batch(Array(21).fill(memberEmail),tokens[managerEmail]);
 assert.equal(oversized.status,400);
 assert.equal(oversized.body.code,'22023');
 console.log('Supabase Auth + REST: manager allowed, member and anonymous blocked, ordered results and page-size guard verified.');
 await t.test('real Auth sessions receive only budgets and orders available to their departments',async()=>{
  const rpc=(name,body,token)=>post(api,'/rest/v1/rpc/'+name,anon,body,token);
  const scenarios=[
   [memberEmail,['PO-OPS'],[11]],
   [secondEmail,['PO-SVC'],[22]],
   [managerEmail,['PO-JOINT','PO-OPS','PO-SVC'],[11,22,33]],
  ];
  for(const [email,expectedOrders,expectedBudgets] of scenarios){
   const catalog=await rpc('project_budget_catalog',{},tokens[email]);
   assert.equal(catalog.status,200,'Budget catalog returned '+catalog.body?.code);
   assert.deepEqual(catalog.body.orders.map(order=>order.po).sort(),expectedOrders);
   const seen=[];
   let cursor=null;
   for(let page=0;page<=expectedBudgets.length;page++){
    const list=await rpc('project_budget_list',{p_after:cursor,p_limit:1},tokens[email]);
    assert.equal(list.status,200,'Budget list returned '+list.body?.code);
    seen.push(...list.body.records.map(record=>record.sharedOrderId));
    cursor=list.body.after;
    if(!cursor)break;
   }
   assert.equal(cursor,null,'Budget pagination must reach its final page');
   assert.deepEqual(seen,expectedBudgets);
  }
  const unauthenticated=await rpc('project_budget_catalog',{});
  assert.ok([401,403].includes(unauthenticated.status));
  assert.equal(unauthenticated.body.code,'42501');

  applySql("update budget_v2.orders set secondary_department_ids='{2}' where id=11;");
  const changed=await rpc('project_budget_catalog',{},tokens[memberEmail]);
  assert.equal(changed.status,200);
  assert.deepEqual(changed.body.orders,[]);
  const list=await rpc('project_budget_list',{p_limit:1},tokens[memberEmail]);
  assert.equal(list.status,200);
  assert.deepEqual(list.body.records,[]);
  console.log('Budget REST: department and joint-order isolation, manager access, pagination and changed order scope verified.');
 });
});
