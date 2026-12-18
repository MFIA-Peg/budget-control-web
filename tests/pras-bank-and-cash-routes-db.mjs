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
// Native direct-bank drafts use real existing draft/document guards plus an
// explicit company/department/project filing predicate. All data is synthetic.
await db.exec('reset role');
await db.exec(`
  create table pras_private.central_effective(member uuid,company_id uuid,department_id text,portal text,path text);
  create table pras_private.central_managed(member uuid,portal text);
`);
for (const name of ['20261218235000_pras_native_department_budgets.sql','20261219002000_pras_native_payment_drafts.sql','20261219002100_pras_native_filing_ui.sql'])
  await db.exec(readFileSync(new URL(name,sqlDir),'utf8'));
const nativePortalDef=readFileSync(new URL('20261219003000_pras_native_central_scope.sql',sqlDir),'utf8');
await db.exec(nativePortalDef.slice(nativePortalDef.indexOf('create or replace function public.budget_v2_pras_access()')));
await db.query('delete from budget_v2.pras_portal_access where user_id=any($1::uuid[])',[[1,2,4,5,7].map(user)]);
await db.query('update budget_v2.members set system_admin=false where user_id=any($1::uuid[])',[[4,7].map(user)]);
await db.exec(`
  create trigger central_draft_entry after insert or delete or update of
    cost_center_id,purpose,currency,amount,due_date,beneficiary_id,payment_method,
    bank_account_id,project_id,deleted_at on pras_private.payment_drafts
    for each row execute function pras_private.guard_central_entry('pras');
  insert into pras_private.payment_company_departments values
    ('${company(1)}',1,true),('${company(1)}',2,true),('${company(2)}',2,true);
  insert into pras_private.payment_company_projects values('${company(1)}',2,10);
  insert into pras_private.central_managed values('${user(1)}','pras');
  insert into pras_private.central_effective values
    ('${user(1)}','${company(1)}','1','pras','${company(1)}/1/pras/creator/add'),
    ('${user(1)}','${company(1)}','1','pras','${company(1)}/1/pras/creator/edit');
`);
const native=draft(120), nativeDoc=draft(121);
const nativeSave='select public.budget_v2_pras_save_native_bank_draft($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13) as version';
const legacyPayee=(await db.query('select beneficiary_id,bank_account_id from pras_private.payment_drafts where id=$1',[draft(3)])).rows[0];
const args=[native,null,company(1),1,2,10,'Native project filing','SAR','123.45',day,
  legacyPayee.beneficiary_id,legacyPayee.bank_account_id,
  JSON.stringify([{p_id:nativeDoc,p_name:'proof.pdf',p_mime:'application/pdf',p_base64:pdf}])];
await fail(runAs(1,nativeSave,args),'42501','outside your filing permission');
await db.exec('reset role');
await db.query(`insert into pras_private.payment_filing_delegations(member,company_id,origin_department_id,charged_department_id,project_id)
  values($1,$2,1,2,10)`,[user(1),company(1)]);
assert.equal((await runAs(1,nativeSave,args)).rows[0].version,1);
assert.equal((await runAs(1,nativeSave,args)).rows[0].version,1);
const nativeOrigins='select public.budget_v2_pras_native_filing_origins() as origins';
const uiOrigins=(await runAs(1,nativeOrigins)).rows[0].origins;
assert.equal(uiOrigins.length,1);
assert.equal(uiOrigins[0].company_id,company(1));
assert.equal(uiOrigins[0].department_id,'1');
assert.equal(uiOrigins[0].can_add,true);
assert.equal(uiOrigins[0].can_edit,true);
await fail(runAs(4,nativeOrigins),'42501','Verified Payments access');
const uiChoices='select public.budget_v2_pras_native_filing_choices($1,$2,$3) as choices';
for (const action of ['add','edit']) {
  const choice=(await runAs(1,uiChoices,[company(1),1,action])).rows[0].choices.find(row=>row.department_id==='2');
  assert.equal(choice.can_file_without_project,false);
  assert.deepEqual(choice.projects,[{id:'10',name:'Shared Project'}]);
}
assert.deepEqual((await runAs(1,uiChoices,[company(2),2,'add'])).rows[0].choices,[]);
await fail(runAs(1,uiChoices,[company(1),1,'approve']),'22023','Invalid filing action');
const eligiblePayees='select public.budget_v2_pras_native_draft_beneficiaries($1,$2,$3,$4,0) as payees';
const chosenPayee=(await runAs(1,eligiblePayees,[company(1),1,'add',''])).rows[0].payees
  .find(row=>row.id===legacyPayee.beneficiary_id);
