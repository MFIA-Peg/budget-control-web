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
for (const file of readdirSync(sqlDir).filter(f=>/202612(09|10|11|12).*pras.*\.sql$/.test(f) && !f.includes('manager_bank_workflow')).sort()) {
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
const payeeId = beneficiary(95);
const register = (id,accounts) => runAs(1,
  'select public.budget_v2_pras_register_payee($1,$2,$3,$4,null,$5,$6,true,null)',
  [id,company(1),'Sample Payee','company',{phone:'+966 500000000',email:'test@example.invalid'},JSON.stringify(accounts)]);
const domestic = {bank:'Test Bank',holder:'Sample Payee',country:'SA',currency:'SAR',bic:'TESTSARI',
  kind:'iban',number:'SA0380000000608010167519',account_number:'123456789'};
const foreignAccount = {bank:'Second Bank',holder:'Sample Payee',country:'US',currency:'USD',
  bic:'TESTUS33',kind:'account',number:'000001234'};
await fail(register(beneficiary(96),[domestic,{...foreignAccount,bic:'invalid'}]),'22023','Check the bank');
await db.exec('reset role');
assert.equal(await scalar('select count(*)::int from pras_private.beneficiaries where id=$1',[beneficiary(96)]),0);
await register(payeeId,[domestic,foreignAccount]);
await register(payeeId,[domestic,foreignAccount]);
const registry = await scalar("select public.budget_v2_pras_beneficiaries($1,'Sample Payee',0,false)",[company(1)]);
assert.equal(registry[0].contact.email,'test@example.invalid');
assert.equal(registry[0].status,'pending_treasury');
await setIdentity(5);
const banks = await scalar('select public.budget_v2_pras_bank_records($1,null,0)',[company(1)]);
assert.equal(banks.filter(item=>item.beneficiary_name==='Sample Payee').length,2);
const first = banks.find(item=>item.bank_name==='Test Bank');
assert.equal(first.blocked,true);
await fail(runAs(5,'select public.budget_v2_pras_bank_reveal($1,1)',[first.id]),'42501','independent Treasury');
await db.exec('reset role');
await db.query("update pras_private.beneficiaries set status='approved' where id=$1",[payeeId]);
await setIdentity(5);
assert.equal(await scalar('select public.budget_v2_pras_bank_reveal($1,1)',[first.id]),
  'IBAN '+domestic.number+' · Account '+domestic.account_number);
console.log('PASS creator registration, contacts, multiple bank accounts, rollback, retry and restricted reveal');
await fail(runAs(1,'select public.budget_v2_pras_bank_reveal($1,1)',[first.id]),'42501','independent Treasury');
await db.exec('reset role');
assert.equal(await scalar('select count(*)::int from pras_private.beneficiary_bank_accounts where beneficiary_id=$1',[payeeId]),2);
assert.equal(await scalar('select count(*)::int from vault.decrypted_secrets'),3);
console.log('PASS No duplicate bank rows or Vault entries after retry and no reveal to the creator');
await db.close();
