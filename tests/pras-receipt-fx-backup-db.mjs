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
  catch(e){ console.error('failed',file,e.message,e.position,e.internalPosition,e.where); process.exit(1); }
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
const runAs = async (n,sql,args=[]) => { await setIdentity(n); return db.query(sql,args); };
const fail = async (task, code, term) => assert.rejects(task,(e)=>e.code===code&&e.message.includes(term),term);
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
const item = n=>'90000000-0000-4000-8000-'+String(n).padStart(12,'0');
const today = await scalar("select ((now() at time zone 'Asia/Riyadh')::date)::text");
const queue = (who,c,k)=>runAs(who,'select public.budget_v2_pras_receipt_fx_backup_queue($1,$2,0)',[company(c),k]).then(r=>Object.values(r.rows[0])[0]);
const backup = (who,c,k,id,rev,decision,reason='Backup during absence',note=null)=>runAs(who,
  'select public.budget_v2_pras_receipt_fx_backup_act($1,$2,$3,$4,$5,$6,$7)',[company(c),k,item(id),rev,decision,reason,note]);
const addReceipt = (who,c,id,amount)=>runAs(who,'select public.budget_v2_pras_submit_treasury_receipt($1,$2,$3,$4,$5,$6,$7)',
  [company(c),item(id),account(c),today,amount,'TEST-R'+id,'Test Payer']);
const addFx = (who,c,id,currency)=>runAs(who,'select public.budget_v2_pras_submit_fx_rate($1,$2,$3,$4,$5,$6)',
  [company(c),item(id),currency,today,3.5,'Test source']);
const raw = async (query,args=[])=>{await db.exec('reset role'); return scalar(query,args);};
const balance = c=>raw('select balance_sar::integer from pras_private.treasury_accounts where id=$1',[account(c)]);
const countAudit = ()=>raw('select count(*)::integer from pras_private.receipt_fx_backup_log');
await addReceipt(5,1,1,100);
await addReceipt(5,2,2,50);
await addFx(5,1,3,'USD');
await addFx(5,2,4,'USD');
await fail(queue(5,1,'receipt'),'42501','Verified backup access');
await fail(queue(2,2,'receipt'),'42501','Verified backup access');
await fail(queue(2,2,'fx'),'42501','Verified backup access');
const r1=(await queue(2,1,'receipt'))[0], x3=(await queue(2,1,'fx'))[0];
assert.equal(r1.reference,'TEST-R1'); assert.equal(x3.reference,'Test source');
assert.equal(r1.amount,'100.00'); assert.equal(x3.amount,'3.50000000');
assert.deepEqual((await queue(3,2,'receipt')).map(r=>r.id),[item(2)]);
await fail(backup(2,2,'receipt',2,r1.revision_token,'approve'),'42501','backup access');
await fail(backup(3,2,'receipt',1,r1.revision_token,'approve'),'42501','unavailable');
await fail(backup(3,1,'receipt',1,r1.revision_token,'approve','\t\n'),'22023','Provide a reason');
await fail(backup(3,1,'fx',3,x3.revision_token,'return','Coverage','\t'),'22023','Provide a reason');
await fail(backup(3,1,'receipt',1,'0','approve'),'P0001','already reviewed');
await setIdentity(3,{fresh:false});
await fail(db.query('select public.budget_v2_pras_receipt_fx_backup_act($1,$2,$3,$4,$5,$6,$7)',
  [company(1),'receipt',item(1),r1.revision_token,'approve','Backup',null]),'42501','authenticator');
await setIdentity(3,{aal:'aal1'});
await fail(db.query('select public.budget_v2_pras_receipt_fx_backup_queue($1,$2,0)',[company(1),'receipt']),'42501','Verified');
await db.exec('reset role; set role anon;');
await fail(db.query('select public.budget_v2_pras_receipt_fx_backup_queue($1,$2,0)',[company(1),'receipt']),'42501','permission denied');
await db.exec('reset role');
await db.query('insert into pras_private.approver_limits(company_id,user_id,limit_sar) values($1,$2,99)',[company(1),user(2)]);
await fail(backup(3,1,'receipt',1,r1.revision_token,'approve'),'22023','configured limit');
assert.equal(await balance(1),500);
assert.equal(await countAudit(),0);
await db.query('update pras_private.approver_limits set limit_sar=100 where company_id=$1 and user_id=$2',[company(1),user(2)]);
// A normal close refuses to close a month with pending receipts; seed a
// synthetic closed period to test the posting trigger's defense in depth.
await db.query('insert into pras_private.fiscal_closures(company_id,fiscal_year,fiscal_month,closed) values($1,$2,$3,true)',
  [company(1),Number(today.slice(0,4)),Number(today.slice(5,7))]);
