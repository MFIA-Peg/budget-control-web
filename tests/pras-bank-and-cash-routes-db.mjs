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
await db.exec('reset role');
await db.exec(readFileSync(new URL('../supabase/migrations/20261214110500_pras_bank_workflow_posting.sql',import.meta.url),'utf8'));
await db.exec(`
  insert into pras_private.beneficiary_bank_accounts(id,beneficiary_id,bank_name,holder_name,country,currency,
    account_kind,last_four,secret_id,status,created_by)
    values('${beneficiary(91)}','${beneficiary(1)}','Fixture Bank','Test Vendor','SA','SAR','iban','1234',gen_random_uuid(),'approved','${user(1)}');
  insert into pras_private.treasury_accounts(id,company_id,account_type,label,opening_sar,balance_sar,minimum_sar,evidence_reference,status,created_by)
    values('${account(91)}','${company(1)}','bank','Fixture Bank',500,500,0,'FIXTURE-001','active','${user(3)}');
  update pras_private.payment_drafts set payment_method='bank_transfer',bank_account_id='${beneficiary(91)}' where id='${draft(1)}';
`);
await runAs(3,'select public.budget_v2_pras_set_line_manager($1,$2,$3)',[company(1),'test1@test.invalid','test4@test.invalid']);
await runAs(1,'select public.budget_v2_pras_submit_payment($1,1)',[draft(1)]);
assert.equal(await status(1),'pending_manager');
await setIdentity(2);
assert.deepEqual(await scalar('select public.budget_v2_pras_payment_finance_queue($1,0)',[company(1)]),[]);
await fail(runAs(3,'select public.budget_v2_pras_decide_manager_payment($1,2,true,null)',[draft(1)]),'42501','assigned');
await runAs(4,'select public.budget_v2_pras_decide_manager_payment($1,2,true,null)',[draft(1)]);
assert.equal(await status(1),'pending_finance');
await runAs(2,'select public.budget_v2_pras_schedule_funded_payment($1,3,$2,null,$3)',[draft(1),account(91),day]);
await runAs(5,'select public.budget_v2_pras_allocate_payment($1,$2,4,$3)',[company(1),draft(1),'local']);
assert.equal(await status(1),'approved');
const handoff = 'select public.budget_v2_pras_record_payment_handoff($1,$2,$3,$4,$5,$6,$7)';
const unpaid = 'select public.budget_v2_pras_return_bank_to_creator($1,$2,$3,$4,$5,$6)';
await fail(runAs(5,unpaid,[company(1),draft(1),5,'prepare','Request correction',false]),'22023','has not been made');
await runAs(5,unpaid,[company(1),draft(1),5,'prepare','Request correction',true]);
assert.equal(await status(1),'returned');
await db.exec('reset role');
assert.equal(await scalar('select reserved_sar::text from pras_private.treasury_accounts where id=$1',[account(91)]),'0.00');
await runAs(1,'select public.budget_v2_pras_submit_payment($1,6)',[draft(1)]);
await runAs(4,'select public.budget_v2_pras_decide_manager_payment($1,7,true,null)',[draft(1)]);
await runAs(2,'select public.budget_v2_pras_schedule_funded_payment($1,8,$2,null,$3)',[draft(1),account(91),day]);
await runAs(5,'select public.budget_v2_pras_allocate_payment($1,$2,9,$3)',[company(1),draft(1),'local']);

