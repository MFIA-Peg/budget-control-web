const {chromium}=require('playwright'),assert=require('node:assert/strict'),fs=require('node:fs'),path=require('node:path');
const repo=path.resolve(__dirname,'..'),X=require(repo+'/vendor/exceljs-4.4.0.min.js');
require(repo+'/project-budget-benchmarks.js');
(async()=>{
 const sp=require('@sparticuz/chromium');const b=await chromium.launch({executablePath:await sp.executablePath(),args:sp.args,headless:true});const page=await b.newPage({viewport:{width:1440,height:900}});const errors=[],calls=[];
 await page.addInitScript(()=>sessionStorage.setItem('budget-v2-session',JSON.stringify({token:'test',refresh:'test',expires:Date.now()+1e8})));
 page.on('pageerror',e=>errors.push(e.message));
 const role=process.argv[2]||'finance',fin=role==='finance',ctrl=role==='controller',canEdit=role!=='manager';
 const ds=[{id:'1',name:'Fabrication',canEdit,canSubmit:canEdit}],cats=global.ProjectBudgetBenchmarks.items.map(c=>({...c,enabled:c.group!=='legacy',benchmark:null}));
 const co=[{company_id:'A',name:'Test Company',categories:cats,can_manage:fin,canCompany:fin||ctrl,canFinance:fin,canImport:fin||ctrl,departments:ds,businessModel:'mixed'}];
 const rows=[{id:'1',version:1,status:'draft',ownDraft:fin,departmentId:'1',kind:'revenue',category:'revenue',month:'2027-01-01',amount:'125000.01'}];
 const record={id:'a',version:1,workflow:'draft',ref:'EST-1234567890',project:'Fixture',customer:'Fixture',department:'Fabrication',companyId:'A',departmentId:1,mayView:true,mayEdit:canEdit,maySubmit:canEdit,maySubmitDirect:canEdit,mayApprove:fin,mayReturn:false,mayReview:false,mayReviewSecond:false};
 await page.route('**/*',async route=>{
  const req=route.request(),url=new URL(req.url());
  if(url.hostname==='portal.test'){let rel=url.pathname.replace(/^\//,'')||'project-budgeting.html';const f=path.join(repo,rel);if(!fs.existsSync(f)||fs.statSync(f).isDirectory())return route.fulfill({status:404,body:'Not found'});const type=rel.endsWith('.html')?'text/html':rel.endsWith('.js')?'application/javascript':rel.endsWith('.css')?'text/css':'application/octet-stream';return route.fulfill({status:200,contentType:type,body:fs.readFileSync(f)});}
  if(url.pathname.includes('/rest/v1/rpc/')){
   const name=url.pathname.split('/').pop(),args=req.postDataJSON()||{};let result={};calls.push({name,args});
   if(name==='budget_v2_access')result={system_admin:false};
   if(name==='project_budget_catalog')result={company_id:'A',access:{can_view:true,can_input:canEdit,report_scopes:['company','department','project','request','customer']}};
   if(name==='project_budget_annual_company_directory')result=co;
   if(name==='project_budget_dashboard_startup')result={access:{system_admin:false},catalog:{company_id:'A',access:{can_view:true,can_input:canEdit,report_scopes:['company','department','project','request','customer']}},directory:co};
   if(name==='project_budget_annual_project_choices')result=[{id:101,name:'Project A'}];
   if(name==='project_budget_erp_catalog')result={finance:true,canImport:true};
   if(name==='project_budget_register_page')result={records:[record],after:null};
   if(name==='project_budget_annual_workspace'||name==='project_budget_baseline_workspace')result={canFinance:fin,canCompany:fin||ctrl,canEditCompany:fin,departments:ds,categories:cats,projects:[],plans:[],targets:[],rows:rows.filter(r=>String(r.month).startsWith(String(args.p_year)))};
   if(name==='project_budget_coverage_report')result={monthly:[],totals:{},warnings:[]};
   return route.fulfill({status:200,contentType:'application/json',headers:{'Access-Control-Allow-Origin':'*','Access-Control-Allow-Headers':'*'},body:JSON.stringify(result)});
  }
  return route.abort();
 });


 await page.goto('https://portal.test/project-budgeting.html');await page.waitForSelector('#enterprise-company');await page.waitForSelector('#nav',{state:'visible'});
 assert.equal(calls.filter(x=>x.name==='project_budget_erp_catalog').length,0);
 await page.getByRole('button',{name:'Project Budgets',exact:true}).click();await page.waitForSelector('[data-open-budget]');
 assert.equal(await page.locator('[data-action="review"],[data-action="review_second"]').count(),0);
 assert.equal(await page.locator('[data-action="approve"]').count(),fin?1:0);
 assert.equal(await page.locator('[data-action="submit"]').count(),canEdit&&!fin?1:0);
 await page.getByRole('button',{name:'Annual Targets',exact:true}).click();await page.waitForSelector('#baseline-company');
 await page.locator('#baseline-year').fill('2027');await page.locator('#baseline-year').dispatchEvent('change');
 await page.waitForSelector('#baseline-grid-form');
 assert.equal(await page.locator('#baseline-approve').count(),fin?1:0);
 assert.equal(await page.locator('#baseline-save').count(),canEdit?1:0);
 assert.equal(await page.locator('#baseline-submit').count(),canEdit&&!fin?1:0);
 assert.deepEqual(errors,[]);console.log('PASS '+role+': correct approval, submit and view buttons; no eager ERP catalog RPC.');await b.close();
})().catch(e=>{console.error(e);process.exit(1)});
