import {createRequire} from 'node:module';
const {chromium} = createRequire(import.meta.url)('playwright');
import {readFileSync} from 'node:fs';
import assert from 'node:assert/strict';
const browser=await chromium.launch({executablePath:process.env.CHROMIUM_EXECUTABLE,headless:true,args:['--no-sandbox','--disable-dev-shm-usage','--disable-gpu']});
const root=new URL('../',import.meta.url);
for (const [width,allowed] of [[1280,true],[390,true],[1280,false]]) {
  const page=await browser.newPage({viewport:{width,height:900}});
  const errors=[], backupActions=[];
  let completed=false;
  page.on('pageerror',error=>errors.push(error.message));
  await page.addInitScript(()=>sessionStorage.setItem('budget-v2-session',JSON.stringify({token:'local-test',expires:Date.now()+3600000})));
  await page.route('https://fixture.example/**',route=>{
    const pathname=new URL(route.request().url()).pathname.split('/').pop();
    try {
      const type=pathname.endsWith('.js')?'text/javascript':pathname.endsWith('.css')?'text/css':'text/html';
      return route.fulfill({contentType:type,body:readFileSync(new URL(pathname,root))});
    } catch { return route.fulfill({status:404}); }
  });
  await page.route('https://intacxurcibujhozrxoq.supabase.co/**',route=>{
    const path=new URL(route.request().url()).pathname;
    if(route.request().method()==='OPTIONS') return route.fulfill({status:204,headers:{'access-control-allow-origin':'*','access-control-allow-methods':'GET,POST,OPTIONS','access-control-allow-headers':'*'}});
    let result=null;
    if(path.endsWith('/budget_v2_pras_draft_workspace')||path.endsWith('/budget_v2_pras_beneficiary_review_access')) result={state:'landing'};
    if(path.endsWith('/budget_v2_pras_payment_backup_companies')) result=allowed?[{id:'A',label:'Test Company A'}]:[];
    if(path.endsWith('/budget_v2_pras_payment_backup_queue')) result=completed?[]:[
      {id:'DEMO',version:2,stage:'pending_finance',reference:'A-PAY-01',requester:'Original Requester',purpose:'Payment for fixture',
       amount:'100.00',currency:'SAR',beneficiary:'Test Vendor',cost_center:'CC-01',due_date:'2026-12-09',
       funding_accounts:[{id:'P1',label:'Test Bank'}],destination_bank:'Destination Bank',destination_last_four:'1234'}
    ];
    if(path.endsWith('/budget_v2_pras_payment_backup_act')) {
      backupActions.push(route.request().postDataJSON());
      completed=true;
    }
    if(path.endsWith('/budget_v2_pras_payment_backup_history')) result=completed?[
      {prior_role:'finance',prior_stage:'pending_finance',action_code:'approve_finance',reason:'Assigned reviewer unavailable',actor:'Acting Admin',occurred_at:'2026-12-09T06:01:15Z'}
    ]:[];
    if(path.endsWith('/user')) result={factors:[{id:'factor1',status:'verified',factor_type:'totp'}]};
    if(path.endsWith('/challenge')) result={id:'challenge1'};
    if(path.endsWith('/verify')) result={access_token:'refreshed-local-test',refresh_token:'local-test-refresh',expires_in:3600};
    return route.fulfill({status:200,headers:{'access-control-allow-origin':'*'},contentType:'application/json',body:JSON.stringify(result)});
  });
  await page.goto('https://fixture.example/payments-management.html');
  await page.waitForLoadState('networkidle');
  const panel=page.locator('#payment-backup-panel');
  assert.equal(await panel.isVisible(),allowed);
  if (allowed) {
    await panel.getByRole('button',{name:'Act on Behalf'}).click();
    const dialog=page.getByRole('dialog',{name:'Act on Behalf'});
    assert.equal(await dialog.isVisible(),true);
    assert.match(await dialog.innerText(),/Test Vendor/);
    assert.match(await dialog.innerText(),/•••• 1234/);
    await dialog.locator('select[name=account]').selectOption('P1');
    await dialog.getByRole('button',{name:'Confirm'}).click();
    assert.equal(backupActions.length,0);
    await dialog.getByRole('textbox',{name:'Reason for Acting on Behalf'}).fill('Assigned reviewer unavailable');
    await dialog.getByRole('textbox',{name:'Authenticator Code'}).fill('123456');
    await dialog.getByRole('button',{name:'Confirm'}).click();
    await page.getByText('Step completed and recorded', {exact:false}).waitFor();
    assert.deepEqual(backupActions,[{p_company:'A',p_id:'DEMO',p_version:2,p_action:'approve_finance',p_reason:'Assigned reviewer unavailable',p_data:{account:'P1'}}]);
    await page.getByText('Recent Actions on Behalf').click();
    await page.getByText(/Acting Admin on behalf of finance/).waitFor();
    assert.equal(await page.evaluate(()=>document.documentElement.scrollWidth<=window.innerWidth),true);
  }
  assert.deepEqual(errors,[]);
  await page.close();
}
await browser.close();
console.log('Browser: desktop + 390px mobile PRAS entry point; permission-gated view, masked context, dialog, required reason/TOTP, expected RPC, audit history, no page overflow.');
