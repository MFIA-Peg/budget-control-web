const assert=require('node:assert/strict');
const path=require('node:path');
const fs=require('node:fs');
const {chromium}=require('playwright');
const file=name=>path.join(__dirname,'..',name);
(async()=>{
  const pkg=process.env.CHROMIUM_EXECUTABLE ? null : (await import(require.resolve('@sparticuz/chromium'))).default;
  const browser=await chromium.launch({headless:true,
    executablePath:process.env.CHROMIUM_EXECUTABLE||await pkg.executablePath(),args:pkg?.args||[]});
  try {
    const page=await browser.newPage();
    await page.route('**/*',route=>route.abort());
    await page.setContent(fs.readFileSync(file('payments-management.html'),'utf8')
      .replace(/<script\b[^>]*>[\s\S]*?<\/script>/gi,'').replace(/<link\b[^>]*>/gi,''));
    for(const module of ['pras-budget-advisory.js','pras-native-payroll-processing.js']) await page.addScriptTag({path:file(module)});
    await page.evaluate(()=>{
      for(let p=document.getElementById('pras-native-payroll-processing');p;p=p.parentElement) p.hidden=false;
      window.eventScope=scope=>window.dispatchEvent(new CustomEvent('pras-operating-scope',{detail:{scope,company:'PEG'}}));
      window.events=[];
      const record={id:'fixture-run',attempt:1,version:0,reference:'PAYROLL-1',period:'2026-12-01',total_sar:'0.30',
        department_totals:[{department:'Operations',amount_sar:'0.10',advisory:{state:'over_budget',shortfall_sar:'0.02'}}],
        funding_accounts:[{id:'treasury-bank',label:'Treasury Bank'}],bank_officers:[{id:'officer',name:'Bank Officer'}],require_external_executive:true};
      let expected='fund';
      window.installPrasNativePayrollProcessing({overview:document.getElementById('pras-role-overview'),
        readProof:async file=>({p_proof_mime:file.type,p_proof_base64:'YWJjZA=='}),
        rpc:async(name,payload)=>{
          window.events.push([name,payload]);
          if(name==='native_payroll_processing_queue') return payload.p_stage===expected ? [record] : [];
          if(name==='fund_native_payroll'){expected='handoff';record.version++;return record.version;}
          if(name==='advance_native_payroll'){
            record.version++;
            expected={handoff:'verify',verify:'proof',proof:'post',post:'done'}[payload.p_action];
            return record.version;
          }
          throw Error(name);
        }});
    });
    const scope=s=>page.evaluate(s=>window.eventScope(s),s);
    const dialog=page.locator('#pras-native-payroll-action');
    const submit=()=>dialog.getByRole('button',{name:'Confirm'}).click();
    await scope('initial/queue');
    await page.getByText('Outside budget by SAR 0.02. Approval can continue.').waitFor();
    await page.getByRole('button',{name:'Approve payroll funding'}).click();
    await dialog.locator('[name=account]').selectOption('treasury-bank');
    await dialog.locator('[name=officer]').selectOption('officer');
    await submit(); await dialog.waitFor({state:'hidden'});

    await scope('handoff/incoming');
    await page.getByRole('button',{name:'Record payroll batch sent to the bank'}).click();
    await dialog.locator('[name=reference]').fill('BANK-001');
    await submit(); await dialog.waitFor({state:'hidden'});

    await scope('initial/authorization');
    await page.getByRole('button',{name:'Verify the payroll batch at the bank'}).click();
    await dialog.locator('[name=reference]').fill('BANK-001');
    await dialog.locator('[name=total]').fill('0.30');
    await submit(); await dialog.waitFor({state:'hidden'});

    await scope('handoff/sent');
    await page.getByRole('button',{name:'Record paid payroll and attach bank proof'}).click();
    assert.equal(await dialog.locator('[name=reference]').getAttribute('required'),'');
    await dialog.locator('[name=reference]').fill('EXTERNAL-1');
    await dialog.locator('[name=date]').fill('2026-12-18');
    await dialog.locator('[name=total]').fill('0.30');
    await dialog.locator('[name=file]').setInputFiles({name:'summary.pdf',mimeType:'application/pdf',buffer:Buffer.from('%PDF-test')});
    await submit(); await dialog.waitFor({state:'hidden'});

    await scope('accounting/records');
    await page.getByRole('button',{name:'Record external accounting posting'}).click();
    await dialog.locator('[name=reference]').fill('POST-001');
    await submit(); await dialog.waitFor({state:'hidden'});
    const calls=await page.evaluate(()=>window.events.filter(([name])=>name==='fund_native_payroll'||name==='advance_native_payroll'));
    assert.equal(calls[0][1].p_officer,'officer');
    assert.deepEqual(calls.slice(1).map(([,payload])=>payload.p_action),['handoff','verify','proof','post']);
    assert.equal(calls[3][1].p_reference,'EXTERNAL-1');
    assert.equal(calls[3][1].p_receipt_mime,'application/pdf');
    console.log('PASS Chromium consolidated payroll workflow controls from Finance to Accounting with isolated fixture transport');
  } finally {await browser.close();}
})().catch(error=>{console.error(error);process.exitCode=1;});
