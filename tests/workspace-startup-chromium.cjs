const assert=require('node:assert/strict'),fs=require('node:fs/promises'),path=require('node:path');
const {chromium}=require('playwright');const serverless=require('@sparticuz/chromium');
const root=path.resolve(__dirname,'..');
const origin='https://mock-budget.test';
(async()=>{
 const browser=await chromium.launch({executablePath:await serverless.executablePath(),args:serverless.args.filter(x=>x!=='--single-process'),headless:true});
 try{
  for(const mode of ['finance-workflow','creator-pricing','budget','budget-shared','budget-excel','budget-report-permissions','budget-own-summary','budget-commercial']){
   const ctx=await browser.newContext();await ctx.addInitScript(()=>sessionStorage.setItem('budget-v2-session',JSON.stringify({token:'synthetic-fixture-token',refresh:'synthetic-fixture-refresh',expires:Date.now()+120000})));
   const page=await ctx.newPage();page.setDefaultTimeout(9000);const calls=[],errors=[];
   const masterRequests=[],customers=[{id:68,name:'عميل تجريبي',department_id:5},{id:1,name:'Existing Customer',department_id:5},{id:9,name:'Another Customer',department_id:6}];
   const projects=[{id:23,name:'مشروع تجريبي',customer_id:68,department_id:5,cost_category:'Industrial Construction & Fabrication',start_date:'2026-12-01',end_date:'2027-04-30'},{id:10,name:'Existing Project',customer_id:1,department_id:5,cost_category:'Industrial Construction & Fabrication',start_date:'2026-12-01',end_date:'2027-04-30',delivery_date:'2027-03-31',final_payment_date:'2027-05-31'},{id:11,name:'Additional Project',customer_id:1,department_id:5},{id:90,name:'Unrelated Project',customer_id:9,department_id:6}];
   const orders=[{id:100,po:'PO-100',erp_code:'ERP-100',customer:'Existing Customer',customer_id:1,project:'Existing Project',project_id:10,department:'Fabrication',department_id:5},{id:101,po:'PO-101',erp_code:'ERP-101',customer:'Existing Customer',customer_id:1,project:'Existing Project',project_id:10,department:'Fabrication',department_id:5},{id:110,po:'PO-110',customer:'Existing Customer',customer_id:1,project:'Additional Project',project_id:11,department:'Fabrication',department_id:5}];
   orders.push({id:123,po:'Demo-05202525255',erp_code:'ERP 001',customer:'عميل تجريبي',customer_id:68,project:'مشروع تجريبي',project_id:23,department:'Fabrication',department_id:5,contract_value:1250000,client_po_date:null,project_category:'Industrial Construction & Fabrication',project_definition_start:'2026-12-01',project_definition_end:'2027-04-30'});
   const companyA='00000000-0000-0000-0000-000000000011',companyB='00000000-0000-0000-0000-000000000012';
   const companies=[{id:companyA,name:'Power Energy Fixture',departments:[{id:5,name:'Fabrication',can_start:true,can_edit:true,can_create_budget:true},{id:6,name:'Financial',can_start:true,can_edit:true,can_create_budget:true},{id:7,name:'Restricted Department',can_start:false,can_edit:false,can_create_budget:false}]},{id:companyB,name:'Secondary Company Fixture',departments:[{id:8,name:'Secondary Operations',can_start:true,can_edit:true,can_create_budget:true}]}];
   for(const row of [...customers,...projects,...orders])row.company_id=companyA;
   const companyC='00000000-0000-0000-0000-000000000013';
   const sharedCustomer={id:500,name:'External Shared Customer',company_id:companyC,company_name:'Origin Company',department_id:9,department_name:'Source Department'};
   const sharedProject={id:501,name:'External Shared Project',customer_id:500,company_id:companyC,company_name:'Origin Company',department_id:9,department_name:'Source Department',cost_category:'Technical Services'};
   const sharedOrder={id:502,po:'EXT-PO-502',erp_code:'EXT-ERP-502',customer_id:500,customer:sharedCustomer.name,project_id:501,project:sharedProject.name,company_id:companyC,company_name:'Origin Company',department_id:9,department_name:'Source Department',project_category:'Technical Services'};
   const sharedProjects=[sharedProject];
   const scopes=['request','department','customer','project','company'];
   const refBudget=(id,ref,co,coName,dep,depName,amount,workflow='approved',mayViewReports=true)=>({id,ref,companyId:co,companyName:coName,departmentId:dep,department:depName,customer:sharedCustomer.name,project:sharedProject.name,sourceCustomerId:500,sourceProjectId:501,sharedReferenceOrderId:502,sharedOrderId:502,independentReference:true,referenceCompanyName:'Origin Company',referenceDepartmentName:'Source Department',po:sharedOrder.po,clientPurchaseRequestNumber:sharedOrder.erp_code,poDate:'2026-12-20',orderStatus:'Purchase order received',projectValueBeforeVat:1000,projectValueAfterVat:1150,type:'Technical Services',version:1,workflow,mayViewReports,mayViewReportKinds:mayViewReports?scopes:[],mayExportReports:mayViewReports,mayEdit:workflow==='draft',mayEnterActualCosts:false,mayEditOtherActuals:false,data:{plan:{materials:[{mode:'Monthly',department:depName,class:'Variable OPEX',date:'2027-01',amount:String(amount)}]},actual:{}}});
   const refRows=[refBudget('b1','EST-REFOWN0001',companyA,'Power Energy Fixture',6,'Financial',1000),refBudget('b2','EST-REFOWN0002',companyB,'Secondary Company Fixture',8,'Secondary Operations',1500),refBudget('b3','EST-REFOWN0003',companyB,'Secondary Company Fixture',10,'Draft department',300,'draft'),refBudget('b4','EST-REFOWN0004',companyB,'Secondary Company Fixture',11,'Restricted report',999,'approved',false)];
   let draft,failNextSave=false,mergeCalls=[];
   let reportScopes=mode==='budget-own-summary'?[]:mode==='budget-report-permissions'?['request','customer']:scopes;
   if(mode==='budget-own-summary'){for(const o of refRows){o.mayViewReportKinds=[];o.mayViewReports=false;o.mayViewOwnBudgetSummary=false;}refRows[0].mayViewOwnBudgetSummary=true;refRows[0].workflow='draft';refRows[0].mayEdit=true;refRows[1].companyId=companyA;refRows[1].departmentId=refRows[0].departmentId;refRows[1].workflow='draft';refRows[1].mayEdit=true;}
   if(mode==='budget-report-permissions'){
    refRows[0].mayViewReportKinds=['request'];refRows[0].mayExportReports=false;
    // Full-scope summary fixture; actual regular invoices are distinct from advance and cash.
    const summary=refRows[0];
    summary.projectValueBeforeVat=10000;summary.projectValueAfterVat=11500;
    summary.rates={plan:{admin:10},actual:{admin:5}};
    summary.data.plan.labor=[{mode:'Monthly',department:'Financial',class:'Variable OPEX',date:'2027-01',amount:'2000'}];
    summary.data.plan.billing=[{kind:'Invoice',date:'2027-01-15',gross:10000,invoice:'EST-1',due:'2027-02-15'}];
    summary.data.actual.materials=[{mode:'Monthly',department:'Financial',class:'Variable OPEX',date:'2027-01',amount:'750',source:'A1'}];
    summary.data.actual.labor=[{mode:'Monthly',department:'Financial',class:'Variable OPEX',date:'2027-01',amount:'1250',source:'A2'}];
    summary.data.actual.billing=[{kind:'Issued invoice',date:'2027-02-01',invoice:'I1',gross:4000},{kind:'Issued advance invoice',date:'2027-01-01',invoice:'ADV1',gross:1500},{kind:'Actual receipt',date:'2027-02-10',invoice:'R1',link:'I1',gross:1000}];

    refRows[1].mayViewReportKinds=['customer'];refRows[1].mayExportReports=true;refRows[1].customer='Customer authorized only';refRows[1].po='AUTHORIZED-CUSTOMER-PO';
    refRows[2].mayViewReportKinds=[];refRows[2].customer='Operational only customer';refRows[2].po='OPERATIONAL-ONLY-PO';
   }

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
      budget_v2_access:{active_account:true,system_admin:false,can_view:false},budget_v2_pricing_access:access,
      budget_v2_current_user_name:{display_name:'Synthetic user'},budget_v2_pricing_finance_role_mode_access:false,budget_v2_pricing_finance_delete_access:false,
      budget_v2_pricing_line_inbox_stages:creator?['creator','project','purchasing','issue']:['finance'],
      budget_v2_pricing_master_data:{customers:[],projects:[],departments:[],orders:[]},budget_v2_pricing_categories:[],budget_v2_pricing_tender_catalog:{items:[],suppliers:[],item_groups:[],orders:[]},
      budget_v2_pricing_workspace_list:[],project_budget_catalog:{access:{can_view:true,can_input:mode.startsWith('budget'),report_scopes:reportScopes},departments:[{name:'Fabrication'}],orders},project_budget_list:{records:['budget-shared','budget-report-permissions','budget-own-summary'].includes(mode)?[...refRows,...(draft?[draft]:[])]:draft?[draft]:[],after:null},
      project_budget_master_workspace:{can_start:mode.startsWith('budget'),can_edit:mode.startsWith('budget'),company:'Power Energy Fixture',company_id:companyA,companies,department:'Financial',department_id:6,departments:[{id:5,name:'Fabrication',can_start:true,can_edit:true},{id:6,name:'Financial',can_start:true,can_edit:true}],customers,projects,requests:masterRequests},
      project_budget_master_pm_workspace:{orders:[],managers:[]}

     };
     const write=route.request().postDataJSON();
     if(mode==='budget-shared'||mode==='budget-excel'||mode==='budget-commercial'){
      model.project_budget_catalog.shared_orders=[sharedOrder];
      model.project_budget_master_workspace.shared_customers=[sharedCustomer];
      model.project_budget_master_workspace.shared_projects=sharedProjects;
      if(name==='project_budget_merge_preview'){
       mergeCalls.push(write);
       const chosen=refRows.filter(o=>write.p_ids.includes(o.id)&&o.mayViewReports&&(!write.p_approved_only||o.workflow==='approved'));
       assert.equal(chosen.length,write.p_ids.length);model[name]={records:chosen};
      }
     }
     if(name==='project_budget_master_submit'){
      const row={id:write.p_id,kind:write.p_kind,payload:write.p_data,department_id:write.p_data.department_id,company_id:write.p_data.company_id,state:'department'};
      if(row.kind==='customer'){Object.assign(row,{state:'approved',canonical_id:2,registered_directly:true});customers.push({id:2,name:row.payload.name,department_id:Number(row.department_id),company_id:row.company_id});}
      if(row.kind==='project'){Object.assign(row,{state:'approved',canonical_id:20,registered_directly:true});if(row.payload.shared_global){sharedProjects.push({id:20,...row.payload,department_id:null,company_id:null,shared_global:true});}else projects.push({id:20,...row.payload,department_id:Number(row.department_id)});}
      if(row.kind==='cpr'){Object.assign(row,{state:'approved',canonical_id:200,registered_directly:true});orders.push({id:200,po:row.payload.order_number,erp_code:row.payload.code,client_po_date:row.payload.client_po_date,contract_value:row.payload.contract_value,customer:'New Test Customer',customer_id:2,company_id:row.company_id,project:'New Test Project',project_id:20,project_category:'Technical Services',billing_type:row.payload.billing_type,department:'Fabrication',department_id:5,delivery_date:'2027-11-30',final_payment_date:'2028-02-01'});}
      masterRequests.push(row);model[name]=row;
     }
     if(name==='project_budget_action'){
      if(write.p_action==='save'){
       if(failNextSave){failNextSave=false;return route.fulfill({status:400,json:{message:'Fixture save rejected'},headers:{'access-control-allow-origin':'*'}});}
       draft={...write.p_payload,id:write.p_id,version:(draft?.version||0)+1,workflow:'draft',mayViewReportKinds:mode==='budget-shared'?[]:scopes,mayExportReports:true,mayEdit:true,mayEnterActualCosts:false,mayEditOtherActuals:false};
      }else if(write.p_action==='save_actual_costs'){
       assert.equal(draft.workflow,'approved');
       assert.deepEqual(Object.keys(write.p_payload).sort(),['administrative','assets','contract','equipment','labor','materials','services','supplies']);
       draft={...draft,version:draft.version+1,data:{...draft.data,actual:{...draft.data.actual,...write.p_payload}}};
      }else if(write.p_action==='save_actual_excel'){
       assert.equal(draft.mayEnterActualCosts,true);assert.equal(draft.mayEditOtherActuals,true);assert.deepEqual(Object.keys(write.p_payload).sort(),['billing','costs']);
       draft={...draft,version:draft.version+1,data:{...draft.data,actual:{...draft.data.actual,...write.p_payload.costs,billing:write.p_payload.billing}}};
      }else if(write.p_action==='save_billing_actuals'){
       assert.equal(draft.mayEditOtherActuals,true);draft={...draft,version:draft.version+1,data:{...draft.data,actual:{...draft.data.actual,billing:write.p_payload}}};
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
    assert(await page.getByRole('heading',{name:'Budget Information',exact:true}).isVisible());
    assert.equal(await page.locator('.erp-user-guide').count(),0);
    assert.equal(await page.locator('#budget-detail-editor').evaluate(el=>el.tagName),'SECTION');
    // Cost navigation is available even before the header is filled in.
    await page.getByRole('button',{name:'Budget Cost Items',exact:true}).click();
    await page.getByRole('heading',{name:'Materials Used',exact:true}).waitFor();
    assert(await page.getByRole('button',{name:'Add Monthly',exact:true}).isDisabled());
    await page.getByText('Select your company and department in Budget Information before entering estimated cost rows.',{exact:false}).waitFor();
    await page.getByRole('button',{name:'Budget Information',exact:true}).click();
    const company=page.locator('#budget-company'),department=page.locator('#budget-department');
    await company.locator('option',{hasText:'Power Energy Fixture'}).waitFor({state:'attached'});
    await company.selectOption(companyB);
    assert.equal(await department.locator('option',{hasText:'Secondary Operations'}).count(),1);
    assert.equal(await department.locator('option',{hasText:'Fabrication'}).count(),0);
    await company.selectOption(companyA);
    assert.equal(await department.locator('option',{hasText:'Restricted Department'}).evaluate(el=>el.disabled),true);
    await department.selectOption('5');
    await page.getByLabel('Project results',{exact:true}).locator('option',{hasText:'مشروع تجريبي'}).waitFor({state:'attached'});
    await page.locator('#budget-project-intake').getByLabel('Project',{exact:true}).fill('مشروع');
    await page.getByLabel('Project results',{exact:true}).selectOption('23');
    assert.equal(await page.locator('[data-key=projectStart]').inputValue(),'2026-12-01');
    assert.equal(await page.locator('[data-key=customer]').isVisible(),false);
    assert.equal(await page.locator('[data-key=project]').isVisible(),false);
    // Reproduce actual reported scenario: existing PO with no recorded date, prefilled project category.
    await page.getByLabel('Client Purchase Order Number results',{exact:true}).selectOption('123');
    assert.equal(await page.locator('[data-key=poDate]').inputValue(),'');
    assert(await page.locator('[data-key=type]').isEnabled());
    assert(await page.locator('[data-key=orderStatus]').isEnabled());
    await page.locator('[data-key=type]').selectOption({label:'Technical Services'});
    await page.locator('[data-key=orderStatus]').selectOption({label:'Preliminary — awaiting purchase order'});
    assert.equal(await page.locator('[data-key=type]').inputValue(),'Technical Services');
    await page.locator('[data-key=orderStatus]').selectOption({label:'Purchase order received'});
    await page.getByLabel('Client Purchase Order Number results',{exact:true}).selectOption('123');
    assert.equal(await page.locator('[data-key=type]').inputValue(),'Technical Services');
    assert.equal(await page.locator('[data-key=requestRef]').inputValue(),'ERP 001');
    assert.equal(await page.locator('[data-key=projectValueBeforeVat]').inputValue(),'1250000');
    failNextSave=true;
    await page.locator('#save-record').click();
    await page.getByText('Fixture save rejected',{exact:true}).waitFor();
    assert(await page.locator('#budget-detail-editor').isVisible());
    await page.locator('#save-record').click();
    await page.getByText('Budget draft saved.',{exact:true}).waitFor();assert(await page.locator('#budget-detail-editor').isVisible());await page.locator('#close-record').click();
    assert.equal(draft.sharedOrderId,123);assert.equal(draft.poDate,'');assert.equal(draft.type,'Technical Services');
    assert.equal(draft.workflow,'draft');assert.equal(await page.locator('#budget-detail-editor').isVisible(),false);
    // Reset the isolated fixture only and verify mismatched PO/ERP pair stays on form.
    draft=undefined;await page.locator('#register-reload').click();
    await page.getByRole('button',{name:'New Budget',exact:true}).click();
    await company.selectOption(companyA);await department.selectOption('5');
    await page.getByLabel('Project results',{exact:true}).selectOption('10');
    await page.getByRole('button',{name:'Add New Client Purchase Order',exact:true}).click();
    const mismatched=page.getByRole('dialog',{name:'Add Client Purchase Order',exact:true});
    await mismatched.getByLabel('Client Purchase Order Number').fill('PO-100');
    await mismatched.getByLabel('ERP Code').fill('ERP-101');
    await mismatched.getByRole('button',{name:'Save Client Purchase Order'}).click();
    await mismatched.getByText('The purchase order number and ERP code do not match the same registered order.',{exact:false}).waitFor();
    assert.equal(masterRequests.length,0);
    await mismatched.getByLabel('ERP Code').fill('UNREGISTERED-ERP');
    await mismatched.getByRole('button',{name:'Save Client Purchase Order'}).click();
    await mismatched.getByText('The purchase order number and ERP code do not match the same registered order.',{exact:false}).waitFor();
    assert.equal(masterRequests.length,0);
    await mismatched.getByLabel('ERP Code').fill('ERP-100');
    await mismatched.getByRole('button',{name:'Save Client Purchase Order'}).click();
    await mismatched.waitFor({state:'hidden'});assert.equal(masterRequests.length,0);
    assert.equal(await page.locator('[data-key=requestRef]').inputValue(),'ERP-100');
    await page.locator('[data-key=orderStatus]').selectOption({label:'Preliminary — awaiting purchase order'});
    // Direct new master registration from the information page, no extra selector page.
    await page.getByRole('button',{name:'Add New Customer',exact:true}).click();
    const creation=page.getByRole('dialog',{name:'Add New Customer',exact:true});
    await creation.getByLabel('Customer Name').fill('New Test Customer');
    await creation.getByRole('button',{name:'Save Customer'}).click();
    await creation.waitFor({state:'hidden'});
    assert.equal(masterRequests[0].kind,'customer');assert.equal(masterRequests[0].state,'approved');assert.equal(String(masterRequests[0].department_id),'5');
    assert.equal(masterRequests[0].company_id,companyA);
    await page.getByRole('button',{name:'Add New Project',exact:true}).click();
    const project=page.getByRole('dialog',{name:'Add New Project Details',exact:true});
    await project.getByLabel('Project Name').fill('New Test Project');
    await project.getByLabel('Budget Cost / Project Category').selectOption({label:'Technical Services'});
    await project.getByLabel('Project Start Date').fill('2027-01-01');await project.getByLabel('Project Closure Date').fill('2027-12-31');
    await project.getByLabel('Customer Delivery Date').fill('2027-11-30');await project.getByLabel('Expected Final Payment Date').fill('2028-02-01');
    await project.getByRole('button',{name:'Save Project'}).click();await project.waitFor({state:'hidden'});
    assert.equal(String(masterRequests[1].payload.customer_id),'2');assert.equal(masterRequests[1].payload.cost_category,'Technical Services');assert.equal(masterRequests[1].payload.delivery_date,'2027-11-30');
    await page.locator('[data-key=orderStatus]').selectOption({label:'Preliminary — awaiting purchase order'});
    const ref=await page.locator('[data-key=requestRef]').inputValue();assert.match(ref,/^EST-[0-9A-F]{10}$/);
    await page.locator('[data-key=projectValueBeforeVat]').fill('10000');
    await page.locator('[data-key=projectVatRate]').fill('15');
    await page.getByRole('button',{name:'Budget Cost Items',exact:true}).click();
    await page.getByRole('heading',{name:'Materials Used',exact:true}).waitFor();
    await page.getByRole('button',{name:'Budget Information',exact:true}).click();
    assert.equal(await page.locator('[data-key=projectValueAfterVat]').inputValue(),'11500');
    await page.getByRole('button',{name:'Budget Cost Items',exact:true}).click();
    await page.getByRole('button',{name:'Add Monthly',exact:true}).click();
    await page.locator('[data-key=class][data-row="0"]').selectOption('Variable OPEX');
    await page.locator('[data-key=date][data-row="0"]').fill('2027-01');
    await page.locator('[data-key=amount][data-row="0"]').fill('450');
    await page.getByRole('button',{name:'Budget Information',exact:true}).click();
    assert(await page.locator('#budget-company').isDisabled());
    await page.getByRole('button',{name:'Budget Cost Items',exact:true}).click();
    assert.equal(await page.locator('[data-key=amount][data-row="0"]').inputValue(),'450');
    await page.locator('#save-record').click();
    await page.getByText('Budget draft saved.',{exact:true}).waitFor();assert(await page.locator('#budget-detail-editor').isVisible());await page.locator('#close-record').click();
    assert.equal(await page.locator('#budget-detail-editor').isVisible(),false);
    assert.equal(draft.projectValueBeforeVat,10000);assert.equal(draft.projectValueAfterVat,11500);assert.equal(draft.data.plan.materials[0].amount,'450');
    assert.equal(draft.ref,ref);assert.equal(draft.po,'');assert.equal(draft.customer,'New Test Customer');assert.equal(draft.project,'New Test Project');assert.equal(draft.projectFinalPayment,'2028-02-01');assert.equal(draft.companyId,companyA);assert.equal(draft.departmentId,5);const draftId=draft.id;
    await page.locator('[data-open-budget]').click();
    await page.locator('[data-key=orderStatus]').selectOption({label:'Purchase order received'});
    await page.getByRole('button',{name:'Add New Client Purchase Order',exact:true}).click();
    const cpr=page.getByRole('dialog',{name:'Add Client Purchase Order',exact:true});
    await cpr.getByLabel('Client Purchase Order Number').fill('PO-200');
    await cpr.getByLabel('ERP Code').fill('ERP-200');await cpr.getByLabel('Billing Type').selectOption('mixed');
    await cpr.getByLabel('Client Purchase Order Date').fill('2026-12-20');await cpr.getByLabel('Contract Value Before VAT').fill('10000');
    await cpr.getByRole('button',{name:'Save Client Purchase Order'}).click();await cpr.waitFor({state:'hidden'});
    assert.equal(masterRequests[2].state,'approved');
    assert.equal(masterRequests[2].payload.project_id,20);
    assert.equal(await page.locator('[data-key=poDate]').inputValue(),'2026-12-20');
    await page.locator('#save-record').click();
    await page.getByText('Budget draft saved.',{exact:true}).waitFor();assert(await page.locator('#budget-detail-editor').isVisible());await page.locator('#close-record').click();
    assert.equal(draft.id,draftId);assert.equal(draft.ref,ref);assert.equal(draft.sharedOrderId,200);assert.equal(draft.po,'PO-200');assert.equal(draft.projectFinalPayment,'2028-02-01');
    const budgetRow=page.locator('[data-budget-keywords]');
    assert(await budgetRow.isVisible());assert((await budgetRow.innerText()).includes('10,000.00'));
    await page.locator('#register-search').fill('not-a-real-budget');assert.equal(await budgetRow.isVisible(),false);
    await page.locator('#register-search').fill('New Test Project');assert(await budgetRow.isVisible());
    await budgetRow.getByRole('button',{name:'Open',exact:true}).click();
    assert(await page.locator('#budget-detail-editor').isVisible());
    const tabs=page.locator('#budget-detail-tabs');
    await tabs.getByRole('button',{name:'Budget Cost Items',exact:true}).click();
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
    await page.locator('[data-key=source][data-row="0"]').fill('ACT-ADMIN-001');await page.locator('[data-key=movementType][data-row="0"]').fill('Journal');
    await page.locator('#save-record').click();
    await page.getByText('Actuals saved.',{exact:true}).waitFor();
    assert.equal(draft.data.actual.administrative[0].amount,'250');assert.equal(draft.data.plan.administrative,undefined);
    await tabs.getByRole('button',{name:'Excel Import',exact:true}).click();
    assert(await page.locator('#excel-file').isEnabled());
    await tabs.getByRole('button',{name:'Billing & Collections',exact:true}).click();
    assert(await page.locator('#save-record').isDisabled());
   }
   if(mode==='budget-shared'){
    await page.getByRole('button',{name:'New Budget',exact:true}).click();
    const company=page.locator('#budget-company'),department=page.locator('#budget-department');
    await company.locator('option',{hasText:'Power Energy Fixture'}).waitFor({state:'attached'});
    await company.selectOption(companyA);await department.selectOption('5');
    await page.getByLabel('Customer results',{exact:true}).selectOption('500');
    assert.equal(await page.locator('#budget-project-intake').getByLabel('Customer',{exact:true}).inputValue(),'External Shared Customer');
    await page.getByRole('button',{name:'Add New Project',exact:true}).click();
    const globalDialog=page.getByRole('dialog',{name:'Add New Project Details',exact:true});
    assert.equal(await globalDialog.getByLabel('Company',{exact:true}).count(),0);assert.equal(await globalDialog.getByLabel('Department',{exact:true}).count(),0);
    await globalDialog.getByLabel('Project Name').fill('Shared Project No Department');
    await globalDialog.getByLabel('Budget Cost / Project Category').selectOption({label:'Technical Services'});
    await globalDialog.getByRole('button',{name:'Save Project'}).click();await globalDialog.waitFor({state:'hidden'});
    assert.equal(masterRequests[0].payload.shared_global,true);assert.equal(masterRequests[0].payload.customer_id,500);
    await page.getByLabel('Project results',{exact:true}).locator('option',{hasText:'Shared Project No Department'}).waitFor({state:'attached'});
    assert(await page.getByRole('button',{name:'Add New Client Purchase Order',exact:true}).isEnabled());
    await page.locator('#budget-project-intake').getByLabel('Project',{exact:true}).fill('External Shared Project');
    await page.getByLabel('Project results',{exact:true}).selectOption('501');
    assert.equal(await page.locator('#budget-project-intake').getByLabel('Project',{exact:true}).inputValue(),'External Shared Project');
    await page.getByLabel('Client Purchase Order Number results',{exact:true}).selectOption('502');
    assert.equal(await company.inputValue(),companyA);assert.equal(await department.inputValue(),'5');
    assert.equal(await page.locator('[data-key=requestRef]').inputValue(),'EXT-ERP-502');
    assert.equal(await page.locator('[data-key=projectValueBeforeVat]').inputValue(),'');
    await page.locator('[data-key=projectValueBeforeVat]').fill('200');
    await page.locator('[data-key=projectVatRate]').fill('15');
    await page.getByRole('button',{name:'Budget Cost Items',exact:true}).click();
    await page.getByRole('button',{name:'Add Monthly',exact:true}).click();
    assert.equal(await page.locator('[data-key=department][data-row="0"]').inputValue(),'Fabrication');
    await page.locator('[data-key=class][data-row="0"]').selectOption('Variable OPEX');
    await page.locator('[data-key=date][data-row="0"]').fill('2027-01');
    await page.locator('[data-key=amount][data-row="0"]').fill('100');
    await page.locator('#save-record').click();await page.getByText('Budget draft saved.',{exact:true}).waitFor();assert(await page.locator('#budget-detail-editor').isVisible());await page.locator('#close-record').click();
    assert.equal(draft.companyId,companyA);assert.equal(draft.departmentId,5);assert.equal(draft.sourceCustomerId,500);assert.equal(draft.sourceProjectId,501);assert.equal(draft.sharedReferenceOrderId,502);
    assert.equal(draft.projectValueBeforeVat,200);
    assert.equal(await page.locator('[data-budget-keywords]').count(),5);
    const originals=JSON.stringify(refRows);
    await page.locator('#register-merge').click();
    const dialog=page.locator('#budget-merge-dialog');assert(await dialog.isVisible());
    assert.equal(await dialog.locator('[data-merge-id]').count(),2);
    await dialog.locator('[data-merge-id="b1"]').check();await dialog.locator('[data-merge-id="b2"]').check();
    await dialog.locator('#budget-merge-preview').click();
    await dialog.getByRole('heading',{name:'Approved consolidated cost report'}).waitFor();
    assert.match(await dialog.locator('#budget-merge-result').innerText(),/2,500.00 SAR/);
    assert.equal(mergeCalls[0].p_approved_only,true);
    await dialog.locator('#budget-merge-mode').selectOption('comparison');
    assert.equal(await dialog.locator('[data-merge-id]').count(),3);
    await dialog.locator('[data-merge-id="b1"]').check();await dialog.locator('[data-merge-id="b3"]').check();await dialog.locator('#budget-merge-preview').click();
    await dialog.getByRole('heading',{name:'Comparison only · not an approval'}).waitFor();
    assert.match(await dialog.locator('#budget-merge-result').innerText(),/1,300.00 SAR/);assert.equal(mergeCalls[1].p_approved_only,false);
    assert.equal(JSON.stringify(refRows),originals);
    await dialog.locator('#budget-merge-close').click();
    // Returned department is excluded from approved consolidation but remains comparable.
    refRows[1].workflow='draft';await page.locator('#register-reload').click();
    await page.locator('#register-merge').click();assert(await dialog.locator('#budget-merge-preview').isDisabled());
    await dialog.locator('#budget-merge-mode').selectOption('comparison');assert.equal(await dialog.locator('[data-merge-id]').count(),3);
    await dialog.locator('#budget-merge-close').click();
   }
   if(mode==='budget-own-summary'){
    assert.equal(await page.getByRole('button',{name:'Reports',exact:true}).count(),0);
    assert.deepEqual(await page.locator('[data-summary-budget]').evaluateAll(xs=>xs.map(x=>x.dataset.summaryBudget)),['b1']);
    await page.locator('[data-summary-budget="b1"]').click();
    assert(await page.locator('#budget-detail-title').innerText()==='Budget Summary');
    assert.equal(await page.locator('dialog[open]').count(),0);
    assert.match(await page.locator('.budget-summary-page').innerText(),/1,000.00 SAR/);
    assert.equal(await page.locator('#budget-detail-tabs').isHidden(),true);
    await page.locator('#budget-detail-close').click();
    await page.locator('[data-open-budget="b2"]').click();
    assert.equal(await page.locator('#budget-detail-tabs').getByRole('button',{name:'Budget Summary',exact:true}).count(),0);
    page.once('dialog',d=>d.accept());await page.locator('#budget-detail-close').click();
    await page.locator('[data-open-budget="b1"]').click();
    assert.equal(await page.locator('#budget-detail-tabs').getByRole('button',{name:'Budget Summary',exact:true}).count(),1);
   }
   if(mode==='budget-report-permissions'){
    assert.deepEqual(await page.locator('[data-summary-budget]').evaluateAll(els=>els.map(e=>e.dataset.summaryBudget)),['b1']);
    const summaryButton=page.locator('[data-summary-budget="b1"]');
    const adjacent=await summaryButton.evaluate(el=>({parent:el.parentElement.className,previous:el.previousElementSibling.textContent,next:el.nextElementSibling.textContent}));
    assert.match(adjacent.parent,/row-actions/);
    assert.equal(adjacent.previous,'Open');
    assert.equal(adjacent.next,'Add Actual Costs');
    await page.setViewportSize({width:1280,height:720});
    const loc=await summaryButton.boundingBox();
    assert(loc&&loc.x>=0&&loc.x+loc.width<=1280,'Authorized summary action is visible without horizontal scroll at desktop width');


    const beforeCalls=calls.length;
    await page.locator('[data-summary-budget="b1"]').click();
    const summary=page.locator('.budget-summary-page');
    await summary.waitFor({state:'visible'});
    assert.equal(await page.locator('dialog[open]').count(),0);
    assert.equal(await page.locator('#budget-detail-tabs').isHidden(),true);
    assert.equal(await page.locator('#save-record').count(),0);
    const row=label=>summary.getByRole('row').filter({has:page.getByRole('rowheader',{name:label,exact:true})});
    const cells=async label=>row(label).getByRole('cell').allTextContents();
    assert.deepEqual(await cells('Materials Used'),['1,000.00 SAR','750.00 SAR','-250.00 SAR','-25.0%']);
    assert.deepEqual(await cells('Total Direct Costs'),['3,000.00 SAR','2,000.00 SAR','-1,000.00 SAR','-33.3%']);
    assert.deepEqual(await cells('Total Project Costs'),['3,300.00 SAR','2,100.00 SAR','-1,200.00 SAR','-36.4%']);
    if(process.env.BUDGET_FORM_SCREENSHOTS)await page.screenshot({path:process.env.BUDGET_FORM_SCREENSHOTS+'/budget-summary-desktop.png',fullPage:true});
    assert.deepEqual(await cells('Sales / regular invoices excl. VAT'),['10,000.00 SAR','4,000.00 SAR']);
    assert.deepEqual(await cells('Project profit / (loss)'),['6,700.00 SAR','1,900.00 SAR']);
    assert.deepEqual(await cells('Profit margin on sales (%)'),['67.0%','47.5%']);
    assert.deepEqual(await cells('Markup on costs (%)'),['203.03%','90.48%']);
    assert.deepEqual(await cells('Contract value less costs incurred'),['7,900.00 SAR']);
    assert.deepEqual(await cells('Advance invoices excl. VAT'),['0.00 SAR','1,500.00 SAR']);
    assert.equal(calls.slice(beforeCalls).filter(x=>x==='project_budget_action').length,0);
    await page.locator('#budget-detail-close').click();
    await summary.waitFor({state:'detached'});
    const edges=await page.evaluate(()=>{
      const o=structuredClone(saved.find(x=>x.id==='b1'));
      o.data={plan:{},actual:{}};o.rates={};o.projectValueBeforeVat='';const missing=budgetSummaryModel(o);
      o.projectValueBeforeVat=100;const zeroCost=budgetSummaryModel(o);
      o.data.actual.materials=[{mode:'Monthly',department:'Financial',class:'Variable OPEX',date:'2027-01',amount:'120'}];const loss=budgetSummaryModel(o);
      return [missing.estimated.profit,missing.actual.profit,zeroCost.estimated.markup,loss.actual.profit,loss.actual.margin,loss.actual.markup,loss.remaining.profit];
    });
    assert.deepEqual(edges,[null,null,null,-12000,null,-100,-2000]);
    const directTotals=await page.evaluate(()=>{
      const o=structuredClone(saved.find(x=>x.id==='b1'));o.data.plan.administrative=[{mode:'Monthly',date:'2027-01',amount:'100',department:'Financial',class:'Fixed OPEX'}];o.rates.plan={};const m=budgetSummaryModel(o);return [m.direct.plan,m.total.plan];
    });
    assert.deepEqual(directTotals,[300000,310000]);

    const finance=await page.evaluate(()=>{
      const o={projectStart:'2027-01-01',projectEnd:'2027-08-31',rates:{plan:{finance:10,admin:20,reserve:10}},data:{plan:{materials:[{mode:'Monthly',date:'2027-01',amount:120000,department:'Financial',class:'Variable OPEX'}]},actual:{}}};
      const months=financingMonths(o),calc=costLines(o,'plan'),by=k=>calc.lines.filter(x=>x.key===k).reduce((n,x)=>n+x.cents,0);
      return [months,by('finance'),by('admin'),by('reserve'),financingMonths({...o,projectEnd:'2027-09-01'}),financingMonths({...o,projectStart:'2027-01-15',projectEnd:'2027-02-14'}),financingMonths({...o,projectEnd:''})];
    });
    assert.deepEqual(finance,[8,988470,2400000,1200000,9,1,null]);
    const reducing=await page.evaluate(()=>{
      const o={projectStart:'2027-01-01',projectEnd:'2027-03-31',rates:{plan:{finance:12},actual:{finance:12}},data:{plan:{materials:[{mode:'Monthly',date:'2027-01',amount:120000,department:'Financial',class:'Variable OPEX'}],billing:[{kind:'Invoice',date:'2027-01-15',basis:'Fixed date',due:'2027-02-01',gross:20000},{kind:'Invoice',date:'2027-02-15',basis:'Fixed date',due:'2027-03-01',gross:100000}]},actual:{billing:[{kind:'Actual receipt',date:'2027-02-01',gross:20000},{kind:'Issued invoice',date:'2027-03-01',gross:100000}]} }};
      const p=financingSchedule(o,'plan',12000000),a=financingSchedule(o,'actual',12000000,'2027-03-31'),charges=costLines(o,'plan').lines.filter(x=>x.key==='finance').map(x=>[x.month,x.cents]);
      return {plan:p.total,actual:a.total,remaining:p.remaining,principal:p.rows.map(x=>x.opening),charges};
    });
    assert.deepEqual(reducing,{plan:223412,actual:323412,remaining:223412,principal:[12000000,10120000,221200],charges:[['2027-01',120000],['2027-02',101200],['2027-03',2212]]});
    const overdue=await page.evaluate(()=>{
      const o={projectStart:'2027-01-01',projectEnd:'2027-03-31',rates:{plan:{finance:12},actual:{}},data:{plan:{billing:[{kind:'Invoice',date:'2027-01-01',basis:'Fixed date',due:'2027-02-01',gross:125000}]},actual:{billing:[{kind:'Issued invoice',date:'2027-03-01',gross:125000},{kind:'Actual receipt',date:'2027-05-01',gross:125000}]}}};
      const base=12000000;
      return [financingSchedule(o,'plan',base).total,financingSchedule(o,'actual',base,'2027-04-15').total,financingTimingImpact(o,base,'2027-04-15').delay,financingSchedule(o,'actual',base,'2027-06-15').total,financingSchedule(o,'actual',base,'2026-12-31').total];
    });
    assert.deepEqual(overdue,[120000,487248,367248,487248,0]);



    await page.locator('[data-open-budget="b1"]').click();
    await page.locator('#budget-detail-tabs').getByRole('button',{name:'Budget Summary',exact:true}).click();
    assert.match(await page.locator('#workspace').innerText(),/6,700.00 SAR/);
    await page.locator('#budget-detail-close').click();
    await page.getByRole('button',{name:'Reports',exact:true}).click();
    assert.deepEqual(await page.locator('[data-scope]').allTextContents(),['Request Comparison','Customer Comparison']);
    assert.equal(await page.locator('#print-report').count(),0);
    assert.equal(await page.locator('#scope-value option').count(),1);
    assert.match(await page.locator('#scope-value').innerText(),/EXT-PO-502/);
    assert.doesNotMatch(await page.locator('#workspace').innerText(),/OPERATIONAL-ONLY-PO|AUTHORIZED-CUSTOMER-PO/);
    assert.equal(await page.getByRole('button',{name:'Portfolio Dashboard',exact:true}).count(),0);
    await page.getByRole('button',{name:'Customer Comparison',exact:true}).click();
    assert.match(await page.locator('#scope-value').innerText(),/Customer authorized only/);
    assert.doesNotMatch(await page.locator('#workspace').innerText(),/OPERATIONAL-ONLY-PO|EXT-PO-502/);
    assert.equal(await page.locator('#print-report').count(),1);
    await page.getByRole('button',{name:'Budget Register',exact:true}).click();
    assert.equal(await page.locator('#register-merge').count(),0);
    reportScopes=[];await page.locator('#register-reload').click();
    await page.getByText('Shared records refreshed.',{exact:true}).waitFor();
    assert.equal(await page.getByRole('button',{name:'Reports',exact:true}).count(),0);
    assert.equal(await page.locator('[data-summary-budget]').count(),0);
   }
   if(mode==='budget-commercial'){
    await page.getByRole('button',{name:'New Budget',exact:true}).click();
    const company=page.locator('#budget-company'),department=page.locator('#budget-department');await company.locator('option',{hasText:'Power Energy Fixture'}).waitFor({state:'attached'});
    await company.selectOption(companyA);await department.selectOption('5');
    await page.getByLabel('Customer results',{exact:true}).selectOption('500');await page.getByLabel('Project results',{exact:true}).selectOption('501');
    await page.getByLabel('Client Purchase Order Number results',{exact:true}).selectOption('502');
    const q=k=>page.locator('[data-key="'+k+'"]');
    await q('projectValueBeforeVat').fill('100000');await q('projectVatRate').fill('15');
    assert.equal(await q('projectVatAmount').inputValue(),'15000');assert.equal(await q('projectValueAfterVat').inputValue(),'115000');
    assert.equal(await q('projectValueAfterVat').evaluate(x=>x.readOnly),true);
    await q('projectDelivery').fill('2027-06-30');await q('advanceEnabled').selectOption('Yes');
    await q('advancePct').fill('20');await q('advanceRecoveryPct').fill('20');await q('advanceInvoiceDate').fill('2027-01-01');await q('advancePaymentDays').fill('5');
    await q('retentionPct').fill('10');await q('retentionBasis').selectOption('Customer delivery');await q('retentionDays').fill('90');
    await q('paymentBasis').selectOption('Invoice date');await q('paymentDays').fill('30');
    await page.setViewportSize({width:1440,height:1000});
    const layout=await page.evaluate(()=>{
      const v=document.querySelector('[data-key="projectValueBeforeVat"]'),l=v.closest('label'),r=v.getBoundingClientRect(),lr=l.getBoundingClientRect();
      return {columns:getComputedStyle(document.querySelector('.erp-information .erp-form-groups')).gridTemplateColumns.split(' ').length,sideBySide:r.left>lr.left+40&&Math.abs(r.top-lr.top)<12,groups:document.querySelectorAll('.erp-information .erp-form-group').length,overflow:document.documentElement.scrollWidth>window.innerWidth+2};
    });
    assert.deepEqual(layout,{columns:3,sideBySide:true,groups:3,overflow:false});
    if(process.env.BUDGET_FORM_SCREENSHOTS)await page.screenshot({path:process.env.BUDGET_FORM_SCREENSHOTS+'/budget-header-desktop.png',fullPage:true});
    await page.setViewportSize({width:390,height:844});
    assert.equal(await page.evaluate(()=>getComputedStyle(document.querySelector('.erp-information .erp-form-groups')).gridTemplateColumns.split(' ').length),1);
    assert.equal(await page.evaluate(()=>document.documentElement.scrollWidth>innerWidth+2),false);
    if(process.env.BUDGET_FORM_SCREENSHOTS)await page.screenshot({path:process.env.BUDGET_FORM_SCREENSHOTS+'/budget-header-mobile.png',fullPage:true});
    await page.setViewportSize({width:1440,height:1000});

    await page.getByRole('button',{name:'Budget Cost Items',exact:true}).click();await page.getByRole('button',{name:'Billing & Collections',exact:true}).click();
    assert.equal(await page.locator('#gross-vat-0').textContent(),'23,000.00 SAR');
    await page.getByRole('button',{name:'Add regular invoice',exact:true}).click();
    const i=k=>page.locator('[data-row="0"][data-key="'+k+'"]');
    await i('invoice').fill('INV-1');await i('date').fill('2027-02-01');assert.equal(await i('invoiceInputMode').count(),0);assert.equal(await i('paymentBasis').count(),0);assert.equal(await i('paymentDays').count(),0);assert.equal(await i('collectionOverride').count(),0);assert.equal(await i('retentionOverride').count(),0);assert.equal(await i('milestone').count(),0);await i('billingPercent').fill('50');
    assert.equal(await i('gross').inputValue(),'50000');assert.equal(await i('due').inputValue(),'2027-03-03');
    assert.equal(await page.locator('#retention-date-0').textContent(),'2027-09-28');
    assert.equal(await page.locator('#net-vat-0').textContent(),'41,000.00 SAR');
    await page.getByRole('button',{name:'Add regular invoice',exact:true}).click();
    const j=k=>page.locator('[data-row="1"][data-key="'+k+'"]');
    await j('invoice').fill('INV-2');await j('date').fill('2027-03-01');await j('gross').fill('50000');assert.equal(await j('billingPercent').inputValue(),'50');
    assert.equal(await j('due').inputValue(),'2027-03-31');
    assert.equal(await page.locator('.erp-billing-records').count(),1);
    assert.equal(await page.evaluate(()=>document.querySelector('.erp-form-table-wrap').scrollWidth>document.querySelector('.erp-form-table-wrap').clientWidth+2),false);
    if(process.env.BUDGET_FORM_SCREENSHOTS)await page.screenshot({path:process.env.BUDGET_FORM_SCREENSHOTS+'/budget-billing-desktop.png',fullPage:true});

    await page.locator('#save-record').click();await page.getByText('Budget draft saved.',{exact:true}).waitFor();assert(await page.locator('#budget-detail-editor').isVisible());await page.locator('#close-record').click();
    assert.equal(draft.projectVatAmount,15000);assert.equal(draft.projectValueAfterVat,115000);
    assert.equal(draft.data.plan.billing.length,3);assert.deepEqual(draft.data.plan.billing.map(x=>x.netCollectibleWithVat),[41000,41000,23000]);
    assert.equal(draft.data.plan.billing.reduce((a,x)=>a+x.vatAmount-(x.advanceVatApplied||0),0),15000);
    assert.equal(draft.data.plan.billing.reduce((a,x)=>a+x.netCollectibleWithVat+(x.kind==='Invoice'?Number(x.gross)*x.hold/100:0),0),115000);
    await page.locator('[data-open-budget]').click();await q('paymentDays').fill('60');await q('retentionDays').fill('30');
    await page.getByRole('button',{name:'Budget Cost Items',exact:true}).click();await page.getByRole('button',{name:'Billing & Collections',exact:true}).click();
    assert.equal(await i('due').inputValue(),'2027-04-02');assert.equal(await j('due').inputValue(),'2027-04-30');
    assert.equal(await page.locator('#retention-date-0').textContent(),'2027-07-30');
    await page.locator('#save-record').click();await page.getByText('Budget draft saved.',{exact:true}).waitFor();assert(await page.locator('#budget-detail-editor').isVisible());await page.locator('#close-record').click();
    assert.equal(draft.data.plan.billing[0].due,'2027-04-02');assert.equal(draft.data.plan.billing[0].paymentDays,undefined);
   }
   if(mode==='budget-excel'){
    await page.getByRole('button',{name:'New Budget',exact:true}).click();
    const company=page.locator('#budget-company'),department=page.locator('#budget-department');
    await company.locator('option',{hasText:'Power Energy Fixture'}).waitFor({state:'attached'});
    await company.selectOption(companyA);await department.selectOption('5');
    await page.getByLabel('Customer results',{exact:true}).selectOption('500');
    await page.getByLabel('Project results',{exact:true}).selectOption('501');
    await page.getByLabel('Client Purchase Order Number results',{exact:true}).selectOption('502');
    await page.locator('[data-key=projectValueBeforeVat]').fill('2000');await page.locator('[data-key=projectVatRate]').fill('15');
    await page.locator('[data-key="advanceEnabled"]').selectOption('Yes');
    await page.locator('[data-key="advancePct"]').fill('10');await page.locator('[data-key="advanceRecoveryPct"]').fill('10');
    await page.locator('[data-key="advanceInvoiceDate"]').fill('2027-01-01');
    await page.locator('[data-key="retentionPct"]').fill('5');await page.locator('[data-key="projectDelivery"]').fill('2027-06-30');await page.locator('[data-key="retentionDays"]').fill('30');await page.locator('[data-key="paymentDays"]').fill('30');
    await page.getByRole('button',{name:'Budget Cost Items',exact:true}).click();
    await page.getByRole('button',{name:'Direct Labor',exact:true}).click();
    for(const [i,basis,rate,hours,workers,expected] of [[0,'Monthly',4500,'',3,'150,682.50 SAR'],[1,'Daily',100,'',2,'66,970.00 SAR'],[2,'Hourly',30,'100',4,'22,200.00 SAR']]){
      await page.getByRole('button',{name:'Add Detailed',exact:true}).click();
      const f=k=>page.locator('[data-row="'+i+'"][data-key="'+k+'"]');
      assert.equal(await f('workers').inputValue(),'1');await f('workers').fill(String(workers));await f('job').fill('Labor '+i);await f('class').selectOption('Variable OPEX');
      await f('start').fill('2027-01-01');await f('end').fill('2027-06-30');
      await f('laborBasis').selectOption(basis);await f('laborRate').fill(String(rate));
      if(hours)await f('laborHours').fill(hours);
      await f('benefits').fill('85');assert((await page.locator('#value'+i).innerText()).includes(expected),basis);
      assert.equal(await f('divisor').count(),0);await f('workers').fill('1.5');assert.match(await page.locator('#value'+i).innerText(),/positive whole number/);await f('workers').fill(String(workers));
    }
    for(let i=3;i>=1;i--)await page.getByRole('button',{name:'Remove line '+i,exact:true}).click();
    await page.getByRole('button',{name:'Project Assets',exact:true}).click();
    for(const [i,cost,life,residual] of [[0,50000,5,0],[1,150000,10,25000]]){
      await page.getByRole('button',{name:'Add Detailed',exact:true}).click();
      const field=k=>page.locator('[data-row="'+i+'"][data-key="'+k+'"]');
      await field('item').fill('Asset '+i);await field('class').selectOption('CAPEX / investment');
      await field('start').fill('2027-01-01');await field('end').fill('2027-08-31');
      await field('cost').fill(String(cost));await field('life').fill(String(life));await field('residual').fill(String(residual));
    }
    assert.match(await page.locator('#value0').innerText(),/6,666\.67 SAR/);
    assert.match(await page.locator('#value1').innerText(),/8,333\.33 SAR/);
    assert.match(await page.locator('#total').innerText(),/15,000\.00 SAR/);
    await page.setViewportSize({width:1440,height:1000});
    assert.equal(await page.locator('.erp-cost-grid tbody tr').count(),2);
    assert.equal(await page.locator('.erp-cost-grid table').count(),1);
    assert.equal(await page.locator('.erp-record-card').count(),0);
    assert.equal(await page.evaluate(()=>document.documentElement.scrollWidth>window.innerWidth+2),false);
    if(process.env.BUDGET_FORM_SCREENSHOTS)await page.screenshot({path:process.env.BUDGET_FORM_SCREENSHOTS+'/budget-assets-desktop.png',fullPage:true});

    assert.deepEqual(await page.evaluate(()=>work.data.plan.assets.map(r=>r.life)),['60','120']);
    await page.getByRole('button',{name:'Materials Used',exact:true}).click();
    await page.getByRole('button',{name:'Project Assets',exact:true}).click();
    assert.equal(await page.locator('[data-row="0"][data-key="life"]').inputValue(),'5');
    assert.equal(await page.locator('[data-row="1"][data-key="life"]').inputValue(),'10');
    await page.getByRole('button',{name:'Remove line 2',exact:true}).click();
    await page.getByRole('button',{name:'Remove line 1',exact:true}).click();
    await page.getByRole('button',{name:'Excel Import',exact:true}).click();
    const [download]=await Promise.all([page.waitForEvent('download'),page.getByRole('button',{name:'Download estimated cost template'}).click()]);
    assert.equal(download.suggestedFilename(),'Project-Budget-Estimated-Costs.xlsx');
    const downloaded=await fs.readFile(await download.path());
    const fixture=await page.evaluate(async bytes=>{
      const w=new ExcelJS.Workbook();await w.xlsx.load(new Uint8Array(bytes));
      const ref=w.getWorksheet('Budget Information').getCell('B2').value;w.getWorksheet('Budget Information').getCell('B8').value='2027-01-01';
      const sample={
       'Materials':{'Description':'Steel bolts','Date':'2027-01-03','Quantity':2,'Unit Price (SAR)':30,'Payment Terms':'30 days','Supplier Due Date':'2027-02-02'},
       'Direct Labor':{'Description':'Welder','Start Date':'2027-01-03','End Date':'2027-01-07','Labor Pay Basis':'Monthly','Labor Rate (SAR)':3000,'Benefits (%)':10,'Number of Workers':3},
       'Rented Equipment':{'Description':'Crane','Start Date':'2027-01-03','End Date':'2027-01-05','Monthly Rate (SAR)':6000,'Days per Monthly Rate':30},
       'Logistics & Services':{'Description':'Delivery','Date':'2027-01-03','Quantity':3,'Unit Price (SAR)':50},
       'Subcontractors':{'Description':'Installation','Start Date':'2027-01-03','End Date':'2027-01-05','Lump Sum (SAR)':250,'Payment Terms':'Upon completion','Supplier Due Date':'2027-01-10'},
       'Project Assets':{'Description':'Machine','Start Date':'2027-01-01','End Date':'2027-01-31','Historical Cost (SAR)':12000,'Useful Life (Years)':1},
       'Tools & Safety':{'Description':'Safety gloves','Date':'2027-01-03','Quantity':4,'Unit Price (SAR)':15},
       'Administrative & General':{'Description':'Site permit','Date':'2027-01-03','Lump Sum (SAR)':300},
       'Billing & Collections':{'Invoice Reference':'CLIENT-INV-1','Date':'2027-02-01','Progress (%)':50}
      };
      let formulaCount=0,headers={};
      for(const [name,fields] of Object.entries(sample)){
       const sheet=w.getWorksheet(name),row=sheet.getRow(1),index=new Map();
       row.eachCell((cell,i)=>index.set(cell.value,i));headers[name]=Array.from(index.keys());
       sheet.eachRow(r=>r.eachCell(c=>{if(c.formula)formulaCount++;}));
       for(const [label,v] of Object.entries(fields))sheet.getCell(2,index.get(label)).value=v;
       // style-only rows have no data and must not count
       sheet.getCell(6,1).numFmt='@';
      }
      return {ref,formulaCount,headers,bytes:Array.from(new Uint8Array(await w.xlsx.writeBuffer()))};
    },Array.from(downloaded));
    assert.match(fixture.ref,/^EST-/);assert.equal(fixture.formulaCount,0);
    assert(!fixture.headers['Rented Equipment'].includes('Daily Rent (SAR)'));assert(fixture.headers.Materials.includes('Payment Terms'));assert(fixture.headers.Subcontractors.includes('Supplier Due Date'));assert(!fixture.headers.Materials.includes('Amount (SAR)'));assert(!fixture.headers.Materials.includes('Department'));for(const headers of Object.values(fixture.headers)){assert(!headers.includes('Department'));assert(!headers.includes('Cost Class'));}assert(!fixture.headers.Materials.includes('Budget Reference'));
    const upload=page.locator('#excel-file'),contentType='application/vnd.openxmlformats-officedocument.spreadsheetml.sheet';
    await upload.setInputFiles(path.join(root,'Project-Budget-Estimated-Costs.xlsx'));
    await page.getByText('Enter the open budget reference once in Budget Information, cell B2.',{exact:true}).waitFor();
    await page.locator('#excel-clear').click();
    assert.equal(await upload.inputValue(),'');assert(await page.locator('#excel-clear').isHidden());
    await page.getByText('File removed. Choose another Excel workbook.',{exact:true}).waitFor();
    const conflicting=await page.evaluate(async bytes=>{
      const w=new ExcelJS.Workbook();await w.xlsx.load(new Uint8Array(bytes));const sheet=w.getWorksheet('Billing & Collections');
      sheet.getCell('F1').value='Expected Collection Date';sheet.getCell('F2').value='2027-03-20';
      return Array.from(new Uint8Array(await w.xlsx.writeBuffer()));
    },fixture.bytes);
    await upload.setInputFiles({name:'conflicting.xlsx',mimeType:contentType,buffer:Buffer.from(conflicting)});
    await page.getByText(/collection and retention dates must match Budget Information/).waitFor();assert.equal(await page.locator('#excel-import').count(),0);
    await page.locator('#excel-clear').click();
    await upload.setInputFiles({name:'estimate.xlsx',mimeType:contentType,buffer:Buffer.from(fixture.bytes)});
    await page.getByText('9 validated row(s): 9 budget, 0 actual.',{exact:true}).waitFor();
    const preview=await page.locator('#excel-preview').innerText();
    for(const amount of ['60.00 SAR','1,650.00 SAR','600.00 SAR','150.00 SAR','250.00 SAR','1,000.00 SAR','300.00 SAR'])assert(preview.includes(amount),amount);
    await page.locator('#excel-clear').click();
    assert.equal(await upload.inputValue(),'');assert.equal(await page.locator('#excel-import').count(),0);
    await upload.setInputFiles({name:'estimate.xlsx',mimeType:contentType,buffer:Buffer.from(fixture.bytes)});
    await page.getByText('9 validated row(s): 9 budget, 0 actual.',{exact:true}).waitFor();
    await page.locator('#save-record').click();await page.getByText('Budget draft saved.',{exact:true}).waitFor();
    assert(await page.locator('#budget-detail-editor').isVisible());assert.equal(await page.locator('[data-excel-remove]').count(),1);
    assert.match(await page.locator('[data-excel-remove]').first().locator('..').innerText(),/Saved/);
    // Importing identical inputs again blocks Save until the duplicate file is removed.
    await page.locator('#excel-file').setInputFiles({name:'estimate.xlsx',mimeType:contentType,buffer:Buffer.from(fixture.bytes)});
    await page.getByText('9 row(s) need correction. No costs were added.',{exact:true}).waitFor();
    await page.locator('#save-record').click();await page.getByText('Correct or remove the selected Excel workbook before saving.',{exact:true}).waitFor();
    await page.locator('#excel-clear').click();await page.locator('#close-record').click();
    assert.equal(draft.data.plan.materials[0].class,'Variable OPEX');assert.equal(draft.data.plan.assets[0].class,'CAPEX / investment');assert.equal(draft.data.plan.administrative[0].class,'Fixed OPEX');assert.equal(draft.data.plan.materials[0].department,draft.department);
    assert.equal(draft.data.plan.materials[0].qty,'2');assert.equal(draft.data.plan.materials[0].rate,'30');assert.equal(draft.data.plan.materials[0].amount,undefined);
    assert.equal(draft.data.plan.contract[0].amount,'250');assert.equal(draft.data.plan.labor[0].date,'2027-01-03');assert.equal(draft.data.plan.labor[0].workers,'3');
    assert.equal(draft.data.plan.materials.length,1);
    assert.equal(draft.data.plan.materials[0].terms,'30 days');assert.equal(draft.data.plan.materials[0].due,'2027-02-02');
    assert.equal(draft.data.plan.contract[0].terms,'Upon completion');assert.equal(draft.data.plan.contract[0].due,'2027-01-10');
    assert.equal(draft.data.plan.equipment[0].monthly,'6000');assert.equal(draft.data.plan.equipment[0].daily,undefined);
    const billing=draft.data.plan.billing;assert.equal(billing.length,2);
    assert.equal(billing[0].gross,1000);assert.equal(billing[0].due,'2027-03-03');assert.equal(billing[0].hold,5);assert.equal(billing[0].advance,100);
    assert.equal(billing[1].gross,200);assert.equal(billing[1].due,'2027-01-01');
    await page.locator('[data-open-budget]').click();await page.getByRole('button',{name:'Budget Cost Items',exact:true}).click();
    await page.getByRole('button',{name:'Billing & Collections',exact:true}).click();
    assert.equal(await page.locator('[data-row="0"][data-key="due"]').inputValue(),'2027-03-03');
    assert.match(await page.locator('#billing-total').innerText(),/850.00 SAR/);
    await page.getByRole('button',{name:'Excel Import',exact:true}).click();
    // Old workbook: user-supplied Amount formulas are ignored for computed estimates; blank formula rows ignored.
    const legacyBytes=await fs.readFile(path.join(root,'Project-Budget-Detail-By-Category.xlsx'));
    const legacy=await page.evaluate(async ({bytes,ref})=>{
      const w=new ExcelJS.Workbook();await w.xlsx.load(new Uint8Array(bytes));
      const s=w.getWorksheet('Materials'),index=new Map();s.getRow(1).eachCell((c,i)=>index.set(c.value,i));
      const row={'Budget Reference':ref,'Entry Type':'Budget','Line Reference':'OLD-INPUT-001','Date':'2027-01-04','Description':'New steel plate','Department':'Fabrication','Cost Class':'Variable OPEX','Quantity':5,'Unit Price (SAR)':20};
      Object.entries(row).forEach(([k,v])=>s.getCell(2,index.get(k)).value=v);
      s.getCell(2,index.get('Amount (SAR)')).value={formula:'9999+1',result:10000};
      for(let i=3;i<9;i++){for(const [k,v] of Object.entries({'Budget Reference':ref,'Entry Type':'Budget','Department':'Fabrication','Cost Class':'Variable OPEX'}))s.getCell(i,index.get(k)).value=v;s.getCell(i,index.get('Amount (SAR)')).value={formula:'1+1',result:2};}
      return Array.from(new Uint8Array(await w.xlsx.writeBuffer()));
    },{bytes:Array.from(legacyBytes),ref:fixture.ref});
    await page.locator('#excel-file').setInputFiles({name:'legacy.xlsx',mimeType:contentType,buffer:Buffer.from(legacy)});
    await page.getByText('1 validated row(s): 1 budget, 0 actual.',{exact:true}).waitFor();
    assert.match(await page.locator('#excel-preview').innerText(),/100.00 SAR/);
    assert.doesNotMatch(await page.locator('#excel-preview').innerText(),/10,000.00 SAR/);
    await page.locator('#excel-import').click();
    await page.locator('#save-record').click();await page.getByText('Budget draft saved.',{exact:true}).waitFor();assert(await page.locator('#budget-detail-editor').isVisible());await page.locator('#close-record').click();
    assert.equal(draft.data.plan.materials.length,2);
    // Import a second invoice-only workbook. Recalculate the single advance and retain each invoice's source.
    await page.locator('[data-open-budget]').click();await page.getByRole('button',{name:'Budget Cost Items',exact:true}).click();await page.getByRole('button',{name:'Excel Import',exact:true}).click();
    const second=await page.evaluate(async ({bytes,ref})=>{
      const w=new ExcelJS.Workbook();await w.xlsx.load(new Uint8Array(bytes));w.getWorksheet('Budget Information').getCell('B2').value=ref;
      const sheet=w.getWorksheet('Billing & Collections');sheet.addRow(['CLIENT-INV-2','2027-03-01',500]);
      return Array.from(new Uint8Array(await w.xlsx.writeBuffer()));
    },{bytes:Array.from(downloaded),ref:fixture.ref});
    await page.locator('#excel-file').setInputFiles({name:'billing-only.xlsx',mimeType:contentType,buffer:Buffer.from(second)});
    await page.getByText('1 validated row(s): 1 budget, 0 actual.',{exact:true}).waitFor();
    await page.locator('#excel-import').click();await page.locator('#save-record').click();await page.getByText('Budget draft saved.',{exact:true}).waitFor();assert(await page.locator('#budget-detail-editor').isVisible());await page.locator('#close-record').click();
    assert.equal(draft.data.plan.billing.length,3);assert.equal(draft.data.plan.billing[2].gross,200);assert.equal(draft.data.plan.billing[1].due,'2027-03-31');assert.equal(draft.data.plan.billing[1].retentionDue,'2027-07-30');
    // Reopen a saved draft and remove exactly one workbook; preserve the other workbook and manual rows.
    await page.locator('[data-open-budget]').click();await page.getByRole('button',{name:'Budget Cost Items',exact:true}).click();
    await page.getByRole('button',{name:'Materials Used',exact:true}).click();
    await page.getByRole('button',{name:'Add Detailed',exact:true}).click();
    for(const [key,value] of Object.entries({item:'Manual materials',qty:'3',rate:'10',date:'2027-01-07'}))await page.locator('[data-row="2"][data-key="'+key+'"]').fill(value);
    await page.locator('[data-row="2"][data-key="class"]').selectOption('Variable OPEX');
    await page.getByRole('button',{name:'Excel Import',exact:true}).click();
    assert.equal(await page.locator('[data-excel-remove]').count(),3);
    const oldBatch=page.locator('.row').filter({has:page.getByText('estimate.xlsx',{exact:true})}).locator('[data-excel-remove]');
    page.once('dialog',d=>d.dismiss());await oldBatch.click();assert.equal(await page.locator('[data-excel-remove]').count(),3);
    page.once('dialog',d=>d.accept());await oldBatch.click();
    await page.getByText('9 imported Excel row(s) removed from the draft. Save to keep the change.',{exact:true}).last().waitFor();
    assert.equal(await page.locator('[data-excel-remove]').count(),2);
    await page.locator('#save-record').click();await page.getByText('Budget draft saved.',{exact:true}).waitFor();assert(await page.locator('#budget-detail-editor').isVisible());await page.locator('#close-record').click();
    assert.deepEqual(draft.data.plan.materials.map(r=>r.item),['New steel plate','Manual materials']);
    for(const key of ['labor','equipment','services','contract','assets','supplies','administrative'])assert.equal(draft.data.plan[key].length,0,key);
    assert.equal(draft.data.plan.billing.length,2);assert.equal(draft.data.plan.billing[0].invoice,'CLIENT-INV-2');assert.equal(draft.data.plan.billing[0].advance,50);assert.equal(draft.data.plan.billing[1].gross,200);assert.equal(draft.data.plan.materials[0].excelImportName,'legacy.xlsx');assert.equal(draft.data.plan.materials[1].excelImportId,undefined);
    // Actual posting template still requires explicit amount and rejects formulas.
    draft={...draft,workflow:'approved',mayEdit:false,mayEnterActualCosts:true,mayEditOtherActuals:false};
    await page.locator('#register-reload').click();await page.locator('[data-actual-budget]').click();await page.getByRole('button',{name:'Excel Import',exact:true}).click();
    // The new actual workbook uses one scope header, cost inputs only, and a mandatory real posting reference.
    const [actualDownload]=await Promise.all([page.waitForEvent('download'),page.getByRole('button',{name:'Download actual cost template'}).click()]);
    assert.equal(actualDownload.suggestedFilename(),'Project-Budget-Actual-Costs.xlsx');
    const actualDownloadBytes=await fs.readFile(await actualDownload.path());
    const simplified=await page.evaluate(async ({bytes,ref})=>{
      const wb=new ExcelJS.Workbook();await wb.xlsx.load(new Uint8Array(bytes));
      if(wb.getWorksheet('Actual Cost Information').getCell('B2').value!==ref)throw Error('Actual budget reference was not prefilled');
      const sample={
        'Materials':{'Description':'Posted pipe','Quantity':4,'Unit Price (SAR)':25},
        'Direct Labor':{'Description':'Welder','Start Date':'2027-01-01','End Date':'2027-01-05','Labor Pay Basis':'Monthly','Labor Rate (SAR)':3000,'Number of Workers':3,'Benefits (%)':10},
        'Rented Equipment':{'Description':'Crane','Start Date':'2027-01-01','End Date':'2027-01-05','Monthly Rate (SAR)':6000,'Days per Monthly Rate':30},
        'Logistics & Services':{'Description':'Delivery','Quantity':2,'Unit Price (SAR)':30},
        'Subcontractors':{'Description':'Installation','Start Date':'2027-01-01','End Date':'2027-01-05','Lump Sum (SAR)':250},
        'Project Assets':{'Description':'Machine','Start Date':'2027-01-01','End Date':'2027-01-31','Historical Cost (SAR)':12000,'Useful Life (Years)':1},
        'Tools & Safety':{'Description':'Gloves','Quantity':2,'Unit Price (SAR)':15},
        'Administrative & General':{'Description':'Permit','Lump Sum (SAR)':300}
      };
      let seq=0;
      for(const [name,values] of Object.entries(sample)){
        const sheet=wb.getWorksheet(name),ix=new Map();sheet.getRow(1).eachCell((c,i)=>ix.set(c.value,i));
        for(const disallowed of ['Amount (SAR)','Budget Reference','Entry Type','Department','Cost Class'])if(ix.has(disallowed))throw Error('Repeated or computed field '+disallowed+' in '+name);
        for(const [k,v] of Object.entries({...values,'Date':'2027-01-05','Movement Type':'Issue','Movement Number':'SIMPLE-'+(++seq)}))sheet.getCell(2,ix.get(k)).value=v;
      }
      const valid=Array.from(new Uint8Array(await wb.xlsx.writeBuffer()));
      const sheet=wb.getWorksheet('Materials'),ix=new Map();sheet.getRow(1).eachCell((c,i)=>ix.set(c.value,i));
      sheet.getRow(3).values=sheet.getRow(2).values;
      const duplicate=Array.from(new Uint8Array(await wb.xlsx.writeBuffer()));
      sheet.getRow(3).values=[];
      sheet.getCell(2,ix.get('Movement Number')).value=null;
      const missing=Array.from(new Uint8Array(await wb.xlsx.writeBuffer()));
      sheet.getCell(2,ix.get('Movement Number')).value='SIMPLE-1';
      sheet.getCell(2,ix.get('Movement Type')).value=null;
      const missingType=Array.from(new Uint8Array(await wb.xlsx.writeBuffer()));
      sheet.getCell(2,ix.get('Movement Type')).value='Issue';
      wb.getWorksheet('Actual Cost Information').getCell('B2').value='WRONG-REF';
      const wrong=Array.from(new Uint8Array(await wb.xlsx.writeBuffer()));
      wb.getWorksheet('Actual Cost Information').getCell('B2').value=ref;
      const billing=wb.getWorksheet('Billing & Collections');
      billing.getRow(2).values=['Issued invoice','SIMPLE-INV','','2027-02-01',1000];
      billing.getRow(3).values=['Actual receipt','SIMPLE-RCPT','SIMPLE-INV','2027-04-15',800];
      const mixed=Array.from(new Uint8Array(await wb.xlsx.writeBuffer()));
      return {valid,duplicate,missing,missingType,wrong,mixed};
    },{bytes:Array.from(actualDownloadBytes),ref:fixture.ref});
    const actualInput=page.locator('#excel-file');
    await actualInput.setInputFiles(path.join(root,'Project-Budget-Actual-Costs.xlsx'));
    await page.getByText('Enter the open budget reference once in Actual Cost Information, cell B2.',{exact:true}).waitFor();
    await actualInput.setInputFiles({name:'missing-source.xlsx',mimeType:contentType,buffer:Buffer.from(simplified.missing)});
    await page.getByText(/Movement Number is required/).waitFor();assert.equal(await page.locator('#excel-import').count(),0);
    await actualInput.setInputFiles({name:'missing-type.xlsx',mimeType:contentType,buffer:Buffer.from(simplified.missingType)});
    await page.getByText(/Movement Type is required/).waitFor();assert.equal(await page.locator('#excel-import').count(),0);
    await actualInput.setInputFiles({name:'wrong-reference.xlsx',mimeType:contentType,buffer:Buffer.from(simplified.wrong)});
    await page.getByText(/Budget Reference does not match the open budget/).first().waitFor();assert.equal(await page.locator('#excel-import').count(),0);
    await actualInput.setInputFiles({name:'simple-mixed.xlsx',mimeType:contentType,buffer:Buffer.from(simplified.mixed)});
    await page.getByText(/Actual billing and collection entry is not assigned/).first().waitFor();assert.equal(await page.locator('#excel-import').count(),0);
    await actualInput.setInputFiles({name:'simple-actual.xlsx',mimeType:contentType,buffer:Buffer.from(simplified.valid)});
    await page.getByText('8 validated row(s): 0 budget, 8 actual.',{exact:true}).waitFor();
    const simplePreview=await page.locator('#excel-preview').innerText();
    for(const amount of ['100.00 SAR','1,650.00 SAR','1,000.00 SAR','60.00 SAR','250.00 SAR','30.00 SAR','300.00 SAR'])assert(simplePreview.includes(amount),amount);
    await actualInput.setInputFiles({name:'simple-duplicate.xlsx',mimeType:contentType,buffer:Buffer.from(simplified.duplicate)});
    await page.getByText('Review matching movements',{exact:true}).waitFor();
    assert.equal(await page.locator('[data-movement-review]').count(),2);
    await page.getByRole('checkbox',{name:'Accept Materials row 2',exact:true}).check();
    await page.getByRole('button',{name:'Add 8 selected row(s)',exact:true}).click();
    assert.equal(await page.evaluate(()=>work.data.actual.materials.length),1);
    assert.equal(await page.locator('[data-excel-remove]').count(),1);
    assert.equal(await page.evaluate(()=>work.data.actual.labor[0].workers),'3');
    assert.equal(await page.evaluate(()=>work.data.actual.materials[0].department),'Fabrication');
    page.once('dialog',d=>d.accept());await page.locator('[data-excel-remove]').click();
    await page.getByText('8 unsaved imported Excel row(s) removed. Saved actuals remain.',{exact:true}).last().waitFor();
    assert.equal(await page.locator('[data-excel-remove]').count(),0);
    assert.equal(await page.evaluate(()=>work.data.actual.labor.length),0);
    const actualFixtures=await page.evaluate(async ({bytes,ref})=>{
      const w=new ExcelJS.Workbook();await w.xlsx.load(new Uint8Array(bytes));
      const s=w.getWorksheet('Materials'),index=new Map();s.getRow(1).eachCell((c,i)=>index.set(c.value,i));
      const labor=w.getWorksheet('Direct Labor'),ix=new Map();labor.getRow(1).eachCell((c,i)=>ix.set(c.value,i));if(!ix.has('Number of Workers'))throw Error('Actual headcount header missing');
      const laborRow={'Budget Reference':ref,'Entry Type':'Actual','Line Reference':'ACT-LABOR','Date':'2027-01-05','Description':'Welder','Department':'Fabrication','Cost Class':'Variable OPEX','Start Date':'2027-01-01','End Date':'2027-01-05','Labor Pay Basis':'Monthly','Labor Rate (SAR)':3000,'Number of Workers':3,'Benefits (%)':10,'Amount (SAR)':1650};
      for(const [k,v] of Object.entries(laborRow))labor.getCell(2,ix.get(k)).value=v;
      const laborInput=await readExcel(new File([await w.xlsx.writeBuffer()],'labor-fixture.xlsx',{type:'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'}));
      const checked=checkUpload(laborInput,work,saved);if(checked.errors.length||Math.round(checked.good[0].amount*100)!==165000||checked.good[0].row.workers!=='3')throw Error('Actual labor headcount import did not calculate 1650: '+JSON.stringify(checked.errors));
      labor.getRow(2).values=[];
      const row={'Budget Reference':ref,'Entry Type':'Actual','Line Reference':'ACT-001','Date':'2027-01-05','Description':'Posted bolts','Department':'Fabrication','Cost Class':'Variable OPEX','Quantity':2,'Unit Price (SAR)':30};
      for(const [k,v] of Object.entries(row))s.getCell(2,index.get(k)).value=v;
      s.getCell(2,index.get('Amount (SAR)')).value={formula:'2*30',result:60};
      const invalid=Array.from(new Uint8Array(await w.xlsx.writeBuffer()));
      s.getCell(2,index.get('Amount (SAR)')).value=60;
      return {invalid,valid:Array.from(new Uint8Array(await w.xlsx.writeBuffer()))};
    },{bytes:Array.from(legacyBytes),ref:fixture.ref});
    await page.locator('#excel-file').setInputFiles({name:'actual-formula.xlsx',mimeType:contentType,buffer:Buffer.from(actualFixtures.invalid)});
    await page.getByText('Amount (SAR): enter an input value, not an Excel formula.',{exact:false}).waitFor();
    await page.locator('#excel-file').setInputFiles({name:'actual.xlsx',mimeType:contentType,buffer:Buffer.from(actualFixtures.valid)});
    await page.getByText('1 validated row(s): 0 budget, 1 actual.',{exact:true}).waitFor();
    await page.locator('#excel-import').click();await page.locator('#save-record').click();await page.getByText('Actuals saved.',{exact:true}).waitFor();
    assert.equal(draft.data.actual.materials[0].amount,'60');assert.equal(draft.data.plan.materials.length,2);
    const mixed=await page.evaluate(async ({bytes,ref})=>{
      const w=new ExcelJS.Workbook();await w.xlsx.load(new Uint8Array(bytes));
      const s=w.getWorksheet('Materials'),ix=new Map();s.getRow(1).eachCell((c,i)=>ix.set(c.value,i));
      s.getCell(2,ix.get('Line Reference')).value='ACT-002';s.getCell(2,ix.get('Description')).value='More posted bolts';
      const billing=w.getWorksheet('Billing & Collections');
      billing.getRow(2).values=[ref,'Issued invoice','ACT-INV-1','','2027-02-01',1000];
      billing.getRow(3).values=[ref,'Actual receipt','ACT-RECEIPT-1','ACT-INV-1','2027-04-15',800];
      return Array.from(new Uint8Array(await w.xlsx.writeBuffer()));
    },{bytes:actualFixtures.valid,ref:fixture.ref});
    await page.locator('#excel-file').setInputFiles({name:'actual-with-billing.xlsx',mimeType:contentType,buffer:Buffer.from(mixed)});
    await page.getByText(/Actual billing and collection entry is not assigned/).first().waitFor();
    assert.equal(await page.locator('#excel-import').count(),0);
    await page.locator('#budget-detail-close').click();draft={...draft,mayEditOtherActuals:true};
    await page.locator('#register-reload').click();await page.locator('[data-actual-budget]').click();await page.getByRole('button',{name:'Excel Import',exact:true}).click();
    await page.locator('#excel-file').setInputFiles({name:'actual-with-billing.xlsx',mimeType:contentType,buffer:Buffer.from(mixed)});
    await page.getByText('3 validated row(s): 0 budget, 3 actual.',{exact:true}).waitFor();
    await page.locator('#excel-import').click();await page.locator('#save-record').click();await page.getByText('Actuals saved.',{exact:true}).waitFor();
    assert.equal(draft.data.actual.materials.length,2);assert.equal(draft.data.actual.billing.length,2);
    assert.equal(draft.data.actual.billing[0].due,'2027-03-03');assert.equal(draft.data.actual.billing[0].hold,5);assert.equal(draft.data.actual.billing[1].link,'ACT-INV-1');
    assert.equal(draft.data.plan.materials.length,2);
    await page.locator('#excel-file').setInputFiles({name:'duplicate.xlsx',mimeType:contentType,buffer:Buffer.from(mixed)});
    await page.getByText('Review matching movements',{exact:true}).waitFor();
    await page.getByText('2 duplicate row(s) skipped.',{exact:true}).waitFor();
    assert.equal(await page.locator('[data-movement-review]').count(),1);
    assert(await page.locator('#excel-import').isDisabled());
    await page.locator('#excel-file').setInputFiles({name:'simple-mixed.xlsx',mimeType:contentType,buffer:Buffer.from(simplified.mixed)});
    await page.getByText('10 validated row(s): 0 budget, 10 actual.',{exact:true}).waitFor();
    await page.locator('#excel-import').click();assert.equal(await page.locator('[data-excel-remove]').count(),1);
    await page.locator('#save-record').click();await page.getByText('Actuals saved.',{exact:true}).waitFor();
    assert.equal(draft.data.actual.materials.length,3);assert.equal(draft.data.actual.labor[0].workers,'3');
    assert.equal(draft.data.actual.labor[0].source,'SIMPLE-2');assert.equal(draft.data.actual.labor[0].amount,undefined);
    assert.equal(draft.data.actual.labor[0].excelImportId,undefined);assert.equal(draft.data.actual.billing.length,4);
    assert.equal(await page.locator('[data-excel-remove]').count(),0);
    // Re-upload the entire saved workbook and verify no new data or save action.
    const beforeRepeat=JSON.stringify(draft.data.actual);
    await page.locator('#excel-file').setInputFiles({name:'renamed-repeat.xlsx',mimeType:contentType,buffer:Buffer.from(simplified.mixed)});
    await page.getByText('Review matching movements',{exact:true}).waitFor();
    await page.getByText('2 duplicate row(s) skipped.',{exact:true}).waitFor();
    assert.equal(await page.locator('[data-movement-review]').count(),8);
    assert(await page.locator('#excel-import').isDisabled());
    assert.equal(JSON.stringify(draft.data.actual),beforeRepeat);
    // Cumulative workbook: previous rows, one legitimate new line sharing a posting reference,
    // and a repeated copy of that new line. Only the legitimate new cost may be imported.
    const cumulative=await page.evaluate(async bytes=>{
      const wb=new ExcelJS.Workbook();await wb.xlsx.load(new Uint8Array(bytes));
      const sheet=wb.getWorksheet('Materials'),ix=new Map();sheet.getRow(1).eachCell((c,i)=>ix.set(c.value,i));
      sheet.getRow(3).values=sheet.getRow(2).values;
      sheet.getCell(3,ix.get('Description')).value='New fitting from same document';
      sheet.getCell(3,ix.get('Quantity')).value=1;sheet.getCell(3,ix.get('Unit Price (SAR)')).value=42;
      sheet.getRow(4).values=sheet.getRow(3).values;
      sheet.getRow(5).values=sheet.getRow(2).values;
      sheet.getCell(5,ix.get('Movement Type')).value='Invoice'; // same document number, but different ERP type
      const valid=Array.from(new Uint8Array(await wb.xlsx.writeBuffer()));
      // Same posting identity and amount, changed detail: require review, not silent overwrite.
      sheet.getCell(2,ix.get('Quantity')).value=5;sheet.getCell(2,ix.get('Unit Price (SAR)')).value=20;
      const conflict=Array.from(new Uint8Array(await wb.xlsx.writeBuffer()));
      sheet.getCell(2,ix.get('Quantity')).value=4;sheet.getCell(2,ix.get('Unit Price (SAR)')).value=30;
      const changedAmount=Array.from(new Uint8Array(await wb.xlsx.writeBuffer()));
      sheet.getCell(2,ix.get('Unit Price (SAR)')).value=25;
      wb.getWorksheet('Billing & Collections').getCell('E2').value=999;
      const billingConflict=Array.from(new Uint8Array(await wb.xlsx.writeBuffer()));
      return {valid,conflict,changedAmount,billingConflict};
    },simplified.mixed);
    await page.locator('#excel-file').setInputFiles({name:'conflict.xlsx',mimeType:contentType,buffer:Buffer.from(cumulative.conflict)});
    await page.getByText('Review matching movements',{exact:true}).waitFor();assert.equal(await page.locator('[data-movement-review]').count(),10);
    await page.locator('#excel-file').setInputFiles({name:'changed-amount.xlsx',mimeType:contentType,buffer:Buffer.from(cumulative.changedAmount)});
    await page.getByText(/Movement number, type, date, description and category match an existing cost/).first().waitFor();assert.equal(await page.locator('#excel-import').count(),0);
    await page.locator('#excel-file').setInputFiles({name:'invoice-conflict.xlsx',mimeType:contentType,buffer:Buffer.from(cumulative.billingConflict)});
    await page.getByText(/Document reference already exists with different details/).first().waitFor();assert.equal(await page.locator('#excel-import').count(),0);
    await page.locator('#excel-file').setInputFiles({name:'cumulative.xlsx',mimeType:contentType,buffer:Buffer.from(cumulative.valid)});
    await page.getByText('1 validated row(s): 0 budget, 1 actual.',{exact:true}).waitFor();
    await page.getByText('2 duplicate row(s) skipped.',{exact:true}).waitFor();
    await page.getByText('Review matching movements',{exact:true}).waitFor();
    assert.match(await page.locator('#excel-preview').innerText(),/42.00 SAR/);
    assert.equal(await page.locator('[data-movement-review]').count(),10);
    await page.getByRole('checkbox',{name:'Accept Materials row 3',exact:true}).check();
    await page.getByRole('checkbox',{name:'Accept Materials row 4',exact:true}).check();
    await page.getByRole('button',{name:'Add 3 selected row(s)',exact:true}).click();
    await page.locator('#save-record').click();await page.getByText('Actuals saved.',{exact:true}).waitFor();
    assert.equal(draft.data.actual.materials.length,6);
    assert.equal(draft.data.actual.materials.at(-2).source,'SIMPLE-1');
    assert.equal(draft.data.actual.materials.at(-2).item,'New fitting from same document');
    assert(draft.data.actual.materials.some(r=>r.movementType==='Invoice'&&r.source==='SIMPLE-1'));
    assert.equal(draft.data.actual.materials.filter(r=>r.item==='New fitting from same document').length,2);
    assert(draft.data.actual.materials.some(r=>r.item==='New fitting from same document'&&r.duplicateReviewId&&r.movementReviewed));
    assert.equal(draft.data.actual.billing.length,4);
    await page.locator('#excel-file').setInputFiles({name:'cumulative-repeat.xlsx',mimeType:contentType,buffer:Buffer.from(cumulative.valid)});
    await page.getByText('Review matching movements',{exact:true}).waitFor();
    await page.getByText('2 duplicate row(s) skipped.',{exact:true}).waitFor();
    assert.equal(await page.locator('[data-movement-review]').count(),11);
    assert(await page.locator('#excel-import').isDisabled());
   }
   assert.deepEqual(errors,[],mode+' runtime or inline CSP errors');
   await ctx.close();
  }
  console.log('PASS: real Chromium executes strict-CSP Pricing and Finance workflow; authorized mock Finance, Creator and Budget startup make correct endpoint calls and expose their tabs');
 }finally{await browser.close();}
})().catch(e=>{console.error(e);process.exit(1)});
