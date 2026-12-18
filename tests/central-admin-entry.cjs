'use strict';
const assert=require('node:assert/strict');
const path=require('node:path');
const fs=require('node:fs');
const {chromium}=require('playwright');
const origin='http://127.0.0.1:45893';
const root=path.join(__dirname,'..');
const company={id:'00000000-0000-4000-8000-000000000001',code:'PEG',name:'Power Energy'};
const token='test.'+Buffer.from(JSON.stringify({aal:'aal2',amr:[{method:'totp'}]})).toString('base64url')+'.fixture';
const input={token,refresh:'synthetic',expires:0};
(async()=>{
 const chrome=(await import(require.resolve('@sparticuz/chromium'))).default;
 const browser=await chromium.launch({executablePath:await chrome.executablePath(),args:chrome.args,headless:true});
 try {
  async function context(role){
   const ctx=await browser.newContext({viewport:{width:1440,height:1000}});
   const calls=[];
   const admin=role==='admin';
   const access={system_admin:admin,finance_admin:!admin,can_view:true};
   await ctx.addInitScript(value=>{if(!sessionStorage.getItem('budget-v2-session'))sessionStorage.setItem('budget-v2-session',JSON.stringify({...value,expires:Date.now()+600000}));},input);
   await ctx.route('**/*',async route=>{
    const request=route.request(), url=new URL(request.url());
    if(url.origin===origin){
     const name=url.pathname==='/'?'index.html':url.pathname.slice(1);
     const file=path.join(root,name);
     if(!fs.existsSync(file)||!fs.statSync(file).isFile())return route.fulfill({status:404,body:''});
     return route.fulfill({path:file,contentType:name.endsWith('.js')?'application/javascript':name.endsWith('.html')?'text/html':name.endsWith('.css')?'text/css':undefined});
    }
    if(!url.hostname.endsWith('.supabase.co'))return route.abort();
    const headers={'Access-Control-Allow-Origin':'*','Access-Control-Allow-Methods':'POST,GET,OPTIONS',
      'Access-Control-Allow-Headers':'authorization,apikey,content-type','Content-Type':'application/json'};
    if(request.method()==='OPTIONS')return route.fulfill({status:204,headers});
    const name=url.pathname.split('/').at(-1).replace(/^budget_v2_/,'');
    calls.push([name,request.method()==='POST'?request.postDataJSON():null]);
    let data=[];
    switch(name){
     case 'access':data=access;break;
     case 'workspace_access_mode':data={...access,admin_only:admin};break;
     case 'shared_history_access':case 'pras_access':data=true;break;
     case 'pricing_access':data={can_enter:true,permissions:{can_read:true}};break;
     case 'pras_touch_session':data={state:'ready',remaining_ms:600000};break;
     case 'pras_native_bootstrap':data={state:'ready',administrator:admin,companies:[company]};break;
     case 'pras_onboarding_status':data=[{...company,departments:false,banks:false,roles:false,policy:false,assigned:false}];break;
     case 'pras_admin_records':data={records:[company],companies:[company],departments:[]};break;
     case 'pras_save_admin_record':data=true;break;
     case 'pras_role_navigation_access':data=!admin;break;
     case 'pras_native_operating_access':case 'pras_beneficiary_review_access':data={state:'landing',companies:[]};break;
     case 'project_budget_catalog':data={access:{can_view:false}};break;
     case 'members':data=[{user_id:'fixture-admin',username:'Admin',email:'admin@example.invalid',active:true,system_admin:true,finance_admin:true,self:true},{user_id:'fixture-finance',username:'Staff',email:'staff@example.invalid',active:true,system_admin:false,finance_admin:false}];break;
     case 'user_portal_department_permissions_batch':data=[{},{}];break;
     case 'set_workspace_role':data=null;break;
     case 'user':data={email:'demo@example.invalid',user_metadata:{}};break;
    }
    return route.fulfill({status:200,headers,body:JSON.stringify(data)});
   });
   const page=await ctx.newPage();page.setDefaultTimeout(6500);
   page.on('pageerror',err=>console.error('Page JS error:',err.message));
   return {ctx,page,calls};
  }
  const {ctx,page,calls}=await context('admin');
  await page.goto(origin+'/');
  await page.getByRole('heading',{name:/System Administration/}).waitFor();
  assert.equal(new URL(page.url()).searchParams.get('view'),'system-administration');
  assert.equal(await page.locator('#module-hub').isVisible(),false);
  assert(!calls.some(([n])=>n==='pricing_access'||n==='pras_access'),'admin landing must not request operation access');
  const users=page.frameLocator('#shared-users-frame');
  await users.getByRole('button',{name:'Workspace Role for Staff'}).click();
  await users.locator('#workspace-role').selectOption('finance_manager');
  await users.getByRole('button',{name:'Save Role',exact:true}).click();
  await users.locator('#workspace-role-dialog').waitFor({state:'hidden'});
  assert(calls.some(([n,body])=>n==='set_workspace_role'&&body.p_user==='fixture-finance'&&body.p_role==='finance_manager'));
  await page.getByRole('button',{name:'Companies',exact:true}).click();
  const frame=page.frameLocator('#shared-pras-setup-frame');
  await frame.getByRole('button',{name:'Add New Company'}).waitFor().catch(async err=>{console.error(calls,await frame.locator('body').innerText());throw err;});
  assert.equal(await frame.getByText('Power Energy',{exact:true}).isVisible(),true);
  await frame.getByRole('button',{name:'Add New Company'}).click();
  await frame.getByLabel('Company Code',{exact:true}).fill('QA2');
  await frame.getByLabel('Company Name',{exact:true}).fill('Fixture Company');
  await frame.locator('#pras-master-save').click();
  await frame.getByText('Record saved.',{exact:false}).waitFor({timeout:1500}).catch(()=>{});
  assert(calls.some(([n,body])=>n==='pras_save_admin_record'&&body.p_register==='companies'&&body.p_data.code==='QA2'));
  await page.getByRole('button',{name:'PRAS Settings',exact:true}).click();
  await frame.getByText('Company Departments and Projects',{exact:true}).waitFor();
  assert(!calls.some(([n])=>n==='pras_native_operating_access'||n==='pras_native_bank_workspace'),'admin settings never load work queues');
  for(const name of ['payments-management.html#system/companies','project-budgeting.html','supplier-pricing.html','supplier-workflow.html?stage=issue','supplier-pricing-status.html','supplier-pricing-history.html','preliminary-pricing-review.html','project-manager-review.html','returned-comparison-revision.html?comparison=1']){
   await page.goto(origin+'/'+name);
   await page.waitForURL(url=>url.pathname==='/'&&url.searchParams.get('view')==='system-administration').catch(async e=>{console.error(name,page.url(),await page.evaluate(()=>[document.querySelector('#status')?.textContent,typeof initializePricing,typeof rpc,typeof session==='undefined'?null:session?.expires,Date.now(),Array.from(document.scripts).slice(-4).map(x=>[x.src,x.text.length,x.type]),document.readyState,document.documentElement.outerHTML.length]),calls.slice(-12));throw e;});
  }
  await ctx.close();
  const employee=await context('finance');
  await employee.page.goto(origin+'/?view=system-administration&register=companies');
  await employee.page.locator('#module-hub').waitFor();
  assert.equal(await employee.page.locator('#shared-pras-setup-frame').getAttribute('src'),null);
  await employee.page.goto(origin+'/payments-management.html#system/companies');
  await employee.page.locator('#payments-workspace').waitFor();
  assert.equal(await employee.page.getByRole('button',{name:'System Administration'}).isVisible(),false);
  assert(employee.calls.some(([n])=>n==='pras_native_bank_workspace'));
  await employee.ctx.close();
  console.log('PASS system admin lands only in central admin, company creation is in central settings, direct operational links redirect, and Finance still enters PRAS without the admin menu');
 }finally{await browser.close();}
})().catch(e=>{console.error(e);process.exitCode=1;});
