(() => {
 'use strict';
 const el=(tag,text,host)=>{const e=document.createElement(tag);if(text!=null)e.textContent=text;if(host)host.append(e);return e;};
 const btn=(host,label,action)=>{const b=el('button',label,host);b.type='button';b.onclick=action;return b;};
 const categories=['Build & Operate / Monthly Rental','Industrial Construction & Fabrication','Local or Imported Supply','Technical Services'];
 const billing=[['milestones','Milestones'],['monthly_rental','Monthly Rental'],['mixed','Mixed']];
 const same=(a,b)=>String(a??'')===String(b??'');
 const options=(rows,text='Select…')=>[{id:'',name:text},...rows];
 const picker=(host,title,name,rows,value,required=true)=>{
  const label=el('label',title,host),input=el('select',null,label);input.name=name;input.required=required;input.dataset.alwaysSearch='true';
  for(const row of options(rows))input.add(new Option(row.name,row.id));input.value=value??'';return input;
 };
 const field=(host,title,name,value,type='text',required=false)=>{
  const label=el('label',title,host),input=el('input',null,label);input.name=name;input.value=value??'';input.type=type;input.required=required;
  if(type==='number'){input.min='0';input.step='0.01';}return input;
 };
 const makeDialog=(title)=>{
  const d=el('dialog',null,document.body);d.className='portal-dialog portal-dialog--record shared-data-dialog';
  const form=el('form',null,d),head=el('header',null,form);head.className='portal-dialog__head';el('h3',title,head);
  const content=el('div',null,form);content.className='portal-dialog__content';const fields=el('div',null,content);fields.className='portal-dialog__fields';
  const note=el('p','',content);note.setAttribute('role','status');const footer=el('footer',null,form);footer.className='portal-dialog__foot';
  const close=btn(footer,'Close',()=>d.close()),save=el('button','Save & Close',footer);save.type='submit';save.className='portal-dialog__primary';
  d.addEventListener('close',()=>d.remove(),{once:true});return {d,form,fields,note,save,close};
 };
 window.SharedDataManagement={
  async open({host,rpc,access,openLegacy,reportTable}){
   host.replaceChildren();const root=el('section',null,host);root.className='shared-data-central';
   const heading=el('div',null,root);heading.className='shared-data-toolbar';const company=picker(heading,'Company','company',access,access[0]?.id);
   const nav=el('nav',null,heading);nav.className='actions';const status=el('p','',root);status.setAttribute('role','status');const body=el('div',null,root);
   let selection='customers',model=null,serial=0,customerView='customer',customerFilter=null,projectFilter=null,vendorRegistry=null;
   const selected=()=>access.find(c=>same(c.id,company.value));
   const has=(group)=>['read','add','edit'].some(a=>selected()?.[group]?.[a]);
   const refresh=async()=>paint(selection);
   const registry=()=>vendorRegistry??=window.SupplierVendorRegistry?.boot({rpc,central:true,onCatalogChanged:refresh,getCompany:()=>company.value});
   const rowsFor=(kind)=>kind==='customer'?model.customers:kind==='project'?model.projects.filter(p=>!customerFilter||same(p.customer_id,customerFilter)):model.orders.filter(o=>(!customerFilter||same(o.customer_id,customerFilter))&&(!projectFilter||same(o.project_id,projectFilter)));
   const edit=async(kind,row=null)=>{
    const co=company.value;const editor=makeDialog((row?'Edit ':'Add ')+({customer:'Customer',project:'Project',order:'Client Purchase Request'}[kind]));
    const {d,form,fields,note,save,close}=editor;
    let extraBox=null,primary=null;
    try{
     if(kind==='customer'){
      field(fields,'Customer Name','name',row?.name,'text',true).maxLength=180;field(fields,'Phone','phone',row?.phone,'tel');
      field(fields,'Email','approved_email',row?.approved_email,'email');field(fields,'Relationship Start Date','relationship_started_on',row?.relationship_started_on,'date');
     } else if(kind==='project'){
      const customer=picker(fields,'Customer','customer_id',model.customer_lookup,row?.customer_id??customerFilter);if(row)customer.disabled=true;
      field(fields,'Project Name','name',row?.name,'text',true).maxLength=180;
      let memberInfo=row?await rpc('shared_project_departments',{p_company:co,p_project:row.id}):null;
      const initial=memberInfo?.primary_department_id??row?.department_id;
      primary=picker(fields,'Primary Department','primary_department_id',model.departments,initial);
      if(memberInfo?.primary_locked)primary.disabled=true;
      extraBox=el('fieldset',null,fields);extraBox.className='shared-data-departments';
      el('legend','Additional Departments',extraBox);const existing=new Set((memberInfo?.department_ids||row?.department_ids||[]).map(String));
      const draw=()=>{
       const checked=new Set([...extraBox.querySelectorAll('input:checked')].map(x=>x.value));extraBox.querySelectorAll('label,small').forEach(x=>x.remove());
       el('small','Each participating department may price the same project under its own comparison.',extraBox);
       for(const dep of model.departments){if(same(dep.id,primary.value))continue;
        const label=el('label',null,extraBox),box=el('input',null,label);box.type='checkbox';box.value=dep.id;box.checked=existing.has(String(dep.id))||checked.has(String(dep.id));box.disabled=existing.has(String(dep.id));label.append(' '+dep.name);
       }
      };primary.onchange=draw;draw();
      picker(fields,'Budget Cost / Project Category','cost_category',categories.map(x=>({id:x,name:x})),row?.cost_category);
      picker(fields,'Billing Type','billing_type',billing.map(([id,name])=>({id,name})),row?.billing_type,false);
      for(const [label,key] of [['Project Start Date','start_date'],['Project Closure Date','end_date'],['Customer Delivery Date','delivery_date'],['Expected Final Payment Date','final_payment_date']])field(fields,label,key,row?.[key],'date');
     } else {
      const projects=model.project_lookup.filter(p=>row||!customerFilter||same(p.customer_id,customerFilter)).map(p=>({...p,name:p.name+' · '+(model.customer_lookup.find(c=>same(c.id,p.customer_id))?.name||'')}));
      const project=picker(fields,'Project','project_id',projects,row?.project_id??projectFilter);if(row)project.disabled=true;
      field(fields,'Client Purchase Order Number','order_number',row?.order_number,'text',true).maxLength=120;
      field(fields,'ERP Code','code',row?.code,'text',true).maxLength=120;
      picker(fields,'Billing Type','billing_type',billing.map(([id,name])=>({id,name})),row?.billing_type||'milestones');
      for(const [label,key] of [['Purchase Order Date','client_po_date'],['Start Date','start_date'],['End Date','end_date']])field(fields,label,key,row?.[key],'date');
      field(fields,'Contract Value Before VAT','contract_value',row?.contract_value,'number');
      if(model.can_assign_manager){
       const managerRows=[...model.managers];if(row?.project_manager_id&&!managerRows.some(m=>same(m.id,row.project_manager_id)))managerRows.push({id:row.project_manager_id,name:'Current project manager'});
       picker(fields,'Project Manager','project_manager_id',managerRows,row?.project_manager_id,false);
       field(fields,'Reason for manager change','manager_reason','').maxLength=500;
      }
     }
     form.onsubmit=async e=>{
      e.preventDefault();save.disabled=close.disabled=true;note.textContent='Saving…';
      const data=Object.fromEntries(new FormData(form));
      if(row&&kind==='project')data.customer_id=row.customer_id;
      if(kind==='project'){data.primary_department_id=primary.value;data.additional_department_ids=[...extraBox.querySelectorAll('input:checked')].map(x=>Number(x.value));}
      if(row&&kind==='order')data.project_id=row.project_id;
      if(kind==='order'&&model.can_assign_manager)data.expected_project_manager_id=row?.project_manager_id||'';
      try{await rpc('shared_customer_save',{p_company:co,p_kind:kind,p_id:row?.id||null,p_data:data});d.close();await refresh();}
      catch(err){note.textContent=err.message;save.disabled=close.disabled=false;}
     };
     window.enhancePortalDropdowns?.(d);d.showModal();
    }catch(err){d.remove();status.textContent=err.message;}
   };
   async function editParticipation(row){
    const co=company.value;
    const editor=makeDialog('Participating Departments · '+row.name);
    const {d,form,fields,note,save,close}=editor;
    try{
     const info=await rpc('shared_project_departments',{p_company:co,p_project:row.id});
     const primary=picker(fields,'Primary Department','primary',info.departments,info.primary_department_id);
     primary.disabled=!!info.primary_locked;
     const box=el('fieldset',null,fields);box.className='shared-data-departments';el('legend','Additional Departments',box);
     const existing=new Set(info.department_ids.map(String));
     const draw=()=>{const checked=new Set([...box.querySelectorAll('input:checked')].map(x=>x.value));box.querySelectorAll('label,small').forEach(n=>n.remove());
      el('small','Existing participation is preserved. Add departments to the same project and open client POs.',box);
      for(const dep of info.departments){if(same(dep.id,primary.value))continue;const label=el('label',null,box),c=el('input',null,label);c.type='checkbox';c.value=dep.id;c.checked=existing.has(String(dep.id))||checked.has(String(dep.id));c.disabled=existing.has(String(dep.id));label.append(' '+dep.name);}
     };draw();primary.onchange=draw;
     form.onsubmit=async e=>{e.preventDefault();save.disabled=close.disabled=true;note.textContent='Saving…';try{
      await rpc('shared_project_departments_save',{p_company:co,p_project:row.id,p_primary:Number(primary.value),p_additional:[...box.querySelectorAll('input:checked')].map(x=>Number(x.value))});d.close();await refresh();
     }catch(err){note.textContent=err.message;save.disabled=close.disabled=false;}};
     window.enhancePortalDropdowns?.(d);d.showModal();
    }catch(e){d.remove();status.textContent=e.message;}
   }
   function table(kind,heading,fields,labels){
    const section=el('section',null,body);section.className='shared-data-register';const top=el('header',null,section);el('h3',heading,top);
    if(model.can_add)btn(top,'Add New '+({customer:'Customer',project:'Project',order:'Client Purchase Request'}[kind]),()=>edit(kind));
    if(!model.can_read){el('p','Read permission is not assigned for this register.',section);return;}
    const search=el('input',null,top);search.type='search';search.placeholder='Search '+heading.toLowerCase();search.setAttribute('aria-label',search.placeholder);
    const holder=el('div',null,section);const pager=el('div',null,section);pager.className='actions';let page=0;
    const prev=btn(pager,'Previous',()=>{page--;render();}),next=btn(pager,'Next',()=>{page++;render();}),count=el('span','',pager);
    function render(){
     const term=search.value.trim().toLowerCase(),items=rowsFor(kind).filter(x=>fields.some(k=>String(x[k]??'').toLowerCase().includes(term)));
     holder.replaceChildren();
     if(items.length)reportTable(holder,(model.can_edit||kind!=='order')?[...labels,'Actions']:labels,items.slice(page*50,page*50+50).map(row=>{
      const values=fields.map(k=>row[k]??'—');
      if(model.can_edit||kind!=='order'){const actions=el('div');actions.className='shared-row-actions';
       if(kind==='customer')btn(actions,'Projects',()=>{customerFilter=row.id;projectFilter=null;customerView='project';paintCustomerViews();});
       if(kind==='project')btn(actions,'Client POs',()=>{customerFilter=row.customer_id;projectFilter=row.id;customerView='order';paintCustomerViews();});
       if(model.can_edit){const b=btn(actions,'Edit',()=>edit(kind,row));b.setAttribute('aria-label','Edit '+(row.name||row.order_number));if(kind==='project')btn(actions,'Participating Departments',()=>editParticipation(row));}values.push(actions);}return values;
     }));else el('p','No records.',holder);
     prev.disabled=page===0;next.disabled=(page+1)*50>=items.length;count.textContent=items.length+' records';
    }search.oninput=()=>{page=0;render();};render();
   }
   function paintCustomerViews(){
    body.replaceChildren();const sub=el('nav',null,body);sub.className='actions';
    for(const [kind,label] of [['customer','Customers'],['project','Projects'],['order','Client Purchase Requests']]){
     const b=btn(sub,label,()=>{customerView=kind;if(kind==='customer'){customerFilter=null;projectFilter=null;}if(kind==='project')projectFilter=null;paintCustomerViews();});b.setAttribute('aria-pressed',String(customerView===kind));
    }
    if(customerFilter||projectFilter){const scope=el('p','',body);scope.textContent=[model.customer_lookup.find(c=>same(c.id,customerFilter))?.name,model.project_lookup.find(p=>same(p.id,projectFilter))?.name].filter(Boolean).join(' / ');btn(scope,'Show all',()=>{customerFilter=projectFilter=null;paintCustomerViews();});}
    if(customerView==='customer')table('customer','Customers',['name','phone','approved_email'],['Customer','Phone','Email']);
    if(customerView==='project')table('project','Projects',['name','customer','cost_category'],['Project','Customer','Project Category']);
    if(customerView==='order')table('order','Client Purchase Requests',['order_number','code','project','customer'],['Client PO Number','ERP Code','Project','Customer']);
   }
   async function permissions(){
    const co=company.value,data=await rpc('shared_data_permission_directory',{p_company:co});
    const panel=el('section',null,body);el('h3','Shared Data Permissions',panel);
    const toggleLabel=el('label',null,panel),toggle=el('input',null,toggleLabel);toggle.type='checkbox';toggle.checked=!!data.temporary_vendor_edit;toggleLabel.append(' Temporary completion of existing suppliers in Supplier Pricing');
    btn(panel,'Save temporary access',async()=>{try{await rpc('shared_data_temporary_vendor_edit',{p_company:co,p_enabled:toggle.checked});status.textContent='Temporary supplier access updated.';}catch(e){status.textContent=e.message;}});
    const staff=picker(panel,'Employee','employee',data.members);const flags=el('fieldset',null,panel);el('legend','Independent permissions',flags);
    for(const group of ['customers','beneficiaries'])for(const action of ['read','add','edit']){
     const l=el('label',null,flags),c=el('input',null,l);c.type='checkbox';c.value=group+'/'+action;l.append(' '+group[0].toUpperCase()+group.slice(1)+' — '+action[0].toUpperCase()+action.slice(1));
    }
    let expected=[];
    const selectUser=()=>{const u=data.members.find(m=>same(m.id,staff.value));expected=u?.grants||[];for(const c of flags.querySelectorAll('input')){c.checked=expected.includes(c.value);c.disabled=!u;}save.disabled=!u;};
    const save=btn(panel,'Save permissions',async()=>{save.disabled=true;try{
     await rpc('shared_data_permission_save',{p_company:co,p_member:staff.value,p_grants:[...flags.querySelectorAll('input:checked')].map(x=>x.value),p_expected:expected});status.textContent='Permissions saved.';await paint('permissions');
    }catch(e){status.textContent=e.message;save.disabled=false;}});
    staff.onchange=selectUser;selectUser();window.enhancePortalDropdowns?.(panel);
   }
   async function beneficiaryList(co){
    if(!co.beneficiaries.read)return;
    const rows=await rpc('shared_beneficiary_summary',{p_company:co.id});
    const search=el('input',null,body);search.type='search';search.placeholder='Search beneficiaries';const type=picker(body,'Type','type',[{id:'Supplier',name:'Supplier'},{id:'Other',name:'Other beneficiary'}],'',false);type.options[0].textContent='All beneficiaries';window.enhancePortalDropdowns?.(type.parentElement);
    const holder=el('div',null,body),nav=el('div',null,body);nav.className='actions';let page=0;
    const prev=btn(nav,'Previous',()=>{page--;render();}),next=btn(nav,'Next',()=>{page++;render();}),count=el('span','',nav);
    const render=()=>{const term=search.value.trim().toLowerCase(),items=rows.filter(r=>(!type.value||r.party_type===type.value)&&[r.display_name,r.reference,r.registration_status].some(x=>String(x??'').toLowerCase().includes(term)));
     holder.replaceChildren();if(items.length)reportTable(holder,['Name','Type','Reference','Registration','Bank status',...(co.beneficiaries.edit?['Actions']:[])],items.slice(page*50,page*50+50).map(r=>{
      const values=[r.display_name,r.party_type,r.reference,r.registration_status,r.bank_status];if(r.party_type==='Supplier'&&co.beneficiaries.edit){
       const b=el('button','Edit');b.type='button';b.onclick=()=>registry().open({company:co.id,central:true,preselected:{id:String(r.supplier_id),name:r.display_name,status:r.registration_status==='Vendor approved'?'approved':'needs_completion'}});values.push(b);
      }else if(co.beneficiaries.edit){const link=el('a','Edit');link.href='./payments-management.html?view=shared-beneficiary-register&company='+encodeURIComponent(co.id);values.push(link);}return values;
     }));else el('p','No matching records.',holder);prev.disabled=page===0;next.disabled=(page+1)*50>=items.length;count.textContent=items.length+' records';
    };search.oninput=type.onchange=()=>{page=0;render();};render();
   }
   async function paint(view){
    selection=view;const seq=++serial,co=selected();body.replaceChildren();nav.replaceChildren();status.textContent='';
    if(has('customers'))btn(nav,'Customers',()=>paint('customers'));
    if(has('beneficiaries'))btn(nav,'Beneficiaries',()=>paint('beneficiaries'));
    if(co?.finance)btn(nav,'Permissions',()=>paint('permissions'));
    if(co?.finance&&openLegacy)btn(nav,'Historical Item Costs',openLegacy);
    if(!co)return;
    if((view==='customers'&&!has('customers'))||(view==='beneficiaries'&&!has('beneficiaries'))||(view==='permissions'&&!co.finance))return paint(has('customers')?'customers':has('beneficiaries')?'beneficiaries':'permissions');
    status.textContent='Loading…';
    try{
     if(view==='customers'){
      const m=await rpc('shared_customer_workspace',{p_company:co.id});if(seq!==serial)return;model=m;
      paintCustomerViews();
     }else if(view==='beneficiaries'){
      el('h3','Beneficiaries',body);const tools=el('div',null,body);tools.className='actions';
      if(co.beneficiaries.add||co.beneficiaries.edit||co.finance)btn(tools,'Supplier Registration',()=>{const r=registry();if(!r)throw Error('Vendor registry is unavailable');void r.open({company:co.id,central:true});});
      if(co.beneficiaries.add||co.beneficiaries.edit||co.beneficiaries.read){const a=el('a','Other Beneficiary Registration',tools);a.href='./payments-management.html?view=shared-beneficiary-register&company='+encodeURIComponent(co.id);a.className='button';}
      await beneficiaryList(co);
     }else await permissions();
     if(seq===serial)status.textContent='';
    }catch(e){if(seq===serial)status.textContent=e.message;}
   }
   company.onchange=()=>{customerView='customer';customerFilter=projectFilter=null;paint(selection);};window.enhancePortalDropdowns?.(heading);await paint(selection);
  }
 };
})();