await fail(runAs(5,handoff,[company(1),draft(1),10,'treasury','BANK-REF',null,null]),'22023','operation type');
await runAs(5,handoff,[company(1),draft(1),10,'treasury','BANK-REF','internal','Bank Display Payee']);
await setIdentity(2);
const bankQueue = await scalar('select public.budget_v2_pras_bank_authorization_queue($1,0)',[company(1)]);
assert.equal(bankQueue[0].bank_operation,'internal');
assert.equal(bankQueue[0].bank_beneficiary_name,'Bank Display Payee');
assert.equal(bankQueue[0].treasury_handoff_reference,'BANK-REF');
const proof = 'select public.budget_v2_pras_record_executed_payment($1,$2,$3,$4,$5,$6,$7,$8)';
await fail(runAs(5,proof,[company(1),draft(1),11,day,'BANK-REF','proof.pdf','application/pdf',pdf]),'22023','any bank authorization');
await runAs(2,handoff,[company(1),draft(1),11,'bank',null,null,null]);
await setIdentity(7);
const report = "select public.budget_v2_pras_payment_report_by($1,$2,null,null,0,'all',null)";
assert.deepEqual(await scalar(report,[company(1),'outstanding']),[]);
assert.deepEqual(await scalar(report,[company(1),'paid']),[]);
await runAs(5,proof,[company(1),draft(1),12,day,'BANK-REF','proof.pdf','application/pdf',pdf]);
await setIdentity(7);
assert.equal((await scalar(report,[company(1),'paid']))[0].payment_reference,'BANK-REF');
console.log('PASS Bank manager approval gates Finance, and Accounting sees bank payment only after proof');

const queue = (actor,scope) => runAs(actor,'select public.budget_v2_pras_bank_posting_queue($1,0) as records',[scope]).then(res=>res.rows[0].records);
const action = (actor,version,decision,note,attach=false) => runAs(actor,'select public.budget_v2_pras_decide_bank_posting($1,$2,$3,$4,$5,$6,$7)',
  [draft(1),version,decision,note,attach?'correction.pdf':null,attach?'application/pdf':null,attach?pdf:null]);
assert.equal((await queue(7,company(1)))[0].stage,'review');
await fail(action(5,0,'post','XYZ'),'42501','independent Accounting');
await action(7,0,'return','Missing invoice');
assert.equal((await queue(1,null))[0].stage,'correction');
await fail(action(5,1,'resubmit','Not owner'),'42501','Only the creator');
await action(1,1,'resubmit','Replaced invoice',true);
assert.equal((await queue(7,company(1)))[0].stage,'review');
await action(7,2,'post','POST-01');
assert.equal((await queue(7,company(1)))[0].stage,'posted');
assert.equal(await status(1),'paid');
await db.exec('reset role');
assert.equal(await scalar('select payment_reference from pras_private.payment_executions where draft_id=$1',[draft(1)]),'BANK-REF');
console.log('PASS bank approval order, Accounting return, owner correction and posting preserve the bank execution');

