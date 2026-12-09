import assert from 'node:assert/strict';
import fs from 'node:fs';
import { PGlite } from '@electric-sql/pglite';
const db = new PGlite();
const actors = {
  admin:'11111111-1111-1111-1111-111111111111',
  finance:'22222222-2222-2222-2222-222222222222',
  assigned:'33333333-3333-3333-3333-333333333333',
  creator:'44444444-4444-4444-4444-444444444444',
  outsider:'55555555-5555-5555-5555-555555555555'
};
const {admin,finance,assigned,creator,outsider}=actors;
// Build the dependencies used by the migration. Normal membership predicates are
// plain fixtures here; this is not a whole-portal deployment test.
await db.exec(`
 create role anon; create role authenticated;
 create schema budget_v2; create schema auth; create schema workspace_auth_private;
 create function workspace_auth_private.first_login_blocks_session() returns boolean language sql stable
 as $$select coalesce(current_setting('test.first_login',true),'')='pending'$$;
 create function auth.uid() returns uuid language sql stable as
 $$select nullif(current_setting('request.jwt.claim.sub',true),'')::uuid$$;
 create table budget_v2.members(user_id uuid primary key,active boolean,finance_admin boolean,system_admin boolean,display_name text,username text,removed_at timestamptz);
 create table budget_v2.pricing_members(user_id uuid primary key,active boolean,can_read boolean);
 create table budget_v2.member_department_access(user_id uuid,department_id bigint,can_view boolean);
 create table budget_v2.pricing_comparisons(id bigint primary key,comparison_no text,status text,target_order_id bigint,project_id bigint,department_id bigint,is_preliminary boolean,created_by uuid);
 create table budget_v2.pricing_items(id bigint primary key,line_no integer,comparison_id bigint,quantity numeric default 1);
 create table budget_v2.pricing_comparison_suppliers(id bigint,comparison_id bigint,quote_discount_mode text,quote_discount_sar numeric);
 create table budget_v2.pricing_offers(id bigint,item_id bigint,comparison_id bigint,comparison_supplier_id bigint,alternative_key uuid,alternative_description text,quote_basis_qty numeric,net_unit_price_sar numeric);
 create table budget_v2.pricing_quote_discount_issuance(offer_id bigint,discount_sar numeric,net_total_sar numeric);
 create table budget_v2.pricing_line_routes(item_id bigint primary key,comparison_id bigint,stage text,position_version integer,recipient_id uuid,finance_actor uuid,updated_at timestamptz,selected_offer_id bigint);
 create table budget_v2.pricing_line_route_events(id bigint generated always as identity,item_id bigint,actor_id uuid,from_stage text,action text);
 create function budget_v2.pricing_workflow_supervisor(uuid) returns boolean language sql stable as $$select false$$;
 create function budget_v2.pricing_line_role(uuid,text,bigint,bigint,uuid) returns boolean language sql stable as $$select \$1='${assigned}'::uuid$$;
 create function budget_v2.pricing_finance_overlap_granted(uuid) returns boolean language sql stable as $$select false$$;
 create function budget_v2.project_manager_assigned_order(uuid,bigint,bigint) returns boolean language sql stable as $$select \$1='${assigned}'::uuid$$;
 insert into budget_v2.members values ('${admin}',true,false,true,'Admin','admin'),('${finance}',true,true,false,'Finance','finance'),
 ('${assigned}',true,false,false,'Assignee','assigned'),('${creator}',true,false,false,'Creator','creator'),('${outsider}',true,false,false,'Outsider','outsider');
 insert into budget_v2.pricing_members values ('${finance}',true,true);
 insert into budget_v2.member_department_access values ('${finance}',10,true);
 insert into budget_v2.pricing_comparisons values
 (1,'PR-001','line_workflow',10,1,10,false,'${creator}'),(2,'PR-002','line_workflow',11,2,11,false,'${creator}'),
 (3,'PR-003','line_workflow',null,3,10,true,'${creator}');
 insert into budget_v2.pricing_items values (10,1,1),(11,1,2),(12,2,1),(13,3,1),(14,1,3),(15,4,1),(16,5,1),(17,6,1),(18,7,1);
 insert into budget_v2.pricing_line_routes(item_id,comparison_id,stage,position_version,recipient_id,finance_actor,updated_at) values
 (10,1,'project',1,'${assigned}',null,now()),(11,2,'purchasing',1,'${assigned}',null,now()),
 (12,1,'issue',2,'${assigned}','${admin}',now()),(13,1,'finance',2,'${assigned}',null,now()),
 (14,3,'project',1,'${assigned}',null,now()),(15,1,'completed',2,'${assigned}',null,now()),
 (16,1,'purchasing',1,'${assigned}',null,now()),(17,1,'issue',1,'${assigned}',null,now()),(18,1,'issue',1,'${assigned}',null,now());
 insert into budget_v2.pricing_comparison_suppliers values(1,1,'full_quote_only',10);
 insert into budget_v2.pricing_offers values (172,17,1,1,null,null,1,100),(182,18,1,1,null,null,1,100);
 update budget_v2.pricing_line_routes set selected_offer_id=172 where item_id=17;
 update budget_v2.pricing_line_routes set selected_offer_id=182 where item_id=18;

 insert into budget_v2.pricing_line_route_events(item_id,actor_id,from_stage,action) values(13,'${admin}','purchasing','accept');
`);

