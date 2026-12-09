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
  if(['finance_create_on_behalf','finance_send_created_comparison'].includes(fn))calls.push({fn,payload});
  const out={
   access:{can_enter:true,permissions:{can_read:true,can_add:true,can_edit:true,can_submit:true}},
   master_data:{customers:[{id:3,name:'Customer'}],projects:[{id:5,name:'Project'}],departments:[{id:4,name:'Dept'}],orders:[{id:7,order_number:'CPR-7',department_ids:[4],department_id:4,customer_id:3,project_id:5}]},
   categories:[],tender_catalog:{items:[{item_code:'ABC',description:'Test fitting'}],suppliers:['Example']},line_inbox_stages:['creator'],
   save_tender:{id:21,comparison_no:'CMP-NEW',is_preliminary:false},
   save_supplier_terms:{},line_dispatch_details:{recipients:[{id:'reviewer',name:'Reviewer',role:'purchasing'}]},line_dispatch_to:{},
   finance_role_mode_access:true,finance_creator_candidates:[{id:'original-creator',name:'Regular Creator'}],finance_create_on_behalf:{id:21,comparison_no:'CMP-NEW',role_owner_id:'original-creator'},finance_creator_send_options:[{id:'reviewer',name:'Reviewer',stage:'purchasing'}],finance_send_created_comparison:{comparison_id:21,stage:'purchasing'},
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
 await page.getByLabel('Create on behalf',{exact:true}).check();
 await page.waitForFunction(()=>document.querySelector('#finance-creator-owner').value==='original-creator');
 await page.getByLabel('Reason for acting on behalf',{exact:true}).fill('The creator is away');
 await page.locator('#tender-continue').click();
 for(const name of ['Items & Prices','Terms & Discounts','View Report','Close','Send for Review','Save & Close'])
  assert.equal(await page.locator('#tender-dialog').getByRole('button',{name,exact:true}).isVisible(),true,name);
 await page.locator('#tender-catalog-item').selectOption('ABC');
 await page.locator('#tender-add-catalog').click();
 await page.locator('#head select').first().selectOption('Example');
 await page.locator('#rows [data-price="0"]').fill('100');
 await page.getByRole('button',{name:'Terms & Discounts',exact:true}).click();
 await page.getByRole('combobox',{name:'Payment Terms'}).selectOption('30 days');
 await page.getByRole('button',{name:'View Report',exact:true}).click();
 await page.getByRole('heading',{name:'Comparison Report Preview'}).waitFor();
 assert.equal(calls.length,0);
 await page.getByRole('button',{name:'Back to Entry',exact:true}).click();
 await page.locator('#tender-send-review').click();
 await page.waitForFunction(()=>document.querySelector('#report-review-recipient').value==='reviewer');
 assert.deepEqual(calls.map(x=>x.fn),['finance_create_on_behalf']);
 await page.locator('#report-review-cancel').click();
 await page.locator('#report-review-dialog').waitFor({state:'hidden'});
 assert.equal(await page.locator('#tender-dialog').isVisible(),true);
 assert.equal(calls.some(x=>x.fn==='finance_send_created_comparison'),false);
 await page.locator('#tender-send-review').click();
 await page.waitForFunction(()=>document.querySelector('#report-review-recipient').value==='reviewer');
 await page.locator('#report-review-confirm').click();
 await page.locator('#tender-dialog').waitFor({state:'hidden'});
 const sends=calls.filter(x=>x.fn==='finance_send_created_comparison');
 assert.equal(sends.length,1);
 assert.equal(sends[0].payload.p_recipient,'reviewer');
 assert.equal(sends[0].payload.p_comparison_id,21);
 assert.equal(calls[0].payload.p_terms[0].payment_terms,'30 days');
 assert.equal(calls[0].payload.p_creator,'original-creator');
 assert.equal(sends[0].payload.p_creator,'original-creator');
 assert.deepEqual(failures,[]);
 await page.close();
 }
 console.log('PASS: Finance creates and dispatches a comparison from the ordinary creator screen with separate creator attribution');
}finally{await browser.close();}
