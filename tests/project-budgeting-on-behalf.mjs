import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { PGlite } from '@electric-sql/pglite';
const db = new PGlite();
const file = name => readFileSync(new URL('../supabase/migrations/'+name,import.meta.url),'utf8');
const actor = n => '10000000-0000-0000-0000-' + String(n).padStart(12,'0');
const id = '20000000-0000-0000-0000-000000000001';
await db.exec(`
create role anon; create role authenticated;
create schema auth; create schema budget_v2;
create function auth.uid() returns uuid language sql stable as $$select nullif(current_setting('request.jwt.claim.sub',true),'')::uuid$$;
create table auth.users(id uuid, raw_app_meta_data jsonb not null default '{}');
create table budget_v2.members(user_id uuid, active bool, finance_admin bool, system_admin bool, removed_at timestamptz);
create table budget_v2.portal_department_permissions(user_id uuid,portal_code text,department_id bigint,can_view bool,can_add bool,can_edit bool,can_delete bool,can_review bool,can_final_approve bool,can_export bool);
create table budget_v2.departments(id bigint primary key,name text);
create table budget_v2.projects(id bigint primary key,department_id bigint,customer_id bigint,name text);
create table budget_v2.orders(id bigint primary key,project_id bigint,customer_id bigint,primary_department_id bigint,secondary_department_ids bigint[],start_date date,end_date date,order_number text);
create table budget_v2.order_departments(order_id bigint,department_id bigint);
create table budget_v2.customers(id bigint primary key,name text);
create function budget_v2.require_budget_view() returns void language plpgsql stable as $$
begin
 if not exists(select 1 from budget_v2.members m where m.user_id=auth.uid() and m.active and (m.finance_admin or m.system_admin))
  and not exists(select 1 from budget_v2.portal_department_permissions a join budget_v2.members m on m.user_id=a.user_id and m.active
   where a.user_id=auth.uid() and a.portal_code='budget' and a.can_view) then
  raise exception 'Budget department view permission required' using errcode='42501';
 end if;
end$$;
create function budget_v2.can_access_budget_department(p_department bigint,p_action text) returns bool language sql stable as $$
 select exists(select 1 from budget_v2.members m where m.user_id=auth.uid() and m.active and (m.finance_admin or m.system_admin))
 or exists(select 1 from budget_v2.portal_department_permissions a join budget_v2.members m on m.user_id=a.user_id and m.active
 where a.user_id=auth.uid() and a.portal_code='budget' and a.department_id=p_department and
 case p_action when 'view' then a.can_view when 'add' then a.can_add when 'edit' then a.can_edit
 when 'delete' then a.can_delete when 'review' then a.can_review when 'approve' then a.can_final_approve when 'export' then a.can_export else false end)$$;
create function public.budget_v2_access() returns jsonb language sql as $$select '{}'::jsonb$$;
insert into budget_v2.departments values(1,'Operations'),(2,'Outside');
insert into auth.users(id) values ('${actor(1)}'),('${actor(2)}'),('${actor(3)}'),('${actor(4)}'),('${actor(5)}'),('${actor(6)}'),('${actor(7)}');
update auth.users set raw_app_meta_data='{"workspace_first_login_pending":"true"}' where id='${actor(6)}';
insert into budget_v2.members values
 ('${actor(1)}',true,false,false,null),
 ('${actor(2)}',true,true,false,null),
 ('${actor(3)}',true,false,true,null),
 ('${actor(4)}',false,true,false,null),
 ('${actor(5)}',true,true,false,now()),
 ('${actor(6)}',true,false,true,null),
 ('${actor(7)}',true,false,false,null);
insert into budget_v2.portal_department_permissions values
 ('${actor(1)}','budget',1,true,true,true,false,false,false,false),
 ('${actor(7)}','budget',2,true,false,false,false,true,true,false);
`);
await db.exec("alter table budget_v2.members add display_name text; update budget_v2.members set display_name=case when finance_admin then 'Finance persona' when system_admin then 'Admin persona' else 'Budget persona' end");
await db.exec(file('20261207181704_project_budget_live.sql'));
await db.exec(file('20261209164206_project_budget_act_on_behalf.sql'));
const as = async (n, role='authenticated') => {
 await db.exec(`RESET ROLE; SET ROLE ${role}; SET request.jwt.claim.sub = '${n?actor(n):''}';`);
};
const run = (version, action, reason='Assigned user is unavailable', payload=null,budget=id) => db.query(
 'select public.project_budget_act_on_behalf($1,$2,$3,$4,$5) as o',[budget,version,action,reason,payload]);
const fixture = {ref:'EST-ABCDEF1234',customer:'Example client',project:'Fixture',
 department:'Operations',type:'Technical Services',orderStatus:'Preliminary — awaiting purchase order',
 data:{plan:{materials:[{mode:'Monthly',department:'Operations',class:'Variable OPEX',date:'2026-12',amount:'120'}]},actual:{}}};
