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

test('disposable Supabase enforces batch permissions over Auth, REST and Postgres',{skip:!allowLocalStack},async()=>{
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
  create table budget_v2.projects(id bigint, department_id bigint);
  create table budget_v2.orders(id bigint, project_id bigint, project_manager_id uuid, primary_department_id bigint);
  create table budget_v2.order_departments(order_id bigint, department_id bigint);
  create table budget_v2.pricing_po_issuers(user_id uuid, department_id bigint);
  create table budget_v2.portal_department_permissions(user_id uuid, portal_code text, department_id bigint, role_code text,
   can_view bool, can_add bool, can_edit bool, can_delete bool, can_review bool, can_final_approve bool, can_export bool);
  insert into budget_v2.members values ('${users[managerEmail]}',true,true,false),('${users[memberEmail]}',true,false,false);
  insert into budget_v2.departments values (1,'Operations'),(2,'Services');
  insert into budget_v2.portal_department_permissions(user_id,portal_code,department_id,role_code,can_view)
   values ('${users[memberEmail]}','budget',1,'data_entry',true),('${users[secondEmail]}','budget',2,'reviewer',true);
  ${migration('20261206080333_show_user_technical_and_issuer_departments.sql')}
  ${migration('20261212100000_user_admin_permission_pages.sql')}
  notify pgrst, 'reload schema';
  commit;
 `);
 const tokens={};
 for(const email of [managerEmail,memberEmail]){
  const login=await post(api,'/auth/v1/token?grant_type=password',anon,{email,password});
  assert.equal(login.status,200,'Local Auth password sign-in');
  assert.ok(typeof login.body?.access_token==='string','Expected an Auth access token');
  tokens[email]=login.body.access_token;
 }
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
});