await db.exec(readFileSync(new URL('../supabase/migrations/20261214143000_pras_role_workspace.sql',import.meta.url),'utf8'));
await setIdentity(1);
assert.ok((await scalar("select public.budget_v2_pras_operational_tabs()")).includes("requests"));
assert.ok((await scalar("select public.budget_v2_pras_creator_workspace(0,'sent')")).drafts.every(row=>row.request_status!=='returned'));
const cashWork = async (actor,scope) => (await runAs(actor,'select public.budget_v2_pras_cash_batch_workspace(0,$1) as result',[scope])).rows[0].result;
const cashId = draft(92);
const saveCash = (version,send) => runAs(1,'select public.budget_v2_pras_save_cash_request($1,$2,null,$3,$4,$5,$6)',[cashId,center(1),'Edited Cash Payment',lines,version,send]);
await saveCash(null,false);
assert.ok((await cashWork(1,'creator_drafts')).batches.some(row=>row.id===cashId && row.editable));
assert.ok(!(await cashWork(4,'department')).batches.some(row=>row.id===cashId));
await saveCash(1,true);
assert.ok((await cashWork(4,'department')).batches.some(row=>row.id===cashId));
await decide(4,cashId,2,false,'Revise payment');
assert.ok(!(await cashWork(4,'department')).batches.some(row=>row.id===cashId));
assert.ok((await cashWork(1,'creator_returned')).batches.some(row=>row.id===cashId));
assert.ok((await cashWork(4,'history')).batches.some(row=>row.id===cashId));
await setIdentity(4);
assert.equal((await scalar('select public.budget_v2_pras_cash_batch_detail($1)',[cashId])).events.at(-1).status,'returned');
await runAs(1,'select public.budget_v2_pras_delete_cash_request($1,3)',[cashId]);
await check(cashId,'deleted');
assert.ok(!(await cashWork(1,'creator_returned')).batches.some(row=>row.id===cashId));
assert.ok(!(await cashWork(7,'posting')).batches.some(row=>row.id===corrected));
console.log('PASS cash draft, edit, private delete, role queue transitions and history');
await db.exec('reset role');
await db.query(`
  insert into pras_private.payment_drafts(id,cost_center_id,created_by,purpose,currency,amount,due_date,beneficiary_id,payment_method,bank_account_id)
    select $1,cost_center_id,created_by,'New bank payment','SAR',10,due_date,beneficiary_id,payment_method,bank_account_id
    from pras_private.payment_drafts where id=$2
`,[draft(3),draft(1)]);
await db.query("insert into pras_private.beneficiary_review_roles values($1,$2,'treasury')",[company(1),user(6)]);
await runAs(1,'select public.budget_v2_pras_submit_payment($1,1)',[draft(3)]);
await runAs(4,'select public.budget_v2_pras_decide_manager_payment($1,2,true,null)',[draft(3)]);
await setIdentity(2);
assert.ok((await scalar('select public.budget_v2_pras_bank_dispatch_choices($1,$2)',[company(1),draft(3)])).some(row=>row.id===user(5)));
await runAs(2,'select public.budget_v2_pras_dispatch_bank_payment($1,$2,3,$3,null,$4,$5)',[company(1),draft(3),account(91),day,user(5)]);
await setIdentity(6);
assert.ok(!(await scalar('select public.budget_v2_pras_treasury_payment_queue($1,0)',[company(1)])).some(row=>row.id===draft(3)));
await fail(runAs(6,'select public.budget_v2_pras_allocate_payment($1,$2,4,$3)',[company(1),draft(3),'local']),'42501','assigned');
await runAs(5,'select public.budget_v2_pras_allocate_payment($1,$2,4,$3)',[company(1),draft(3),'local']);
await runAs(5,handoff,[company(1),draft(3),5,'treasury','BANK-NEW','internal','New Payee']);
await setIdentity(5);
assert.equal((await scalar('select public.budget_v2_pras_bank_sent_queue($1,0)',[company(1)]))[0].id,draft(3));
await setIdentity(2);
assert.equal((await scalar('select public.budget_v2_pras_bank_authorization_queue($1,0)',[company(1)]))[0].bank_operator,'Test Actor 5');
await runAs(2,handoff,[company(1),draft(3),6,'bank',null,null,null]);
await setIdentity(5);
assert.deepEqual(await scalar('select public.budget_v2_pras_bank_sent_queue($1,0)',[company(1)]),[]);
await runAs(5,proof,[company(1),draft(3),7,day,'BANK-NEW','proof.pdf','application/pdf',pdf]);
await setIdentity(5);
assert.deepEqual(await scalar("select public.budget_v2_pras_payment_execution_stage_queue($1,0,'proof')",[company(1)]),[]);
await setIdentity(7);
assert.deepEqual((await scalar('select public.budget_v2_pras_bank_posting_action_queue($1,0)',[company(1)])).map(row=>row.id),[draft(3)]);
console.log('PASS assigned bank officer, Finance authorization, recorded proof, and Accounting-only action queue');

