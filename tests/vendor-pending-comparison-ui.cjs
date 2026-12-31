const assert=require('node:assert/strict'),fs=require('node:fs/promises'),path=require('node:path');
const {chromium}=require('playwright'),serverless=require('@sparticuz/chromium');
(async()=>{
 const browser=await chromium.launch({executablePath:await serverless.executablePath(),args:serverless.args.filter(x=>x!=='--single-process'),headless:true});
 try{
 const page=await browser.newPage({viewport:{width:1440,height:1000}});page.setDefaultTimeout(10000);
 const failures=[];page.on('pageerror',e=>failures.push(e.message));
 await page.addInitScript(()=>sessionStorage.setItem('budget-v2-session',JSON.stringify({token:'fixture',refresh:'fixture',expires:Date.now()+600000})));
 const root=path.resolve(__dirname,'..'),company='00000000-0000-0000-0000-000000000011',fixtureId='71';
 let submitted=false,financeMode=false,failedVendorLoad=false;const calls=[];
 await page.route('https://fixture.test/**',async route=>{
  const f=path.join(root,new URL(route.request().url()).pathname.replace(/^\//,''));
  try{return route.fulfill({body:await fs.readFile(f),contentType:{'.html':'text/html','.js':'application/javascript','.css':'text/css','.png':'image/png'}[path.extname(f)]||'application/octet-stream'});}catch{return route.fulfill({status:404,body:''});}
 });
 await page.route('https://intacxurcibujhozrxoq.supabase.co/**',async route=>{
  if(route.request().method()==='OPTIONS')return route.fulfill({status:200,headers:{'access-control-allow-origin':'*','access-control-allow-methods':'GET,POST,OPTIONS','access-control-allow-headers':'*'}});
  const fn=new URL(route.request().url()).pathname.split('/').at(-1),body=route.request().postDataJSON();
  const master={customers:[{id:3,name:'Fixture client'}],projects:[{id:5,name:'Fixture project',customer_id:3,department_id:4}],departments:[{id:4,name:'Procurement',company_id:company},{id:6,name:'Fabrication',company_id:company}],orders:[{id:7,code:'ERP-7',order_number:'PO-7',department_ids:[6],department_id:6,customer_id:3,project_id:5}]};
  const model={
   budget_v2_access:{active_account:true,system_admin:false,can_view:false},
   budget_v2_pricing_access:{can_enter:true,scoped_assignment:true,scoped_finance:false,scoped_review:false,scoped_issue:true,permissions:{can_enter:true,can_add:true,can_edit:true,can_submit:true,can_read:true,can_issue:true}},
   budget_v2_current_user_name:{display_name:'Fixture creator'},budget_v2_pricing_finance_role_mode_access:false,budget_v2_pricing_finance_delete_access:false,
   budget_v2_pricing_line_inbox_stages:['creator','issue'],
   budget_v2_pricing_master_data:master,budget_v2_pricing_tender_catalog:{items:[{item_code:'TEST',description:'Fixture item',unit:'PCS'}],suppliers:['Historical Fixture'],orders:master.orders,item_groups:[]},
   budget_v2_my_pricing_assignments:financeMode?[{company_id:company,company:'Fixture company',department_id:4,department:'Procurement',role_code:'approver',permission_code:'approve'}]:[{company_id:company,company:'Fixture company',department_id:4,department:'Procurement',role_code:'entry',permission_code:'add'},...(process.env.MASTER_FIXTURE?[{company_id:company,company:'Fixture company',department_id:6,department:'Fabrication',role_code:'entry',permission_code:'add'},{company_id:company,company:'Fixture company',department_id:6,department:'Fabrication',role_code:'reviewer',permission_code:'review'}]:[])],
   budget_v2_vendor_pricing_options:[{id:fixtureId,name:'Historical Fixture',status:submitted?'pending_review':'needs_completion',selectable:submitted,request_id:submitted?'fixture-request':null}],
   budget_v2_vendor_company_catalog:[],budget_v2_vendor_request_queue:[],
   budget_v2_vendor_comparison_status:{company_id:company,vendors:[{id:fixtureId,name:'Historical Fixture',status:'pending_finance',request_id:'fixture-request',bank_proof_pending:true}]},
   budget_v2_pricing_workspace_list:[]
  };
  if(fn==='budget_v2_vendor_pricing_options'&&!failedVendorLoad){failedVendorLoad=true;await new Promise(r=>setTimeout(r,750));return route.fulfill({status:500,json:{message:'Simulated temporary supplier list failure'},headers:{'access-control-allow-origin':'*'}});}
  if(fn==='budget_v2_vendor_request_submit_with_bank'){
    calls.push({fn,body});assert.equal(body.p_company,company);assert.equal(body.p_department,4);assert.equal(body.p_supplier,fixtureId);
    assert.equal(body.p_name,'Historical Fixture');assert.equal(body.p_commercial_registration,'FIXTURE-CR');assert.equal(body.p_documents.policy.kind,'local_company');assert.equal(Object.keys(body.p_documents).length,1);
    assert.equal(body.p_bank.proof_base64,null);assert(body.p_bank.number);assert(body.p_bank.account_number);
    submitted=true;return route.fulfill({json:null,headers:{'access-control-allow-origin':'*'}});
  }
  return route.fulfill({json:model[fn]??[],headers:{'access-control-allow-origin':'*'}});
 });
 await page.goto('https://fixture.test/supplier-pricing.html?view=comparisons');
 await page.locator('#add-new-comparison').click();
 await page.locator('#customer-id').selectOption('3');
 await page.locator('#project-id').selectOption('5');
 await page.locator('#order-id').selectOption('7');
 await page.locator('#department-id').selectOption('6');
 await page.locator('#tender-continue').click();
 const picker=page.locator('#head select').first();
 const retry=page.getByRole('button',{name:'Retry suppliers'}).first();
 await retry.waitFor({state:'visible'});await retry.click();
 await picker.locator('option[value="71"]').waitFor({state:'attached'});
 assert.match(await picker.locator('option[value="71"]').textContent(),/Complete registration/);
 await picker.selectOption('71');
 const form=page.locator('dialog[open]').filter({has:page.getByRole('heading',{name:'Vendor Registry',exact:true})});
 await form.getByLabel('Vendor name',{exact:true}).waitFor();
 assert.equal(await form.getByLabel('Vendor name',{exact:true}).inputValue(),'Historical Fixture');
 assert.equal(await form.getByLabel('Vendor name',{exact:true}).getAttribute('readonly'),'');
 assert.equal(await picker.inputValue(),'');
 for(const [label,value] of Object.entries({'Phone':'0500000000','Email':'fixture@example.test','Currency':'SAR','Legal registration country code':'SA','Business / Commercial Registration number':'FIXTURE-CR','Bank name':'Fixture bank','Account holder':'Fixture supplier','IBAN or account number':'SA0000000000000000000000','Account number alongside IBAN':'123456'}))await form.getByLabel(label,{exact:true}).fill(value);
 await form.getByLabel('Supplier type',{exact:true}).selectOption('local_company');
 await form.getByLabel('Tax registration status',{exact:true}).selectOption('not_registered');
 const pdf={name:'fixture.pdf',mimeType:'application/pdf',buffer:Buffer.from('%PDF-1.4\nfixture')};
 assert.equal(await form.getByLabel('Bank proof (optional at registration)',{exact:true}).getAttribute('required'),null);
 await form.getByRole('button',{name:'Send to Procurement review',exact:true}).click();
 await form.waitFor({state:'hidden'});
 await page.waitForFunction(()=>document.querySelector('#head select').value==='71');
 assert.match(await picker.locator('option[value="71"]').textContent(),/Pending approval/);
 assert.equal(calls.length,1);
 // Verify the Finance notice component and review button opens the scoped registry, without leaking evidence.
 financeMode=true;
 await page.evaluate(async()=>{const host=document.createElement('div');host.id='fixture-finance-notice';document.body.append(host);await SupplierVendorRegistry.notice({rpc,registry:vendorRegistryUi,comparisonId:99,host});});
 const warning=page.locator('#fixture-finance-notice');assert.match(await warning.innerText(),/Historical Fixture.*Awaiting Finance approval/);assert.match(await warning.innerText(),/Beneficiary bank ownership proof missing/);
 await page.evaluate(()=>document.querySelector('#fixture-finance-notice button').click());
 await page.locator('dialog[open]').getByText('This request is not yet available for your review.',{exact:false}).waitFor();
 assert.deepEqual(failures,[]);
 console.log('PASS creator selects historical vendor, opens prefilled required documents and bank form, pending selected after submission; Finance warning and scoped registry');
 }finally{await browser.close();}
})().catch(e=>{console.error(e);process.exitCode=1});