// Install the real main-branch line inbox and delivery enrichment (not a stub)
// so both single-role accounts are verified against the existing SQL entry point.
await db.exec(`
 alter table budget_v2.pricing_comparisons add column comparison_date date;
 alter table budget_v2.pricing_items add column item_code text,add column description text,add column unit text;
 alter table budget_v2.pricing_line_routes add column revision_id bigint,add column resume_stage text,add column po_reference text;
 alter table budget_v2.pricing_line_route_events add column to_stage text,add column comment text,add column recorded_at timestamptz,add column event_data jsonb;
 alter table budget_v2.pricing_offers add column gross_unit_price_sar numeric,add column price_note text;
 alter table budget_v2.pricing_comparison_suppliers add column supplier_name_snapshot text,add column sort_order integer,add column payment_terms text;
 create table budget_v2.pricing_comparison_revisions(id bigint,revision_no integer,comparison_id bigint,status text,original_rows jsonb);
 create function budget_v2.pricing_project_manager_eligible(uuid) returns boolean language sql stable as $$select false$$;
 create function budget_v2.pricing_blind_creator_comments(bigint,bigint) returns jsonb language sql stable as $$select '[]'::jsonb$$;
 create function budget_v2.pricing_blind_alternative(bigint,text) returns text language sql stable as $$select $2$$;
 update budget_v2.pricing_comparison_suppliers set supplier_name_snapshot='Test Supplier';
 update budget_v2.pricing_items set item_code='ITEM-'||id, description='Specification '||id,unit='EA';
`);
await db.exec(fs.readFileSync(new URL('../supabase/migrations/20261209165104_pricing_line_act_on_behalf.sql',import.meta.url),'utf8'));
const bodyFrom = (file,marker,delim) => {
 const sql=fs.readFileSync(new URL('../supabase/migrations/'+file,import.meta.url),'utf8');
 const start=sql.indexOf(marker),body=sql.indexOf(delim,start);
 return sql.slice(start,sql.indexOf(delim+';',body+delim.length)+delim.length+1);
};
await db.exec(bodyFrom('20261208163543_supplier_quote_discount_allocation.sql','CREATE OR REPLACE FUNCTION public.budget_v2_pricing_line_inbox()', '$function$'));
await db.exec(bodyFrom('20261208172900_project_required_delivery_date.sql','create function public.budget_v2_pricing_line_inbox_with_delivery()', '$fn$'));
const setActor = actor=>db.query("select set_config('request.jwt.claim.sub',$1,false)",[actor]);
const role = role=>db.exec('set role '+role);
const query = async (sql,params)=> (await db.query(sql,params)).rows[0]?.v;
const queue = ()=>query("select public.budget_v2_pricing_workflow_takeover_queue() as v");
const claim = (id,version,reason)=>query("select public.budget_v2_pricing_take_over_line($1,$2,$3) as v",[id,version,reason]);
const active = ()=>query('select public.budget_v2_pricing_active_takeovers() as v');
const restore = (id,version,reason)=>query('select public.budget_v2_pricing_restore_taken_line($1,$2,$3) as v',[id,version,reason]);
const ids=rows=>rows.map(row=>row.item_id).sort((a,b)=>a-b);
const action = (actor,id)=>query(`select budget_v2.pricing_line_can_act($1,r.item_id,r.stage,c.project_id,c.department_id,c.created_by,r.finance_actor) as v
 from budget_v2.pricing_line_routes r join budget_v2.pricing_comparisons c on c.id=r.comparison_id where r.item_id=$2`,[actor,id]);
await setActor(outsider);
await role('authenticated');
assert.deepEqual(await queue(),[]);
await assert.rejects(()=>claim(10,1,'Cover absence'),{code:'42501'});
await assert.rejects(()=>db.query('select * from budget_v2.pricing_line_takeovers'),{code:'42501'});

await setActor(finance);
assert.deepEqual(ids(await queue()),[10,12,13,16,17,18]);
await assert.rejects(()=>claim(11,1,'Outside department'),{code:'42501'});
await assert.rejects(()=>claim(10,1,' \n\t '),{code:'22023'});
await db.exec("select set_config('test.first_login','pending',false)");
assert.deepEqual(await queue(),[]);
await assert.rejects(()=>claim(10,1,'First login pending'),{code:'42501'});
await db.exec("select set_config('test.first_login','done',false)");
assert.deepEqual(await claim(10,1,'Cover absence'),{stage:'project',item_id:10,version:2});
assert.equal((await query('select public.budget_v2_pricing_line_inbox_with_delivery() as v')).find(x=>x.item_id===10)?.can_act,true);
assert.deepEqual((await query('select public.budget_v2_pricing_project_manager_report(1) as v')).items.map(x=>x.id),[10]);
await assert.rejects(()=>claim(10,1,'Stale'),{code:'40001'});

await setActor(admin);
assert.deepEqual(ids(await queue()),[11,16,17,18]);
await assert.rejects(()=>claim(10,2,'Second takeover'),{code:'42501'});
await assert.rejects(()=>claim(12,2,'Issuer must be independent'),{code:'42501'});
await assert.rejects(()=>claim(13,2,'Reviewer must be independent'),{code:'42501'});
await assert.rejects(()=>claim(14,1,'Preliminary'),{code:'42501'});
await assert.rejects(()=>claim(15,2,'Completed'),{code:'42501'});
assert.deepEqual(await claim(11,1,'Unblock purchasing'),{stage:'purchasing',item_id:11,version:2});
assert.equal((await query('select public.budget_v2_pricing_line_inbox_with_delivery() as v')).find(x=>x.item_id===11)?.can_act,true);
assert.deepEqual(ids(await active()),[10,11]); // System Admin can recover another manager's stalled takeover.
assert.deepEqual(await claim(17,1,'Cover issuer'),{stage:'issue',item_id:17,version:2});
await setActor(assigned);
assert.deepEqual(await active(),[]);
await assert.rejects(()=>restore(17,2,'Not my override'),{code:'42501'});
await setActor(admin);
assert.deepEqual(await restore(17,2,'Issuer is back'),{stage:'issue',item_id:17,version:3});
assert.deepEqual(await claim(17,3,'Cover issuer again'),{stage:'issue',item_id:17,version:4});
await role('anon');
await assert.rejects(queue,{code:'42501'});
await db.exec('reset role');
assert.equal(await action(assigned,10),false);
assert.equal(await action(finance,10),true);
assert.equal(await action(admin,10),false);
assert.equal(await action(admin,11),true);
assert.equal(await action(assigned,16),true);
assert.equal(await action(admin,16),false);
assert.equal(await action(admin,17),true);
assert.equal(await action(assigned,18),true);
assert.deepEqual((await db.query('select item_id,full_ready,issued_discount from budget_v2.pricing_quote_values(1) order by item_id')).rows,[
 {item_id:17,full_ready:true,issued_discount:'5.00'},{item_id:18,full_ready:true,issued_discount:'5.00'}
]);

await db.exec(`update budget_v2.member_department_access set can_view=false where user_id='${finance}'`);
assert.equal(await action(finance,10),false);
await db.exec("update budget_v2.pricing_line_routes set stage='finance',position_version=3 where item_id=11");
assert.equal(await action(admin,11),false);
assert.deepEqual((await db.query('select item_id,comparison_id,route_version,stage,original_assignee,actor_id,reason from budget_v2.pricing_line_takeovers where item_id in (10,11) order by item_id')).rows,[
 {item_id:10,comparison_id:1,route_version:2,stage:'project',original_assignee:assigned,actor_id:finance,reason:'Cover absence'},
 {item_id:11,comparison_id:2,route_version:2,stage:'purchasing',original_assignee:assigned,actor_id:admin,reason:'Unblock purchasing'}
]);
assert.deepEqual((await db.query('select operation from budget_v2.pricing_line_takeovers where item_id=17 order by route_version')).rows.map(x=>x.operation),['takeover','restore','takeover']);
console.log('PASS: audited takeover, disjoint roles, department scope, denied ordinary users/anon, concurrency ticket, stage scope, and independent checks');