assert.ok((await cashWork(1,'creator_returned')).batches.some(row=>row.id===batch && !row.can_delete));
await fail(runAs(1,'select public.budget_v2_pras_delete_cash_request($1,6)',[batch]),'42501','unpaid');
const fixPaid = (payload) => runAs(1,'select public.budget_v2_pras_save_cash_request($1,$2,null,$3,$4,6,true)',[batch,center(1),'Cash batch',payload]);
await fail(fixPaid(lines.replace('30.50','31.50')),'22023','already been paid');
await fixPaid(lines);
await check(batch,'accounting_audit');
assert.ok(!(await cashWork(5,'cash')).batches.some(row=>row.id===batch));
console.log('PASS returned cash already paid cannot be deleted or paid a second time');
await db.exec('reset role');
await db.exec(readFileSync(new URL('../supabase/migrations/20261214152500_pras_top_navigation.sql',import.meta.url),'utf8'));
await setIdentity(2);
assert.equal(await scalar('select public.budget_v2_pras_role_navigation_access()'),true);
const overview = 'select public.budget_v2_pras_finance_stage_overview($1,$2) as payments';
const rows = await scalar(overview,[company(1),'accounting/records']);
assert.equal(rows.length,1);
assert.equal(rows[0].title,'New bank payment');
assert.equal(rows[0].currency,'SAR');
assert.ok(!('beneficiary_bank_name' in rows[0]));
await fail(runAs(2,overview,[company(2),'accounting/records']),'42501','unavailable');
await fail(runAs(5,overview,[company(1),'accounting/records']),'42501','unavailable');
await setIdentity(5);
assert.equal(await scalar('select public.budget_v2_pras_role_navigation_access()'),false);
await db.exec('reset role');
await db.query('update budget_v2.members set finance_admin=true where user_id=$1',[user(3)]);
await setIdentity(3);
assert.equal(await scalar('select public.budget_v2_pras_role_navigation_access()'),true);
await setIdentity(2,{aal:'aal1'});
assert.equal(await scalar('select public.budget_v2_pras_role_navigation_access()'),false);
console.log('PASS Finance all-role navigation, stage oversight, company isolation, and MFA');
await db.exec('reset role');
await db.exec("insert into budget_v2.departments values(2,'Fabrication')");
await db.query(`insert into pras_private.functional_assignments(user_id,role_id,company_id,department_id,changed_by)
  select $1,id,$2,2,$3 from pras_private.functional_roles where name='Department Manager'`,[user(4),company(1),user(3)]);
const linkAndRoute = readFileSync(new URL('../supabase/migrations/20261214155500_pras_department_payment_mapping.sql',import.meta.url),'utf8');
await db.exec(linkAndRoute);
await db.exec(linkAndRoute);
const mapped = await scalar('select id from pras_private.cost_centers where company_id=$1 and department_id=2',[company(1)]);
assert.ok(mapped);
assert.equal(await scalar('select count(*)::int from pras_private.cost_centers where company_id=$1 and department_id=2',[company(1)]),1);
assert.equal(await scalar('select count(*)::int from pras_private.payment_monthly_limits where cost_center_id=$1',[mapped]),0);
await db.query('insert into pras_private.requester_departments values($1,$2,2)',[user(1),company(1)]);
await setIdentity(1);
assert.ok((await scalar("select public.budget_v2_pras_creator_workspace(0,'drafts')")).cost_centers.some(center=>center.id===mapped));
assert.ok((await cashWork(1,'creator_drafts')).centers.some(center=>center.id===mapped));
await db.exec('reset role');
await db.query(`update pras_private.payment_line_managers set manager_id=$1 where requester_id=$2 and company_id=$3`,[user(6),user(1),company(1)]);
await db.query(`insert into pras_private.payment_drafts(id,cost_center_id,created_by,purpose,currency,amount,due_date,beneficiary_id,payment_method,bank_account_id)
  select $1,$2,created_by,'Department-routed payment','SAR',5,due_date,beneficiary_id,payment_method,bank_account_id from pras_private.payment_drafts where id=$3`,[draft(4),mapped,draft(3)]);
await fail(runAs(1,'select public.budget_v2_pras_submit_payment($1,1)',[draft(4)]),'22023','Record an approved payment budget');
await db.exec('reset role');
await db.query(`insert into pras_private.payment_monthly_limits(cost_center_id,period,limit_sar,source_reference)
  values($1,date_trunc('month',current_date)::date,50,'TEST-ONLY')`,[mapped]);
await runAs(1,'select public.budget_v2_pras_submit_payment($1,1)',[draft(4)]);
await db.exec('reset role');
assert.equal(await scalar('select manager_id from pras_private.payment_request_submissions where draft_id=$1',[draft(4)]),user(4));
await fail(runAs(6,'select public.budget_v2_pras_decide_manager_payment($1,2,true,null)',[draft(4)]),'42501','assigned');
await runAs(4,'select public.budget_v2_pras_decide_manager_payment($1,2,true,null)',[draft(4)]);
assert.equal(await status(4),'pending_finance');
console.log('PASS managed department appears for bank and cash, budget still required, and bank review goes to the assigned department manager');

