import assert from 'node:assert/strict';
import { chromium } from 'playwright';
import serverless from '@sparticuz/chromium';
import fs from 'node:fs/promises';
const browser=await chromium.launch({executablePath:await serverless.executablePath(),args:serverless.args,headless:true});
try{
 const page=await browser.newPage({viewport:{width:1000,height:900}});
 const failures=[];page.on('pageerror',error=>failures.push(error.message));
 await page.addInitScript(()=>sessionStorage.setItem('budget-v2-session',JSON.stringify({token:'fake',expires:Date.now()+100000})));
 await page.route('https://local.test/**',async route=>{
  const f=new URL(route.request().url()).pathname.replace(/^\//,'');
  try{await route.fulfill({body:await fs.readFile(new URL('../'+f,import.meta.url)),
   contentType:{html:'text/html',css:'text/css',js:'application/javascript'}[f.split('.').at(-1)]});}
  catch{await route.fulfill({status:404,body:''});}
 });
 await page.route('https://cdn.jsdelivr.net/**',route=>route.fulfill({body:'',contentType:'application/javascript'}));
 const starting={id:1,number:1,version:1,status:'draft',comparison:'CMP-1',stage:'purchasing',can_edit:true,
  rows:[{item_id:100,line:1,included:true,code:'ABC',description:'Test item',quantity:1,unit:'EA',offers:[{supplier:'Example',gross:100,discount:0}]}],
  original_rows:[],recipients:[{id:'buyer',name:'Purchasing Reviewer'}],revisions:[{id:1,number:1,status:'draft'}],
  supplier_terms:[{supplier:'Example',payment_terms:'30 days',supply_terms:'Immediate',delivery_notes:'',quote_discount_sar:0,quote_discount_mode:'full_quote_only'}],
  coverage:{assignee:'Regular Creator',title:'Coverage fixture',date:'2026-12-09'}};
 let saved=false, sent=false;
 await page.route('https://intacxurcibujhozrxoq.supabase.co/**',async route=>{
  const fn=new URL(route.request().url()).pathname.split('/').at(-1).replace('budget_v2_pricing_','');
  if(fn==='numbered_revision_with_terms'){
   const payload=route.request().postDataJSON();
   if(payload.p_action==='save'){
    assert.equal(payload.p_rows[0].quantity,'2');assert.equal(payload.p_version,1);
    assert.equal(payload.p_supplier_terms[0].payment_terms,'60 days');
    assert.equal(payload.p_supplier_terms[0].quote_discount_sar,'12');
    saved=true;
    return route.fulfill({json:{...starting,rows:payload.p_rows,supplier_terms:payload.p_supplier_terms,version:2}});
   }
   if(payload.p_action==='reissue'){
    assert.equal(payload.p_rows[0].quantity,'2');assert.equal(payload.p_version,2);assert.equal(payload.p_recipient,'buyer');
    assert.equal(payload.p_supplier_terms[0].payment_terms,'60 days');sent=true;
    return route.fulfill({json:{...starting,rows:payload.p_rows,version:3,status:'reissued',can_edit:false}});
   }
   return route.fulfill({json:starting});
  }
  return route.fulfill({json:{items:[],suppliers:[]}});
 });
 await page.goto('https://local.test/returned-comparison-revision.html?comparison=1');
 await page.getByText('Draft · Not sent · On behalf of Regular Creator').waitFor();
 await page.getByRole('button',{name:'Edit',exact:true}).click();
 await page.getByLabel('Quantity',{exact:true}).fill('2');
 await page.getByText('Terms & Discounts',{exact:true}).click();
 await page.getByLabel('Payment Terms',{exact:true}).fill('60 days');
 await page.getByLabel('Additional Quote Discount (SAR)',{exact:true}).fill('12');
 await page.getByRole('button',{name:'Save Draft',exact:true}).click();
 await page.getByText('Draft saved. No items were sent.').waitFor();
 assert.equal(saved,true);
 await page.getByRole('button',{name:'Reissue',exact:true}).click();
 await page.getByLabel('Purchasing Manager').selectOption('buyer');
 await page.getByText('Selected reviewer: Purchasing Reviewer',{exact:true}).waitFor();
 await page.getByLabel('Revision Note').fill('Completed the creator revision');
 await page.getByRole('button',{name:'Reissue and Send'}).click();
 await page.getByText('Revision reissued. Only its included returned items were sent.').waitFor();
 assert.equal(sent,true);
 assert.deepEqual(failures,[]);
 console.log('PASS: returned comparison cover role edits quantity, saves and reissues in browser');
}finally{await browser.close();}
