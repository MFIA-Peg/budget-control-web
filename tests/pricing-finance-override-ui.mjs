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
  let claimed=false,version=3;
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
    creator_cover_queue:[],preliminary_cover_queue:[],
    comparison_project_context:{project:'Sample'},
    workflow_takeover_queue:claimed?[]:[{...pending,version}],
    finance_takeover_queue:{authorized:true,items:claimed?[]:[{...pending,version,kind:'finance_override',requires_override:true}]},
    finance_override_movement_log:{events:[{comparison:'CMP-1',line:1,from_stage:'project',to_stage:'purchasing',actor:'Actual Finance Manager',finance_override:true,prior_assignee:'Original Project Manager',action:'accept',recorded_at:'2026-12-09T17:00:00Z',override_reason:'Cover leave'}],lines:[{comparison:'CMP-1',line:1,stage:'purchasing',assignee:'Regular Reviewer',title:'Sample'}],next_before_event_id:null,next_before_item_id:null},
    active_takeovers:[],
    finance_active_overrides:claimed?[{...pending,version,kind:'finance_override',mine:true}]:[],
   };
   if(fn==='finance_take_over_line'){
    const payload=route.request().postDataJSON();
    if(!payload.p_restore) assert.equal(payload.p_reason,'Cover leave');
    else assert.equal(payload.p_reason,'Reviewer is back');
    assert.equal(payload.p_item_id,10);
    assert.equal(payload.p_version,version);
    claimed=!payload.p_restore;version++;
    return route.fulfill({json:{item_id:10,version,stage:'purchasing'}});
   }
   await route.fulfill({json:response[fn]??{}});
  });
  await page.goto('https://local.test/supplier-workflow.html?stage=purchasing');
  await page.getByText('All Pricing Workflow Movements',{exact:true}).click();
  await page.getByRole('cell',{name:'Actual Finance Manager',exact:true}).waitFor();
  await page.getByText('Acted on behalf of Original Project Manager · Cover leave',{exact:true}).waitFor();
  const summary=page.locator('.workflow-takeover-queue summary').filter({hasText:'Act on Behalf'});
  await summary.click();await page.getByRole('button',{name:'Act on Behalf (Finance Manager)',exact:true}).click();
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
  assert.deepEqual(failures,[]);
  await page.close();
 }
 console.log('PASS: Finance-only takeover action is distinct, actual actor and original owner visible, and desktop/mobile require an audited reason.');
}finally{await browser.close();}