assert.ok(chosenPayee);
assert.ok(!Object.keys(chosenPayee).some(k=>/account|contact|document/.test(k)));
await fail(runAs(1,eligiblePayees,[company(2),2,'add','']),'42501','filing access');
const eligibleBanks='select public.budget_v2_pras_native_draft_payment_options($1,$2,$3,$4,$5) as options';
const paymentOptions=(await runAs(1,eligibleBanks,[company(1),1,'add',legacyPayee.beneficiary_id,'SAR'])).rows[0].options;
assert.equal(paymentOptions.eligible,true);
assert.deepEqual(Object.keys(paymentOptions.accounts.find(x=>x.id===legacyPayee.bank_account_id)).sort(),
  ['bank_name','id','last_four']);
assert.deepEqual((await runAs(1,eligibleBanks,[company(1),1,'add',beneficiary(2),'SAR'])).rows[0].options,
  {eligible:false,account_currencies:[],accounts:[]});


const owned=(await runAs(1,'select public.budget_v2_pras_native_bank_drafts(0) as drafts')).rows[0].drafts[0];
assert.equal(owned.department,'Fabrication');
assert.equal(owned.project_id,'10');
assert.equal(owned.charged_department_id,'2');
assert.equal(owned.origin_department_id,'1');
assert.ok(!Object.keys(owned).some(k=>k.includes('center')));
await fail(runAs(4,'select public.budget_v2_pras_native_bank_drafts(0) as drafts'),'42501','Verified Payments access');
const nativeDocs='select public.budget_v2_pras_payment_documents($1) as docs';
assert.equal((await runAs(1,nativeDocs,[native])).rows[0].docs.items.length,1);
await fail(runAs(4,nativeDocs,[native]),'42501','unavailable');
await db.exec('reset role');
assert.equal(await scalar('select cost_center_id is null from pras_private.payment_drafts where id=$1',[native]),true);
const currentEdit=[...args]; currentEdit[1]=1; currentEdit[6]='Corrected native purpose'; currentEdit[12]=JSON.stringify([]);
assert.equal((await runAs(1,nativeSave,currentEdit)).rows[0].version,2);
await fail(runAs(1,nativeSave,currentEdit),'P0001','changed');
const forged=[...args]; forged[0]=draft(122); forged[10]=beneficiary(2); forged[11]=null; forged[12]=JSON.stringify([]);
await fail(runAs(1,nativeSave,forged),'22023','selected company');
await db.exec('reset role');
assert.equal(await scalar('select count(*)::int from pras_private.payment_drafts where id=$1',[forged[0]]),0);
console.log('PASS native bank draft, retry, edit and attachment isolation through production-shaped SQL without a cost center ID');
await db.exec('reset role');
await db.exec(readFileSync(new URL('20261217110000_pras_original_request_review.sql',sqlDir),'utf8'));
await db.exec(readFileSync(new URL('20261219005000_pras_native_submit_and_review.sql',sqlDir),'utf8'));
await db.exec(`
  insert into pras_private.central_effective values
   ('${user(4)}','${company(1)}','2','pras','${company(1)}/2/pras/project/review');
`);
const nativeSubmit='select public.budget_v2_pras_submit_native_bank($1,$2) as ref';
const reference=(await runAs(1,nativeSubmit,[native,2])).rows[0].ref;
assert.match(reference,/PAY/);
assert.equal((await runAs(1,nativeSubmit,[native,2])).rows[0].ref,reference);
assert.equal(await status(120),'pending_manager');
assert.equal(await scalar(`select b.approved_sar is null and a.amount_sar=123.45 and a.state='reserved'
  from pras_private.department_payment_budgets b join pras_private.department_payment_budget_allocations a on a.budget_id=b.id
  where a.request_id=$1 and b.department_id=2 and b.project_id=10`,[native]),true);
assert.equal((await runAs(4,nativeDocs,[native])).rows[0].docs.items.length,1);
await fail(runAs(6,nativeDocs,[native]),'42501','unavailable');
const nativeDecide='select public.budget_v2_pras_decide_native_manager($1,$2,$3,$4)';
await fail(runAs(6,nativeDecide,[native,3,false,'Not assigned']),'42501','assigned independent manager');
await runAs(4,nativeDecide,[native,3,false,'Native return']);
assert.equal(await status(120),'returned');
assert.equal(await scalar('select state from pras_private.department_payment_budget_allocations where request_id=$1',[native]),'released');
assert.equal((await runAs(1,nativeSubmit,[native,4])).rows[0].ref,reference);
await runAs(4,nativeDecide,[native,5,true,null]);
assert.equal(await status(120),'pending_finance');
const snapshot=await scalar("select snapshot from pras_private.payment_first_submissions where draft_id=$1",[native]);
assert.equal(snapshot.department,'Fabrication');
assert.equal(snapshot.project,'Shared Project');
assert.ok(!Object.keys(snapshot).some(k=>k.includes('center')));
console.log('PASS native project bank submission, idempotence, manager scope and return/resubmission without approved budget');
// A payroll draft stores aggregate department amounts and cannot enter either
// the native direct-bank workflow or the legacy submission path.
await db.exec('reset role');
await db.exec(readFileSync(new URL('20261219005500_pras_native_payroll_drafts.sql',sqlDir),'utf8'));
const payrollId=draft(180);
const payrollDepartments='select public.budget_v2_pras_native_payroll_departments($1,$2,$3) as departments';
const savePayroll='select public.budget_v2_pras_save_native_payroll_draft($1,$2,$3,$4,$5,$6,$7) as version';
const payrollPayload=(id,version,total,rows)=>[id,version,company(1),1,total,day,JSON.stringify(rows)];
const alpha={department_id:'1',amount_sar:'0.10'};
const beta={department_id:'2',amount_sar:'0.20'};
assert.deepEqual((await runAs(1,payrollDepartments,[company(1),1,'add'])).rows[0].departments,
  [{department_id:'1',name:'Operations'}]);
