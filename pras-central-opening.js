(() => {
 window.createPrasCentralOpening=({rpc})=>{
  const panel=document.getElementById('pras-central-opening');
  if(!panel)return {open(){},reset(){}};
  const list=panel.querySelector('tbody'),company=panel.querySelector('[data-opening-company]'),status=panel.querySelector('[role="status"]');
  const modal=document.getElementById('pras-opening-dialog'),form=modal.querySelector('form'),error=modal.querySelector('[role="status"]');
  let directory=[],selected=null,busy=false,sequence=0;
  const el=(tag,text)=>{const x=document.createElement(tag);x.textContent=text;return x};
  const button=(label,fn)=>{const b=el('button',label);b.type='button';b.onclick=fn;return b};
  const balances=document.getElementById('pras-current-balances');
  const balanceCompany=balances.querySelector('[data-balance-company]'),balanceBody=balances.querySelector('tbody'),balanceStatus=balances.querySelector('[role="status"]');
  let balanceData=[],balanceSequence=0;
  function renderBalances(){
   const c=balanceData.find(x=>x.id===balanceCompany.value);balanceBody.replaceChildren();
   for(const a of c?.accounts||[]){
    const row=el('tr','');
    const amount=v=>v==null?'—':money(v);
    for(const val of [a.label,a.type==='cash'?'Cash Box':'Bank Account',a.status==='active'?'Active':a.status==='defined'?'Opening balance not submitted':a.status==='pending_finance'?'Awaiting opening approval':a.status==='returned'?'Opening balance returned':a.status,amount(a.balance_sar),amount(a.reserved_sar),amount(a.available_sar)])
     row.append(el('td',val));
    balanceBody.append(row);
   }
   if(!c?.accounts?.length)balanceStatus.textContent='No accounts defined for this company.';
   else balanceStatus.textContent='Current amounts are shown only for active, approved accounts.';
  }
  async function openBalances(){
   const current=++balanceSequence,old=balanceCompany.value;
   try{
    const r=await rpc('central_current_balances',{});
    if(current!==balanceSequence)return;
    balanceData=Array.isArray(r)?r:[];
    balances.hidden=!balanceData.length;
    balanceCompany.replaceChildren(...balanceData.map(x=>new Option(x.name,x.id)));
    if(balanceData.some(x=>x.id===old))balanceCompany.value=old;
    renderBalances();return true;
   }catch(e){if(current===balanceSequence){balanceData=[];balanceBody.replaceChildren();balanceCompany.replaceChildren();balanceStatus.textContent=e.message;}return false;}
  }
  balances.querySelector('[data-balance-refresh]').onclick=()=>void openBalances();
  balanceCompany.onchange=renderBalances;
  const messages={submit:'Opening balance sent to Finance.',approve:'Opening balance approved.',return:'Opening balance returned to the submitting role.',reject:'Opening balance rejected.'};
  const money=x=>new Intl.NumberFormat('en-SA',{style:'currency',currency:'SAR'}).format(x);
  function render(){
   list.replaceChildren();
   const c=directory.find(c=>c.id===company.value);
   if(!c?.accounts?.length){const r=el('tr',''),td=el('td','No opening balances need action.');td.colSpan=8;r.append(td);list.append(r);return;}
   for(const a of c.accounts){
    const r=el('tr',''),actions=el('td','');
    const amt=v=>v==null?'—':money(v);
    for(const v of [a.label,a.type==='cash'?'Cash Box':(a.bank_name||'Not entered'),a.type==='cash'?'—':(a.account_number||'Not entered'),a.opening_on||'Not entered',amt(a.opening_sar),amt(a.minimum_sar),[a.evidence||'',a.return_reason||'',a.status].filter(Boolean).join(' · ')])r.append(el('td',v));
    if(a.can_submit===true){if(a.type==='bank'&&(!a.bank_name||!a.account_number))actions.append(el('span','Complete bank definition in Treasury first.'));else actions.append(button(a.status==='rejected'?'Submit New Opening Balance':'Submit Opening Balance',()=>dialog(c,a,'submit')));}
    if(a.status==='pending_finance'&&a.can_decide){
     if(a.opening_on&&(a.type==='cash'||a.bank_name&&a.account_number))actions.append(button('Approve Opening Balance',()=>dialog(c,a,'approve')));
     actions.append(button('Return Opening Balance',()=>dialog(c,a,'return')),button('Reject Opening Balance',()=>dialog(c,a,'reject')));
    }
    r.append(actions);list.append(r);
   }
  }
  async function open(message=''){
   const current=++sequence, oldCompany=company.value;
   const balancesLoaded=await openBalances();
   if(current!==sequence)return false;
   try{
    const result=await rpc('central_opening_worklist',{});
    if(current!==sequence)return;
    directory=Array.isArray(result)?result:[];
    panel.hidden=!directory.length;
    company.replaceChildren(...directory.map(x=>new Option(x.name,x.id)));
    if(directory.some(x=>x.id===oldCompany))company.value=oldCompany;
    render();status.textContent=message;return balancesLoaded===true;
   }catch(e){if(current===sequence&&!panel.hidden)status.textContent=e.message;return false;}
  }
  function dialog(c,a,action){
   selected={c,a,action};form.reset();error.textContent='';
   form.querySelector('h2').textContent={submit:'Submit Opening Balance',approve:'Approve Opening Balance',return:'Return Opening Balance',reject:'Reject Opening Balance'}[action];
   form.querySelector('[data-opening-label]').textContent=a.label+(action==='submit'?'':' · '+money(a.opening_sar)+' · Opening date: '+(a.opening_on||'Missing')+' · Evidence: '+a.evidence);
   if(action==='submit'){for(const [key,value] of Object.entries({bank_name:a.bank_name,account_number:a.account_number,opening_on:a.opening_on,opening:a.opening_sar,minimum:a.minimum_sar,evidence:a.evidence})){if(form.elements[key])form.elements[key].value=value??'';}}
   for(const field of ['bank_name','account_number','opening_on','opening','minimum','evidence','note']){
    const control=form.elements[field],show=field==='note'?action!=='submit':action==='submit'&&(!['bank_name','account_number'].includes(field)||a.type==='bank');
    if(!control){status.textContent='Refresh the workspace to load the updated opening balance form.';return;}
    control.closest('label').hidden=!show;control.disabled=!show;
    if(['bank_name','account_number'].includes(field))control.readOnly=true;
    control.required=show&&(field!=='note'||action==='return'||action==='reject');
   }
   modal.showModal();
  }
  form.onsubmit=async e=>{
   e.preventDefault();if(!selected||busy)return;
   const {c,a,action}=selected;
   const values=new FormData(form);const args={p_company:c.id,p_id:a.id};busy=true;
   form.querySelector('[type=submit]').disabled=true;error.textContent='';
   try{
    if(action==='submit')await rpc('central_submit_opening',{...args,p_opening:values.get('opening'),p_minimum:values.get('minimum'),p_evidence:values.get('evidence'),p_opening_on:values.get('opening_on'),p_bank_name:values.get('bank_name'),p_account_number:values.get('account_number')});
    else if(action==='reject')await rpc('central_reject_opening',{...args,p_note:values.get('note')});
    else await rpc('central_decide_opening',{...args,p_approve:action==='approve',p_note:values.get('note')||null});
    modal.close();await open(messages[action]);
   }catch(e){error.textContent=e.message;}
   finally{busy=false;form.querySelector('[type=submit]').disabled=false;}
  };
  panel.querySelector('[data-opening-refresh]').onclick=()=>void open();
  company.onchange=render;
  modal.querySelector('[data-opening-close]').onclick=()=>{if(!busy)modal.close();};
  modal.addEventListener('cancel',e=>{if(busy)e.preventDefault();});
  modal.addEventListener('close',()=>{selected=null;form.reset();error.textContent='';});
  return {open,reset(){++balanceSequence;balanceData=[];balances.hidden=true;balanceBody.replaceChildren();balanceCompany.replaceChildren();balanceStatus.textContent='';++sequence;directory=[];panel.hidden=true;list.replaceChildren();status.textContent='';if(modal.open)modal.close();}};
 };
})();
