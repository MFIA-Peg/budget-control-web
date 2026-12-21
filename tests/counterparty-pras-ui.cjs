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
    let nativeOnly=false;let payeeCalls=0;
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
      if(!url.pathname.startsWith('/rest/v1/rpc/budget_v2_')) return route.abort();
      const headers={'Access-Control-Allow-Origin':'*','Access-Control-Allow-Methods':'POST,OPTIONS',
        'Access-Control-Allow-Headers':'authorization,apikey,content-type','Content-Type':'application/json'};
      if(request.method()==='OPTIONS') return route.fulfill({status:204,headers});
      const name=url.pathname.includes('budget_v2_pras_')?url.pathname.split('budget_v2_pras_').pop():url.pathname.split('budget_v2_').pop();
      const args=request.postDataJSON()||{};
      calls.push([name,args]);
      let body=[];
      if(name==='access') body={system_admin:false};
      else if(name==='current_user_name') body={display_name:'Fixture user'};
      else if(name==='touch_session') body={state:'ready',remaining_ms:600000};
      else if(name==='native_bootstrap') body={state:'ready',administrator:false,scoped_roles:true,companies:workspace.companies};
      else if(name==='creator_workspace') body=nativeOnly?{state:'landing'}:workspace;
      else if(name==='native_filing_origins') body=origins;
      else if(name==='native_filing_choices') body=choices;
      else if(name==='native_bank_workspace') body=saved;
      else if(name==='native_payroll_departments') body=[
        {department_id:'10',name:'Purchasing'},{department_id:'11',name:'Fabrication'}
      ];
      else if(name==='native_draft_beneficiaries') body=[{id:'vendor',reference:'BEN-1',name:'Native Vendor',status:'approved'}];
      else if(name==='save_classified_payee') {
        payeeCalls++;
        if(payeeCalls===1){assert.equal(args.p_details.kind,'local_individual');assert.equal(args.p_accounts[0].proof_base64,null);assert.equal(args.p_accounts[0].bank,'');assert.equal(args.p_accounts[0].account_number,'12345678');}
        if(payeeCalls===2){assert.equal(args.p_details.kind,'government');assert.equal(args.p_details.service_type,'Renewal');assert.equal(args.p_accounts.length,0);}
        body='BEN-'+(payeeCalls+1);
      }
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
    await newRequest.waitFor().catch(async e=>{console.error(await page.locator("body").innerText(),calls.slice(-20));throw e;});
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
    await page.locator('#draft-add-beneficiary').click();
    const payee=page.locator('#beneficiary-form');
    await payee.locator('[name=type]').selectOption('local_individual');
    await payee.locator('[name=name]').fill('Test individual');
    await payee.locator('[name=holder]').fill('Test individual');
    await payee.locator('[name=iban]').fill('SA1234567890123456789012');
    await payee.locator('[name=account]').fill('12345678');
    assert.equal(await payee.locator('[name=bank]').getAttribute('required'),null);
    assert.equal(await payee.locator('[name=proof]').getAttribute('required'),null);
    await payee.locator('#save-beneficiary').click();
    await page.locator('#beneficiary-form').waitFor({state:'hidden'});
    assert.equal(payeeCalls,1);
    await page.locator('#draft-add-beneficiary').click();
    await payee.locator('[name=type]').selectOption('government');
    await payee.locator('[name=name]').fill('Government fixture');
    await payee.locator('[name=service_type]').fill('Renewal');
    assert.equal(await payee.locator('#registration-banks').isVisible(),false);
    await payee.locator('#save-beneficiary').click();
    await payee.waitFor({state:'hidden'});
    assert.equal(payeeCalls,2);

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

    await page.evaluate(async company=>{
      const feedback=(selector,message)=>{document.querySelector(selector).textContent=message;};
      const documents={button:()=>{const b=document.createElement('button');b.textContent='Open documents';return b;}};
      const handoff=window.createPrasPaymentHandoff({rpc:async name=>name==='payment_execution_stage_queue'?[{beneficiary:'Test individual',registration_proof_pending:true}]:[],feedback,documents,refreshExecution:()=>{},proofButton:()=>document.createElement('button'),readProof:()=>{}});
      await handoff.open({id:company,role:'treasury'});
      const finance=window.createPrasPaymentRequests({rpc:async name=>name==='payment_finance_queue'?[{id:'finance-test',reference:'PAY-TEST',beneficiary:'Test individual',purpose:'Fixture payment',amount_sar:'200.00',currency:'SAR',actionable:true,finance_status:'pending_finance',payment_method:'bank_transfer',registration_proof_pending:true,can_approve:true}]:[],feedback,documents,fillSelect:()=>{},loadWorkspace:()=>{}});
      await finance.openQueue({id:company,role:'finance'});
    },co);
    const upload=page.locator('#treasury-handoff-list');
    assert.match(await upload.innerText(),/Test individual.*Contact the payment creator/s);
    assert.equal(await upload.locator('button').count(),0);
    assert.doesNotMatch(await upload.innerText(),/200\.00|SAR|PAY-TEST/);
    const financeRow=page.locator('#payment-finance-list');
    assert.match(await financeRow.innerText(),/Beneficiary not approved for bank upload/);
    assert.match(await financeRow.innerText(),/200\.00/);
    assert.equal(await financeRow.locator('button').filter({hasText:/Approve/}).count(),1);
    console.log('PASS: real PRAS form accepts classified beneficiary without proof, government service has no bank fields, bank upload row shows only name and creator instruction, Finance sees red warning and can approve.');
  }finally{await browser.close();}
})().catch(e=>{console.error(e);process.exitCode=1});
