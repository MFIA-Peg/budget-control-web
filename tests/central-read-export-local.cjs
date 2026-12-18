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
 const portals=['pras','budget','pricing']
 for(const i of [2,3,4,5,6]){
   const keys=new Set()
   for(const portal of portals){
    if(i===6){
      for(const branch of ['11','12']){
        for(const leaf of branch==='11'?['read','export']:['read']){
          const parts=[uid(10),branch,portal,'report',leaf]
          parts.forEach((_,j)=>keys.add(parts.slice(0,j+1).join('/')))
        }
      }
      continue
    }
    const base=uid(10)+'/11/'+portal+'/report'
    for(const leaf of i===2?['read','export']:i===3?['read']:i===4?['export']:[]){
      const parts=(base+'/'+leaf).split('/')
      parts.forEach((_,j)=>keys.add(parts.slice(0,j+1).join('/')))
    }
   }
   keys.add(uid(10))
   const state=await q('select public.budget_v2_tree_read($1) v',[uid(i)])
   await q('select public.budget_v2_tree_save($1,$2,$3) v',[uid(i),state.version,JSON.stringify([...keys].map(path=>({path,checked:true})))])
 }
 await db.exec('grant usage on schema public to authenticated; set role authenticated')
 for(const portal of portals){
   for(const i of [2,3,4,5]){
    await login(i)
    const records=portal==='pras'?await q("select public.budget_v2_pras_payment_report_by($1,'outstanding',null,null,0,'all','') v",[uid(10)]):portal==='budget'? (await q('select public.project_budget_list() v')).records:await q("select public.budget_v2_pricing_workspace_list('active') v")
    const result=await q('select public.budget_v2_scoped_export($1,$2) v',[portal,uid(10)])
    const verify=(rows,n)=>{
      assert.equal(rows.length,n,portal+' account '+i+' expected '+n+' rows')
      if(n)assert.match(JSON.stringify(rows),/SCOPE1/)
      assert.doesNotMatch(JSON.stringify(rows),/SCOPE[23]/)
    }
    verify(records,i===2||i===3?1:0)
    verify(result.records,i===2?1:0)
    if(portal==='pricing'){
      if(i<=3)assert.equal((await q('select public.budget_v2_pricing_get_report(1) v')).title,'SCOPE1')
      for(const id of i<=3?[2,3]:[1,2,3]){
        await assert.rejects(()=>q('select public.budget_v2_pricing_get_report($1) v',[id]),/not found|not permitted/i)
        await assert.rejects(()=>q('select public.budget_v2_pricing_report_details($1) v',[id]),/not found|not permitted/i)
      }
    }
    if(portal==='pras'){
      for(const id of [1,2,3])verify(await q('select public.budget_v2_pras_payment_report_history($1,$2,null) v',[uid(id===3?20:10),uid(40+id)]),i<=3&&id===1?1:0)
      await assert.rejects(()=>q('select public.budget_v2_pras_payment_documents($1) v',[uid(42)]),{code:'42501'})
      verify(await q("select public.budget_v2_pras_payment_report($1,'outstanding',null,null,0) v",[uid(20)]),0)
      verify((await q("select public.budget_v2_scoped_export('pras',$1) v",[uid(20)])).records,0)
    }
   }
   await login(6)
   const two=portal==='pras'?await q("select public.budget_v2_pras_payment_report_by($1,'outstanding',null,null,0,'all','') v",[uid(10)]):portal==='budget'?(await q('select public.project_budget_list() v')).records:await q("select public.budget_v2_pricing_workspace_list('active') v")
   assert.equal(two.length,2)
   const narrow=await q('select public.budget_v2_scoped_export($1,$2) v',[portal,uid(10)])
   assert.equal(narrow.records.length,1)
   assert.match(JSON.stringify(narrow.records),/SCOPE1/)
   assert.doesNotMatch(JSON.stringify(narrow.records),/SCOPE[23]/)
   console.log('PASS',portal,'read + export, read only, export only, no permissions, other company and department')
 }
 await login(2)
 await db.exec('reset role')
 await db.exec(`
   update project_budget_live.budgets set department_ids=array[101,102] where source_order_id=1;
   update budget_v2.member_department_access set can_export=false where user_id='${uid(2)}';
 `)
 await db.exec('set role authenticated')
 assert.equal((await q('select public.project_budget_list() v')).records.length,0)
 assert.equal((await q("select public.budget_v2_scoped_export('budget') v")).records.length,0)
 assert.equal((await q("select public.budget_v2_scoped_export('pricing') v")).records.length,0)
 await assert.rejects(()=>q('select * from central_read.payment_drafts'),{code:'42501'})
 console.log('PASS direct IDs, mixed departments, original export denial, private schema')
}
