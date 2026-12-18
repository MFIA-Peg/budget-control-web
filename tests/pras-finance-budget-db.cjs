const assert = require('node:assert/strict');
const path = require('node:path');
const fs = require('node:fs');
const {PGlite} = require('@electric-sql/pglite');
const here=name=>path.join(__dirname,'..',name);
const read=name=>fs.readFileSync(here(name),'utf8');
const id=n=>'00000000-0000-0000-0000-'+String(n).padStart(12,'0');
const [company,other,admin,worker,request1,request2]=[1,2,3,4,5,6].map(id);
async function postgres() {
  const db=await PGlite.create();
  try {
    await db.exec(`
      set check_function_bodies=off;
      create role anon; create role authenticated;
      create schema auth; create schema budget_v2; create schema pras_private;
      create function auth.uid() returns uuid language sql stable as \$\$ select nullif(current_setting('test.actor',true),'')::uuid \$\$;
      create table budget_v2.members(user_id uuid primary key,active boolean,removed_at timestamptz,system_admin boolean);
      create table pras_private.companies(id uuid primary key,name text);
      create table pras_private.departments(id bigint primary key,name text);
      create table pras_private.projects(id bigint primary key,name text,status text);
      create function pras_private.require_admin() returns void language plpgsql as \$\$
        begin if auth.uid() is distinct from '${admin}'::uuid then raise exception 'Admin required' using errcode='42501';end if;end;\$\$;
      create function pras_private.recent_review_totp() returns boolean language sql stable as \$\$ select true \$\$;
      insert into pras_private.companies values ('${company}','PEG'),('${other}','Other');
      insert into budget_v2.members values ('${worker}',true,null,false),('${admin}',true,null,true);
      create table pras_private.central_effective(company_id uuid,department_id text,member uuid,portal text,path text);
      create function public.budget_v2_pras_access() returns boolean language sql as 'select true';
      create function pras_private.review_mfa_ok() returns boolean language sql as 'select coalesce(current_setting(''test.mfa'',true),'''') <> ''off''';
      insert into pras_private.departments values (1,'Finance'),(2,'Fabrication'),(3,'Another Company'),(4,'Disabled Department');
      insert into pras_private.projects values (12,'Production Project','active'),(13,'Closed Project','closed'),(14,'Other Company Project','active');
    `);
    for (const migration of ['20261218235000_pras_native_department_budgets.sql','20261219001000_pras_native_budget_admin.sql'])
      await db.exec(read('supabase/migrations/'+migration));
    await db.exec(read('supabase/migrations/20261219012200_pras_finance_budget_plans.sql'));
    await db.exec(`
      insert into pras_private.payment_company_departments values
        ('${company}',1,true),('${company}',2,true),('${company}',4,false),('${other}',3,true);
      insert into pras_private.payment_company_projects values ('${company}',2,12),('${company}',2,13),('${other}',3,14);
      select set_config('test.actor','${worker}',false);
    `);
    const one=async(sql,args=[]) => (await db.query(sql,args)).rows[0].result;
    const dir=()=>one('select public.budget_v2_pras_native_budget_directory($1) result',[company]);
    await assert.rejects(dir(),{code:'42501'});
    await db.query("select set_config('test.actor',$1,false)",[admin]);
    await db.exec(`insert into pras_private.central_effective values
        ('${company}','1','${worker}','pras','${company}/1/pras/finance/approve'),
        ('${company}','2','${worker}','pras','${company}/2/pras/finance/approve'),
        ('${company}','1','${admin}','pras','${company}/1/pras/finance/approve');`);
    await assert.rejects(dir(),{code:'42501'});
    await db.query("select set_config('test.actor',$1,false)",[worker]);
    await db.exec("set test.mfa='off'");
    await assert.rejects(dir(),{code:'42501'});
    await db.exec("set test.mfa='on'");
    assert.deepEqual(await one('select public.budget_v2_pras_native_budget_companies() result'),[{id:company,name:'PEG'}]);
    assert.deepEqual(await dir(),[{id:'2',name:'Fabrication',projects:[{id:'12',name:'Production Project'}]},{id:'1',name:'Finance',projects:[]}]);
    const view=(dept,project=null,kind='operating',org=company)=>one(
      'select public.budget_v2_pras_native_budget_plan($1,$2,$3,$4,$5) result',[org,dept,project,kind,'2027-01-01']);
    const save=(dept,project,kind,amount,reference,version,period='2027-01-01')=>one(
      'select public.budget_v2_pras_save_native_budget_plan($1,$2,$3,$4,$5,$6,$7,$8) result',[company,dept,project,kind,period,amount,reference,version]);
    assert.deepEqual(await view(1),{state:'missing_budget',approved_sar:null,approved_reference:null,version:null,
      spent_sar:'0',reserved_sar:'0',available_sar:null,shortfall_sar:null});
    await assert.rejects(view(3),{code:'42501'});
    await assert.rejects(view(3,null,'operating',other),{code:'42501'});
    await assert.rejects(view(2,14),{code:'22023'});
    await assert.rejects(view(2,13),{code:'22023'});
    await assert.rejects(view(2,12,'payroll'),{code:'22023'});
    await assert.rejects(save(1,null,'operating','1.009','B1',null),{code:'22023'});
    await assert.rejects(save(1,null,'operating','1.00','B1',null,'2027-01-02'),{code:'22023'});
    await assert.rejects(save(1,null,'operating','0.00','',null),{code:'22023'});
    await db.exec(`
      insert into pras_private.department_payment_budgets(company_id,department_id,kind,period) values ('${company}',1,'operating','2027-01-01');
      insert into pras_private.department_payment_budget_allocations(request_id,budget_id,amount_sar,state)
        select '${request1}'::uuid,id,8,'posted' from pras_private.department_payment_budgets
        union all select '${request2}'::uuid,id,2,'reserved' from pras_private.department_payment_budgets;
    `);
    assert.equal((await view(1)).approved_sar,null);
    assert.equal((await view(1)).spent_sar,'8.00');
    assert.equal(await save(1,null,'operating','0.00','ZERO',null),1);
    const zero=await view(1);
    assert.equal(zero.state,'approved');
    assert.equal(zero.approved_sar,'0.00');
    assert.equal(zero.reserved_sar,'2.00');
    assert.equal(zero.shortfall_sar,'10.00');
    await assert.rejects(save(1,null,'operating','30.00','STALE',null),{code:'P0001'});
    assert.equal(await save(1,null,'operating','30.00','  B2 ',1),2);
    assert.equal(await save(1,null,'operating','30.00','B2',2),2);
    assert.equal((await view(1)).available_sar,'20.00');
    assert.equal(await save(1,null,'payroll','1000.00','PAY',null),1);
    assert.equal(await save(2,12,'operating','10000.00','PROJECT',null),1);
    assert.equal((await view(1,null,'payroll')).approved_sar,'1000.00');
    assert.equal((await view(2,12)).approved_sar,'10000.00');
    assert.equal((await view(2)).state,'missing_budget');
    const audit=(await db.query(`select actor_id,approval_version,approved_sar::text,previous_approved_sar::text,
      previous_reference,approved_reference from pras_private.native_payment_budget_approval_events order by id`)).rows;
    assert.equal(audit.length,4);
    assert.deepEqual(audit[1],{actor_id:worker,approval_version:2,approved_sar:'30.00',
      previous_approved_sar:'0.00',previous_reference:'ZERO',approved_reference:'B2'});
    console.log('PASS native budget PostgreSQL verified finance scope, missing vs zero, independent payroll/project, exposure, stale saves and audited revisions');
  } finally {await db.close();}
}

postgres().catch(e=>{console.error(e);process.exitCode=1});
