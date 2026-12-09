import {PGlite} from '@electric-sql/pglite';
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
const company = n => '30000000-0000-4000-8000-' + String(n).padStart(12,'0');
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
const act = (who,co,kind,id,v,d='advance',reason='Review coverage',auth={}) => setIdentity(who,auth).then(()=>
  db.query('select public.budget_v2_pras_master_review_backup_act($1,$2,$3,$4,$5,$6)',[company(co),kind,id,v,d,reason]));
const as = async(n,q,args=[])=>{await setIdentity(n);return scalar(q,args);};
const verify = async(q,args=[])=>{await db.exec('RESET ROLE');return scalar(q,args);};
await db.exec(`
  insert into budget_v2.departments values(1,'Operations');
  insert into pras_private.companies(id,code,name) values ('${company(1)}','A01','Example A'),('${company(2)}','B01','Example B');
  ${Array.from({length:7},(_,i)=>i+1).map(n=>`
    insert into auth.users values('${user(n)}','person${n}@example.invalid');
    insert into auth.sessions values('${session(n)}','${user(n)}',now()+interval '1 day');
    insert into auth.mfa_factors(user_id,status) values('${user(n)}','verified');
    insert into budget_v2.members(user_id,display_name,system_admin,finance_admin,email)
      values('${user(n)}','Person ${n}',${[3,4,6].includes(n)},${n===2},'person${n}@example.invalid');
    insert into budget_v2.pras_portal_access values('${user(n)}');
  `).join('\n')}
  insert into pras_private.beneficiary_review_roles(company_id,user_id,role_code)
    values ('${company(1)}','${user(2)}','finance'),('${company(1)}','${user(5)}','treasury');
  insert into pras_private.beneficiaries(id,company_id,name,beneficiary_type,status,created_by,submitted_at,document_expiry) values
    ('${beneficiary(1)}','${company(1)}','Example Payee','company','pending_treasury','${user(1)}',now(),current_date+10),
    ('${beneficiary(2)}','${company(2)}','Outside Payee','company','pending_treasury','${user(1)}',now(),current_date+10),
    ('${beneficiary(3)}','${company(1)}','Expired Payee','company','pending_treasury','${user(1)}',now(),current_date-1);
`);
await assert.rejects(act(5,1,'beneficiary',beneficiary(1),1),{code:'42501'});
await assert.rejects(act(2,2,'beneficiary',beneficiary(2),1),{code:'42501'});
await assert.rejects(act(2,1,'beneficiary',beneficiary(2),1),{code:'42501'});
await assert.rejects(act(2,1,'beneficiary',beneficiary(1),1,'advance','\n\t'),{code:'22023'});
await assert.rejects(act(2,1,'beneficiary',beneficiary(1),1,'advance','Test',{fresh:false}),{code:'42501'});
await assert.rejects(act(2,1,'beneficiary',beneficiary(3),1),/expired document/);
await act(2,1,'beneficiary',beneficiary(1),1);
await assert.rejects(act(2,1,'beneficiary',beneficiary(1),1),{code:'P0001'});
await assert.rejects(act(2,1,'beneficiary',beneficiary(1),2),/independent reviewer/);
await act(3,1,'beneficiary',beneficiary(1),2);
assert.equal(await verify('select status from pras_private.beneficiaries where id=$1',[beneficiary(1)]),'approved');
assert.equal(await verify('select actor_id from pras_private.beneficiary_review_events where beneficiary_id=$1 order by id desc limit 1',[beneficiary(1)]),user(3));
const history=await as(2,'select public.budget_v2_pras_master_review_backup_history($1,$2,$3)',[company(1),'beneficiary',beneficiary(1)]);
assert.deepEqual(history.map(h=>[h.actor,h.prior_role]),[['Person 3','finance'],['Person 2','treasury']]);

await db.exec('RESET ROLE');
await db.exec(`
  insert into pras_private.beneficiary_bank_accounts(id,beneficiary_id,bank_name,holder_name,country,currency,account_kind,last_four,secret_id,status,created_by,treasury_by,finance_by,replaces_id) values
   ('${account(1)}','${beneficiary(1)}','Sample Bank','Sample Payee','SA','SAR','iban','9991',gen_random_uuid(),'pending_treasury','${user(1)}',null,null,null),
   ('${account(2)}','${beneficiary(1)}','Sample Bank','Sample Payee','SA','SAR','iban','9992',gen_random_uuid(),'approved','${user(1)}','${user(5)}','${user(2)}',null),
   ('${account(3)}','${beneficiary(1)}','Sample Bank','Sample Payee','SA','SAR','iban','9993',gen_random_uuid(),'pending_finance','${user(1)}','${user(5)}',null,'${account(2)}');
`);
const records=await as(2,'select public.budget_v2_pras_master_review_backup_queue($1,$2,0)',[company(1),'bank']);
assert.equal(records.find(r=>r.id===account(1)).may_advance,false);
assert.equal(records.find(r=>r.id===account(3)).masked_account,'•••• 9993');
assert.ok(records.every(r=>!('secret_id' in r)&&!('holder_name' in r)&&!('identifier' in r)));
await assert.rejects(act(3,1,'bank',account(1),1),/protected bank-identifier check/);
await assert.rejects(as(3,'select public.budget_v2_pras_bank_reveal($1,1)',[account(1)]),{code:'42501'});
await act(3,1,'bank',account(1),1,'return');
assert.equal(await verify('select status from pras_private.beneficiary_bank_accounts where id=$1',[account(1)]),'returned');
await act(2,1,'bank',account(3),1);
await assert.rejects(act(2,1,'bank',account(3),2),/independent reviewer/);
await act(4,1,'bank',account(3),2);
assert.equal(await verify('select status from pras_private.beneficiary_bank_accounts where id=$1',[account(3)]),'approved');
assert.equal(await verify('select status from pras_private.beneficiary_bank_accounts where id=$1',[account(2)]),'superseded');
assert.equal(await verify('select count(*)::int from pras_private.master_review_backup_log'),5);
assert.equal(await verify('select count(*)::int from pras_private.master_review_backup_log where active'),0);
await assert.rejects(as(2,'select count(*) from pras_private.master_review_backup_log'),{code:'42501'});
console.log('PASS PRAS ancillary: beneficiary and bank backup role scope, fresh MFA, stale/expired/conflict rollback, masked destination, native reveal unchanged, exact independent approvals and audit');
await db.close();
