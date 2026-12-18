const assert = require('node:assert/strict');
const {readFileSync} = require('node:fs');
const path = require('node:path');
const {chromium} = require('playwright');
const file = name => path.join(__dirname,'..',name);
(async()=>{
  const pkg=process.env.CHROMIUM_EXECUTABLE ? null : (await import(require.resolve('@sparticuz/chromium'))).default;
  const browser=await chromium.launch({headless:true, executablePath:process.env.CHROMIUM_EXECUTABLE || await pkg.executablePath(), args:pkg?.args||[]});
  try {
    const page=await browser.newPage();
    await page.route('**/*',r=>r.abort());
    await page.setContent(readFileSync(file('payments-management.html'),'utf8')
      .replace(/<script\b[^>]*>[\s\S]*?<\/script>/gi,'').replace(/<link\b[^>]*>/gi,''));
    for (const name of ['pras-payment-requests.js','pras-payment-execution.js']) await page.addScriptTag({path:file(name)});
    await page.evaluate(async()=>{
      const $=s=>document.querySelector(s);
      const ids=[['peg','PEG','Power Energy Gulf Company'],['other','OTHER','Other']];
      const modes={peg:'finance',other:'executive'};
      window.testCalls=[];
      const record={id:'r1',version:1,reference:'TEST',payment_method:'bank_transfer',currency:'SAR',amount_sar:'100',
        single_external_bank_executive:true,actionable:true,shortfall_sar:0,treasury_handoff_reference:'BANK-1'};
      const rpc=async (name,args)=>{
        window.testCalls.push([name,args]);
        if (name==='payment_approval_mode') return modes[args.p_company];
        if (name==='set_payment_approval_mode') { modes[args.p_company]=args.p_mode; return true; }
        if (name==='payment_execution_stage_queue') return [record];
        if (name==='record_external_executive_payment') return true;
        throw Error(name);
      };
      const feedback=(sel,text)=>{ $(sel).textContent=text; };
      const fillSelect=(sel,rows,placeholder,value)=>{
        sel.replaceChildren(new Option(placeholder,''),...rows.map(([id,label])=>new Option(label,id)));
        sel.value=value || '';
      };
      const documents={button:()=>document.createElement('button')};
      const payment=window.createPrasPaymentRequests({rpc,feedback,fillSelect,documents});
      payment.updateBudgetSelectors({companies:ids.map(([id,code,name])=>({id,code,name})),cost_centers:[]});
      const policy=$('#payment-approval-policy');
      policy.open=true;
      for (let parent=policy;parent;parent=parent.parentElement) parent.hidden=false;
      const execution=window.createPrasPaymentExecution({rpc,feedback,documents,refreshTreasury:()=>{}});
      await execution.open({role:'treasury',id:'peg'});
      for (let parent=$('#execution-panel');parent;parent=parent.parentElement) parent.hidden=false;
    });
    const company=page.locator('#payment-policy-form select[name=company]');
    const mode=page.locator('#payment-policy-form select[name=mode]');
    await company.selectOption('other');
    await page.waitForFunction(()=>document.querySelector('#payment-policy-form select[name=mode]').value==='executive');
    assert.equal(await mode.locator('option[value=external_one]').isDisabled(),true);
    await company.selectOption('peg');
    await page.waitForFunction(()=>document.querySelector('#payment-policy-form select[name=mode]').value==='finance');
    await mode.selectOption('external_one');
    await page.getByRole('button',{name:'Save Workflow'}).click();
    await page.getByText('Approval workflow saved.').waitFor();
    await page.getByRole('button',{name:'Record Paid'}).click();
    await page.locator('#execution-form input[name=execution_date]').fill('2026-12-18');
    await page.locator('#execution-form input[name=proof]').setInputFiles({name:'proof.pdf',mimeType:'application/pdf',buffer:Buffer.from('%PDF-1.4\n')});
    await page.locator('#execution-form input[name=bank_verified]').check();
    await page.locator('#execution-confirm').click();
    assert.equal((await page.evaluate(()=>window.testCalls.filter(([x])=>x==='record_external_executive_payment'))).length,0);
    await page.locator('#execution-form input[name=external_exec_ref]').fill('EXT-TEST');
    await page.locator('#execution-confirm').click();
    await page.getByText('Payment recorded and balances updated.').waitFor();
    const calls=await page.evaluate(()=>window.testCalls);
    assert.deepEqual(calls.find(([x])=>x==='set_payment_approval_mode')[1],
      {p_company:'peg',p_mode:'external_one',p_expected:'finance'});
    assert.equal(calls.find(([x])=>x==='record_external_executive_payment')[1].p_external_approval_reference,'EXT-TEST');
    assert.ok(!calls.some(([x])=>x==='record_executed_payment'));
    console.log('PASS Chromium approval-policy selection and Treasury proof form against isolated fixture RPCs');
  } finally {await browser.close();}
})().catch(e=>{console.error(e);process.exitCode=1;});
