import {createRequire} from 'node:module';
const {PGlite} = createRequire(import.meta.url)('@electric-sql/pglite');
import {readFileSync,readdirSync} from 'node:fs';
import assert from 'node:assert/strict';
const db = await PGlite.create();
await db.exec(`
  create role anon; create role authenticated; create role service_role; create role supabase_auth_admin;
  create schema auth; create schema budget_v2;
  create table auth.users(id uuid primary key,email text);
  create table auth.sessions(id uuid primary key,user_id uuid,not_after timestamptz);
  create table auth.mfa_factors(id uuid primary key default gen_random_uuid(),user_id uuid,status text);
  create table budget_v2.members(user_id uuid primary key references auth.users(id),active boolean default true,removed_at timestamptz,display_name text,system_admin boolean default false,finance_admin boolean default false,email text);
  create table budget_v2.departments(id bigint primary key,name text);
  create table budget_v2.projects(id bigint primary key,name text,department_id bigint);
  create table budget_v2.project_departments(project_id bigint,department_id bigint);
  create table budget_v2.pricing_project_managers(user_id uuid,project_id bigint);
  create function auth.uid() returns uuid stable language sql as $$ select nullif(current_setting('request.jwt.claim.sub', true),'')::uuid $$;
  create function auth.jwt() returns jsonb stable language sql as $$ select coalesce(nullif(current_setting('request.jwt.claims', true),'')::jsonb,'{}') $$;
  create function public.budget_v2_can_manage_users() returns boolean stable language sql as $$ select true $$;
`);
const sqlDir = new URL('../supabase/migrations/',import.meta.url);
for (const file of readdirSync(sqlDir).filter(f=>/202612(09|10|11|12|13).*pras.*\.sql$/.test(f)).sort()) {
  try { await db.exec(readFileSync(new URL(file,sqlDir),'utf8')); }
  catch(e){ console.error('failed',file,e.message); process.exit(1); }
}
console.log('PRAS migrations applied on PGlite');
const user = n => '10000000-0000-4000-8000-' + String(n).padStart(12,'0');
const draft = n => '20000000-0000-4000-8000-' + String(n).padStart(12,'0');
const company = n => '30000000-0000-4000-8000-' + String(n).padStart(12,'0');
const center = n => '40000000-0000-4000-8000-' + String(n).padStart(12,'0');
const beneficiary = n => '50000000-0000-4000-8000-' + String(n).padStart(12,'0');
const account = n => '60000000-0000-4000-8000-' + String(n).padStart(12,'0');
const session = n => '70000000-0000-4000-8000-' + String(n).padStart(12,'0');
const scalar = async (q, args=[]) => Object.values((await db.query(q,args)).rows[0])[0];
const setIdentity = async (n,{aal='aal2',fresh=true}={}) => {
  await db.exec('reset role');
  const claim = JSON.stringify({session_id:session(n),aal,amr:[{method:'totp',timestamp:Date.now()/1000-(fresh?0:500)}]});
  await db.query("select set_config('request.jwt.claim.sub',$1,false),set_config('request.jwt.claims',$2,false)",[user(n),claim]);
  await db.exec('set role authenticated');
  await db.query("select public.budget_v2_pras_touch_session()");
};
const runAs = async (n,sql,args=[]) => { await setIdentity(n); return db.query(sql,args); };
const fail = async (task, code, term) => assert.rejects(task,(e)=>e.code===code&&e.message.includes(term),term);
const status = async request => {
  await db.exec('reset role');
  return scalar("select coalesce((select status from pras_private.payment_request_submissions where draft_id=$1),'draft')",[draft(request)]);
};
await db.exec(`
  insert into budget_v2.departments values(1,'Operations');
  insert into pras_private.companies(id,code,name,executive_approval_enabled) values
    ('${company(1)}','TESTA','Test Company A',false),('${company(2)}','TESTB','Test Company B',true);
  ${Array.from({length:8},(_,i)=>i+1).map(n=>`
    insert into auth.users values('${user(n)}','test${n}@test.invalid');
    insert into auth.sessions values('${session(n)}','${user(n)}',now()+interval '1 day');
    insert into auth.mfa_factors(user_id,status) values('${user(n)}','verified');
    insert into budget_v2.members(user_id,display_name,system_admin,finance_admin,email)
      values('${user(n)}','Test Actor ${n}',${[3,4,6,7].includes(n)},${n===2},'test${n}@test.invalid');
    insert into budget_v2.pras_portal_access values('${user(n)}');
  `).join('\n')}
  insert into pras_private.beneficiary_review_roles(company_id,user_id,role_code)
    values ('${company(1)}','${user(2)}','finance'),
      ('${company(1)}','${user(5)}','treasury'),
      ('${company(2)}','${user(5)}','treasury'),
      ('${company(2)}','${user(8)}','executive_second');
  ${[1,2].map(n=>`
    insert into pras_private.cost_centers(id,company_id,department_id,department_name,code,name,created_by)
      values('${center(n)}','${company(n)}',1,'Operations','CC-01','Operations','${user(3)}');
    insert into pras_private.requester_departments values('${user(1)}','${company(n)}',1);
    insert into pras_private.beneficiaries(id,company_id,name,beneficiary_type,status,created_by)
      values('${beneficiary(n)}','${company(n)}','Test Vendor','company','approved','${user(1)}');
    insert into pras_private.payment_monthly_limits(cost_center_id,period,limit_sar,source_reference)
      values('${center(n)}',date_trunc('month',current_date)::date,500,'B001');
    insert into pras_private.treasury_accounts(id,company_id,account_type,label,opening_sar,balance_sar,minimum_sar,evidence_reference,status,created_by)
      values('${account(n)}','${company(n)}','cash','Test Pay Box',500,500,0,'TEST001','active','${user(3)}');
    insert into pras_private.payment_drafts(id,cost_center_id,created_by,purpose,currency,amount,due_date,beneficiary_id,payment_method)
      values('${draft(n)}','${center(n)}','${user(1)}','Test payment','SAR',100,current_date,'${beneficiary(n)}','cash');
  `).join('\n')}
`);

