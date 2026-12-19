(() => {
 window.createPrasBalanceAdjustments=({rpc,refreshBalances})=>{
 const panel=document.getElementById('pras-balance-adjustments');
 if(!panel)return {open(){},reset(){}};
 const form=panel.querySelector('[data-adj-form]'),company=panel.querySelector('[data-adj-company]'),body=panel.querySelector('tbody'),status=panel.querySelector('[role=status]');
 const dialog=panel.querySelector('[data-adj-dialog]'),df=dialog.querySelector('form'),err=df.querySelector('[role=status]');
 let directory=[],sequence=0,busy=false,selection=null,submissionId=null;
 const el=(tag,v)=>{const x=document.createElement(tag);x.textContent=v??'';return x};
 const num=new Intl.NumberFormat('en-SA',{minimumFractionDigits:2,maximumFractionDigits:2});
 const current=()=>directory.find(c=>c.id===company.value);
 const selected=()=>current()?.accounts?.find(a=>a.id===form.elements.account.value);
 const sync=()=>{const a=selected();form.elements.before.value=a?.balance??'';const b=form.elements.target.value;form.elements.delta.value=a&&b!==''?num.format(Number(b)-Number(a.balance)):'';};
 function button(text,fn){const b=el('button',text);b.type='button';b.onclick=fn;return b;}
 function choose(r,a){
  selection={company:company.value,row:r,action:a};df.reset();err.textContent='';
  df.querySelector('h3').textContent={approve:'Approve Balance Adjustment',return:'Return Adjustment',post:'Record External Accounting Posting'}[a];
  df.querySelector('[data-adj-detail]').textContent=r.label+' · '+num.format(r.balance_before)+' → '+num.format(r.target_sar)+' SAR; Difference: '+num.format(r.delta_sar)+' SAR';
  df.elements.note.required=a!=='approve';df.elements.note.maxLength=a==='post'?150:1000;dialog.showModal();
 }
 function render(){
  const c=current(),old=form.elements.account.value;
  form.hidden=!c||!(c.can_bank||c.can_cash);
  if(!form.hidden){
   form.elements.account.replaceChildren(new Option('Select active account',''),...(c.accounts||[]).map(a=>new Option(a.label,a.id)));
   if(c.accounts?.some(a=>a.id===old))form.elements.account.value=old;
   if(!c.accounts?.length)status.textContent='No active accounts. Submit and approve an opening balance first.';
  }
  sync();body.replaceChildren();
  for(const r of c?.rows||[]){
   const row=el('tr','');for(const v of [r.label,num.format(r.balance_before),num.format(r.target_sar),num.format(r.delta_sar),[r.evidence_on,r.evidence_reference,r.reason].join(' · '),r.status.replaceAll('_',' ')+(r.decision_note?' · '+r.decision_note:'')+(r.accounting_reference?' · '+r.accounting_reference:'')])row.append(el('td',v));
   const actions=el('td','');
   if(r.can_decide)actions.append(button('Approve',()=>choose(r,'approve')),button('Return',()=>choose(r,'return')));
   if(r.can_post)actions.append(button('Record Posting',()=>choose(r,'post')));
   row.append(actions);body.append(row);
  }
 }
 async function open(message=''){
  const id=++sequence,old=company.value;
  try{
   const result=await rpc('balance_adjustment_workspace',{});
   if(id!==sequence)return;
   directory=Array.isArray(result)?result:[];
   panel.hidden=!directory.length;company.replaceChildren(...directory.map(c=>new Option(c.name,c.id)));
   if(directory.some(c=>c.id===old))company.value=old;
   status.textContent=message;render();
  }catch(e){if(id===sequence&&!panel.hidden)status.textContent=e.message;}
 }
 form.elements.account.onchange=()=>{submissionId=null;form.elements.target.value='';sync();};
 form.elements.target.oninput=()=>{submissionId=null;sync();};
 form.elements.reason.oninput=form.elements.reference.oninput=form.elements.evidence_on.onchange=()=>{submissionId=null;};
 company.onchange=()=>{submissionId=null;form.reset();render();};
 form.onsubmit=async event=>{
  event.preventDefault();if(busy)return;const a=selected();if(!a||!form.reportValidity())return;
  const v=new FormData(form);const id=submissionId??=crypto.randomUUID(),c=company.value;busy=true;event.submitter.disabled=true;
  try{await rpc('balance_adjustment_submit',{p_id:id,p_company:c,p_account:a.id,p_expected:a.balance,p_target:v.get('target'),p_evidence_on:v.get('evidence_on'),p_reference:v.get('reference'),p_reason:v.get('reason')});
   submissionId=null;form.reset();await open('Adjustment submitted for independent Finance approval.');
  }catch(e){status.textContent=e.message;}
  finally{busy=false;event.submitter.disabled=false;}
 };
 df.onsubmit=async e=>{
  e.preventDefault();if(busy||!selection||!df.reportValidity())return;
  const {company:c,row:r,action:a}=selection,ref=df.elements.note.value.trim();busy=true;e.submitter.disabled=true;err.textContent='';
  try{
   if(a==='post')await rpc('balance_adjustment_post',{p_id:r.id,p_company:c,p_reference:ref});
   else await rpc('balance_adjustment_decide',{p_id:r.id,p_company:c,p_approve:a==='approve',p_note:ref||null});
   dialog.close();await open(a==='approve'?'Approved. Sent to Accounting.':a==='return'?'Returned; balance unchanged.':'External posting recorded.');
   if(a==='approve')void refreshBalances?.();
  }catch(e){err.textContent=e.message;}
  finally{busy=false;e.submitter.disabled=false;}
 };
 df.querySelector('[data-adj-cancel]').onclick=()=>{if(!busy)dialog.close();};
 dialog.addEventListener('cancel',e=>{if(busy)e.preventDefault();});
 panel.querySelector('[data-adj-refresh]').onclick=()=>void open();
 return {open,reset(){++sequence;directory=[];panel.hidden=true;company.replaceChildren();body.replaceChildren();status.textContent='';form.reset();submissionId=null;selection=null;if(dialog.open)dialog.close();}};
 };
})();