await fail(backup(3,1,'receipt',1,r1.revision_token,'approve'),'22023','period is closed');
assert.equal(await balance(1),500);
assert.equal(await countAudit(),0);
await db.query('update pras_private.fiscal_closures set closed=false where company_id=$1 and fiscal_year=$2 and fiscal_month=$3',
  [company(1),Number(today.slice(0,4)),Number(today.slice(5,7))]);
await backup(3,1,'receipt',1,r1.revision_token,'approve');
assert.equal(await balance(1),600); assert.equal(await balance(2),500);
assert.equal(await raw('select decided_by from pras_private.treasury_receipts where id=$1',[item(1)]),user(3));
assert.equal(await countAudit(),1);
await fail(backup(3,1,'receipt',1,r1.revision_token,'approve'),'P0001','already reviewed');
await fail(runAs(3,'select public.budget_v2_pras_decide_treasury_receipt($1,$2,$3,$4)',
  [company(1),item(1),'approve',null]),'42501','assigned role');
assert.equal(await balance(1),600);
assert.equal(await countAudit(),1);
await backup(3,1,'fx',3,x3.revision_token,'return','Backup audit reason','Request a second source');
assert.equal(await raw('select note from pras_private.fx_rate_quotes where id=$1',[item(3)]),'Request a second source');
assert.equal(await raw("select reason from pras_private.receipt_fx_backup_log where kind='fx'"),'Backup audit reason');
assert.equal(await raw('select decided_by from pras_private.fx_rate_quotes where id=$1',[item(3)]),user(3));
await db.exec('reset role');
await db.query('update budget_v2.members set system_admin=true where user_id=$1',[user(5)]);
assert.deepEqual(await queue(5,2,'receipt'),[]);
assert.deepEqual(await queue(5,2,'fx'),[]);
const r2=(await queue(3,2,'receipt'))[0], x4=(await queue(3,2,'fx'))[0];
await fail(backup(5,2,'receipt',2,r2.revision_token,'approve'),'42501','independent');
await fail(backup(5,2,'fx',4,x4.revision_token,'approve'),'42501','independent');
await backup(3,2,'fx',4,x4.revision_token,'approve');
assert.equal(await raw('select status from pras_private.fx_rate_quotes where id=$1',[item(4)]),'approved');
assert.equal(await balance(2),500);
const hist = await runAs(2,'select public.budget_v2_pras_receipt_fx_backup_history($1,$2)',[company(1),'receipt']);
assert.equal(Object.values(hist.rows[0])[0][0].actor,'Test Actor 3');
await fail(runAs(2,'select public.budget_v2_pras_receipt_fx_backup_history($1,$2)',[company(2),'fx']),'42501','Verified');
await fail(runAs(3,'select * from pras_private.receipt_fx_backup_log'),'42501','permission denied');
assert.equal(await raw('select count(*)::integer from pras_private.receipt_fx_backup_log where active'),0);
assert.equal(await countAudit(),3);
// Exercise a true incoming receipt: source chain debits only the source before
// an independently acting Finance reviewer in the destination posts the credit.
await db.exec('reset role');
await db.query("insert into pras_private.beneficiary_review_roles(company_id,user_id,role_code) values($1,$2,'executive_first'),($1,$3,'executive_second')",[company(1),user(6),user(7)]);
await runAs(5,'select public.budget_v2_pras_submit_intercompany_transfer($1,$2,$3,$4,$5,$6)',
  [company(1),item(5),account(1),'TESTB',25,'Test incoming transfer']);
for (const actor of [2,6,7]) {
  await runAs(actor,'select public.budget_v2_pras_act_transfer($1,$2,$3,$4,$5)',[company(1),item(5),'approve',null,null]);
}
await runAs(5,'select public.budget_v2_pras_act_transfer($1,$2,$3,$4,$5)',[company(1),item(5),'execute','TEST-INTERCOMP-1',today]);
assert.equal(await balance(1),575); assert.equal(await balance(2),500);
await runAs(5,'select public.budget_v2_pras_receive_intercompany_transfer($1,$2,$3,$4,$5)',
  [company(2),item(5),item(6),account(2),today]);
const incoming=(await queue(3,2,'receipt')).find(r=>r.id===item(6));
assert.equal(incoming.intercompany,true);
assert.equal(incoming.amount,'25.00');
assert.equal((await queue(3,1,'receipt')).some(r=>r.id===item(6)),false);
await fail(backup(2,2,'receipt',6,incoming.revision_token,'approve'),'42501','backup access');
await backup(3,2,'receipt',6,incoming.revision_token,'approve');
assert.equal(await balance(1),575); assert.equal(await balance(2),525);
assert.equal(await countAudit(),4);
console.log('PRAS Receipt/FX backup verified: expiry/MFA, company isolation, separation, reason, stale review, normal actor/role, amount cap, fiscal rollback, no role retention, audit and exactly-once credit.');
await db.close();
