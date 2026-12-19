(() => {
 const stages={executive:'pras-final-bank-executive',finance:'pras-final-bank-finance',bank:'pras-final-bank-officer'};
 const state={};
 window.createPrasFinalBank=({rpc,feedback})=>{
  const buttons=(label,action)=>{const b=document.createElement('button');b.type='button';b.textContent=label;b.onclick=action;return b};
  const text=(tag,label)=>{const el=document.createElement(tag);el.textContent=label;return el};
  let epoch=0;
  for(const [mode,id] of Object.entries(stages)){
   const pane=document.getElementById(id);if(!pane)continue;
   state[mode]={pane,page:0,seq:0};
   pane.querySelector('[data-final-refresh]').onclick=()=>void load(mode);
  }
  async function load(mode,page=state[mode]?.page||0){
   const item=state[mode];if(!item)return;
   const request=++item.seq, current=epoch;
   const list=item.pane.querySelector('ul'),msg=item.pane.querySelector('[role="status"]');
   try{
    const rows=await rpc('native_final_bank_queue',{p_page:page,p_for:mode});
    if(epoch!==current||request!==item.seq)return;
    item.pane.hidden=!rows.length&&page===0;
    item.page=page;list.replaceChildren();
    msg.textContent=rows.length?'':'No payments matching this stage.';
    for(const row of rows.slice(0,25)){
     const li=text('li',[row.reference,row.purpose,row.amount+' '+row.currency,row.treasury_handoff_reference].filter(Boolean).join(' · '));
     const info=mode==='executive'?(row.stage==='not_required'?'View only in PRAS. Approve on the bank platform.':row.stage==='approve'?'Approved in PRAS. Complete bank approval on the bank platform.':row.stage==='return'?'Returned to Finance.':'Pending final approval in PRAS.'): mode==='finance'?'Returned by Final Approver: '+(row.last_return_reason||''):'Verify the result on the bank platform. For a paid payment, use Sent for Bank Authorization to record proof and send to Accounting.';
     li.append(text('p',info));
     if(row.actionable)li.append(buttons('Approve in PRAS',()=>void decide(mode,row,'approve')),buttons('Return to Finance',()=>void decide(mode,row,'return')));
     if(row.can_resubmit)li.append(buttons('Send back to Final Approver',()=>void decide(mode,row,'resubmit')));
     if(row.can_record_bank_result)li.append(buttons('Record bank rejection',()=>void decide(mode,row,'rejected')),buttons('Record bank return',()=>void decide(mode,row,'returned')));
     list.append(li);
    }
    if(page>0)list.append(buttons('Previous',()=>void load(mode,page-1)));
    if(rows.length>25)list.append(buttons('Next',()=>void load(mode,page+1)));
   }catch(error){if(epoch===current&&request===item.seq)msg.textContent=error.message||'Could not load the queue.';}
  }
  async function decide(mode,row,action){
   const item=state[mode],msg=item.pane.querySelector('[role="status"]');
   if(item.saving)return;
   const reason=action==='approve'?null:window.prompt('Enter a reason');
   if(action!=='approve'&&!reason?.trim())return;
   const nonpayment=mode==='bank';
   if(nonpayment&&!window.confirm('Confirm that the bank did not pay and no bank instruction can still execute.'))return;
   if(action==='approve'&&!window.confirm('Approve this request in PRAS? This does not approve or execute it at the bank.'))return;
   const params={p_company:row.company_id,p_id:row.id,p_version:row.version,p_reason:reason};
   item.saving=true;
   try{
    if(nonpayment)await rpc('native_bank_nonpayment_outcome',{...params,p_outcome:action,p_unpaid:true});
    else await rpc('native_final_bank_decision',{...params,p_action:action});
    await load(mode);
   }catch(error){msg.textContent=error.message||'The action could not be saved.';}
   finally{item.saving=false;}
  }
  return {refresh:()=>Promise.all(Object.keys(state).map(mode=>load(mode,0))),reset:()=>{++epoch;for(const x of Object.values(state)){x.pane.hidden=true;x.pane.querySelector('ul').replaceChildren();}}};
 };
})();