await fail(runAs(1,savePayroll,payrollPayload(payrollId,null,'0.30',[alpha,beta])),
  '42501','department is not authorized');
await fail(runAs(1,payrollDepartments,[company(2),2,'add']),'42501','Native payroll filing access');
await db.exec('reset role');
await db.query(`insert into pras_private.payment_filing_delegations(member,company_id,origin_department_id,charged_department_id,project_id)
  values($1,$2,1,2,null)`,[user(1),company(1)]);
const permitted=(await runAs(1,payrollDepartments,[company(1),1,'add'])).rows[0].departments;
assert.deepEqual(permitted.map(row=>row.department_id).sort(),['1','2']);
for (const [rows,message] of [
  [[alpha,alpha],'must be unique'],
  [[alpha,{...beta,employee_name:'Never persist this'}],'department totals'],
  [[alpha,{...beta,project_id:'10'}],'department totals'],
  [[alpha,{...beta,amount_sar:'0.205'}],'department totals'],
  [[alpha,{...beta,department_id:'999'}],'department is not authorized']
]) {
  const code=message.includes('not authorized')?'42501':'22023';
  await fail(runAs(1,savePayroll,payrollPayload(draft(181),null,message.includes('unique')?'0.20':'0.30',rows)),code,message);
}
await fail(runAs(1,savePayroll,payrollPayload(draft(181),null,'0.31',[alpha,beta])),'22023','sum to the total');
assert.equal((await runAs(1,savePayroll,payrollPayload(payrollId,null,'0.30',[alpha,beta]))).rows[0].version,1);
assert.equal((await runAs(1,savePayroll,payrollPayload(payrollId,null,'0.30',[beta,alpha]))).rows[0].version,1);
await db.exec('reset role');
const payrollStored=(await db.query(`select count(*)::int as allocations,sum(a.amount_sar)::text as total
  from pras_private.payroll_draft_allocations a where a.draft_id=$1`,[payrollId])).rows[0];
assert.deepEqual(payrollStored,{allocations:2,total:'0.30'});
assert.equal(await scalar(`select cost_center_id is null and charged_department_id is null and
  project_id is null and native_payment_kind='payroll' and currency='SAR' and purpose='Payroll' and
  bank_account_id is null from pras_private.payment_drafts where id=$1`,[payrollId]),true);
const payrollDrafts='select public.budget_v2_pras_native_bank_drafts(0) as drafts';
const payrollRecord=(await runAs(1,payrollDrafts)).rows[0].drafts.find(row=>row.id===payrollId);
assert.deepEqual(payrollRecord.payroll_allocations,[alpha,beta]);
assert.equal(payrollRecord.can_view_documents,false);
assert.ok(!(await runAs(4,payrollDrafts)).rows[0].drafts.some(row=>row.id===payrollId));
await fail(runAs(1,nativeDocs,[payrollId]),'42501','unavailable');
await assert.rejects(runAs(1,nativeSubmit,[payrollId,1]));
await assert.rejects(runAs(1,'select public.budget_v2_pras_submit_payment($1,1)',[payrollId]));
await db.exec('reset role');
assert.equal(await scalar('select count(*)::int from pras_private.payment_request_submissions where draft_id=$1',[payrollId]),0);
assert.equal(await scalar('select count(*)::int from pras_private.department_payment_budget_allocations where request_id=$1',[payrollId]),0);
assert.equal((await runAs(1,savePayroll,payrollPayload(payrollId,1,'0.40',[alpha,{...beta,amount_sar:'0.30'}]))).rows[0].version,2);
await fail(runAs(1,savePayroll,payrollPayload(payrollId,1,'0.30',[alpha,beta])),'P0001','changed');
await db.exec('reset role');
await db.query("delete from pras_private.payment_filing_delegations where member=$1 and project_id is null",[user(1)]);
assert.ok(!(await runAs(1,payrollDrafts)).rows[0].drafts.some(row=>row.id===payrollId));
console.log('PASS native Payroll draft exact-cent aggregate storage, no employee fields, isolation, retry and no submission');
await db.exec('reset role');
await db.exec(readFileSync(new URL('20261218231000_pras_peg_external_executive.sql',sqlDir),'utf8'));
await db.exec(readFileSync(new URL('20261219006000_pras_native_bank_processing.sql',sqlDir),'utf8'));
await db.exec(`
  update pras_private.companies set code='PEG-FIXTURE' where code='PEG';
  update pras_private.companies set code='PEG',single_external_bank_executive=true where id='${company(1)}';
  insert into pras_private.central_effective values
    ('${user(2)}','${company(1)}','2','pras','${company(1)}/2/pras/finance/approve'),
    ('${user(5)}','${company(1)}','2','pras','${company(1)}/2/pras/bank/upload'),
    ('${user(5)}','${company(1)}','2','pras','${company(1)}/2/pras/bank/proof'),
    ('${user(7)}','${company(1)}','2','pras','${company(1)}/2/pras/accounting/post');
`);
await db.exec('reset role');
await db.exec(readFileSync(new URL('20261219006500_pras_native_bank_workspace.sql',sqlDir),'utf8'));
await db.exec(`insert into pras_private.central_effective values
 ('${user(8)}','${company(1)}','2','pras','${company(1)}/2/pras/manager/review')`);
