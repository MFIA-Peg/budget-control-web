const assert=require('node:assert/strict');
const fs=require('node:fs');
const path=require('node:path');
const {PGlite}=require('@electric-sql/pglite');
const id=n=>`00000000-0000-4000-8000-${String(n).padStart(12,'0')}`;
const migration=name=>fs.readFileSync(path.join(__dirname,'../supabase/migrations/',name),'utf8');
(async()=>{
  const db=new PGlite();
  try{
    await db.exec(`
      create role anon; create role authenticated;
      create schema auth; create schema pras_private; create schema budget_v2;
      create table budget_v2.members(user_id uuid primary key,display_name text,active boolean,removed_at timestamptz,system_admin boolean);
      create table budget_v2.pras_portal_access(user_id uuid primary key);
      create table pras_private.companies(id uuid primary key,name text);
      create table pras_private.departments(id bigint primary key,name text);
      create table pras_private.payment_company_departments(company_id uuid,department_id bigint,active boolean);
      create table pras_private.legacy_dimensions(company_id uuid,company text,department_id text,department text);
      create table pras_private.treasury_accounts(company_id uuid,status text);
      create table pras_private.payment_approval_policy_events(company_id uuid);
      create table pras_private.central_nodes(member uuid,path text);
      create view pras_private.central_centers as select * from pras_private.legacy_dimensions;
      create function auth.uid() returns uuid language sql stable as $$ select '${id(99)}'::uuid $$;
      create function pras_private.require_admin() returns void language sql as $$ select $$;
      create function pras_private.require_functional_admin() returns void language sql as $$ select $$;
      insert into budget_v2.members values('${id(3)}','Employee',true,null,false);
      insert into budget_v2.pras_portal_access values('${id(3)}');
      insert into pras_private.companies values('${id(1)}','Test');
      insert into pras_private.departments values(10,'Native'),(11,'Legacy'),(12,'Inactive'),(13,'Both');
      insert into pras_private.payment_company_departments values
        ('${id(1)}',10,true),('${id(1)}',12,false),('${id(1)}',13,true);
      insert into pras_private.legacy_dimensions values ('${id(1)}','Test','11','Legacy'),('${id(1)}','Test','13','Both');
    `);
    const old=migration('20261218200000_pras_onboarding_only.sql');
    const catalog=old.match(/^create function pras_private\.central_catalog\([\s\S]*?^\$\$;$/m);
    const view=old.match(/^create view pras_private\.central_paths as[\s\S]*?(?=^revoke all on)/m);
    assert.ok(catalog&&view);
    await db.exec(catalog[0]+view[0]);
    const paths=async(dept)=>(await db.query("select path from pras_private.central_paths where path like $1 order by path",[id(1)+'/'+dept+'/%'])).rows.map(x=>x.path);
    const legacyBefore=(await paths(11)).filter(p=>!p.includes('/pras'));
    const bothBefore=(await paths(13)).filter(p=>!p.includes('/pras'));
    assert.ok(legacyBefore.length>0);
    await db.exec(migration('20261219003000_pras_native_central_scope.sql'));
    assert.deepEqual(await paths(11),legacyBefore);
    assert.deepEqual((await paths(13)).filter(p=>!p.includes('/pras')),bothBefore);
    const native=await paths(10);
    assert.ok(native.length>0 && native.every(p=>p.includes('/pras')));
    assert.deepEqual(await paths(12),[]);
    const tree=(await db.query('select public.budget_v2_tree_read($1) as data',[id(3)])).rows[0].data;
    const byDept=Object.fromEntries(tree.centers.map(x=>[x.department_id,x.portals]));
    assert.deepEqual(byDept,{'10':['pras'],'11':['budget','pricing'],'13':['budget','pras','pricing']});
    const status=(await db.query('select public.budget_v2_pras_onboarding_status() as data')).rows[0].data[0];
    assert.equal(status.departments,true);
    assert.equal(Object.hasOwn(status,'budgets'),false);
    console.log('PASS native PRAS permission paths and onboarding independent of cost-center records; Budget and Pricing paths unchanged');
  }finally{await db.close();}
})().catch(e=>{console.error(e);process.exitCode=1;});
