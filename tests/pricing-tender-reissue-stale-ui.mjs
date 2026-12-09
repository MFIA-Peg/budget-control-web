import assert from 'node:assert/strict';
import {chromium} from 'playwright';
import serverless from '@sparticuz/chromium';
import fs from 'node:fs/promises';
const browser=await chromium.launch({executablePath:await serverless.executablePath(),args:serverless.args,headless:true});
try{
 const page=await browser.newPage({viewport:{width:1200,height:430}});
 const failures=[];page.on('pageerror',error=>failures.push(error.message));
 await page.addInitScript(()=>sessionStorage.setItem('budget-v2-session',JSON.stringify({token:'fake',expires:Date.now()+100000})));
 await page.route('https://local.test/**',async route=>{
  const f=new URL(route.request().url()).pathname.replace(/^\//,'');
  try{await route.fulfill({body:await fs.readFile(new URL('../'+f,import.meta.url)),
   contentType:{html:'text/html',css:'text/css',js:'application/javascript'}[f.split('.').at(-1)]});}
  catch{await route.fulfill({status:404,body:''});}
 });
 await page.route('https://cdn.jsdelivr.net/**',route=>route.fulfill({body:'',contentType:'application/javascript'}));
 const item={item_id:100,line:3,included:true,code:'ABC',description:'Test fitting',quantity:'25',unit:'PCS',offers:[{supplier:'Example',gross:100,discount:0}],position_version:2};
 const record={id:10,number:1,version:2,status:'draft',comparison:'CMP-1',stage:'project',can_edit:true,
  supplier_terms:[{supplier:'Example',payment_terms:'30 days',supply_terms:'Immediate delivery',delivery_notes:'Original',quote_discount_sar:0,quote_discount_mode:'full_quote_only'}],rows:[item],original_rows:[item],recipients:[{id:'project-reviewer',name:'Assigned Project Manager'}],revisions:[]};
 const calls=[];
 let resolveRoute;let routeWait=new Promise(resolve=>{resolveRoute=resolve;});
 await page.route('https://intacxurcibujhozrxoq.supabase.co/**',async route=>{
  const fn=new URL(route.request().url()).pathname.split('/').at(-1).replace('budget_v2_pricing_','');
  const payload=route.request().method()==='POST'?route.request().postDataJSON():null;
  if(fn==='numbered_revision_with_terms'){
   calls.push(payload);
   if(payload.p_action==='read'&&routeWait)await routeWait;
   return route.fulfill({json:payload.p_action==='reissue'?{...record,version:3,status:'reissued'}:payload.p_action==='read'?{...record,version:9}:record});
  }
  const out={
   access:{can_enter:true,permissions:{can_read:true,can_add:true,can_edit:true,can_submit:true}},
   master_data:{customers:[{id:3,name:'Customer'}],projects:[{id:5,name:'Project'}],departments:[{id:4,name:'Dept'}],orders:[{id:7,order_number:'CPR-7',department_id:4,customer_id:3,project_id:5}]},
   categories:[],tender_catalog:{items:[{item_code:'ABC',description:'Test fitting'}],suppliers:['Example']},line_inbox_stages:['creator'],
   workspace_list:[],get_report:{project_name:'Project',order_number:'CPR-7',title:'Test pricing',comparison_date:'2026-12-09'},
   report_details:{order_id:7,department_id:4,suppliers:[{name:'Example'}]},
   get_editable:{comparison_no:'CMP-1'}
  };
  return route.fulfill({json:out[fn]??[]});
 });
 await page.goto('https://local.test/supplier-pricing.html?revise=1');
 await page.getByRole('button',{name:'Reissue for Review'}).waitFor({timeout:5000}).catch(async e=>{console.error(await page.locator('#message').textContent().catch(()=>null),failures);throw e;});
 await page.getByRole('button',{name:'Terms & Discounts',exact:true}).click();
 await page.getByRole('combobox',{name:'Payment Terms'}).selectOption('60 days');
 await page.getByRole('combobox',{name:'Delivery Terms'}).selectOption('Within 7 days');
 await page.getByRole('textbox',{name:'Delivery Notes'}).fill('Revised terms apply to returned lines only');
 await page.getByRole('spinbutton',{name:'Additional quote discount (SAR)'}).fill('20.00');
 await page.getByRole('switch',{name:'Full quote only'}).uncheck();
 await page.getByRole('button',{name:'View Report',exact:true}).click();
 await page.getByRole('heading',{name:'Comparison Report Preview'}).waitFor();
 await page.getByText('Revised terms apply to returned lines only',{exact:true}).waitFor();
 assert.equal(calls.some(x=>x.p_action==='save'||x.p_action==='reissue'),false);
 await page.getByRole('button',{name:'Back to Entry',exact:true}).click();
 await page.getByRole('button',{name:'Reissue for Review'}).click();
 await page.getByText('Loading the original review route…',{exact:true}).waitFor({timeout:5000});
 assert.equal(await page.locator('#tender-reissue-send').isDisabled(),true);
 resolveRoute();routeWait=null;
 await page.getByText('This revision changed in another window. Go back and reopen it before reissuing.',{exact:true}).waitFor();
 assert.equal(await page.locator('#tender-reissue-send').isDisabled(),true);
 assert.equal(calls.filter(x=>x.p_action==='reissue').length,0);
 await page.locator('#tender-reissue-cancel').click();
 await page.getByRole('button',{name:'Reissue for Review'}).waitFor();
 assert.deepEqual(failures,[]);
 console.log('PASS: stale draft error visible within the editor; cancel restores entry with no send');
}finally{await browser.close();}
