(()=>{
 'use strict';
 const el=(tag,text)=>{const n=document.createElement(tag);if(text)n.textContent=text;return n;};
 const button=(text,action)=>{const b=el('button',text);b.type='button';b.onclick=action;return b;};
 const dialog=(id,title)=>{
  const d=el('dialog');d.className='budget-intake-dialog';
  const h=el('h2',title);h.id=id;d.setAttribute('aria-labelledby',id);
  const top=el('header');top.className='actions';top.append(h,button('Close',()=>d.close()));
  const body=el('div');d.append(top,body);document.body.append(d);
  return {d,body};
 };
 const intake=dialog('budget-project-intake-title','Add New Project');
 const detail=dialog('budget-project-entry-title','New Record');
 const feedback=n=>{n.className='muted';n.setAttribute('role','status');return n;};
 let skipCloseRender=false;
 const closeAndRender=()=>{if(intake.d.open){skipCloseRender=true;intake.d.close();}if(page==='plan'&&section==='header')render();};
 intake.d.addEventListener('close',()=>{if(skipCloseRender){skipCloseRender=false;return;}if(page==='plan'&&section==='header')render();});
 const refState=new Map();
 let model=null,modelLoad=null,serial=0;
 const same=(a,b)=>a!=null&&b!=null&&String(a)===String(b);
 const rpc=(kind,payload={})=>liveRpc('project_budget_master_'+kind,payload);
 function state(id){
  if(!refState.has(id))refState.set(id,{});
  return refState.get(id);
 }
 const sharedOrders=()=>liveCatalog?.shared_orders??model?.shared_orders;
 const independent=()=>Array.isArray(model?.shared_customers)&&Array.isArray(model?.shared_projects)&&Array.isArray(sharedOrders());
 window.budgetIndependentReferences=independent;
 const mergeRows=(...lists)=>[...new Map(lists.flat().filter(x=>x?.id!=null).map(x=>[String(x.id),x])).values()];
 const allOrders=()=>independent()?sharedOrders():(liveCatalog?.orders||[]);
 const allProjects=()=>independent()?model.shared_projects:mergeRows((liveCatalog?.orders||[]).filter(o=>o.project_id).map(projectFromOrder),model?.projects||[]);
 const allCustomers=()=>independent()?mergeRows(model.shared_customers):mergeRows((liveCatalog?.orders||[]).filter(o=>o.customer_id).map(o=>({id:o.customer_id,name:o.customer,department_id:o.department_id,company_id:o.company_id})),model?.customers||[]);
 const selectedOrder=id=>allOrders().find(o=>same(o.id,id));
 const selectedProject=id=>allProjects().find(o=>same(o.id,id));
 const selectedCustomer=id=>allCustomers().find(o=>same(o.id,id));
 const isLocalReference=(kind,id,s)=>(model?.[kind]||[]).some(o=>same(o.id,id)&&scoped(o,s));
 const projectFromOrder=o=>({id:o.project_id,name:o.project,customer_id:o.customer_id,department_id:o.department_id,company_id:o.company_id,cost_category:o.project_category,start_date:o.project_definition_start||o.project_start,end_date:o.project_definition_end||o.project_end,delivery_date:o.delivery_date,final_payment_date:o.final_payment_date});
 const origin=o=>independent()?[o?.company_name||o?.company,o?.department_name||o?.department].filter(x=>typeof x==='string'&&x).join(' / '):'';
 const originLabel=(text,o)=>[text,origin(o)].filter(Boolean).join(' · ');
 const billingTypes=[['milestones','Milestones'],['monthly_rental','Monthly Rental'],['mixed','Mixed']];
 const billingLabel=v=>billingTypes.find(x=>x[0]===v)?.[1]||'Not specified';
 const companies=()=>Array.isArray(model?.companies)&&model.companies.length?model.companies:(model?.company?[{id:model.company_id||'',name:typeof model.company==='string'?model.company:model.company.name,departments:model.departments||[]}]:[]);
 const companyFor=s=>companies().find(c=>same(c.id,s.company))||(companies().length===1?companies()[0]:null);
 const depts=s=>companyFor(s)?.departments||[];
 const deptFor=s=>depts(s).find(d=>same(d.id,s.department));
 const allowedDepartment=s=>!!deptFor(s)?.can_start;
 const canCreateBudget=d=>!!(d.can_create_budget??d.can_start);
 const hasCostData=()=>Object.values(work.data?.plan||{}).some(rows=>Array.isArray(rows)&&rows.length)||!!work.rentalPlan||Object.values(work.rates?.plan||{}).some(v=>Number(v)>0);
 const scoped=(record,s)=>!!s.department&&same(record.department_id,s.department)&&(!model?.companies?.length||same(record.company_id,s.company));
 function setDepartment(s,value){
  if(same(s.department,value)||(!s.department&&!value)||(!work.version&&hasCostData()))return;
  if(value&&!depts(s).some(d=>same(d.id,value)&&canCreateBudget(d)))return;
  s.department=value||null;s.customer=s.project=s.order=null;
  if(!work.version){delete work.sourceCustomerId;delete work.sourceProjectId;delete work.referenceCompanyName;delete work.referenceDepartmentName;delete work.sharedReferenceOrderId;}
  if(!work.version){work.companyId=s.company||undefined;work.companyName=companyFor(s)?.name||undefined;work.departmentId=s.department?Number(s.department):undefined;}
  if(!work.version&&!work.sharedOrderId)Object.assign(work,{customer:'',project:'',department:deptFor(s)?.name||'',po:'',poDate:'',projectCategory:'',type:'',projectStart:'',projectEnd:'',projectDelivery:'',projectFinalPayment:'',projectValueBeforeVat:undefined,projectValueAfterVat:undefined});
  for(const k of ['customer','project','cpr']){delete s[k+'Request'];delete s[k+'Pending'];}
 }
 function attachPickerSearch(label,select,placeholder){
  if(select.disabled||select.options.length<3)return;
  const search=el('input');search.type='search';search.autocomplete='off';search.placeholder=placeholder;search.setAttribute('aria-label',placeholder);
  search.oninput=()=>{const q=search.value.trim().toLocaleLowerCase();for(const o of select.options)o.hidden=!!(o.value&&o.value!==select.value&&q&&!o.textContent.toLocaleLowerCase().includes(q));};
  search.onkeydown=e=>{if(e.key==='ArrowDown'){e.preventDefault();select.focus();}};
  label.append(search);
 }
 function showOrganization(host,s,onChange=null){
  const group=el('div');group.className='budget-intake-fields';
  const companyLabel=el('label','Company');companyLabel.className='field';
  const company=el('select');company.id=host.id==='budget-project-intake'?'budget-company':'';company.required=true;
  company.add(new Option('Choose company',''));
  for(const c of companies())company.add(new Option(c.name,String(c.id||'')||'home'));
  const current=companyFor(s);if(!current){const label=budgetCompany(work);if(label&&!onChange)company.add(new Option(label,'recorded'));}
  company.value=current?String(current.id||'')||'home':company.options.length>1&&!onChange?'recorded':'';
  company.disabled=!onChange||!!work.version||hasCostData();
  company.onchange=()=>{if(work.version||hasCostData())return;const next=companies().find(c=>String(c.id||'')===company.value||(company.value==='home'&&!c.id));if(next&&!same(s.company,next.id)){s.company=next.id||null;setDepartment(s,null);work.companyId=next.id||undefined;work.companyName=next.name;onChange();}};
  attachPickerSearch(companyLabel,company,'Search companies');companyLabel.append(company);group.append(companyLabel);
  const deptLabel=el('label','Department'),dept=el('select');deptLabel.className='field';dept.id=host.id==='budget-project-intake'?'budget-department':'';
  dept.required=true;dept.add(new Option('Choose department',''));
  for(const row of depts(s)){const option=new Option(row.name+(canCreateBudget(row)?'':' · No budget entry access'),String(row.id));option.disabled=!canCreateBudget(row)&&!same(row.id,s.department);dept.add(option);}
  if(!onChange&&work.department&&!s.department)dept.add(new Option(work.department,'recorded'));
  dept.value=s.department?String(s.department):!onChange&&work.department?'recorded':'';
  dept.disabled=!onChange||!!work.version||!current||hasCostData();dept.onchange=()=>{setDepartment(s,dept.value);onChange();};
  attachPickerSearch(deptLabel,dept,'Search departments');deptLabel.append(dept);group.append(deptLabel);host.append(group);if(onChange&&hasCostData())host.append(el('p','Company and department are locked after entering budget costs. Start a separate budget for a different scope.'));
 }
 function categorySelect(form){
  const label=el('label','Budget Cost / Project Category'),type=el('select');label.className='field';type.name='cost_category';type.required=true;type.add(new Option('Choose project category',''));for(const name of projects)type.add(new Option(name,name));label.append(type);form.append(label);return type;
 }
 function billingSelect(form,title,value,required=true){
  const label=el('label',title),type=el('select');label.className='field';type.name='billing_type';type.required=required;
  type.add(new Option('Choose billing type',''));
  for(const [id,name] of billingTypes)type.add(new Option(name,id));
  type.value=value||'';label.append(type);form.append(label);return type;
 }
 function lookup(host,title,choices,selected,onSelect,{required=false,help=''}={}){
  const wrap=el('div'),label=el('label',title),inp=el('input'),list=el('select');
  label.className='field';inp.type='search';inp.autocomplete='off';inp.required=required;inp.placeholder='Type to search…';
  const counts=new Map();for(const o of choices)counts.set(o.label,(counts.get(o.label)||0)+1);
  const values=new Map();for(const o of choices){const name=counts.get(o.label)>1?o.label+' · #'+o.id:o.label;values.set(name,o);if(same(o.id,selected))inp.value=name;}
  let chosen=selected==null?null:[...values.values()].find(o=>same(o.id,selected));
  const key=txt=>String(txt||'').trim().toLowerCase();
  const exact=()=>{const matches=[...values].filter(([name,o])=>key(name)===key(inp.value)||(o.aliases||[]).some(a=>key(a)===key(inp.value)));return matches.length===1?matches[0]:null;};
  const paint=()=>{
   const query=key(inp.value),matches=[...values].filter(([name,o])=>!query||key(name).includes(query)||(o.aliases||[]).some(a=>key(a).includes(query)));
   list.replaceChildren(new Option(matches.length?'Select from matching records':'No matching records',''));
   for(const [name,o] of matches)list.add(new Option(name,String(o.id)));
   list.value=chosen?String(chosen.id):'';list.hidden=!!chosen;
  };
  const select=(o,name)=>{chosen=o||null;inp.value=o?name:'';inp.setCustomValidity('');onSelect(o);};
  inp.onfocus=()=>{list.hidden=false;};
  inp.oninput=()=>{chosen=null;inp.setCustomValidity(inp.value?'Select a record from the list.':'');paint();};
  inp.onchange=()=>{const match=exact();if(match){inp.setCustomValidity('');setTimeout(()=>{if(inp.isConnected&&exact()?.[0]===match[0]&&!same(chosen?.id,match[1].id))select(match[1],match[0]);},0);}};
  inp.onkeydown=e=>{if(e.key==='Enter'){e.preventDefault();const match=exact();if(match)select(match[1],match[0]);else list.focus();}};
  list.onchange=()=>{const match=[...values].find(([name,o])=>same(o.id,list.value));if(match)select(match[1],match[0]);else if(!list.value)select(null,'');};
  list.setAttribute('aria-label',title+' results');label.append(inp);wrap.append(label,list);if(help)wrap.append(el('small',help));host.append(wrap);paint();
  return ()=>chosen&&key([...values].find(([name,o])=>same(o.id,chosen.id))?.[0])===key(inp.value)?chosen:exact()?.[1];
 }
 const oldCustomerOptions=s=>[...(model?.customers||[]).filter(c=>scoped(c,s)),
  ...(liveCatalog?.orders||[]).filter(o=>scoped(o,s)&&o.customer_id).map(o=>({id:o.customer_id,name:o.customer}))]
  .filter((c,i,a)=>a.findIndex(x=>same(x.id,c.id))===i).map(c=>({id:c.id,label:c.name}));
 const oldProjectOptions=(cid,s)=>[...(model?.projects||[]),
  ...(liveCatalog?.orders||[]).filter(o=>o.project_id).map(projectFromOrder)]
  .filter((p,i,a)=>scoped(p,s)&&(!cid||same(p.customer_id,cid))&&(!work.version||p.name===work.project)&&a.findIndex(x=>same(x.id,p.id))===i)
  .map(p=>({id:p.id,department_id:p.department_id,customer_id:p.customer_id,
    label:(!s.department||!cid)?p.name+' · '+(selectedCustomer(p.customer_id)?.name||'')+' · '+(depts(s).find(d=>same(d.id,p.department_id))?.name||''):p.name,
    aliases:[p.name,selectedCustomer(p.customer_id)?.name||'']}));
 const oldOrderOptions=(cid,pid,s)=>(liveCatalog?.orders||[]).filter(o=>scoped(o,s)&&(!cid||same(o.customer_id,cid))&&(!pid||same(o.project_id,pid)))
    .map(o=>({id:o.id,label:o.po+(o.erp_code?' · '+o.erp_code:'')+(pid?'':' · '+o.project),aliases:[o.po,o.erp_code].filter(Boolean)}));
 const canPickReference=(o,s)=>!!deptFor(s)&&o?.active!==false&&o?.available!==false&&o?.status!=='archived';
 const customerOptions=s=>independent()?allCustomers().filter(o=>canPickReference(o,s)).map(o=>({id:o.id,label:originLabel(o.name,o),aliases:[o.name]})):oldCustomerOptions(s);
 const projectOptions=(cid,s)=>independent()?allProjects().filter(p=>canPickReference(p,s)&&(!cid||same(p.customer_id,cid))).map(p=>({id:p.id,label:originLabel(p.name,p),aliases:[p.name,selectedCustomer(p.customer_id)?.name]})):oldProjectOptions(cid,s);
 const orderOptions=(cid,pid,s)=>independent()?allOrders().filter(o=>canPickReference(o,s)&&!!cid&&!!pid&&same(o.customer_id,cid)&&same(o.project_id,pid)&&o.closed_at==null&&o.status!=='closed').map(o=>({id:o.id,label:originLabel([o.po||o.order_number,o.erp_code||o.code].filter(Boolean).join(' · '),o),aliases:[o.po,o.order_number,o.erp_code,o.code].filter(Boolean)})):oldOrderOptions(cid,pid,s);
 function populate(s){
  if(!s.company)s.company=work.companyId||undefined;
  if(!s.department&&work.departmentId)s.department=work.departmentId;
  if(!s.customer&&work.sourceCustomerId)s.customer=work.sourceCustomerId;
  if(!s.project&&work.sourceProjectId)s.project=work.sourceProjectId;
  const owner=companyFor(s);
  if(owner&&!s.company&&owner.id)s.company=owner.id;
  if(owner&&!work.version){work.companyId=owner.id||undefined;work.companyName=owner.name;}
  const found=selectedOrder(work.sharedOrderId);
  if(found){
   if(!independent()){s.company=found.company_id||s.company;s.department=found.department_id;}s.customer=found.customer_id;s.project=found.project_id;s.order=found.id;s.mode='received';return;
  }
  if(!s.department&&work.version&&work.department){const matched=depts(s).filter(d=>d.name===work.department);if(matched.length===1)s.department=matched[0].id;}
  if(!s.department&&depts(s).length===1&&canCreateBudget(depts(s)[0]))s.department=depts(s)[0].id;
  if(!work.version&&s.department)work.departmentId=Number(s.department);
  if(!s.customer&&work.version&&work.customer){const matches=customerOptions(s).filter(c=>c.label===work.customer);if(matches.length===1)s.customer=matches[0].id;}
  if(!s.project&&work.version&&work.project){const matches=projectOptions(s.customer,s).filter(p=>selectedProject(p.id)?.name===work.project);if(matches.length===1)s.project=matches[0].id;}
  s.mode??=documentStatus(work)===STATUS_PRE?'estimate':'received';
 }
 function applyOrder(o){
  const independentRef=independent(),previousOrder=work.sharedOrderId;
  const customer=selectedCustomer(o.customer_id)?.name||o.customer,project=selectedProject(o.project_id)?.name||o.project;
  const sameProject=work.project===project&&work.customer===customer&&(independentRef||work.department===o.department);
  if(previousOrder&&!same(previousOrder,o.id)){delete work.projectValueBeforeVat;delete work.projectValueAfterVat;}
  if(!independentRef&&Number(o.contract_value)>0&&Number.isFinite(Number(o.contract_value)))work.projectValueBeforeVat=Number(o.contract_value);
  const ids=independentRef?{independentReference:true,sourceCustomerId:o.customer_id,sourceProjectId:o.project_id,sharedReferenceOrderId:o.id,referenceCompanyName:o.company_name||'',referenceDepartmentName:o.department_name||''}:{companyId:o.company_id||work.companyId,departmentId:o.department_id||work.departmentId,department:o.department};
  Object.assign(work,{...ids,sharedOrderId:o.id,clientPurchaseRequestNumber:o.erp_code||o.code||'',po:o.po||o.order_number,customer,project,orderStatus:STATUS_PO,
   poDate:same(previousOrder,o.id)?(work.poDate||o.client_po_date||''):(o.client_po_date||work.poDate||''),
   projectStart:work.projectStart||o.project_definition_start||o.project_start||'',projectEnd:work.projectEnd||o.project_definition_end||o.project_end||'',projectDelivery:work.projectDelivery||o.delivery_date||'',projectFinalPayment:work.projectFinalPayment||o.final_payment_date||'',projectCategory:sameProject&&work.type?work.type:(o.project_category||''),type:sameProject&&work.type?work.type:(o.project_category||work.type||'')});
 }
 function hydrateProject(s){
  const p=selectedProject(s.project),c=selectedCustomer(s.customer);
  if(!p||!c||!same(p.customer_id,c.id)||!deptFor(s)||!(independent()?canPickReference(p,s):scoped(p,s))||!customerOptions(s).some(x=>same(x.id,c.id)))return false;
  if(work.version&&(work.project!==p.name||work.customer!==c.name||work.department!==deptFor(s).name))return false;
  if(independent()&&(!work.version||work.independentReference)){Object.assign(work,{independentReference:true,sourceCustomerId:c.id,sourceProjectId:p.id,referenceCompanyName:p.company_name||'',referenceDepartmentName:p.department_name||''});}
  if(!work.version){
   const sameProject=work.customer===c.name&&work.project===p.name&&work.department===deptFor(s).name;
   Object.assign(work,{customer:c.name,project:p.name,department:deptFor(s).name,projectCategory:sameProject&&work.type?work.type:(p.cost_category||''),type:sameProject&&work.type?work.type:(p.cost_category||''),projectStart:sameProject&&work.projectStart?work.projectStart:(p.start_date||''),projectEnd:sameProject&&work.projectEnd?work.projectEnd:(p.end_date||''),projectDelivery:sameProject&&work.projectDelivery?work.projectDelivery:(p.delivery_date||''),projectFinalPayment:sameProject&&work.projectFinalPayment?work.projectFinalPayment:(p.final_payment_date||'')});
   if(!work.sharedOrderId)work.orderStatus=s.mode==='estimate'?STATUS_PRE:STATUS_PO;
  }else{
   for(const [k,v] of Object.entries({projectCategory:p.cost_category,type:p.cost_category,projectStart:p.start_date,projectEnd:p.end_date,projectDelivery:p.delivery_date,projectFinalPayment:p.final_payment_date}))if(!work[k]&&v)work[k]=v;
  }
  return true;
 }
 function applyEstimate(s){
  if(!hydrateProject(s))return false;
  Object.assign(work,{sharedOrderId:null,sharedReferenceOrderId:null,clientPurchaseRequestNumber:'',po:'',poDate:'',orderStatus:STATUS_PRE});
  return true;
 }
 function reconcile(s){
  let applied=false;
  for(const kind of ['customer','project','cpr']){
   const item=model?.requests?.find(r=>r.id===s[kind+'Request']);
   if(item?.state!=='approved'||!item.canonical_id||!scoped(item,s))continue;
   if(kind==='customer'&&selectedCustomer(item.canonical_id)){
    s.customer=item.canonical_id;s.project=s.order=null;if(independent()&&!work.version)work.sourceCustomerId=s.customer;
    if(!work.version&&!work.sharedOrderId){work.customer=selectedCustomer(s.customer).name;work.project='';work.department=deptFor(s)?.name||'';}
   }
   else if(kind==='project'&&same(item.payload.customer_id,s.customer)&&selectedProject(item.canonical_id)){
    s.project=item.canonical_id;s.order=null;if(independent()&&!work.version){work.sourceProjectId=s.project;work.sourceCustomerId=s.customer;}
    hydrateProject(s);if(s.mode==='estimate'&&!work.version)applyEstimate(s);
   }
   else if(kind==='cpr'&&same(item.payload.project_id,s.project)&&selectedOrder(item.canonical_id)){s.order=item.canonical_id;s.mode='received';applyOrder(selectedOrder(s.order));applied=true;}
   else continue;
   delete s[kind+'Request'];delete s[kind+'Pending'];
  }
  return applied;
 }
 function load(force=false){
  if(modelLoad)return force?modelLoad.then(()=>load(true)):modelLoad;
  if(model&&!force)return Promise.resolve(model);
  modelLoad=Promise.all([rpc('workspace'),force?liveRpc('project_budget_catalog',{}):Promise.resolve(liveCatalog)]).then(([next,cat])=>{
   model=next;if(cat?.access)liveCatalog=cat;return next;
  }).finally(()=>{modelLoad=null;});
  return modelLoad;
 }
 function setCustomer(s,c){
  if(same(s.customer,c?.id)||(!s.customer&&!c))return;
  s.customer=c?.id;s.project=s.order=null;if(independent()){work.sourceCustomerId=c?.id;delete work.sourceProjectId;}
  if(!work.version&&!work.sharedOrderId)Object.assign(work,{customer:c?.label||'',project:'',department:deptFor(s)?.name||'',po:'',poDate:'',projectCategory:'',type:'',projectStart:'',projectEnd:'',projectDelivery:'',projectFinalPayment:'',projectValueBeforeVat:undefined,projectValueAfterVat:undefined});
  for(const k of ['customer','project','cpr']){delete s[k+'Request'];delete s[k+'Pending'];}
 }
 function setProject(s,p){
  if(p){const canonical=selectedProject(p.id);if(!canonical)return;if(work.version&&(canonical.name!==work.project||selectedCustomer(canonical.customer_id)?.name!==work.customer))return;if(!independent()&&!same(s.department,canonical.department_id))setDepartment(s,canonical.department_id);if(!same(s.customer,canonical.customer_id))s.customer=canonical.customer_id;}
  if(same(s.project,p?.id)||(!s.project&&!p))return;
  s.project=p?.id;s.order=null;if(independent()){work.sourceProjectId=p?.id;work.sourceCustomerId=s.customer;}
  if(!work.version&&!work.sharedOrderId){work.po='';work.poDate='';delete work.projectValueBeforeVat;delete work.projectValueAfterVat;if(!p)Object.assign(work,{project:'',projectCategory:'',type:'',projectStart:'',projectEnd:'',projectDelivery:'',projectFinalPayment:'',projectValueBeforeVat:undefined,projectValueAfterVat:undefined});}
  if(p)hydrateProject(s);
  for(const k of ['project','cpr']){delete s[k+'Request'];delete s[k+'Pending'];}
 }
 function formField(form,title,name,type='text',required=false){
  const label=el('label',title),input=el('input');label.className='field';input.name=name;input.type=type;input.required=required;
  label.append(input);form.append(label);return input;
 }
 function openDetail(kind,s,poValue=''){
  if(!allowedDepartment(s)||(independent()&&kind==='project'&&!isLocalReference('customers',s.customer,s))||(independent()&&kind==='cpr'&&!isLocalReference('projects',s.project,s)))return;
  const isCustomer=kind==='customer',isProject=kind==='project';
  const title=isCustomer?'Add New Customer':isProject?'Add New Project Details':'Add Client Purchase Order';
  document.getElementById('budget-project-entry-title').textContent=title;
  detail.body.replaceChildren();
  const form=el('form'),note=feedback(el('p'));
  const name=isCustomer||isProject?formField(form,isCustomer?'Customer Name':'Project Name','name','text',true):null;
  if(name)name.maxLength=180;
  if(isCustomer&&independent()&&selectedCustomer(s.customer)&&!isLocalReference('customers',s.customer,s))name.value=selectedCustomer(s.customer).name;
  if(isCustomer){
   formField(form,'Phone','phone','tel').maxLength=50;
   formField(form,'Approved Email','approved_email','email').maxLength=180;
   formField(form,'Relationship Start Date','relationship_started_on','date');
  }else if(isProject){
   form.prepend(el('p','Customer: '+selectedCustomer(s.customer)?.name));
   showOrganization(form,s);
   categorySelect(form);
   formField(form,'Project Start Date','start_date','date');
   formField(form,'Project Closure Date','end_date','date');
   formField(form,'Customer Delivery Date','delivery_date','date');
   formField(form,'Expected Final Payment Date','final_payment_date','date');
  }else{
   form.prepend(el('p','Project: '+selectedProject(s.project)?.name));
   const no=formField(form,'Client Purchase Order Number','order_number','text',true);no.maxLength=120;no.value=poValue;
   formField(form,'ERP Code','code','text',true).maxLength=120;
   formField(form,'Client Purchase Order Date','client_po_date','date');
   billingSelect(form,'Billing Type','milestones');
   const value=formField(form,'Contract Value Before VAT','contract_value','number');value.min='0';value.step='0.01';
  }
  const submit=el('button',kind==='cpr'?'Save Client Purchase Order':'Save '+(isCustomer?'Customer':'Project'));submit.type='submit';submit.className='primary';form.append(submit,note);
  detail.body.append(form);detail.d.showModal();
  let prior='',requestId='';
  form.onsubmit=async e=>{
   e.preventDefault();if(!form.reportValidity())return;
   const p_data=Object.fromEntries(new FormData(form));p_data.department_id=s.department;if(s.company)p_data.company_id=s.company;
   if(isProject)p_data.customer_id=s.customer;
   if(kind==='cpr')p_data.project_id=s.project;
   if(kind==='cpr'){
    const norm=v=>String(v||'').trim().toLowerCase(),choices=(liveCatalog?.orders||[]).filter(o=>scoped(o,s)&&same(o.project_id,s.project));
    const poMatches=choices.filter(o=>norm(o.po)===norm(p_data.order_number)),erpMatches=choices.filter(o=>norm(o.erp_code)===norm(p_data.code));
    if(poMatches.length||erpMatches.length){
     if(poMatches.length!==1||erpMatches.length!==1||!same(poMatches[0].id,erpMatches[0].id)){note.textContent='The purchase order number and ERP code do not match the same registered order. Correct both references or select the existing order from the search list.';return;}
     const match=poMatches[0];s.order=match.id;s.mode='received';applyOrder(match);detail.d.close();closeAndRender();return;
    }
   }
   const label=(p_data.name||p_data.order_number||'').trim();if(!label){note.textContent='Enter a name or order number.';return;}
   if(isProject&&(model.projects||[]).some(p=>scoped(p,s)&&same(p.customer_id,s.customer)&&p.name.trim().toLowerCase()===label.toLowerCase())){note.textContent='This project already exists for the customer. Select it from the list.';return;}
   const key=JSON.stringify(p_data);if(key!==prior){prior=key;requestId=crypto.randomUUID();}
   submit.disabled=true;note.textContent='Submitting…';
   try{
    const r=await rpc('submit',{p_id:requestId,p_kind:kind,p_data});
    if(isCustomer)setCustomer(s,null);if(isProject)setProject(s,null);
    s[kind+'Request']=r?.id||requestId;s[kind+'Pending']=label;
    if(r?.id){model.requests=[r,...(model.requests||[]).filter(x=>x.id!==r.id)];}
    let applied=false;if(r?.state==='approved'){await load(true);applied=reconcile(s);}
    detail.d.close();if(applied||!intake.d.open){closeAndRender();return;}renderIntake(s);
   }catch(err){note.textContent=err.message;}
   finally{submit.disabled=false;}
  };
 }
 function renderIntake(s){
  if(!intake.d.open)return;
  intake.body.replaceChildren();
  const picker=el('form');picker.onsubmit=e=>e.preventDefault();
  populate(s);showOrganization(picker,s,()=>renderIntake(s));
  const grid=el('div');grid.className='budget-intake-fields';picker.append(el('p','Search a project directly, or choose department → customer → project → purchase reference.'),grid);
  const cGroup=el('div'),pGroup=el('div'),rGroup=el('div');grid.append(cGroup,pGroup,rGroup);
  if(!work.version&&!work.sharedOrderId&&(s.department||s.customer))picker.prepend(button('Clear search filters',()=>{setDepartment(s,null);renderIntake(s);}));
  const c=lookup(cGroup,'Customer Name',customerOptions(s),s.customer,o=>{setCustomer(s,o);renderIntake(s);},{required:true});
  const newCustomer=button('Add New Customer',()=>openDetail('customer',s));newCustomer.disabled=!allowedDepartment(s)||!!s.customerRequest;cGroup.append(newCustomer);
  const p=lookup(pGroup,'Project Name',projectOptions(s.customer,s),s.project,o=>{setProject(s,o);renderIntake(s);},{required:true,help:'Search by project name even before choosing the customer.'});
  const newProject=button('Add New Project',()=>openDetail('project',s));newProject.disabled=!allowedDepartment(s)||!selectedCustomer(s.customer)||!!s.projectRequest;pGroup.append(newProject);
  if(selectedProject(s.project))pGroup.append(el('p','Budget Cost / Project Category: '+(selectedProject(s.project).cost_category||'Not specified')));
  const ml=el('label','Purchase Order Status'),m=el('select');ml.className='field';m.add(new Option('Purchase Order Received','received'));m.add(new Option('Not Received / Trial Pricing','estimate'));
  m.value=s.mode||'received';m.onchange=()=>{s.mode=m.value;s.order=null;if(s.project){if(s.mode==='estimate')applyEstimate(s);else if(!work.sharedOrderId){hydrateProject(s);work.orderStatus=STATUS_PO;work.po='';work.poDate='';}}renderIntake(s);};ml.append(m);rGroup.append(ml);
  let r=()=>null;
  if(s.mode==='estimate'){
   const label=el('label','Temporary Estimate Reference'),reference=el('input');label.className='field';reference.value=work.ref;reference.readOnly=true;label.append(reference);rGroup.append(label);
  }else{
   const options=s.customer&&s.project?orderOptions(s.customer,s.project,s):[];
   r=lookup(rGroup,'Client Purchase Order Number / ERP Code',options,s.order,o=>{s.order=o?.id;});
   const number=formField(rGroup,'New Client PO Number','new_order_number');number.maxLength=120;
   const add=button('Add Client Purchase Order',()=>{const v=number.value.trim().toLowerCase();const match=v&&(liveCatalog?.orders||[]).find(o=>scoped(o,s)&&same(o.project_id,s.project)&&[o.po,o.erp_code].some(x=>String(x||'').trim().toLowerCase()===v));if(match){s.order=match.id;renderIntake(s);}else openDetail('cpr',s,number.value.trim());});add.disabled=!allowedDepartment(s)||!selectedProject(s.project)||!!s.cprRequest;rGroup.append(add);
  }
  const project=selectedProject(s.project);
  if(project){
   const dates=el('div');dates.className='budget-intake-fields';
   for(const [label,value] of [['Project Start Date',project.start_date],['Project Closure Date',project.end_date],['Customer Delivery Date',project.delivery_date],['Expected Final Payment Date',project.final_payment_date]]){
    const wrap=el('label',label),input=el('input');wrap.className='field';input.type='date';input.readOnly=true;input.value=value||'';wrap.append(input);dates.append(wrap);
   }
   picker.append(dates);
  }
  const note=feedback(el('p'));
  const status=()=>['customer','project','cpr'].filter(k=>s[k+'Pending']).map(k=>{const item=model?.requests?.find(r=>r.id===s[k+'Request']);return s[k+'Pending']+(item?.state==='returned'?' · Returned for correction':item?.state==='finance'?' · Pending finance approval':' · Pending approval');}).join(' · ');
  note.textContent=status()||'Save new customers, projects and client purchase orders directly.';
  const use=button('Use in Budget',()=>{
   const customer=c(),project=p();
   if(!deptFor(s)||!customer||!project){picker.reportValidity();note.textContent='Select an approved customer and a project.';return;}
   s.customer=customer.id;s.project=project.id;
   if(s.mode==='estimate'){
    if(!applyEstimate(s)){note.textContent='Choose an approved project in your department.';return;}
   }else{
    const order=selectedOrder(r()?.id);
    if(!order||!(independent()?canPickReference(order,s):scoped(order,s))||!same(order.customer_id,s.customer)||!same(order.project_id,s.project)){note.textContent='Choose or register a client purchase order for this project.';return;}
    s.order=order.id;applyOrder(order);
   }
   closeAndRender();
  });use.className='primary';
  const refresh=button('Refresh Approved Records',async()=>{
   refresh.disabled=true;note.textContent='Refreshing…';
   try{
    await load(true);
    const applied=reconcile(s);if(applied){closeAndRender();return;}
    renderIntake(s);
   }catch(e){note.textContent=e.message;refresh.disabled=false;}
  });
  const actions=el('div');actions.className='actions';actions.append(use,refresh);picker.append(actions,note);intake.body.append(picker);
 }
 async function openIntake(){
  if(budgetEditorLocked()||work.sharedOrderId)return;
  const id=work.id,s=state(id);populate(s);
  intake.body.replaceChildren(feedback(el('p','Loading customers and projects…')));intake.d.showModal();
  try{await load(true);if(!intake.d.open||work.id!==id)return;if(reconcile(s)){closeAndRender();return;}renderIntake(s);}
  catch(e){if(intake.d.open)intake.body.textContent=e.message;}
 }
 function mount(host){
  if(!host)return;
  const id=work.id,s=state(id);
  const paint=()=>{
   if(!host.isConnected||work.id!==id)return;
   const pristine=editorBaseline===JSON.stringify(work);populate(s);if(pristine)editorBaseline=JSON.stringify(work);host.replaceChildren();
   const editable=!budgetEditorLocked()&&!work.sharedOrderId;
   showOrganization(host,s,editable?render:null);
   if((model?.requests||[]).some(r=>scoped(r,s)&&['department','finance','returned'].includes(r.state)))host.append(button('Existing request history',()=>window.openBudgetProjectRequests?.()));
   if(!editable)return;
   if(!s.department)host.append(el('p','Choose an authorized budget-owning department first.'));
   if(independent())host.append(el('p','Budget owner above is separate from the shared reference origin shown in the search results. Enter only the values for this budget, not the whole purchase order.'));
   const controls=el('div');controls.className='budget-intake-fields';host.append(controls);
   const customer=el('div'),project=el('div'),purchase=el('div');controls.append(customer,project,purchase);
   const chooseCustomer=o=>{setCustomer(s,o);render();};
   const chooseProject=o=>{setProject(s,o);render();};
   lookup(customer,'Customer',customerOptions(s),s.customer,chooseCustomer);
   const addCustomer=button('Add New Customer',()=>openDetail('customer',s));addCustomer.disabled=!allowedDepartment(s);customer.append(addCustomer);
   lookup(project,'Project',projectOptions(s.customer,s),s.project,chooseProject);
   const addProject=button('Add New Project',()=>openDetail('project',s));addProject.disabled=!allowedDepartment(s)||!selectedCustomer(s.customer)||(independent()&&!isLocalReference('customers',s.customer,s));project.append(addProject);
   if(independent()&&selectedCustomer(s.customer)&&!isLocalReference('customers',s.customer,s))project.append(el('small','Use Add New Customer to link this existing customer to the budget department before creating a project here.'));
   if(s.mode!=='estimate'){
    lookup(purchase,'Client Purchase Order Number',orderOptions(s.customer,s.project,s),s.order,o=>{
     if(!o)return;
     const order=selectedOrder(o.id);if(!order||!(independent()?canPickReference(order,s):scoped(order,s))||(s.customer&&!same(s.customer,order.customer_id))||(s.project&&!same(s.project,order.project_id)))return;s.customer=order.customer_id;s.project=order.project_id;s.order=o.id;s.mode='received';applyOrder(order);render();
    });
    const addOrder=button('Add New Client Purchase Order',()=>openDetail('cpr',s));addOrder.disabled=!allowedDepartment(s)||!selectedProject(s.project)||(independent()&&!isLocalReference('projects',s.project,s));purchase.append(addOrder);
    if(independent()&&selectedProject(s.project)&&!isLocalReference('projects',s.project,s))purchase.append(el('small','You can select a shared order. To add a new order, use the project’s authorized department.'));
   }else{const field=el('label','Client Purchase Order Number'),input=el('input');field.className='field';input.readOnly=true;input.placeholder='Not received';field.append(input);purchase.append(field);}
   const pending=['customer','project','cpr'].filter(k=>s[k+'Pending']);
   if(pending.length)host.append(feedback(el('p',pending.map(k=>s[k+'Pending']+' · Pending approval').join(' · '))));
   const unresolved=(model?.requests||[]).filter(r=>scoped(r,s)&&['department','finance','returned'].includes(r.state));
   if(unresolved.length){const box=el('div');box.append(el('h4','Requests awaiting action'));for(const r of unresolved)box.append(el('p',(r.payload?.name||r.payload?.order_number||'Request')+' · '+({department:'Department review',finance:'Finance approval',returned:'Returned'}[r.state])));host.append(box);}
  };
  paint();
  if(!budgetEditorLocked()&&!model)load().then(paint).catch(e=>{
   if(host.isConnected)host.append(feedback(el('p',e.message)));
  });
 }
 window.mountBudgetProjectIntake=mount;
 window.setBudgetOrderStatus=value=>{
  if(budgetEditorLocked()||(work.version&&work.sharedOrderId))return;
  const s=state(work.id);populate(s);
  if(value===documentStatus(work))return;
  s.mode=value===STATUS_PRE?'estimate':'received';s.order=null;
  work.sharedOrderId=null;work.clientPurchaseRequestNumber=work.ref;
  if(s.mode==='estimate'){work.orderStatus=STATUS_PRE;work.po='';work.poDate='';if(s.project)applyEstimate(s);}
  else{work.orderStatus=STATUS_PO;work.po='';work.poDate='';if(s.project)hydrateProject(s);}
  render();
 };
})();
