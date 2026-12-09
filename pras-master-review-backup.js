/* Scoped, existing master-data reviews only. No IBAN reveal or data-entry actions. */
window.createPrasMasterReviewBackup = ({root,rpc,confirmReviewIdentity}) => {
  const make = (tag,text) => {
    const e=document.createElement(tag);
    if(text!=null)e.textContent=text;
    return e;
  };
  const select = (text,values) => {
    const label=make('label',text+' ');
    const key=make('select');
    key.replaceChildren(...values.map(([id,name])=>new Option(name,id)));
    label.append(key);
    return [label,key];
  };
  const btn = text => {const e=make('button',text);e.type='button';return e;};
  const statuses={pending_treasury:'Treasury Review',pending_finance:'Finance Review',pending_executive:'Executive Approval'};
  const div=make('section');div.className='panel pras-panel';div.hidden=true;
  const title=make('h2','Act on Behalf · Beneficiary and Bank Reviews');
  const help=make('p','Complete an eligible existing review. Bank identifiers remain masked; a Treasury verification still requires the ordinary protected check.');
  help.className='muted';
  const [companyLabel,company]=select('Company',[]);
  const [kindLabel,kind]=select('Review queue',[['beneficiary','Beneficiary registrations'],['bank','Beneficiary bank accounts']]);
  const feedback=make('p');feedback.setAttribute('role','status');
  const tableWrap=make('div');tableWrap.className='table-wrap';tableWrap.tabIndex=0;tableWrap.setAttribute('aria-label','Backup review records');
  const table=make('table'), header=table.createTHead().insertRow();
  for(const name of ['Beneficiary','Reference','Bank / Masked Account','Document Expiry','Current Step','Actions']){
    const th=make('th',name);th.scope='col';header.append(th);
  }
  const tbody=table.createTBody();tableWrap.append(table);
  const controls=make('div');controls.className='pras-actions';
  const prev=btn('Previous'),next=btn('Next'),refresh=btn('Refresh');controls.append(prev,next,refresh);
  const dlg=make('dialog'),dialogTitle=make('h2','Act on Behalf');
  dialogTitle.id='pras-master-backup-dialog-title';dlg.setAttribute('aria-labelledby',dialogTitle.id);
  const context=make('p');context.className='muted';
  const form=make('form');form.className='pras-form';
  const [decisionLabel,decision]=select('Decision',[]);
  const reasonLabel=make('label','Reason '),reason=make('textarea');reason.required=true;reason.maxLength=1000;reason.rows=4;reasonLabel.append(reason);
  const codeLabel=make('label','Authenticator code '),code=make('input');code.type='text';code.inputMode='numeric';code.autocomplete='one-time-code';code.pattern='[0-9]{6}';code.required=true;codeLabel.append(code);
  const formFeedback=make('p');formFeedback.setAttribute('role','alert');
  const formActions=make('div');formActions.className='pras-actions';
  const close=btn('Close'),confirm=btn('Confirm');confirm.type='submit';formActions.append(close,confirm);
  form.append(decisionLabel,reasonLabel,codeLabel,formFeedback,formActions);
  dlg.append(dialogTitle,context,form);
  const historyDialog=make('dialog'),historyTitle=make('h2','Act on Behalf History');
  historyTitle.id='pras-master-backup-history-title';historyDialog.setAttribute('aria-labelledby',historyTitle.id);
  const historyStatus=make('p');historyStatus.setAttribute('role','status');
  const historyList=make('ul'),closeHistory=btn('Close');
  closeHistory.onclick=()=>historyDialog.close();
  historyDialog.append(historyTitle,historyStatus,historyList,closeHistory);
  div.append(title,help,companyLabel,kindLabel,controls,feedback,tableWrap,dlg,historyDialog);
  root.append(div);

  let page=0, generation=0, queueFetch=0, historyFetch=0, busy=false, entry=null;
  const detail=r=>[r.beneficiary,r.reference,r.bank_name,r.masked_account,r.currency].filter(Boolean).join(' · ');
  const profile=()=>{
    const rowCompany=company.value,rowKind=kind.value;
    return {same:()=>!div.hidden&&company.value===rowCompany&&kind.value===rowKind,
      company:rowCompany, kind:rowKind, generation};
  };
  function reset(){
    generation++;queueFetch++;historyFetch++;entry=null;div.hidden=true;company.replaceChildren();
    tbody.replaceChildren();historyList.replaceChildren();feedback.textContent='';
    if(dlg.open)dlg.close();
    if(historyDialog.open)historyDialog.close();
  }
  const isCurrent=p=>p.generation===generation&&p.same();
  async function readHistory(r){
    const p=profile(),seq=++historyFetch;historyList.replaceChildren();
    historyStatus.textContent='Loading · '+detail(r);historyDialog.showModal();
    try{
      const result=await rpc('master_review_backup_history',{p_company:p.company,p_kind:p.kind,p_id:r.id});
      if(!isCurrent(p)||!historyDialog.open||seq!==historyFetch)return;
      historyStatus.textContent=detail(r)+(result.length?'':' · No backup actions recorded.');
      for(const event of result){
        const time=new Date(event.occurred_at).toLocaleString('en-SA',{timeZone:'Asia/Riyadh'});
        historyList.append(make('li',time+' (Riyadh) · '+event.actor+' on behalf of '+event.prior_role+' · '+event.decision+': '+event.reason));
      }
    }catch(error){if(isCurrent(p)&&historyDialog.open&&seq===historyFetch)historyStatus.textContent=error.message;}
  }
  function open(r){
    if(busy)return;
    const nextStage={pending_treasury:'Verify and send to Finance',pending_finance:kind.value==='bank'?'Send to Executive approval':'Approve beneficiary',pending_executive:'Approve bank account'};
    entry={r,p:profile()};form.reset();formFeedback.textContent='';
    context.textContent=detail(r)+' · '+statuses[r.stage];
    decision.replaceChildren(...(r.may_advance?[new Option(nextStage[r.stage],'advance')]:[]),new Option('Return for correction','return'));
    if(!r.may_advance)formFeedback.textContent='Only Return is available. The ordinary verification or document checks have not been completed.';
    dlg.showModal();reason.focus();
  }
  async function reload(newPage=page,keepMessage=false){
    const p=profile(),seq=++queueFetch;
    if(!p.company||div.hidden)return;
    try{
      const result=await rpc('master_review_backup_queue',{p_company:p.company,p_kind:p.kind,p_page:newPage});
      if(!isCurrent(p)||seq!==queueFetch)return;
      if(!result.length&&newPage>0)return reload(newPage-1,keepMessage);
      page=newPage;tbody.replaceChildren();
      for(const r of result.slice(0,25)){
        const row=tbody.insertRow();
        for(const value of [r.beneficiary,r.reference,r.bank_name?[r.bank_name,r.masked_account,r.currency].filter(Boolean).join(' · '):'—',
          r.document_expiry||'—',statuses[r.stage]||r.stage])row.insertCell().textContent=value;
        const actions=row.insertCell(),onBehalf=btn('Act on Behalf'),history=btn('History');
        onBehalf.onclick=()=>open(r);history.onclick=()=>void readHistory(r);
        actions.append(onBehalf,history);
      }
      tableWrap.hidden=!tbody.children.length;
      prev.hidden=page===0;next.hidden=result.length<26;
      if(!keepMessage)feedback.textContent=result.length?'':'No eligible reviews in this queue.';
    }catch(error){if(isCurrent(p)&&seq===queueFetch)feedback.textContent=error.message;}
  }
  async function initialize(){
    const id=generation;
    try{
      const companies=await rpc('master_review_backup_companies');
      if(id!==generation||!companies.length)return;
      company.replaceChildren(...companies.map(x=>new Option(x.label,x.id)));
      div.hidden=false;void reload(0);
    }catch{ /* Database can be published independently; normal workflows remain usable. */ }
  }
  const switchQueue=()=>{tbody.replaceChildren();tableWrap.hidden=true;if(historyDialog.open)historyDialog.close();void reload(0);};
  company.onchange=kind.onchange=switchQueue;
  prev.onclick=()=>{if(page>0)void reload(page-1);};next.onclick=()=>void reload(page+1);refresh.onclick=()=>void reload();
  close.onclick=()=>{if(!busy)dlg.close();};dlg.oncancel=e=>{if(busy)e.preventDefault();};
  form.onsubmit=async e=>{
    e.preventDefault();if(!entry||busy)return;
    const why=reason.value.trim(),chosen=decision.value,{r,p}=entry;
    if(!why){formFeedback.textContent='Enter your reason.';return;}
    busy=true;confirm.disabled=close.disabled=true;formFeedback.textContent='Verifying and saving…';
    try{
      await confirmReviewIdentity(code.value);
      if(!isCurrent(p))return;
      await rpc('master_review_backup_act',{p_company:p.company,p_kind:p.kind,p_id:r.id,p_version:r.version,p_decision:chosen,p_reason:why});
      if(!isCurrent(p))return;
      dlg.close();feedback.textContent='Review recorded under your name on behalf of the assigned role.';void reload(page,true);
      void readHistory(r);
    }catch(error){if(isCurrent(p))formFeedback.textContent=error.message;}
    finally{busy=false;confirm.disabled=close.disabled=false;code.value='';}
  };
  return {initialize,reset};
};
