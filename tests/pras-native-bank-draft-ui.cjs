const assert=require('node:assert/strict');
const fs=require('node:fs');
const path=require('node:path');
const {chromium}=require('playwright');

(async()=>{
  const chrome=(await import(require.resolve('@sparticuz/chromium'))).default;
  const browser=await chromium.launch({executablePath:await chrome.executablePath(),args:chrome.args,headless:true});
  try {
    const page=await browser.newPage();
    page.setDefaultTimeout(7000);
    page.on('pageerror',error=>console.error('Browser page error:',error.message));
    const local='http://127.0.0.1:45891';
    const co='00000000-0000-4000-8000-000000000001';
    const workspace={
      state:'ready',administrator:false,scoped_roles:true,
      companies:[{id:co,code:'PEG',name:'Power Energy'}],cost_centers:[],project_options:[],
      drafts:[{id:'00000000-0000-4000-8000-000000000009',purpose:'Legacy bank draft',company_code:'PEG',
        due_date:'2026-12-21',currency:'SAR',amount:'1.00',request_status:'draft',payment_method:'bank_transfer',editable:true}]
    };
    const origins=[{company_id:co,company_code:'PEG',company_name:'Power Energy',department_id:'10',
      department_name:'Purchasing',can_add:true,can_edit:true}];
    const choices=[
      {department_id:'10',department_name:'Purchasing',can_file_without_project:true,projects:[]},
      {department_id:'11',department_name:'Fabrication',can_file_without_project:false,projects:[{id:'30',name:'Assembly'}]}
    ];
    const calls=[];
    let saved=[];
    let nativeOnly=false;
    await page.addInitScript(()=>sessionStorage.setItem('budget-v2-session',JSON.stringify({
      token:'synthetic-browser-fixture',refresh:'synthetic',expires:Date.now()+600000
    })));
    await page.route('**/*',async route=>{
      const request=route.request(), url=new URL(request.url());
      if(url.origin===local) {
        const filename=url.pathname.slice(1);
        if(!/^[a-z0-9.-]+\.(html|js|css|svg|png)$/i.test(filename)) return route.abort();
        const resource=path.join(__dirname,'..',filename);
        if(!fs.existsSync(resource)) return route.fulfill({status:404,body:''});
        return route.fulfill({path:resource,contentType:filename.endsWith('.js')?'application/javascript':
          filename.endsWith('.html')?'text/html':filename.endsWith('.css')?'text/css':undefined});
      }
      if(!url.pathname.startsWith('/rest/v1/rpc/budget_v2_pras_')) return route.abort();
      const headers={'Access-Control-Allow-Origin':'*','Access-Control-Allow-Methods':'POST,OPTIONS',
        'Access-Control-Allow-Headers':'authorization,apikey,content-type','Content-Type':'application/json'};
      if(request.method()==='OPTIONS') return route.fulfill({status:204,headers});
      const name=url.pathname.split('budget_v2_pras_').pop();
      const args=request.postDataJSON()||{};
      calls.push([name,args]);
      let body=[];
      if(name==='touch_session') body={state:'ready',remaining_ms:600000};
      else if(name==='native_bootstrap') body={state:'ready',administrator:false,scoped_roles:true,companies:workspace.companies};
      else if(name==='creator_workspace') body=nativeOnly?{state:'landing'}:workspace;
      else if(name==='native_filing_origins') body=origins;
      else if(name==='native_filing_choices') body=choices;
      else if(name==='native_bank_workspace') body=saved;
      else if(name==='native_payroll_departments') body=[
        {department_id:'10',name:'Purchasing'},{department_id:'11',name:'Fabrication'}
      ];
      else if(name==='native_draft_beneficiaries') body=[{id:'vendor',reference:'BEN-1',name:'Native Vendor',status:'approved'}];
      else if(name==='native_draft_payment_options') body={eligible:true,accounts:[{id:'account',bank_name:'Fixture Bank',last_four:'1234'}]};
      else if(name==='operational_tabs') body=['requests'];
      else if(name==='role_navigation_access') body=false;
      else if(name==='beneficiary_review_access') body={state:'landing'};
      else if(name==='save_native_bank_draft') {
        assert.deepEqual(Object.keys(args).sort(),[
          'p_company','p_origin','p_department','p_project','p_documents','p_id','p_version','p_purpose',
          'p_amount','p_currency','p_due_date','p_beneficiary','p_bank_account'
        ].sort());
        body=(args.p_version||0)+1;
        saved=[{id:args.p_id,purpose:args.p_purpose,company_id:co,company_code:'PEG',
          origin_department_id:args.p_origin,charged_department_id:args.p_department,project_id:args.p_project,
          project_name:'Assembly',department:'Fabrication',version:body,editable:true,
          amount:args.p_amount,currency:args.p_currency,due_date:args.p_due_date,can_view_documents:true,
          beneficiary_id:args.p_beneficiary,beneficiary_name:'Native Vendor',bank_account_id:args.p_bank_account}];
      }
      else if(name==='save_native_payroll_draft') {
        assert.deepEqual(Object.keys(args).sort(),[
          'p_id','p_version','p_company','p_origin','p_amount','p_due_date','p_allocations'
        ].sort());
        body=(args.p_version||0)+1;
        saved=[{id:args.p_id,purpose:'Payroll',company_id:co,company_code:'PEG',request_kind:'payroll',
          origin_department_id:args.p_origin,amount:args.p_amount,currency:'SAR',due_date:args.p_due_date,
          payroll_allocations:args.p_allocations,version:body,editable:true,can_view_documents:false},
          ...saved.filter(row=>row.id!==args.p_id)];
      }
      return route.fulfill({status:200,headers,body:JSON.stringify(body)});
    });
    await page.goto(local+'/payments-management.html#requests/drafts');
    const newRequest=page.getByRole('button',{name:'+ Payment Request',exact:true});
    await newRequest.waitFor();
    assert.ok(calls.every(([name])=>name!=='creator_workspace')); // legacy only after explicitly opening the archive
    await newRequest.click();
    await page.locator('#pras-create-method').selectOption('bank_transfer');
    const form=page.locator('#draft-form'), charge=form.locator('[name=department]'), project=form.locator('[name=project]');
    await charge.locator('option[value="11"]').waitFor({state:'attached'});
    assert.equal(await form.locator('[name=origin_department]').inputValue(),'10');
    assert.equal(await form.locator('[name=company]').inputValue(),co);
    await charge.selectOption('11');
    assert.equal(await project.getAttribute('required'),'');
    assert.equal(await form.getByRole('button',{name:'Save Draft'}).isEnabled(),false);
    await project.selectOption('30');
    await form.locator('[name=purpose]').fill('Assembly part');
    await form.locator('[name=amount]').fill('123.45');
    await form.locator('[name=due]').fill('2026-12-21');
    await form.locator('[name=beneficiary]').selectOption('vendor');
    await form.locator('[name=bank_account]').selectOption('account');
    await form.getByRole('button',{name:'Save Draft'}).click();
    await page.locator('#draft-rows tr').filter({hasText:'Assembly part'}).waitFor().catch(async error=>{console.error(calls, await page.locator('#draft-form-feedback').innerText(),await page.locator('#draft-feedback').innerText());throw error;});
    const nativeRow=page.locator('#draft-rows tr').filter({hasText:'Assembly part'});
    assert.match(await nativeRow.innerText(),/Assembly/);
    assert.match(await nativeRow.innerText(),/Fabrication/);
    assert.equal(await nativeRow.getByRole('button',{name:/submit/i}).count(),0);
    await nativeRow.getByRole('button',{name:/Edit payment draft/}).click();
    await charge.locator('option[value="11"]').waitFor({state:'attached'});
    assert.equal(await project.inputValue(),'30');
    assert.equal(await form.locator('[name=company]').isDisabled(),true);
    assert.equal(await form.locator('[name=origin_department]').isDisabled(),true);
    await form.locator('[name=purpose]').fill('Corrected assembly');
    await form.getByRole('button',{name:'Save Draft'}).click();
    await page.locator('#draft-rows tr').filter({hasText:'Corrected assembly'}).waitFor();
    assert.ok(calls.some(([n,a])=>n==='native_filing_choices'&&a.p_action==='edit'));
    const writes=calls.filter(([n])=>n==='save_native_bank_draft');
    assert.equal(writes.length,2);
    assert.equal(writes[0][1].p_version,null);
    assert.equal(writes[1][1].p_version,1);
    assert.ok(writes.every(([,a])=>a.p_department==='11'&&a.p_origin==='10'&&a.p_project==='30'&&a.p_bank_account==='account'));
    await page.locator('#draft-view').selectOption('archive');
    const legacy=page.locator('#draft-rows tr').filter({hasText:'Legacy bank draft'});
    await legacy.waitFor();
    assert.equal(await legacy.getByRole('button',{name:/Edit|Submit|Delete/}).count(),0);
    assert.ok(!calls.some(([n])=>/save_creator_bank_draft|submit_payment/.test(n)));
    nativeOnly=true;
    await page.reload();
    await page.locator('#draft-rows tr').filter({hasText:'Corrected assembly'}).waitFor();
    assert.equal(await newRequest.isEnabled(),true);
    await newRequest.click();
    await page.locator('#pras-create-method').selectOption('bank_transfer');
    await form.locator('[name=request_kind]').selectOption('payroll');
    assert.equal(await project.isVisible(),false);
    assert.equal(await form.locator('[name=attachments]').isVisible(),false);
    assert.equal(await form.locator('[name=beneficiary]').isVisible(),false);
    assert.equal(await form.locator('[name=currency]').isVisible(),false);
    await form.locator('[name=amount]').fill('0.30');
    await form.locator('[name=due]').fill('2026-12-21');
    const payForm=form.locator('[data-payroll-allocation]');
    await payForm.getByRole('button',{name:'Add department'}).click();
    await payForm.getByRole('button',{name:'Add department'}).click();
    const dept=payForm.getByRole('combobox',{name:'Cost-bearing department'});
    const amount=payForm.getByRole('textbox',{name:'Payroll amount (SAR)'});
    await dept.nth(0).selectOption('10');
    await dept.nth(1).selectOption('11');
    assert.equal(await dept.nth(1).locator('option[value="10"]').isDisabled(),true);
    await amount.nth(0).fill('0.10');
    await amount.nth(1).fill('0.21');
    assert.equal(await form.getByRole('button',{name:'Save Draft'}).isEnabled(),false);
    await amount.nth(1).fill('0.20');
    await form.getByRole('button',{name:'Save Draft'}).click();
    const payrollRow=page.locator('#draft-rows tr').filter({hasText:'Payroll draft only'});
    await payrollRow.waitFor();
    assert.match(await payrollRow.innerText(),/2 payroll departments/);
    assert.equal(await payrollRow.getByRole('button',{name:/submit|documents/i}).count(),0);
    const payrollWrite=calls.find(([n])=>n==='save_native_payroll_draft')[1];
    assert.deepEqual(payrollWrite.p_allocations,[{department_id:'10',amount_sar:'0.10'},{department_id:'11',amount_sar:'0.20'}]);
    await payrollRow.getByRole('button',{name:/Edit payment draft/}).click();
    assert.equal(await form.locator('[name=request_kind]').isDisabled(),true);
    await dept.nth(1).waitFor();
    assert.equal(await dept.nth(1).inputValue(),'11');
    assert.equal(await amount.nth(1).inputValue(),'0.20');
    await form.locator('[name=amount]').fill('0.40');
    await amount.nth(1).fill('0.30');
    await form.getByRole('button',{name:'Save Draft'}).click();
    await page.waitForFunction(()=>document.querySelector('#draft-rows')?.textContent.includes('SAR 0.40'));
    const edits=calls.filter(([n])=>n==='save_native_payroll_draft');
    assert.equal(edits.length,2);
    assert.equal(edits[1][1].p_version,1);
    assert.ok(!calls.some(([n])=>/submit.*payroll|submit_native_bank/.test(n)));
    console.log('PASS real PRAS Chromium direct and Payroll draft create/edit, company isolation and aggregate-only/no-submit UI using fixture RPCs');
  } finally {await browser.close();}
})().catch(error=>{console.error(error);process.exitCode=1;});
