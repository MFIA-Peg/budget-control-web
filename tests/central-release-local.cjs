// node tests/central-read-export-local.cjs <offline-schema.sql> with @electric-sql/pglite
const fs=require('fs'),{PGlite}=require('@electric-sql/pglite')
const read=p=>fs.readFileSync(p,'utf8').replace(/^\uFEFF/,'')
const db=new PGlite()
let stage
async function run(name,s){stage=name;await db.exec(s)}
;(async()=>{
// Pass the schema-only public/budget_v2/pras_private pg_dump after
// 20261211160454, without owners, ACLs, seed data or platform schemas.
// No database URLs are used. The platform identity primitives are fixtures.
if(!process.argv[2])throw Error('Expected a schema-only SQL file')
const schema=read(process.argv[2])
if(/^(COPY |INSERT |SELECT pg_catalog.setval|CREATE SERVER|CREATE FOREIGN TABLE|CREATE SUBSCRIPTION)/m.test(schema))throw Error('unexpected input')
await run('platform',`
create role anon;create role authenticated;create role service_role;create role authenticator;create role supabase_admin;
create schema auth;create schema storage;create schema extensions;
create table auth.users(id uuid primary key,email text,raw_app_meta_data jsonb default '{}',email_confirmed_at timestamptz,deleted_at timestamptz,banned_until timestamptz);
create table auth.sessions(id uuid primary key,user_id uuid,not_after timestamptz);
create table auth.mfa_factors(id uuid primary key,user_id uuid,factor_type text,status text,created_at timestamptz,updated_at timestamptz);
create table storage.objects(id uuid primary key,bucket_id text,name text,owner uuid);
create function auth.jwt() returns jsonb language sql stable as $$select coalesce(nullif(current_setting('request.jwt.claims',true),''),'{}')::jsonb$$;
create function auth.uid() returns uuid language sql stable as $$select (auth.jwt()->>'sub')::uuid$$;
create function auth.role() returns text language sql stable as $$select auth.jwt()->>'role'$$;
grant usage on schema auth to authenticated;
drop schema public;
`)
await run('schema',schema.replace(/^\\.*$/gm,''))
await run('reset',"set search_path=public;set row_security=on;")
const dir=require('path').join(__dirname,'../supabase/migrations/')
for(const f of fs.readdirSync(dir).sort()){
 if(!/first_login_temporary|project_budget_|^20261212100000|^20261214061000|^20261214195000/.test(f)&&f<'20261212184213')continue
 let s=read(dir+f)
 if(f.includes('project_budget_'))s=s.replace(/create function public\./ig,'create or replace function public.')
 if(f.includes('first_login'))s=s.split('-- Storage and Realtime')[0]
 if(f.startsWith('20261218'))await run('validate','set check_function_bodies=on;')
 await run(f,s)
}
console.log('OK', (await db.query("select table_schema,count(*) from information_schema.tables where table_schema not in ('pg_catalog','information_schema') group by 1")).rows)
stage='test'
await fixtures(db)
})().catch(e=>{console.log(stage,e.message,e.code,e.position,e.where?.slice(0,250),e.hint,e.stack?.split('\n').filter(x=>x.includes('read-test')).slice(0,2));process.exitCode=1}).finally(()=>db.close())

