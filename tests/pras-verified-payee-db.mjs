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

const payeeId = beneficiary(95);
const proof = {proof_name:'synthetic-statement.pdf',proof_mime:'application/pdf',
  proof_base64:Buffer.from('%PDF-1.4\\nsynthetic ownership proof\\n%%EOF').toString('base64')};
const sa = {bank:'Test Bank',holder:'Sample Payee',country:'SA',currency:'SAR',bic:'TESTSARI',
  kind:'iban',number:'SA0380000000608010167519',account_number:'123456789'};
const us = {bank:'Alternative Bank',holder:'Sample Payee',country:'US',currency:'USD',bic:'TESTUS33',
  kind:'account',number:'000001234'};
const save = (actor,id,version,scope,banks,name='Sample Payee',contact={email:'payee@example.invalid'},expiry=null) => runAs(actor,
  'select public.budget_v2_pras_save_verified_payee($1,$2,$3,$4,$5,$6,$7,$8)',
  [id,version,scope,name,'company',expiry,contact,JSON.stringify(banks)]);
const remove = (actor,id,version,scope) => runAs(actor,
  'select public.budget_v2_pras_remove_verified_payee($1,$2,$3)',[id,scope,version]);
const registry = async (actor,scope,query='') => {
  await setIdentity(actor);
  return scalar('select public.budget_v2_pras_payee_registry($1,$2,0)',[scope,query]);
};
await db.exec('reset role');
await db.query("delete from pras_private.beneficiary_review_roles where company_id=$1 and user_id=$2",[company(2),user(5)]);

await db.exec(readFileSync(new URL('20261214174000_pras_specific_bank_account_errors.sql',sqlDir),'utf8'));
await db.exec(readFileSync(new URL('20261214181000_pras_swift_optional_with_iban.sql',sqlDir),'utf8'));
const gb = {...sa,country:'GB',currency:'GBP',bic:'',number:'GB82WEST12345698765432'};
const withoutSwift = beneficiary(96);
await save(1,withoutSwift,null,company(1),[{...gb,...proof}],'IBAN Without SWIFT');
assert.equal((await registry(1,company(1),'IBAN Without SWIFT'))[0].status,'approved');
await setIdentity(5);
const [gbDetails] = await scalar('select public.budget_v2_pras_verified_payee_details($1,$2)',[withoutSwift,company(1)]);
assert.equal(gbDetails.bic,null);
const rejectedBanks = [
  [{...gb,number:'GB82WEST12345698765430'},'Enter a valid IBAN'],
  [{...sa,kind:'account',number:'123456789'},'Enter the Saudi IBAN'],
  [{...sa,number:'SA0380000000608010167510'},'Enter a valid IBAN'],
  [{...sa,bic:'TESTUS33'},'does not match the selected bank country'],
  [{...us,bic:''},'Enter the SWIFT/BIC code when using an account number without an IBAN'],
  [{...us,intermediary:'Intermediate Test Bank'},'Enter both the intermediary bank name and its SWIFT/BIC code'],
  [{...us,currency:'US'},'Choose a currency'],
];
for (const [bank,message] of rejectedBanks) {
  await fail(save(1,payeeId,null,company(1),[{...bank,...proof}]),'22023',message);
}
console.log('PASS invalid bank details identify the specific field');
await fail(save(1,payeeId,null,company(1),[]),'22023','Attach proof');
await fail(save(1,payeeId,null,company(1),[sa]),'22023','Attach an account ownership proof');
await fail(save(1,payeeId,null,company(1),[{...sa,...proof},{...us,...proof,proof_base64:'dGVzdA=='}]),'22023','Proof content');
assert.deepEqual(await registry(1,company(1),'Sample Payee'),[]);
await assert.rejects(save(1,payeeId,null,company(1),[{...sa,...proof}],'Sample Payee',{phone:'ABC'}),e=>e.code==='22023'&&e.detail==='phone');
await assert.rejects(save(1,payeeId,null,company(1),[{...sa,...proof}],'Sample Payee',{email:'without.domain'},null),e=>e.code==='22023'&&e.detail==='email');
await assert.rejects(save(1,payeeId,null,company(1),[{...sa,...proof}],'Sample Payee',{},'2000-01-01'),e=>e.code==='22023'&&e.detail==='expiry');
await save(1,payeeId,null,company(1),[{...sa,...proof},{...us,...proof}],'Sample Payee',
  {email:'payee@example.invalid',phone:'+٩٦٦ ٥٠١٢٣٤٥٦٧',alternate:'۰۵۰‑۱۲۳‑۴۵۶۷'});
