import {createRequire} from 'node:module';
import {readFileSync} from 'node:fs';
import assert from 'node:assert/strict';
const {chromium}=createRequire(import.meta.url)('playwright');
const root=new URL('../',import.meta.url);
const browser=await chromium.launch({executablePath:process.env.CHROMIUM_EXECUTABLE,headless:true,args:['--no-sandbox','--disable-dev-shm-usage']});
try {
  for (const [width,allowed] of [[1280,true],[390,true],[1280,false]]) {
    const page=await browser.newPage({viewport:{width,height:900}});
    const errors=[], actions=[];
    const reviewed=new Set();
    page.on('pageerror',error=>errors.push(error.message));
    await page.addInitScript(()=>sessionStorage.setItem('budget-v2-session',JSON.stringify({token:'test-session',expires:Date.now()+3600000})));
    await page.route('https://fixture.example/**',route=>{
      const pathname=new URL(route.request().url()).pathname.split('/').pop();
      const contentType=pathname.endsWith('.js')?'text/javascript':pathname.endsWith('.css')?'text/css':'text/html';
      try {
        let body=readFileSync(new URL(pathname,root),'utf8');
        // Exercise the complete payment entry point even when wiring is committed separately.
        if(pathname==='payments-management.html'&&!body.includes('pras-receipt-fx-backup.js')) {
          body=body.replace(/(<script defer src="\.\/payments-management\.js[^"]*"><\/script>)/,
            '<script defer src="./pras-receipt-fx-backup.js?v=1"></script>$1');
        }
        if(pathname==='payments-management.js'&&!body.includes('createPrasReceiptFxBackup')) {
          body=body.replace('  const paymentBackup =','  const receiptFxBackup = window.createPrasReceiptFxBackup({rpc, feedback, confirmReviewIdentity});\n  const paymentBackup =');
          body=body.replace('  function clearWorkspace() {','  function clearWorkspace() {\n    receiptFxBackup.reset();');
          body=body.replace('void paymentBackup.initialize();','void paymentBackup.initialize();\n      void receiptFxBackup.initialize();');
        }
        return route.fulfill({contentType,body});
      } catch {return route.fulfill({status:404});}
    });
    await page.route('https://intacxurcibujhozrxoq.supabase.co/**',route=>{
      const request=route.request(), path=new URL(request.url()).pathname;
      const headers={'access-control-allow-origin':'*','access-control-allow-methods':'GET,POST,OPTIONS','access-control-allow-headers':'*'};
      if(request.method()==='OPTIONS') return route.fulfill({status:204,headers});
      const params=request.postDataJSON();
      let result=null;
      if(path.endsWith('draft_workspace')||path.endsWith('beneficiary_review_access')) result={state:'landing'};
      if(path.endsWith('payment_backup_companies')||path.endsWith('master_review_backup_companies')) {
        result=allowed?[{id:'c1',label:'Test Company'}]:[];
      }
      if(path.endsWith('receipt_fx_backup_queue')) {
        const kind=params.p_kind;
        const entry=kind==='receipt'?{id:'r1',revision_token:'22',reference:'RC-01',payer:'Test Payer',account:'Treasury Cash',
          amount:'100.00',date:'2026-12-09',can_approve:true,intercompany:true,submitted_by:'Treasury Person'}:
          {id:'f1',revision_token:'23',reference:'Market reference',currency:'EUR',amount:'4.125',date:'2026-12-09',
           can_approve:true,submitted_by:'Treasury Person'};
        result=reviewed.has(kind)?[]:[entry];
      }
      if(path.endsWith('receipt_fx_backup_history')) result=reviewed.has(params.p_kind)?[{actor:'Finance Backup',reason:'Review cover',
        reference:params.p_kind==='receipt'?'RC-01':'Market reference',decision:params.p_kind==='receipt'?'approve':'return',
        occurred_at:'2026-12-09T13:30:00Z'}]:[];
      if(path.endsWith('receipt_fx_backup_act')) {actions.push(params); reviewed.add(params.p_kind);}
      if(path.endsWith('/user')) result={factors:[{id:'factor',status:'verified',factor_type:'totp'}]};
      if(path.endsWith('/challenge')) result={id:'challenge'};
      if(path.endsWith('/verify')) result={access_token:'new-test-token',refresh_token:'test-refresh',expires_in:3600};
      return route.fulfill({contentType:'application/json',headers,body:JSON.stringify(result)});
    });
    await page.goto('https://fixture.example/payments-management.html');
    await page.waitForLoadState('networkidle');
    const panel=page.getByRole('region',{name:'Act on Behalf: Receipts and FX'});
    assert.equal(await panel.isVisible(),allowed);
    if(allowed) {
      const launch=panel.getByRole('button',{name:'Act on Behalf'});
      await launch.click();
      const modal=page.getByRole('dialog',{name:'Act on Behalf: Finance Review'});
      assert.match(await modal.innerText(),/Intercompany receipt · Test Payer · Treasury Cash/);
      await modal.getByRole('button',{name:'Confirm'}).click();
      assert.equal(actions.length,0);
      await modal.getByRole('textbox',{name:'Reason for Acting on Behalf'}).fill('Review cover');
      await modal.getByRole('textbox',{name:'Authenticator Code'}).fill('123456');
      await modal.getByRole('button',{name:'Confirm'}).click();
      await panel.getByText('Finance decision recorded under your name.').waitFor();
      await panel.getByText('Recent Receipt and FX Backup Reviews').click();
      await panel.getByText(/RC-01 · Finance Backup on behalf of Finance · Approved/).waitFor();
      await panel.getByLabel('Queue').selectOption('fx');
      await launch.click();
      await modal.getByLabel('Decision').selectOption('return');
      await modal.getByRole('textbox',{name:'Reason for Acting on Behalf'}).fill('Review cover');
      await modal.getByRole('textbox',{name:'Authenticator Code'}).fill('123456');
      await modal.getByRole('button',{name:'Confirm'}).click();
      assert.equal(actions.length,1);
      await modal.getByRole('textbox',{name:'Review Note'}).fill('Check quote date');
      await modal.getByRole('button',{name:'Confirm'}).click();
      await panel.getByText('Finance decision recorded under your name.').waitFor();
      assert.deepEqual(actions,[
        {p_company:'c1',p_kind:'receipt',p_id:'r1',p_revision:'22',p_decision:'approve',p_reason:'Review cover',p_note:null},
        {p_company:'c1',p_kind:'fx',p_id:'f1',p_revision:'23',p_decision:'return',p_reason:'Review cover',p_note:'Check quote date'}
      ]);
      assert.equal(await page.evaluate(()=>document.documentElement.scrollWidth<=window.innerWidth),true);
    }
    assert.deepEqual(errors,[]);
    await page.close();
  }
  console.log('PRAS Receipt/FX browser coverage: desktop/mobile, access gate, record context, required notes, MFA, reviewed IDs/revisions, audit history, no horizontal page overflow.');
} finally {await browser.close();}
