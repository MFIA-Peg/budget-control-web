import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import {chromium} from 'playwright';
import serverless from '@sparticuz/chromium';
const browser=await chromium.launch({executablePath:await serverless.executablePath(),args:serverless.args,headless:true});
try{
 for(const [width,finance] of [[390,true],[1200,true],[1200,false]]){
  const page=await browser.newPage({viewport:{width,height:900}});
  const errors=[];
  page.on('pageerror',error=>errors.push(error.message));
  page.setDefaultTimeout(7000);
  await page.addInitScript(()=>sessionStorage.setItem('budget-v2-session',JSON.stringify({token:'fixture',expires:Date.now()+100000})));
  await page.route('https://example.test/**',async route=>{
   const f=new URL(route.request().url()).pathname.replace(/^\//,'');
   try{await route.fulfill({body:await fs.readFile(new URL('../'+f,import.meta.url)),contentType:{html:'text/html',css:'text/css',js:'application/javascript'}[f.split('.').at(-1)]});}
   catch{await route.fulfill({status:404,body:''});}
  });
  await page.route('https://cdn.jsdelivr.net/**',route=>route.fulfill({body:'',contentType:'application/javascript'}));
  const comparisons=[{id:41,comparison_no:'APP-041',title:'Issued comparison',status:'approved',po_issued:true},{id:42,comparison_no:'APP-042',title:'Budget linked',status:'approved',po_issued:true}];
  const calls=[], files=[];
  let failedOnce=false;
  await page.route('https://intacxurcibujhozrxoq.supabase.co/**',async route=>{
   const path=new URL(route.request().url()).pathname;
   if(path.includes('/storage/v1/object')) {
    calls.push({storage:route.request().postDataJSON()});
    if(!failedOnce){failedOnce=true;return route.fulfill({status:503,json:{message:'Temporary failure'}});}
    files.length=0;
    return route.fulfill({json:[]});
   }
   const name=path.split('/').at(-1).replace('budget_v2_pricing_','');
   const payload=route.request().method()==='POST'?route.request().postDataJSON():null;
   if(name==='finance_delete_comparison'){
    calls.push({purge:payload});
    if(payload.p_comparison_id===42)return route.fulfill({status:409,json:{message:'Deletion blocked: resolve the linked budget entry.'}});
    comparisons.shift();
    files.push('41/quote.pdf');
    return route.fulfill({json:{deleted:true,pending_files:1}});
   }
   const data={access:{can_enter:true,workflow_supervisor:finance,permissions:{can_read:true,can_delete:true}},line_inbox_stages:['creator'],
    finance_delete_access:finance,workspace_list:comparisons,pending_quote_cleanup:{paths:files},finish_quote_cleanup:files.length};
   return route.fulfill({json:data[name]??[]});
  });
  await page.goto('https://example.test/supplier-pricing.html?view=comparisons');
  await page.getByText('Issued comparison (APP-041)',{exact:true}).waitFor();
  const deleteButton=page.getByRole('button',{name:'Delete Permanently',exact:true});
  assert.equal(await deleteButton.count(),finance?2:0);
  if(finance){
   page.once('dialog',d=>d.accept('wrong'));
   await deleteButton.first().click();
   assert.deepEqual(calls,[]);
   page.once('dialog',d=>d.accept('APP-042'));
   await deleteButton.last().click();
   await page.locator('#status').getByText(/resolve the linked budget entry/).waitFor();
   assert.equal(calls.length,1);
   page.once('dialog',d=>d.accept('APP-041'));
   await deleteButton.first().click();
   await page.locator('#status').getByText(/Some supplier quote files are pending/).waitFor();
   await page.getByRole('button',{name:'Retry Pending Quote File Cleanup'}).click();
   await page.locator('#status').getByText('Pending quote files removed.',{exact:true}).waitFor();
   assert.deepEqual(calls.map(c=>c.storage??c.purge),[
    {p_comparison_id:42,p_comparison_no:'APP-042'},
    {p_comparison_id:41,p_comparison_no:'APP-041'},
    {prefixes:['41/quote.pdf']},{prefixes:['41/quote.pdf']}
   ]);
   await page.getByText('Budget linked (APP-042)',{exact:true}).waitFor();
   assert.equal(await page.getByText('Issued comparison (APP-041)',{exact:true}).count(),0);
  }
  assert.deepEqual(errors,[]);
  await page.close();
 }
 console.log('PASS: finance-only comparison delete controls, typed confirmation, linked budget rejection, exact-path file cleanup and retry');
} finally {await browser.close();}