await db.exec(`
 alter table budget_v2.pricing_comparisons add column updated_at timestamptz default now(),add column title text;
 alter table budget_v2.pricing_items add column updated_at timestamptz;
 alter table budget_v2.pricing_offers add column discount_percent numeric default 0,add column created_by uuid,add column updated_at timestamptz;
 alter table budget_v2.pricing_comparison_suppliers add column supplier_id bigint;
 alter table budget_v2.pricing_comparison_revisions alter column id set not null;
 alter table budget_v2.pricing_comparison_revisions alter column id add generated always as identity;
 alter table budget_v2.pricing_comparison_revisions alter column status set default 'draft';
 alter table budget_v2.pricing_comparison_revisions add column creator_id uuid,add column revised_rows jsonb,
  add column version integer default 1,add column recipient_id uuid,add column reissued_at timestamptz,add column updated_at timestamptz;
 create table budget_v2.pricing_suppliers(id bigint,name text,is_active boolean);
 create table budget_v2.pricing_awards(comparison_id bigint,item_id bigint);
 insert into budget_v2.pricing_suppliers values(1,'Test Supplier',true);
 update budget_v2.pricing_comparison_suppliers set supplier_id=1,sort_order=1;
 insert into budget_v2.pricing_items(id,line_no,comparison_id,quantity,item_code,description,unit) values(20,8,1,1,'ABC','Returned thing','EA');
 insert into budget_v2.pricing_line_routes(item_id,comparison_id,stage,position_version,recipient_id,updated_at)
 values(20,1,'creator',1,null,now());
 insert into budget_v2.pricing_offers(id,item_id,comparison_id,comparison_supplier_id,quote_basis_qty,net_unit_price_sar, gross_unit_price_sar)
 values(203,20,1,1,1,100,100);
 create function budget_v2.pricing_returned_first_stage(budget_v2.pricing_comparisons) returns text language sql stable as $$select 'purchasing'::text$$;
 create function budget_v2.pricing_initial_recipient(budget_v2.pricing_comparisons,text,uuid,uuid) returns boolean
 language sql stable as $$select $3='${assigned}'::uuid and $3<>$4$$;
 create function budget_v2.pricing_reconcile_shared_masters(jsonb) returns void language sql as $$select$$;
`);
await db.exec(bodyFrom('20261206185400_returned_item_revision.sql','create function budget_v2.pricing_returned_offer_snapshot(', '$snapshot$'));
await db.exec(fs.readFileSync(new URL('../supabase/migrations/20261209165203_pricing_returned_revision_act_on_behalf.sql',import.meta.url),'utf8'));
const revQueue=()=>query('select public.budget_v2_pricing_creator_cover_queue() as v');
const startRev=(id,at,reason)=>query('select public.budget_v2_pricing_cover_returned_revision($1,$2,$3) as v',[id,at,reason]);
const openRev=(id)=>query("select public.budget_v2_pricing_numbered_revision($1,'open') as v",[id]);
await role('authenticated');
await setActor(outsider);
assert.deepEqual(await revQueue(),[]);
await setActor(admin);
const candidate=(await revQueue())[0];
assert.equal(candidate.comparison_id,1);
await assert.rejects(()=>startRev(1,candidate.updated_at,' \t\n '),{code:'22023'});
const cover=await startRev(1,candidate.updated_at,'Cover creator');
await assert.rejects(()=>startRev(1,candidate.updated_at,'Duplicate'),{code:'40001'});
const revision=await openRev(1);
assert.equal(revision.coverage.assignee,'Creator');
assert.deepEqual(revision.rows.map(i=>i.item_id),[20]);
await setActor(creator);
await assert.rejects(()=>openRev(1),{code:'42501'});
await setActor(admin);
const saveOrReissue=(op,version,rows)=>query('select public.budget_v2_pricing_numbered_revision(1,$1,$2,$3,$4,$5,$6) as v',
 [op,revision.id,version,JSON.stringify(rows),assigned,'Cover revision result']);
const revised=structuredClone(revision.rows);
revised[0].quantity=2;revised[0].offers[0].gross='95';
await assert.rejects(()=>saveOrReissue('save',999,revised));
const saved=await saveOrReissue('save',revision.version,revised);
assert.equal(saved.version,revision.version+1);
const sent=await saveOrReissue('reissue',saved.version,saved.rows);
assert.equal(sent.status,'reissued');
assert.deepEqual(await revQueue(),[]);
await db.exec('reset role');
assert.equal(await query('select creator_id as v from budget_v2.pricing_comparison_revisions where id=$1',[sent.id]),creator);
assert.equal(await query("select event_data->>'acted_on_behalf_of' as v from budget_v2.pricing_line_route_events where item_id=20"),creator);
assert.equal(await query("select actor_id as v from budget_v2.pricing_line_route_events where item_id=20"),admin);
assert.equal(await query("select stage as v from budget_v2.pricing_line_routes where item_id=20"),'purchasing');
assert.deepEqual((await db.query('select action from budget_v2.pricing_creator_revision_cover_events where cover_id=$1 order by id',[cover])).rows.map(x=>x.action),['open','save','reissue']);
assert.equal(await query("select budget_v2.pricing_takeover_independent($1,20,'purchasing',$2,null) as v",[admin,creator]),false);
console.log('PASS: returned-only revision read/edit/reissue under real covering manager with original ownership, actual actor, reason and independent later decision');

