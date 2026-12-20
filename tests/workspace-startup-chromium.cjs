const assert=require('node:assert/strict'),fs=require('node:fs/promises'),path=require('node:path');
const {chromium}=require('playwright');const serverless=require('@sparticuz/chromium');
const root=path.resolve(__dirname,'..');
const origin='https://mock-budget.test';
(async()=>{
 const browser=await chromium.launch({executablePath:await serverless.executablePath(),args:serverless.args.filter(x=>x!=='--single-process'),headless:true});
 try{
  for(const mode of ['finance-workflow','creator-pricing','budget']){
   const ctx=await browser.newContext();await ctx.addInitScript(()=>sessionStorage.setItem('budget-v2-session',JSON.stringify({token:'synthetic-fixture-token',refresh:'synthetic-fixture-refresh',expires:Date.now()+120000})));
   const page=await ctx.newPage();const calls=[],errors=[];
   page.on('pageerror',e=>errors.push(e.message));page.on('console',m=>{if(m.type()==='error'&&m.text().includes('Refused to execute inline script'))errors.push(m.text());});
   await page.route('**/*',async route=>{
    const u=new URL(route.request().url());
    if(u.origin===origin){
     const file=path.resolve(root,'.'+u.pathname);
     if(!file.startsWith(root+path.sep))return route.abort();
     try{return route.fulfill({body:await fs.readFile(file),contentType:({'.html':'text/html','.js':'application/javascript','.css':'text/css','.png':'image/png','.svg':'image/svg+xml'})[path.extname(file)]||'application/octet-stream'});}
     catch{return route.fulfill({status:404,body:''});}
    }
    if(u.hostname==='intacxurcibujhozrxoq.supabase.co'){
     if(route.request().method()==='OPTIONS')return route.fulfill({status:200,headers:{'access-control-allow-origin':'*','access-control-allow-methods':'GET,POST,OPTIONS','access-control-allow-headers':'*'}});
     const name=u.pathname.split('/').at(-1);calls.push(name);
     const creator=mode==='creator-pricing';
     const access={can_enter:true,scoped_assignment:true,scoped_finance:!creator,scoped_review:creator,scoped_technical:creator,scoped_issue:creator,permissions:{can_enter:creator,can_add:creator,can_edit:creator,can_submit:creator,can_read:false,can_review:creator,can_approve:!creator,can_issue:creator}};
     const model={
      budget_v2_access:{system_admin:false,can_view:false},budget_v2_pricing_access:access,
      budget_v2_current_user_name:{display_name:'Synthetic user'},budget_v2_pricing_finance_role_mode_access:false,budget_v2_pricing_finance_delete_access:false,
      budget_v2_pricing_line_inbox_stages:creator?['creator','project','purchasing','issue']:['finance'],
      budget_v2_pricing_master_data:{customers:[],projects:[],departments:[],orders:[]},budget_v2_pricing_categories:[],budget_v2_pricing_tender_catalog:{items:[],suppliers:[],item_groups:[],orders:[]},
      budget_v2_pricing_workspace_list:[],project_budget_catalog:{access:{can_view:true,can_input:false},departments:[],orders:[]},project_budget_list:{records:[],after:null}
     };
     return route.fulfill({json:Object.hasOwn(model,name)?model[name]:[],headers:{'access-control-allow-origin':'*'}});
    }
    return route.abort();
   });
   const target=mode==='finance-workflow'?'supplier-workflow.html?stage=finance':mode==='creator-pricing'?'supplier-pricing.html':'project-budgeting.html';
   await page.goto(origin+'/'+target,{waitUntil:'load'});await page.waitForTimeout(450);
   if(mode==='finance-workflow'){assert(calls.includes('budget_v2_pricing_line_inbox_stages'),JSON.stringify({calls,errors}));assert(calls.includes('budget_v2_pricing_access'));assert(await page.getByRole('link',{name:'Financial Manager',exact:true}).isVisible());}
   if(mode==='creator-pricing'){assert(calls.includes('budget_v2_pricing_master_data'),JSON.stringify({calls,errors}));assert(calls.includes('budget_v2_pricing_workspace_list'));assert(await page.getByRole('link',{name:'Vendor Purchase Order Issuance',exact:true}).isVisible());}
   if(mode==='budget'){assert(calls.includes('budget_v2_access'));assert(!calls.includes('access'));assert(calls.includes('project_budget_catalog')&&calls.includes('project_budget_list'));}
   assert.equal(await page.locator('main .erp-user-guide:not(#tender-dialog *)').count(),0,mode+' page-level guide');
   if(mode==='creator-pricing')assert.equal(await page.locator('#tender-dialog .erp-user-guide').count(),1,'Keep contextual guidance inside the comparison form');
   assert.deepEqual(errors,[],mode+' runtime or inline CSP errors');
   await ctx.close();
  }
  console.log('PASS: real Chromium executes strict-CSP Pricing and Finance workflow; authorized mock Finance, Creator and Budget startup make correct endpoint calls and expose their tabs');
 }finally{await browser.close();}
})().catch(e=>{console.error(e);process.exit(1)});
