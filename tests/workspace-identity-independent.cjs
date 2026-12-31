const {chromium}=require('playwright'),assert=require('node:assert/strict'),fs=require('node:fs'),path=require('node:path');
(async()=>{const sp=(await import('@sparticuz/chromium')).default;
const browser=await chromium.launch({executablePath:await sp.executablePath(),headless:true,args:sp.args});
try{
for(const mode of ['assigned','empty','timeout','partial','inactive']){
 const page=await browser.newPage({viewport:{width:1280,height:800}});const token='x.'+Buffer.from(JSON.stringify({aal:'aal2',amr:[{method:'totp'}]})).toString('base64url')+'.x';const errors=[];
 await page.addInitScript(t=>sessionStorage.setItem('budget-v2-session',JSON.stringify({token:t,refresh:'synthetic',expires:Date.now()+1e8})),token);
 page.on('pageerror',e=>errors.push(e.message));await page.route('**/*',async route=>{
  const u=new URL(route.request().url());if(u.hostname==='portal.test'){const f=path.join(path.resolve(__dirname,'..'),u.pathname.slice(1)||'index.html');if(!fs.existsSync(f)||fs.statSync(f).isDirectory())return route.fulfill({status:404});return route.fulfill({status:200,body:fs.readFileSync(f),contentType:f.endsWith('.html')?'text/html':f.endsWith('.js')?'application/javascript':'application/octet-stream'});}
  if(u.pathname.includes('/rest/v1/rpc/')){
   const name=u.pathname.split('/').pop();let result=false;
   if(name==='budget_v2_access')result={active_account:mode!=='inactive',system_admin:false,finance_admin:false,can_view:false};
   if(name==='budget_v2_current_user_name')result='Fixture';
   if(name==='budget_v2_workspace_home_discovery'){
    if(['timeout','partial'].includes(mode))return route.fulfill({status:500,json:{code:'57014',message:'statement timeout'},headers:{'Access-Control-Allow-Origin':'*'}});
    result=[{can_enter:false},[],false,false,false,false,false,mode==='assigned',false];
   }
   if(['timeout','partial'].includes(mode)&&!['budget_v2_access','budget_v2_current_user_name'].includes(name)){
    if(name==='project_budget_home_access'&&mode==='partial')result=true;else return route.fulfill({status:500,json:{code:'57014',message:'statement timeout'},headers:{'Access-Control-Allow-Origin':'*'}});
   }
   return route.fulfill({status:200,body:JSON.stringify(result),contentType:'application/json',headers:{'Access-Control-Allow-Origin':'*','Access-Control-Allow-Headers':'*'}});
  }return route.abort();
 });
 await page.goto('https://portal.test/index.html');
 if(mode==='inactive'){await page.waitForFunction(()=>document.getElementById('status')?.textContent.includes('not active')||document.body.innerText.includes('not active'));assert.equal(await page.locator('#module-hub').isVisible(),false);}
 else {await page.waitForSelector('#module-hub',{state:'visible'});assert.equal(await page.evaluate(()=>!!sessionStorage.getItem('budget-v2-session')),true);
  assert.equal(await page.locator('#project-budgeting-live-module').isVisible(),['assigned','partial'].includes(mode));
  assert.equal(await page.locator('#workspace-discovery-retry').isVisible(),['partial','timeout'].includes(mode));
  if(mode==='empty')assert.match(await page.locator('#workspace-discovery-note').innerText(),/no workspace is assigned/);
  if(mode==='timeout')assert.match(await page.locator('#workspace-discovery-note').innerText(),/could not be loaded/);
 }
 assert.deepEqual(errors,[]);await page.close();console.log('PASS',mode);
}
}finally{await browser.close();}
})().catch(e=>{console.error(e);process.exit(1)});
