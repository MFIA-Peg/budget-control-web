import assert from 'node:assert/strict';
import { chromium } from 'playwright';
import serverless from '@sparticuz/chromium';
import fs from 'node:fs/promises';
const browser=await chromium.launch({executablePath:await serverless.executablePath(),args:serverless.args,headless:true});
try{
 for(const width of [390,1440]){
  const page=await browser.newPage({viewport:{width,height:900}});
  const failures=[];page.on('pageerror',error=>failures.push(error.message));
  const pending={item_id:10,version:3,comparison_id:1,stage:'purchasing',comparison:'CMP-1',line:1,assignee:'Regular Reviewer'};
  const draft={kind:'draft_dispatch',comparison_id:2,comparison:'CMP-2',stage:'creator',assignee:'Regular Creator',updated_at:'2026-12-09T12:00:00Z'};
  let claimed=false,version=3,sent=false;
  await page.addInitScript(()=>sessionStorage.setItem('budget-v2-session',JSON.stringify({token:'fake',expires:Date.now()+100000})));
  await page.route('https://local.test/**',async route=>{
   const filename=new URL(route.request().url()).pathname.replace(/^\//,'');
   const path=new URL('../'+filename,import.meta.url);
   const kinds={html:'text/html',css:'text/css',js:'application/javascript'};
   try{await route.fulfill({body:await fs.readFile(path),contentType:kinds[filename.split('.').at(-1)]||'text/plain'});}
   catch{await route.fulfill({status:404,body:''});}
  });
  await page.route('https://intacxurcibujhozrxoq.supabase.co/**',async route=>{
   const fn=new URL(route.request().url()).pathname.split('/').at(-1).replace('budget_v2_pricing_','');
   const response={
    access:{permissions:{can_read:true},pricing_admin:true,workflow_supervisor:true},
    line_inbox_stages:['purchasing'],
    line_inbox_with_delivery:claimed?[{...pending,version,can_act:true,offers:[],history:[],quantity:1,unit:'EA',description:'Item'}]:[],
    preliminary_report:[],
    creator_cover_queue:[],preliminary_cover_queue:[],saved_draft_cover_queue:sent?[]:[draft],
    draft_cover_dispatch_options:[{stage:'purchasing',id:'buyer',name:'Purchasing Reviewer'}],
    comparison_project_context:{project:'Sample'},
    workflow_takeover_queue:claimed?[]:[{...pending,version}],
    active_takeovers:claimed?[{...pending,version}]:[],
   };
   if(fn==='take_over_line'||fn==='restore_taken_line'){
    const payload=route.request().postDataJSON();
    if(fn==='take_over_line') assert.equal(payload.p_reason,'Cover leave');
    else assert.equal(payload.p_reason,'Reviewer is back');
    assert.equal(payload.p_item_id,10);
    assert.equal(payload.p_version,version);
    claimed=fn==='take_over_line';version++;
    return route.fulfill({json:{item_id:10,version,stage:'purchasing'}});
   }
   if(fn==='send_draft_on_behalf'){
    assert.deepEqual(route.request().postDataJSON(),{p_comparison_id:2,p_updated_at:draft.updated_at,
     p_destination:'purchasing',p_recipient:'buyer',p_reason:'Creator out today'});
    sent=true;
    return route.fulfill({json:{comparison_id:2,stage:'purchasing'}});
   }
   await route.fulfill({json:response[fn]??{}});
  });
  await page.goto('https://local.test/supplier-workflow.html?stage=purchasing');
  const summary=page.locator('.workflow-takeover-queue summary');
  await summary.click();await page.getByRole('button',{name:'Act on Behalf',exact:true}).click();
  await page.getByRole('button',{name:'Take Over Step'}).click();
  assert.equal(claimed,false);
  await page.getByLabel('Reason for taking over').fill('Cover leave');
  await page.getByRole('button',{name:'Take Over Step'}).click();
  await page.getByText('Step transferred to your queue. Open the comparison to complete it.').waitFor();
  assert.equal(claimed,true);
  await summary.click();await page.getByRole('button',{name:'Restore Assignment',exact:true}).click();
  await page.getByLabel('Reason for restoring').fill('Reviewer is back');
  await page.locator('#takeover-accept').click();
  await page.getByText('Original assignment restored.').waitFor();
  assert.equal(claimed,false);
  await summary.click();await page.getByRole('button',{name:'Send Saved Draft'}).click();
  await page.getByLabel('Assigned Reviewer').selectOption('buyer');
  await page.getByLabel('Reason for taking over').fill('Creator out today');
  await page.getByRole('button',{name:'Send for Review'}).click();
  await page.getByText('Saved draft sent for review on behalf of its creator.').waitFor();
  assert.equal(sent,true);
  assert.deepEqual(failures,[]);
  await page.close();
 }
 console.log('PASS: browser shows takeover, restore and saved-draft send flows at 390px and 1440px; reason required and correct versions sent.');
}finally{await browser.close();}