const deptNotice='select public.budget_v2_pras_department_project_budget_notices() as rows';
const notice=(await runAs(8,deptNotice)).rows[0].rows.find(row=>row.reference===reference);
assert.ok(notice && notice.project==='Shared Project' && notice.advisory.state==='missing_budget');
assert.deepEqual(Object.keys(notice).sort(),['advisory','department','project','reference']);
assert.deepEqual((await runAs(6,deptNotice)).rows[0].rows,[]);
const scopedFinance=(await runAs(2,'select public.budget_v2_pras_payment_finance_queue($1,0) as rows',[company(1)])).rows[0].rows;
assert.equal(scopedFinance.find(x=>x.id===native)?.budget_advisory.state,'missing_budget');
assert.equal(scopedFinance.find(x=>x.id===native)?.department,'Fabrication');
await db.exec('reset role');
await db.exec(readFileSync(new URL('20261219009700_pras_native_bank_central_roles.sql',sqlDir),'utf8'));
await db.query("delete from pras_private.beneficiary_review_roles where company_id=$1",[company(1)]);
assert.equal(await scalar('select count(*)::int from pras_private.beneficiary_review_roles where company_id=$1',[company(1)]),0);
const centralFinanceQueue=(await runAs(2,'select public.budget_v2_pras_payment_finance_queue($1,0) as rows',[company(1)])).rows[0].rows;
assert.ok(centralFinanceQueue.some(row=>row.id===native && row.department==='Fabrication'));
assert.ok(centralFinanceQueue.every(row=>row.native_request));
const centralFundOptions=await runAs(2,'select public.budget_v2_pras_native_bank_funding_options($1,$2) as rows',[company(1),native]);
assert.ok(centralFundOptions.rows[0].rows.some(row=>row.id===account(91)));
await fail(runAs(5,'select public.budget_v2_pras_native_bank_funding_options($1,$2)',[company(1),native]),'42501','charged department');
const nativeDispatch='select public.budget_v2_pras_dispatch_bank_payment($1,$2,$3,$4,$5,$6,$7)';
await runAs(2,nativeDispatch,[company(1),native,6,account(91),null,day,user(5)]);
assert.equal(await status(120),'pending_treasury');
assert.equal(await scalar('select single_external_bank_executive from pras_private.payment_request_submissions where draft_id=$1',[native]),true);
await runAs(5,'select public.budget_v2_pras_allocate_payment($1,$2,7,$3)',[company(1),native,'local']);
const negativeReturnArgs=[company(1),native,8,'prepare','Request correction',false];
await fail(runAs(5,unpaid,negativeReturnArgs),'22023','has not been made');
await runAs(5,unpaid,[company(1),native,8,'prepare','Request correction',true]);
assert.equal(await status(120),'returned');
assert.equal(await scalar('select state from pras_private.department_payment_budget_allocations where request_id=$1',[native]),'released');
await runAs(1,nativeSubmit,[native,9]);
await runAs(4,nativeDecide,[native,10,true,null]);
await runAs(2,nativeDispatch,[company(1),native,11,account(91),null,day,user(5)]);
await runAs(5,'select public.budget_v2_pras_allocate_payment($1,$2,12,$3)',[company(1),native,'local']);
await runAs(5,handoff,[company(1),native,13,'treasury','NATIVE-BANK-REF','internal','Bank Payee']);
await runAs(2,handoff,[company(1),native,14,'bank',null,null,null]);
await fail(runAs(5,proof,[company(1),native,15,day,'NATIVE-BANK-REF','native-paid.pdf','application/pdf',pdf]),
  '22023','single final executive');
