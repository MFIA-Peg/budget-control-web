const assert=require('node:assert/strict'),fs=require('node:fs'),path=require('node:path');
const {PGlite}=require('@electric-sql/pglite');
const migration=fs.readFileSync(path.join(__dirname,'../supabase/migrations/20261220184500_budget_comparison_report_permissions.sql'),'utf8');
(async()=>{
 const db=new PGlite();
 try{
  const co='00000000-0000-0000-0000-000000000011',other='00000000-0000-0000-0000-000000000012';
  const uid=n=>'00000000-0000-0000-0000-'+String(n).padStart(12,'0');
  await db.exec(`
   create role anon;create role authenticated;
   create schema auth;create schema pras_private;create schema project_budget_live;create schema workspace_org_private;create schema workspace_operations_impl;
   create function auth.uid() returns uuid language sql stable as $$select current_setting('test.actor',true)::uuid$$;
   create table pras_private.central_nodes(member uuid,path text,changed_by uuid,primary key(member,path));
   create table workspace_org_private.company_departments(company_id uuid,shared_department_id bigint);
   insert into workspace_org_private.company_departments values ('${co}',1),('${co}',2),('${other}',3);
   create function project_budget_live.budget_tree_catalog() returns jsonb language sql immutable as $$select '{"roles":{"entry":["Initiator","edit"],"approver":["Finance Manager","approve","return"],"report":["Reporting permissions","read","export"]}}'::jsonb$$;
   create view pras_private.central_paths as
    with leaves as (select concat_ws('/',d.company_id,d.shared_department_id,'budget',r.key,p.value) path from workspace_org_private.company_departments d cross join lateral jsonb_each(project_budget_live.budget_tree_catalog()->'roles') r cross join lateral jsonb_array_elements_text(r.value - 0) p)
    select distinct array_to_string((string_to_array(path,'/'))[1:i],'/') path,i depth from leaves cross join generate_series(1,5) i;
   create view pras_private.central_effective as
    select n.member,n.path,split_part(n.path,'/',1)::uuid company_id,split_part(n.path,'/',2) department_id,split_part(n.path,'/',3) portal
    from pras_private.central_nodes n join pras_private.central_paths p using(path) where p.depth=5 and not exists(select from generate_series(1,4) i where not exists(select from pras_private.central_nodes a where a.member=n.member and a.path=array_to_string((string_to_array(n.path,'/'))[1:i],'/')));
   create table pras_private.departments(id bigint,shared_id bigint);
   insert into pras_private.departments values (1,1),(2,2),(3,3);
   create function project_budget_live.workflow_role_allowed(p_company uuid,p_shared_department bigint,p_role text,p_permission text) returns boolean language sql stable as $$select exists(select from pras_private.central_effective e join pras_private.departments d on d.id::text=e.department_id join workspace_org_private.company_departments s on s.company_id=e.company_id and s.shared_department_id=d.shared_id where e.member=auth.uid() and e.company_id=p_company and e.portal='budget' and d.shared_id=p_shared_department and split_part(e.path,'/',4)=p_role and split_part(e.path,'/',5)=p_permission)$$;
   create function project_budget_live.workflow_allowed_for_all(c uuid,ds bigint[],r text,p text) returns boolean language sql stable as $$select c is not null and cardinality(ds)>0 and not exists(select from unnest(ds) d where not project_budget_live.workflow_role_allowed(c,d,r,p))$$;
   create function project_budget_live.workflow_company_department(c uuid,p text) returns bigint language sql stable as $$select case when c='${co}'::uuid then 2 else 3 end$$;
   create function project_budget_live.is_system_admin() returns boolean language sql as $$select false$$;
   create function project_budget_live.workflow_actor_session() returns void language sql as $$select$$;
   create function project_budget_live.next_review_transition(text,text,uuid,uuid,uuid,uuid,boolean,boolean,boolean) returns text language sql as $$select null::text$$;
   create table project_budget_live.budgets(id uuid primary key,workflow_company_id uuid,department_ids bigint[],workflow_owner_department_id bigint,stage text,submitted_by uuid,reviewed_by uuid,procurement_reviewed_by uuid,reference_order_id bigint,source_order_id bigint,reference_customer_id bigint,reference_project_id bigint);
   create function project_budget_live.pack(b project_budget_live.budgets) returns jsonb language sql as $$select to_jsonb(b)$$;
   insert into project_budget_live.budgets(id,workflow_company_id,department_ids,workflow_owner_department_id,stage,reference_order_id) values
    ('${uid(101)}','${co}',array[1]::bigint[],1,'draft',10),('${uid(102)}','${co}',array[2]::bigint[],2,'approved',10),('${uid(103)}','${other}',array[3]::bigint[],3,'approved',10),('${uid(104)}','${co}',array[1,2]::bigint[],1,'approved',10);
  `);
  const grant=async(user,company,dep,role,permission)=>{
   const parts=[company,String(dep),'budget',role,permission];
   for(let i=1;i<=5;i++)await db.query('insert into pras_private.central_nodes values ($1,$2,$1) on conflict do nothing',[uid(user),parts.slice(0,i).join('/')]);
  };
  await grant(1,co,1,'report','read');await grant(1,co,1,'report','export');await grant(2,co,2,'approver','approve');await grant(3,co,1,'entry','edit');
  // Unrelated portal selections remain untouched.
  await db.query('insert into pras_private.central_nodes values ($1,$2,$1)',[uid(1),co+'/1/pras/report/read']);
  await db.exec(migration);
  const kinds=['request','department','customer','project','company'];
  const actor=async n=>db.exec(`set test.actor='${uid(n)}'`);
  const states=async()=> (await db.query('select id,project_budget_live.workflow_assignment_state(b) v from project_budget_live.budgets b order by id')).rows.map(x=>x.v);
  await actor(1);let st=await states();
  assert.deepEqual(st[0].mayViewReportKinds,kinds);assert.equal(st[0].mayExportReports,true);
  assert.deepEqual(st[1].mayViewReportKinds,[]);assert.deepEqual(st[2].mayViewReportKinds,[]);assert.deepEqual(st[3].mayViewReportKinds,[]);
  // Revocation of a single new leaf does not fall back to the preserved legacy read node.
  await db.query('delete from pras_private.central_nodes where member=$1 and path=$2',[uid(1),co+'/1/budget/report/customer_comparison']);
  assert.deepEqual((await states())[0].mayViewReportKinds,kinds.filter(x=>x!=='customer'));
  assert.equal((await db.query('select count(*)::int n from pras_private.central_nodes where path=$1',[co+'/1/pras/report/read'])).rows[0].n,1);
  await actor(2);st=await states();assert.deepEqual(st[0].mayViewReportKinds,kinds);assert.deepEqual(st[1].mayViewReportKinds,kinds);assert.deepEqual(st[2].mayViewReportKinds,[]);assert.deepEqual(st[3].mayViewReportKinds,kinds);assert.equal(st[0].mayExportReports,false);
  assert.equal((await db.query('select public.project_budget_merge_preview($1,false) v',[[uid(101),uid(102)]])).rows[0].v.records.length,2);
  await assert.rejects(db.query('select public.project_budget_merge_preview($1,false)',[[uid(101),uid(103)]]),/report-authorized/);
  await actor(3);st=await states();assert.equal(st[0].mayView,true);assert.deepEqual(st[0].mayViewReportKinds,[]);
  await grant(3,co,1,'report','customer_comparison');st=await states();assert.deepEqual(st[0].mayViewReportKinds,['customer']);
  await assert.rejects(db.query('select public.project_budget_merge_preview($1,false)',[[uid(101),uid(102)]]),/report-authorized/);
  assert.deepEqual((await db.query('select project_budget_live.available_report_kinds() kinds')).rows[0].kinds,['customer']);
  assert.equal((await db.query("select has_function_privilege('authenticated','project_budget_live.report_kinds(uuid,bigint[])','execute') v")).rows[0].v,false);
  // Compare all old/new permission decisions for every fixture actor, company,
  // department set, role and leaf, including invalid/empty inputs.
  const snapshot=async()=>{
   const out=[];
   for(const n of [1,2,3,4]){
    await actor(n);
    out.push((await db.query(`select project_budget_live.available_report_kinds() available`)).rows);
    for(const c of [co,other,null]){
     for(const deps of [[1],[2],[3],[1,2],[1,1],[],[null],null]){
      out.push((await db.query('select project_budget_live.report_kinds($1,$2) kinds',[c,deps])).rows);
     }
     out.push((await db.query(`select d,r,p,project_budget_live.workflow_role_allowed($1,d,r,p) ok from unnest(array[1,2,3,null]::bigint[]) d cross join (values ('entry','edit'),('approver','approve'),('report','customer_comparison'),('report','company_comparison'),('report','read'),('report','export'),('bogus','invalid')) v(r,p) order by d,r,p`,[c])).rows);
    }
    out.push(await states());
   }
   return out;
  };
  await db.exec('revoke all on function project_budget_live.workflow_role_allowed(uuid,bigint,text,text) from public,anon,authenticated');
  const old=await snapshot();
  await db.exec(fs.readFileSync(path.join(__dirname,'../supabase/migrations/20261220194500_budget_permission_read_timeout.sql'),'utf8'));
  assert.deepEqual(await snapshot(),old);
  for(const signature of ['workflow_role_allowed(uuid,bigint,text,text)','report_kinds(uuid,bigint[])','available_report_kinds()']){
    for(const role of ['anon','authenticated']){
      assert.equal((await db.query("select has_function_privilege($1,$2,'execute') v",[role,'project_budget_live.'+signature])).rows[0].v,false);
    }
  }
  await db.exec("alter table project_budget_live.budgets add column created_by uuid");
  await db.query("update project_budget_live.budgets set created_by=$1 where id=$2",[uid(3),uid(101)]);
  await db.query("update project_budget_live.budgets set created_by=$1 where id=$2",[uid(4),uid(104)]);
  // A separate same-department budget created by another user is visible under entry permission, but not owned.
  await db.query("insert into project_budget_live.budgets(id,workflow_company_id,department_ids,workflow_owner_department_id,stage,reference_order_id,created_by) values($1,$2,array[1]::bigint[],1,'draft',10,$3)",[uid(105),co,uid(4)]);
  await db.exec(fs.readFileSync(path.join(__dirname,'../supabase/migrations/20261220212500_budget_own_creator_summary.sql'),'utf8'));
  await actor(3);st=await states();assert.equal(st[0].mayViewOwnBudgetSummary,true);assert.equal(st[4].mayViewOwnBudgetSummary,false);assert.equal(st[4].mayView,true);
  assert.deepEqual(st[0].mayViewReportKinds,['customer']);assert.deepEqual(st[4].mayViewReportKinds,['customer']);
  await actor(4);st=await states();assert.equal(st[4].mayViewOwnBudgetSummary,false); // no entry assignment
  await grant(4,co,1,'entry','edit');st=await states();assert.equal(st[0].mayViewOwnBudgetSummary,false);assert.equal(st[4].mayViewOwnBudgetSummary,true);
  await actor(2);st=await states();assert.equal(st[0].mayViewOwnBudgetSummary,false);assert.deepEqual(st[0].mayViewReportKinds,kinds);
    console.log('PASS: legacy grants, independently selectable scopes, scoped finance exception, operational isolation, and refused unauthorized consolidation');
 }finally{await db.close()}
})().catch(e=>{console.error(e);process.exit(1)});