await db.exec(`
 alter table budget_v2.pricing_comparisons add column customer_id bigint,add column notes text;
 alter table budget_v2.pricing_items add column category_code text,add column budget_date date;
 create table budget_v2.pricing_preliminary_reviews(comparison_id bigint primary key,recipient uuid,recipient_role text,state text,
  review_note text,version int default 1,updated_at timestamptz default now(),budget_project_id bigint,budget_revision int);
 create table budget_v2.pricing_audit_log(actor uuid,entity_type text,entity_id bigint,action text,details jsonb,created_at timestamptz default now());
 create table budget_v2.orders(id bigint primary key,code text,order_number text,closed_at timestamptz,primary_department_id bigint,project_id bigint,customer_id bigint);
 create table budget_v2.order_departments(order_id bigint,department_id bigint);
 create table budget_v2.departments(id bigint,name text);
 create table budget_v2.budget_changes(project_id bigint,revision int,department_id bigint);
 create table budget_v2.projects(id bigint,name text);
 create or replace function budget_v2.pricing_line_role(uuid,text,bigint,bigint,uuid) returns boolean language sql stable as $$select case when $2='creator' then $1=$5 else $1='33333333-3333-3333-3333-333333333333'::uuid end$$;
 create function budget_v2.pricing_preliminary_recipient(budget_v2.pricing_comparisons,uuid,uuid,text) returns boolean language sql stable as $$select $3='${assigned}'::uuid$$;
 create function budget_v2.can_access_pricing_department(bigint,text) returns boolean language sql stable as $$select false$$;
 create function budget_v2.can_access_budget_order(bigint,text) returns boolean language sql stable as $$select false$$;
 create function budget_v2.can_access_budget_department(bigint,text) returns boolean language sql stable as $$select false$$;
 create function budget_v2.can_access_budget_project(bigint,text) returns boolean language sql stable as $$select false$$;
 update budget_v2.pricing_comparisons set status='draft',notes='Confidential supplier name' where id=3;
 insert into budget_v2.pricing_preliminary_reviews(comparison_id,recipient,recipient_role,state) values(3,'${assigned}','project','in_review');
 insert into budget_v2.pricing_comparison_suppliers(id,comparison_id,quote_discount_mode,quote_discount_sar,supplier_name_snapshot,sort_order,payment_terms)
 values (3,3,'proportional',0,'Confidential Supplier',1,'Secret payment terms');
 insert into budget_v2.pricing_offers(id,item_id,comparison_id,comparison_supplier_id,quote_basis_qty,net_unit_price_sar,gross_unit_price_sar,price_note)
 values(300,14,3,3,1,90,90,'Secret note');
`);
await db.exec(fs.readFileSync(new URL('../supabase/migrations/20261209165252_pricing_preliminary_review_act_on_behalf.sql',import.meta.url),'utf8'));
const prelimQueue=()=>query("select public.budget_v2_pricing_preliminary_cover_queue() as v");
const prelimTake=(version,reason,restore=false)=>query("select public.budget_v2_pricing_cover_preliminary(3,$1,$2,$3) as v",[version,reason,restore]);
const prelimReport=()=>query("select public.budget_v2_pricing_preliminary_report(3) as v");
const prelimAction=(action,version)=>query("select public.budget_v2_pricing_preliminary_review($1,3,p_version=>$2,p_note=>'Review note') as v",[action,version]);
await role('authenticated');
await setActor(outsider);
assert.deepEqual(await prelimQueue(),[]);
await assert.rejects(()=>prelimTake(1,'Unauthorized'),{code:'42501'});
await setActor(admin);
assert.equal((await prelimQueue())[0].comparison_id,3);
assert.deepEqual(await prelimTake(1,'Cover technical reviewer'),{version:2,state:'in_review'});
const blindReport=await prelimReport();
assert.equal(blindReport.blind,true);
assert.equal(blindReport.can_decide,true);
assert.equal(blindReport.covering_for,'Assignee');
assert.equal(blindReport.report.suppliers[0].name,'Supplier 1');
assert.equal(blindReport.report.suppliers[0].payment_terms,null);
assert.equal(blindReport.report.items[0].offers[0].price_note,null);
assert.equal(blindReport.report.notes,null);
await setActor(assigned);
await assert.rejects(prelimReport,{code:'42501'});
await assert.rejects(()=>prelimAction('approve',1),{code:'42501'});
await setActor(admin);
await assert.rejects(()=>prelimAction('approve',1),{code:'42501'});
assert.deepEqual(await prelimAction('approve',2),{state:'awaiting_link',number:'PR-003',covered:true});
await setActor(assigned);
assert.equal((await prelimReport()).can_dispose,true);
await setActor(admin);
assert.deepEqual(await prelimTake(3,'Cover disposition owner'),{version:4,state:'awaiting_link'});
assert.deepEqual(await prelimAction('archive',4),{state:'archived',number:'PR-003',covered:true});
await db.exec('reset role');
assert.deepEqual((await db.query("select actor,action,details->>'acted_on_behalf_of' original from budget_v2.pricing_audit_log where entity_id=3 order by created_at")).rows,[
 { actor:admin,action:'preliminary_review_approve',original:assigned},{actor:admin,action:'preliminary_review_archive',original:assigned}
]);
assert.equal(await query("select count(*) as v from budget_v2.pricing_line_routes where comparison_id=3 and stage='issue'"),0);
console.log('PASS: preliminary technical coverage is supplier-blind; current step only and no PO issuance, audit preserves both identities');

await db.exec(`
 alter table budget_v2.pricing_comparison_suppliers add column supply_terms text,add column delivery_notes text;
 alter table budget_v2.pricing_comparison_suppliers add unique (comparison_id,id);
 alter table budget_v2.pricing_comparison_revisions add primary key(id);
 alter table budget_v2.pricing_comparison_revisions add unique(comparison_id,id);
 alter table budget_v2.pricing_comparisons add column approved_by uuid,add column approved_at timestamptz,add column final_decision text,add column final_decision_reason text;
 alter table budget_v2.pricing_awards add column offer_id bigint,add column selected_by uuid,add column reason text;
 alter table budget_v2.pricing_quote_discount_issuance add column po_reference text,add column full_quote boolean;
 alter table budget_v2.pricing_quote_discount_issuance add primary key(offer_id);
 create function budget_v2.pricing_next_recipient(c budget_v2.pricing_comparisons,r budget_v2.pricing_line_routes,p_stage text,p_recipient uuid,p_actor uuid)
 returns boolean language sql stable as $helper$select p_recipient<>p_actor and budget_v2.pricing_line_can_act(p_recipient,r.item_id,p_stage,c.project_id,c.department_id,c.created_by,
 case when p_stage='issue' then p_actor else r.finance_actor end)$helper$;
 create or replace function budget_v2.pricing_line_role(uuid,text,bigint,bigint,uuid) returns boolean language sql stable
 as $helper$select case $2 when 'creator' then $1=$5 when 'purchasing' then $1='${assigned}'::uuid
  when 'finance' then $1='${finance}'::uuid when 'issue' then $1='${admin}'::uuid else false end$helper$;
 create function budget_v2.fixture_reprice() returns trigger language plpgsql as $fixture$
 begin new.net_unit_price_sar:=round(new.gross_unit_price_sar*(1-new.discount_percent/100),2);return new;end;
 $fixture$;
 create trigger fixture_reprice before update of gross_unit_price_sar or insert on budget_v2.pricing_offers
 for each row execute function budget_v2.fixture_reprice();
 insert into budget_v2.pricing_comparisons(id,comparison_no,status,target_order_id,project_id,department_id,is_preliminary,created_by)
 values (7,'PR-007','line_workflow',14,7,10,false,'${creator}');
 insert into budget_v2.pricing_items(id,line_no,comparison_id,quantity,item_code,description,unit)
 values (30,1,7,1,'Q1','Returned A','EA'),(31,2,7,1,'Q2','Returned B','EA'),(32,3,7,1,'Q3','Already approved','EA');
 insert into budget_v2.pricing_comparison_suppliers(id,comparison_id,quote_discount_mode,quote_discount_sar,supplier_name_snapshot,sort_order,payment_terms,supply_terms,delivery_notes,supplier_id)
 values(7,7,'proportional',30,'Test Supplier',1,'Original payment','Original lead','Original note',1);
 insert into budget_v2.pricing_offers(id,item_id,comparison_id,comparison_supplier_id,quote_basis_qty,net_unit_price_sar,gross_unit_price_sar,price_note)
 values(730,30,7,7,1,100,100,null),(731,31,7,7,1,100,100,null),(732,32,7,7,1,100,100,null);
 insert into budget_v2.pricing_line_routes(item_id,comparison_id,stage,position_version,recipient_id,updated_at,finance_actor,selected_offer_id)
 values(30,7,'creator',1,null,now(),null,null),(31,7,'creator',1,null,now(),null,null),(32,7,'issue',1,'${admin}',now(),'${finance}',732);
`);
await db.exec(bodyFrom('20261208161516_project_technical_confirmation_only.sql','CREATE OR REPLACE FUNCTION public.budget_v2_pricing_line_advance_for_review', '$function$'));
await db.exec(bodyFrom('20261208163543_supplier_quote_discount_allocation.sql','create function budget_v2.pricing_snapshot_quote_discount', '$snapshot$'));
await db.exec(`create trigger pricing_snapshot_quote_discount before update of stage on budget_v2.pricing_line_routes
 for each row execute function budget_v2.pricing_snapshot_quote_discount();`);
