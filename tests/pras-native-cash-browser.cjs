const assert=require('node:assert/strict');
const fs=require('node:fs');
const path=require('node:path');
const source=name=>path.join(__dirname,'..',name);
(async()=>{
  const {chromium}=require('playwright');
  const pkg=process.env.CHROMIUM_EXECUTABLE?null:(await import(require.resolve('@sparticuz/chromium'))).default;
  const browser=await chromium.launch({headless:true,executablePath:process.env.CHROMIUM_EXECUTABLE||await pkg.executablePath(),args:pkg?.args||[]});
  try {
    const page=await browser.newPage();
    page.setDefaultTimeout(6000);
    await page.route('**/*',r=>r.abort());
    await page.setContent(fs.readFileSync(source('payments-management.html'),'utf8')
      .replace(/<script\b[^>]*>[\s\S]*?<\/script>/gi,'').replace(/<link\b[^>]*>/gi,''));
    for(const name of ['pras-native-filing.js','pras-budget-advisory.js','pras-cash-batches.js'])await page.addScriptTag({path:source(name)});
    await page.evaluate(async()=>{
      const $=selector=>document.querySelector(selector);
      const panel=$('#pras-cash-batches');
      for(let node=panel;node;node=node.parentElement)node.hidden=false;
      window.calls=[];
      let pending=false,bankPending=false;
      const reference={id:'doc',title:'Cash materials',status:'manager',department:'Fabrication',project:null,total_sar:'25.10',
        native:true,version:2,role:'manager',can_open_documents:true,
        budget_advisory:[{state:'missing_budget',period:'2027-01-01'}]};
      const recordOrigin={company_id:'peg',company_code:'PEG',company_name:'Power Energy',department_id:'1',department_name:'Purchasing',can_add:true,can_edit:true};
      const rpc=async(name,args)=>{
        window.calls.push([name,args]);
        if(name==='native_filing_origins')return [recordOrigin];
        if(name==='native_filing_choices')return [{department_id:'2',department_name:'Fabrication',can_file_without_project:true,
          projects:[{id:'11',name:'Bridge'}]}];
        if(name==='save_native_cash')return 1;
        if(name==='native_cash_workspace')return pending ? [reference] : [];
        if(name==='manager_payment_queue')return bankPending ? [{id:'bank1',version:2,reference:'BANK1',native_request:true,
          company:'PEG',purpose:'Native bank approval',requester:'Requester',department:'Fabrication',beneficiary:'Vendor',
          currency:'SAR',amount:'20.00',budget_advisory:{state:'over_budget',shortfall_sar:'3.00'}}] : [];
        if(name==='decide_native_manager'){bankPending=false;return;}
        if(name==='native_cash_detail')return {lines:[{line:1,movement_on:'2027-01-05',beneficiary:'Demo Vendor',amount_sar:'25.10',
          purpose:'Materials',documents:[{number:1,filename:'proof.pdf'}]}],events:[]};
        if(name==='decide_native_cash'){pending=false;return 'treasury';}
        if(name==='cash_batch_workspace')return {batches:[],centers:[{label:'LEGACY-DO-NOT-SHOW'}]};
        throw Error(name);
      };
      const feedback=(selector,text)=>{$(selector).textContent=text;};
      const fillSelect=(select,rows,placeholder,current)=>{
        select.replaceChildren(new Option(placeholder,''),...rows.map(([id,name])=>new Option(name,id)));
        select.value=current||'';if(select.selectedIndex<0)select.value='';
      };
      window.cash=window.createPrasCashBatches({rpc,feedback,fillSelect,documents:{button:()=>document.createElement('button')},loadWorkspace:async()=>{},readProof:async file=>({
        p_proof_name:file.name,p_proof_mime:'application/pdf',p_proof_base64:'JVBERi0xLjQ='
      })});
      window.showManager=()=>{pending=true;panel.dispatchEvent(new CustomEvent('pras-queue-scope',{detail:'department'}));};
      window.showBankManager=()=>{bankPending=true;const mp=$('#pras-manager-payments');mp.hidden=false;
        mp.dispatchEvent(new CustomEvent('pras-queue-scope',{detail:'department'}));};
      $('#pras-cash-create-form').hidden=false;
      $('#draft-dialog').showModal();
      // about:blank has no secure-context crypto.randomUUID on some Chromium builds.
      if (!crypto.randomUUID) crypto.randomUUID=()=> '00000000-0000-0000-0000-000000000099';
      await cash.prepareCash();
    });
    const form=page.locator('#pras-cash-create-form');
    await form.getByLabel('Charged Department').selectOption('2');
    await form.getByLabel('Payment Title').fill('Cash materials');
    await form.getByLabel('Movement Date').fill('2027-01-05');
    await form.getByLabel('Beneficiary',{exact:true}).fill('Demo Vendor');
    await form.getByLabel('Purpose',{exact:true}).fill('Materials');
    await form.getByLabel('Amount (SAR)').fill('25.10');
    assert.equal(await form.getByLabel('Project (optional)').inputValue(),'');
    await form.getByRole('button',{name:'Send to Manager'}).click();
    await page.getByText('Attach 1 to 3 documents').waitFor();
    await form.getByLabel('Supporting Documents').setInputFiles({name:'proof.pdf',mimeType:'application/pdf',buffer:Buffer.from('%PDF-1.4')});
    await form.getByRole('button',{name:'Send to Manager'}).click();
    await page.getByText('Sent to the assigned manager.').waitFor();
    const save=await page.evaluate(()=>window.calls.find(([name])=>name==='save_native_cash')[1]);
    assert.equal(save.p_project,null);
    assert.equal(save.p_origin,'1');
    assert.equal(save.p_department,'2');
    assert.equal(save.p_company,'peg');
    assert.equal(save.p_lines[0].amount_sar,'25.10');
    assert.ok(!Object.keys(save).some(key=>key.includes('center')));
    await page.evaluate(()=>showManager());
    await page.getByRole('button',{name:'Open Payment',exact:true}).click();
    await page.getByText('Outside budget: no approved budget line. Approval can continue.').waitFor();
    await page.locator('#pras-workflow-confirm').click();
    await page.getByText('Sent to Treasury.').waitFor();
    assert.ok(await page.evaluate(()=>window.calls.some(([name])=>name==='decide_native_cash')));
    await page.getByLabel('Cash records').selectOption('legacy');
    await page.getByText('No batches or payments in this queue.').waitFor();
    assert.equal(await page.getByText('LEGACY-DO-NOT-SHOW').count(),0);
    await page.evaluate(()=>showBankManager());
    await page.locator('#pras-manager-list').getByRole('button',{name:'Review'}).click();
    await page.getByText('Outside budget by SAR 3.00. Approval can continue.').waitFor();
    await page.locator('#pras-workflow-confirm').click();
    await page.locator('#pras-manager-status').getByText('Sent to Finance.').waitFor();
    const bankReview=await page.evaluate(()=>window.calls.find(([name])=>name==='decide_native_manager'));
    assert.equal(bankReview[1].p_id,'bank1');
    console.log('PASS Chromium native cash filing/review and native bank manager dispatch and advisory');
  } finally {await browser.close();}
})().catch(e=>{console.error(e);process.exitCode=1;});