await save(1,payeeId,null,company(1),[{...sa,...proof},{...us,...proof}]);
await db.exec('reset role');
await db.exec(readFileSync(new URL('20261214183500_pras_approved_beneficiary_account_currencies.sql',sqlDir),'utf8'));
await setIdentity(1);
const currencyOptions = 'select public.budget_v2_pras_draft_payment_options($1,$2,$3)';
const wrongCurrency = await scalar(currencyOptions,[company(1),payeeId,'JOD']);
assert.equal(wrongCurrency.eligible,true);
assert.deepEqual(wrongCurrency.accounts,[]);
assert.deepEqual(wrongCurrency.account_currencies,['SAR','USD']);
const rightCurrency = await scalar(currencyOptions,[company(1),payeeId,'USD']);
assert.equal(rightCurrency.accounts.length,1);
assert.deepEqual((await scalar(currencyOptions,[company(2),payeeId,'USD'])).account_currencies,[]);
console.log('PASS approved account currencies without changing account eligibility or leaking across companies');
const [payee] = await registry(5,company(1),'Sample Payee');
assert.equal(payee.status,'approved');
assert.equal(payee.bank_access,true);
assert.equal(payee.contact.email,'payee@example.invalid');
assert.equal(payee.contact.phone,'+966 501234567');
assert.equal(payee.contact.alternate,'050-123-4567');
assert.equal(payee.accounts.length,2);
assert.ok(payee.accounts.every(item=>!('identifier' in item)));
assert.equal((await registry(1,company(1),'Sample Payee'))[0].bank_access,false);
await setIdentity(1);
assert.equal((await scalar("select public.budget_v2_pras_beneficiaries($1,'Sample Payee',0,true)",[company(1)]))[0].status,'approved');
await fail(runAs(1,'select public.budget_v2_pras_verified_payee_details($1,$2)',[payeeId,company(1)]),'42501','bank officer');
await fail(registry(5,company(2)),'42501','Beneficiary access');
await fail(save(5,beneficiary(98),null,company(2),[{...us,...proof}]),'42501','Beneficiary access');
await setIdentity(5,{aal:'aal1'});
await fail(db.query('select public.budget_v2_pras_verified_payee_details($1,$2)',[payeeId,company(1)]),'42501','Beneficiary access');
assert.equal((await scalar('select public.budget_v2_pras_touch_session()')).state,'mfa_required');
await setIdentity(5,{fresh:false});
const details = await scalar('select public.budget_v2_pras_verified_payee_details($1,$2)',[payeeId,company(1)]);
const main = details.find(bank=>bank.bank===sa.bank);
assert.equal(main.identifier,sa.number);
assert.equal(main.account_number,sa.account_number);
assert.equal(main.bic,sa.bic);
const stored = await scalar('select public.budget_v2_pras_verified_payee_proof($1,$2)',[main.id,company(1)]);
assert.equal(Buffer.from(stored.base64,'base64').toString(),Buffer.from(proof.proof_base64,'base64').toString());
await save(5,payeeId,1,company(1),[{...sa,...proof,bank:'Updated bank',replaces_id:main.id}],'Updated Payee');
assert.equal((await registry(5,company(1),'Updated Payee'))[0].accounts.length,2);
await fail(remove(5,beneficiary(1),1,company(1)),'22023','linked to a payment');
await db.exec('reset role');
await db.query(`insert into pras_private.payment_drafts(id,cost_center_id,created_by,purpose,currency,amount,due_date,beneficiary_id,payment_method)
  values($1,$2,$3,'Test payment','SAR',100,current_date,$4,'cash')`,[draft(9),center(1),user(1),payeeId]);
await fail(remove(5,payeeId,2,company(1)),'22023','linked to a payment');
const newId = beneficiary(97);
await save(5,newId,null,company(1),[{...us,...proof}],'Bank Created Payee');
await remove(5,newId,1,company(1));
assert.deepEqual(await registry(5,company(1),'Bank Created Payee'),[]);
await db.exec('reset role');
assert.equal(await scalar('select status from pras_private.beneficiaries where id=$1',[newId]),'removed');
await fail(db.query(`insert into pras_private.payment_drafts(id,cost_center_id,created_by,purpose,currency,amount,due_date,beneficiary_id,payment_method)
  values($1,$2,$3,'Test payment','SAR',100,current_date,$4,'cash')`,[draft(10),center(1),user(1),newId]),'22023','has been removed');
console.log('PASS: proof validation and rollback, direct activation, alternative details, requester masking, cross-company protection, bank officer create/edit/delete, linked payment blocks deletion');

await setIdentity(3);
await fail(db.query("select public.budget_v2_pras_beneficiary_review_queue($1,0)",[company(1)]),'42501','permission denied');
await fail(db.query("select public.budget_v2_pras_queue_beneficiary($1,1)",[beneficiary(1)]),'42501','permission denied');
await db.exec('reset role');
await db.query("insert into pras_private.beneficiaries(id,company_id,name,beneficiary_type,status,created_by) values($1,$2,'Legacy pending test','company','pending_treasury',$3)",[beneficiary(99),company(1),user(1)]);
await setIdentity(1);
assert.deepEqual(await scalar("select public.budget_v2_pras_beneficiaries($1,'Legacy pending test',0,true)",[company(1)]),[]);
assert.equal((await registry(5,company(1),'Legacy pending test')).length,1);
console.log('PASS legacy beneficiary approval and queue are unavailable; pending beneficiaries must attach proof before appearing in payment search');
await setIdentity(5,{fresh:false});
await db.query('select public.budget_v2_pras_close_session()');
assert.equal((await scalar('select public.budget_v2_pras_touch_session()')).state,'expired');
await fail(db.query('select public.budget_v2_pras_verified_payee_details($1,$2)',[payeeId,company(1)]),'42501','Beneficiary access');
console.log('PASS login-only MFA accepts an active TOTP session and rejects password-only and closed sessions');
await db.close();