await db.exec(fs.readFileSync(new URL('../supabase/migrations/20261209171150_pricing_revision_commercial_terms.sql',import.meta.url),'utf8'));
const q7=async()=> (await db.query("select * from budget_v2.pricing_quote_values(7) order by item_id")).rows;
assert.equal((await q7()).find(x=>x.item_id===32).issued_discount,'10.00');
await role('authenticated');
await setActor(outsider);
const termRpc=(args)=>query('select public.budget_v2_pricing_numbered_revision_with_terms(7,$1,$2,$3,$4,$5,$6,$7) as v',args);
await assert.rejects(()=>termRpc(['open',null,null,null,null,null,null]),{code:'42501'});
await setActor(creator);
const revision7=await termRpc(['open',null,null,null,null,null,null]);
assert.deepEqual(revision7.supplier_terms,[{supplier:'Test Supplier',payment_terms:'Original payment',supply_terms:'Original lead',delivery_notes:'Original note',quote_discount_sar:0,quote_discount_mode:'full_quote_only'}]);
const revised7=structuredClone(revision7.rows);
revised7[0].offers[0].gross='120';revised7[1].offers[0].gross='160';
const term7={supplier:'Test Supplier',payment_terms:'New payment',supply_terms:'10 days',delivery_notes:'Revision-only note',quote_discount_sar:28,quote_discount_mode:'full_quote_only'};
const termArgs=(action,version,term)=>[action,revision7.id,version,JSON.stringify(revised7),assigned,'Revised quote package',term===null?null:JSON.stringify([term])];
await assert.rejects(()=>termRpc(termArgs('save',revision7.version,{...term7,quote_discount_sar:281})),/subtotal/);
await assert.rejects(()=>termRpc(termArgs('save',revision7.version,{...term7,quote_attachment_path:'x'})),/Only revision/);
await assert.rejects(()=>termRpc(termArgs('save',revision7.version,{...term7,supplier:'Missing supplier'})),/must match/);
const saved7=await termRpc(termArgs('save',revision7.version,term7));
assert.deepEqual(saved7.supplier_terms,[term7]);
await assert.rejects(()=>termRpc(termArgs('reissue',revision7.version,term7)),/revision changed/);
// The legacy RPC must not discard commercial terms saved by the new editor.
const sent7=await query("select public.budget_v2_pricing_numbered_revision(7,'reissue',$1,$2,$3,$4,$5) as v",
 [revision7.id,saved7.version,JSON.stringify(revised7),assigned,'Revised quote package']);
assert.deepEqual(sent7.supplier_terms,[term7]);
await setActor(assigned);
const purchasing7=(await query('select public.budget_v2_pricing_line_inbox_with_delivery() as v')).filter(x=>x.comparison_id===7);
assert.deepEqual(purchasing7.map(x=>x.item_id),[30,31]);
assert.deepEqual(purchasing7.map(x=>x.offers[0].payment_terms),['New payment','New payment']);
assert.deepEqual(purchasing7.map(x=>x.offers[0].supply_terms),['10 days','10 days']);
assert.deepEqual(purchasing7.map(x=>x.offers[0].line_total),[108,144]);
const step=(item,version,verb,recipient,stage,offer,reference=null)=>query(
 'select public.budget_v2_pricing_line_advance_for_review($1,$2,$3,$4,$5,$6,$7,$8) as v',
 [item,version,verb,'Fixture decision',recipient,stage,offer,reference]);
for(const item of [30,31])assert.equal(await step(item,2,'accept',finance,'finance',700+item),'finance');
await setActor(finance);
const finance7=(await query('select public.budget_v2_pricing_line_inbox_with_delivery() as v')).filter(x=>x.comparison_id===7);
assert.deepEqual(finance7.map(x=>x.offers[0].delivery_notes),['Revision-only note','Revision-only note']);
for(const item of [30,31])assert.equal(await step(item,3,'accept',admin,'issue',700+item),'issue');
await setActor(admin);
const issuing7=(await query('select public.budget_v2_pricing_line_inbox_with_delivery() as v')).filter(x=>x.comparison_id===7);
assert.deepEqual(issuing7.map(x=>[x.item_id,x.offers[0].requires_group_issue,x.offers[0].line_total,x.offers[0].payment_terms]),
 [[30,true,108,'New payment'],[31,true,144,'New payment'],[32,false,90,'Original payment']]);
await assert.rejects(()=>step(30,4,'issue',null,null,null,'PARTIAL'),/complete supplier offer/);
assert.equal(await query("select public.budget_v2_pricing_issue_full_discount_group(30,'REV-PO','Complete new offer') as v"),2);
await db.exec('reset role');
assert.deepEqual((await q7()).map(x=>[x.item_id,x.issued_discount]),[[30,'12.00'],[31,'16.00'],[32,'10.00']]);
assert.deepEqual((await db.query("select item_id,stage,po_reference from budget_v2.pricing_line_routes where comparison_id=7 order by item_id")).rows,
 [{item_id:30,stage:'completed',po_reference:'REV-PO'},{item_id:31,stage:'completed',po_reference:'REV-PO'},{item_id:32,stage:'issue',po_reference:null}]);
assert.deepEqual((await db.query("select offer_id,discount_sar,net_total_sar,full_quote from budget_v2.pricing_quote_discount_issuance where po_reference='REV-PO' order by offer_id")).rows,
 [{offer_id:730,discount_sar:'12.00',net_total_sar:'108.00',full_quote:true},{offer_id:731,discount_sar:'16.00',net_total_sar:'144.00',full_quote:true}]);
assert.equal(await query("select payment_terms as v from budget_v2.pricing_comparison_suppliers where id=7"),'Original payment');
console.log('PASS: returned-only quote terms survive legacy dispatch, reviewer/approver and PO scope; full quote protects issue cutoff, keeps original allocations, and records actual issued discounts');

