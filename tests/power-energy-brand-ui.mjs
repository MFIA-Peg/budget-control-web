import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import {chromium} from 'playwright';
import serverless from '@sparticuz/chromium';
const browser=await chromium.launch({executablePath:await serverless.executablePath(),args:serverless.args,headless:true});
const pages=(await fs.readdir(new URL('../',import.meta.url))).filter(name=>name.endsWith('.html'));
const mime={html:'text/html; charset=utf-8',js:'application/javascript; charset=utf-8',css:'text/css',png:'image/png'};
const fixture='<!doctype html><meta charset="utf-8"><link rel="stylesheet" href="/power-energy-brand.css"><script src="/supplier-comparison-report.js"></script><script src="/supplier-pricing-print.js"></script><script src="/procurement-report-print.js"></script><main id="fixture"></main>';
try{
 const context=await browser.newContext();
 await context.addInitScript(()=>sessionStorage.setItem('budget-v2-session',JSON.stringify({token:'test-token',expires:Date.now()+600000})));
 await context.route('**/*',async route=>{
  const u=new URL(route.request().url());
  if(u.origin!=='https://brand.test')return route.abort();
  const filename=u.pathname.slice(1);
  if(filename==='fixture.html')return route.fulfill({contentType:'text/html',body:fixture});
  try{
   await route.fulfill({body:await fs.readFile(new URL('../'+filename,import.meta.url)),contentType:mime[filename.split('.').at(-1)]||'text/plain'});
  }catch{await route.fulfill({status:404,body:''});}
 });
 for(const width of [390,1440]){
  const page=await context.newPage();await page.setViewportSize({width,height:900});
  for(const name of (width===390?['index.html','supplier-pricing.html','project-budgeting.html','payments-management.html']:pages)){
   await page.goto('https://brand.test/'+name);
   const mark=page.locator('body>.portal-brand-watermark');
   await mark.waitFor({state:'attached'});
   assert.equal(await mark.count(),1,name);
   await page.waitForFunction(()=>document.querySelector('.portal-brand-watermark')?.naturalWidth===1374);
   assert.deepEqual(await mark.evaluate(e=>[getComputedStyle(e).pointerEvents,getComputedStyle(e).position,getComputedStyle(e).opacity]),['none','fixed','0.055'],name);
   const bar=page.locator('body > header,body > main > section > .report-toolbar').first();
   const brand=await bar.evaluate(e=>{
    const css=getComputedStyle(e,'::before');
    return {asset:css.backgroundImage,width:parseFloat(css.inlineSize),display:css.display};
   });
   assert.match(brand.asset,/power-energy-logo\.png/,name);
   assert.ok(brand.width>=70&&brand.display!=='none',name);

  }
  await page.goto('https://brand.test/fixture.html');
  const report={comparison_no:'TEST-BRAND-001',status:'approved',comparison_date:'2026-12-09',
   suppliers:[{id:1,name:'Test supplier'}],
   items:Array.from({length:85},(_,i)=>({id:i+1,line_no:i+1,item_code:'ITEM-'+i,description:'Test comparison line '+i,quantity:1,unit:'EA',
    offers:[{id:i+1,supplier_id:1,net_unit_price_sar:100,line_total_sar:100}]}))};
  await page.evaluate(data=>document.getElementById('fixture').innerHTML=SupplierComparisonReport.markup(data),report);
  await page.locator('.report-head .report-brand-logo').evaluate(e=>e.decode());
  assert.equal(await page.locator('.report-head .report-brand-logo').getAttribute('alt'),'Power Energy');
  assert.equal(await page.locator('.report-head').evaluate(e=>e.scrollWidth<=e.clientWidth),true);
  const standalone=await page.evaluate(data=>SupplierPricingPrint.render({report:data,history:[]}),report);
  const internal=await page.evaluate(()=>ProcurementReportPrint.render({title:'Full Supplier Comparison',sections:[{source:document.getElementById('fixture')}]}));
  for(const [which,html] of Object.entries({standalone,internal})){
   await page.setContent(html);
   await page.locator('img.print-brand-logo').evaluate(e=>e.decode());
   await page.locator('img.print-brand-watermark').evaluate(e=>e.decode());
   assert.equal(await page.locator('.print-brand-watermark').evaluate(e=>getComputedStyle(e).position),'fixed');
   if(width===1440 && process.env.BRAND_TEST_PDF_DIR){
    await page.pdf({path:process.env.BRAND_TEST_PDF_DIR+'/'+which+'.pdf',preferCSSPageSize:true,printBackground:false});
   }
  }
  await page.close();
 }
 console.log('PASS: approved original logo loads across the workspace portals and both comparison print paths, with non-interactive repeating watermarks');
}finally{await browser.close();}
