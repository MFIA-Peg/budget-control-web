import assert from 'node:assert/strict';
import fs from 'node:fs';
import {PGlite} from '@electric-sql/pglite';
const db=new PGlite();
const issuer='11111111-1111-1111-1111-111111111111',finance='22222222-2222-2222-2222-222222222222',
 otherIssuer='33333333-3333-3333-3333-333333333333',creator='44444444-4444-4444-4444-444444444444';
await db.exec(`
create role anon;create role authenticated;create schema auth;create schema budget_v2;create schema workspace_auth_private;
create function auth.uid() returns uuid language sql stable as $$select nullif(current_setting('test.actor',true),'')::uuid$$;
create function workspace_auth_private.first_login_blocks_session() returns boolean language sql stable as $$select current_setting('test.login',true)='pending'$$;
create table budget_v2.members(user_id uuid,active boolean,removed_at timestamptz);
create table budget_v2.pricing_po_issuers(user_id uuid,department_id bigint);
create table budget_v2.pricing_comparisons(id bigint,comparison_no text,project_id bigint,department_id bigint,
 customer_id bigint,target_order_id bigint,is_preliminary boolean,created_by uuid,title text,status text,comparison_date date,notes text);
create table budget_v2.pricing_items(id bigint,comparison_id bigint,line_no int,item_code text,description text,quantity numeric,unit text);
create table budget_v2.pricing_comparison_suppliers(id bigint,comparison_id bigint,supplier_name_snapshot text,sort_order int,
 payment_terms text,supply_terms text,delivery_notes text,quote_discount_sar numeric,quote_discount_mode text,quote_attachment_path text);
create table budget_v2.pricing_offers(id bigint,comparison_id bigint,item_id bigint,comparison_supplier_id bigint,
 alternative_key uuid,alternative_description text,price_note text,net_unit_price_sar numeric);
create table budget_v2.pricing_awards(comparison_id bigint,item_id bigint,offer_id bigint);
create table budget_v2.pricing_line_routes(item_id bigint,comparison_id bigint,stage text,position_version int,
 recipient_id uuid,finance_actor uuid,selected_offer_id bigint,po_reference text);
create table budget_v2.pricing_line_route_events(id bigint,item_id bigint,from_stage text,to_stage text,action text,actor_id uuid,event_data jsonb);
create table budget_v2.projects(id bigint,name text);create table budget_v2.customers(id bigint,name text);
create table budget_v2.departments(id bigint,name text);create table budget_v2.orders(id bigint,order_number text,code text);
create function budget_v2.pricing_line_role(p uuid,stage text,bigint,bigint,uuid) returns boolean language sql stable
 as $$select stage='issue' and p in ('${issuer}'::uuid,'${otherIssuer}'::uuid)$$;
create function budget_v2.pricing_line_can_act(p uuid,bigint,stage text,bigint,bigint,uuid,uuid) returns boolean language sql stable
 as $$select stage='issue' and p='${issuer}'::uuid$$;
create function budget_v2.pricing_finance_may_act_in_role(p uuid) returns boolean language sql stable
 as $$select p='${finance}'::uuid$$;
create function budget_v2.pricing_finance_role_owner_eligible(c budget_v2.pricing_comparisons,r budget_v2.pricing_line_routes,stage text,owner_id uuid,p uuid)
 returns boolean language sql stable as $$select owner_id='${issuer}'::uuid and stage='issue' and p='${finance}'::uuid$$;
create function budget_v2.pricing_quote_values(comp bigint) returns table(offer_id bigint,base_total numeric,quote_discount numeric,mode text,issued_total numeric,issued_discount numeric)
 language sql stable as $$select o.id,o.net_unit_price_sar*i.quantity,1::numeric,'proportional',
 o.net_unit_price_sar*i.quantity-1,1::numeric from budget_v2.pricing_offers o join budget_v2.pricing_items i on i.id=o.item_id where o.comparison_id=comp$$;
insert into budget_v2.members values ('${issuer}',true,null),('${otherIssuer}',true,null),('${finance}',true,null),('${creator}',true,null);
insert into budget_v2.pricing_po_issuers values ('${issuer}',1),('${otherIssuer}',1);
insert into budget_v2.pricing_comparisons values (1,'CMP-1',1,1,1,1,false,'${creator}','Demo','line_workflow','2026-01-01','Comparison notes');
insert into budget_v2.pricing_items values (10,1,1,'I-1','Original',2,'EA'),(11,1,2,'I-2','Not approved',1,'EA'),(12,1,3,'I-3','Already issued',1,'EA');
insert into budget_v2.pricing_comparison_suppliers values (1,1,'Winner',1,'Net 30','Ex works','Two days',1,'proportional','do-not-expose.pdf'),
 (2,1,'Runner-up',2,'Net 15','Free shipping',null,0,'proportional',null);
insert into budget_v2.pricing_offers values (1,1,10,1,null,'Approved substitute','Lead time note',10),
 (2,1,10,2,null,null,null,15),(3,1,11,2,null,null,null,5),(4,1,12,2,null,null,null,40);
insert into budget_v2.pricing_awards values (1,10,1),(1,12,4);
insert into budget_v2.pricing_line_routes values (10,1,'issue',3,'${issuer}','${finance}',1,null),
 (11,1,'purchasing',2,'${issuer}','${finance}',null,null),(12,1,'completed',4,null,'${finance}',4,'PO-123');
insert into budget_v2.pricing_line_route_events values (1,12,'issue','completed','issue','${finance}',
 '{"po_reference":"PO-123","role_mode":{"role_owner_id":"${issuer}"}}');
insert into budget_v2.projects values(1,'Project');insert into budget_v2.customers values(1,'Customer');
insert into budget_v2.departments values(1,'Department');insert into budget_v2.orders values(1,'REQ-1','R-1');
`);
await db.exec(fs.readFileSync(new URL('../supabase/migrations/20261209191002_issuer_full_comparison_print.sql',import.meta.url),'utf8'));
const call=async (item=10,version=3,owner=null)=>(await db.query(
 'select public.budget_v2_pricing_issuer_full_print($1,$2,$3) v',[item,version,owner])).rows[0].v;
