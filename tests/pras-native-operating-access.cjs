const assert=require('node:assert/strict');
const fs=require('node:fs');
const path=require('node:path');
const {PGlite}=require('@electric-sql/pglite');
const {chromium}=require('playwright');
const repo=path.join(__dirname,'..');
const uuid=n=>'00000000-0000-4000-8000-'+String(n).padStart(12,'0');
const [A,B,U,V]=[1,2,3,4].map(uuid);

async function dbFixture() {
  const db=await PGlite.create();
  try {
    await db.exec(`
      create role anon;create role authenticated;create schema auth;create schema pras_private;create schema budget_v2;
      create function auth.uid() returns uuid stable language sql as $$ select nullif(current_setting('test.actor',true),'')::uuid $$;
      create function public.budget_v2_pras_access() returns boolean stable language sql as $$ select current_setting('test.full',true)='yes' $$;
      create function pras_private.review_mfa_ok() returns boolean stable language sql as $$ select current_setting('test.mfa',true)='yes' $$;
      create table pras_private.companies(id uuid primary key,code text,name text);
      create table pras_private.payment_company_departments(company_id uuid,department_id bigint,active boolean);
      create table pras_private.central_effective(member uuid,company_id uuid,department_id text,portal text,path text);
      create table budget_v2.members(user_id uuid primary key,active boolean,removed_at timestamptz);
      insert into pras_private.companies values('${A}','PEG','Power Energy'),('${B}','OTHER','Other');
      insert into pras_private.payment_company_departments values('${A}',11,true),('${A}',12,false),('${A}',13,true),('${B}',21,true);
      insert into budget_v2.members values('${U}',true,null),('${V}',true,null);
      insert into pras_private.central_effective values
        ('${U}','${A}','11','pras','${A}/11/pras/finance/approve'),
        ('${U}','${A}','13','pras','${A}/13/pras/finance/approve'),
        ('${U}','${A}','13','pras','${A}/13/pras/accounting/post'),
        ('${U}','${A}','12','pras','${A}/12/pras/bank/upload'),
        ('${U}','${B}','21','pras','${B}/21/pras/bank/proof'),
        ('${U}','${B}','21','pras','${B}/21/pras/bank'),
        ('${U}','${B}','21','budget','${B}/21/budget/finance/approve'),
        ('${U}','${B}','21','pras','${A}/21/pras/finance/approve');
      select set_config('test.actor','${U}',false),set_config('test.full','yes',false),set_config('test.mfa','yes',false);
    `);
    await db.exec(fs.readFileSync(path.join(repo,'supabase/migrations/20261219009600_pras_native_operating_access.sql'),'utf8'));
    const access=async()=>(await db.query('select public.budget_v2_pras_native_operating_access() as result')).rows[0].result;
    await db.exec('set role authenticated');
    assert.deepEqual(await access(),{state:'ready',companies:[
      {id:B,label:'OTHER · Other',role:'treasury',permissions:['bank/proof']},
      {id:A,label:'PEG · Power Energy',role:'accounting',permissions:['accounting/post']},
      {id:A,label:'PEG · Power Energy',role:'finance',permissions:['finance/approve']}
    ]});
    await db.query("select set_config('test.actor',$1,false)",[V]);
    assert.deepEqual(await access(),{state:'ready',companies:[]});
    await db.query("select set_config('test.actor',$1,false),set_config('test.mfa','no',false)",[U]);
    assert.deepEqual(await access(),{state:'mfa_required'});
    await db.exec("select set_config('test.full','no',false)");
    assert.deepEqual(await access(),{state:'denied'});
    await db.exec("reset role; set role anon");
    await assert.rejects(access(),{code:'42501'});
    console.log('PASS exact native operating access leaves without any legacy company reviewer table or grants');
  } finally {await db.close();}
}

