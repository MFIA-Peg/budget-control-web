import assert from 'node:assert/strict';
import { chromium } from 'playwright';
import serverless from '@sparticuz/chromium';
import fs from 'node:fs/promises';
const browser=await chromium.launch({executablePath:await serverless.executablePath(),args:serverless.args,headless:true});
try{
 for(const width of [390,1440]){
  const page=await browser.newPage({viewport:{width,height:900}});
  const failures=[];page.on('pageerror',error=>failures.push(error.message));
  const variant='abcdefab-cdef-abcd-efab-cdefabcdefab';
  const pending={item_id:10,version:3,comparison_id:1,stage:'project',comparison:'CMP-1',line:1,assignee:'Kamel'};
  await page.addInitScript(()=>sessionStorage.setItem('budget-v2-session',JSON.stringify({token:'fake',expires:Date.now()+100000})));
  await page.route('https://local.test/**',async route=>{
   const filename=new URL(route.request().url()).pathname.replace(/^\//,'');
   const path=new URL('../'+filename,import.meta.url);
   const kinds={html:'text/html',css:'text/css',js:'application/javascript'};
   try{await route.fulfill({body:await fs.readFile(path),contentType:kinds[filename.split('.').at(-1)]||'text/plain'});}
   catch{await route.fulfill({status:404,body:''});}
  });

  const actions=[];let stored={};
  await page.route('https://intacxurcibujhozrxoq.supabase.co/**',async route=>{
   const fn=new URL(route.request().url()).pathname.split('/').at(-1).replace('budget_v2_pricing_','');
   const p=route.request().postDataJSON();
   if(fn==='finance_role_inbox_with_technical_alternatives'){
    if(p.p_stage==='issue')return route.fulfill({json:{items:[{...pending,stage:'issue',comparison_id:2,
     role_owner_id:'issuer',role_owner:'Issuer',role_can_act:true,technical_alternatives:{},quantity:1,unit:'EA',description:'Item',code:'ITEM1',
     offers:[{id:8,supplier:'Vendor A',unit_price:8,line_total:8,alternative_key:variant,
      alternative_description:'Approved substitute',price_note:'Note for issued price'}],history:[]}],next_before_item_id:null}});
    const offer=p.p_stage==='project'?{supplier:'Supplier 1'}:{supplier:'Vendor A'};
    return route.fulfill({json:{items:['project','purchasing'].includes(p.p_stage)?[{...pending,stage:p.p_stage,
     role_owner_id:'kamel',role_owner:'Kamel',role_can_act:true,technical_alternatives:stored,tech_price_notes:p.p_stage==='project',creator_item_comments:['Revision comment only'],quantity:1,unit:'EA',description:'Item',code:'ITEM1',
     offers:[{...(p.p_stage==='purchasing'?{id:4}:{}),...offer,unit_price:10,line_total:10,price_note:'Original price note'},
             {...offer,...(p.p_stage==='purchasing'?{id:5}:{}),unit_price:9,line_total:9,alternative_key:variant,alternative_description:'Variant A',price_note:'Exact alternative price note'},
             {...offer,supplier:p.p_stage==='project'?'Supplier 2':'Vendor B',unit_price:11,line_total:11}],history:[]}]:[],next_before_item_id:null}});
   }
   if(fn==='save_technical_alternative'){actions.push(p);stored={...stored,[p.p_variant]:p.p_decision};return route.fulfill({json:p.p_decision});}
   const data={finance_role_mode_access:true,access:{permissions:{can_read:true},pricing_admin:true},comparison_history:[],
    comparison_project_context:{project:'Sample'},ui_draft:{}};
   return route.fulfill({json:data[fn]??[]});
  });
  await page.goto('https://local.test/supplier-workflow.html?stage=project&role_mode=1');
  await page.getByRole('button',{name:'Open Technical Review'}).click();
  const area=page.locator('#report-actions');
  const content=page.locator('#report-content .report-pivot');
  const original=content.getByRole('button',{name:/10\.00 · Supplier price note/});
  const alternate=content.getByRole('button',{name:/9\.00 · Supplier price note/});
  await original.click();assert.equal(await page.getByRole('tooltip').textContent(),'Original price note');
  await alternate.click();assert.equal(await page.getByRole('tooltip').textContent(),'Exact alternative price note');
  await alternate.click();assert.equal(await page.getByRole('tooltip').filter({visible:true}).count(),0);
  assert.equal(await content.getByRole('button',{name:/11\.00 · Supplier price note/}).count(),0);
  await area.getByRole('button',{name:'Creator notes for line 1'}).click();
  assert.match(await page.getByRole('tooltip').textContent(),/Revision comment only/);
  await page.keyboard.press('Escape');
  const select=area.getByLabel('Technical decision for alternative 1 on line 1');
  await select.selectOption('rejected');
  const save=area.getByRole('button',{name:'Save Alternative Decision'});
  await save.click();
  await area.getByText('Enter the reason for acting on behalf.',{exact:true}).waitFor();
  assert.equal(actions.length,0);
  await area.getByLabel('Reason for acting on behalf',{exact:true}).fill('Kamel is absent');
  await area.getByLabel('Technical comment for alternative 1 on line 1').fill('Different material');
  await save.click();
  await area.getByText('Alternative decision saved. Original item unchanged.',{exact:true}).waitFor();
  await area.getByText('Technical: Rejected',{exact:true}).waitFor();
  assert.deepEqual(actions,[{p_item_id:10,p_version:3,p_variant:'key:'+variant,p_decision:'rejected',p_comment:'Different material',p_role_owner:'kamel',p_reason:'Kamel is absent'}]);
  assert.equal(await area.locator('.pivot-review select').inputValue(),'');
  await page.goto('https://local.test/supplier-workflow.html?stage=purchasing&role_mode=1');
  await page.getByRole('button',{name:'Open Comparison Report'}).click();
  await area.getByText('Technical: Rejected',{exact:true}).waitFor();
  assert.equal(await area.locator('.pivot-review select option[value="5"]').count(),0);
  assert.equal(await area.locator('.pivot-review select option[value="4"]').count(),1);
  await page.goto('https://local.test/supplier-workflow.html?stage=issue&role_mode=1');
  await page.getByRole('button',{name:'Open Supplier Report'}).click();
  const issueStar=area.locator('.workflow-approved-quote').getByRole('button',{name:/8\.00 · Supplier price note/});
  await issueStar.click();
  assert.equal(await page.getByRole('tooltip').textContent(),'Note for issued price');
  await issueStar.click();
  assert.equal(await page.getByRole('tooltip').filter({visible:true}).count(),0);
  assert.deepEqual(failures,[]);
  await page.close();
 }
 console.log('PASS: independent technical alternative can be saved as Finance proxy and is excluded from Purchasing when rejected');
}finally{await browser.close();}
