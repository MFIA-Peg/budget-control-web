import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import chromiumBinary from '@sparticuz/chromium';
import { chromium } from 'playwright';

const browser=await chromium.launch({executablePath:await chromiumBinary.executablePath(),args:chromiumBinary.args,headless:true});
const js=await readFile(new URL('../pras-master-review-backup.js',import.meta.url),'utf8');
try {
 const errors=[];
 for(const viewport of [{width:390,height:844},{width:1280,height:900}]){
  const p=await browser.newPage({viewport});
  p.on('pageerror',e=>errors.push(e.message));
  await p.setContent('<main id="fixture"></main>');
  await p.addScriptTag({content:js});
  await p.evaluate(()=>{
   window.calls=[];
   const fixture={id:'bank-fixture',version:4,reference:'BEN-17',beneficiary:'Fixture Vendor',bank_name:'Sample Bank',masked_account:'•••• 9993',currency:'SAR',document_expiry:'2027-01-30',stage:'pending_treasury',may_advance:false};
   const mock={
    master_review_backup_companies:[{id:'co',label:'Example Company'}],
    master_review_backup_history:[{actor:'Fixture Manager',prior_role:'treasury',decision:'return',reason:'Destination evidence missing',occurred_at:'2026-12-09T16:00:00Z'}]
   };
   const rpc=async(key,params)=>{
    window.calls.push([key,params]);
    if(key==='master_review_backup_queue')return params.p_kind==='bank'&&!window.didAct?[fixture]:[];
    if(key==='master_review_backup_act'){window.didAct=true;return null;}
    return mock[key];
   };
   window.fixture=window.createPrasMasterReviewBackup({root:document.querySelector('#fixture'),rpc,confirmReviewIdentity:async code=>{if(code!=='123456')throw Error('Retry authentication');}});
   return window.fixture.initialize();
  });
  await p.getByRole('combobox',{name:'Review queue'}).selectOption('bank');
  await p.getByText('Sample Bank · •••• 9993 · SAR',{exact:true}).waitFor();
  await p.getByRole('button',{name:'Act on Behalf',exact:true}).click();
  const dialog=p.getByRole('dialog',{name:'Act on Behalf',exact:true});
  assert.equal(await dialog.getByRole('combobox',{name:'Decision'}).locator('option').count(),1);
  assert.equal(await dialog.getByRole('combobox',{name:'Decision'}).inputValue(),'return');
  await dialog.getByRole('textbox',{name:'Reason'}).fill('Destination evidence missing');
  await dialog.getByRole('textbox',{name:'Authenticator code'}).fill('123456');
  await dialog.getByRole('button',{name:'Confirm'}).click();
  const history=p.getByRole('dialog',{name:'Act on Behalf History',exact:true});
  await history.getByText(/Fixture Manager on behalf of treasury/).waitFor();
  assert.deepEqual(await p.evaluate(()=>window.calls.filter(([k])=>k==='master_review_backup_act').map(x=>x[1])),[
   {p_company:'co',p_kind:'bank',p_id:'bank-fixture',p_version:4,p_decision:'return',p_reason:'Destination evidence missing'}
  ]);
  await p.evaluate(()=>window.fixture.reset());
  assert.equal(await p.getByRole('heading',{name:'Act on Behalf · Beneficiary and Bank Reviews'}).isVisible(),false);
  await p.close();
 }
 assert.deepEqual(errors,[]);
 console.log('PASS PRAS master review backup desktop/mobile UI: masked account, Treasury return only, fresh MFA request, audit and reset');
} finally { await browser.close(); }
