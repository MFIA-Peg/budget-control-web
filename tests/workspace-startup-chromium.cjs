const assert=require('node:assert/strict'),fs=require('node:fs/promises'),path=require('node:path');
const {chromium}=require('playwright');const serverless=require('@sparticuz/chromium');
const root=path.resolve(__dirname,'..');
const origin='https://mock-budget.test';
(async()=>{
 const browser=await chromium.launch({executablePath:await serverless.executablePath(),args:serverless.args.filter(x=>x!=='--single-process'),headless:true});
 try{
  for(const mode of ['finance-workflow','creator-pricing','budget']){
   const ctx=await browser.newContext();await ctx.addInitScript(()=>sessionStorage.setItem('budget-v2-session',JSON.stringify({token:'synthetic-fixture-token',refresh:'synthetic-fixture-refresh',expires:Date.now()+120000})));
   const page=await ctx.newPage();const calls=[],errors=[];
   const masterRequests=[],customers=[{id:68,name:'عميل تجريبي',department_id:5},{id:1,name:'Existing Customer',department_id:5},{id:9,name:'Another Customer',department_id:6}];
   const projects=[{id:23,name:'مشروع تجريبي',customer_id:68,department_id:5,cost_category:'Industrial Construction & Fabrication',start_date:'2026-12-01',end_date:'2027-04-30'},{id:10,name:'Existing Project',customer_id:1,department_id:5,cost_category:'Industrial Construction & Fabrication',start_date:'2026-12-01',end_date:'2027-04-30',delivery_date:'2027-03-31',final_payment_date:'2027-05-31'},{id:11,name:'Additional Project',customer_id:1,department_id:5},{id:90,name:'Unrelated Project',customer_id:9,department_id:6}];
   const orders=[{id:100,po:'PO-100',erp_code:'ERP-100',customer:'Existing Customer',customer_id:1,project:'Existing Project',project_id:10,department:'Fabrication',department_id:5},{id:101,po:'PO-101',erp_code:'ERP-101',customer:'Existing Customer',customer_id:1,project:'Existing Project',project_id:10,department:'Fabrication',department_id:5},{id:110,po:'PO-110',customer:'Existing Customer',customer_id:1,project:'Additional Project',project_id:11,department:'Fabrication',department_id:5}];
   let draft;

   page.on('pageerror',e=>errors.push(e.message));page.on('console',m=>{if(m.type()==='error'&&m.text().includes('Refused to execute inline script'))errors.push(m.text());});
   await page.route('**/*',async route=>{
    const u=new URL(route.request().url());
    if(u.origin===origin){
     const file=path.resolve(root,'.'+u.pathname);
     if(!file.startsWith(root+path.sep))return route.abort();
     try{return route.fulfill({body:await fs.readFile(file),contentType:({'.html':'text/html','.js':'application/javascript','.css':'text/css','.png':'image/png','.svg':'image/svg+xml'})[path.extname(file)]||'application/octet-stream'});}
     catch{return route.fulfill({status:404,body:''});}
    }
    if(u.hostname==='intacxurcibujhozrxoq.supabase.co'){
     if(route.request().method()==='OPTIONS')return route.fulfill({status:200,headers:{'access-control-allow-origin':'*','access-control-allow-methods':'GET,POST,OPTIONS','access-control-allow-headers':'*'}});
     const name=u.pathname.split('/').at(-1);calls.push(name);
     const creator=mode==='creator-pricing';
     const access={can_enter:true,scoped_assignment:true,scoped_finance:!creator,scoped_review:creator,scoped_technical:creator,scoped_issue:creator,permissions:{can_enter:creator,can_add:creator,can_edit:creator,can_submit:creator,can_read:false,can_review:creator,can_approve:!creator,can_issue:creator}};
     const model={
      budget_v2_access:{system_admin:false,can_view:false},budget_v2_pricing_access:access,
      budget_v2_current_user_name:{display_name:'Synthetic user'},budget_v2_pricing_finance_role_mode_access:false,budget_v2_pricing_finance_delete_access:false,
      budget_v2_pricing_line_inbox_stages:creator?['creator','project','purchasing','issue']:['finance'],
      budget_v2_pricing_master_data:{customers:[],projects:[],departments:[],orders:[]},budget_v2_pricing_categories:[],budget_v2_pricing_tender_catalog:{items:[],suppliers:[],item_groups:[],orders:[]},
      budget_v2_pricing_workspace_list:[],project_budget_catalog:{access:{can_view:true,can_input:mode==='budget'},departments:[{name:'Fabrication'}],orders},project_budget_list:{records:draft?[draft]:[],after:null},
      project_budget_master_workspace:{can_start:mode==='budget',can_edit:mode==='budget',company:'Power Energy Fixture',department:'Financial',department_id:6,departments:[{id:5,name:'Fabrication',can_start:true,can_edit:true},{id:6,name:'Financial',can_start:true,can_edit:true}],customers,projects,requests:masterRequests},
      project_budget_master_pm_workspace:{orders:[],managers:[]}

     };
     const write=route.request().postDataJSON();
     if(name==='project_budget_master_submit'){
      const row={id:write.p_id,kind:write.p_kind,payload:write.p_data,department_id:write.p_data.department_id,state:'department'};
      if(row.kind==='customer'){Object.assign(row,{state:'approved',canonical_id:2,registered_directly:true});customers.push({id:2,name:row.payload.name,department_id:Number(row.department_id)});}
      if(row.kind==='project'){Object.assign(row,{state:'approved',canonical_id:20,registered_directly:true});projects.push({id:20,...row.payload,department_id:Number(row.department_id)});}
      if(row.kind==='cpr'){Object.assign(row,{state:'approved',canonical_id:200,registered_directly:true});orders.push({id:200,po:row.payload.order_number,erp_code:row.payload.code,client_po_date:row.payload.client_po_date,contract_value:row.payload.contract_value,customer:'New Test Customer',customer_id:2,project:'New Test Project',project_id:20,project_category:'Technical Services',billing_type:row.payload.billing_type,department:'Fabrication',department_id:5,delivery_date:'2027-11-30',final_payment_date:'2028-02-01'});}
      masterRequests.push(row);model[name]=row;
     }
     if(name==='project_budget_action'){
      if(write.p_action==='save'){
       draft={...write.p_payload,id:write.p_id,version:(draft?.version||0)+1,workflow:'draft',mayEdit:true,mayEnterActualCosts:false,mayEditOtherActuals:false};
      }else if(write.p_action==='save_actual_costs'){
       assert.equal(draft.workflow,'approved');
       assert.deepEqual(Object.keys(write.p_payload).sort(),['administrative','assets','contract','equipment','labor','materials','services','supplies']);
       draft={...draft,version:draft.version+1,data:{...draft.data,actual:{...draft.data.actual,...write.p_payload}}};
      }else throw Error('Unexpected budget write '+write.p_action);
      model[name]=draft;
     }
     return route.fulfill({json:Object.hasOwn(model,name)?model[name]:[],headers:{'access-control-allow-origin':'*'}});
    }
    return route.abort();
   });
   const target=mode==='finance-workflow'?'supplier-workflow.html?stage=finance':mode==='creator-pricing'?'supplier-pricing.html':'project-budgeting.html';
   await page.goto(origin+'/'+target,{waitUntil:'load'});await page.waitForTimeout(450);
   if(mode==='finance-workflow'){assert(calls.includes('budget_v2_pricing_line_inbox_stages'),JSON.stringify({calls,errors}));assert(calls.includes('budget_v2_pricing_access'));assert(await page.getByRole('link',{name:'Financial Manager',exact:true}).isVisible());}
   if(mode==='creator-pricing'){assert(calls.includes('budget_v2_pricing_master_data'),JSON.stringify({calls,errors}));assert(calls.includes('budget_v2_pricing_workspace_list'));assert(await page.getByRole('link',{name:'Vendor Purchase Order Issuance',exact:true}).isVisible());}
   if(mode==='budget'){assert(calls.includes('budget_v2_access'));assert(!calls.includes('access'));assert(calls.includes('project_budget_catalog')&&calls.includes('project_budget_list'));}
   if(mode==='budget'){
    assert.equal(await page.getByRole('button',{name:'Project & CPR Requests',exact:true}).count(),0);
    assert(await page.locator('#register-search').isVisible());
    assert.equal(await page.locator('[data-open-budget]').count(),0);
    await page.locator('#budget-demo').click();await page.getByRole('dialog',{name:'Project Budgeting Demo'}).waitFor();await page.getByRole('dialog',{name:'Project Budgeting Demo'}).getByRole('button',{name:'Close'}).click();
    await page.getByRole('button',{name:'New Budget',exact:true}).click();
    assert(await page.locator('#budget-detail-editor').isVisible());
    assert(await page.getByRole('heading',{name:'New Budget · Request Details'}).isVisible());
    assert.equal(await page.locator('.erp-user-guide').count(),0);
    await page.getByLabel('Search Project results').locator('option',{hasText:'مشروع تجريبي'}).waitFor({state:'attached'});
    await page.getByLabel('Search Project',{exact:true}).fill('مشروع');
    await page.getByLabel('Search Project results').selectOption('23');
    assert.equal(await page.locator('[data-key=customer]').inputValue(),'عميل تجريبي');
    assert.equal(await page.locator('[data-key=project]').inputValue(),'مشروع تجريبي');
    assert.equal(await page.locator('[data-key=department]').inputValue(),'Fabrication');
    assert.equal(await page.locator('[data-key=projectStart]').inputValue(),'2026-12-01');
    await page.getByRole('button',{name:'Clear search filters'}).click();
    await page.getByRole('button',{name:'Add New Project',exact:true}).click();
    const setup=page.getByRole('dialog',{name:'Add New Project',exact:true});
    await setup.getByLabel('Department',{exact:true}).selectOption('5');
    await setup.getByLabel('Customer Name',{exact:true}).fill('Existing Customer');
    await setup.getByLabel('Customer Name',{exact:true}).press('Tab');
    await setup.getByLabel('Project Name results').locator('option',{hasText:'Existing Project'}).waitFor({state:'attached'});
    assert(await setup.getByLabel('Project Name results').locator('option',{hasText:'Existing Project'}).count());
    assert.equal(await setup.getByLabel('Project Name results').locator('option',{hasText:'Unrelated Project'}).count(),0);
    assert(await setup.getByLabel('Project Name results').locator('option',{hasText:'Additional Project'}).count());
    await setup.getByLabel('Project Name results').selectOption('10');
    assert.equal(await setup.getByLabel('Client Purchase Order Number / ERP Code results').locator('option',{hasText:'PO-101'}).count(),1);
    assert.equal(await setup.getByLabel('Client Purchase Order Number / ERP Code results').locator('option',{hasText:'PO-110'}).count(),0);
    await setup.getByRole('button',{name:'Close',exact:true}).click();
    await page.waitForFunction(()=>document.querySelector('[data-key=projectStart]').value==='2026-12-01');
    assert.equal(await page.locator('[data-key=type]').inputValue(),'Industrial Construction & Fabrication');assert.equal(await page.locator('[data-key=projectDelivery]').inputValue(),'2027-03-31');
    await page.getByRole('button',{name:'Add New Project',exact:true}).click();
    await setup.getByRole('button',{name:'Add New Customer',exact:true}).click();
    const creation=page.getByRole('dialog',{name:'Add New Customer',exact:true});
    await creation.getByLabel('Customer Name').fill('New Test Customer');
    await creation.getByRole('button',{name:'Save Customer'}).click();
    await creation.waitFor({state:'hidden'});
    assert.equal(masterRequests[0].kind,'customer');
    assert.equal(masterRequests[0].state,'approved');assert.equal(String(masterRequests[0].department_id),'5');
    assert.equal(await setup.getByRole('button',{name:'Add New Project',exact:true}).isEnabled(),true);
    await setup.getByRole('button',{name:'Add New Project',exact:true}).click();
    const project=page.getByRole('dialog',{name:'Add New Project Details',exact:true});
    assert.equal(await project.getByLabel('Company',{exact:true}).inputValue(),'Power Energy Fixture');
    assert.equal(await project.getByLabel('Department',{exact:true}).inputValue(),'Fabrication');
    assert.equal(await project.getByLabel('Department',{exact:true}).getAttribute('readonly'),'');
    await project.getByLabel('Project Name').fill('New Test Project');
    await project.getByLabel('Budget Cost / Project Category').selectOption({label:'Technical Services'});
    assert.equal(await project.getByLabel('Project Billing Type').count(),0);
    await project.getByLabel('Project Start Date').fill('2027-01-01');await project.getByLabel('Project Closure Date').fill('2027-12-31');
    await project.getByLabel('Customer Delivery Date').fill('2027-11-30');await project.getByLabel('Expected Final Payment Date').fill('2028-02-01');
    await project.getByRole('button',{name:'Save Project'}).click();await project.waitFor({state:'hidden'});
    assert.equal(String(masterRequests[1].payload.customer_id),'2');assert.equal(masterRequests[1].payload.cost_category,'Technical Services');assert.equal(masterRequests[1].payload.billing_type,undefined);assert.equal(masterRequests[1].payload.delivery_date,'2027-11-30');assert.equal(masterRequests[1].payload.final_payment_date,'2028-02-01');
    assert.equal(masterRequests[1].state,'approved');assert.equal(String(masterRequests[1].department_id),'5');
    await setup.getByLabel('Purchase Order Status').selectOption('estimate');
    const ref=await setup.getByLabel('Temporary Estimate Reference').inputValue();
    assert.match(ref,/^EST-[0-9A-F]{10}$/);
    await setup.getByRole('button',{name:'Use in Budget',exact:true}).click();
    await page.locator('[data-key=projectValueBeforeVat]').fill('10000');
    await page.locator('[data-key=projectValueAfterVat]').fill('11500');
    assert.equal(await page.locator('[data-key=type]').inputValue(),'Technical Services');assert.equal(await page.locator('[data-key=type]').isEnabled(),false);
    await page.locator('#save-record').click();
    await page.getByText('Saved to the shared Supabase workspace.',{exact:true}).waitFor();
    assert.equal(draft.projectValueBeforeVat,10000);assert.equal(draft.projectValueAfterVat,11500);
    assert.equal(draft.ref,ref);assert.equal(draft.po,'');assert.equal(draft.customer,'New Test Customer');
    assert.equal(draft.project,'New Test Project');assert.equal(draft.type,'Technical Services');assert.equal(draft.projectCategory,'Technical Services');assert.equal(draft.projectDelivery,'2027-11-30');assert.equal(draft.projectFinalPayment,'2028-02-01');const draftId=draft.id;
    await page.getByRole('button',{name:'Add New Project',exact:true}).click();
    await setup.getByLabel('Purchase Order Status').selectOption('received');
    await setup.getByLabel('New Client PO Number').fill('PO-200');
    await setup.getByRole('button',{name:'Add Client Purchase Order',exact:true}).click();
    const cpr=page.getByRole('dialog',{name:'Add Client Purchase Order',exact:true});
    assert.equal(await cpr.getByLabel('Client Purchase Order Number').inputValue(),'PO-200');
    await cpr.getByLabel('ERP Code').fill('ERP-200');assert.equal(await cpr.getByLabel('Billing Type').inputValue(),'milestones');await cpr.getByLabel('Billing Type').selectOption('mixed');
    await cpr.getByLabel('Client Purchase Order Date').fill('2026-12-20');
    await cpr.getByLabel('Contract Value Before VAT').fill('10000');
    await cpr.getByRole('button',{name:'Save Client Purchase Order'}).click();
    await setup.waitFor({state:'hidden'});
    assert.equal(masterRequests[2].state,'approved');
    assert.equal(masterRequests[2].payload.project_id,20);
    assert.equal(await page.locator('[data-key=poDate]').inputValue(),'2026-12-20');
    await page.locator('#save-record').click();
    await page.getByText('Saved to the shared Supabase workspace.',{exact:true}).waitFor();
    assert.equal(draft.id,draftId);assert.equal(draft.ref,ref);assert.equal(draft.sharedOrderId,200);assert.equal(draft.po,'PO-200');assert.equal(draft.projectFinalPayment,'2028-02-01');
    await page.locator('#budget-detail-close').click();
    const budgetRow=page.locator('[data-budget-keywords]');
    assert(await budgetRow.isVisible());assert((await budgetRow.innerText()).includes('10,000.00'));
    await page.locator('#register-search').fill('not-a-real-budget');assert.equal(await budgetRow.isVisible(),false);
    await page.locator('#register-search').fill('New Test Project');assert(await budgetRow.isVisible());
    await budgetRow.getByRole('button',{name:'Open',exact:true}).click();
    assert(await page.locator('#budget-detail-editor').isVisible());
    const tabs=page.locator('#budget-detail-tabs');
    for(const label of ['Materials Used','Direct Labor','Rented Machinery & Equipment','Logistics & Other Services','Subcontractors','Project Assets','Tools, Safety & Consumables','Administrative & General Costs','Billing & Collections','Excel Import','Budget Dashboard'])assert(await tabs.getByRole('button',{name:label,exact:true}).isVisible(),label);
    await tabs.getByRole('button',{name:'Budget Dashboard',exact:true}).click();
    assert(await page.getByRole('heading',{name:'Budget Dashboard',exact:true}).isVisible());
    await page.locator('#budget-detail-close').click();
    // Simulate independent approval and a new actual-entry-only assignment on fixture, not production.
    draft={...draft,workflow:'approved',mayEdit:false,mayEnterActualCosts:true,mayEditOtherActuals:false};
    await page.locator('#register-reload').click();await budgetRow.getByRole('button',{name:'Add Actual Costs',exact:true}).click();
    await tabs.getByRole('button',{name:'Administrative & General Costs',exact:true}).click();
    await page.getByRole('button',{name:'Add Detailed',exact:true}).click();
    await page.locator('[data-key=class][data-row="0"]').selectOption('Fixed OPEX');
    await page.locator('[data-key=item][data-row="0"]').fill('Office expenses');
    await page.locator('[data-key=date][data-row="0"]').fill('2027-01-01');
    await page.locator('[data-key=amount][data-row="0"]').fill('250');
    await page.locator('[data-key=source][data-row="0"]').fill('ACT-ADMIN-001');
    await page.locator('#save-record').click();
    await page.getByText('Saved to the shared Supabase workspace.',{exact:true}).waitFor();
    assert.equal(draft.data.actual.administrative[0].amount,'250');assert.equal(draft.data.plan.administrative,undefined);
    await tabs.getByRole('button',{name:'Excel Import',exact:true}).click();
    assert(await page.locator('#excel-file').isEnabled());
    await tabs.getByRole('button',{name:'Billing & Collections',exact:true}).click();
    assert(await page.locator('#save-record').isDisabled());
   }
   assert.deepEqual(errors,[],mode+' runtime or inline CSP errors');
   await ctx.close();
  }
  console.log('PASS: real Chromium executes strict-CSP Pricing and Finance workflow; authorized mock Finance, Creator and Budget startup make correct endpoint calls and expose their tabs');
 }finally{await browser.close();}
})().catch(e=>{console.error(e);process.exit(1)});