await db.exec(`
 alter table budget_v2.pricing_members add column can_enter boolean default true,add column can_add boolean default true;
 alter table budget_v2.member_department_access add column can_add boolean default true;
 alter table budget_v2.pricing_comparisons add column submitted_at timestamptz;
 alter table budget_v2.pricing_audit_log add column id bigint generated always as identity;
 alter table budget_v2.pricing_line_routes alter column position_version set default 1;
 create table budget_v2.pricing_po_issuers(user_id uuid,department_id bigint);
 insert into budget_v2.pricing_po_issuers values('${admin}',10);
 insert into budget_v2.pricing_members(user_id,active,can_read) values('${creator}',true,true);
 insert into budget_v2.member_department_access(user_id,department_id,can_view) values('${creator}',10,true);
 insert into budget_v2.orders values(90,'REQ90','REQ90',null,10,90,90),(91,'REQ91','REQ91',now(),10,90,90);
 create or replace function budget_v2.pricing_line_role(uuid,text,bigint,bigint,uuid) returns boolean language sql stable
 as $fixture$select case $2 when 'creator' then $1=$5 when 'project' then $1='${assigned}'::uuid
  when 'purchasing' then $1='${outsider}'::uuid when 'finance' then $1='${finance}'::uuid
  when 'issue' then $1='${admin}'::uuid else false end$fixture$;
 create or replace function budget_v2.pricing_initial_recipient(budget_v2.pricing_comparisons,text,uuid,uuid)
 returns boolean language sql stable
 as $fixture$select $3<>$4 and budget_v2.pricing_line_role($3,$2,($1).project_id,($1).department_id,($1).created_by)$fixture$;
 create function public.budget_v2_pricing_save_tender(p_payload jsonb) returns jsonb language plpgsql as $fixture$
 declare draft bigint:=90;
 begin
  if auth.uid()<>'${finance}'::uuid then raise exception 'Fixture requires real Finance identity';end if;
  insert into budget_v2.pricing_comparisons(id,comparison_no,status,target_order_id,project_id,department_id,is_preliminary,created_by)
  values(draft,'FM-90','draft',(p_payload->>'order_id')::bigint,90,(p_payload->>'department_id')::bigint,false,auth.uid());
  insert into budget_v2.pricing_items(id,line_no,comparison_id,quantity,item_code,description,unit)
  values(90,1,90,1,'ITEM-90','Original technical item','EA');
  insert into budget_v2.pricing_comparison_suppliers(id,comparison_id,quote_discount_mode,quote_discount_sar,supplier_name_snapshot,sort_order,supplier_id)
  values(90,90,'proportional',0,'Confidential Vendor',1,1);
  insert into budget_v2.pricing_offers(id,item_id,comparison_id,comparison_supplier_id,quote_basis_qty,net_unit_price_sar,gross_unit_price_sar)
  values(900,90,90,90,1,300,300);
  return jsonb_build_object('id',draft,'comparison_no','FM-90');
 end $fixture$;
 create function public.budget_v2_pricing_save_supplier_terms(p_comparison_id bigint,p_terms jsonb)
 returns void language plpgsql as $fixture$
 begin
  if not exists(select 1 from budget_v2.pricing_comparisons c where c.id=p_comparison_id and c.created_by=auth.uid())
  then raise exception 'Normal terms owner validation failed';end if;
  update budget_v2.pricing_comparison_suppliers set payment_terms=p_terms->0->>'payment_terms' where comparison_id=p_comparison_id;
 end $fixture$;
`);
await db.exec(bodyFrom('20261208153357_pm_review_quantity.sql','create function public.budget_v2_pricing_line_approve_with_quantity', '$quantity_review$'));
await db.exec(bodyFrom('20261208172900_project_required_delivery_date.sql','create function public.budget_v2_pricing_project_confirm_with_delivery', '$fn$'));
await db.exec(fs.readFileSync(new URL('../supabase/migrations/20261209180524_pricing_finance_act_in_role.sql',import.meta.url),'utf8'));
const modeAccess=()=>query('select public.budget_v2_pricing_finance_role_mode_access() as v');
const modeInbox=(stage)=>query('select public.budget_v2_pricing_finance_role_inbox($1) as v',[stage]);
const modeChoices=(item,version,stage,owner)=>query('select public.budget_v2_pricing_finance_role_next_recipients($1,$2,$3,$4) as v',[item,version,stage,owner]);
const modeAct=(item,version,stage,owner,action,reason,recipient=null,dest=null,offer=null,po=null,qty=null,date=null)=>query(
 'select public.budget_v2_pricing_finance_act_as_role($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13) as v',
 [item,version,stage,owner,action,reason,'Mode test decision',recipient,dest,offer,po,qty,date]);
const modeCreate=(creatorId,order,terms=null)=>query('select public.budget_v2_pricing_finance_create_on_behalf($1,$2,$3,$4) as v',
 [creatorId,'Creator is away',JSON.stringify({order_id:order,department_id:10}),terms]);
await role('authenticated');
await setActor(admin);
assert.equal(await modeAccess(),false);
assert.deepEqual(await modeInbox('project'),{items:[],next_before_item_id:null});
await assert.rejects(()=>modeCreate(creator,90),{code:'42501'});
await setActor(finance);
assert.equal(await modeAccess(),true);
await assert.rejects(()=>modeCreate(creator,91),{code:'42501'});
await assert.rejects(()=>modeCreate(outsider,90),{code:'42501'});
const draft90=await modeCreate(creator,90,JSON.stringify([{payment_terms:'30 days'}]));
assert.deepEqual(draft90,{id:90,comparison_no:'FM-90',role_owner_id:creator,actual_actor_id:finance});
assert.equal((await query('select public.budget_v2_pricing_finance_creator_send_options(90,$1) as v',[creator]))
 .some(x=>x.stage==='project'&&x.id===assigned),true);
assert.equal((await query("select public.budget_v2_pricing_finance_send_created_comparison(90,$1,'project',$2,'Send comparison','Cover creator') as v",[creator,assigned])).stage,'project');
const tech90=(await modeInbox('project')).items.find(x=>x.item_id===90);
assert.equal(tech90.role_owner_id,assigned);assert.equal(tech90.role_can_act,true);assert.equal(tech90.can_act,false);
assert.equal(tech90.offers[0].supplier,'Supplier 1');assert.equal('id' in tech90.offers[0],false);
assert.equal('payment_terms' in tech90.offers[0],false);
await assert.rejects(()=>db.query('select * from budget_v2.pricing_finance_role_context'),{code:'42501'});
await assert.rejects(()=>modeAct(90,1,'project',outsider,'accept','Wrong original assignee',outsider,'purchasing'),{code:'40001'});
await assert.rejects(()=>modeAct(90,1,'project',assigned,'accept','Cannot skip purchasing',finance,'finance'),/unavailable/);
assert.equal(await modeAct(90,1,'project',assigned,'accept','PM is away',outsider,'purchasing',null,null,2,'2026-12-15'),'purchasing');
assert.equal((await modeInbox('purchasing')).items.find(x=>x.item_id===90).required_delivery_date,'2026-12-15');
assert.equal((await modeChoices(90,2,'purchasing',outsider)).some(x=>x.id===finance),true);
assert.equal(await modeAct(90,2,'purchasing',outsider,'accept','Buyer is away',finance,'finance',900),'finance');
assert.equal(await modeAct(90,3,'finance',finance,'accept','Record Finance decision under Finance role',admin,'issue',900),'issue');
await assert.rejects(()=>step(90,4,'issue',null,null,null,'NORMAL-DENIED'),{code:'42501'});
await assert.rejects(()=>modeAct(90,4,'issue',finance,'issue','Must be assigned issuer',null,null,null,'WRONG-OWNER'),{code:'40001'});
assert.equal(await modeAct(90,4,'issue',admin,'issue','Assigned issuer is away',null,null,null,'PO-COVERED'),'completed');
await db.exec('reset role');
assert.equal(await query("select created_by as v from budget_v2.pricing_comparisons where id=90"),creator);
assert.equal(await query("select count(*) as v from budget_v2.pricing_finance_role_context"),0);
const events90=(await db.query("select actor_id,action,from_stage,to_stage,event_data from budget_v2.pricing_line_route_events where item_id=90 order by id")).rows;
assert.deepEqual(events90.map(e=>[e.actor_id,e.event_data.role_mode.role_owner_id,e.to_stage]),[
 [finance,creator,'project'],[finance,assigned,'purchasing'],[finance,outsider,'finance'],[finance,finance,'issue'],[finance,admin,'completed']
]);
assert.equal(events90.at(-1).event_data.po_reference,'PO-COVERED');
console.log('PASS: Finance executes normal named role steps without queue takeover, uses real identity, keeps blind scope and records issuer owner');

