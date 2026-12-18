// Offline only. Run with @electric-sql/pglite on NODE_PATH.
const {PGlite}=require('@electric-sql/pglite')
const fs=require('node:fs'), path=require('node:path'), assert=require('node:assert/strict')
const read=p=>fs.readFileSync(path.join(__dirname,'..',p),'utf8')
const migration=name=>read('supabase/migrations/'+name+'.sql')
const id=n=>'10000000-0000-4000-8000-'+String(n).padStart(12,'0')
;(async()=>{
 const db=await PGlite.create()
 try{
 const query=async(s,args=[])=>(await db.query(s,args)).rows
 const login=n=>query("select set_config('request.jwt.claim.sub',$1,false)",[id(n)])
 const deny=async fn=>assert.rejects(fn,{code:'42501'})
 await db.exec('set check_function_bodies=off;'+read('tests/pras-functional-access-local.cjs').split('`')[1]+
   migration('20261211160454_pras_functional_access')+`

   create table pras_private.departments(id bigint primary key,name text,shared_id bigint unique);
   create table pras_private.projects(id bigint primary key,shared_id bigint unique);
   create table pras_private.payment_request_events(draft_id uuid,event text);
   create table budget_v2.budget_changes(project_id bigint,department_id bigint,change_amount numeric);
   alter table budget_v2.budget_changes add column revision integer default 1;
   create table budget_v2.budget_versions(project_id bigint,revision integer,approved_at timestamptz);
   alter table pras_private.payment_executions add column proof_bytes bytea;
   create table budget_v2.pricing_line_route_events(item_id bigint,action text,from_stage text);
   create table budget_v2.costs(project_id bigint,department_id bigint,amount numeric);
   create table budget_v2.pricing_comparisons(id bigint primary key,project_id bigint,department_id bigint,
     status text default 'draft',title text,notes text,comparison_date date,target_order_id bigint);
   create table budget_v2.pricing_offers(comparison_id bigint);
   create table budget_v2.pricing_comparison_suppliers(comparison_id bigint);
   create table budget_v2.pricing_items(comparison_id bigint,line_no integer,description text,quantity numeric,
     unit text,target_department_id bigint,id bigint generated always as identity);
   create table budget_v2.pricing_review_rounds(comparison_id bigint,purchasing_outcome text,finance_outcome text);
   insert into pras_private.departments values(11,'Dept A',101),(12,'Dept B',102);
   insert into pras_private.companies values('${id(10)}','A','Test A'),('${id(20)}','B','Test B');
   insert into pras_private.cost_centers values
    ('${id(31)}','${id(10)}',11,'Dept A','AA','AA'),
    ('${id(32)}','${id(10)}',12,'Dept B','AB','AB'),
    ('${id(33)}','${id(20)}',11,'Dept A','BA','BA');
   insert into pras_private.projects values(41,501),(42,502),(43,503);
   insert into pras_private.project_cost_centers values
    (41,'${id(31)}',true),(41,'${id(32)}',true),(42,'${id(33)}',true),
    (43,'${id(31)}',true),(43,'${id(33)}',true);
   insert into budget_v2.projects values (41,11,'One'),(42,11,'Two'),(43,11,'Ambiguous');
   insert into auth.users select ('10000000-0000-4000-8000-'||lpad(i::text,12,'0'))::uuid,
    'fake'||i||'@example.invalid' from generate_series(1,4) i;
   insert into budget_v2.members(user_id,display_name,system_admin)
    select id,email,id='${id(1)}' from auth.users;
   insert into budget_v2.pras_portal_access select id from auth.users;
   `+migration('20261218150000_pras_first_entry')+migration('20261218160000_central_action_guards'))
 async function assign(user,paths){
   await login(1)
   const current=(await query('select public.budget_v2_tree_read($1) as t',[id(user)]))[0].t
   const wanted=new Set()
   for(const p of paths){
     const parts=(id(10)+'/11/'+p).split('/')
     parts.forEach((_,i)=>wanted.add(parts.slice(0,i+1).join('/')))
   }
   const edits=[...new Set([...current.keys,...wanted])].map(path=>({path,checked:wanted.has(path)}))
   await query('select public.budget_v2_tree_save($1,$2,$3)',[id(user),current.version,JSON.stringify(edits)])
 }
 await assign(2,['pras/creator/add','budget/entry/add','pricing/entry/add'])
 await assign(3,['pras/creator/edit','budget/entry/edit','pricing/entry/edit'])
 const scopes=[[31,501,101],[32,501,102],[33,502,101]]
 const operations={
   pras:([center])=>query("insert into pras_private.payment_drafts(id,cost_center_id,created_by,purpose) values(gen_random_uuid(),$1,auth.uid(),'test') returning id",[id(center)]),
   budget:([,project,dept])=>query('insert into budget_v2.budget_changes(project_id,department_id,change_amount) values($1,$2,10) returning change_amount',[project,dept]),
   pricing:([center,project,dept])=>query("insert into budget_v2.pricing_comparisons(id,project_id,department_id,title) values($1,$2,$3,'test') returning id",[center,project,dept])
 }
 for(const [portal,op] of Object.entries(operations)){
   await login(2)
   assert.equal((await op(scopes[0])).length,1)
   await deny(()=>op(scopes[1]))
   await deny(()=>op(scopes[2]))
   if(portal!=='pras'){
     await deny(()=>op([61,503,101]))
     await deny(()=>op([62,999,101]))
   }
   await login(3)
   await deny(()=>op(portal==='pricing'?[63,501,101]:scopes[0]))
   console.log('PASS',portal,'allowed add, denied wrong action / other department / other company')
 }
 await login(2)
 await deny(()=>query("update pras_private.payment_drafts set purpose='edited'"))
 await deny(()=>query("update budget_v2.pricing_comparisons set title='edited'"))
 await deny(()=>query('update budget_v2.budget_changes set change_amount=2'))
 await query("insert into budget_v2.pricing_items(comparison_id,line_no,description,quantity,unit,target_department_id) values(31,1,'demo',1,'ea',101)")
 await deny(()=>query("insert into budget_v2.pricing_items(comparison_id,line_no,description,quantity,unit,target_department_id) values(31,2,'demo',1,'ea',102)"))
 await query('insert into budget_v2.pricing_offers values(31)')
 await query('insert into budget_v2.pricing_comparison_suppliers values(31)')
 await deny(()=>query("insert into budget_v2.pricing_review_rounds values(31,'forwarded',null)"))
 await deny(()=>query("insert into pras_private.payment_request_events select id,'manager_approved' from pras_private.payment_drafts"))
 await login(3)
 await deny(()=>query('update budget_v2.budget_changes set department_id=102'))
 await deny(()=>query('update budget_v2.pricing_comparisons set project_id=502'))
 await deny(()=>query('update pras_private.payment_drafts set cost_center_id=$1',[id(33)]))
 assert.deepEqual(await query('select department_id::int as dept from budget_v2.budget_changes'),[{dept:101}])
 await deny(()=>query('insert into budget_v2.pricing_offers values(31)'))
 await deny(()=>query('insert into budget_v2.pricing_comparison_suppliers values(31)'))
 const approveBudget=()=>query("insert into budget_v2.budget_versions values(501,1,now())")
 const approvePricing=()=>query("insert into budget_v2.pricing_line_route_events values(1,'accept','finance')")
 const approvePRAS=()=>query('update pras_private.payment_request_submissions set finance_by=auth.uid() returning draft_id')
 await query('insert into pras_private.payment_request_submissions(draft_id) select id from pras_private.payment_drafts')
 for(const decision of [approveBudget,approvePricing,approvePRAS])await deny(decision)
 await assign(3,['budget/approver/approve','pricing/approver/approve','pras/finance/approve'])
 await login(3)
 await approveBudget()
 await approvePricing()
 assert.equal((await approvePRAS()).length,1)
 await login(4)
 await operations.budget(scopes[1])
 await login(3)
 await deny(approveBudget)
 console.log('PASS three approval guards and multi-department denial')
 await assign(2,[])
 await login(2)
 await deny(()=>operations.budget(scopes[0]))
 await login(4)
 await operations.budget(scopes[0])
 console.log('PASS action separation, move rollback, revocation, legacy path unchanged')
 }finally{await db.close()}
})().catch(e=>{console.error(e.message,e.code,e.where,e.stack?.slice(0,500));process.exitCode=1})
