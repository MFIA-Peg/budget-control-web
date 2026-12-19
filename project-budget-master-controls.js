(()=>{
 const panel=document.createElement('section');panel.className='panel';panel.hidden=true;
 panel.innerHTML='<h2>Projects &amp; Client Purchase Requests</h2><button type="button" data-reload>Refresh</button><p role="status"></p><div data-draft></div><div data-queue></div>';
 const toggle=document.createElement('button');toggle.type='button';toggle.textContent='Project & CPR Requests';
 document.querySelector('main').prepend(panel);panel.before(toggle);
 const status=panel.querySelector('[role=status]'),draft=panel.querySelector('[data-draft]'),queue=panel.querySelector('[data-queue]');
 const request=(rpc,body={})=>liveRpc('project_budget_master_'+rpc,body);
 const field=(form,label,name,type='text',needed=true)=>{
  const wrap=document.createElement('label'),input=document.createElement(type==='select'?'select':'input');wrap.textContent=label+' ';input.name=name;input.required=needed;if(type!=='select')input.type=type;wrap.append(input);form.append(wrap);return input;
 };
 const opt=(input,label,value)=>input.add(new Option(label,value));
 async function render(){
  status.textContent='Loading…';
  try{
   const model=await request('workspace');draft.replaceChildren();queue.replaceChildren();
   let pm=null;try{pm=await request('pm_workspace');}catch{}
   if(pm?.orders?.length){
    const form=document.createElement('form'),heading=document.createElement('h3');heading.textContent='Assign Project Manager to an approved CPR';form.append(heading);draft.append(form);
    const cpr=field(form,'Client Purchase Request','cpr','select');opt(cpr,'Select a CPR','');
    for(const o of pm.orders)opt(cpr,o.order_number+(o.current_manager?' · '+o.current_manager:''),o.id);
    const target=field(form,'Project Manager','manager','select',false);opt(target,'Unassign','');
    for(const m of pm.managers)opt(target,m.name,m.id);
    const why=field(form,'Reason','reason');
    const submit=document.createElement('button');submit.textContent='Save Project Manager';form.append(submit);
    cpr.onchange=()=>{const o=pm.orders.find(x=>String(x.id)===cpr.value);target.value=o?.project_manager_id||'';};
    form.onsubmit=async e=>{e.preventDefault();const o=pm.orders.find(x=>String(x.id)===cpr.value);if(!o)return;submit.disabled=true;
     try{await request('pm_assign',{p_order:o.id,p_expected:o.project_manager_id??null,p_manager:target.value||null,p_reason:why.value});await render();}catch(e){status.textContent=e.message;submit.disabled=false;}
    };
   }

   if(model.can_start){
    const form=document.createElement('form'),heading=document.createElement('h3');heading.textContent='Request a customer';form.append(heading);draft.append(form);
    const hint=document.createElement('p');hint.textContent='Enter the exact customer name to request linking an existing customer. Customer details already on file are not overwritten.';form.append(hint);
    field(form,'Customer name','name');field(form,'Phone','phone','tel',false);
    field(form,'Approved email','approved_email','email',false);field(form,'Relationship start date','relationship_started_on','date',false);
    const send=document.createElement('button');send.textContent='Submit customer for department review';form.append(send);
    form.onsubmit=async e=>{e.preventDefault();send.disabled=true;const p_data=Object.fromEntries(new FormData(form));const key=JSON.stringify(p_data);
     if(form.dataset.payload!==key){form.dataset.payload=key;form.dataset.request=crypto.randomUUID();}
     try{await request('submit',{p_id:form.dataset.request,p_kind:'customer',p_data});await render();}catch(e){status.textContent=e.message;send.disabled=false;}
    };

    if(!model.customers.length){const empty=document.createElement('p');empty.textContent='No customer is approved for this department yet. Submit a customer request above.';draft.append(empty);}
    else for(const kind of ['project','cpr']){
     const form=document.createElement('form'),heading=document.createElement('h3');heading.textContent=kind==='project'?'Request a project':'Request a Client Purchase Request';form.append(heading);draft.append(form);
     if(kind==='project'){
      field(form,'Project name','name');const c=field(form,'Customer','customer_id','select');opt(c,'Choose an authorized customer','');for(const x of model.customers)opt(c,x.name,x.id);
     }else{
      if(!model.projects.length){form.append('An approved project is needed first.');continue;}
      const p=field(form,'Project','project_id','select');opt(p,'Choose an approved project','');for(const x of model.projects)opt(p,x.name,x.id);
      field(form,'Client Purchase Order Number','order_number');field(form,'ERP Code','code');const b=field(form,'Billing type','billing_type','select');opt(b,'Milestones','milestones');opt(b,'Monthly rental','monthly_rental');
      const v=field(form,'Contract value','contract_value','number',false);v.min=0;v.step='0.01';
     }
     field(form,'Start date','start_date','date',false);field(form,'End date','end_date','date',false);
     const submit=document.createElement('button');submit.textContent='Submit for department review';form.append(submit);
     form.addEventListener('submit',async e=>{
      e.preventDefault();submit.disabled=true;
      const p_data=Object.fromEntries(new FormData(form));const encoded=JSON.stringify(p_data);
      if(form.dataset.payload!==encoded){form.dataset.payload=encoded;form.dataset.request=crypto.randomUUID();}
      try{await request('submit',{p_id:form.dataset.request,p_kind:kind,p_data});await render();}
      catch(e){status.textContent=e.message;submit.disabled=false;}
     });
    }
   }
   if(model.can_edit)for(const [kind,records] of [['project',model.revisable_projects||[]],['cpr',model.revisable_cprs||[]]]){
    if(!records.length)continue;
    const form=document.createElement('form'), title=document.createElement('h3');
    title.textContent=kind==='project'?'Request a project revision':'Request a CPR date revision';form.append(title);draft.append(form);
    const target=field(form,'Existing record','target','select');opt(target,'Choose a record','');for(const r of records) opt(target,r.name,r.id);
    const name=kind==='project'?field(form,'Project name','name'):null,start=field(form,'Start date','start_date','date',false),end=field(form,'End date','end_date','date',false);
    target.onchange=()=>{const r=records.find(v=>String(v.id)===target.value);if(name)name.value=r?.name||'';start.value=r?.start_date||'';end.value=r?.end_date||'';};
    const b=document.createElement('button');b.textContent='Submit revision';form.append(b);
    form.onsubmit=async e=>{e.preventDefault();b.disabled=true;const p_data=Object.fromEntries(new FormData(form));const p_target=p_data.target;delete p_data.target;
     const key=JSON.stringify([p_target,p_data]);if(form.dataset.payload!==key){form.dataset.payload=key;form.dataset.request=crypto.randomUUID();}
     try{await request('revise',{p_id:form.dataset.request,p_kind:kind,p_target,p_data});await render();}catch(e){status.textContent=e.message;b.disabled=false;}
    };
   }
   for(const item of model.requests){
    const row=document.createElement('article');row.textContent=(item.payload.name||item.payload.order_number||'Record revision')+' · '+item.state+(item.canonical_id?' · Record '+item.canonical_id:'');queue.append(row);
    if(item.kind==='project'&&item.state==='approved'&&item.pras_linked===false){const warning=document.createElement('small');warning.textContent='PRAS Link Missing';row.append(warning);}
    if(item.return_reason){const note=document.createElement('p');note.textContent='Returned: '+item.return_reason;row.append(note);}
    if(item.can_resubmit){
     const f=document.createElement('form');row.append(f);
     for(const [key,value] of Object.entries(item.payload)){
      if(key==='customer_id'||key==='project_id')continue;
      const control=field(f,key.replaceAll('_',' '),key,(key.endsWith('_date')||key.endsWith('_on'))?'date':'text',false);control.value=value??'';
     }
     const b=document.createElement('button');b.textContent='Correct and resubmit';f.append(b);
     f.onsubmit=async e=>{e.preventDefault();b.disabled=true;const p_data={...item.payload,...Object.fromEntries(new FormData(f))};
      try{await request('resubmit',{p_id:item.id,p_version:item.version,p_data});await render();}catch(e){status.textContent=e.message;b.disabled=false;}
     };
    }
    for(const [flag,action,label] of [['can_review','review','Department review'],['can_approve','approve','Finance approval'],['can_return','return','Return']]){
     if(!item[flag])continue;
     const b=document.createElement('button');b.type='button';b.textContent=label;row.append(b);b.onclick=async()=>{
      const p_reason=action==='return'?window.prompt('Reason for returning this request')?.trim():null;if(action==='return'&&!p_reason)return;
      b.disabled=true;try{await request('action',{p_id:item.id,p_version:item.version,p_action:action,p_reason});await render();}catch(e){status.textContent=e.message;b.disabled=false;}
     };
    }
   }
   status.textContent=model.requests.length?'':'No pending requests.';
  }catch(e){status.textContent=e.message;}
 }
 toggle.onclick=()=>{panel.hidden=!panel.hidden;if(!panel.hidden)render();};
 panel.querySelector('[data-reload]').onclick=render;
})();