const nativeProof='select public.budget_v2_pras_record_external_executive_payment($1,$2,$3,$4,$5,$6,$7,$8,$9)';
await runAs(5,nativeProof,[company(1),native,15,day,'NATIVE-BANK-REF','native-paid.pdf','application/pdf',pdf,'NATIVE-EXEC-REF']);
assert.equal(await status(120),'paid');
assert.equal(await scalar('select count(*)::int from budget_v2.pras_portal_access where user_id=any($1::uuid[])',[[1,2,4,5,7].map(user)]),0);
assert.deepEqual((await db.query('select state,amount_sar::text from pras_private.department_payment_budget_allocations where request_id=$1',[native])).rows,
  [{state:'posted',amount_sar:'123.45'}]);
await runAs(7,'select public.budget_v2_pras_decide_bank_posting($1,0,$2,$3,null,null,null)',[native,'post','NATIVE-ACCOUNTING-REF']);
await db.exec('reset role');
assert.equal(await scalar('select status from pras_private.bank_accounting_review where draft_id=$1',[native]),'posted');
const nativeProvenance=await runAs(7,'select public.budget_v2_pras_payment_provenance($1) as details',[native]);
assert.equal((await runAs(7,'select public.budget_v2_pras_payment_proof($1) as proof',[native])).rows[0].proof.name,'native-paid.pdf');
await fail(runAs(6,'select public.budget_v2_pras_payment_proof($1)',[native]),'42501','unavailable');
await db.exec('reset role');
assert.equal(await scalar('select count(*)::int from pras_private.beneficiary_review_roles where company_id=$1',[company(1)]),0);
assert.equal(nativeProvenance.rows[0].details.original.department,'Fabrication');
assert.equal(nativeProvenance.rows[0].details.original.attachments.length,1);
await fail(runAs(6,'select public.budget_v2_pras_payment_provenance($1)',[native]),'42501','unavailable');
assert.ok((await runAs(7,report,[company(1),'paid'])).rows[0].budget_v2_pras_payment_report_by
  .some(r=>r.id===native && r.department==='Fabrication'));
console.log('PASS native bank Finance, Treasury, independent bank verification, external evidence, debit and accounting posting');
const workspace=(actor,view)=>runAs(actor,'select public.budget_v2_pras_native_bank_workspace(0,$1) as rows',[view])
  .then(result=>result.rows[0].rows);
const requesterSent=(await workspace(1,'sent')).find(row=>row.id===native);
assert.ok(requesterSent && requesterSent.request_status==='paid' && requesterSent.can_view_proof && !requesterSent.can_submit);
assert.equal(requesterSent.charged_department_id,'2');
assert.deepEqual(await workspace(4,'sent'),[]);
assert.equal((await workspace(1,'drafts')).some(row=>row.id===native),false);
await db.exec('reset role');
await db.exec(readFileSync(new URL('20261219008000_pras_native_payroll_review.sql',sqlDir),'utf8'));
await db.query("delete from pras_private.central_effective where member=$1 and company_id=$2 and path like '%/pras/manager/review'",[user(8),company(1)]);
await db.query(`insert into pras_private.payment_filing_delegations(member,company_id,origin_department_id,charged_department_id,project_id)
  values($1,$2,1,2,null)`,[user(1),company(1)]);
await db.exec(`
  insert into pras_private.central_effective values
    ('${user(1)}','${company(1)}','1','pras','${company(1)}/1/pras/manager/review'),
    ('${user(4)}','${company(1)}','2','pras','${company(1)}/2/pras/manager/review'),
    ('${user(8)}','${company(2)}','2','pras','${company(2)}/2/pras/manager/review');
  insert into pras_private.department_payment_budgets(company_id,department_id,kind,period,approved_sar,approved_reference)
    values('${company(1)}',1,'payroll',date_trunc('month',current_date)::date,0.08,'PAYROLL-ONLY-FIXTURE');
`);
const submitPayrollReview='select public.budget_v2_pras_submit_native_payroll_review($1,$2) as review';
const payrollQueue='select public.budget_v2_pras_native_payroll_manager_queue($1,$2,0) as rows';
const decidePayrollReview='select public.budget_v2_pras_decide_native_payroll_review($1,$2,$3,$4,$5,$6) as own_result';
const payReview=(actor,version)=>runAs(actor,submitPayrollReview,[payrollId,version]).then(res=>res.rows[0].review);
const payQueue=(actor,co,department)=>runAs(actor,payrollQueue,[co,department]).then(res=>res.rows[0].rows);
const payDecision=(actor,attempt,department,version,approved,note=null)=>
  runAs(actor,decidePayrollReview,[payrollId,attempt,department,version,approved,note]).then(res=>res.rows[0].own_result);
