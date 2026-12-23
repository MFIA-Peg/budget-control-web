window.createPrasCashFunding = ({rpc,mode='both'}) => {
  const op=document.getElementById('pras-cash-funding'), setup=document.getElementById('pras-cash-funding-setup');
  const company=op.querySelector('[data-funding-company]'), start=op.querySelector('form'), records=op.querySelector('ul');
  const holder=setup.querySelector('form');
  const projectPicker=window.createPrasPagedProjectPicker({select:start.elements.project,rpc,kind:'cash-funding',
    language:()=>document.querySelector('#pras-heading')?.lang||'en',
    source:(scope,term,cursor)=>rpc('native_cash_funding_projects_page',{p_company:scope.company,p_department:scope.department,
      p_search:term,p_after_name:cursor?.name??null,p_after_id:cursor?.id??null,p_limit:50})
  });
  const selectors=(select,items,keep=select.value)=>{
    select.replaceChildren(new Option('Select…',''), ...items.map(item=>new Option(item.label,item.id)));
    if(items.some(item=>item.id===keep))select.value=keep;
    else if(items.length===1)select.value=items[0].id;
  };
  const routeNames={bank:'Bank to cash box',cash_transfer:'Cash box to cash box',outside_receipt:'External cash receipt'};
  const actionNames={manager_review:'Approve department request',accounting_check:'Check request',
    finance_initial:'Approve funding request',bank_instruction:'Record bank instruction',finance_match:'Match on bank platform',
    final_approve:'Approve',bank_proof:'Attach bank payment evidence',bank_void:'Record bank non-execution',finance_cash_transfer:'Approve internal transfer',
    finance_receipt:'Approve cash receipt',return:'Return',accounting_post:'Record external accounting entry'};
  const fileTypes=new Set(['application/pdf','image/png','image/jpeg']);
  const cashKinds=new Set(['cash','cash_box','cashbox']),bankKinds=new Set(['bank','bank_account']);
  let directory=[],revision=0,busy=false,queueActive=true,queueRevision=0,queuePage=0,queueQuery='',batchRevision=0,batchTimer;
  const batchCache=new Map();
  const queueFilters=document.createElement('form');queueFilters.setAttribute('role','search');
  const queueSearch=document.createElement('input'),queueLabel=document.createElement('label'),queueApply=document.createElement('button');
  queueSearch.type='search';queueSearch.maxLength=150;queueSearch.placeholder='Reference or beneficiary';queueLabel.append('Search cash funding ',queueSearch);
  queueApply.textContent='Search';queueApply.type='submit';queueFilters.append(queueLabel,queueApply);records.before(queueFilters);
  const queueNavigation=document.createElement('div'),queuePrev=document.createElement('button'),queueNext=document.createElement('button');
  queueNavigation.className='pras-actions';queuePrev.type=queueNext.type='button';queuePrev.textContent='Previous';queueNext.textContent='Next';queuePrev.hidden=queueNext.hidden=true;queueNavigation.append(queuePrev,queueNext);records.after(queueNavigation);
  const current=()=>directory.find(x=>x.id===company.value);
  const fundingCompanies=()=>directory.filter(x=>x.can_bank||x.can_finance||x.can_cash||x.can_accounting||x.can_treasury||x.can_final||x.can_manager);
  const setupCompanies=()=>directory.filter(x=>x.can_admin);
  const label=(parent,title,control)=>{const node=document.createElement('label');node.append(title+' ',control);parent.append(node);};
  const setStatus=(panel,msg)=>{panel.querySelector('[data-funding-status]').textContent=msg;};
  const clean=value=>String(value??'').trim()||null;
  const selectRoutes=c=>Object.entries(routeNames).filter(([id])=>id==='outside_receipt'?c.can_treasury:c.can_cash).map(([id,label])=>({id,label}));
  function startChoices() {
    const c=current(),f=start.elements;
    const route=f.route.value;
    const acts=c?.accounts||[];
    const external=route==='outside_receipt', transfer=route==='cash_transfer';
    f.payer.required=external;f.payer.disabled=!external;
    start.querySelector('[data-funding-payer]').hidden=!external;
    f.proof.required=external||transfer;f.proof.disabled=!f.proof.required;
    start.querySelector('[data-funding-start-proof]').hidden=!f.proof.required;
    f.batch.required=transfer;f.batch.disabled=!transfer;f.batch_query.disabled=!transfer;
    start.querySelector('[data-funding-batch]').hidden=!transfer;
    selectors(f.batch,(batchCache.get(c?.id)||[]).map(x=>({id:x.id,label:x.name})));
    selectors(f.department,(c?.departments||[]).map(x=>({id:String(x.id),label:x.name})));
    const projectScope=!transfer&&c?.departments?.some(d=>String(d.id)===f.department.value)
      ? {company:c.id,department:f.department.value} : null;
    projectPicker.configure(projectScope,'No project');

    f.source.required=!external;
    f.source.disabled=external;
    start.querySelector('[data-funding-source]').hidden=external;
    selectors(f.source,external?[]:acts.filter(a=>route==='bank'?bankKinds.has(a.kind):cashKinds.has(a.kind)&&a.mine===true));
    selectors(f.destination,acts.filter(a=>cashKinds.has(a.kind)&&a.id!==f.source.value&&(route!=='bank'||a.mine===true)));
    f.reference.required=true;
    f.reference.maxLength=120;
    f.department.required=!transfer; f.department.disabled=transfer;
    start.querySelector('[type=submit]').disabled=!route||(!transfer&&!f.department.value)||!f.destination.value||(transfer&&!f.batch.value)||(!external&&!f.source.value);
  }
  function render() {
    const opCompanies=fundingCompanies(), adminCompanies=setupCompanies();
    op.hidden=mode==='setup'||!opCompanies.length;
    setup.hidden=mode==='operational'||!adminCompanies.length;
    if(!op.hidden){
      selectors(company,opCompanies.map(x=>({id:x.id,label:x.name})));
      const c=current();
      start.hidden=!c||!selectRoutes(c).length;
      selectors(start.elements.route,c?selectRoutes(c):[]);
      startChoices();
      if(queueActive&&c&&start.elements.route.value==='cash_transfer'&&!batchCache.has(c.id))void loadBatchOptions();
      records.replaceChildren();queuePrev.hidden=queueNext.hidden=true;
    }
    if(!setup.hidden){
      selectors(holder.elements.company,adminCompanies.map(x=>({id:x.id,label:x.name})));
      holderChoices();
    }
  }
  function holderChoices(){
    const f=holder.elements,c=setupCompanies().find(x=>x.id===f.company.value);
    selectors(f.account,(c?.accounts||[]).filter(a=>cashKinds.has(a.kind)));
    const chosen=(c?.accounts||[]).find(x=>x.id===f.account.value);
    selectors(f.holder,(c?.holders||[]).map(x=>({id:x.id,label:x.name})),chosen?.holder_id||'');
    holder.querySelector('[type=submit]').disabled=!c||!f.account.value||!f.holder.value;
  }
  const fileData=file=>new Promise((resolve,reject)=>{const reader=new FileReader();reader.onload=()=>resolve(String(reader.result).split(',')[1]);reader.onerror=reject;reader.readAsDataURL(file);});
  async function proofFields(file,required){
    if(required&&(!file||!file.size||file.size>2*1024*1024||!fileTypes.has(file.type)))throw Error('Choose a PDF, PNG or JPEG document up to 2 MiB.');
    return {p_proof_name:file?.name??null,p_proof_mime:file?.type??null,p_proof_base64:file?await fileData(file):null};
  }
  function recordNode(row){
    const li=document.createElement('li'),p=document.createElement('p');
    p.textContent=[routeNames[row.route]||row.route,row.status.replaceAll('_',' '),row.amount_sar+' SAR',row.source_label,row.destination_label,row.reference,row.source_description,row.beneficiary,row.bank_reference,row.proof_reference,row.accounting_reference].filter(Boolean).join(' · ');
    li.append(p);
    if(row.has_proof){
      const proof=document.createElement('button');proof.type='button';proof.textContent='Open signed receipt';
      proof.onclick=async()=>{
        const tab=window.open('about:blank','_blank');if(!tab){setStatus(op,'Allow a new tab to view the receipt.');return;}
        tab.opener=null;
        try{
          const f=await rpc('native_cash_funding_proof',{p_id:row.id});
          if(!fileTypes.has(f.mime))throw Error('Invalid proof type');
          const blob=new Blob([Uint8Array.from(atob(f.content),c=>c.charCodeAt(0))],{type:f.mime});
          const url=URL.createObjectURL(blob);
          tab.location.replace(url);setTimeout(()=>URL.revokeObjectURL(url),60000);
        }catch{tab.close();setStatus(op,'Could not open the receipt.');}
      };
      li.append(proof);
    }
    for(const code of (row.actions||[]).filter(code=>Object.hasOwn(actionNames,code))){
      const form=document.createElement('form');form.className='pras-form';
      let ref,note,proof,beneficiary;
      if(['bank_instruction','bank_proof','bank_void','accounting_post'].includes(code)){ref=document.createElement('input');ref.required=true;ref.maxLength=150;label(form,code==='accounting_post'?'External accounting entry reference':['bank_proof','bank_void'].includes(code)?'Bank evidence reference':'Bank reference',ref);}
      if(code==='bank_instruction'){beneficiary=document.createElement('input');beneficiary.required=true;beneficiary.maxLength=150;label(form,'Beneficiary name',beneficiary);}
      if(['return','accounting_check','bank_void'].includes(code)){note=document.createElement('textarea');note.required=true;note.maxLength=1000;label(form,code==='return'?'Return reason':code==='bank_void'?'How was bank non-execution confirmed?':'Balance and prior advances checked',note);}
      if(['bank_proof','bank_void'].includes(code)){proof=document.createElement('input');proof.type='file';proof.required=true;proof.accept=[...fileTypes].join(',');label(form,'Bank evidence (PDF, PNG or JPEG, up to 2 MiB)',proof);}
      const submit=document.createElement('button');submit.type='submit';submit.textContent=actionNames[code];form.append(submit);li.append(form);
      form.onsubmit=e=>{
        e.preventDefault();
        void mutate(op,submit,async()=>{
          if([ref,note,beneficiary].some(field=>field&&!clean(field.value)))throw Error('Complete the required fields.');
          return rpc('native_cash_funding_action',{p_id:row.id,p_version:row.version,p_action:code,p_bank_ref:clean(ref?.value),p_note:clean(note?.value),
            p_beneficiary:clean(beneficiary?.value),...await proofFields(proof?.files[0],!!proof)});
        });
      };
    }
    return li;
  }
  async function loadBatchOptions(){
    const c=current(),f=start.elements,token=++batchRevision,msg=start.querySelector('[data-batch-picker-status]');
    if(!queueActive||!c||f.route.value!=='cash_transfer')return;
    msg.textContent='Searching…';
    try{
      const rows=await rpc('native_cash_funding_batches',{p_company:c.id,p_query:f.batch_query.value.trim(),p_id:null});
      if(token!==batchRevision||current()?.id!==c.id||f.route.value!=='cash_transfer')return;
      if(!Array.isArray(rows)||rows.length>26)throw Error('Invalid batch results.');
      const selected=(batchCache.get(c.id)||[]).find(x=>x.id===f.batch.value);
      const available=rows.slice(0,25);if(selected&&!available.some(x=>x.id===selected.id))available.unshift(selected);
      batchCache.set(c.id,available);startChoices();msg.textContent=rows.length>25?'First 25 results; refine your search.':rows.length?'':'No matching saved batches.';
    }catch(error){if(token===batchRevision)msg.textContent=error.message;}
  }
  start.elements.batch_query.oninput=()=>{clearTimeout(batchTimer);batchTimer=setTimeout(()=>void loadBatchOptions(),250);};
  async function loadFundingRows(target=0){
    const c=current(),token=++queueRevision;
    queuePrev.hidden=queueNext.hidden=true;records.replaceChildren();
    if(!queueActive||!c||op.hidden)return;
    setStatus(op,'Loading cash funding…');
    try{
      const rows=await rpc('native_cash_funding_page',{p_company:c.id,p_page:target,p_query:queueQuery||null});
      if(token!==queueRevision)return;
      if(!Array.isArray(rows)||rows.length>26)throw Error('Invalid cash funding page.');
      queuePage=target;records.replaceChildren(...rows.slice(0,25).map(recordNode));
      queuePrev.hidden=target===0;queueNext.hidden=rows.length<=25;
      setStatus(op,rows.length?'Page '+(target+1):'No matching cash funding records.');
    }catch(error){if(token===queueRevision){setStatus(op,error.message);queuePrev.hidden=queuePage===0;}}
  }
  queueFilters.onsubmit=e=>{e.preventDefault();queueQuery=queueSearch.value.trim();void loadFundingRows(0);};
  queuePrev.onclick=()=>{if(queuePage>0)void loadFundingRows(queuePage-1);};
  queueNext.onclick=()=>void loadFundingRows(queuePage+1);
  async function open({defer=false}={}) {
    queueActive=!defer;
    const id=++revision;
    try{
      const result=await rpc('native_cash_funding_directory_compact');
      if(id!==revision)return;
      directory=Array.isArray(result?.companies)?result.companies:[];
      render();if(queueActive)await loadFundingRows();return directory;
    }catch(error){if(id===revision){directory=[];render();setStatus(op,'Could not load cash funding.');setStatus(setup,'Could not load cash box holders.');}}
  }
  async function mutate(panel,button,send){
    if(busy)return;
    busy=true;button.disabled=true;
    const id=revision;
    setStatus(panel,'Saving…');
    try{
      await send();
      if(id===revision){await open();setStatus(panel,'Saved.');}
    }catch(error){if(id===revision)setStatus(panel,error.message||'Could not save. Reload to check the current status.');}
    finally{busy=false;button.disabled=false;}
  }
  company.onchange=()=>{++batchRevision;queuePage=0;queueQuery='';queueSearch.value='';start.elements.batch_query.value='';render();void loadFundingRows();};
  start.elements.route.onchange=()=>{++batchRevision;start.elements.source.value='';start.elements.destination.value='';start.elements.proof.value='';startChoices();if(start.elements.route.value==='cash_transfer')void loadBatchOptions();};
  start.elements.source.onchange=start.elements.destination.onchange=start.elements.department.onchange=start.elements.batch.onchange=startChoices;
  holder.elements.company.onchange=holder.elements.account.onchange=holderChoices;
  holder.elements.holder.onchange=()=>{holder.querySelector('[type=submit]').disabled=!holder.elements.holder.value;};
  start.onsubmit=e=>{
    e.preventDefault();
    const c=current(), f=start.elements;
    if(!c||!selectRoutes(c).some(x=>x.id===f.route.value))return;
    const external=f.route.value==='outside_receipt',transfer=f.route.value==='cash_transfer';
    const args={p_company:c.id,p_route:f.route.value,p_source:external?null:clean(f.source.value),p_destination:f.destination.value,p_amount:f.amount.value,
      p_department:clean(f.department.value),p_project:clean(f.project.value),p_source_description:external?clean(f.payer.value):null,
      p_reference:clean(f.reference.value),p_batch_ref:clean(f.batch.value)};
    const proof=external||transfer?f.proof.files[0]:null;
    void mutate(op,start.querySelector('[type=submit]'),async()=>{
      if(external&&(!args.p_reference||!args.p_source_description)||transfer&&!args.p_batch_ref)throw Error('Complete the required reference fields.');
      await rpc('native_cash_funding_start',{...args,...await proofFields(proof,external||transfer)});
      f.amount.value=f.reference.value=f.batch.value=f.payer.value=f.proof.value='';
    });

  };
  holder.onsubmit=e=>{
    e.preventDefault();
    const f=holder.elements;
    if(!setupCompanies().some(x=>x.id===f.company.value))return;
    void mutate(setup,holder.querySelector('[type=submit]'),()=>rpc('native_cash_funding_assign_holder',{p_company:f.company.value,p_account:f.account.value,p_holder:f.holder.value}));
  };
  for(const panel of [op,setup])panel.querySelector('[data-funding-refresh]').onclick=open;
  async function focusBatch(id){
    if(!id)return false;
    try{
      const options=await rpc('native_cash_funding_batches',{p_company:null,p_query:null,p_id:id});
      const selected=options?.find(x=>x.id===id),c=directory.find(x=>x.can_cash&&x.id===selected?.company_id);
      if(!c)return false;
      ++batchRevision;batchCache.set(c.id,[selected]);company.value=c.id;queuePage=0;queueQuery='';queueSearch.value='';render();void loadFundingRows();start.elements.route.value='cash_transfer';startChoices();
      start.elements.batch.value=id;startChoices();return true;
    }catch(e){setStatus(op,e.message);return false;}
  }
  function activate(active){
    if(queueActive===active)return;
    queueActive=active;
    if(!active){++queueRevision;++batchRevision;projectPicker.close();return;}
    if(directory.length&&!op.hidden){
      void loadFundingRows(0);
      if(start.elements.route.value==='cash_transfer')void loadBatchOptions();
    }
  }
  return {open,focusBatch,activate,reset(){queueActive=false;++revision;++queueRevision;++batchRevision;clearTimeout(batchTimer);batchCache.clear();projectPicker.configure(null,'No project',true,true);queuePage=0;queueQuery='';queueSearch.value='';directory=[];op.hidden=setup.hidden=true;start.reset();holder.reset();company.replaceChildren();records.replaceChildren();
    for(const panel of [op,setup])setStatus(panel,'');}};
};
window.createPrasInterbank = ({rpc, root}) => {
  const q = s => root.querySelector(s);
  const company=q('[data-company]'), form=q('[data-create]'), queue=q('[data-queue]'), info=q('[data-info]');
  const captions={approve:'Approve',return:'Return',confirm_execution:'Confirm bank execution',confirmed_not_executed:'Confirm not executed',post:'Record accounting posting'};
  let generation=0,pendingId=null,pendingPayload=null,page=0,active=true;
  const pagination=document.createElement('div');pagination.className='pras-actions';
  const previous=document.createElement('button'),nextPage=document.createElement('button');
  previous.type=nextPage.type='button';previous.textContent='Previous';nextPage.textContent='Next';
  previous.hidden=nextPage.hidden=true;pagination.append(previous,nextPage);queue.after(pagination);
  const option=(value,label)=>new Option(label,value);
  const tell=e=>{info.textContent=e instanceof Error?e.message:String(e||'');};
  const call=(name,values)=>rpc('native_interbank_'+name,values);
  function render(records,c) {
    queue.replaceChildren();
    if(!records.length) queue.textContent='No internal bank transfers.';
    for(const row of records) {
      const item=document.createElement('article');
      const title=document.createElement('strong');
      title.textContent=[row.source,row.destination,row.amount_sar+' SAR',row.state.replaceAll('_',' ')].join(' · ');
      const description=document.createElement('p');
      description.textContent=[row.purpose,row.return_reason,row.approval_evidence,row.execution_reference,row.executed_on,row.posting_reference].filter(Boolean).join(' · ');
      item.append(title,description);
      for(const action of row.actions||[]) {
        const details=document.createElement('details'), summary=document.createElement('summary'), f=document.createElement('form');
        summary.textContent=captions[action]||action;
        const field=(name,label,max,type='text')=>{
          const shell=document.createElement('label'), input=document.createElement('input');
          input.type=type; input.name=name; input.required=true; input.maxLength=max;
          shell.append(label+' ',input); f.append(shell); return input;
        };
        const ref=action==='approve'?null:field('reference',
          ({return:'Return reason',confirmed_not_executed:'Evidence of confirmed non-execution',confirm_execution:'Bank execution reference',post:'External posting reference'})[action],
          ['return','confirmed_not_executed'].includes(action)?500:120);
        const date=action==='confirm_execution'?field('date','Actual execution date',10,'date'):null;
        const evidence=action==='confirm_execution'?field('evidence','Independent approval evidence / reference',500):null;
        const button=document.createElement('button'); button.type='submit'; button.textContent=captions[action];
        f.append(button); details.append(summary,f); item.append(details);
        f.addEventListener('submit',async evt=>{
          evt.preventDefault();
          if(company.value!==c) return;
          button.disabled=true; tell('');
          try {
            await call('action',{p_company:c,p_id:row.id,p_action:action,p_reference:ref?.value??null,p_executed_on:date?.value??null,p_approval_evidence:evidence?.value??null});
            await refresh();
          } catch(e) {tell(e);button.disabled=false;}
        });
      }
      queue.append(item);
    }
  }
  async function refresh() {
    const c=company.value, token=++generation;
    form.hidden=true;queue.replaceChildren();tell('');page=0;previous.hidden=nextPage.hidden=true;
    if(!c) return;
    const [accounts,records]=await Promise.allSettled([call('accounts',{p_company:c}),call('queue',{p_company:c,p_page:0})]);
    if(token!==generation)return;
    if(accounts.status==='fulfilled') {
      for(const name of ['source','destination']) form.elements[name].replaceChildren(option('','Choose account'),
        ...(accounts.value||[]).map(a=>option(a.id,a.label)));
      form.hidden=(accounts.value||[]).length<2;
    }
    if(records.status==='fulfilled') showPage(records.value,c,0);else tell(records.reason);
  }
  function showPage(rows,c,target){
    if(!Array.isArray(rows)||rows.length>50){tell('Invalid inter-bank page.');return;}
    page=target;render(rows,c);previous.hidden=page===0;nextPage.hidden=rows.length<50;
    if(rows.length)tell('Page '+(page+1));
  }
  async function loadPage(target){
    const c=company.value,token=++generation;
    previous.hidden=nextPage.hidden=true;queue.replaceChildren();tell('Loading transfers…');
    try{const rows=await call('queue',{p_company:c,p_page:target});if(token===generation)showPage(rows,c,target);}
    catch(e){if(token===generation){tell(e);previous.hidden=page===0;}}
  }
  previous.onclick=()=>{if(page>0)void loadPage(page-1);};
  nextPage.onclick=()=>void loadPage(page+1);
  company.addEventListener('change',()=>{pendingId=null; pendingPayload=null; refresh();});
  form.addEventListener('submit',async evt=>{
    evt.preventDefault();
    const {source,destination,amount,purpose}=form.elements;
    const c=company.value, payload={p_company:c,p_source:source.value,p_destination:destination.value,p_amount:amount.value,p_purpose:purpose.value.trim()};
    if(!c||payload.p_source===payload.p_destination){tell('Choose two different bank accounts.');return;}
    const serialized=JSON.stringify(payload);
    if(pendingPayload!==serialized){pendingPayload=serialized;pendingId=crypto.randomUUID();}
    const button=form.querySelector('button[type=submit]'); button.disabled=true; company.disabled=true; tell('');
    try {
      await call('submit',{...payload,p_id:pendingId});
      pendingId=null; pendingPayload=null; form.reset(); await refresh();
    } catch(e) {tell(e);} finally {button.disabled=false;company.disabled=false;}
  });
  return {
    open(data,{defer=false}={}) {
      active=!defer;
      const selected=company.value;
      company.replaceChildren(option('','Choose company'),...(data?.companies||[]).map(c=>option(c.id,c.name??c.label??c.id)));
      if([...company.options].some(o=>o.value===selected)) company.value=selected;
      else if(company.options.length===2) company.selectedIndex=1;
      root.hidden=false;
      if(active)return refresh();
    },
    activate(value){if(active===value)return;active=value;if(value&&!root.hidden)void refresh();else ++generation;},
    reset(){active=false;++generation;pendingId=null;pendingPayload=null;company.replaceChildren();queue.replaceChildren();root.hidden=true;}
  };
};
window.mountBankCollections = async function(host, { rpc, company, accounts, role }) {
  const n=(tag,label,parent=host)=>{const x=document.createElement(tag);if(label)x.textContent=label;parent.append(x);return x;};
  const draw=async()=>{
    host.replaceChildren();
    n('h2','Incoming Bank Collections');
    const status=n('p','');
    const mutate=async(run,button)=>{button.disabled=true;try{await run();await draw();}catch(e){status.textContent=e.message;button.disabled=false;}};
    if(role==='bank'){
      const form=n('form','');
      const input=(label,type)=>{const box=n('label',label,form);const e=n('input','',box);e.type=type;e.required=true;return e;};
      const account=n('select','',n('label','Receiving bank account',form));account.required=true;
      const blank=n('option','Choose bank',account);blank.value='';
      for(const a of accounts.filter(x=>x.company_id===company&&x.account_type==='bank'&&x.status==='active'))n('option',a.label,account).value=a.id;
      const date=input('Receipt date','date'),amount=input('Amount (SAR)','number'),payer=input('Payer','text'),source=input('Source transaction','text'),ref=input('Statement reference','text');
      amount.min='0.01';amount.step='0.01';
      const client=n('select','',n('label','Shared client (optional)',form));
      const search=input('Find shared client','search');search.required=false;search.maxLength=150;
      const setManual=()=>{payer.required=!client.value;payer.disabled=!!client.value;};
      client.onchange=setManual;
      let searchVersion=0;
      async function findClients(){
        const previous=client.value,label=client.selectedOptions[0]?.textContent;
        const version=++searchVersion;
        const rows=await rpc('budget_v2_pras_native_bank_collection_clients',{p_company:company,p_query:search.value,p_page:0}).catch(()=>[]);
        if(version!==searchVersion||!form.isConnected)return;
        client.replaceChildren(new Option('Enter payer manually',''),...rows.map(row=>new Option(row.name,row.id)));
        if(previous&&!rows.some(row=>row.id===previous))client.append(new Option(label,previous));
        client.value=previous;
        setManual();
      }
      client.append(new Option('Enter payer manually',''));
      let clientTimer;search.oninput=()=>{clearTimeout(clientTimer);clientTimer=setTimeout(()=>void findClients(),250);};void findClients();
      const submit=n('button','Send to Finance',form); const id=crypto.randomUUID();
      form.onsubmit=e=>{e.preventDefault();void mutate(()=>rpc(client.value?'budget_v2_pras_native_bank_collection_submit_client':'budget_v2_pras_native_bank_collection_submit',{p_company:company,p_id:id,p_account:account.value,p_on:date.value,p_amount:amount.value,...(client.value?{p_customer:client.value}:{p_payer:payer.value}),p_source_ref:source.value,p_statement_ref:ref.value}),submit);};
    }
    // Collections are a separate cursor-paged list; paging never rebuilds the filing form
    // or loads every receipt. A stable (submitted_at,id) cursor handles tied timestamps.
    const filters=n('form',''); filters.setAttribute('role','search');
    const q=n('input','',n('label','Search collections',filters));q.type='search';q.maxLength=150;
    q.placeholder='Payer, source or statement reference';
    const state=n('select','',n('label','Status',filters));
    for(const [value,label] of [['all','All visible statuses'],['finance','Pending finance'],['returned','Returned'],['accounting','Pending accounting'],['posted','Posted']]){
      if(role==='accounting'&&!['all','accounting','posted'].includes(value))continue;
      n('option',label,state).value=value;
    }
    const apply=n('button','Apply filters',filters);apply.type='submit';
    const results=n('div',''),nav=n('div','');nav.className='pras-actions';
    const prev=n('button','Previous',nav),next=n('button','Next',nav);
    prev.type=next.type='button';prev.disabled=next.disabled=true;
    let cursors=[null],page=0,seq=0,hasNext=false,after=null;
    let selectedQuery='',selectedState='all';
    const updateButtons=()=>{prev.disabled=page===0;next.disabled=!hasNext;};
    const load=async(targetPage)=>{
      const token=++seq;prev.disabled=next.disabled=true;status.textContent='Loading bank collections…';
      const cursor=cursors[targetPage]||null;
      try{
        const response=await rpc('budget_v2_pras_native_bank_collection_page',{
          p_company:company,p_role:role,p_query:selectedQuery||null,p_state:selectedState,
          p_before_at:cursor?.submitted_at||null,p_before_id:cursor?.id||null
        });
        if(token!==seq||!results.isConnected)return;
        if(!Array.isArray(response)||response.length>26)throw Error('Invalid collection page.');
        page=targetPage;hasNext=response.length>25;
        const visible=response.slice(0,25);after=hasNext?visible.at(-1):null;
        results.replaceChildren();
        for(const x of visible){
          const row=n('article','',results); n('p',[x.account_label,x.received_on,x.payer,x.source_ref,x.statement_ref,x.amount_sar,x.state].join(' · '),row);
          const actionable=role==='finance'&&x.state==='finance'?['approve','return']:role==='accounting'&&x.state==='accounting'?['post']:[];
          if(!actionable.length)continue;
          const ref=n('input','',row);ref.placeholder=role==='accounting'?'External posting reference':'Finance note (required to return)';
          for(const a of actionable){const button=n('button',({approve:'Approve collection',return:'Return',post:'Record external posting'})[a],row);button.type='button';button.onclick=()=>void mutate(()=>rpc('budget_v2_pras_native_bank_collection_action',{p_company:company,p_id:x.id,p_action:a,p_reference:ref.value||null}),button);}
        }
        status.textContent=visible.length?'Page '+(page+1):'No matching bank collections.';
      }catch(e){if(token===seq&&results.isConnected)status.textContent=e.message;}
      finally{if(token===seq&&results.isConnected)updateButtons();}
    };
    filters.onsubmit=e=>{e.preventDefault();selectedQuery=q.value.trim();selectedState=state.value;cursors=[null];page=0;hasNext=false;after=null;results.replaceChildren();void load(0);};
    prev.onclick=()=>{if(page>0)void load(page-1);};
    next.onclick=()=>{if(hasNext&&after){cursors=cursors.slice(0,page+1);cursors.push({submitted_at:after.submitted_at,id:after.id});void load(page+1);}};
    await load(0);
  };
  await draw();
}

