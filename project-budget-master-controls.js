(()=>{
 const panel=document.createElement('dialog');panel.className='budget-intake-dialog';panel.setAttribute('aria-labelledby','budget-request-queue-title');
 panel.innerHTML='<header class="actions"><h2 id="budget-request-queue-title">Project &amp; Customer Requests</h2><button type="button" data-reload>Refresh</button><button type="button" data-close>Close</button></header><p role="status"></p><div data-draft></div><div data-queue></div>';
 document.body.append(panel);
 panel.querySelector('[data-close]').onclick=()=>panel.close();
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

   if(model.can_edit)for(const [kind,records] of [['project',model.revisable_projects||[]],['cpr',model.revisable_cprs||[]]]){
    if(!records.length)continue;
    const form=document.createElement('form'), title=document.createElement('h3');
    title.textContent=kind==='project'?'Request a project revision':'Request a CPR date revision';form.append(title);draft.append(form);
    const target=field(form,'Existing record','target','select');opt(target,'Choose a record','');for(const r of records) opt(target,r.name,r.id);
    const name=kind==='project'?field(form,'Project name','name'):null,start=field(form,'Start date','start_date','date',false),end=field(form,'End date','end_date','date',false);
    const delivery=kind==='project'?field(form,'Customer delivery date','delivery_date','date',false):null, finalPayment=kind==='project'?field(form,'Expected final payment date','final_payment_date','date',false):null;
    target.onchange=()=>{const r=records.find(v=>String(v.id)===target.value);if(name)name.value=r?.name||'';start.value=r?.start_date||'';end.value=r?.end_date||'';if(delivery)delivery.value=r?.delivery_date||'';if(finalPayment)finalPayment.value=r?.final_payment_date||'';};
    const b=document.createElement('button');b.textContent='Submit revision';form.append(b);
    form.onsubmit=async e=>{e.preventDefault();b.disabled=true;const p_data=Object.fromEntries(new FormData(form));const p_target=p_data.target;delete p_data.target;
     const key=JSON.stringify([p_target,p_data]);if(form.dataset.payload!==key){form.dataset.payload=key;form.dataset.request=crypto.randomUUID();}
     try{await request('revise',{p_id:form.dataset.request,p_kind:kind,p_target,p_data});await render();}catch(e){status.textContent=e.message;b.disabled=false;}
    };
   }
   for(const item of model.requests){
    const row=document.createElement('article');row.textContent=(item.payload.name||item.payload.order_number||'Record revision')+' · '+(item.registered_directly?'Registered':item.state)+(item.canonical_id?' · Record '+item.canonical_id:'');queue.append(row);
    if(item.company_name||item.department_name){const org=document.createElement('p');org.textContent='Company: '+(item.company_name||'—')+' · Department: '+(item.department_name||'—');row.append(org);}
    if(item.kind==='project'){const dates=document.createElement('p');dates.textContent=[['Start',item.payload.start_date],['Closure',item.payload.end_date],['Customer Delivery',item.payload.delivery_date],['Final Payment',item.payload.final_payment_date]].filter(x=>x[1]).map(x=>x.join(': ')).join(' · ');if(dates.textContent)row.append(dates);}
    if(item.payload.cost_category){const category=document.createElement('p');category.textContent='Budget Cost / Project Category: '+item.payload.cost_category;row.append(category);}
    if(item.kind!=='project'&&item.payload.billing_type){const billing=document.createElement('p');billing.textContent='Billing type: '+({milestones:'Milestones',monthly_rental:'Monthly Rental',mixed:'Mixed'}[item.payload.billing_type]||item.payload.billing_type);row.append(billing);}
    if(item.kind==='project'&&item.state==='approved'&&item.pras_linked===false){const warning=document.createElement('small');warning.textContent='PRAS Link Missing';row.append(warning);}
    if(item.return_reason){const note=document.createElement('p');note.textContent='Returned: '+item.return_reason;row.append(note);}
    if(item.can_resubmit){
     const f=document.createElement('form');row.append(f);
     for(const [key,value] of Object.entries(item.payload)){
      if(key==='customer_id'||key==='project_id')continue;
      const control=field(f,key.replaceAll('_',' '),key,['billing_type','cost_category'].includes(key)?'select':(key.endsWith('_date')||key.endsWith('_on'))?'date':'text',false);if(key==='cost_category'){opt(control,'Choose project category','');for(const v of projects)opt(control,v,v);control.required=true;}if(key==='billing_type'){opt(control,'Milestones','milestones');opt(control,'Monthly Rental','monthly_rental');opt(control,'Mixed','mixed');}control.value=value??'';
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
 window.openBudgetProjectRequests=()=>{if(!panel.open)panel.showModal();render();};
 panel.querySelector('[data-reload]').onclick=render;
})();
