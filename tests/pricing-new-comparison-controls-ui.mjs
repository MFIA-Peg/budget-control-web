import assert from 'node:assert/strict';
import {chromium} from 'playwright';
import serverless from '@sparticuz/chromium';
import fs from 'node:fs/promises';
const browser=await chromium.launch({executablePath:await serverless.executablePath(),args:serverless.args,headless:true});
try{
 for(const width of [1200,390]){
 const page=await browser.newPage({viewport:{width,height:900}});
 page.setDefaultTimeout(7000);
 const failures=[];page.on('pageerror',error=>failures.push(error.message));
 await page.addInitScript(()=>sessionStorage.setItem('budget-v2-session',JSON.stringify({token:'fake',expires:Date.now()+100000})));
 await page.route('https://local.test/**',async route=>{
  const f=new URL(route.request().url()).pathname.replace(/^\//,'');
  try{await route.fulfill({body:await fs.readFile(new URL('../'+f,import.meta.url)),
   contentType:{html:'text/html',css:'text/css',js:'application/javascript'}[f.split('.').at(-1)]});}
  catch{await route.fulfill({status:404,body:''});}
 });
 await page.route('https://cdn.jsdelivr.net/**',route=>route.fulfill({body:'',contentType:'application/javascript'}));
 const calls=[];
 await page.route('https://intacxurcibujhozrxoq.supabase.co/**',async route=>{
  const fn=new URL(route.request().url()).pathname.split('/').at(-1).replace('budget_v2_pricing_','');
  const payload=route.request().method()==='POST'?route.request().postDataJSON():null;
  if(['save_tender','save_supplier_terms','line_dispatch_to'].includes(fn))calls.push({fn,payload});
  const out={
   access:{can_enter:true,permissions:{can_read:true,can_add:true,can_edit:true,can_submit:true}},
   master_data:{customers:[{id:3,name:'Customer'}],projects:[{id:5,name:'Project'}],departments:[{id:4,name:'Dept'}],orders:[{id:7,order_number:'CPR-7',department_ids:[4],department_id:4,customer_id:3,project_id:5}]},
   categories:[],tender_catalog:{items:[{item_code:'ABC',description:'Test fitting'}],suppliers:['Example']},line_inbox_stages:['creator'],
   save_tender:{id:21,comparison_no:'CMP-NEW',is_preliminary:false},
   save_supplier_terms:{},line_dispatch_details:{recipients:[{id:'reviewer',name:'Reviewer',role:'purchasing'}]},line_dispatch_to:{},
   workspace_list:[],get_report:{project_name:'Project',order_number:'CPR-7',title:'Test pricing',comparison_date:'2026-12-09'},
   report_details:{order_id:7,department_id:4,suppliers:[{name:'Example'}]},
   get_editable:{comparison_no:'CMP-1'}
  };
  return route.fulfill({json:out[fn]??[]});
 });
 await page.goto('https://local.test/supplier-pricing.html?view=comparisons');
 await page.locator('#add-new-comparison').click();
 await page.locator('#order-id').selectOption('7');
 await page.locator("#department-id").selectOption("4");
 await page.locator('#tender-continue').click();
 for(const name of ['Items & Prices','Terms & Discounts','View Report','Close','Send for Review','Save & Close'])
  assert.equal(await page.locator('#tender-dialog').getByRole('button',{name,exact:true}).isVisible(),true,name);
 await page.locator('#tender-catalog-item').selectOption('ABC');
 await page.locator('#tender-add-catalog').click();
 await page.locator('#head select').first().selectOption('Example');
 await page.locator('#rows [data-price="0"]').fill('100');
 const originalPriceCell=page.locator('#rows [data-price="0"]').locator('xpath=ancestor::td');
 assert.equal(await originalPriceCell.locator('.supplier-price-note-star').count(),0);
 await originalPriceCell.locator('summary').click();
 await originalPriceCell.locator('[data-price-note]').fill('Original creator note');
 const originalStar=originalPriceCell.locator('.supplier-price-note-star');
 assert.equal(await originalStar.textContent(),'★');
 await originalStar.click();
 assert.equal(await page.getByRole('tooltip').textContent(),'Original creator note');
 await originalStar.click();
 assert.equal(await page.getByRole('tooltip').filter({visible:true}).count(),0);
 await page.locator('#rows .entry-add-alternative').click();
 const altRow=page.locator('#rows .entry-alternative');
 await altRow.locator('[data-alternative-description]').fill('Technical substitute');
 await altRow.locator('[data-price="0"]').fill('90');
 await altRow.locator('summary').click();
 await altRow.locator('[data-price-note]').fill('Alternative creator note');
 await altRow.locator('.supplier-price-note-star').click();
 assert.equal(await page.getByRole('tooltip').textContent(),'Alternative creator note');
 await altRow.locator('[data-alternative-description]').click();
 assert.equal(await page.getByRole('tooltip').filter({visible:true}).count(),0);
 await page.getByRole('button',{name:'Terms & Discounts',exact:true}).click();
 await page.getByRole('combobox',{name:'Payment Terms'}).selectOption('30 days');
 await page.getByRole('button',{name:'View Report',exact:true}).click();
 await page.getByRole('heading',{name:'Comparison Report Preview'}).waitFor();
 await page.getByRole('button',{name:/100\.00 · Supplier price note/}).click();
 assert.equal(await page.getByRole('tooltip').textContent(),'Original creator note');
 await page.getByRole('button',{name:/90\.00 · Supplier price note/}).click();
 assert.equal(await page.getByRole('tooltip').textContent(),'Alternative creator note');
 await page.keyboard.press('Escape');
 assert.equal(calls.length,0);
 await page.getByRole('button',{name:'Back to Entry',exact:true}).click();
 await page.locator('#tender-send-review').click();
 await page.waitForFunction(()=>document.querySelector('#report-review-recipient').value==='reviewer');
 assert.deepEqual(calls.map(x=>x.fn),['save_tender','save_supplier_terms']);
 await page.locator('#report-review-cancel').click();
 await page.locator('#report-review-dialog').waitFor({state:'hidden'});
 assert.equal(await page.locator('#tender-dialog').isVisible(),true);
 assert.equal(calls.some(x=>x.fn==='line_dispatch_to'),false);
 await page.locator('#tender-send-review').click();
 await page.waitForFunction(()=>document.querySelector('#report-review-recipient').value==='reviewer');
 await page.locator('#report-review-confirm').click();
 await page.locator('#tender-dialog').waitFor({state:'hidden'});
 const sends=calls.filter(x=>x.fn==='line_dispatch_to');
 assert.equal(sends.length,1);
 assert.equal(sends[0].payload.p_recipient,'reviewer');
 assert.equal(sends[0].payload.p_comparison_id,21);
 assert.equal(calls.find(x=>x.fn==='save_supplier_terms').payload.p_terms[0].payment_terms,'30 days');
 const savedOffers=calls.find(x=>x.fn==='save_tender').payload.p_payload.items[0].offers;
 assert.deepEqual(savedOffers.map(o=>[o.alternative_description??null,o.price_note]),[[null,'Original creator note'],['Technical substitute','Alternative creator note']]);
 assert.deepEqual(failures,[]);
 await page.close();
 }
 console.log('PASS: new comparison navigation, report isolation, payment terms, save-first routing, cancel, and explicit send at desktop and mobile widths');
}finally{await browser.close();}