const assert=require('node:assert/strict')
async function fixtures(db){
 const uid=i=>'90000000-0000-4000-8000-'+String(i).padStart(12,'0')
 const q=async(sql,args=[])=>(await db.query(sql,args)).rows[0]?.v
 const login=i=>q("select set_config('request.jwt.claims',$1,false)",[JSON.stringify({role:'authenticated',sub:uid(i),aal:'aal2',amr:[{method:'totp'}],session_id:uid(100+i)})])
 for(const i of [1,2,3,4,5,6]){
  const u=uid(i),s=uid(i+100)
  await db.exec(`
    insert into auth.users(id,email,email_confirmed_at) values('${u}','test${i}@example.invalid',now());
    insert into auth.sessions(id,user_id) values('${s}','${u}');
    insert into auth.mfa_factors(id,user_id,factor_type,status) values(gen_random_uuid(),'${u}','totp','verified');
    insert into budget_v2.members(user_id,display_name,system_admin) values('${u}','Fixture ${i}',${i===1});
    insert into pras_private.portal_sessions(session_id,user_id,last_active_at) values('${s}','${u}',now());
    insert into budget_v2.pras_portal_access(user_id) values('${u}');
    insert into budget_v2.pricing_members(user_id,role,can_read,can_add,can_edit) values('${u}','purchasing_rep',true,false,false);
  `)
 }
 await login(1)
 await db.exec(`
 insert into budget_v2.customers(id,name) overriding system value values(1,'Test customer');
 insert into budget_v2.departments(id,name) overriding system value values(101,'Shared A'),(102,'Shared B');
 insert into pras_private.departments(id,name,shared_id) values(11,'Local A',101),(12,'Local B',102);
 insert into pras_private.companies(id,code,name) values('${uid(10)}','AA','Fixture A'),('${uid(20)}','BB','Fixture B');
 insert into pras_private.beneficiary_review_roles(company_id,user_id,role_code)
 select c.id,m.user_id,'finance' from pras_private.companies c cross join budget_v2.members m where m.user_id<>'${uid(1)}';
 insert into budget_v2.member_department_access(user_id,department_id,role_code,can_view,can_export)
 select m.user_id,d.id,'report_viewer',true,true from budget_v2.members m cross join budget_v2.departments d;
 insert into budget_v2.portal_department_permissions(user_id,portal_code,department_id,role_code,can_view,can_export)
 select m.user_id,'budget',d.id,'report_viewer',true,true from budget_v2.members m cross join budget_v2.departments d;
 `)
 for(const [i,co,d] of [[1,10,11],[2,10,12],[3,20,11]]){
  const p=500+i,sd=d+90,c=uid(co),cc=uid(30+i),draft=uid(40+i),limit=uid(50+i),mark='SCOPE'+i
  await db.exec(`
  insert into budget_v2.projects(id,name,department_id,customer_id) overriding system value values(${p},'Shared ${i}',${sd},1);
  insert into budget_v2.orders(id,code,project_id,customer_id,primary_department_id) overriding system value values(${i},'PO${i}',${p},1,${sd});
  insert into pras_private.projects(id,name,department_id,shared_id) values(${i},'Test project ${i}',${d},${p});
  insert into pras_private.cost_centers(id,company_id,department_id,department_name,code,name,created_by)
   values('${cc}','${c}',${d},'Unit ${d}','CC${i}','Unit ${i}','${uid(1)}');
  insert into pras_private.project_cost_centers(project_id,cost_center_id,active,changed_by) values(${i},'${cc}',true,'${uid(1)}');
  insert into project_budget_live.budgets(id,temporary_ref,source_order_id,department_ids,document)
   values('${uid(70+i)}','EST-000000000${i}',${i},array[${sd}],'{"label":"${mark}"}');
  insert into budget_v2.pricing_comparisons(id,comparison_no,title,created_by,project_id,department_id)
   overriding system value values(${i},'DEMO-${i}','${mark}','${uid(1)}',${p},${sd});
  insert into pras_private.payment_monthly_limits(id,cost_center_id,period,limit_sar,source_reference)
   values('${limit}','${cc}',date_trunc('month',now())::date,100,'TEST');
  insert into pras_private.payment_drafts(id,cost_center_id,created_by,purpose,currency,amount,due_date)
   values('${draft}','${cc}','${uid(1)}','Test','SAR',10,current_date);
  insert into pras_private.payment_request_submissions(draft_id,company_id,reference,budget_id,reserved_sar,status,submitted_at,submitted_from_version)
   values('${draft}','${c}','${mark}','${limit}',0,'returned',now(),1);
  `)
 }
 await db.exec(`
   insert into project_budget_live.budgets(id,temporary_ref,source_order_id,department_ids,document)
   values('${uid(75)}','EST-0000000005',null,array[101],'{"label":"NO_LINK"}');
   insert into pras_private.payment_request_events(draft_id,event,actor_id,budget_id,amount_sar,note)
   select draft_id,'submitted','${uid(1)}',budget_id,10,reference from pras_private.payment_request_submissions;
 `)
 console.log('synthetic rows loaded')
 await db.exec(`
  update budget_v2.pricing_members set can_review=true where user_id='${uid(2)}';
  update budget_v2.member_department_access set role_code='reviewer',can_review=true where user_id='${uid(2)}';
  insert into budget_v2.pricing_po_issuers(user_id,department_id) select '${uid(2)}',id from budget_v2.departments;
  update budget_v2.pricing_comparisons set status='approved',submitted_at='2026-01-01Z',approved_at=now(),approved_by='${uid(3)}';
  insert into budget_v2.pricing_review_rounds(comparison_id,submitted_at,reviewer_id,purchasing_decisions,purchasing_outcome,purchasing_note,finance_id,finance_outcome,final_at)
    select id,submitted_at,'${uid(2)}','[]','forwarded','test','${uid(3)}','approved',now() from budget_v2.pricing_comparisons;
  insert into budget_v2.pricing_comparisons(id,comparison_no,title,status,created_by,project_id,department_id,target_order_id)
    overriding system value select id+10,'LINE-'||id,'Line '||id,'line_workflow',created_by,project_id,department_id,id from budget_v2.pricing_comparisons;
  insert into budget_v2.pricing_items(id,comparison_id,line_no,description,quantity,unit) overriding system value
    select id,id,1,'Fixture',1,'unit' from budget_v2.pricing_comparisons where id>10;
  insert into budget_v2.pricing_line_routes(item_id,comparison_id,stage,finance_actor,recipient_id)
    select id,id,'issue','${uid(3)}','${uid(2)}' from budget_v2.pricing_items;
 `)
 const snap=()=>q("select jsonb_agg(to_jsonb(t) order by t::text) v from (select * from budget_v2.member_department_access) t")
 const before=await snap()
 const assign=async(i,paths)=>{
   await login(1)
   const keys=new Set()
   for(const path of paths){
     const parts=(uid(10)+'/11/'+path).split('/')
     parts.forEach((_,n)=>keys.add(parts.slice(0,n+1).join('/')))
   }
   const state=await q('select public.budget_v2_tree_read($1) v',[uid(i)])
   const edits=[...new Set([...keys,...state.keys])].filter(p=>keys.has(p)!==state.keys.includes(p)).map(path=>({path,checked:keys.has(path)}))
   return q('select public.budget_v2_tree_save($1,$2,$3) v',[uid(i),state.version,JSON.stringify(edits)])
 }
 const issue=id=>q("select public.budget_v2_pricing_record_issued_po($1,'2026-01-01Z','TEST-PO') v",[id])
 const line=id=>q("select public.budget_v2_pricing_line_advance_for_review($1,1,'issue','demo',null,null,null,'TEST-LINE') v",[id])
 const list=()=>q("select public.budget_v2_pricing_my_comparisons() v")
 const queue=()=>q("select public.budget_v2_pricing_po_issuance_queue() v")
 const deny=fn=>assert.rejects(fn,{code:'42501'})
 await db.exec("grant usage on schema public to authenticated;set role authenticated")
 await login(2)
 const orig=await list(),oldQueue=await queue(),budget=await q('select public.project_budget_list() v')
 assert.equal(orig.length,6);assert.equal(oldQueue.length,3)
 const access=['pras/report/read']
 await assign(2,access)
 await login(2)
 assert.deepEqual(await list(),orig);assert.deepEqual(await queue(),oldQueue)
 assert.deepEqual(await q('select public.project_budget_list() v'),budget)
 console.log('PASS PRAS-only save leaves pricing, PO queue and budget unchanged')
 access.push('pricing/report/read','pricing/report/export')
 await assign(2,access)
 await login(2)
 assert.deepEqual((await list()).map(x=>x.id).sort(),[1,11])
 assert.deepEqual((await queue()).map(x=>x.id),[1])
 assert.equal((await q("select public.budget_v2_scoped_export('pricing') v")).records.length,2)
 await deny(()=>issue(1));await deny(()=>line(11))
 access.push('pricing/issuer/issue')
 await assign(2,access)
 await login(2)
 for(const i of [2,3]){await deny(()=>issue(i));await deny(()=>line(i+10))}
 await assign(4,['pricing/issuer/issue','pricing/report/read'])
 await login(4)
 await deny(()=>issue(1));await deny(()=>line(11))
 await login(2)
 assert.equal((await issue(1)).po_reference,'TEST-PO')
 assert.equal(await line(11),'completed')
 console.log('PASS comparison PO and line PO allowed, wrong department/company/legacy denied')
 await assert.rejects(()=>assign(2,access.concat('pricing/approver/approve')),{code:'23514'})
 await login(2)
 assert.deepEqual(await q('select public.project_budget_list() v'),budget)
 await db.exec('reset role')
 assert.deepEqual(await snap(),before)
 assert.equal(await q("select count(*)::int v from budget_v2.pricing_review_rounds where issued_at is not null"),1)
 assert.equal(await q("select count(*)::int v from budget_v2.pricing_line_routes where stage='completed'"),1)
 console.log('PASS existing grants preserved, conflicting duties rejected, exactly one authorized PO per path')
}