await db.exec('reset role');
// The lightweight Budget fixture models only columns used by the earlier PRAS migrations.
await db.exec(`
  alter table budget_v2.departments add column code text;
  alter table budget_v2.projects add column customer_id bigint, add column start_date date, add column end_date date,
    add column status text not null default 'planned';
  create table budget_v2.customers(id bigint primary key,name text);
`);
await db.query("insert into budget_v2.projects(id,name,department_id) values(10,'Shared Project',2)");
await db.query("insert into budget_v2.project_departments values(10,2)");
await db.query("insert into budget_v2.pricing_project_managers values($1,10)",[user(6)]);
await db.exec(readFileSync(new URL('../supabase/migrations/20261214170000_pras_independent_departments_and_projects.sql',import.meta.url),'utf8'));
assert.equal(await scalar('select shared_id from pras_private.departments where id=2'),2);
assert.equal(await scalar('select name from pras_private.projects where id=10'),'Shared Project');
assert.equal(await scalar('select count(*)::int from pras_private.project_manager_assignments where project_id=10'),0);
await db.query("update budget_v2.projects set name='Changed in purchasing' where id=10");
await db.query("update budget_v2.departments set name='Changed in budget' where id=2");
assert.equal(await scalar('select name from pras_private.projects where id=10'),'Shared Project');
assert.equal(await scalar('select name from pras_private.departments where id=2'),'Fabrication');
await setIdentity(3);
const records = "select public.budget_v2_pras_admin_records($1)";
assert.ok((await scalar(records,['projects'])).records.some(row=>row.id===10 && row.department==='Fabrication'));
const saveLocal = 'select public.budget_v2_pras_save_admin_record($1,$2,$3,null)';
await runAs(3,saveLocal,['departments',null,JSON.stringify({name:'Payments Only'})]);
await runAs(3,saveLocal,['projects',null,JSON.stringify({name:'Payments Project',department_id:'2',status:'active'})]);
await db.exec('reset role');
assert.equal(await scalar("select count(*)::int from budget_v2.departments where name='Payments Only'"),0);
assert.equal(await scalar("select count(*)::int from budget_v2.projects where name='Payments Project'"),0);
assert.equal(await scalar("select count(*)::int from pras_private.projects where name='Payments Project'"),1);
await db.query(`insert into pras_private.functional_assignments(user_id,role_id,company_id,department_id,project_id)
  select $1,id,$2,2,10 from pras_private.functional_roles where name='Project Manager'`,[user(4),company(1)]);
assert.equal(await scalar('select user_id from pras_private.project_manager_assignments where project_id=10'),user(4));
await runAs(3,'select public.budget_v2_pras_set_project_link($1,$2,$3,true)',[company(1),mapped,10]);
await setIdentity(1);
assert.ok((await scalar("select public.budget_v2_pras_creator_workspace(0,'drafts')")).project_options.some(p=>p.id==='10'));
await db.exec('reset role');
await db.query(`insert into pras_private.payment_drafts(id,cost_center_id,project_id,created_by,purpose,currency,amount,due_date,beneficiary_id,payment_method,bank_account_id)
  select $1,$2,10,created_by,'Locally routed project payment','SAR',5,due_date,beneficiary_id,payment_method,bank_account_id from pras_private.payment_drafts where id=$3`,[draft(7),mapped,draft(3)]);
await runAs(1,'select public.budget_v2_pras_submit_payment($1,1)',[draft(7)]);
await db.exec('reset role');
assert.equal(await scalar('select manager_id from pras_private.payment_request_submissions where draft_id=$1',[draft(7)]),user(4));
await fail(runAs(5,records,['projects']),'42501','');
console.log('PASS independent PRAS registers, preserved IDs, local manager assignment and no writes to other portals');
await db.close();

