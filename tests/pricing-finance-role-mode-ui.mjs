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

  const actions=[];
  await page.route('https://intacxurcibujhozrxoq.supabase.co/**',async route=>{
   const fn=new URL(route.request().url()).pathname.split('/').at(-1).replace('budget_v2_pricing_','');
   const p=route.request().postDataJSON();
   if(fn==='finance_role_inbox')return route.fulfill({json:{items:p.p_stage==='purchasing'?[{...pending,role_owner_id:'reviewer',role_owner:'Regular Reviewer',role_can_act:true,
    quantity:1,unit:'EA',description:'Item',code:'ITEM1',offers:[{id:4,supplier:'Vendor',unit_price:10,line_total:10}],history:[]}]:[],next_before_item_id:null}});
   if(fn==='finance_act_as_role'){actions.push(p);return route.fulfill({json:'creator'});}
   const data={finance_role_mode_access:true,access:{permissions:{can_read:true},pricing_admin:true},comparison_history:[],
    comparison_project_context:{project:'Sample'},ui_draft:{}};
   return route.fulfill({json:data[fn]??[]});
  });
  await page.goto('https://local.test/supplier-workflow.html?stage=purchasing&role_mode=1');
  await page.getByText('Finance Manager · Each decision records your name and the role owner; assignments stay in their normal queues.',{exact:true}).waitFor();
  await page.getByRole('button',{name:'Open Comparison Report'}).click();
  await page.getByText('Role owner: Regular Reviewer. Your own signed-in name will be recorded.',{exact:true}).waitFor();
  const area=page.locator('#report-actions');
  await area.locator('select').first().selectOption('return');
  const comment=area.locator('td textarea').first();await comment.fill('Please add the required details.');
  await area.getByRole('button',{name:'Send Decisions',exact:true}).click();
  assert.equal(actions.length,0);
  await page.getByLabel('Reason for acting on behalf',{exact:true}).fill('Reviewer is away');
  await area.getByRole('button',{name:'Send Decisions',exact:true}).click();
  await area.getByText('1 of 1 decisions saved.',{exact:true}).waitFor();
  assert.equal(actions.length,1);
  assert.equal(actions[0].p_action,'return');
  assert.equal(actions[0].p_role_owner,'reviewer');
  assert.equal(actions[0].p_stage,'purchasing');
  assert.equal(actions[0].p_reason,'Reviewer is away');
  assert.deepEqual(failures,[]);
  await page.close();
 }
 console.log('PASS: direct on-behalf decision from the ordinary role stage without a preliminary claim');
}finally{await browser.close();}
