import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import { PGlite } from '@electric-sql/pglite';
const db=new PGlite();
try{
 const reviewer='00000000-0000-0000-0000-000000000001',issuer='00000000-0000-0000-0000-000000000002',
  outsider='00000000-0000-0000-0000-000000000003',suspended='00000000-0000-0000-0000-000000000004';
 await db.exec(`
 create role anon; create role authenticated;
 create schema auth;create schema budget_v2;create schema workspace_auth_private;
 create function auth.uid() returns uuid language sql stable as 'select nullif(current_setting(''request.jwt.claim.sub'',true),'''')::uuid';
 create function workspace_auth_private.first_login_blocks_session() returns boolean language sql stable as $$select current_setting('app.test_lock',true)='yes'$$;
 create table budget_v2.members(user_id uuid primary key,active boolean,removed_at timestamptz,finance_admin boolean);
 create table budget_v2.pricing_members(user_id uuid primary key,active boolean,can_enter boolean,can_read boolean,can_review boolean,can_approve boolean);
 create table budget_v2.pricing_po_issuers(user_id uuid);
 create table budget_v2.pricing_item_master(item_code text,description text,active boolean);
 insert into budget_v2.members values
 ('${reviewer}',true,null,false),('${issuer}',true,null,false),('${outsider}',true,null,false),('${suspended}',false,null,false);
 insert into budget_v2.pricing_members values ('${reviewer}',true,false,false,true,false),('${suspended}',true,true,true,true,true);
 insert into budget_v2.pricing_po_issuers values('${issuer}');
 insert into budget_v2.pricing_item_master values('SECRET-ITEM-CODE','CPVC Coupling',true),('X','Red CPVC pipes',true),('Y','Hidden CPVC',false);
 insert into budget_v2.pricing_item_master select 'CODE-'||i,'Thread connector '||i,true from generate_series(1,30) i;
 `);
 await db.exec(await fs.readFile(new URL('../supabase/migrations/20261209195053_pricing_supplier_search_items.sql',import.meta.url),'utf8'));
 const find=async query=>(await db.query('select public.budget_v2_pricing_supplier_search_items($1) as items',[query])).rows[0].items;
 const as=async user=>await db.query("select set_config('request.jwt.claim.sub',$1,false)",[user]);
 await db.exec('set role anon');
 await assert.rejects(()=>find('CPVC'),{code:'42501'});
 await db.exec('reset role; set role authenticated');
 await as(outsider);await assert.rejects(()=>find('CPVC'),{code:'42501'});
 await as(suspended);await assert.rejects(()=>find('CPVC'),{code:'42501'});
 await as(reviewer);
 assert.deepEqual(await find('CPVC'),['CPVC Coupling','Red CPVC pipes']);
 assert.equal((await find('connector')).length,20);
 assert.deepEqual(await find('c'),[]);
 assert.deepEqual(await find('%%'),[]);
 await as(issuer);assert.deepEqual(await find('CPVC'),['CPVC Coupling','Red CPVC pipes']);
 await db.exec("select set_config('app.test_lock','yes',false)");
 await assert.rejects(()=>find('CPVC'),{code:'42501'});
 console.log('PASS: only active pricing or issuer roles can see bounded item names; no codes or supplier data are returned');
}finally{await db.close();}
