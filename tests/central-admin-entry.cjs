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
   const ctx=await browser.newContext({viewport:process.env.MOBILE==='1'?{width:390,height:844}:{width:1440,height:1000}});
   const calls=[];
   let treeSession=false;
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
     case 'pras_touch_session':treeSession=true;data={state:'ready',remaining_ms:600000};break;
     case 'pras_native_bootstrap':data={state:'ready',administrator:admin,companies:[company]};break;
     case 'pras_onboarding_status':data=[{...company,departments:false,banks:false,roles:false,policy:false,assigned:false}];break;
     case 'pras_admin_records':data={records:[company],companies:[company],departments:[]};break;
     case 'pras_save_admin_record':data=true;break;
     case 'pras_role_navigation_access':data=!admin;break;
     case 'pras_native_operating_access':case 'pras_beneficiary_review_access':data={state:'landing',companies:[]};break;
     case 'project_budget_catalog':data={access:{can_view:false}};break;
     case 'member_department_access':data=[{department_id:10,department_name:'Operations'},{department_id:20,department_name:'Finance'}];break;
     case 'user_contact_profile':data={name:'Staff',address:'Fixture old address'};break;
     case 'save_user_contact_profile':data={name:request.postDataJSON().p_name,address:request.postDataJSON().p_address};break;
     case 'user-admin':{
      const requestBody=request.postDataJSON();
      data=requestBody.action==='reset_with_temporary_password' ? {user_id:'fixture-finance',temporary_password:'Qm8#7Lp@'} :
       requestBody.action==='change_email' ? {user_id:'fixture-finance',email:requestBody.email} :
       {user_id:'fixture-created',temporary_password:'Synthetic-Temp-9!'};
      break;
     }
     case 'members':data=[{user_id:'fixture-admin',username:'Admin',email:'admin@example.invalid',active:true,system_admin:true,finance_admin:true,self:true},{user_id:'fixture-finance',username:'Staff',email:'staff@example.invalid',active:true,system_admin:false,finance_admin:false}];break;
     case 'user_portal_department_permissions_batch':data=[{},{}];break;
     case 'tree_read':{
      if(!treeSession)return route.fulfill({status:403,headers,body:JSON.stringify({code:'42501',message:'Verified PRAS session required'})});
      const parts=[company.id,'10','pras','finance','approve'];
      data={keys:parts.map((_,i)=>parts.slice(0,i+1).join('/')),centers:[{company_id:company.id,company:company.name,department_id:'10',department:'Operations',portals:['pras']}],catalog:{pras:{title:'المدفوعات',roles:{finance:['المدير المالي','approve']}}},labels:{approve:'اعتماد'},version:1,name:'Staff'};
      break;
     }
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
  await users.locator('#add').click();
  const profile=users.locator('#new-user-profile-dialog');
  await profile.waitFor();
  assert.equal(await profile.locator('input[type=checkbox],select').count(),0);
  assert.equal(await users.locator('#editor').isVisible(),false);
  await profile.locator('[name=name]').fill('Finance Fixture');
  await profile.locator('[name=address]').fill('Fixture address');
  await profile.locator('[name=email]').fill('new-finance@example.invalid');
  const beforeCreate=calls.length;
  await profile.getByRole('button',{name:'Create Account',exact:true}).click();
  await users.locator('#temporary-password-dialog').waitFor();
  assert.equal(await users.locator('#temporary-password-value').inputValue(),'Synthetic-Temp-9!');
  assert.deepEqual(calls.slice(beforeCreate).filter(([k])=>k==='user-admin'),[['user-admin',{action:'create_profile_only',username:'Finance Fixture',email:'new-finance@example.invalid',address:'Fixture address'}]]);
  assert(!calls.slice(beforeCreate).some(([k])=>/^set_|^save_/.test(k)));
  await users.locator('#close-temporary-password').click();
  assert.equal(await users.locator('#temporary-password-value').inputValue(),'');
  await users.locator('body').evaluate(()=>openEdit({user_id:'fixture-finance',username:'Staff',email:'staff@example.invalid',active:true,budget_portal:true,role_code:'approver'},{budget:[]},'budget'));
  const depart=users.locator('#budget-departments-all'), capMaster=users.locator('#budget-permissions-all');
  const deptOne=users.locator('#budget-dept-choices [data-select-dept="10"]');
  const deptTwo=users.locator('#budget-dept-choices [data-select-dept="20"]');
  const beforeBulk=calls.length;
  await depart.check();
  assert(await deptOne.isChecked()&&await deptTwo.isChecked());
  await deptOne.uncheck();
  assert(await depart.evaluate(el=>el.indeterminate));
  await depart.check();
  await depart.uncheck();
  assert(!await deptOne.isChecked()&&!await deptTwo.isChecked());
  await depart.check();
  assert(await capMaster.isChecked());
  await capMaster.uncheck();
  assert(!await capMaster.isChecked());
  await capMaster.check();
  assert.equal(await users.locator('#budget-dept-permissions [data-cap="can_final_approve"]:checked').count(),2);
  assert.equal(await users.locator('#budget-dept-permissions [data-cap="can_add"]:checked').count(),0);
  assert(!calls.slice(beforeBulk).some(([k])=>/^set_|^save_/.test(k)));
  await users.locator('#cancel').click();
  assert.equal(await users.getByRole('button',{name:'Assignments for Staff'}).count(),1);
  assert.equal(await users.getByRole('button',{name:/Reset password for Staff/i}).count(),0);
  const staffRow=users.getByRole('row').filter({hasText:'staff@example.invalid'});
  assert.equal(await staffRow.getByRole('button').count(),3);
  assert.equal(await staffRow.getByRole('button',{name:'Remove access for Staff'}).count(),1);
  assert.equal(await staffRow.getByRole('button',{name:'Delete user for Staff'}).count(),1);
  await users.getByRole('link',{name:'Edit User: Staff'}).click();
  const userDetails=users.locator('#user-details-dialog');
  await userDetails.getByRole('button',{name:'Edit',exact:true}).click();
  await userDetails.locator('[name=name]').fill('Staff Updated');
  await userDetails.locator('[name=address]').fill('Fixture updated address');
  await userDetails.locator('[name=email]').fill('staff-updated@example.invalid');
  page.once('dialog',dialog=>dialog.accept());
  const beforeEdit=calls.length;
  await userDetails.getByRole('button',{name:'Save Changes',exact:true}).click();
  await userDetails.getByText('Account details saved.',{exact:true}).waitFor();
  assert.deepEqual(calls.slice(beforeEdit).filter(([n])=>n==='save_user_contact_profile'),[['save_user_contact_profile',{p_user_id:'fixture-finance',p_name:'Staff Updated',p_address:'Fixture updated address',p_expected_name:'Staff',p_expected_address:'Fixture old address'}]]);
  assert.deepEqual(calls.slice(beforeEdit).filter(([n,body])=>n==='user-admin'&&body?.action==='change_email'),[['user-admin',{action:'change_email',user_id:'fixture-finance',current_email:'staff@example.invalid',email:'staff-updated@example.invalid'}]]);
  assert(!calls.slice(beforeEdit).some(([name])=>name==='set_workspace_role'||name==='tree_save'));
  page.once('dialog',dialog=>dialog.dismiss());
  const beforeCancel=calls.length;
  await userDetails.getByRole('button',{name:'Reset Password',exact:true}).click();
  assert(!calls.slice(beforeCancel).some(([name,body])=>name==='user-admin'&&body?.action==='reset_with_temporary_password'));
  page.once('dialog',dialog=>dialog.accept());
  await userDetails.getByRole('button',{name:'Reset Password',exact:true}).click();
  await users.locator('#temporary-password-dialog').waitFor();
  assert.equal(await users.locator('#temporary-password-value').inputValue(),'Qm8#7Lp@');
  assert.equal(await userDetails.isVisible(),false);
  await users.locator('#close-temporary-password').click();
  assert.equal(await users.locator('#temporary-password-value').inputValue(),'');
  const beforeAssign=calls.length;
  await users.getByRole('button',{name:'Assignments for Staff'}).click();
  await users.locator('#pras-central').waitFor();
  await users.getByText('Power Energy',{exact:true}).waitFor();
  const assignCalls=calls.slice(beforeAssign).map(([n])=>n);
  assert(assignCalls.includes('tree_read')&&assignCalls.indexOf('pras_touch_session')<assignCalls.indexOf('tree_read'));
  assert(await users.locator('#workspace-role-finance').isHidden());
  await users.getByRole('button',{name:'Open Permissions PDF',exact:true}).waitFor();
  await users.locator('body').evaluate(()=>{
   window.openPrasPermissionsPdf=options=>window.fixturePdfPayload=options;
   const unchecked=document.querySelector('#pras-central-tree input[data-key$="/approve"]');
   unchecked.checked=false;
   unchecked.dispatchEvent(new Event('change'));
  });
  await users.getByRole('button',{name:'Open Permissions PDF',exact:true}).click();
  const pdf=await users.locator('body').evaluate(()=>window.fixturePdfPayload);
  assert.equal(pdf.name,'Staff');
  assert.deepEqual(pdf.rows.map(r=>r.label),['Power Energy','Operations','Payments Management (PRAS)','Finance Approver','Approve']);
  assert(!JSON.stringify(pdf).includes('staff@example.invalid'));
  await users.locator('#workspace-role-options summary').click();
  await users.locator('#workspace-role-finance').check();
  await users.getByRole('button',{name:'Save Account Role',exact:true}).click();
  await users.getByText('Workspace role saved. Department assignments unchanged.',{exact:true}).waitFor();
  await users.locator('#pras-central-close').click();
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
