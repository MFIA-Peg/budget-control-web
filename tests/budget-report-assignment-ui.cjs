const assert=require('node:assert/strict'),fs=require('node:fs'),path=require('node:path');
const {chromium}=require('playwright'),serverless=require('@sparticuz/chromium');
(async()=>{
 const browser=await chromium.launch({executablePath:await serverless.executablePath(),args:serverless.args.filter(x=>x!=='--single-process'),headless:true});
 try{
  const page=await browser.newPage();page.setDefaultTimeout(5000);await page.route('https://test-budget.example/**',r=>r.fulfill({body:'<html><body></body></html>',contentType:'text/html'}));await page.goto('https://test-budget.example/');page.on('dialog',d=>d.accept());
  const source=fs.readFileSync(path.join(__dirname,'../pras-central-tree.js'),'utf8');
  await page.setContent('<dialog id="pras-central"><h2 id="pras-central-title"></h2><p id="pras-central-instruction"></p><div id="pras-central-tree"></div><div class="actions"><button id="pras-central-close">Close</button></div></dialog>');
  await page.addScriptTag({content:source});
  await page.evaluate(async()=>{
   const co='00000000-0000-0000-0000-000000000011',dep='1',prefix=co+'/'+dep+'/budget';
   const actions=['request_comparison','department_comparison','customer_comparison','project_comparison','company_comparison','export'];
   const catalog={budget:{title:'Project Budgeting',roles:{entry:['Initiator','add','edit','submit'],approver:['Finance Manager','approve','return'],report:['Reporting permissions',...actions]}}};
   const paths=Object.entries(catalog.budget.roles).flatMap(([r,[_,...p]])=>p.map(a=>prefix+'/'+r+'/'+a));
   let keys=[prefix,prefix+'/entry',prefix+'/entry/add'];
   window.sent=[];
   const rpc=async(name,body)=>{
    if(name==='can_manage_users')return true;
    if(name==='employee_home_read')return {home:{company_id:co,department_id:dep},choices:[{id:co,name:'Fixture',departments:[{id:dep,name:'Operations'}]}]};
    if(name==='primary_portal_assignment_save'){
      window.sent.push(body.p_edits);for(const e of body.p_edits){if(e.checked)keys.push(e.path);else keys=keys.filter(k=>k!==e.path);}
    }
    return {name:'Tester',catalog,labels:{},centers:[{company_id:co,company:'Fixture',department_id:dep,department:'Operations',portals:['budget']}],keys,available_paths:paths,version:'v1',prefix,editable:true};
   };
   window.reopen=()=>window.openCentralTree({user_id:'test',display_name:'Tester'},rpc,{primaryOnly:true,portal:'budget'});
   await window.reopen();
  });
  const panel=page.locator('#pras-central-tree');
  await panel.locator('button[data-fold$="/budget/entry"]').click();
  const field=label=>panel.getByRole('checkbox',{name:label,exact:true}).first();
  await field('Customer Comparison').check();
  assert.equal(await field('Request Comparison').isChecked(),false);
  assert.equal(await field('Project Comparison').isChecked(),false);assert.equal(await field('Export Reports').isChecked(),false);
  await page.locator('#tree-save').click();await page.getByText('Assignments saved',{exact:true}).waitFor();
  const sent=await page.evaluate(()=>window.sent[0]);
  assert(sent.some(x=>x.path.endsWith('/report/customer_comparison')&&x.checked));
  assert(!sent.some(x=>x.path.endsWith('/report/company_comparison')));
  await page.evaluate(()=>window.reopen());
  await panel.locator('button[data-fold$="/budget/entry"]').click();
  assert.equal(await field('Customer Comparison').isChecked(),true);
  await panel.locator('button[data-fold$="/budget/approver"]').click();
  assert.match(await panel.innerText(),/Finance Manager sees all five reports automatically/);
  console.log('PASS: independent report checkbox, save/reopen and finance exception note');
 }finally{await browser.close()}
})().catch(e=>{console.error(e);process.exit(1)});
