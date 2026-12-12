import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {test} from 'node:test';
import {Script, runInNewContext} from 'node:vm';
import {PGlite} from '@electric-sql/pglite';

const path = name => new URL('../supabase/migrations/'+name, import.meta.url);
const page = readFileSync(new URL('../user-admin.html', import.meta.url), 'utf8');
const script = [...page.matchAll(/<script(?:\s[^>]*)?>([\s\S]*?)<\/script>/g)].map(match=>match[1]).find(code=>code.includes('const membersPerPage'));
new Script(script);

test('batch SQL preserves permissions and ordering and denies unauthorized callers', async () => {
 const db = new PGlite();
 const manager = '10000000-0000-0000-0000-000000000001';
 const staff = '10000000-0000-0000-0000-000000000002';
 const second = '10000000-0000-0000-0000-000000000003';
 try{
  await db.exec(`
   create role anon; create role authenticated;
   create schema auth; create schema budget_v2;
   create function auth.uid() returns uuid language sql stable as $$select nullif(current_setting('request.jwt.claim.sub',true),'')::uuid$$;
   create table auth.users(id uuid, email text, email_confirmed_at timestamptz);
   create table budget_v2.members(user_id uuid, active bool, finance_admin bool, system_admin bool);
   create table budget_v2.departments(id bigint, name text);
   create table budget_v2.projects(id bigint, department_id bigint);
   create table budget_v2.orders(id bigint, project_id bigint, project_manager_id uuid, primary_department_id bigint);
   create table budget_v2.order_departments(order_id bigint, department_id bigint);
   create table budget_v2.pricing_po_issuers(user_id uuid, department_id bigint);
   create table budget_v2.portal_department_permissions(user_id uuid, portal_code text, department_id bigint, role_code text,
     can_view bool, can_add bool, can_edit bool, can_delete bool, can_review bool, can_final_approve bool, can_export bool);
   insert into auth.users values ('${manager}','manager@example.invalid',now()),('${staff}','staff@example.invalid',now()),
     ('${second}','second@example.invalid',now());
   insert into budget_v2.members values ('${manager}',true,true,false),('${staff}',true,false,false);
   insert into budget_v2.departments values (1,'A'),(2,'B');
   insert into budget_v2.portal_department_permissions(user_id,portal_code,department_id,role_code,can_view)
    values ('${staff}','budget',1,'data_entry',true),('${second}','budget',2,'reviewer',true);
  `);
  await db.exec(readFileSync(path('20261206080333_show_user_technical_and_issuer_departments.sql'),'utf8'));
  await db.exec(readFileSync(path('20261212100000_user_admin_permission_pages.sql'),'utf8'));
  const as=(role,actor)=>db.exec(`reset role; set role ${role}; set request.jwt.claim.sub = '${actor}';`);
  const batch=emails=>db.query('select public.budget_v2_user_portal_department_permissions_batch($1::text[]) as details',[emails]).then(r=>r.rows[0].details);
  await as('authenticated',manager);
  const data=await batch(['second@example.invalid','missing@example.invalid','staff@example.invalid']);
  assert.equal(data[0].budget.find(row=>row.can_view).department_name,'B');
  assert.equal(data[1],null);
  assert.equal(data[2].budget.find(row=>row.can_view).department_name,'A');
  await assert.rejects(batch([]),{code:'22023'});
  await assert.rejects(batch(Array(21).fill('staff@example.invalid')),{code:'22023'});
  await assert.rejects(batch([null]),{code:'22023'});
  await as('authenticated',staff);
  await assert.rejects(batch(['staff@example.invalid']),{code:'42501'});
  await as('anon','');
  await assert.rejects(batch(['second@example.invalid']),{code:'42501'});
 }finally{await db.close()}
});

function fixture(rpc){
 const nodes=new Map();
 const node=()=>({hidden:false,rows:[],replaceChildren(){this.rows=[]},append(value){this.rows.push(value)}});
 const $=key=>{if(!nodes.has(key))nodes.set(key,node());return nodes.get(key)};
 const context={rpc,$,users:[],departments:[],document:{createElement(){return {actions:node(),querySelector(){return this.actions}}}},
  onlyPricingDataEntry:()=>false,esc:x=>String(x),roleName:x=>x,userRowAction:label=>label,
  canResetPassword:()=>false,isSystemAdministrator:()=>false};
 const start=script.indexOf('const membersPerPage');
 const end=script.indexOf('function openNew()',start);
 const result=runInNewContext(script.slice(start,end)+'\n({load,loadMemberPage})',context);
 return {...result,$};
}

test('45 accounts fetch permissions only for the visible 20, 20 and 5 users', async()=>{
 const sizes=[];
 const accounts=Array.from({length:45},(_,i)=>({email:'member-'+i+'@example.invalid',user_id:i,active:true}));
 const ui=fixture(async(name,body)=>{
  if(name==='members')return accounts;
  if(name==='pras_portal_grants')return [23];
  assert.equal(name,'user_portal_department_permissions_batch');
  sizes.push(body.p_emails.length);
  return body.p_emails.map(()=>({budget:[{department_name:'A',can_view:true}]}));
 });
 await ui.load();
 assert.equal(ui.$('#rows').rows.length,20);
 await ui.loadMemberPage(1);
 assert.match(ui.$('#rows').rows[3].innerHTML,/Payments Management/);
 await ui.loadMemberPage(2);
 assert.deepEqual(sizes,[20,20,5]);
 assert.equal(ui.$('#rows').rows.length,5);
 assert.equal(ui.$('#user-next').disabled,true);
});

test('an unavailable permission row keeps other edits usable without granting access', async()=>{
 const ui=fixture(async name=>{
  if(name==='members')return [{user_id:1,email:'a@example.invalid',active:true},{user_id:2,email:'b@example.invalid',active:true}];
  if(name==='pras_portal_grants')return [];
  return [null,{}];
 });
 await ui.load();
 const [first,second]=ui.$('#rows').rows;
 assert.doesNotMatch(first.actions.rows.join(' '),/Edit user/);
 assert.match(second.actions.rows.join(' '),/Edit user/);
 assert.equal(ui.$('#user-page-retry').hidden,false);
});
