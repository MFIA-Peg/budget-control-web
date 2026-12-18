const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const {PGlite} = require('@electric-sql/pglite');
const uuid = n => '00000000-0000-0000-0000-'+String(n).padStart(12,'0');
const [peg,other,bank,finance,admin,operator] = [1,2,3,4,5,6].map(uuid);
(async()=>{
  const db = await PGlite.create();
  try {
    await db.exec(`
      set check_function_bodies=off;
      create role anon; create role authenticated;
      create schema auth; create schema pras_private;
      create function auth.uid() returns uuid language sql stable as \$\$select nullif(current_setting('test.actor',true),'')::uuid\$\$;
      create table pras_private.companies(id uuid primary key,code text not null,executive_approval_enabled boolean not null default false);
      create table pras_private.payment_approval_policy_events(
        company_id uuid references pras_private.companies(id),executive_approval_enabled boolean,actor_id uuid);
      create table pras_private.payment_drafts(id uuid primary key,payment_method text,third_party_original_id uuid,created_by uuid,version integer not null default 1);
      create table pras_private.payment_request_submissions(
        draft_id uuid primary key,company_id uuid,status text,treasury_account_id uuid,manager_id uuid,
        executive_approval_required boolean not null default false,bank_confirmed_at timestamptz);
      create table pras_private.payment_executions(draft_id uuid primary key,recorded_by uuid,payment_reference text);
      create function pras_private.require_admin() returns void language plpgsql as \$\$
      begin if auth.uid() is distinct from '${admin}'::uuid then raise exception 'Admin only' using errcode='42501'; end if; end;\$\$;
      create function pras_private.recent_review_totp() returns boolean language sql as \$\$select true\$\$;
      create function pras_private.treasury_require_role(uuid,text,boolean) returns void language plpgsql as \$\$
      begin if auth.uid() is distinct from '${operator}'::uuid then raise exception 'Operator only' using errcode='42501'; end if; end;\$\$;
      create function pras_private.functional_draft_allowed(uuid,text,text) returns boolean language sql as \$\$select true\$\$;
      create function pras_private.payment_execution_actor(uuid,uuid,pras_private.payment_request_submissions) returns boolean
        language sql as \$\$select $1 is distinct from $2\$\$;
      create function pras_private.record_payment_amount(uuid,uuid,integer,date,text,text,text,text,numeric,numeric,boolean)
        returns void language plpgsql as \$\$begin
          if $7 is distinct from 'application/pdf' then raise exception 'Invalid proof'; end if;
          if exists(select from pras_private.payment_executions where draft_id=$2 and payment_reference=$5) then return; end if;
          insert into pras_private.payment_executions values($2,auth.uid(),$5);
          update pras_private.payment_request_submissions set status='paid' where draft_id=$2;
          update pras_private.payment_drafts set version=version+1 where id=$2;
        end;\$\$;
      insert into pras_private.companies values ('${peg}','PEG',true),('${other}','OTHER',true);
      select set_config('test.actor','${admin}',false);
    `);
    await db.exec(fs.readFileSync(path.join(__dirname,'../supabase/migrations/20261218231000_pras_peg_external_executive.sql'),'utf8'));
    const get = async sql => (await db.query(sql)).rows;
    const mode = async (co) => (await get(`select public.budget_v2_pras_payment_approval_mode('${co}') value`))[0].value;
    assert.equal(await mode(peg),'executive');
    await assert.rejects(db.exec(`select public.budget_v2_pras_set_payment_approval_mode('${other}','external_one','executive')`),{code:'22023'});
    await assert.rejects(db.exec(`select public.budget_v2_pras_set_payment_approval_mode('${peg}','external_one','finance')`),{code:'P0001'});
    await db.exec(`select public.budget_v2_pras_set_payment_approval_mode('${peg}','external_one','executive')`);
    assert.equal(await mode(peg),'external_one');
    assert.equal(await mode(other),'executive');
    await assert.rejects(db.exec(`select public.budget_v2_pras_set_payment_approval_policy('${peg}',true,false)`),{code:'P0001'});
    await db.exec(`
      create trigger fixture_funding before update on pras_private.payment_request_submissions
        for each row execute function pras_private.require_payment_funding();
      insert into pras_private.payment_drafts values
        ('${uuid(11)}','bank_transfer',null,'${finance}',1),
        ('${uuid(12)}','bank_transfer','${uuid(90)}','${finance}',1),
        ('${uuid(13)}','cash',null,'${finance}',1),
        ('${uuid(14)}','bank_transfer',null,'${finance}',1);
      insert into pras_private.payment_request_submissions (draft_id,company_id,status,treasury_account_id,executive_approval_required)
      values ('${uuid(11)}','${peg}','pending_finance','${bank}',false),
        ('${uuid(12)}','${peg}','pending_finance','${bank}',false),
        ('${uuid(13)}','${peg}','pending_finance','${bank}',false),
        ('${uuid(14)}','${other}','pending_finance','${bank}',false);
      update pras_private.payment_request_submissions set status='pending_treasury';
    `);
    assert.deepEqual((await get(`select single_external_bank_executive,executive_approval_required
      from pras_private.payment_request_submissions order by draft_id`)).map(x=>Object.values(x)),
      [[true,false],[false,true],[false,false],[false,true]]);
    await db.exec(`update pras_private.payment_request_submissions set status='approved' where draft_id='${uuid(11)}'`);
    const record = (ref,mime='application/pdf') => db.exec(`select public.budget_v2_pras_record_external_executive_payment(
      '${peg}','${uuid(11)}',1,current_date,'TX1','proof.pdf','${mime}','body','${ref}')`);
    await assert.rejects(record('APPROVAL-1'),{code:'42501'});
    await db.exec(`select set_config('test.actor','${operator}',false)`);
    await assert.rejects(record('APPROVAL-1'),/complete Finance bank verification/);
    await db.exec(`update pras_private.payment_request_submissions set bank_confirmed_at=now() where draft_id='${uuid(11)}'`);
    await assert.rejects(db.exec(`select pras_private.record_payment_amount(
      '${peg}','${uuid(11)}',1,current_date,'TX1','proof.pdf','application/pdf','body',null,null,false)`),
      /single final executive approval/);
    await assert.rejects(record('   '),/approval reference/);
    await assert.rejects(record('APPROVAL-1','invalid'),/Invalid proof/);
    assert.equal((await get('select * from pras_private.payment_external_executive_evidence')).length,0);
    await record('APPROVAL-1');
    await record('APPROVAL-1');
    await assert.rejects(record('APPROVAL-2'),/Refresh the request/);
    assert.deepEqual(await get('select bank_approval_reference,recorded_by from pras_private.payment_external_executive_evidence'),
      [{bank_approval_reference:'APPROVAL-1',recorded_by:operator}]);
    assert.equal((await get('select * from pras_private.payment_executions')).length,1);
    console.log('PASS isolated PostgreSQL policy, snapshot, separation, evidence requirement, rollback and retry');
  } finally {await db.close();}
})().catch(e=>{console.error(e);process.exitCode=1;});