await db.exec(`
 insert into budget_v2.pricing_comparisons(id,comparison_no,status,target_order_id,project_id,department_id,is_preliminary,created_by)
 values(91,'FM-91','line_workflow',90,90,10,false,'${creator}');
 insert into budget_v2.pricing_items(id,line_no,comparison_id,quantity,item_code,description,unit)
 values(91,1,91,1,'ITEM-91','Bundle item A','EA'),(92,2,91,1,'ITEM-92','Bundle item B','EA');
 insert into budget_v2.pricing_comparison_suppliers(id,comparison_id,quote_discount_mode,quote_discount_sar,supplier_name_snapshot,sort_order,supplier_id)
 values(91,91,'full_quote_only',30,'Bundle Vendor',1,1);
 insert into budget_v2.pricing_offers(id,item_id,comparison_id,comparison_supplier_id,quote_basis_qty,net_unit_price_sar,gross_unit_price_sar)
 values(910,91,91,91,1,100,100),(920,92,91,91,1,200,200);
 insert into budget_v2.pricing_line_routes(item_id,comparison_id,stage,position_version,recipient_id,updated_at,finance_actor,selected_offer_id)
 values(91,91,'issue',1,'${admin}',now(),'${finance}',910),(92,91,'issue',1,'${admin}',now(),'${finance}',920);
`);
await role('authenticated');
await setActor(finance);
await assert.rejects(()=>modeAct(91,1,'issue',admin,'issue','Single item may not receive full package discount',null,null,null,'PARTIAL'),/complete supplier offer/);
const fullModeIssue=()=>query("select public.budget_v2_pricing_finance_role_issue_full_quote(91,1,$1,'ISSUED-FULL','One existing PO','Issuer is away') as v",[admin]);
assert.equal(await fullModeIssue(),2);
await assert.rejects(fullModeIssue,{code:'40001'});
await db.exec('reset role');
assert.deepEqual((await db.query("select offer_id,discount_sar,net_total_sar from budget_v2.pricing_quote_discount_issuance where po_reference='ISSUED-FULL' order by offer_id")).rows,[
 {offer_id:910,discount_sar:'10.00',net_total_sar:'90.00'},{offer_id:920,discount_sar:'20.00',net_total_sar:'180.00'}
]);
assert.deepEqual((await db.query("select actor_id,event_data#>>'{role_mode,role_owner_id}' owner from budget_v2.pricing_line_route_events where item_id in (91,92) order by item_id")).rows,
 [{actor_id:finance,owner:admin},{actor_id:finance,owner:admin}]);
console.log('PASS: issuer role records one full quote atomically under true Finance actor with real issuer attribution and unchanged discount snapshots');

await db.exec(fs.readFileSync(new URL('../supabase/migrations/20261209182605_pricing_alternative_decisions_and_price_notes.sql',import.meta.url),'utf8'));
const variant='abcdefab-cdef-abcd-efab-cdefabcdefab';
await db.exec(`
 insert into budget_v2.pricing_comparisons(id,comparison_no,status,target_order_id,project_id,department_id,is_preliminary,created_by)
 values(93,'FM-93','line_workflow',90,90,10,false,'${creator}');
 insert into budget_v2.pricing_items(id,line_no,comparison_id,quantity,item_code,description,unit)
 values(93,1,93,4,'ITEM-93','Original technical item','EA');
 insert into budget_v2.pricing_comparison_suppliers(id,comparison_id,quote_discount_mode,quote_discount_sar,supplier_name_snapshot,sort_order,supplier_id)
 values(93,93,'proportional',0,'Confidential Vendor A',1,1),(94,93,'proportional',0,'Confidential Vendor B',2,2);
 insert into budget_v2.pricing_offers(id,item_id,comparison_id,comparison_supplier_id,alternative_key,alternative_description,quote_basis_qty,net_unit_price_sar,gross_unit_price_sar)
 values(930,93,93,93,null,null,4,100,100),
 (931,93,93,93,'${variant}','Technically different',4,80,80),(932,93,93,94,'${variant}','Technically different',4,82,82),
 (933,93,93,94,null,'Legacy variant',4,110,110);
 insert into budget_v2.pricing_line_routes(item_id,comparison_id,stage,position_version,recipient_id,updated_at)
 values(93,93,'project',1,'${assigned}',now());
 update budget_v2.pricing_offers set price_note=case id when 930 then 'Original price expires Friday'
  when 931 then 'Specific alternative has a longer lead time'
  when 932 then 'Ask Confidential-Vendor B at www.example.test'
  else '  ' end where item_id=93;
 insert into budget_v2.pricing_line_route_events(item_id,actor_id,action,from_stage,to_stage,comment)
 values(93,'${creator}','resubmit','creator','project','Revision comment belongs to the item');
`);
const technical=(key,decision,owner=null,reason=null)=>query(
 'select public.budget_v2_pricing_save_technical_alternative(93,1,$1,$2,null,$3,$4) as v',[key,decision,owner,reason]);