// Local adapter for the Supabase Vault interface. All identifiers here are synthetic.
await db.exec(`
  reset role;
  create schema vault;
  create table vault.decrypted_secrets(id uuid primary key default gen_random_uuid(), decrypted_secret text);
  create function vault.create_secret(text,text,text,uuid) returns uuid language sql as $$
    insert into vault.decrypted_secrets(decrypted_secret) values($1) returning id;
  $$;
`);


await db.exec(`
  delete from budget_v2.pras_portal_access where user_id='${user(1)}';
  insert into budget_v2.projects values(11,'Assigned Project',1);
  insert into budget_v2.departments values(12,'Secondary Department');
  insert into budget_v2.project_departments values(11,12);
  insert into pras_private.functional_roles(id,name,permissions,changed_by)
    values('${draft(99)}','Payment Creator','{"create":["new"]}','${user(3)}');
  insert into pras_private.treasury_accounts(id,company_id,account_type,label,status,created_by,opening_sar,balance_sar,minimum_sar)
    values('${account(99)}','${company(1)}','bank','Defined Bank','defined','${user(3)}',0,0,0);
`);
await setIdentity(3);
const directory=await scalar('select public.budget_v2_pras_functional_directory()');
assert.equal(directory.users.find(item=>item.id===user(1)).pras_access,false);
assert.deepEqual(directory.projects.find(item=>item.id==='11').departments,['1','12']);
const assign=(grant,department)=>runAs(3,'select public.budget_v2_pras_save_scoped_assignment(null,$1,$2,$3,$4,11,$5)',
  [user(1),draft(99),company(1),department,grant]);
await fail(assign(false,1),'22023','active user');
await fail(assign(true,99),'22023','belonging');
await db.exec('reset role');
assert.equal(await scalar('select count(*)::int from budget_v2.pras_portal_access where user_id=$1',[user(1)]),0);
await assign(true,1);
assert.equal((await scalar('select public.budget_v2_pras_functional_directory()')).users.find(item=>item.id===user(1)).pras_access,true);
const limits=await scalar('select public.budget_v2_pras_treasury_limits($1)',[company(1)]);
assert.equal(limits.accounts.find(item=>item.label==='Defined Bank').status,'defined');
assert.equal(limits.bank_used,0);
assert.equal(limits.cash_used,1);
await fail(runAs(1,'select public.budget_v2_pras_treasury_limits($1)',[company(1)]),'42501','');
await setIdentity(3);
const vendor=await scalar("select public.budget_v2_pras_beneficiaries($1,'test   vendor',0,true)",[company(1)]);
assert.equal(vendor[0].id,beneficiary(1));
const reference=String(vendor[0].number).replace(/[0-9]/g,d=>'٠١٢٣٤٥٦٧٨٩'[Number(d)]);
assert.equal((await scalar("select public.budget_v2_pras_beneficiaries($1,$2,0,true)",[company(1),'BEN - ٠'+reference]))[0].id,beneficiary(1));
console.log('PASS beneficiary name and reference search, explicit atomic grant and assignment, project links, defined Treasury accounts, and restricted access');
await db.close();
