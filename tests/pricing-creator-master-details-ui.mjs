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
   categories:[],tender_catalog:{items:[{item_code:'ABC',description:'Test fitting'}],suppliers:['Example'],item_groups:[{id:1,name:'Main',parent_group_id:null},{id:2,name:'Sub',parent_group_id:1}]},line_inbox_stages:['creator'],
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
 await page.locator('#add-item').click();
 const row=page.locator('#rows tr[data-id]').first();
 await row.getByLabel('Required specifications').fill('New special fitting');
 await row.getByRole('button',{name:'Add Item to Shared Data',exact:true}).click();
 const item=page.getByRole('dialog',{name:'Add Item to Shared Data'});
 assert.equal(await item.getByLabel('Item name').inputValue(),'New special fitting');
 await item.getByLabel('Item code').fill('NEW-1');
 await item.getByLabel('Unit').fill('BOX');
 await item.getByLabel('Main group').selectOption('1');
 await item.getByLabel('Sub-group').selectOption('2');
 await item.getByRole('button',{name:'Use Item in Comparison'}).click();
 await item.waitFor({state:'hidden'});
 assert.equal(await row.locator('[data-field=item_code]').inputValue(),'NEW-1');
 await page.locator('#head').getByRole('button',{name:/Supplier 1:/}).click();
 await page.getByRole('searchbox',{name:'Search Supplier 1'}).fill('New Tool Co');
 await page.getByRole('option',{name:'Add “New Tool Co” to Shared Suppliers',exact:true}).click();
 const supplier=page.getByRole('dialog',{name:'Add Supplier to Shared Data'});
 assert.equal(await supplier.getByLabel('Supplier name').inputValue(),'New Tool Co');
 await supplier.getByLabel('Supplier name').fill('Example');
 await supplier.getByRole('button',{name:'Use Supplier in Comparison'}).click();
 await supplier.getByRole('alert').getByText('This supplier is already registered. Select it from the supplier list.').waitFor();
 await supplier.getByLabel('Supplier name').fill('New Tool Co');
 await supplier.getByLabel('Phone').fill('555 123 456');
 await supplier.getByLabel('Email').fill('sales@example.test');
 await supplier.getByRole('button',{name:'Use Supplier in Comparison'}).click();
 await supplier.waitFor({state:'hidden'});
 await page.locator('#head').getByRole('button',{name:/Supplier 1: New Tool Co/}).waitFor();
 assert.equal(calls.length,0,'The details form must not write before the comparison is saved');
 await row.locator('[data-price="0"]').fill('129.50');
 await page.getByRole('button',{name:'Save & Close',exact:true}).click();
 await page.locator('#tender-dialog').waitFor({state:'hidden'});
 const written=calls.find(x=>x.fn==='save_tender').payload.p_payload;
 assert.equal(written.items[0].description,'New special fitting');
 assert.equal(written.items[0].unit,'BOX');
 assert.equal(written.items[0].confirm_master_new,true);
 assert.deepEqual(written.items[0].master_details,{main_group_id:'1',sub_group_id:'2'});
 assert.equal(written.items[0].offers[0].gross_unit_price_sar,'129.50');
 assert.equal(written.suppliers[0].name,'New Tool Co');
 assert.equal(written.suppliers[0].confirm_master_new,true);
 assert.deepEqual(written.suppliers[0].master_details,{phone:'555 123 456',email:'sales@example.test'});
 assert.deepEqual(failures,[]);
 await page.close();
 }
 console.log('PASS: item and supplier prompts preserve entered information, reject duplicates and save master details together with the comparison on mobile and desktop');
}finally{await browser.close();}