await fail(payReview(4,2),'42501','Payroll draft unavailable');
await fail(payReview(1,2),'22023','exactly one independent Payroll reviewer'); // creator cannot be assigned
await db.exec('reset role');
assert.equal(await scalar('select count(*)::int from pras_private.native_payroll_reviews where draft_id=$1',[payrollId]),0);
await db.exec(`insert into pras_private.central_effective values
    ('${user(6)}','${company(1)}','1','pras','${company(1)}/1/pras/manager/review')`);
const beforeReview=(await workspace(1,'drafts')).find(row=>row.id===payrollId);
assert.equal(beforeReview.can_submit_payroll,true);
assert.equal(beforeReview.can_submit,false);
const payrollReviewOne=await payReview(1,2);
assert.match(payrollReviewOne.reference,/^PEG-PRL-\d{4}-\d+/);
assert.deepEqual(await payReview(1,2),payrollReviewOne);
assert.equal((await workspace(1,'drafts')).some(row=>row.id===payrollId),false);
const payrollSent=(await workspace(1,'sent')).find(row=>row.id===payrollId);
assert.equal(payrollSent.request_status,'pending_manager');
assert.equal(payrollSent.editable,false);
assert.equal(payrollSent.can_submit_payroll,false);
await fail(runAs(1,savePayroll,payrollPayload(payrollId,3,'0.40',[alpha,{...beta,amount_sar:'0.30'}])),
  '42501','Payroll is in review');
const managerScopes='select public.budget_v2_pras_native_payroll_manager_scopes() as rows';
const fabScopes=(await runAs(4,managerScopes)).rows[0].rows;
assert.deepEqual(fabScopes.map(row=>[row.company_id,row.department_id]),[[company(1),'2']]);
assert.ok(fabScopes.every(row=>!Object.keys(row).some(key=>/amount|total|count/.test(key))));
const opsPayQueue=(await payQueue(6,company(1),1))[0];
const fabPayQueue=(await payQueue(4,company(1),2))[0];
assert.equal(opsPayQueue.amount_sar,'0.10');
assert.deepEqual(opsPayQueue.budget_advisory,{state:'over_budget',available_sar:'0.08',shortfall_sar:'0.02'});
assert.equal(fabPayQueue.amount_sar,'0.30');
assert.deepEqual(fabPayQueue.budget_advisory,{state:'missing_budget',available_sar:null,shortfall_sar:null});
assert.deepEqual(Object.keys(fabPayQueue).sort(),
  ['id','attempt','version','reference','department_id','department','amount_sar','currency','period','submitted_at','budget_advisory'].sort());
assert.deepEqual(await payQueue(4,company(1),1),[]);
assert.deepEqual(await payQueue(6,company(1),2),[]);
assert.deepEqual(await payQueue(8,company(1),2),[]);
assert.deepEqual(await payQueue(4,company(2),2),[]);
assert.deepEqual(await payQueue(1,company(1),1),[]);
await fail(runAs(4,nativeDocs,[payrollId]),'42501','unavailable');
await fail(payDecision(4,1,1,1,true),'42501','assigned independent manager');
await fail(payDecision(1,1,1,1,true),'42501','assigned independent manager');
assert.equal(await payDecision(6,1,1,1,true),'approved');
assert.equal(await payDecision(6,1,1,1,true),'approved');
assert.equal(await payDecision(4,1,2,1,false,'Correct department total'),'returned');
assert.equal(await payDecision(4,1,2,1,false,'Correct department total'),'returned');
await fail(payDecision(6,1,1,1,true),'P0001','review changed');
const returnedPayroll=(await workspace(1,'returned')).find(row=>row.id===payrollId);
assert.equal(returnedPayroll.request_note,'Correct department total');
assert.equal(returnedPayroll.can_submit_payroll,true);
assert.equal((await runAs(1,savePayroll,payrollPayload(payrollId,4,'0.30',[alpha,beta]))).rows[0].version,5);
const payrollReviewTwo=await payReview(1,5);
assert.equal(payrollReviewTwo.reference,payrollReviewOne.reference);
assert.equal(payrollReviewTwo.attempt,2);
assert.ok((await payQueue(6,company(1),1)).some(row=>row.attempt===2));
await fail(payDecision(6,1,1,1,true),'P0001','superseded');
assert.equal(await payDecision(6,2,1,1,false,'Review totals again'),'returned');
assert.deepEqual(await payQueue(4,company(1),2),[]);
await db.exec('reset role');
assert.equal(await scalar('select status from pras_private.native_payroll_review_lines where draft_id=$1 and attempt=2 and department_id=2',[payrollId]),'cancelled');
assert.equal((await payReview(1,7)).attempt,3);
assert.equal(await payDecision(6,3,1,1,true),'approved');
assert.equal((await workspace(1,'sent')).find(row=>row.id===payrollId).request_status,'pending_manager');
assert.equal(await payDecision(4,3,2,1,true),'approved');
assert.equal(await payDecision(4,3,2,1,true),'approved');
assert.equal((await workspace(1,'sent')).find(row=>row.id===payrollId).request_status,'pending_finance');
await db.exec('reset role');
assert.equal(await scalar('select count(*)::int from pras_private.payment_request_submissions where draft_id=$1',[payrollId]),0);
assert.equal(await scalar('select count(*)::int from pras_private.department_payment_budget_allocations where request_id=$1',[payrollId]),0);
assert.equal(await scalar('select count(*)::int from pras_private.payment_executions where draft_id=$1',[payrollId]),0);
assert.equal(await scalar("select has_table_privilege('authenticated','pras_private.native_payroll_review_lines','select')"),false);
console.log('PASS aggregate Payroll reviewer isolation, own budget warnings, confirm/return/retry and no Treasury funding or debit');
await db.exec(readFileSync(new URL('20261219009000_pras_native_payroll_processing.sql',sqlDir),'utf8'));
// The payroll actors below deliberately have no old company-wide assignments.
// This also verifies the native workflow never manufactures one as a side effect.
await db.query("delete from pras_private.beneficiary_review_roles where user_id=any($1::uuid[])",[[2,5,7].map(user)]);
await db.query("update budget_v2.members set system_admin=false where user_id=any($1::uuid[])",[[4,6,7].map(user)]);
assert.equal(await scalar("select count(*)::int from pras_private.beneficiary_review_roles where user_id=any($1::uuid[])",[[2,5,7].map(user)]),0);