async function browserFixture() {
  const chrome=(await import(require.resolve('@sparticuz/chromium'))).default;
  const browser=await chromium.launch({executablePath:await chrome.executablePath(),args:chrome.args,headless:true});
  try {
    const page=await browser.newPage();
    page.setDefaultTimeout(7500);
    page.on('pageerror',error=>console.error('Browser page error:',error.message));
    const calls=[];
    const local='http://127.0.0.1:45892';
    await page.addInitScript(()=>sessionStorage.setItem('budget-v2-session',JSON.stringify({
      token:'synthetic-browser-fixture',refresh:'synthetic',expires:Date.now()+600000
    })));
    await page.route('**/*',async route=>{
      const req=route.request(), url=new URL(req.url());
      if(url.origin===local) {
        const filename=url.pathname.slice(1);
        if(!/^[a-z0-9.-]+\.(html|js|css|svg|png)$/i.test(filename)) return route.abort();
        const file=path.join(repo,filename);
        if(!fs.existsSync(file)) return route.fulfill({status:404,body:''});
        return route.fulfill({path:file,contentType:filename.endsWith('.js')?'application/javascript':
          filename.endsWith('.html')?'text/html':filename.endsWith('.css')?'text/css':undefined});
      }
      if(!url.pathname.startsWith('/rest/v1/rpc/budget_v2_pras_')) return route.abort();
      const headers={'Access-Control-Allow-Origin':'*','Access-Control-Allow-Methods':'POST,OPTIONS',
        'Access-Control-Allow-Headers':'authorization,apikey,content-type','Content-Type':'application/json'};
      if(req.method()==='OPTIONS') return route.fulfill({status:204,headers});
      const name=url.pathname.split('budget_v2_pras_').pop(),args=req.postDataJSON()||{};
      calls.push([name,args]);
      let body=[];
      if(name==='touch_session') body={state:'ready',remaining_ms:600000};
      else if(name==='native_bootstrap') body={state:'ready',administrator:false,scoped_roles:true,
        companies:[{id:A,code:'PEG',name:'Power Energy'},{id:B,code:'OTHER',name:'Other'}]};
      else if(name==='beneficiary_review_access') body={state:'landing'};
      else if(name==='role_navigation_access') body=false;
      else if(name==='native_cash_workspace') body={batches:[],centers:[]};
      else if(name==='native_operating_access') body={state:'ready',companies:[
        {id:A,label:'PEG · Power Energy',role:'finance',permissions:['finance/approve']},
        {id:B,label:'OTHER · Other',role:'treasury',permissions:['bank/proof']},
        {id:B,label:'OTHER · Other',role:'accounting',permissions:['accounting/post']}
      ]};
      return route.fulfill({status:200,headers,body:JSON.stringify(body)});
    });
    await page.goto(local+'/payments-management.html#initial/queue');
    const nav=page.locator('#pras-stage-nav');
    await nav.getByRole('button',{name:'Finance Manager',exact:true}).waitFor();
    const company=page.locator('#review-company');
    await company.waitFor();
    assert.equal(await company.inputValue(),A);
    assert.equal(await page.locator('#pras-work-role').isVisible(),false);
    const wait=async(name,predicate=()=>true)=>{
      for(let i=0;i<100;i++) {
        if(calls.some(([candidate,args])=>candidate===name && predicate(args)))return;
        await new Promise(resolve=>setTimeout(resolve,25));
      }
      throw new Error('Expected UI call absent: '+name);
    };
    await wait('payment_finance_queue',args=>args.p_company_id===A);
    await wait('bank_authorization_queue',args=>args.p_company===A);
    await company.selectOption(B);
    const roles=page.locator('#review-operating-role');
    await roles.waitFor();
    await roles.selectOption('treasury');
    await nav.getByRole('button',{name:'Bank Officer',exact:true}).waitFor();
    await wait('payment_execution_stage_queue',args=>args.p_company===B && args.p_stage==='proof');
    assert.equal(await page.locator('#treasury-payment-section').isVisible(),false);
    assert.equal(await page.locator('#treasury-new').isVisible(),false);
    assert.ok(!calls.some(([n,a])=>(n==='treasury_payment_queue'||n==='bank_sent_queue')&&a.p_company===B));
    await roles.selectOption('accounting');
    await nav.getByRole('button',{name:'Accounting',exact:true}).waitFor();
    await wait('bank_posting_action_queue',args=>args.p_company===B);
    assert.equal(await nav.getByRole('button',{name:'Bank Officer',exact:true}).isVisible(),false);
    assert.ok(!calls.some(([n])=>['treasury_accounts','beneficiary_review_queue','reviewer_work','treasury_transfer_queue'].includes(n)));
    console.log('PASS full Chromium with zero legacy roles: Finance, proof-only Bank, Accounting, company/role switch and no legacy panel RPCs');
  } finally {await browser.close();}
}

(async()=>{await dbFixture();await browserFixture();})().catch(error=>{console.error(error);process.exitCode=1;});