await as(1);
await db.query('select public.project_budget_action($1,0,\'save\',$2)',[id,fixture]);
await assert.rejects(run(1,'submit'),{code:'42501'}); // normal creator must use normal submit
await assert.rejects(db.query('select public.project_budget_on_behalf_history($1)',[id]),{code:'42501'});
await as(7);
await assert.rejects(run(1,'submit'),{code:'42501'}); // assigned a different department
await as(4);
await assert.rejects(run(1,'submit'),{code:'42501'});
await as(5);
await assert.rejects(run(1,'submit'),{code:'42501'});
await as(6);
await assert.rejects(run(1,'submit'),{code:'42501'});
await as(0,'anon');
await assert.rejects(run(1,'submit'),{code:'42501'});
await as(2);
await assert.rejects(run(1,'submit','\n\t   '),{code:'22023'});
await assert.rejects(run(1,'submit','x'.repeat(501)),{code:'22023'});
await assert.rejects(run(1,'archive'),{code:'22023'});
await assert.rejects(run(1,'approve'),{code:'42501'});
assert.equal((await run(1,'save','Prepare the remaining draft costs',fixture)).rows[0].o.version,2);
assert.equal((await run(2,'submit')).rows[0].o.workflow,'submitted');
await assert.rejects(run(2,'submit'),{code:'40001'});
await assert.rejects(run(3,'review'),{code:'42501'}); // Finance actually submitted and cannot review
await as(3);
assert.equal((await run(3,'review')).rows[0].o.workflow,'reviewed');
await assert.rejects(run(4,'approve'),{code:'42501'}); // Admin actually reviewed and cannot approve
await as(2);
await assert.rejects(run(4,'approve'),{code:'42501'}); // original submitter likewise cannot approve
await as(3);
await assert.rejects(db.query('select * from project_budget_live.on_behalf_events'),{code:'42501'});
await db.exec('RESET ROLE');
const audit=(await db.query(`select e.version,e.actor,e.action,e.at,t.prior_stage,t.original_role,t.original_owner,t.reason
  from project_budget_live.on_behalf_events t join project_budget_live.events e on e.id=t.event_id order by e.version`)).rows;
assert.deepEqual(audit.map(r=>[r.version,r.actor,r.action,r.prior_stage,r.original_role,r.original_owner]),[
 [2,actor(2),'save','draft','budget_data_entry',actor(1)],
 [3,actor(2),'submit','draft','budget_data_entry',actor(1)],
 [4,actor(3),'review','submitted','budget_reviewer',null],
]);
assert.ok(audit.every(r=>r.at instanceof Date&&r.reason));
await db.exec(`insert into budget_v2.members values ('${actor(8)}',true,true,false,null,'Finance persona')`);
await as(8);
const final=(await run(4,'approve','Cover for the unavailable final approver')).rows[0].o;
assert.equal(final.workflow,'approved');
assert.equal(final.customer,fixture.customer);
assert.deepEqual(final.data,fixture.data);
await assert.rejects(run(5,'save','No editing approved plans',{...fixture,customer:'Changed'}),/Return the plan to Draft/);
const actual={...fixture,data:{...fixture.data,actual:{materials:[{mode:'Monthly',department:'Operations',class:'Variable OPEX',date:'2026-12',amount:'10',source:'ACT-001'}]}}};
assert.equal((await run(5,'save','Record verified actuals on behalf',actual)).rows[0].o.data.actual.materials[0].amount,'10');
const history=(await db.query('select public.project_budget_on_behalf_history($1) h',[id])).rows[0].h;
assert.equal(history.length,5);
assert.equal(history[0].actor_name,'Finance persona');
assert.equal(history[0].original_role,'budget_actuals_entry');
assert.equal(history[4].owner_name,'Budget persona');
await db.exec('RESET ROLE');
assert.equal((await db.query('select count(*)::int n from project_budget_live.on_behalf_events')).rows[0].n,5);
assert.equal((await db.query('select created_by from project_budget_live.budgets where id=$1',[id])).rows[0].created_by,actor(1));
const returnId='20000000-0000-0000-0000-000000000002';
await as(1);
await db.query("select public.project_budget_action($1,0,'save',$2)",[returnId,{...fixture,ref:'EST-ABCDEF1235'}]);
await db.query("select public.project_budget_action($1,1,'submit',null)",[returnId]);
await as(2);
assert.equal((await run(2,'return','Reviewer unavailable; correct line data',null,returnId)).rows[0].o.workflow,'draft');
const returned=(await db.query('select public.project_budget_on_behalf_history($1) h',[returnId])).rows[0].h;
assert.equal(returned[0].original_role,'budget_reviewer');
assert.equal(returned[0].original_owner,null);
console.log('PASS Budget Act on Behalf: actor restrictions, role and original owner audit, validation, stale version, independent sign-off and approved baseline');
await db.close();
