const assert=require('node:assert/strict');
const fs=require('node:fs');
const path=require('node:path');
const {PGlite}=require('@electric-sql/pglite');
const file=name=>path.join(__dirname,'..',name);
const read=name=>fs.readFileSync(file(name),'utf8');
const id=n=>'00000000-0000-0000-0000-'+String(n).padStart(12,'0');
const [company,other,admin,worker]=[1,2,3,4].map(id);
async function pg(){
  const db=await PGlite.create();
  try {
    await db.exec(`
      set check_function_bodies=off;
      create role anon; create role authenticated;
      create schema auth; create schema budget_v2; create schema pras_private;
      create function auth.uid() returns uuid language sql stable as \$\$ select nullif(current_setting('test.actor',true),'')::uuid \$\$;
      create table budget_v2.members(user_id uuid primary key);
      create table pras_private.companies(id uuid primary key);
      create table pras_private.departments(id bigint primary key,name text);
      create table pras_private.projects(id bigint primary key,name text,status text,department_id bigint references pras_private.departments(id));
      create table pras_private.project_departments(project_id bigint,department_id bigint);
      create function pras_private.require_admin() returns void language plpgsql as \$\$
        begin if auth.uid() is distinct from '${admin}'::uuid then raise exception 'Admin required' using errcode='42501';end if;end;\$\$;
      create function pras_private.recent_review_totp() returns boolean language sql stable as \$\$ select true \$\$;
      insert into pras_private.companies values ('${company}'),('${other}');
      insert into pras_private.departments values (1,'Finance'),(2,'Fabrication'),(3,'Service');
      insert into pras_private.projects values (11,'Production Project','active',2),
        (12,'Completed Work','completed',2),(13,'Joint Project','planned',3),(14,'Other Company Project','active',2);
      insert into pras_private.project_departments values (13,2);
    `);
    for (const name of ['20261218235000_pras_native_department_budgets.sql','20261219004000_pras_native_organization_admin.sql'])
      await db.exec(read('supabase/migrations/'+name));
    await db.exec(`
      insert into pras_private.payment_company_departments values ('${company}',1,false),('${other}',2,true);
      insert into pras_private.payment_company_projects values ('${other}',2,14);
      select set_config('test.actor','${worker}',false);
    `);
    const one=async(sql,args=[]) => (await db.query(sql,args)).rows[0].result;
    const dir=async org=>one('select public.budget_v2_pras_native_organization_directory($1) result',[org]);
    const save=async(org,dept,project)=>one('select public.budget_v2_pras_save_native_organization_membership($1,$2,$3) result',[org,dept,project]);
    await assert.rejects(dir(company),{code:'42501'});
    await assert.rejects(save(company,2,null),{code:'42501'});
    await db.query("select set_config('test.actor',$1,false)",[admin]);
    assert.deepEqual((await dir(company)).linked_departments,[{id:'1',name:'Finance',active:false}]);
    await assert.rejects(save(company,2,11),{code:'22023'});
    assert.equal(await save(company,1,null),true);
    assert.equal(await save(company,2,null),true);
    assert.equal(await save(company,2,null),false);
    assert.deepEqual((await dir(company)).project_choices,[
      {id:'13',name:'Joint Project',department_id:'2'},{id:'11',name:'Production Project',department_id:'2'}]);
    await assert.rejects(save(company,1,11),{code:'22023'});
    await assert.rejects(save(company,2,12),{code:'22023'});
    await assert.rejects(save(company,2,14),{code:'P0001'});
    assert.equal(await save(company,2,11),true);
    assert.equal(await save(company,2,11),false);
    assert.equal(await save(company,2,13),true);
    assert.deepEqual((await dir(company)).linked_projects.map(p=>p.id),['13','11']);
    assert.deepEqual((await dir(other)).linked_projects.map(p=>p.id),['14']);
    const audits=(await db.query('select actor_id,action from pras_private.native_payment_organization_events order by id')).rows;
    assert.deepEqual(audits.map(a=>a.action),['department_reactivated','department_added','project_added','project_added']);
    assert.ok(audits.every(a=>a.actor_id===admin));
    assert.equal((await db.query('select * from pras_private.payment_filing_delegations')).rows.length,0);
    assert.equal((await db.query('select * from pras_private.department_payment_budgets')).rows.length,0);
    console.log('PASS native company membership in isolated PostgreSQL: admin scope, explicit links, no grant side effects, historical preservation and audited idempotency');
  } finally {await db.close();}
}
async function chromiumTest(){
  const {chromium}=require('playwright');
  const pkg=process.env.CHROMIUM_EXECUTABLE?null:(await import(require.resolve('@sparticuz/chromium'))).default;
  const browser=await chromium.launch({headless:true,executablePath:process.env.CHROMIUM_EXECUTABLE||await pkg.executablePath(),args:pkg?.args||[]});
  try {
    const page=await browser.newPage();
    await page.route('**/*',r=>r.abort());
    await page.setContent(read('payments-management.html').replace(/<script\b[^>]*>[\s\S]*?<\/script>/gi,'').replace(/<link\b[^>]*>/gi,''));
    await page.addScriptTag({path:file('pras-native-organization-admin.js')});
    await page.evaluate(()=>{
      const $=selector=>document.querySelector(selector);
      window.calls=[];
      const state={department_choices:[{id:'2',name:'Fabrication'}],linked_departments:[],linked_projects:[],project_choices:[]};
      const rpc=async(name,args)=>{
        window.calls.push([name,args]);
        if(name==='native_organization_directory') return structuredClone(state);
        if(name==='save_native_organization_membership'){
          if(args.p_project){
            state.linked_projects=[{id:'11',name:'Bridge',department_id:'2',department:'Fabrication',status:'active',department_active:true}];
            state.project_choices=[];
          }else{
            state.department_choices=[];state.linked_departments=[{id:'2',name:'Fabrication',active:true}];
            state.project_choices=[{id:'11',name:'Bridge',department_id:'2'}];
          }
          return true;
        }
        throw new Error(name);
      };
      const feedback=(selector,t)=>{$(selector).textContent=t;};
      const fillSelect=(selector,rows,placeholder,value)=>{
        selector.replaceChildren(new Option(placeholder,''),...rows.map(([key,label])=>new Option(label,key)));
        selector.value=value||'';if(selector.selectedIndex<0)selector.value='';
      };
      const panel=$('#pras-native-organization');
      for(let parent=panel.parentElement;parent;parent=parent.parentElement)parent.hidden=false;
      window.organization=window.createPrasNativeOrganizationAdmin({rpc,feedback,fillSelect,refreshWorkspace:async()=>{}});
      organization.configure({administrator:false,companies:[]});
      window.nonAdminHidden=panel.hidden;
      organization.configure({administrator:true,companies:[{id:'peg',name:'Power Energy',code:'PEG'}]});
      panel.open=true;
    });
    assert.equal(await page.evaluate(()=>window.nonAdminHidden),true);
    const panel=page.locator('#pras-native-organization');
    const department=page.locator('#pras-native-organization-department-form');
    const project=page.locator('#pras-native-organization-project-form');
    await panel.getByText('No departments are configured for this company.').waitFor();
    assert.equal(await project.getByRole('button',{name:'Add Project'}).isDisabled(),true);
    await department.getByLabel('Department').selectOption('2');
    await department.getByRole('button',{name:'Add Department'}).click();
    await panel.getByText('Department added to the selected company.').waitFor();
    await project.getByLabel('Department').selectOption('2');
    await project.getByLabel('Project').selectOption('11');
    await project.getByRole('button',{name:'Add Project'}).click();
    await panel.getByText('Bridge · Fabrication · Active').waitFor();
    assert.deepEqual(await page.evaluate(()=>window.calls.filter(([f])=>f==='save_native_organization_membership').map(x=>x[1])),[
      {p_company:'peg',p_department:'2',p_project:null},{p_company:'peg',p_department:'2',p_project:'11'}]);
    await page.locator('#pras-heading').evaluate(node=>{node.lang='ar';});
    await panel.getByText('أقسام ومشاريع الشركة').waitFor();
    assert.equal(await page.locator('#project-cost-centers').count(),0);
    console.log('PASS Chromium organization setup for department without project, explicit project attach and Arabic UI');
  } finally {await browser.close();}
}
(async()=>{await pg();if(process.env.TEST_BROWSER==='1')await chromiumTest();})()
  .catch(error=>{console.error(error);process.exitCode=1;});
