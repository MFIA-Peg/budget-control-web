const {chromium}=require('playwright'),assert=require('node:assert/strict'),fs=require('node:fs'),path=require('node:path');
const repo=path.resolve(__dirname,'..'),sp=require('@sparticuz/chromium');
const sleep=ms=>new Promise(r=>setTimeout(r,ms));
(async()=>{
 for(const role of ['Finance','Controller','Manager']){
 const browser=await chromium.launch({executablePath:await sp.executablePath(),args:sp.args,headless:true});
 try{
 const page=await browser.newPage({viewport:{width:1440,height:900}}),errors=[],calls=[];page.on('pageerror',e=>errors.push(e.message));
 await page.addInitScript(()=>sessionStorage.setItem('budget-v2-session',JSON.stringify({token:'test',refresh:'test',expires:Date.now()+1e8})));
 const co=Array.from({length:6},(_,i)=>({company_id:`C${i}`,name:`Company ${i}`,categories:[],canCompany:true,canFinance:role==='Finance',erpFinance:role==='Finance',canImport:role!=='Manager',departments:[{id:String(i+1),name:'Operations',canEdit:role!=='Manager',canRead:true}],businessModel:i===5?'direct_sales':'mixed'}));
 const coverage=(id,y)=>({companyId:id,year:y,monthly:Array.from({length:12},(_,i)=>({month:`${y}-${String(i+1).padStart(2,'0')}-01`,annualRevenue:100,annualCost:80,annualProfit:20,securedRevenue:50,securedCost:30,securedProfit:20})),totals:{annualRevenue:1200,annualCost:960,annualProfit:240,securedRevenue:600,securedCost:360,securedProfit:240},costItems:[],warnings:[]});
 const baseCatalog={company_id:'C0',access:{can_view:true,can_input:role!=='Manager',report_scopes:['company','department','project','request','customer']}};
 await page.route('**/*',async route=>{const req=route.request(),url=new URL(req.url());if(url.hostname==='portal.test'){let rel=url.pathname.replace(/^\//,'')||'project-budgeting.html';const f=path.join(repo,rel);if(!fs.existsSync(f)||fs.statSync(f).isDirectory())return route.fulfill({status:404,body:'Not found'});const type=rel.endsWith('.html')?'text/html':rel.endsWith('.js')?'application/javascript':rel.endsWith('.css')?'text/css':'application/octet-stream';return route.fulfill({status:200,contentType:type,body:fs.readFileSync(f)});}
 if(url.pathname.includes('/rest/v1/rpc/')){const name=url.pathname.split('/').pop(),args=req.postDataJSON()||{};calls.push({name,args});let result={};
 if(name==='project_budget_dashboard_startup'){await sleep(180);result={access:{system_admin:false},catalog:baseCatalog,directory:co};}
 if(name==='project_budget_group_coverage_report'){await sleep(240);result=args.p_companies.map(id=>({company_id:id,report:coverage(id,args.p_year)}));}
 if(name==='project_budget_coverage_report'||name==='project_budget_project_coverage_report'){await sleep(60);result=coverage(args.p_company,args.p_year);}
 if(name==='project_budget_annual_project_choices')result=[{id:101,name:'Project A'}];
 if(name==='project_budget_erp_catalog')result={finance:role==='Finance',mapping_version:1,months:[],company_aliases:[],mapping:[],departments:[],projects:[]};
 if(name==='project_budget_sales_config')result={references:[],accounts:[]};
 if(name==='project_budget_annual_workspace')result={departments:[]};
 if(name==='project_budget_baseline_workspace')result={canCompany:true,canFinance:role==='Finance',departments:co.find(c=>c.company_id===args.p_company).departments,categories:[{key:'materials',label:'Materials',enabled:true,benchmark:32.5}],rows:[]};
 return route.fulfill({status:200,contentType:'application/json',headers:{'Access-Control-Allow-Origin':'*','Access-Control-Allow-Headers':'*'},body:JSON.stringify(result)});}
 return route.abort();});
 const start=Date.now();await page.goto('https://portal.test/project-budgeting.html');await page.waitForSelector('#enterprise-company');await page.waitForSelector('#enterprise-monthly-comparison');const ms=Date.now()-start;
 assert.equal(calls.filter(c=>c.name==='project_budget_dashboard_startup').length,1);assert.equal(calls.filter(c=>c.name==='project_budget_group_coverage_report').length,1);assert.equal(calls.find(c=>c.name==='project_budget_group_coverage_report').args.p_companies.length,6);assert.equal(calls.filter(c=>c.name==='project_budget_coverage_report').length,0);assert.equal(calls.filter(c=>c.name==='project_budget_erp_catalog').length,0);assert.match(await page.locator('#enterprise-results').innerText(),/7,200/);
 const choose=async text=>{await page.locator('#enterprise-company + .portal-dropdown button.portal-dropdown__button').click();await page.locator('button[role=option]').filter({hasText:text}).click();};await choose('Company 2');await page.waitForSelector('#enterprise-monthly-comparison');assert.equal(calls.filter(c=>c.name==='project_budget_coverage_report').at(-1).args.p_company,'C2');
 assert.equal(calls.filter(c=>c.name==='project_budget_erp_catalog').length,0);
 await page.getByRole('button',{name:'Annual Targets',exact:true}).click();await page.waitForSelector('#baseline-grid-form');
 assert.equal(await page.locator('#baseline-company').inputValue(),'C2');assert.equal(await page.locator('#baseline-department').inputValue(),'3');
 assert.equal(await page.getByText('Direct Sales Budget',{exact:true}).count(),0);assert.equal(await page.getByText('Other cost schedules',{exact:true}).count(),0);
 const pos=await page.evaluate(()=>({header:document.querySelector('#budget-dashboard-scope').getBoundingClientRect().bottom,nav:document.querySelector('#nav').getBoundingClientRect().top,left:document.querySelector('#nav .main-tabs').getBoundingClientRect().right,back:document.querySelector('#nav .back-to-dashboard').getBoundingClientRect().right,table:document.querySelector('#baseline-grid-form').getBoundingClientRect().top}));assert(pos.header<=pos.nav+1&&pos.nav<pos.table);assert(pos.left-pos.back<12);
 assert.equal(await page.getByRole('button',{name:'Download Excel Template',exact:true}).count(),1);assert.equal(await page.locator('#baseline-grid-form input[data-row="0"][data-month="0"]').count(),1);
 await page.getByRole('button',{name:'Back to Dashboard',exact:true}).click();await page.waitForSelector('#enterprise-company');assert.equal(await page.locator('#enterprise-company').inputValue(),'C2');await page.waitForSelector('#enterprise-monthly-comparison');
 const importButton=page.getByRole('button',{name:'Actual Cost Import',exact:true});assert.equal(await importButton.count(),role==='Manager'?0:1);
 if(role!=='Manager'){await importButton.click();await page.waitForFunction(()=>document.querySelector('#central-erp-host'));await page.waitForTimeout(150);assert.equal(calls.filter(c=>c.name==='project_budget_erp_catalog').length,1);assert.equal(calls.find(c=>c.name==='project_budget_erp_catalog').args.p_company,'C2');}
 assert.deepEqual(errors,[]);console.log(role,'PASS 2 startup RPCs, group report 6 companies, no eager import catalog, selected company only; simulated browser',ms,'ms');
 }finally{await browser.close();}
 }
})().catch(e=>{console.error(e);process.exit(1)});
