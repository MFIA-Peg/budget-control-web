import {createRequire} from 'node:module';
const {PGlite} = createRequire(import.meta.url)('@electric-sql/pglite');
import {readFileSync,readdirSync} from 'node:fs';
import assert from 'node:assert/strict';
const db = await PGlite.create();
await db.exec(`
  create role anon; create role authenticated; create role service_role;
  create schema auth; create schema budget_v2;
  create table auth.users(id uuid primary key,email text);
  create table auth.sessions(id uuid primary key,user_id uuid,not_after timestamptz);
  create table auth.mfa_factors(id uuid primary key default gen_random_uuid(),user_id uuid,status text);
  create table budget_v2.members(user_id uuid primary key references auth.users(id),active boolean default true,removed_at timestamptz,display_name text,system_admin boolean default false,finance_admin boolean default false,email text);
  create table budget_v2.departments(id bigint primary key,name text);
  create table budget_v2.projects(id bigint primary key,name text);
  create function auth.uid() returns uuid stable language sql as $$ select nullif(current_setting('request.jwt.claim.sub', true),'')::uuid $$;
  create function auth.jwt() returns jsonb stable language sql as $$ select coalesce(nullif(current_setting('request.jwt.claims', true),'')::jsonb,'{}') $$;
  create function public.budget_v2_can_manage_users() returns boolean stable language sql as $$ select true $$;
`);
const sqlDir = new URL('../supabase/migrations/',import.meta.url);
for (const file of readdirSync(sqlDir).filter(f=>/20261209.*pras.*\.sql$/.test(f)).sort()) {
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
};
const act = (stage,person,version,data={},reason='Coverage during absence',c=1,r=1) => setIdentity(person).then(() =>
  db.query('select public.budget_v2_pras_payment_backup_act($1,$2,$3,$4,$5,$6)',[company(c),draft(r),version,stage,reason,data])
);
const runAs = async (n,sql,args=[]) => { await setIdentity(n); return db.query(sql,args); };
const fail = async (task, code, term) => assert.rejects(task,(e)=>e.code===code&&e.message.includes(term),term);
const status = async request => {
  await db.exec('reset role');
  return scalar("select coalesce((select status from pras_private.payment_request_submissions where draft_id=$1),'draft')",[draft(request)]);
};
const countEvents = async request => {
  await db.exec('reset role');
  return scalar('select count(*)::integer from pras_private.payment_workflow_backup_log where draft_id=$1',[draft(request)]);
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
await setIdentity(2);
assert.deepEqual((await scalar('select public.budget_v2_pras_payment_backup_companies()')).map(c=>c.id),[company(1)]);
const initialQueue = await scalar('select public.budget_v2_pras_payment_backup_queue($1,0)',[company(1)]);
assert.equal(initialQueue[0].cost_center,'CC-01');
assert.equal(initialQueue[0].beneficiary,'Test Vendor');
assert.equal(initialQueue[0].stage,'draft');
await fail(runAs(5,'select public.budget_v2_pras_payment_backup_queue($1,0)',[company(1)]),'42501','Verified backup access');
await fail(act('submit_request',2,1,{},'x',2,2),'42501','backup access');
await fail(act('submit_request',1,1),'42501','backup access');
await fail(act('submit_request',2,1,{},'  '),'22023','Provide a reason');
await fail(act('submit_request',2,1,{},'\t\n'),'22023','Provide a reason');
await setIdentity(2,{fresh:false});
await fail(db.query('select public.budget_v2_pras_payment_backup_act($1,$2,1,$3,$4,$5)',[company(1),draft(1),'submit_request','backup',{}]),'42501','authenticator');
await setIdentity(2,{aal:'aal1'});
assert.deepEqual(await scalar('select public.budget_v2_pras_payment_backup_companies()'),[]);
await db.exec('reset role; set role anon;');
await fail(db.query('select public.budget_v2_pras_payment_backup_companies()'),'42501','permission denied');
assert.equal(await countEvents(1),0);
await act('submit_request',2,1);
assert.equal(await status(1),'pending_finance');
assert.equal(await scalar('select created_by from pras_private.payment_drafts where id=$1',[draft(1)]),user(1));
assert.equal(await scalar("select actor_id from pras_private.payment_request_events where draft_id=$1 and event='submitted'",[draft(1)]),user(2));
await fail(runAs(2,'select public.budget_v2_pras_approve_funded_payment($1,2,$2,null)',[draft(1),account(1)]),'42501','independent Finance');
await fail(act('approve_finance',2,2,{account:account(1)}),'42501','independent operator');
await fail(act('approve_finance',3,2,{account:account(2)}),'22023','approved funding account');
assert.equal(await countEvents(1),1);
await act('approve_finance',3,2,{account:account(1)});
assert.equal(await status(1),'pending_treasury');
await fail(act('allocate_treasury',3,3,{movement:'cash'}),'42501','independent Treasury');
await fail(act('allocate_treasury',2,3,{movement:'cash'}),'42501','independent operator');
await fail(runAs(4,'select public.budget_v2_pras_allocate_payment($1,$2,3,$3)',[company(1),draft(1),'cash']),'42501','assigned role');
await act('allocate_treasury',4,3,{movement:'cash'});
assert.equal(await status(1),'approved');
await fail(act('approve_executive',6,4),'22023','current stage');
await fail(act('return_execution',6,4,{unpaid:false}),'22023','not paid');
await fail(act('record_execution',6,4,{}),'22023','proof name');
assert.equal(await countEvents(1),3);
await setIdentity(6);
const today = await scalar("select ((now() at time zone 'Asia/Riyadh')::date)::text");
const proof = {date:today,reference:'TEST-EXE-01',proof_name:'test.pdf',proof_mime:'application/pdf',proof_base64:Buffer.from('%PDF-1.7 test-only fixture EOF').toString('base64')};
await act('record_execution',6,4,proof);
assert.equal(await status(1),'paid');
assert.equal(await scalar('select recorded_by from pras_private.payment_executions where draft_id=$1',[draft(1)]),user(6));
assert.equal(await scalar('select balance_sar::integer from pras_private.treasury_accounts where id=$1',[account(1)]),400);
await fail(act('record_execution',6,4,proof),'P0001','changed');
assert.equal(await countEvents(1),4);
assert.equal(await scalar('select count(*)::integer from pras_private.payment_workflow_backup_log where active'),0);

await runAs(1,'select public.budget_v2_pras_submit_payment($1,1)',[draft(2)]);
await act('approve_finance',3,2,{account:account(2)},'Finance backup',2,2);
await runAs(5,'select public.budget_v2_pras_allocate_payment($1,$2,3,$3)',[company(2),draft(2),'cash']);
assert.equal(await status(2),'pending_executive');
await act('approve_executive',6,4,{},'First backup',2,2);
assert.equal(await status(2),'pending_executive_second');
await fail(act('approve_executive',6,5,{},'Cannot approve twice',2,2),'42501','independent Executive');
await db.exec('reset role');
await db.query('insert into pras_private.approver_limits(company_id,user_id,limit_sar) values($1,$2,99)',[company(2),user(8)]);
await fail(act('approve_executive',4,5,{},'Second backup',2,2),'22023','configured approval limit');
await db.exec('reset role');
await db.query('update pras_private.approver_limits set limit_sar=100 where company_id=$1 and user_id=$2',[company(2),user(8)]);
await act('approve_executive',4,5,{},'Second backup',2,2);
assert.equal(await status(2),'approved');
await fail(act('record_execution',4,6,proof,'Separation',2,2),'42501','independent Treasury');
await act('return_execution',7,6,{unpaid:true},'Independent return',2,2);
assert.equal(await status(2),'pending_finance');
await setIdentity(3);
const audit = await scalar('select public.budget_v2_pras_payment_backup_history($1,$2)',[company(1),draft(1)]);
assert.deepEqual(audit.map(e=>e.prior_role),['treasury','treasury','finance','requester']);
assert.equal(audit[3].prior_user,'Test Actor 1');
assert.equal(audit[3].actor,'Test Actor 2');
assert.equal(audit[3].reason,'Coverage during absence');
const companyAudit = await scalar('select public.budget_v2_pras_payment_backup_history($1,null)',[company(1)]);
assert.equal(companyAudit.length,4);
assert.match(companyAudit[0].reference,/TESTA-PAY-/);
assert.equal((await scalar('select public.budget_v2_pras_payment_backup_history($1,$2)',[company(2),draft(1)])).length,0);
await setIdentity(2);
await fail(db.query('select * from pras_private.payment_workflow_backup_log'),'42501','permission denied');
console.log('Verified PRAS backup: two-company scope, MFA/role checks, reason, preservation of requester/actors, independent Finance/Treasury/Executive/Execution, limits, invalid funding rollback, proof, paid balance, stale versions, audit, no residual role.');
await db.close();
