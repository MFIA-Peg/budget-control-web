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
await db.exec(file('20261209165128_project_budget_act_on_behalf.sql'));
await db.exec(file('20261209214808_project_budget_rental_lifecycle.sql'));
const as = async (n, role='authenticated') => {
 await db.exec(`RESET ROLE; SET ROLE ${role}; SET request.jwt.claim.sub = '${n?actor(n):''}';`);
};
const save=(version,doc)=>db.query("select public.project_budget_action($1,$2,'save',$3) as o",[id,version,doc]).then(r=>r.rows[0].o);
const route=(version,action)=>db.query('select public.project_budget_action($1,$2,$3) as o',[id,version,action]).then(r=>r.rows[0].o);
const plan={startMode:'Set up then operate',setupStart:'2027-01-01',plannedStart:'2027-02-01',end:'2027-12-31',revenueMode:'Fixed + production',fixed:'20000',rate:'0.75',forecast:'50000',days:'30'};
const input={ref:'EST-ABCDEF1234',customer:'Fixture',project:'Water Plant',department:'Operations',type:'Build & Operate / Monthly Rental',orderStatus:'Preliminary — awaiting purchase order',projectStart:'2027-01-01',projectEnd:'2027-12-31',rentalPlan:plan,
 data:{plan:{materials:[{mode:'Monthly',department:'Operations',class:'CAPEX / investment',date:'2027-01',amount:'120000',rentalPhase:'Setup'}]},actual:{}}};
await as(1);
await assert.rejects(save(0,{...input,rentalPlan:{...plan,days:'-1'}}),{code:'23514'});
await assert.rejects(save(0,{...input,rentalPlan:{...plan,setupStart:'2027-02-01'}}),{code:'23514'});
let o=await save(0,input);assert.deepEqual(o.rentalPlan,plan);
o=await route(o.version,'submit'); await as(2);o=await route(o.version,'review');await as(3);o=await route(o.version,'approve');
assert.equal(o.workflow,'approved');
await as(1);
await assert.rejects(save(o.version,{...o,rentalPlan:{...plan,fixed:'21000'}}),/Return the plan to Draft/);
const rentalActual={commissioned:'2027-02-08',output:{'2027-02':'49300'},payments:[{ref:'BANK-01',date:'2027-01-15',amount:'90000',phase:'Setup'}]};
await assert.rejects(save(o.version,{...o,rentalActual:{...rentalActual,output:{'2027-01':'2'}}}),{code:'23514'});
await assert.rejects(save(o.version,{...o,rentalActual:{...rentalActual,payments:[...rentalActual.payments,{...rentalActual.payments[0],ref:'bank-01 '}]}}),{code:'23514'});
o=await save(o.version,{...o,rentalActual});
assert.equal(o.workflow,'approved');assert.deepEqual(o.rentalActual,rentalActual);assert.deepEqual(o.rentalPlan,plan);
const reloaded=await db.query('select public.project_budget_list() as o');
assert.deepEqual(reloaded.rows[0].o.records[0].rentalActual,rentalActual);
await as(7);await assert.rejects(save(o.version,{...o,rentalActual:{commissioned:'2027-02-10'}}),{code:'42501'});
await as(0,'anon');await assert.rejects(save(o.version,o),{code:'42501'});
await db.exec(`RESET ROLE;
 insert into budget_v2.customers values(10,'Local fixture client');
 insert into budget_v2.projects values(11,1,10,'Operations only'),(22,2,10,'Outside only');
 insert into budget_v2.orders values
   (11,11,10,1,'{}',null,null,'PO-OPS'),
   (22,22,10,2,'{}',null,null,'PO-OUT'),
   (33,11,10,1,'{2}',null,null,'PO-JOINT');
 insert into project_budget_live.budgets(id,temporary_ref,source_order_id,department_ids,document,created_by) values
   ('30000000-0000-0000-0000-000000000011','EST-ABCDEF0011',11,'{1}','{}','${actor(3)}'),
   ('30000000-0000-0000-0000-000000000022','EST-ABCDEF0022',22,'{2}','{}','${actor(3)}'),
   ('30000000-0000-0000-0000-000000000033','EST-ABCDEF0033',33,'{1}','{}','${actor(3)}');
`);
const catalog=()=>db.query('select public.project_budget_catalog() as data').then(r=>r.rows[0].data);
async function getPages(){
 const records=[];let after=null;
 do {
  const result=await db.query('select public.project_budget_list($1,1) as data',[after]).then(r=>r.rows[0].data);
  records.push(...result.records);
  after=result.after;
 } while(after&&records.length<5);
 return records;
}
for(const [user,expected] of [[1,'PO-OPS'],[7,'PO-OUT']]){
 await as(user);
 assert.deepEqual((await catalog()).orders.map(order=>order.po),[expected]);
 assert.deepEqual((await getPages()).map(record=>record.sharedOrderId).filter(Boolean),[user===1?11:22]);
 await assert.rejects(db.query('select * from project_budget_live.budgets'),{code:'42501'});
}
await as(3);
assert.deepEqual((await catalog()).orders.map(order=>order.po).sort(),['PO-JOINT','PO-OPS','PO-OUT']);
await as(6);
await assert.rejects(catalog(),{code:'42501'});
await as(0,'anon');
await assert.rejects(catalog(),{code:'42501'});
console.log('Two department accounts, linked orders, joint scope, RLS and paginated visibility verified.');
await db.close();
console.log('Rental migration: persisted plan/actual; approved plan locked; duplicates, invalid dates and unrelated actors denied.');
