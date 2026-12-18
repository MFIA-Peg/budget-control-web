const assert=require('node:assert/strict');
const fs=require('node:fs');
const path=require('node:path');
const {PGlite}=require('@electric-sql/pglite');
(async()=>{
  const db=new PGlite();
  try{
    await db.exec(`
      create schema pras_private;
      create role anon; create role authenticated;
      create table pras_private.payment_drafts(id uuid primary key,native_company_id uuid,payment_method text);
      create table pras_private.payment_request_submissions(draft_id uuid,native_request boolean not null,status text);
      create table pras_private.payment_request_events(draft_id uuid);
      create table pras_private.payment_executions(draft_id uuid);
      create table pras_private.payment_documents(draft_id uuid);
      create table pras_private.bank_accounting_review(draft_id uuid,status text);
      create table pras_private.cash_batches(id uuid,status text);
      create table pras_private.cash_batch_movements(batch_id uuid);
      create table pras_private.cash_batch_documents(batch_id uuid);
      create table pras_private.cash_batch_events(batch_id uuid,status text);
      create table pras_private.cash_request_revisions(batch_id uuid);
      create table pras_private.cost_centers(id uuid);
      create function public.budget_v2_pras_submit_payment(uuid,integer) returns void language sql as $$ select $$;
      create function public.budget_v2_pras_submit_native_bank(uuid,integer) returns void language sql as $$ select $$;
      create function public.unchanged_budget_portal_rpc() returns void language sql as $$ select $$;
      insert into pras_private.payment_drafts values ('00000000-0000-4000-8000-000000000001',null,'bank_transfer');
      insert into pras_private.payment_request_submissions values ('00000000-0000-4000-8000-000000000001',false,'pending_finance');
      insert into pras_private.cash_batches values ('00000000-0000-4000-8000-000000000002','posted');
    `);
    // Exercise the archive preflight and triggers independently; the admin function
    // itself is covered by the organization and workflow fixtures.
    const sql=fs.readFileSync(path.join(__dirname,'../supabase/migrations/20261219010000_pras_legacy_center_archive.sql'),'utf8')
      .split('CREATE OR REPLACE FUNCTION public.budget_v2_pras_save_admin_record')[0];
    await assert.rejects(db.exec(sql),{code:'55006'});
    await db.exec("update pras_private.payment_request_submissions set status='paid'");
    await assert.rejects(db.exec(sql),{code:'55006'}); // Paid without accounting posting is not closed.
    await db.exec("insert into pras_private.bank_accounting_review values ('00000000-0000-4000-8000-000000000001','correction')");
    await assert.rejects(db.exec(sql),{code:'55006'});
    await db.exec("update pras_private.bank_accounting_review set status='posted'");
    await db.exec(sql);
    await assert.rejects(db.exec("insert into pras_private.payment_drafts values('00000000-0000-4000-8000-000000000003',null,'bank_transfer')"),{code:'42501'});
    await assert.rejects(db.exec('delete from pras_private.cash_batches'),{code:'42501'});
    await assert.rejects(db.exec("update pras_private.payment_request_submissions set status='returned'"),{code:'42501'});
    await db.exec(`
      insert into pras_private.payment_drafts values
        ('00000000-0000-4000-8000-000000000004','00000000-0000-4000-8000-000000000005','bank_transfer');
      insert into pras_private.payment_request_submissions values('00000000-0000-4000-8000-000000000004',true,'pending_manager');
    `);
    const acl=(await db.query(`select
      has_function_privilege('authenticated','public.budget_v2_pras_submit_payment(uuid,integer)','execute') as old_payment,
      has_function_privilege('authenticated','public.budget_v2_pras_submit_native_bank(uuid,integer)','execute') as native_payment,
      has_function_privilege('authenticated','public.unchanged_budget_portal_rpc()','execute') as other_portal`)).rows[0];
    assert.deepEqual(acl,{old_payment:false,native_payment:true,other_portal:true});
    assert.deepEqual((await db.query('select status from pras_private.payment_request_submissions order by native_request')).rows,
      [{status:'paid'},{status:'pending_manager'}]);
    console.log('PASS native cutover rejects active legacy work, preserves archived rows and leaves unrelated portal rights unchanged');
  }finally{await db.close();}
})().catch(e=>{console.error(e);process.exitCode=1;});
