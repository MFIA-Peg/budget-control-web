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
   if(filename==='pricing-issuer-full-print.js')return route.fulfill({contentType:'application/javascript',body:
    "window.PricingIssuerFullPrint={print:async ({rpc,line})=>{window.printFixture={item:line.item_id,roleOwner:line.role_owner_id};}};"});
   const path=new URL('../'+filename,import.meta.url);
   const kinds={html:'text/html',css:'text/css',js:'application/javascript'};
   try{await route.fulfill({body:await fs.readFile(path),contentType:kinds[filename.split('.').at(-1)]||'text/plain'});}
   catch{await route.fulfill({status:404,body:''});}
  });

  const actions=[];let chosen=null;
  await page.route('https://intacxurcibujhozrxoq.supabase.co/**',async route=>{
   const fn=new URL(route.request().url()).pathname.split('/').at(-1).replace('budget_v2_pricing_','');
   const p=route.request().postDataJSON();
   if(fn==='finance_role_inbox_with_technical_alternative'){
    if(p.p_stage==='issue')return route.fulfill({json:{items:[{...pending,stage:'issue',comparison_id:2,
     role_owner_id:'issuer',role_owner:'Issuer',role_can_act:true,technical_alternatives:{},quantity:1,unit:'EA',description:'Item',code:'ITEM1',
     offers:[{id:8,supplier:'Vendor A',unit_price:8,line_total:8,alternative_key:variant,
      alternative_description:'Approved substitute',price_note:'Note for issued price'}],history:[]}],next_before_item_id:null}});
    const offer=p.p_stage==='project'?{supplier:'Supplier 1'}:{supplier:'Vendor A'};
    return route.fulfill({json:{items:['project','purchasing','finance'].includes(p.p_stage)?[{...pending,stage:p.p_stage,
     role_owner_id:'kamel',role_owner:'Kamel',role_can_act:true,technical_alternatives:{},technical_choice:['purchasing','finance'].includes(p.p_stage)&&chosen!=null,tech_price_notes:p.p_stage==='project',creator_item_comments:['Revision comment only'],quantity:1,unit:'EA',description:'Item',code:'ITEM1',
     offers:[{...(p.p_stage!=='project'?{id:4,technical_selected:chosen==='original'}:{}),...offer,unit_price:10,line_total:10,price_note:'Original price note'},
             {...offer,...(p.p_stage!=='project'?{id:5,technical_selected:chosen==='key:'+variant}:{}),unit_price:9,line_total:9,alternative_key:variant,alternative_description:'Variant A',price_note:'Exact alternative price note'},
             {...offer,...(p.p_stage!=='project'?{id:6,technical_selected:chosen==='key:'+variant,alternative_key:variant,alternative_description:'Variant A'}:{}),supplier:p.p_stage==='project'?'Supplier 2':'Vendor B',unit_price:11,line_total:11}],history:[]}]:[],next_before_item_id:null}});
   }
   if(fn==='project_confirm_choice'){actions.push(p);chosen=p.p_variant;return route.fulfill({json:'purchasing'});}
   if(fn==='finance_role_next_recipients')return route.fulfill({json:[{name:'Buyer',id:'buyer'}]});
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
  const select=area.getByLabel('Project Manager Recommendation for line 1');
  assert.equal(await select.locator('option[value="confirm"]').textContent(),'Confirm Original');
  await select.selectOption('variant:key:'+variant);
  const send=area.getByRole('button',{name:'Send Technical Decisions'});
  await send.click();
  await area.getByText('Enter the reason for acting on behalf.',{exact:true}).waitFor();
  assert.equal(actions.length,0);
  await area.getByLabel('Reason for acting on behalf',{exact:true}).fill('Kamel is absent');
  await area.getByLabel('Comment for line 1').fill('Different specification approved');
  await send.click();
  await page.locator('#review-recipient').selectOption('buyer');
  await page.locator('#review-routing-send').click();
  await area.getByText('1 of 1 decisions saved.',{exact:true}).waitFor();
  assert.deepEqual(actions,[{p_item_id:10,p_version:3,p_comment:'Different specification approved',p_recipient:'buyer',p_destination:'purchasing',p_variant:'key:'+variant,p_quantity:null,p_required_delivery_date:null,p_role_owner:'kamel',p_reason:'Kamel is absent'}]);
  await page.goto('https://local.test/supplier-workflow.html?stage=purchasing&role_mode=1');
  await page.getByRole('button',{name:'Open Comparison Report'}).click();
  await area.getByText('Alternative: Variant A',{exact:true}).waitFor();
  assert.equal(await area.locator('tbody tr').count(),1);
  assert.equal(await area.locator('.review-alternative-offers,.workflow-offer-price').count(),0);
  const choice=area.getByLabel('Purchasing Manager Recommendation for line 1');
  assert.equal(await choice.locator('option:checked').textContent(),'Vendor A');
  await choice.selectOption('6');
  assert.equal(await choice.locator('option:checked').textContent(),'Vendor B');
  await choice.selectOption('5');
  assert.equal(await area.locator('.pivot-review select option[value="5"]').count(),1);
  assert.equal(await area.locator('.pivot-review select option[value="4"]').count(),0);
  assert.equal(await area.getByLabel('Purchasing Manager Recommendation for line 1').inputValue(),'5');
  assert.equal(await page.locator('#report-content').getByText('Alternative: Variant A',{exact:false}).count()>0,true);
  await page.goto('https://local.test/supplier-workflow.html?stage=finance&role_mode=1');
  await page.getByRole('button',{name:'Open Comparison Report'}).click();
  await area.getByText('Alternative: Variant A',{exact:true}).waitFor();
  assert.equal(await area.locator('tbody tr').count(),1);
  assert.equal(await area.locator('.review-alternative-offers').count(),0);
  const financePrice=area.locator('.workflow-offer-price');
  assert.match(await financePrice.textContent(),/Net unit price: SAR\s+9\.00/);
  assert.equal(await financePrice.getByRole('button',{name:/9\.00 · Supplier price note/}).count(),1);
  const financeChoice=area.getByLabel('Finance Manager Approval for line 1');
  assert.equal(await financeChoice.locator('option:checked').textContent(),'Vendor A');
  assert.equal(await financeChoice.locator('option[value="4"]').count(),0);
  await financeChoice.selectOption('6');
  assert.equal(await financeChoice.locator('option:checked').textContent(),'Vendor B');
  assert.match(await financePrice.textContent(),/Net unit price: SAR\s+11\.00/);
  assert.equal(await financePrice.getByRole('button').count(),0);
  await financeChoice.selectOption('return');
  assert.equal(await financePrice.isVisible(),false);
  assert.equal(await page.getByRole('button',{name:'Print Full Comparison + Summary'}).count(),0);
  await page.goto('https://local.test/supplier-workflow.html?stage=issue&role_mode=1');
  await page.getByRole('button',{name:'Open Supplier Report'}).click();
  await area.getByText('Alternative: Approved substitute · 1 EA',{exact:true}).waitFor();
  assert.match(await area.locator('.workflow-approved-quote').textContent(),/Approved Supplier: Vendor A/);
  assert.match(await area.locator('.workflow-approved-quote').textContent(),/Net unit price: SAR\s+8\.00/);
  const approvedStar=area.locator('.workflow-approved-quote').getByRole('button',{name:/8\.00 · Supplier price note/});
  await approvedStar.click();
  assert.equal(await page.getByRole('tooltip').textContent(),'Note for issued price');
  await approvedStar.click();
  await page.getByRole('button',{name:'Print Full Comparison + Summary'}).click();
  assert.deepEqual(await page.evaluate(()=>window.printFixture),{item:10,roleOwner:'issuer'});
  const issueStar=page.locator('#report-content .report-pivot').getByRole('button',{name:/8\.00 · Supplier price note/});
  await issueStar.click();
  assert.equal(await page.getByRole('tooltip').textContent(),'Note for issued price');
  await issueStar.click();
  assert.equal(await page.getByRole('tooltip').filter({visible:true}).count(),0);
  assert.deepEqual(failures,[]);
  await page.close();
 }
 console.log('PASS: only the selected specification reaches Purchasing, Finance and Issuance; supplier selection and price notes stay in scope');
}finally{await browser.close();}