await role('anon');
await assert.rejects(()=>technical('key:'+variant,'confirmed'),{code:'42501'});
await role('authenticated');
await setActor(outsider);
await assert.rejects(()=>technical('key:'+variant,'confirmed'),{code:'42501'});
await setActor(assigned);
assert.equal(await technical('key:'+variant,'confirmed'),'confirmed');
assert.equal(await technical('legacy:Legacy variant','confirmed'),'confirmed');
const pmAlt=(await query('select public.budget_v2_pricing_line_inbox_with_technical_alternatives() as v')).find(x=>x.item_id===93);
assert.equal(pmAlt.technical_alternatives['key:'+variant],'confirmed');
assert.equal(JSON.stringify(pmAlt).includes('Confidential Vendor'),false);
assert.equal(pmAlt.tech_price_notes,true);
assert.deepEqual(pmAlt.creator_item_comments,['Revision comment belongs to the item']);
assert.equal('creator_comments' in pmAlt,false);
assert.equal(pmAlt.offers.every(o=>!('id' in o)),true);
assert.equal(pmAlt.offers.find(o=>!o.alternative_description).price_note,'Original price expires Friday');
assert.deepEqual(pmAlt.offers.filter(o=>o.alternative_key===variant).map(o=>o.price_note).filter(Boolean),['Specific alternative has a longer lead time']);
assert.equal(pmAlt.offers.find(o=>o.alternative_description==='Legacy variant').price_note,undefined);
await assert.rejects(()=>technical('legacy:Original technical item','rejected'),{code:'22023'});
await setActor(finance);
await assert.rejects(()=>technical('key:'+variant,'rejected',outsider,'Wrong role owner'),{code:'42501'});
await assert.rejects(()=>technical('key:'+variant,'rejected',assigned,null),{code:'22023'});
assert.equal(await technical('key:'+variant,'rejected',assigned,'Covering PM'),'rejected');
const financeAlt=(await query("select public.budget_v2_pricing_finance_role_inbox_with_technical_alternative('project') as v")).items.find(x=>x.item_id===93);
assert.equal(financeAlt.stage,'project');assert.equal(financeAlt.version,1);assert.equal(financeAlt.quantity,4);
assert.deepEqual(financeAlt.technical_alternatives,{['key:'+variant]:'rejected','legacy:Legacy variant':'confirmed'});
assert.equal(JSON.stringify(financeAlt).includes('Confidential Vendor'),false);
assert.deepEqual(financeAlt.creator_item_comments,['Revision comment belongs to the item']);
assert.equal(financeAlt.offers.every(o=>!('id' in o)),true);
assert.deepEqual(financeAlt.offers.map(o=>o.price_note).filter(Boolean),['Original price expires Friday','Specific alternative has a longer lead time']);
assert.equal(JSON.stringify(financeAlt).includes('www.example.test'),false);
assert.equal(await modeAct(93,1,'project',assigned,'accept','PM is away',outsider,'purchasing'),'purchasing');
await assert.rejects(()=>technical('key:'+variant,'confirmed',assigned,'Stale stage'),{code:'40001'});
for(const blocked of [931,932])await assert.rejects(()=>modeAct(93,2,'purchasing',outsider,'accept','Buyer is away',finance,'finance',blocked),/rejected during technical review/);
assert.equal(await modeAct(93,2,'purchasing',outsider,'accept','Buyer is away',finance,'finance',930),'finance');
await assert.rejects(()=>modeAct(93,3,'finance',finance,'accept','Finance decision',admin,'issue',932),/rejected during technical review/);
assert.equal(await modeAct(93,3,'finance',finance,'accept','Finance decision',admin,'issue',930),'issue');
await db.exec('reset role');
const altAudit=(await db.query("select actor_id,action,event_data#>>'{role_mode,role_owner_id}' owner from budget_v2.pricing_line_route_events where item_id=93 and action like 'technical_alternative_%' order by id")).rows;
assert.deepEqual(altAudit,[{actor_id:assigned,owner:null,action:'technical_alternative_confirmed'},
 {actor_id:assigned,owner:null,action:'technical_alternative_confirmed'},
 {actor_id:finance,owner:assigned,action:'technical_alternative_rejected'}]);
 console.log('PASS: independent blind alternative decisions, assigned PM and scoped Finance proxy, shared variant block, exact blind price notes and unchanged original path');

await db.exec(fs.readFileSync(new URL('../supabase/migrations/20261209184500_pricing_technical_item_choice.sql',import.meta.url),'utf8'));
await db.exec(`
 insert into budget_v2.pricing_items(id,line_no,comparison_id,quantity,item_code,description,unit)
 values(94,2,93,1,'ITEM-94','Original choice','EA'),(95,3,93,1,'ITEM-95','Alternative choice','EA');
 insert into budget_v2.pricing_offers(id,item_id,comparison_id,comparison_supplier_id,alternative_key,alternative_description,quote_basis_qty,net_unit_price_sar,gross_unit_price_sar)
 values(940,94,93,93,null,null,1,100,100),(941,94,93,94,'${variant}','Alternative specification',1,80,80),
       (950,95,93,93,null,null,1,100,100),(951,95,93,93,'${variant}','Alternative specification',1,80,80),
       (952,95,93,94,'${variant}','Alternative specification',1,85,85),(953,95,93,94,null,'Legacy variant',1,90,90);
 insert into budget_v2.pricing_line_routes(item_id,comparison_id,stage,position_version,recipient_id,updated_at)
 values(94,93,'project',1,'${assigned}',now()),(95,93,'project',1,'${assigned}',now());
`);
await role('authenticated');
await setActor(assigned);
const choose=(item,key,recipient,owner=null,reason=null)=>query(
 "select public.budget_v2_pricing_project_confirm_choice($1,1,$2,'Technical choice',$3,'purchasing',null,null,$4,$5) as v",
 [item,key,recipient,owner,reason]);
await assert.rejects(()=>choose(94,'key:unknown',outsider),{code:'22023'});
await assert.rejects(()=>query("select public.budget_v2_pricing_line_advance_for_review(94,1,'accept','Legacy bypass',$1,'purchasing',null,null) as v",[outsider]),/explicitly confirm/);
assert.equal(await choose(94,'original',outsider),'purchasing');
await setActor(finance);
await assert.rejects(()=>choose(95,'key:'+variant,outsider,outsider,'Wrong owner'),{code:'42501'});
await assert.rejects(()=>choose(95,'key:'+variant,assigned,assigned,'PM away'));
assert.equal(await choose(95,'key:'+variant,outsider,assigned,'PM away'),'purchasing');
await assert.rejects(()=>choose(95,'original',outsider,assigned,'Stale'),{code:'40001'});
const eligible=(await query("select public.budget_v2_pricing_finance_role_inbox_with_technical_alternative('purchasing') as v")).items.filter(x=>x.item_id>=94);
assert.deepEqual(eligible.find(x=>x.item_id===94).offers.filter(o=>o.technical_selected).map(o=>o.id),[940]);
assert.deepEqual(eligible.find(x=>x.item_id===95).offers.filter(o=>o.technical_selected).map(o=>o.id).sort(),[951,952]);
await assert.rejects(()=>modeAct(94,2,'purchasing',outsider,'accept','Buyer away',finance,'finance',941),/specification was not selected/);
for(const blocked of [950,953])await assert.rejects(()=>modeAct(95,2,'purchasing',outsider,'accept','Buyer away',finance,'finance',blocked),/specification was not selected/);
assert.equal(await modeAct(95,2,'purchasing',outsider,'accept','Buyer away',finance,'finance',951),'finance');
await assert.rejects(()=>modeAct(95,3,'finance',finance,'accept','Finance decision',admin,'issue',950),/specification was not selected/);
assert.equal(await modeAct(95,3,'finance',finance,'accept','Finance decision',admin,'issue',952),'issue');
await db.exec('reset role');
assert.deepEqual((await db.query("select item_id,actor_id,event_data#>>'{role_mode,role_owner_id}' owner,event_data->>'variant_key' choice from budget_v2.pricing_line_route_events where action='technical_specification_selected' order by item_id")).rows,
 [{item_id:94,actor_id:assigned,owner:null,choice:'original'},{item_id:95,actor_id:finance,owner:assigned,choice:'key:'+variant}]);
console.log('PASS: one technical specification, original or alternative, with normal/proxy audit and downstream award guard');

await db.close();
