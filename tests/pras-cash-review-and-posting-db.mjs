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
for (const file of readdirSync(sqlDir).filter(f=>/202612(09|10|11|12).*pras.*\.sql$/.test(f)).sort()) {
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

await db.exec(`
  insert into pras_private.beneficiary_review_roles(company_id,user_id,role_code)
    values ('${company(1)}','${user(7)}','accounting');
  insert into pras_private.functional_access_users values ('${user(4)}');
  insert into pras_private.functional_assignments(user_id,role_id,company_id,department_id)
    select '${user(4)}',id,'${company(1)}',1 from pras_private.functional_roles where name='Department Manager';
`);
await db.exec(readFileSync(new URL('../supabase/migrations/20261214102500_pras_cash_review_and_posting.sql',import.meta.url),'utf8'));
const day = await scalar('select current_date::text');
const pdf = Buffer.from('%PDF-1.4\nCash proof\n%%EOF').toString('base64');
const lines = JSON.stringify([{amount_sar:'30.50',movement_on:day,beneficiary:'Test',purpose:'Cash expense',
  documents:[{name:'test.pdf',mime:'application/pdf',base64:pdf}]}]);
const create = (actor,id) => runAs(actor,'select public.budget_v2_pras_submit_cash_batch($1,$2,$3,$4,$5)',[id,center(1),null,'Cash batch',lines]);
const decide = (actor,id,version,accepted=true,note=null) => runAs(actor,'select public.budget_v2_pras_decide_cash_batch($1,$2,$3,$4)',[id,version,accepted,note]);
const check = async (id,status) => {
  await db.exec('reset role'); assert.equal(await scalar('select status from pras_private.cash_batches where id=$1',[id]),status);
};
const budget = async () => {
  await db.exec('reset role');
  return (await db.query('select reserved_sar::text,spent_sar::text from pras_private.payment_monthly_limits where cost_center_id=$1',[center(1)])).rows[0];
};
const batch = draft(90);
await create(1,batch); await check(batch,'manager');
await fail(decide(5,batch,1),'42501','approval access');
await decide(4,batch,1); await check(batch,'treasury');
await fail(decide(7,batch,2),'42501','approval access');
await decide(5,batch,2); await check(batch,'accounting_audit');
await decide(7,batch,3); await check(batch,'finance');
await decide(2,batch,4); await check(batch,'accounting_posting');
assert.deepEqual(await budget(),{reserved_sar:'30.50',spent_sar:'0.00'});
await fail(decide(7,batch,5),'22023','posting reference');
await decide(7,batch,5,false,'Invoice number is missing'); await check(batch,'returned');
assert.deepEqual(await budget(),{reserved_sar:'0.00',spent_sar:'0.00'});
const corrected = draft(91);
await create(1,corrected);
await decide(4,corrected,1);
await decide(5,corrected,2);
await decide(7,corrected,3);
await decide(2,corrected,4);
await decide(7,corrected,5,true,'POST-0001'); await check(corrected,'posted');
assert.deepEqual(await budget(),{reserved_sar:'0.00',spent_sar:'30.50'});
await fail(decide(7,corrected,6),'42501','approval access');
console.log('PASS cash creator, manager, Treasury, accounting audit, Finance, final posting, authorization and return budget release');
await db.close();
