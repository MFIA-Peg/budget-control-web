import assert from 'node:assert/strict';
import { chromium } from 'playwright';
import serverless from '@sparticuz/chromium';
import fs from 'node:fs/promises';
const browser=await chromium.launch({executablePath:await serverless.executablePath(),args:serverless.args,headless:true});
try{
 for(const width of [390,1440]){
  const page=await browser.newPage({viewport:{width,height:900}});
  const failures=[];page.on('pageerror',error=>failures.push(error.message));
  const pending={item_id:10,version:3,comparison_id:1,stage:'project',comparison:'CMP-1',line:1,assignee:'Kamel',quantity:1,unit:'EA',description:'Item',code:'ITEM1',offers:[{id:4,unit_price:10,line_total:10}],history:[],can_act:false};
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
   if(fn==='line_inbox_with_technical_alternatives')return route.fulfill({status:404,json:{code:'PGRST202',message:'Legacy fixture'}});
   if(fn==='line_inbox_stages')return route.fulfill({json:['project']});
   if(fn==='line_inbox_with_delivery')return route.fulfill({json:[pending]});
   if(fn==='finance_role_inbox')return route.fulfill({json:{items:p.p_stage==='project'?[{...pending,role_owner_id:'reviewer',role_owner:'Kamel',role_can_act:true,
    quantity:1,unit:'EA',description:'Item',code:'ITEM1',offers:[{id:4,supplier:'Offer A',unit_price:10,line_total:10}],history:[]}]:[],next_before_item_id:null}});
   if(fn==='finance_act_as_role'){actions.push(p);return route.fulfill({json:'creator'});}
   const data={finance_role_mode_access:true,access:{permissions:{can_read:true},pricing_admin:true},comparison_history:[],
    comparison_project_context:{project:'Sample'},ui_draft:{}};
   return route.fulfill({json:data[fn]??[]});
  });
  await page.goto('https://local.test/supplier-workflow.html?stage=project');
  await page.getByRole('button',{name:'Open Comparison Report'}).click();
  await page.getByText('Assigned to another reviewer',{exact:true}).waitFor();
  await page.getByRole('dialog').getByRole('button',{name:'Work on Behalf',exact:true}).click();
  await page.waitForURL(/role_mode=1&comparison=1/);
  await page.getByRole('button',{name:'Return to My Workflow',exact:true}).waitFor();
  await page.getByLabel('Revised quantity for line 1').waitFor();
  assert.equal(actions.length,0);
  assert.deepEqual(failures,[]);
  await page.close();
 }
 console.log('PASS: finance can open the same assigned technical comparison directly in role mode');
}finally{await browser.close();}
