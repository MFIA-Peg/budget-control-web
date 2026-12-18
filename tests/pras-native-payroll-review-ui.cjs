const assert=require('node:assert/strict');
const path=require('node:path');
const {chromium}=require('playwright');

(async()=>{
  const browserBinary=(await import(require.resolve('@sparticuz/chromium'))).default;
  const browser=await chromium.launch({headless:true,executablePath:await browserBinary.executablePath(),args:browserBinary.args});
  try {
    const page=await browser.newPage();
    page.setDefaultTimeout(7000);
    await page.route('**/*',route=>route.abort());
    await page.setContent('<main id="manager"></main><div id="creator"></div>');
    await page.addScriptTag({path:path.join(__dirname,'../pras-native-payroll-review.js')});
    await page.evaluate(()=>{
      const bank={company_id:'A',company_name:'Power Energy',department_id:'11',department_name:'Fabrication'};
      window.calls=[];
      let pending=true;
      const options={id:'p1',attempt:1,version:1,reference:'PEG-PRL-2026-000001',department_id:'11',
        amount_sar:'1000.05',period:'2026-12-01',budget_advisory:{state:'over_budget',shortfall_sar:'0.05'}};
      const rpc=async(name,args)=>{
        window.calls.push([name,args]);
        if(name==='native_payroll_manager_scopes') return [bank];
        if(name==='native_payroll_manager_queue') return pending ? [{...options,employee:'PRIVATE-EMPLOYEE',total_sar:'999999.99',
          department_id:window.wrongScope?'12':'11'}] : [];
        if(name==='decide_native_payroll_review') {pending=false;return args.p_approved?'approved':'returned';}
        if(name==='submit_native_payroll_review') return {reference:options.reference,status:'pending_manager'};
        throw Error(name);
      };
      window.panel=window.PrasNativePayrollReview.createManagerPanel({container:document.querySelector('#manager'),rpc});
      const creator=document.querySelector('#creator');
      const button=window.PrasNativePayrollReview.ownerButton({record:{id:'p1',version:1,request_kind:'payroll',
        request_status:'draft',can_submit_payroll:true},rpc,onDone:result=>{creator.append(result.reference);}});
      creator.append(button);
      if(window.PrasNativePayrollReview.ownerButton({record:{id:'p1',version:1,request_kind:'payroll',
        request_status:'pending_finance',can_submit_payroll:true},rpc})!==null) throw Error('unexpected actionable Finance row');
      void window.panel.open();
    });
    await page.getByText('This department is outside its payroll budget by SAR 0.05. Review may continue.',{exact:true}).waitFor();
    const manager=page.locator('#manager');
    let visible=await manager.innerText();
    assert.match(visible,/SAR 1000\.05/);
    assert.doesNotMatch(visible,/999999|PRIVATE-EMPLOYEE|employee|Finance|Treasury/i);
    await manager.getByRole('button',{name:'Return Payroll for Correction'}).click();
    await manager.getByText('Enter a reason to return the payroll request.').waitFor();
    await manager.getByRole('textbox',{name:'Return reason'}).fill('Check department total');
    await manager.getByRole('button',{name:'Return Payroll for Correction'}).click();
    await manager.getByText('Payroll returned to its creator.').waitFor();
    await page.locator('#creator').getByRole('button',{name:'Send Payroll for Department Review'}).click();
    await page.locator('#creator').getByText('PEG-PRL-2026-000001').waitFor();
    const calls=await page.evaluate(()=>window.calls);
    assert.ok(calls.filter(([n])=>n==='native_payroll_manager_queue')
      .every(([,a])=>a.p_company==='A' && a.p_department==='11'));
    assert.deepEqual(calls.find(([n])=>n==='decide_native_payroll_review')[1],{
      p_id:'p1',p_attempt:1,p_department:'11',p_version:1,p_approved:false,p_note:'Check department total'
    });
    assert.deepEqual(calls.find(([n])=>n==='submit_native_payroll_review')[1],{p_id:'p1',p_version:1});
    await page.evaluate(()=>window.panel.reset());
    assert.doesNotMatch(await manager.innerText(),/1000\.05|outside its payroll budget/);
    console.log('PASS Chromium payroll scoped aggregate display, warning, mandatory return reason and separate submit-for-review action');
  } finally {await browser.close();}
})().catch(e=>{console.error(e);process.exitCode=1;});