const actor=user=>db.query("select set_config('test.actor',$1,false)",[user]);
await db.exec('set role authenticated');
await actor(issuer);
const result=await call();
assert.deepEqual(result.report.items.map(i=>i.line_no),[1,2,3]);
assert.deepEqual(result.report.suppliers.map(s=>s.name),['Winner','Runner-up']);
assert.deepEqual(result.summary.map(s=>[s.line_no,s.stage,s.total_sar,s.po_reference]),[[1,'issue',19,null],[3,'completed',39,'PO-123']]);
assert.equal(result.report.project_context.client_request,'REQ-1');
assert(!JSON.stringify(result).includes('do-not-expose.pdf'));
assert.equal((await call(12,4)).report.id,1);
await assert.rejects(()=>call(10,2),{code:'42501'});
await assert.rejects(()=>call(11,2),{code:'42501'});
await actor(otherIssuer);
await assert.rejects(call,{code:'42501'});
await assert.rejects(()=>call(12,4),{code:'42501'});
await actor(finance);
await assert.rejects(call,{code:'42501'});
await assert.rejects(()=>call(10,3,otherIssuer),{code:'42501'});
assert.equal((await call(10,3,issuer)).report.id,1);
assert.equal((await call(12,4,issuer)).report.id,1);
await db.exec("select set_config('test.login','pending',false)");
await assert.rejects(()=>call(10,3,issuer),{code:'42501'});
await db.exec(`select set_config('test.login','done',false); reset role; update budget_v2.members set active=false where user_id='${issuer}'; set role authenticated;`);
await assert.rejects(()=>call(10,3,issuer),{code:'42501'});
await db.exec('set role anon');
await assert.rejects(()=>call(10,3,issuer),{code:'42501'});
await db.close();
console.log('PASS: complete comparison print is scoped to current/recent issuer, exact stage/version and explicit Finance proxy; summary excludes unapproved lines.');
