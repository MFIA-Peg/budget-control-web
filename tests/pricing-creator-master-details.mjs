import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import { PGlite } from '@electric-sql/pglite';
const db=new PGlite();
try{
 const actor='00000000-0000-0000-0000-000000000001';
 await db.exec(`
 create role anon; create role authenticated;
 create schema auth; create schema budget_v2;
 create function auth.uid() returns uuid language sql stable as 'select nullif(current_setting(''request.jwt.claim.sub'',true),'''')::uuid';
 select set_config('request.jwt.claim.sub','${actor}',false);
 create table budget_v2.pricing_item_groups(id bigint primary key,name text,parent_group_id bigint,active boolean);
 create table budget_v2.pricing_item_master(item_code text primary key,description text,unit text,active boolean default true,main_group_id bigint,sub_group_id bigint,created_by uuid);
 create table budget_v2.pricing_suppliers(name text primary key,phone text,email text,is_active boolean default true,created_by uuid);
 create table budget_v2.orders(id bigint,order_number text,primary_department_id bigint);
 create table budget_v2.order_departments(order_id bigint,department_id bigint);
 create function budget_v2.can_access_pricing_department(bigint,text) returns boolean language sql as 'select false';
 create function public.budget_v2_pricing_master_data() returns jsonb language sql as $$select '{"orders":[]}'::jsonb$$;
 create function budget_v2.pricing_catalog_identity(p_value text) returns text language sql immutable 
 as $$select nullif(lower(btrim(regexp_replace(coalesce(p_value,''),'[[:space:]]+',' ','g'))),'')$$;
 insert into budget_v2.pricing_item_groups values(1,'Primary',null,true),(2,'Sub',1,true),(3,'Inactive',null,false),(4,'Other',null,true);
 insert into budget_v2.pricing_item_master(item_code,description,unit) values('ABC','Existing item','PCS');
 insert into budget_v2.pricing_suppliers(name,phone,email) values('Existing supplier','original','original@example.test');
 `);
 const migration=await fs.readFile(new URL('../supabase/migrations/20261209192649_pricing_creator_master_details.sql',import.meta.url),'utf8');
 await db.exec(migration);
 const reconcile=(items=[],suppliers=[])=>db.query('select budget_v2.pricing_reconcile_shared_masters($1::jsonb)',[JSON.stringify({items,suppliers})]);
 await reconcile([{item_code:'NEW-1',description:'New item',unit:'box',confirm_master_new:true,master_details:{main_group_id:'1',sub_group_id:'2'}}],
  [{name:'New supplier',confirm_master_new:true,master_details:{phone:'555 123 456',email:'sales@example.test'}}]);
 assert.deepEqual((await db.query("select item_code,unit,main_group_id,sub_group_id from budget_v2.pricing_item_master where item_code='NEW-1'")).rows,
  [{item_code:'NEW-1',unit:'box',main_group_id:1,sub_group_id:2}]);
 assert.deepEqual((await db.query("select phone,email from budget_v2.pricing_suppliers where name='New supplier'")).rows,
  [{phone:'555 123 456',email:'sales@example.test'}]);
 await reconcile([{item_code:'ABC',description:'Existing item',unit:'other',confirm_master_new:true,master_details:{main_group_id:4}}],
  [{name:'existing SUPPLIER',confirm_master_new:true,master_details:{phone:'overwrite',email:'new@example.test'}}]);
 assert.equal((await db.query("select unit from budget_v2.pricing_item_master where item_code='ABC'")).rows[0].unit,'PCS');
 assert.equal((await db.query("select phone from budget_v2.pricing_suppliers where name='Existing supplier'")).rows[0].phone,'original');
 await assert.rejects(()=>reconcile([{item_code:'abc',description:'Another name',unit:'unit',confirm_master_new:true}],[]),/conflict/);
 await assert.rejects(()=>reconcile([{item_code:'ROLLBACK',description:'Rollback item',unit:'box',confirm_master_new:true}],
  [{name:'Broken email supplier',confirm_master_new:true,master_details:{email:'bad'}}]),/valid email/);
 assert.equal((await db.query("select count(*)::int as n from budget_v2.pricing_item_master where item_code='ROLLBACK'")).rows[0].n,0);
 await assert.rejects(()=>reconcile([{item_code:'MISMATCH',description:'Wrong group',unit:'box',confirm_master_new:true,master_details:{main_group_id:'4',sub_group_id:'2'}}]),/valid active sub-group/);
 assert.deepEqual((await db.query("select public.budget_v2_pricing_tender_catalog()->'item_groups' as groups")).rows[0].groups.map(g=>g.id).sort(),[1,2,4]);
 assert.equal((await db.query("select has_function_privilege('anon','budget_v2.pricing_reconcile_shared_masters(jsonb)','execute') as ok")).rows[0].ok,false);
 console.log('PASS: new item groups and supplier contact details persist in the same transaction; duplicate conflicts, invalid fields and rollback are enforced');
}finally{await db.close();}
