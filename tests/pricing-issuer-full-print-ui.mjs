import assert from 'node:assert/strict';
import {chromium} from 'playwright';
import serverless from '@sparticuz/chromium';
import fs from 'node:fs/promises';
const browser=await chromium.launch({executablePath:await serverless.executablePath(),args:serverless.args,headless:true});
try{
const page=await browser.newPage();
await page.setContent('<main>Original workspace remains unchanged.</main>');
for(const name of ['supplier-comparison-report.js','procurement-report-print.js','pricing-issuer-full-print.js']){
 await page.addScriptTag({content:await fs.readFile(new URL('../'+name,import.meta.url),'utf8')});
}
const result=await page.evaluate(async()=>{
 const payload={report:{comparison_no:'CMP-FULL-77',status:'line_workflow',comparison_date:'2026-01-01',
  suppliers:[{id:1,name:'Approved supplier one'},{id:2,name:'Unselected supplier two'}],
  items:[{id:1,line_no:1,description:'Full original material',stage:'issue',quantity:2,unit:'EA',offers:[
    {supplier_id:1,net_unit_price_sar:10,line_total_sar:20},
    {supplier_id:2,net_unit_price_sar:11,line_total_sar:22,alternative_description:'Alternative specification',price_note:'Freight included <script>test</script>'}]},
   {id:2,line_no:2,description:'Unapproved line preserved in report',stage:'cancelled',quantity:1,unit:'EA',offers:[]}]},
  summary:[{line_no:1,description:'Full original material',quantity:2,unit:'EA',stage:'issue',supplier:'Approved supplier one',unit_price_sar:9.5,discount_sar:1,total_sar:19},
   {line_no:3,description:'Already issued item',quantity:1,unit:'EA',stage:'completed',supplier:'Approved supplier one',unit_price_sar:40,discount_sar:0,total_sar:40,po_reference:'PO-001'}]};
 let printed,calls=[];
 const render=ProcurementReportPrint.render;
 globalThis.ProcurementReportPrint={print(options){printed=render(options);}};
 await PricingIssuerFullPrint.print({line:{stage:'issue',item_id:11,version:2,finance_role_mode:true,role_owner_id:'assigned-issuer'},
  rpc:async(...args)=>{calls.push(args);return payload;}});
 let blocked=false;
 try{await PricingIssuerFullPrint.print({line:{stage:'issue',item_id:11,version:2,finance_role_mode:true},rpc:async()=>{throw Error('Should never call.');}});}
 catch(e){blocked=/eligible issuer/.test(e.message);}
 return {printed,calls,blocked,workspace:document.body.textContent};
});
assert.deepEqual(result.calls,[['issuer_full_print',{p_item_id:11,p_version:2,p_role_owner:'assigned-issuer'}]]);
assert.equal(result.workspace,'Original workspace remains unchanged.');
assert(result.blocked);
for(const value of ['Internal use only','Unselected supplier two','Alternative specification','Unapproved line preserved in report',
 'Approved Items and Vendor PO Summary','Awaiting issuance','Issued','PO-001','59.00','Freight included &lt;script&gt;test&lt;/script&gt;'])assert(result.printed.includes(value),value);
assert(!result.printed.includes('<script>test</script>'));
assert(result.printed.indexOf('Approved Items and Vendor PO Summary')>result.printed.indexOf('Unapproved line preserved in report'));
await page.close();
console.log('PASS: full print shows all offers, internal warning, and approved/issued closure summary; the live workspace remains unchanged.');
}finally{await browser.close();}