window.createPrasBankCollections = ({rpc,root})=>{
 const select=root.querySelector('[data-collection-company]'),role=root.querySelector('[data-collection-role]'),host=root.querySelector('[data-collection-host]');
 let companies=[],sequence=0,active=true;
 const listRoles=c=>[['bank','Bank Officer',c?.can_bank_create],['finance','Finance Manager',c?.can_finance],['accounting','Accounting',c?.can_accounting]].filter(r=>r[2]);
 async function render(){
  const current=++sequence, c=companies.find(x=>x.id===select.value),r=role.value;
  host.replaceChildren();
  if(!active||!c||!listRoles(c).some(v=>v[0]===r))return;
  const target=document.createElement('div');host.replaceChildren(target);
  await window.mountBankCollections(target,{company:c.id,role:r,rpc:(name,args)=>rpc(name.replace(/^budget_v2_pras_/,''),args),
   accounts:c.accounts.map(a=>({...a,company_id:c.id,status:'active',account_type:a.kind}))});
  if(current!==sequence)target.remove();
 }
 function roles(){
  const old=role.value;
  const available=listRoles(companies.find(x=>x.id===select.value));
  role.replaceChildren(...available.map(([k,label])=>new Option(label,k)));
  if(available.some(x=>x[0]===old)) role.value=old;
  void render();
 }
 select.onchange=roles;role.onchange=()=>void render();
 root.querySelector('[data-collection-refresh]').onclick=()=>void render();
 return { open(directory,{defer=false}={}){
   active=!defer;
   companies=(directory||[]).filter(c=>listRoles(c).length);
   const old=select.value;select.replaceChildren(...companies.map(c=>new Option(c.name,c.id)));
   if(companies.some(c=>c.id===old))select.value=old;
   root.hidden=!companies.length; if(companies.length)roles();else host.replaceChildren();
 },activate(value){if(active===value)return;active=value;if(value&&!root.hidden)void render();else{++sequence;host.replaceChildren();}},reset(){active=false;++sequence;companies=[];root.hidden=true;host.replaceChildren();}};
};
