const assert=require('node:assert/strict');
const fs=require('node:fs');
const path=require('node:path');
const {PGlite}=require('@electric-sql/pglite');
const file=name=>path.join(__dirname,'..',name);
const read=name=>fs.readFileSync(file(name),'utf8');
const id=n=>'00000000-0000-0000-0000-'+String(n).padStart(12,'0');
const [company,other,admin,eligible,expired,outsider]=[1,2,3,4,5,6].map(id);
async function postgres(){
  const db=await PGlite.create();
  try{
    await db.exec(`
      set check_function_bodies=off;
      create role anon; create role authenticated;
      create schema auth; create schema budget_v2; create schema pras_private;
      create function auth.uid() returns uuid language sql stable as \$\$select nullif(current_setting('test.actor',true),'')::uuid\$\$;
      create table budget_v2.members(user_id uuid primary key,display_name text,active boolean default true,system_admin boolean default false,removed_at timestamptz);
      create table budget_v2.pras_portal_access(user_id uuid primary key);
      create table pras_private.companies(id uuid primary key);
      create table pras_private.departments(id bigint primary key,name text);
      create table pras_private.projects(id bigint primary key,name text,status text);
      create table pras_private.central_effective(member uuid,company_id uuid,department_id text,portal text,path text);
      create function public.budget_v2_pras_access() returns boolean language sql stable as \$\$ select true \$\$;
      create function pras_private.review_mfa_ok() returns boolean language sql stable as \$\$ select true \$\$;
      create function pras_private.require_admin() returns void language plpgsql as \$\$
      begin if auth.uid() is distinct from '${admin}'::uuid then raise exception 'Admin required' using errcode='42501';end if;end;\$\$;
      create function pras_private.recent_review_totp() returns boolean language sql stable as \$\$select true\$\$;
      insert into pras_private.companies values ('${company}'),('${other}');
      insert into pras_private.departments values (1,'Purchasing'),(2,'Fabrication'),(3,'Other Company');
      insert into pras_private.projects values (11,'Bridge','active'),(12,'Retired','completed'),(13,'Other Project','active');
      insert into budget_v2.members(user_id,display_name) values
        ('${admin}','Administrator'),('${eligible}','Eligible'),('${expired}','No Central Creator'),('${outsider}','Other Company');
      insert into budget_v2.pras_portal_access values ('${eligible}'),('${outsider}');
      insert into pras_private.central_effective
        select member::uuid,cid::uuid,dept,'pras',cid||'/'||dept||'/pras/creator/add' from (values
          ('${eligible}','${company}','1'),('${outsider}','${other}','3')) t(member,cid,dept);
    `);
    for(const name of ['20261218235000_pras_native_department_budgets.sql','20261219008500_pras_native_filing_delegation_admin.sql'])
      await db.exec(read('supabase/migrations/'+name));
    await db.exec(`
      insert into pras_private.payment_company_departments values ('${company}',1,true),('${company}',2,true),('${other}',3,true);
      insert into pras_private.payment_company_projects values ('${company}',2,11),('${company}',2,12),('${other}',3,13);
    `);
    const one=async(sql,args=[]) => (await db.query(sql,args)).rows[0].result;
    const who=actor=>db.query("select set_config('test.actor',$1,false)",[actor]);
    const directory=org=>one('select public.budget_v2_pras_native_filing_delegation_directory($1) result',[org]);
    const change=(member=eligible,org=company,origin=1,target=2,project=null,action='grant',expected=null)=>one(
      'select public.budget_v2_pras_set_native_filing_delegation($1,$2,$3,$4,$5,$6,$7) result',[org,member,origin,target,project,action,expected]);
    const canFile=(project)=>one("select pras_private.may_file_department_payment($1,1,2,$2,'add') result",[company,project]);
    await who(outsider);
    await assert.rejects(directory(company),{code:'42501'});
    await assert.rejects(change(),{code:'42501'});
    await who(admin);
    const d=await directory(company);
    assert.deepEqual(d.departments.find(x=>x.id==='1').employees,[{id:eligible,name:'Eligible'}]);
    assert.deepEqual(d.departments.find(x=>x.id==='2').projects,[{id:'11',name:'Bridge'}]);
    assert.deepEqual(d.delegations,[]);
    await assert.rejects(change(expired),{code:'42501'});
    await assert.rejects(change(outsider),{code:'42501'});
    await assert.rejects(change(eligible,company,1,1),{code:'22023'});
    await assert.rejects(change(eligible,company,1,3),{code:'22023'});
    await assert.rejects(change(eligible,company,1,2,13),{code:'22023'});
    await assert.rejects(change(eligible,company,1,2,12),{code:'22023'});
    const first=await change();
    await assert.rejects(change(),{code:'P0001'});
    await who(eligible);
    assert.equal(await canFile(null),true);
    assert.equal(await canFile(11),false);
    await who(admin);
    const projectGrant=await change(eligible,company,1,2,11);
    await who(eligible);
    assert.equal(await canFile(11),true);
    assert.equal((await db.query("select from pras_private.central_effective where member=$1 and department_id='2'",[eligible])).rows.length,0);
    await who(admin);
    await assert.rejects(change(eligible,company,1,2,null,'revoke',projectGrant),{code:'P0001'});
    assert.equal(await change(eligible,company,1,2,null,'revoke',first),first);
    const second=await change();
    assert.notEqual(second,first);
    await assert.rejects(change(eligible,company,1,2,null,'revoke',first),{code:'P0001'});
    await db.query('delete from budget_v2.pras_portal_access where user_id=$1',[eligible]);
    assert.ok((await directory(company)).delegations.every(row=>row.eligible===true));
    await db.query("delete from pras_private.central_effective where member=$1 and portal='pras'",[eligible]);
    assert.ok((await directory(company)).delegations.every(row=>row.eligible===false));
    assert.equal(await change(eligible,company,1,2,11,'revoke',projectGrant),projectGrant);
    assert.deepEqual((await directory(other)).delegations,[]);
    const audit=(await db.query('select operation,actor_id from pras_private.native_filing_delegation_events order by id')).rows;
    assert.deepEqual(audit.map(x=>x.operation),['granted','granted','revoked','granted','revoked']);
    assert.ok(audit.every(x=>x.actor_id===admin));
    console.log('PASS PostgreSQL same-company exact grant, owner creator rights only, expired revocation, ABA prevention and append-only audit');
  }finally{await db.close();}
}
async function chromiumTest(){
  const {chromium}=require('playwright');
  const pkg=process.env.CHROMIUM_EXECUTABLE?null:(await import(require.resolve('@sparticuz/chromium'))).default;
  const browser=await chromium.launch({headless:true,executablePath:process.env.CHROMIUM_EXECUTABLE||await pkg.executablePath(),args:pkg?.args||[]});
  try{
    const page=await browser.newPage();page.setDefaultTimeout(6000);
    await page.route('**/*',r=>r.abort());
    await page.setContent(read('payments-management.html').replace(/<script\b[^>]*>[\s\S]*?<\/script>/gi,'').replace(/<link\b[^>]*>/gi,''));
    await page.addScriptTag({path:file('pras-native-filing-admin.js')});
    await page.evaluate(()=>{
      const $=selector=>document.querySelector(selector);
      const panel=$('#pras-native-filing-admin');
      for(let el=panel.parentElement;el;el=el.parentElement)el.hidden=false;
      let grants=[];
      window.calls=[];
      const departments=[{id:'1',name:'Purchasing',employees:[{id:'employee',name:'Buyer'}],projects:[]},
        {id:'2',name:'Fabrication',employees:[],projects:[{id:'11',name:'Bridge'}]}];
      const rpc=async(name,args)=>{
        window.calls.push([name,args]);
        if(name==='native_filing_delegation_directory')return {departments,delegations:grants};
        if(name==='set_native_filing_delegation'){
          grants=args.p_action==='grant'?[{id:'42',member:'employee',name:'Buyer',origin_id:'1',origin:'Purchasing',
            department_id:'2',department:'Fabrication',project_id:'11',project:'Bridge',eligible:true}]:[];
          return '42';
        }
        throw Error(name);
      };
      const feedback=(selector,text)=>{$(selector).textContent=text;};
      const fillSelect=(select,rows,placeholder,current)=>{
        select.replaceChildren(new Option(placeholder,''),...rows.map(([key,label])=>new Option(label,key)));
        select.value=current||'';if(select.selectedIndex<0)select.value='';
      };
      const section=window.createPrasNativeFilingAdmin({rpc,feedback,fillSelect});
      section.configure({administrator:false,companies:[]});
      window.nonAdminHidden=panel.hidden;
      section.configure({administrator:true,companies:[{id:'peg',name:'Power Energy',code:'PEG'}]});
      panel.open=true;
    });
    assert.equal(await page.evaluate(()=>window.nonAdminHidden),true);
    const form=page.locator('#pras-filing-admin-form');
    await page.getByText('No existing cross-department filing grants.').waitFor();
    await form.getByLabel('Employee').selectOption('employee');
    await form.getByLabel('Charged Department').selectOption('2');
    await form.getByLabel('Project (optional)').selectOption('11');
    await form.getByRole('button',{name:'Grant Filing Only'}).click();
    await page.getByText('Filing permission granted.').waitFor();
    const grant=await page.evaluate(()=>window.calls.find(([name])=>name==='set_native_filing_delegation')[1]);
    assert.deepEqual(grant,{p_company:'peg',p_member:'employee',p_origin:'1',p_department:'2',p_project:'11',p_action:'grant',p_expected_id:null});
    page.once('dialog',dialog=>dialog.accept());
    await page.getByRole('button',{name:'Revoke Filing: Buyer · Purchasing · Fabrication · Bridge'}).click();
    await page.getByText('Filing permission revoked.').waitFor();
    const revoke=await page.evaluate(()=>window.calls.find(([name,value])=>name==='set_native_filing_delegation'&&value.p_action==='revoke')[1]);
    assert.equal(revoke.p_expected_id,'42');
    await page.locator('#pras-heading').evaluate(node=>node.lang='ar');
    await page.getByText('صلاحية الإنشاء لأقسام أخرى').waitFor();
    console.log('PASS Chromium same-company named employee/project grant, exact confirmed revoke and Arabic setup');
  }finally{await browser.close();}
}
(async()=>{await postgres();if(process.env.TEST_BROWSER==='1')await chromiumTest();})()
  .catch(error=>{console.error(error);process.exitCode=1;});
