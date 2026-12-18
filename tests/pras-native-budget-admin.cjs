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
      create table budget_v2.members(user_id uuid primary key);
      create table pras_private.companies(id uuid primary key);
      create table pras_private.departments(id bigint primary key,name text);
      create table pras_private.projects(id bigint primary key,name text,status text);
      create function pras_private.require_admin() returns void language plpgsql as \$\$
        begin if auth.uid() is distinct from '${admin}'::uuid then raise exception 'Admin required' using errcode='42501';end if;end;\$\$;
      create function pras_private.recent_review_totp() returns boolean language sql stable as \$\$ select true \$\$;
      insert into pras_private.companies values ('${company}'),('${other}');
      insert into pras_private.departments values (1,'Finance'),(2,'Fabrication'),(3,'Another Company'),(4,'Disabled Department');
      insert into pras_private.projects values (12,'Production Project','active'),(13,'Closed Project','closed'),(14,'Other Company Project','active');
    `);
    for (const migration of ['20261218235000_pras_native_department_budgets.sql','20261219001000_pras_native_budget_admin.sql'])
      await db.exec(read('supabase/migrations/'+migration));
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
    assert.deepEqual(await dir(),[{id:'2',name:'Fabrication',projects:[{id:'12',name:'Production Project'}]},{id:'1',name:'Finance',projects:[]}]);
    const view=(dept,project=null,kind='operating',org=company)=>one(
      'select public.budget_v2_pras_native_budget_plan($1,$2,$3,$4,$5) result',[org,dept,project,kind,'2027-01-01']);
    const save=(dept,project,kind,amount,reference,version,period='2027-01-01')=>one(
      'select public.budget_v2_pras_save_native_budget_plan($1,$2,$3,$4,$5,$6,$7,$8) result',[company,dept,project,kind,period,amount,reference,version]);
    assert.deepEqual(await view(1),{state:'missing_budget',approved_sar:null,approved_reference:null,version:null,
      spent_sar:'0',reserved_sar:'0',available_sar:null,shortfall_sar:null});
    await assert.rejects(view(3),{code:'22023'});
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
    assert.deepEqual(audit[1],{actor_id:admin,approval_version:2,approved_sar:'30.00',
      previous_approved_sar:'0.00',previous_reference:'ZERO',approved_reference:'B2'});
    console.log('PASS native budget PostgreSQL admin scope, missing vs zero, independent payroll/project, exposure, stale saves and audited revisions');
  } finally {await db.close();}
}
async function browserTest() {
  const {chromium}=require('playwright');
  const pkg=process.env.CHROMIUM_EXECUTABLE?null:(await import(require.resolve('@sparticuz/chromium'))).default;
  const browser=await chromium.launch({headless:true,executablePath:process.env.CHROMIUM_EXECUTABLE||await pkg.executablePath(),args:pkg?.args||[]});
  try {
    const page=await browser.newPage();
    await page.route('**/*',r=>r.abort());
    await page.setContent(read('payments-management.html').replace(/<script\b[^>]*>[\s\S]*?<\/script>/gi,'').replace(/<link\b[^>]*>/gi,''));
    await page.addScriptTag({path:here('pras-native-budget-admin.js')});
    await page.evaluate(()=>{
      const $=s=>document.querySelector(s);
      const form=$('#payment-budget');
      for(let node=form;node;node=node.parentElement)node.hidden=false;
      form.open=true;
      window.calls=[];window.setConflict=false;
      let plan=null;
      const rpc=async(name,args)=>{
        window.calls.push([name,args]);
        if(name==='native_budget_directory') return args.p_company==='one' ? [{id:'2',name:'Fabrication',projects:[{id:'12',name:'Production Project'}]}] : [];
        if(name==='native_budget_plan') return plan ?? {state:'missing_budget',version:null,approved_sar:null,approved_reference:null,spent_sar:'0',reserved_sar:'0'};
        if(name==='save_native_budget_plan'){
          if(window.setConflict)throw new Error('Another user changed this budget. Reload the latest plan before saving.');
          plan={state:'approved',version:1,approved_sar:args.p_limit,approved_reference:args.p_source,available_sar:args.p_limit,reserved_sar:'0',spent_sar:'0'};
          return 1;
        }
        throw new Error(name);
      };
      const feedback=(s,m)=>{$(s).textContent=m;};
      const fillSelect=(select,rows,placeholder,current)=>{
        select.replaceChildren(new Option(placeholder,''),...rows.map(([key,label])=>new Option(label,key)));select.value=current||'';
        if(select.selectedIndex<0)select.value='';
      };
      window.budget=window.createPrasNativeBudgetAdmin({rpc,feedback,fillSelect});
      window.budget.setCompanies([{id:'one',name:'Power Energy',code:'PEG'},{id:'two',name:'Other',code:'OTHER'}]);
    });
    const form=page.locator('#payment-limit-form');
    await form.getByLabel('Company').selectOption('two');
    await page.getByText('No active PRAS departments').waitFor();
    await form.getByLabel('Company').selectOption('one');
    await form.getByLabel('Charge Department').selectOption('2');
    await form.getByLabel('Project (optional)').selectOption('12');
    await form.getByLabel('Budget Month').fill('2027-01');
    await page.getByText('This is not a zero budget.').waitFor();
    await form.getByLabel('Budget Category').selectOption('payroll');
    assert.equal(await form.getByLabel('Project (optional)').isDisabled(),true);
    await form.getByLabel('Approved Limit (SAR)').fill('0.00');
    await form.getByLabel('Approved Budget Reference').fill('APPROVED-REF');
    await form.getByRole('button',{name:'Save Approved Limit'}).click();
    await page.getByText('Approved budget saved.').waitFor();
    const payload=await page.evaluate(()=>window.calls.find(([name])=>name==='save_native_budget_plan')[1]);
    assert.deepEqual(payload,{p_company:'one',p_department:'2',p_project:null,p_kind:'payroll',p_period:'2027-01-01',
      p_limit:'0.00',p_source:'APPROVED-REF',p_version:null});
    await page.evaluate(()=>{window.setConflict=true;});
    await form.getByRole('button',{name:'Save Approved Limit'}).click();
    await page.getByText('Reload before saving.').waitFor();
    assert.equal(await form.getByRole('button',{name:'Save Approved Limit'}).isDisabled(),true);
    await page.locator('#pras-heading').evaluate(node=>{node.lang='ar';});
    await page.getByText('أعد التحميل قبل الحفظ.').waitFor();
    await form.getByRole('button',{name:'إعادة التحميل'}).click();
    await page.getByText('المتاح بالريال 0.00').waitFor();
    assert.equal(await form.getByText('Cost Center',{exact:true}).count(),0);
    console.log('PASS Chromium native budget form, no-scope state, payroll/project state, save conflict and Arabic UI');
  } finally {await browser.close();}
}
(async()=>{await postgres();if(process.env.TEST_BROWSER==='1')await browserTest();})()
  .catch(error=>{console.error(error);process.exitCode=1;});
