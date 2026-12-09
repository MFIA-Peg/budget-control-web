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
   contentType:{html:'text/html',css:'text/css',js:'application/javascript',png:'image/png'}[f.split('.').at(-1)]});}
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
   supplier_search_items:['CPVC coupling'],workspace_list:[],get_report:{project_name:'Project',order_number:'CPR-7',title:'Test pricing',comparison_date:'2026-12-09'},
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
 await page.locator('#title').evaluate(input=>input.value='Private project name NEVER_SEND');
 await page.locator('#tender-catalog-item').selectOption('ABC');
 await page.locator('#tender-add-catalog').click();
 await page.locator('#head select').first().selectOption('Example');
 await page.locator('#rows [data-price="0"]').fill('92345.67');
 const requests=[];
 await page.context().route('https://www.google.com/search?*',route=>{
  requests.push({url:new URL(route.request().url()),referrer:route.request().headers().referer});
  return route.fulfill({body:'Test public supplier results',contentType:'text/plain'});
 });
 await page.locator('#tender-dialog .entry-actions').getByRole('button',{name:'AI Supplier Search',exact:true}).click();
 const search=page.getByRole('dialog',{name:'AI Supplier Search'});
 assert.equal(await search.getByLabel('Public item name').inputValue(),'');
 await search.getByRole('button',{name:'Open AI Search Results'}).click();
 assert.equal(requests.length,0,'City or region is mandatory');
 await search.getByLabel('Public item name').fill('CPVC');
 await search.locator('#pricing-search-item-suggestions option').waitFor({state:'attached'});
 assert.equal(await search.locator('#pricing-search-item-suggestions option').first().getAttribute('value'),'CPVC coupling');
 await search.getByLabel('Public item name').fill('CPVC coupling');
 await search.getByLabel('City or region').fill('الدمام، السعودية');
 const [results]=await Promise.all([
  page.context().waitForEvent('page'),
  search.getByRole('button',{name:'Open AI Search Results'}).click()
 ]);
 await results.getByText('Test public supplier results').waitFor();
 assert.equal(requests.length,1);
 assert.deepEqual([...requests[0].url.searchParams.keys()],['udm','q']);
 assert.equal(requests[0].url.searchParams.get('udm'),'50');
 assert.equal(requests[0].url.searchParams.get('q'),'Find possible suppliers or distributors for this item: CPVC coupling. Geographic area: الدمام، السعودية. Include source links for each suggested business. Do not assume stock or pricing.');
 assert.equal(requests[0].referrer,undefined,'The portal URL must not be sent to the search provider');
 assert.equal(calls.length,0,'Search must not save or send a comparison');
 assert.equal(await page.locator('#rows [data-price="0"]').inputValue(),'92345.67');
 assert.equal(await page.locator('#rows [data-field=description]').inputValue(),'Test fitting');
 await results.close();
 await page.locator('#tender-dialog .entry-actions').getByRole('button',{name:'AI Supplier Search',exact:true}).click();
 assert.equal(await search.getByLabel('City or region').inputValue(),'الدمام، السعودية');
 await search.getByRole('button',{name:'Cancel'}).click();
 assert.equal(requests.length,1);
 assert.deepEqual(failures,[]);
 for(const path of ['supplier-workflow.html?stage=project','supplier-workflow.html?stage=purchasing','supplier-workflow.html?stage=finance','supplier-workflow.html?stage=issue','supplier-pricing-history.html']){
  await page.goto('https://local.test/'+path);
  const headerButton=page.locator('body > header').getByRole('button',{name:'AI Supplier Search',exact:true});
  await headerButton.waitFor();
  assert.equal(await headerButton.evaluate(e=>e.getBoundingClientRect().right<=window.innerWidth),true,path);
 }
 await page.close();
 }
 console.log('PASS: creator opens geographically scoped public supplier search with no comparison data, referrals or writes on desktop and mobile');
}finally{await browser.close();}
