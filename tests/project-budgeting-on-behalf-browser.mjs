import { chromium } from 'playwright';
import chromiumBinary from '@sparticuz/chromium';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
const html=await readFile(new URL('../project-budgeting.html',import.meta.url),'utf8');
const browser=await chromium.launch({executablePath:await chromiumBinary.executablePath(),args:chromiumBinary.args,headless:true});
const dpt='Operations', id='20000000-0000-0000-0000-000000000001';
const errors=[];
try {
 for(const persona of ['finance','admin','ordinary']){
  const page=await browser.newPage({viewport:{width:persona==='admin'?390:1440,height:900}});
  const regular=persona==='ordinary', requests=[];
  let current={id,ref:'EST-ABCDEF1234',customer:'Example client',project:'Fixture',department:dpt,
   type:'Technical Services',orderStatus:'Preliminary — awaiting purchase order',po:'',workflow:'draft',
   version:1,mayEdit:true,mayReview:!regular,mayApprove:!regular,mayReopen:!regular,mayArchive:persona==='admin',
   data:{plan:{materials:[{mode:'Monthly',department:dpt,class:'Variable OPEX',date:'2026-12',amount:'120'}]},actual:{}},rates:{plan:{},actual:{}}};
  await page.addInitScript(()=>sessionStorage.setItem('budget-v2-session',JSON.stringify({token:'fixture',refresh:'fixture',expires:Date.now()+600000})));
  page.on('pageerror',e=>errors.push(e.message));
  const headers={'access-control-allow-origin':'*','access-control-allow-headers':'authorization,content-type,apikey','access-control-allow-methods':'POST,OPTIONS'};
  await page.route('https://budget.example/**',async route=>{
   if(route.request().url().endsWith('project-budgeting.html')) await route.fulfill({contentType:'text/html',body:html});
   else { const f=new URL(route.request().url()).pathname.split('/').at(-1);
    if(['project-budgeting-rental.js','project-budgeting-rental-ui.js'].includes(f))await route.fulfill({contentType:'application/javascript',body:await readFile(new URL('../'+f,import.meta.url),'utf8')});
    else await route.fulfill({status:200,body:''});
   }
  });
  await page.route('https://intacxurcibujhozrxoq.supabase.co/**',async route=>{
   if(route.request().method()==='OPTIONS')return route.fulfill({status:204,headers});
   const key=route.request().url().split('/').at(-1), params=route.request().postDataJSON();
   const json=(
    key==='project_budget_catalog'?{access:{finance_admin:persona==='finance',system_admin:persona==='admin',can_view:true,can_input:true},departments:[{name:dpt}],orders:[]}:
    key==='project_budget_list'?{records:[current]}:
    key==='project_budget_act_on_behalf'?(requests.push(params), current={...current,workflow:'submitted',version:2}):
    key==='project_budget_on_behalf_history'?[{version:2,action:'submit',actor_name:'Example manager',at:'2026-12-09T15:00:00Z',prior_stage:'draft',original_role:'budget_data_entry',owner_name:'Example author',reason:'Example coverage reason'}]:{}
   );
   return route.fulfill({status:200,headers,json});
  });
  await page.goto('https://budget.example/project-budgeting.html');
  await page.getByRole('button',{name:'New Budget',exact:true}).click();
  await page.getByRole('heading',{name:'Budget Register',exact:true}).waitFor();
  const override=page.getByRole('button',{name:'Act on Behalf',exact:true});
  const history=page.getByRole('button',{name:'Act on Behalf History',exact:true});
  assert.equal(await override.count(),regular?0:1);
  assert.equal(await history.count(),regular?0:1);
  if(regular)continue;
  await override.click();
  const dialog=page.getByRole('dialog',{name:'Act on Behalf',exact:true});
  assert.match(await dialog.textContent(),/EST-ABCDEF1234 · Draft/);
  await dialog.getByRole('textbox',{name:'Reason'}).fill('   ');
  await dialog.getByRole('button',{name:'Confirm'}).click();
  await dialog.getByText('Enter a reason to continue.',{exact:true}).waitFor();
  assert.equal(requests.length,0);
  await page.keyboard.press('Escape');
  assert.equal(await dialog.isVisible(),false);
  assert.equal(requests.length,0);
  await override.click();
  await dialog.getByRole('textbox',{name:'Reason'}).fill('Example coverage reason');
  await dialog.getByRole('button',{name:'Confirm'}).click();
  await page.getByRole('status').filter({hasText:'Action recorded on behalf'}).waitFor();
  assert.deepEqual(requests,[{p_id:id,p_version:1,p_action:'submit',p_reason:'Example coverage reason',p_payload:null}]);
  await history.click();
  const audit=page.getByRole('dialog',{name:'Act on Behalf History',exact:true});
  await audit.getByText('Example author',{exact:true}).waitFor();
  await audit.getByText('Example coverage reason',{exact:true}).waitFor();
  assert.ok(await audit.evaluate(el=>el.getBoundingClientRect().right<=innerWidth));
  await audit.getByRole('button',{name:'Close',exact:true}).click();
  assert.equal(await audit.isVisible(),false);
  await page.close();
 }
 assert.deepEqual(errors,[]);
 console.log('PASS Project Budgeting desktop/mobile and normal role: reason, cancellation, versioned submit, history');
} finally { await browser.close(); }