await db.exec(`insert into pras_private.central_effective values
 ('${user(2)}','${company(1)}','1','pras','${company(1)}/1/pras/finance/approve'),
 ('${user(7)}','${company(1)}','1','pras','${company(1)}/1/pras/accounting/post'),
 ('${user(5)}','${company(1)}','1','pras','${company(1)}/1/pras/bank/upload')`);
const returnPayrollSql='select public.budget_v2_pras_return_native_payroll_finance($1,$2,$3)';
await fail(runAs(8,returnPayrollSql,[payrollId,3,'Scope denied']),'42501','Independent Finance');
await runAs(2,returnPayrollSql,[payrollId,3,'Confirm allocation again']);
const financeReturnedPayroll=(await workspace(1,'returned')).find(row=>row.id===payrollId);
assert.equal(financeReturnedPayroll.request_note,'Confirm allocation again');
assert.equal((await payReview(1,financeReturnedPayroll.version)).attempt,4);
assert.equal(await payDecision(6,4,1,1,true),'approved');
assert.equal(await payDecision(4,4,2,1,true),'approved');
const fundPayroll='select public.budget_v2_pras_fund_native_payroll($1,4,$2,$3,$4) as version';
await fail(runAs(2,fundPayroll,[payrollId,account(91),user(5),day]),'42501','authorized');
await db.exec('reset role');
await db.exec(`insert into pras_private.central_effective values
 ('${user(5)}','${company(1)}','1','pras','${company(1)}/1/pras/bank/proof')`);
const processQueue="select public.budget_v2_pras_native_payroll_processing_queue($1,$2,0) as rows";
assert.deepEqual((await runAs(8,processQueue,[company(1),'fund'])).rows[0].rows,[]);
assert.deepEqual((await runAs(2,processQueue,[company(2),'fund'])).rows[0].rows,[]);

const financePayroll=(await runAs(2,processQueue,[company(1),'fund'])).rows[0].rows[0];
assert.equal(financePayroll.total_sar,'0.30');
assert.equal(financePayroll.department_totals.length,2);
assert.deepEqual(financePayroll.bank_officers.map(row=>row.id),[user(5)]);
assert.ok(financePayroll.funding_accounts.some(row=>row.id===account(91)));

assert.equal(financePayroll.department_totals.find(row=>row.department==='Operations').advisory.shortfall_sar,'0.02');
assert.equal(financePayroll.department_totals.find(row=>row.department==='Fabrication').advisory.state,'missing_budget');
assert.equal((await runAs(2,fundPayroll,[payrollId,account(91),user(5),day])).rows[0].version,1);
const stagePayroll='select public.budget_v2_pras_advance_native_payroll($1,$2,$3,$4,$5,$6,$7,$8,$9) as version';
const processPay=(actor,ver,action,reference,name=null,mime=null,bytes=null,paid=null,amount=null)=>
  runAs(actor,stagePayroll,[payrollId,ver,action,reference,name,mime,bytes,paid,amount]);
