import assert from 'node:assert/strict';
import { chromium } from 'playwright';
import serverless from '@sparticuz/chromium';
import fs from 'node:fs/promises';

const browser=await chromium.launch({executablePath:await serverless.executablePath(),args:serverless.args,headless:true});
try{
 for(const stage of ['project','purchasing','finance']){
  const technical=stage==='project',width=stage==='finance'?1440:390;
  const page=await browser.newPage({viewport:{width,height:900}});
  const errors=[],sent=[];page.on('pageerror',error=>errors.push(error.message));
  const vendor=technical?'Supplier 1':'Original Quote Vendor';
  const other=technical?'Supplier 2':'Alternative Quote Vendor';
  const original={id:10,supplier:vendor,unit_price:80,price_note:'Original freight is included'};
  const alternativeA={id:11,supplier:other,unit_price:50,alternative_key:'variant-a',
    alternative_description:'Stainless specification',price_note:'Alternative requires sample approval'};
  const alternateASecondVendor={id:12,supplier:vendor,unit_price:55,alternative_key:'variant-a',
    alternative_description:'Stainless specification'};
  const alternativeB={id:13,supplier:vendor,unit_price:60,alternative_key:'variant-b',
    alternative_description:'Reinforced specification'};
  const history=stage==='finance'?[{stage:'purchasing',action:'accept',recommended_offer_id:11,comment:'Prefer revised specification'}]:[];
  const first={item_id:1,version:3,comparison_id:9,stage,comparison:'CMP-ALT',line:1,code:'100',
    description:'Original specification',quantity:2,unit:'EA',can_act:true,
    creator_item_comments:technical?['Confirm dimensions before ordering.']:[],offers:[original,alternativeA,alternateASecondVendor,alternativeB],history};
  const second={...first,item_id:2,line:2,code:'200',description:'Item without notes',creator_item_comments:[],offers:[],history:[]};
  await page.addInitScript(()=>sessionStorage.setItem('budget-v2-session',JSON.stringify({token:'fake',expires:Date.now()+100000})));
  await page.route('https://local.test/**',async route=>{
   const filename=new URL(route.request().url()).pathname.replace(/^\//,'');
   const kinds={html:'text/html',css:'text/css',js:'application/javascript'};
   try{
    await route.fulfill({body:await fs.readFile(new URL('../'+filename,import.meta.url)),contentType:kinds[filename.split('.').at(-1)]||'text/plain'});
   }catch{await route.fulfill({status:404,body:''});}
  });
  await page.route('https://intacxurcibujhozrxoq.supabase.co/**',async route=>{
   const fn=new URL(route.request().url()).pathname.split('/').at(-1).replace('budget_v2_pricing_','');
   if(fn==='line_inbox_with_technical_alternatives')return route.fulfill({status:404,json:{code:'PGRST202',message:'Legacy fixture'}});
   if(fn==='line_advance_for_review'){
    const payload=route.request().postDataJSON();
    assert.equal(payload.p_item_id,1);
    assert.equal(payload.p_offer_id,'11');
    assert.equal(payload.p_comment,'Specifications are better for this application.');
    sent.push(payload);
    await route.fulfill({json:stage==='finance'?'issue':'finance'});
    return;
   }
   const data={
    access:{permissions:{can_read:false},pricing_admin:false,workflow_supervisor:false},
    line_inbox_stages:[stage],line_inbox_with_delivery:[first,second],preliminary_report:[],
    workflow_takeover_queue:[],active_takeovers:[],creator_cover_queue:[],preliminary_cover_queue:[],
    comparison_project_context:{project:'Example Project'},
    line_review_recipients:[{id:'recipient',name:'Next Reviewer'}],
    comparison_history:[],comparison_activity:{events:[]}
   };
   if(fn==='project_manager_report'){await route.fulfill({status:403,json:{message:'Use scoped technical rows'}});return;}
   await route.fulfill({json:data[fn]??{}});
  });
  await page.goto('https://local.test/supplier-workflow.html?stage='+stage);
  await page.getByRole('button',{name:technical?'Open Technical Review':'Open Comparison Report',exact:true}).click();
  const grid=page.locator('.workflow-decision-grid');
  const purchasing=stage==='purchasing'||stage==='finance';
  if(!purchasing)await grid.getByText('Stainless specification',{exact:true}).waitFor();
  const rows=grid.locator('tbody > tr');
  assert.equal(await rows.count(),purchasing?2:4);
  assert.match(await rows.nth(0).textContent(),/Original specification/);
  if(!purchasing){
   assert.match(await rows.nth(1).textContent(),/Alternative 1.*Stainless specification/);
   assert.match(await rows.nth(2).textContent(),/Alternative 2.*Reinforced specification/);
   assert.equal(await rows.nth(1).locator('select,input,textarea').count(),0);
   assert.equal(await rows.nth(2).locator('select,input,textarea').count(),0);
  }else{
   assert.equal(await grid.locator('.review-alternative-row').count(),0);
   assert.equal(await grid.locator('.workflow-offer-price').count(),stage==='finance'?2:0);
  }
  assert.match(await rows.last().textContent(),/Item without notes/);
  assert.equal(await rows.nth(0).locator('select').count(),1);
  assert.equal(await rows.last().locator('.review-note-marker').count(),0);

  const note=rows.nth(0).getByRole('button',{name:'Creator notes for line 1'});
  if(technical){
   assert.match(await note.textContent(),/Notes/);
   await note.hover();
   assert.equal(await page.getByRole('tooltip').filter({visible:true}).count(),0);
   await note.click();
   await page.getByRole('tooltip').filter({visible:true}).waitFor();
   assert.match(await page.getByRole('tooltip').textContent(),/Confirm dimensions/);
   await page.keyboard.press('Escape');
   assert.equal(await page.getByRole('tooltip').filter({visible:true}).count(),0);
   assert.equal(await page.locator('#comparison-dialog').isVisible(),true);
   await note.click();
   await grid.getByText('Stainless specification',{exact:true}).click();
   assert.equal(await page.getByRole('tooltip').filter({visible:true}).count(),0);
  }else{
   assert.equal(await note.count(),0);
   const report=page.locator('#report-content .report-pivot');
   const originalStar=report.getByRole('button',{name:/80\.00 · Supplier price note/});
   const alternativeStar=report.getByRole('button',{name:/50\.00 · Supplier price note/});
   await originalStar.hover();
   assert.equal(await page.getByRole('tooltip').filter({visible:true}).count(),0);
   assert.equal(await originalStar.textContent(),'★');
   await originalStar.click();
   assert.equal(await page.getByRole('tooltip').textContent(),'Original freight is included');
   await originalStar.click();
   assert.equal(await page.getByRole('tooltip').filter({visible:true}).count(),0);
   await alternativeStar.click();
   assert.equal(await page.getByRole('tooltip').textContent(),'Alternative requires sample approval');
   await report.getByText('Reinforced specification',{exact:true}).click();
   assert.equal(await page.getByRole('tooltip').filter({visible:true}).count(),0);
   assert.equal(await report.getByRole('button',{name:/55\.00 · Supplier price note|60\.00 · Supplier price note/}).count(),0);
  }
  if(technical){
   assert.doesNotMatch(await rows.nth(1).textContent(),/Supplier 1|Supplier 2|Alternative requires sample approval/);
   assert.equal(await rows.nth(1).locator('.review-note-marker').count(),0);
   assert.equal(await rows.nth(0).locator('select option[value="11"]').count(),0);
   assert.equal(await rows.nth(0).locator('select option[value="confirm"]').count(),1);
  }else{
   if(!purchasing){
    assert.equal(await rows.nth(1).locator('.review-note-marker').count(),0);
    assert.equal(await rows.nth(2).locator('.review-note-marker').count(),0);
   }
   const choice=rows.nth(0).locator('select');
   assert.equal(await choice.inputValue(),'10','The original quote is still suggested even when an alternative is cheaper');
   assert.equal(await choice.locator('optgroup[label="Alternative 1"] option').count(),2);
   assert.equal(await choice.locator('optgroup[label="Alternative 2"] option').count(),1);
   if(stage==='finance')assert.match(await rows.nth(0).locator('.review-purchasing-col').textContent(),/Alternative: Stainless specification.*Prefer revised specification/);
   await choice.selectOption('11');
   await rows.nth(0).getByRole('textbox',{name:'Comment for line 1'}).fill('Specifications are better for this application.');
   await page.getByRole('button',{name:stage==='finance'?'Send Financial Decisions':'Send Decisions',exact:true}).click();
   await page.locator('#review-recipient').selectOption('recipient');
   await page.locator('#review-routing-send').click();
   await page.waitForFunction(()=>!document.querySelector('#review-routing').open);
   assert.equal(sent.length,1);
  }
  assert.deepEqual(errors,[]);
  await page.close();
 }
 console.log('PASS: Purchasing and Finance decision rows stay compact; Project stays blind; Purchasing and Finance can choose exact eligible offers; price stars remain in the report.');
}finally{await browser.close();}
