const assert=require('node:assert/strict');
const fs=require('node:fs');
const path=require('node:path');
const {PGlite}=require('@electric-sql/pglite');
const id=n=>`00000000-0000-4000-8000-${String(n).padStart(12,'0')}`;
(async()=>{
  const db=new PGlite();
  try {
    await db.exec(`
      create role anon; create role authenticated;
      create schema pras_private; create schema budget_v2; create schema auth;
      create table pras_private.companies(id uuid primary key);
      create table pras_private.departments(id bigint primary key,name text);
      create table pras_private.projects(id bigint primary key,status text,name text);
      create table budget_v2.members(user_id uuid primary key,active boolean,removed_at timestamptz);
      create table pras_private.central_effective(member uuid,company_id uuid,department_id text,portal text,path text);
      create function auth.uid() returns uuid language sql stable as $$ select nullif(current_setting('test.actor',true),'')::uuid $$;
      create function public.budget_v2_pras_access() returns boolean language sql stable as $$ select true $$;
      create function pras_private.review_mfa_ok() returns boolean language sql stable as $$ select current_setting('test.mfa',true)='yes' $$;
      insert into pras_private.companies values('${id(1)}'),('${id(2)}');
      insert into pras_private.departments values(10,'Purchasing'),(11,'Fabrication'),(20,'Other');
      insert into pras_private.projects values(30,'active','Allowed Project'),(31,'cancelled','Cancelled Project');
      insert into budget_v2.members values('${id(3)}',true,null);
      insert into pras_private.central_effective values
        ('${id(3)}','${id(1)}','10','pras','${id(1)}/10/pras/creator/add');
      select set_config('test.actor','${id(3)}',false),set_config('test.mfa','yes',false);
    `);
    await db.exec(fs.readFileSync(path.join(__dirname,'../supabase/migrations/20261218235000_pras_native_department_budgets.sql'),'utf8'));
    await db.exec(`
      insert into pras_private.payment_company_departments values
        ('${id(1)}',10,true),('${id(1)}',11,true),('${id(1)}',20,true),('${id(2)}',11,true);
      insert into pras_private.payment_company_projects values('${id(1)}',11,30),('${id(1)}',11,31);
      insert into pras_private.payment_filing_delegations(member,company_id,origin_department_id,charged_department_id,project_id)
        values('${id(3)}','${id(1)}',10,11,30),('${id(3)}','${id(1)}',10,11,31);
      insert into pras_private.department_payment_budgets(id,company_id,department_id,project_id,kind,period,approved_sar,approved_reference) values
        ('${id(20)}','${id(1)}',11,30,'operating','2026-12-01',100,'PRJ'),
        ('${id(21)}','${id(1)}',11,null,'operating','2026-12-01',50,'OH'),
        ('${id(22)}','${id(1)}',11,null,'payroll','2026-12-01',500,'SAL'),
        ('${id(23)}','${id(2)}',11,null,'operating','2026-12-01',700,'OTHER');
      insert into pras_private.department_payment_budget_allocations values
        ('${id(40)}','${id(20)}',20,'reserved'),('${id(41)}','${id(20)}',30,'posted'),
        ('${id(42)}','${id(20)}',70,'released'),('${id(43)}','${id(21)}',80,'posted');
    `);
    const v=async(sql,args)=>(await db.query(sql,args)).rows[0].value;
    const allowed=(co,orig,dep,project,action)=>v(
      'select pras_private.may_file_department_payment($1,$2,$3,$4,$5) as value',[co,orig,dep,project,action]);
    assert.equal(await allowed(id(1),10,10,null,'add'),true);
    assert.equal(await allowed(id(1),10,11,30,'add'),true);
    assert.equal(await allowed(id(1),10,11,null,'add'),false);
    assert.equal(await allowed(id(1),10,11,31,'add'),false);
    assert.equal(await allowed(id(1),10,11,30,'edit'),false);
    assert.equal(await allowed(id(1),10,11,30,'read'),false);
    assert.equal(await allowed(id(1),10,11,30,'approve'),false);
    assert.equal(await allowed(id(2),10,11,30,'add'),false);
    const options=(company,origin)=>v('select public.budget_v2_pras_native_filing_choices($1,$2) as value',[company,origin]);
    await db.exec('set role authenticated');
    assert.deepEqual(await options(id(1),10),[
      {department_id:'11',department_name:'Fabrication', can_add_without_project:false,projects:[{id:'30',name:'Allowed Project'}]},
      {department_id:'10',department_name:'Purchasing', can_add_without_project:true,projects:[]}
    ]);
    assert.deepEqual(await options(id(1),11),[]);
    assert.deepEqual(await options(id(2),10),[]);
    await db.exec('reset role');
    const budget=(co,dep,project,kind,req,amount)=>v(
      'select pras_private.native_payment_budget_advisory($1,$2,$3,$4,$5,$6,$7) as value',[co,dep,project,kind,'2026-12-01',req,amount]);
    assert.deepEqual(await budget(id(1),11,30,'operating',id(40),'80.00'),
      {state:'over_budget',available_sar:'70.00',shortfall_sar:'10.00'});
    assert.equal((await budget(id(1),11,null,'operating',null,'20.00')).available_sar,'0');
    assert.equal((await budget(id(1),11,null,'payroll',null,'50.00')).available_sar,'500.00');
    assert.equal((await budget(id(1),20,null,'operating',null,'20.00')).state,'missing_budget');
    assert.equal((await budget(id(2),11,null,'operating',null,'20.00')).available_sar,'700.00');
    assert.equal(await v("select has_function_privilege('authenticated','pras_private.native_payment_budget_advisory(uuid,bigint,bigint,text,date,uuid,numeric)','execute') as value"),false);
    assert.equal(await v("select to_regclass('pras_private.cost_centers') is null as value"),true);
    console.log('PASS PRAS native department/project/payroll model without a cost center schema, with isolated filing scope and advisory math');
  } finally {await db.close();}
})().catch(e=>{console.error(e);process.exitCode=1;});