assert.equal((await processPay(5,1,'handoff','PAYROLL-REF')).rows[0].version,2);
await fail(processPay(2,2,'verify','PAYROLL-REF',null,null,null,null,'0.31'),'22023','same bank reference');
assert.equal((await processPay(2,2,'verify','PAYROLL-REF',null,null,null,null,'0.30')).rows[0].version,3);
await fail(processPay(5,3,'proof',null,'payroll.pdf','application/pdf',pdf,day,'0.30'),'22023','executive');
await db.exec('reset role');
const beforePayrollDebit=Number(await scalar('select balance_sar from pras_private.treasury_accounts where id=$1',[account(91)]));
assert.equal((await processPay(5,3,'proof','PAYROLL-EXEC','payroll.pdf','application/pdf',pdf,day,'0.30')).rows[0].version,4);
await fail(processPay(5,3,'proof','PAYROLL-EXEC','payroll.pdf','application/pdf',pdf,day,'0.30'),'P0001','changed');
await db.exec('reset role');
assert.equal(Math.round((beforePayrollDebit-Number(await scalar('select balance_sar from pras_private.treasury_accounts where id=$1',[account(91)])))*100),30);
assert.deepEqual((await db.query(`select b.department_id::text,a.amount_sar::text,a.state
  from pras_private.department_payment_budget_allocations a join pras_private.department_payment_budgets b on b.id=a.budget_id
  where a.request_id=$1 order by b.department_id`,[payrollId])).rows,
  [{department_id:'1',amount_sar:'0.10',state:'posted'},{department_id:'2',amount_sar:'0.20',state:'posted'}]);
await fail(runAs(4,'select public.budget_v2_pras_native_payroll_receipt($1)',[payrollId]),'42501','unavailable');
assert.equal((await runAs(7,'select public.budget_v2_pras_native_payroll_receipt($1) as receipt',[payrollId])).rows[0].receipt.name,'payroll.pdf');
assert.equal((await processPay(7,4,'post','PAYROLL-POSTING')).rows[0].version,5);
await db.exec('reset role');
assert.equal(await scalar('select stage from pras_private.native_payroll_processing where draft_id=$1',[payrollId]),'posted');
// Exact native payroll authority is not broader Treasury statement access.
await fail(runAs(7,'select public.budget_v2_pras_treasury_statement($1,$2,null,null,0)',[company(1),account(91)]),'42501','assigned role');
await db.exec('reset role');
assert.equal(await scalar("select count(*)::int from pras_private.beneficiary_review_roles where user_id=any($1::uuid[])",[[2,5,7].map(user)]),0);

const paidPayroll=(await workspace(1,'sent')).find(row=>row.id===payrollId);
assert.equal(paidPayroll.request_status,'paid');
assert.equal(paidPayroll.paid_sar,'0.30');
assert.equal(paidPayroll.can_view_proof,false);
await fail(runAs(2,returnPayrollSql,[payrollId,4,'Already processed']),'P0001','funded');
console.log('PASS consolidated payroll with zero legacy roles: funded, verified, paid, posted once, and no company-wide statement access');
await db.exec('reset role');
await db.exec(readFileSync(new URL('20261219009800_pras_native_predeploy_bootstrap.sql',sqlDir),'utf8'));
const stagedNative=(await runAs(1,'select public.budget_v2_pras_native_bootstrap() as workspace')).rows[0].workspace;
assert.equal(stagedNative.state,'ready');
await db.exec('reset role');
assert.equal(await scalar("select has_function_privilege('authenticated','public.budget_v2_pras_submit_payment(uuid,integer)','execute')"),true);
// The synthetic regression fixture deliberately retains active legacy cases.
await db.exec('reset role');
const archiveSql=readFileSync(new URL('20261219010000_pras_legacy_center_archive.sql',sqlDir),'utf8');
await fail(db.exec(archiveSql),'55006','open payment work');
const archiveGuardSchemas=archiveSql.slice(archiveSql.indexOf('create function pras_private.limit_center_based_pras_to_archive'));
await db.exec(archiveGuardSchemas); // Test binding on the real schema separately from the intact cutover preflight.
assert.equal(await scalar("select has_function_privilege('authenticated','public.budget_v2_pras_submit_payment(uuid,integer)','execute')"),false);
assert.equal((await workspace(1,'sent')).find(row=>row.id===payrollId).request_status,'paid');
await fail(runAs(3,saveLocal,['centers',null,JSON.stringify({name:'Retired dimension'})]),'42501','Historical PRAS');
const creatorBoot=(await runAs(1,'select public.budget_v2_pras_native_bootstrap() as workspace')).rows[0].workspace;
assert.equal(creatorBoot.state,'ready');
assert.deepEqual(creatorBoot.companies.map(c=>c.id),[company(1)]);
assert.ok(!Object.hasOwn(creatorBoot,'cost_centers'));
const afterCutoverArgs=[...args];
afterCutoverArgs[0]=draft(199);
afterCutoverArgs[12]=JSON.stringify([]);
assert.equal((await runAs(1,nativeSave,afterCutoverArgs)).rows[0].version,1);
await db.exec('reset role');
assert.equal(await scalar('select cost_center_id is null from pras_private.payment_drafts where id=$1',[afterCutoverArgs[0]]),true);
console.log('PASS cutover preflight on open legacy work and real-schema archive guards without deleting history');
await db.close();

