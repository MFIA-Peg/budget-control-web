const {chromium}=require('playwright'),assert=require('node:assert/strict');
(async()=>{const browser=await chromium.launch({executablePath:process.env.PRAS_CHROMIUM,args:['--no-sandbox']});
try{
 const p=await browser.newPage();
 await p.setContent(['executive','finance','officer'].map(x=>'<section hidden id="pras-final-bank-'+x+'"><button data-final-refresh>Refresh</button><p role="status"></p><ul></ul></section>').join(''));
 await p.addScriptTag({path:require('node:path').join(__dirname,'../pras-native-final-bank.js')});
 await p.evaluate(async()=>{
  window.calls=[];const base={id:'p1',version:3,company_id:'test',reference:'R',purpose:'Fixture',amount:'100',currency:'SAR'};
  window.mode='executive';
  window.options={executive:[{...base,stage:'not_required',actionable:false},{...base,id:'p2',stage:'pending',actionable:true}],finance:[{...base,id:'p3',can_resubmit:true,last_return_reason:'Correction'}],bank:[{...base,id:'p4',can_record_bank_result:true}]};
  window.fn=createPrasFinalBank({rpc:async(n,a)=>{
    if(n==='native_final_bank_queue')return options[a.p_for]||[];
    calls.push([n,a]);return null;
  }});
  window.confirm=()=>true;window.prompt=()=>'Test reason';
  await fn.refresh();
 });
 assert(await p.getByText('View only in PRAS. Approve on the bank platform.').isVisible());
 assert.equal(await p.getByRole('button',{name:'Approve in PRAS'}).count(),1);
 await p.getByRole('button',{name:'Approve in PRAS'}).click();
 await p.getByRole('button',{name:'Return to Finance'}).click();
 await p.getByRole('button',{name:'Send back to Final Approver'}).click();
 await p.getByRole('button',{name:'Record bank rejection'}).click();
 await p.getByRole('button',{name:'Record bank return'}).click();
 assert.deepEqual(await p.evaluate(()=>calls.map(([n,a])=>[n,a.p_id,a.p_action??a.p_outcome,a.p_unpaid??null])),[
   ['native_final_bank_decision','p2','approve',null],
   ['native_final_bank_decision','p2','return',null],
   ['native_final_bank_decision','p3','resubmit',null],
   ['native_bank_nonpayment_outcome','p4','rejected',true],
   ['native_bank_nonpayment_outcome','p4','returned',true]]);
 await p.evaluate(()=>fn.reset());
 assert.equal(await p.locator('section:visible').count(),0);
 console.log('PASS isolated browser: view-only vs approve/return, Finance resubmit and Bank Officer bank outcome actions');
}finally{await browser.close()}})().catch(e=>{console.error(e);process.exitCode=1});
