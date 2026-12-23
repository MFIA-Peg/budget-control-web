(() => {
 window.createPrasBalanceAdjustments=({rpc,refreshBalances})=>{
 const panel=document.getElementById('pras-balance-adjustments');
 if(!panel)return {open(){},reset(){}};
 const form=panel.querySelector('[data-adj-form]'),company=panel.querySelector('[data-adj-company]'),body=panel.querySelector('tbody'),status=panel.querySelector('[role=status]');
 const dialog=panel.querySelector('[data-adj-dialog]'),df=dialog.querySelector('form'),err=df.querySelector('[role=status]');
 let directory=[],sequence=0,active=true,busy=false,selection=null,submissionId=null,urls=[],quote=null,quoteSeq=0,pageSeq=0,page=0,cursors=[null],after=null,query='',state='all';
 const search=document.createElement('form');search.className='pras-form';search.setAttribute('role','search');search.innerHTML='<div class="pras-form-row"><label>Find adjustments <input name="query" type="search" maxlength="150" placeholder="Evidence or posting reference"></label><label>Status <select name="state"><option value="all">All visible statuses</option><option value="pending_finance">Pending Finance</option><option value="returned">Returned</option><option value="accounting_queue">Pending Accounting</option><option value="posted">Posted</option></select></label><button type="submit">Search</button></div>';
 const table=body.closest('table'),wrap=table.parentElement;wrap.before(search);
 const nav=document.createElement('div'),prev=document.createElement('button'),next=document.createElement('button');nav.className='pras-actions';prev.type=next.type='button';prev.textContent='Previous';next.textContent='Next';prev.hidden=next.hidden=true;nav.append(prev,next);wrap.after(nav);
 const revoke=()=>{for(const u of urls)URL.revokeObjectURL(u);urls=[];};
 const readFile=file=>new Promise((resolve,reject)=>{const r=new FileReader();r.onload=()=>resolve({name:file.name,mime:file.type,content:String(r.result).split(',')[1]});r.onerror=()=>reject(new Error('Could not read attachment.'));r.readAsDataURL(file);});
 async function showEvidence(r,cell,btn){
  btn.disabled=true;const expected=company.value;
  try{const files=await rpc('balance_adjustment_evidence',{p_id:r.id,p_company:expected});if(company.value!==expected||!cell.isConnected)return;
   for(const f of files){const bytes=Uint8Array.from(atob(f.content),x=>x.charCodeAt(0));const u=URL.createObjectURL(new Blob([bytes],{type:f.mime}));urls.push(u);const link=el('a','Open '+f.name);link.href=u;link.target='_blank';link.rel='noopener noreferrer';cell.append(el('br',''),link);}
  }catch(e){status.textContent=e.message;btn.disabled=false;}
 }
 const el=(tag,v)=>{const x=document.createElement(tag);x.textContent=v??'';return x};
 const num=new Intl.NumberFormat('en-SA',{minimumFractionDigits:2,maximumFractionDigits:2});
 const current=()=>directory.find(c=>c.id===company.value);
 const selected=()=>current()?.accounts?.find(a=>a.id===form.elements.account.value);
 const sync=()=>{form.elements.before.value=quote?.balance??'';const b=form.elements.target.value;form.elements.delta.value=quote&&b!==''?num.format(Number(b)-Number(quote.balance)):'';};
 async function quoteDate(){
  const n=++quoteSeq,a=selected(),c=company.value,date=form.elements.adjustment_on.value;quote=null;sync();
  form.elements.adjustment_on.min=a?.opening_on??'';
  if(!active||!a||!date||form.hidden)return;
  status.textContent='Loading recorded balance for Adjustment Date…';
  try{const data=await rpc('balance_adjustment_quote',{p_company:c,p_account:a.id,p_adjustment_on:date});
   if(n!==quoteSeq)return;quote={...data,account:a.id,company:c,date};sync();status.textContent='';
  }catch(e){if(n===quoteSeq)status.textContent=e.message;}
 }
 function button(text,fn){const b=el('button',text);b.type='button';b.onclick=fn;return b;}
 function choose(r,a){
  selection={company:company.value,row:r,action:a};df.reset();err.textContent='';
  df.querySelector('h3').textContent={approve:'Approve Balance Adjustment',return:'Return Adjustment',post:'Record External Accounting Posting'}[a];
  df.querySelector('[data-adj-detail]').textContent=r.label+' · Adjustment Date: '+(r.adjustment_on||'Missing / legacy')+' · '+num.format(r.balance_before)+' → '+num.format(r.target_sar)+' SAR; Difference: '+num.format(r.delta_sar)+' SAR';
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
  void quoteDate();
 }
 function renderRows(rows){
  revoke();body.replaceChildren();
  for(const r of rows){
   const row=el('tr','');for(const v of [r.label,r.adjustment_on||'Legacy',num.format(r.balance_before),num.format(r.target_sar),num.format(r.delta_sar),[r.evidence_on,r.evidence_reference,r.reason].join(' · '),r.approved_at?new Intl.DateTimeFormat('en-CA',{timeZone:'Asia/Riyadh',year:'numeric',month:'2-digit',day:'2-digit'}).format(new Date(r.approved_at)):'—',r.status.replaceAll('_',' ')+(r.decision_note?' · '+r.decision_note:'')+(r.accounting_reference?' · '+r.accounting_reference:'')])row.append(el('td',v));
   const actions=el('td','');
   if(r.attachment_count>0){const preview=button('Supporting Documents ('+r.attachment_count+')',()=>void showEvidence(r,actions,preview));actions.append(preview);}
   if(r.can_decide){if(r.adjustment_on)actions.append(button('Approve',()=>choose(r,'approve')));actions.append(button('Return',()=>choose(r,'return')));}
   if(r.can_post)actions.append(button('Record Posting',()=>choose(r,'post')));
   row.append(actions);body.append(row);
  }
 }
 async function loadPage(target=0,message=''){
  const c=company.value,token=++pageSeq;prev.hidden=next.hidden=true;revoke();body.replaceChildren();
  if(!active||!c)return true;
  status.textContent='Loading balance adjustments…';
  const cursor=cursors[target]||null;
  try{
   const rows=await rpc('balance_adjustment_page',{p_company:c,p_query:query||null,p_state:state,p_before_at:cursor?.created_at||null,p_before_id:cursor?.id||null});
   if(token!==pageSeq||c!==company.value)return;
   if(!Array.isArray(rows)||rows.length>26)throw Error('Invalid adjustment page.');
   page=target;after=rows.length>25?rows[24]:null;renderRows(rows.slice(0,25));
   prev.hidden=page===0;next.hidden=!after;status.textContent=message||(rows.length?'Page '+(page+1):'No matching balance adjustments.');return true;
  }catch(e){if(token===pageSeq){status.textContent=e.message;prev.hidden=page===0;}return false;}
 }
 function resetFilters(){query='';state='all';page=0;cursors=[null];after=null;search.reset();}
 search.onsubmit=e=>{e.preventDefault();query=search.elements.query.value.trim();state=search.elements.state.value;page=0;cursors=[null];after=null;void loadPage();};
 prev.onclick=()=>{if(page>0)void loadPage(page-1);};
 next.onclick=()=>{if(after){cursors=cursors.slice(0,page+1);cursors.push({created_at:after.created_at,id:after.id});void loadPage(page+1);}};
 async function open(message='',{defer=false}={}){
  active=!defer;
  const id=++sequence,old=company.value;
  try{
   const result=await rpc('balance_adjustment_directory',{});
   if(id!==sequence)return;
   if(!Array.isArray(result))throw Error('Could not load balance adjustment directory.');
   directory=result;
   panel.hidden=!directory.length;company.replaceChildren(...directory.map(c=>new Option(c.name,c.id)));
   if(directory.some(c=>c.id===old))company.value=old;
   if(old!==company.value)resetFilters();else{page=0;cursors=[null];after=null;}
   status.textContent=message;render();if(!active||!directory.length)return true;
   return await loadPage(0,message);
  }catch(e){if(id===sequence&&!panel.hidden)status.textContent=e.message;return false;}
 }
 form.elements.account.onchange=()=>{submissionId=null;form.elements.target.value='';void quoteDate();};
 form.elements.adjustment_on.onchange=()=>{submissionId=null;void quoteDate();};
 form.elements.target.oninput=()=>{submissionId=null;sync();};
 form.elements.reason.oninput=form.elements.reference.oninput=form.elements.evidence_on.onchange=form.elements.documents.onchange=()=>{submissionId=null;};
 company.onchange=()=>{submissionId=null;form.reset();resetFilters();render();void loadPage();};
 form.onsubmit=async event=>{
  event.preventDefault();if(busy)return;const a=selected();if(!a||!form.reportValidity())return;
  if(!quote||quote.account!==a.id||quote.company!==company.value||quote.date!==form.elements.adjustment_on.value){status.textContent='Select Adjustment Date and wait for the recorded balance.';return;}
  const v=new FormData(form);const id=submissionId??=crypto.randomUUID(),c=company.value;busy=true;event.submitter.disabled=true;
  try{const chosen=Array.from(form.elements.documents.files);if(chosen.length<1||chosen.length>3||chosen.some(f=>f.size>2097152)||chosen.reduce((n,f)=>n+f.size,0)>5242880)throw new Error('Attach 1–3 supporting documents, max 2 MB each / 5 MB total.');const p_files=await Promise.all(chosen.map(readFile));await rpc('balance_adjustment_submit',{p_files,p_id:id,p_company:c,p_account:a.id,p_expected:quote.balance,p_adjustment_on:v.get('adjustment_on'),p_target:v.get('target'),p_evidence_on:v.get('evidence_on'),p_reference:v.get('reference'),p_reason:v.get('reason')});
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
 function activate(value){if(active===value)return;active=value;if(!value){++quoteSeq;++pageSeq;return;}if(directory.length&&!panel.hidden){render();void loadPage(0);}}
 return {open,activate,reset(){active=false;revoke();++sequence;++quoteSeq;++pageSeq;resetFilters();prev.hidden=next.hidden=true;quote=null;directory=[];panel.hidden=true;company.replaceChildren();body.replaceChildren();status.textContent='';form.reset();submissionId=null;selection=null;if(dialog.open)dialog.close();}};
 };
})();