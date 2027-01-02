(()=>{
 const dialog=document.getElementById('pras-central')
 const root=document.getElementById('pras-central-tree'),title=document.getElementById('pras-central-title'),status=document.getElementById('pras-central-instruction')
 const footer=dialog.querySelector('.actions')
 const localeKey='budget-workspace-language';
 const language=()=>{let saved;try{saved=localStorage.getItem(localeKey)}catch{}return saved==='ar'||saved==='en'?saved:document.documentElement.lang.toLowerCase().startsWith('ar')?'ar':'en'};
 const tr=(ar,en)=>language()==='ar'?ar:en;
 const assignmentTitle=()=>tr('تعيينات الموظف في النظام','Employee Assignments');
 window.employeeAssignmentsLabel=assignmentTitle;
 const portalsAr={pras:'إدارة المدفوعات',pricing:'تسعير الموردين',budget:'موازنات المشاريع'};
 const rolesAr={creator:'مسؤول المشتريات',manager:'مدير القسم',project:'مدير المشروع',finance:'المدير المالي',
  treasury:'مسؤول الخزينة',bank:'مسؤول البنوك',accounting:'المحاسب',cash:'أمين العهدة',final:'المعتمد النهائي',
  entry:'مسؤول المشتريات',reviewer:'مدير القسم',approver:'المدير المالي'};
 const permissionsAr={add:'إضافة',edit:'تعديل',delete:'حذف',review:'مراجعة',review_second:'المراجعة الثانية',
  approve:'الاعتماد النهائي',return:'إرجاع',post:'ترحيل قيد',upload:'رفع مستند',proof:'إرفاق إثبات',
  issue:'إصدار أمر شراء للمورّد',submit:'إرسال للمراجعة',technical_review:'مراجعة فنية',export:'تصدير التقارير',read:'عرض التقارير'};
 const portalLabel=(k,m)=>language()==='ar'?m.title_ar||portalsAr[k]||m.title:m.title_en||portalsEn[k]||m.title;
 const budgetRoles={controller:['مراقب الموازنات','Budget Controller'],entry:['المنشئ','Initiator'],reviewer:['مدير القسم (اطلاع فقط)','Department Manager (View only)'],procurement_manager:['مدير المشتريات','Procurement Manager'],approver:['المدير المالي','Finance Manager']};
 const budgetDirect={report:{
 request_comparison:['مقارنة الطلب','Request Comparison'],
 department_comparison:['مقارنة الأقسام','Department Comparison'],
 customer_comparison:['مقارنة العملاء','Customer Comparison'],
 project_comparison:['مقارنة المشاريع','Project Comparison'],
 company_comparison:['مقارنة الشركات','Company Comparison'],
 export:['تصدير التقارير','Export Reports']},actuals:{enter:['إدخال التكاليف الفعلية','Enter Actual Costs']}};
 const reportChoices={budget:budgetDirect.report,pras:{read:['عرض التقارير','Read Reports'],export:['تصدير التقارير','Export Reports']}};
 const budgetActions={manage_company:['إدارة موازنات جميع أقسام الشركة دون مراجعة أو اعتماد','Prepare and monitor all company budgets (no approval)'],add:['إنشاء موازنة جديدة','Create New Budget'],edit:['تعديل','Edit Plan'],submit:['إرسال للمدير المالي','Submit to Finance'],review:['الاطلاع على موازنات القسم','View Department Budgets'],review_second:['مراجعة المشتريات','Procurement Review'],approve:['اعتماد نهائي','Final Approval'],return:['إرجاع','Return']};
 const roleLabel=(p,k,label)=>p==='budget'&&budgetRoles[k]?tr(...budgetRoles[k]):p==='pras'&&k==='creator'?tr('المنشئ','Initiator'):p==='pras'?(language()==='en'?(k==='finance'?'Finance Manager':rolesEn[k]||label):label):language()==='en'?label:p==='budget'&&k==='entry'?'منشئ الموازنة':rolesAr[k]||label;
 const permissionLabel=(p,k,label)=>p==='budget'&&budgetActions[k]?tr(...budgetActions[k]):p==='pras'?(language()==='en'?(k==='approve'?'Final Approval':permissionsEn[k]||label):label):k==='add'&&p==='pricing'?tr('إنشاء مقارنة أسعار','Create Price Comparison'):k==='add'&&p==='budget'?tr('إنشاء موازنة جديدة','Create New Budget'):language()==='ar'?permissionsAr[k]||label:label;

 const css=document.createElement('style')
 css.textContent=`
 #pras-central.matrix{background:white;border:1px solid #d4dfe7;border-radius:17px;padding:0;width:min(990px,96vw);max-width:96vw;max-height:95vh;box-shadow:0 20px 80px #0a23354a;font:15px/1.5 "Segoe UI",Tahoma,Arial;color:#173348;overflow:hidden;text-align:start}
 #pras-central.matrix[open]{display:flex;flex-direction:column}
 #pras-central.matrix::backdrop{background:#102c4099;backdrop-filter:blur(3px)}
 .matrix #pras-central-title{margin:0;color:#fff;background:#112f43;font:700 21px "Segoe UI",Arial;padding:15px 25px;display:flex;align-items:center;gap:13px}
 .matrix #pras-central-title span{font-size:13px;font-weight:500;color:#aae3d4;margin-inline-start:auto}
 .matrix #pras-central-instruction{background:#edf6f6;color:#23575e;margin:0;padding:10px 25px;font-size:14px}
 .matrix #pras-central-tree{display:block;overflow:auto;flex:1;padding:12px 22px;max-height:none;background:white;margin:0}
 .matrix .workspace-tabs{display:flex;gap:.5rem;flex-wrap:wrap;margin:0 0 .7rem}.matrix .workspace-tab[aria-pressed="true"]{font-weight:700;outline:2px solid #126f69}
 .matrix .limb{margin:0;padding:0;background:transparent;border:0}
 .matrix .nest{margin-block:0 1px;margin-inline-start:17px;padding-inline-start:16px;border-inline-start:1px solid #c7d7df}
 .matrix .rail{display:flex;gap:10px;align-items:center;min-height:38px;padding:3px 6px;box-sizing:border-box;border-bottom:1px solid #eef2f4;border-radius:5px}
 .matrix .level1>.rail{background:#eaf0f6;color:#183b56;margin:6px 0 2px;font-size:16px;font-weight:700}
 .matrix .level2>.rail{font-weight:650;background:#f7f9fc}
 .matrix .level3>.rail{color:#10695e;font-weight:700}
 .matrix .rail small{margin-inline-start:auto;color:#577084;font-size:12px;font-weight:500;padding:1px 7px}
 .matrix .rail .mark{border:1px solid #bbdcd7;background:#effbf7;border-radius:5px;color:#176957;margin-inline-start:auto;font-size:12px;font-weight:500}
 .matrix button.fold{display:inline-grid;place-items:center;min-width:26px;width:26px;height:26px;min-height:26px;border:0;box-shadow:none;padding:0;border-radius:6px;background:none;color:#254760;font:22px/1 Arial;cursor:pointer;margin:0}
 .matrix button.fold:hover{background:#d1e5eb}.matrix button.fold[aria-expanded=true]{transform:rotate(-90deg)}
 .matrix input[type=checkbox]{display:inline-block;width:17px;height:17px;min-width:17px;margin:0;padding:0;accent-color:#087568;cursor:pointer;box-shadow:none;appearance:auto}
 .matrix .perms{display:flex;flex-wrap:wrap;gap:8px;margin-block:4px 7px;padding:1px 14px}
 .matrix .perms label{display:flex;align-items:center;gap:8px;font-size:14px;font-weight:500;color:#425b70;margin:0;padding:4px 13px;border-radius:6px;background:#f5f7fa;border:1px solid #d7e2ea;width:auto;cursor:pointer}
 .matrix .perms label:has(:checked){color:#07594f;background:#e8f7f1;border-color:#b9ded1}
 .matrix .nest[hidden]{display:none!important}
 #pras-central.matrix[open]::after{display:none!important}
 #pras-central.matrix.assigned .level4:not(:has(>.rail input:checked)),#pras-central.matrix.assigned .directory-only{display:none}
 #pras-central.matrix .role-filter{border:1px solid #b8cfd4;background:white;box-shadow:none;color:#17525d;padding:4px 11px;border-radius:6px;cursor:pointer;font:600 13px "Segoe UI",Arial}
 #pras-central.matrix .actions{display:flex;align-items:center;background:#f6f9fb;margin:0;padding:12px 22px;gap:9px;border-top:1px solid #dce6ec}
 #pras-central.matrix .actions button{width:auto;min-width:96px;border-radius:8px;padding:8px 18px;font:600 15px "Segoe UI",Arial;margin:0;cursor:pointer;box-shadow:none}
 #pras-central.matrix #tree-save{background:#08695e;border:0;color:white}
 .matrix #tree-summary{margin-inline-end:auto;color:#405e72;font-size:14px}
 @media(max-width:620px){.matrix .nest{padding-right:4px;margin-right:6px}.matrix .rail{gap:5px}.matrix .rail small{display:none}.matrix #pras-central-tree{padding:8px}.matrix #tree-summary{font-size:11px}}
 `
 document.head.append(css)
 function el(tag,parent,text,cls){const e=document.createElement(tag);if(text)e.textContent=text;if(cls)e.className=cls;parent.append(e);return e}
 const save=el('button',footer,'حفظ التعيينات');save.type='button';save.id='tree-save'
 const summary=el('span',footer);summary.id='tree-summary';footer.prepend(summary)
 const print=el('button',footer,'Open Permissions PDF','secondary');print.type='button';print.id='tree-print-permissions';
 const portalsEn={pras:'Payments Management (PRAS)',budget:'Project Budgeting',pricing:'Supplier Pricing'};
 const rolesEn={treasury:'Treasury Reviewer',bank:'Bank Officer',creator:'Initiator',manager:'Department Manager',
   project:'Project Manager',finance:'Finance Approver',final:'Final Approver',procurement:'Purchasing Manager',
   cash:'Cash Custodian',accounting:'Accounting',report:'Reports',reviewer:'Reviewer',
   issuer:'Vendor PO Issuer',entry:'Data Entry',approver:'Final Approver'};
 const permissionsEn={add:'Add',edit:'Edit',delete:'Delete',review:'Review',approve:'Approve',post:'Post accounting entry',
   upload:'Upload bank transfer',proof:'Attach proof',issue:'Issue vendor purchase order',submit:'Send for Review',return:'Return',export:'Export',read:'Read'};
 const nameOf=u=>u.display_name||u.username||'User';
 const roleOf=u=>u.system_admin?'System Administrator':u.finance_admin?'Finance Manager':'Scoped portal roles only';
 function savedRows(data,keys){
   const rootNode={children:new Map()};
   for(const section of data.centers||[]){
     const company=String(section.company_id),department=String(section.department_id);
     for(const [portal,meta] of Object.entries(data.catalog||{})){
       if(Array.isArray(section.portals)&&!section.portals.includes(portal))continue;
       for(const [role,[label, ...permissions]] of Object.entries(meta.roles||{})){
         for(const permission of permissions){
           const parts=[company,department,portal,role,permission];
           if(!parts.every((_,idx)=>keys.has(parts.slice(0,idx+1).join('/'))))continue;
           const roleText=roleLabel(portal,role,label||rolesEn[role]||role);
           const rawPermission=language()==='en'?(permissionsEn[permission]||data.labels?.[permission]):(data.labels?.[permission]||permissionsEn[permission]);
           const direct=portal==='budget'?budgetDirect[role]?.[permission]:null;
           const permissionText=role==='report'&&reportChoices[portal]?.[permission]?tr(...reportChoices[portal][permission]):direct?tr(...direct):permissionLabel(portal,permission,rawPermission||permission);
           const display=[section.company,section.department,portalLabel(portal,meta),roleText,permissionText];
           let node=rootNode;
           parts.forEach((part,level)=>{
             if(!node.children.has(part))node.children.set(part,{children:new Map(),label:String(display[level]??part)});
             node=node.children.get(part);
           });
         }
       }
     }
   }
   const rows=[];
   const append=(node,level)=>{for(const child of node.children.values()){rows.push({level,label:child.label});append(child,level+1);}};
   append(rootNode,0);
   return rows;
 }
 function printable(user,data,saved){
   try{
    window.openPrasPermissionsPdf({name:data?.name||nameOf(user),workspaceRole:tr('دور المستخدم: ','Workspace role: ')+roleOf(user),rows:data?savedRows(data,saved):[],language:language()});
   }catch(error){status.textContent=error.message||'The permissions PDF could not be opened.';}
 }
 async function allSavedAssignmentRows(user,rpc){
  const sections=[
   ['pricing','Supplier Pricing'],
   ['budget','Project Budgeting'],
   ['pras','Payments Management (PRAS)']
  ];
  const results=await Promise.all(sections.map(async ([portal,title])=>{
   try{
    if(portal==='pras'){
     if((await rpc('pras_touch_session'))?.state!=='ready')throw Error('PRAS administrator verification is required');
    }
    const p_user=user.user_id;
    const data=portal==='pricing'?await rpc('pricing_assignment_read',{p_user}):await rpc('primary_portal_assignment_read',{p_user,p_portal:portal});
    if(!data?.catalog?.[portal])throw Error('No assignment summary received');
    const keys=portal==='pricing'?new Set(withPricingAncestors(data.active_paths)):new Set(data.keys||[]);
    // Scoped Budget/PRAS snapshots supply the portal path and its saved descendants;
    // the server-selected company and department are implicit in the response.
    if(portal!=='pricing'&&data.prefix&&keys.has(data.prefix)){
     const [company,dept]=data.prefix.split('/');
     keys.add(company);keys.add(company+'/'+dept);
    }
    const saved=savedRows({...data,catalog:{[portal]:data.catalog[portal]}},keys);
    return [{level:0,label:portalLabel(portal,data.catalog[portal])},...(saved.length?saved.map(row=>({...row,level:Math.min(4,row.level+1)})):[{level:1,label:tr('لا توجد صلاحيات محفوظة','No saved permissions')}])];
   }catch{
    throw Error('Could not load saved permissions for '+title+'. No partial report was created.');
   }
  }));
  return results.flat();
 }
 async function openAllSavedPdf(user,rpc,seq){
  let viewer;
  try{
   viewer=window.open('about:blank','_blank');
   if(!viewer)throw Error('Allow pop-ups to open the permissions PDF.');
   viewer.opener=null;
   viewer.document.title=tr('تحميل الصلاحيات المحفوظة','Loading saved permissions');
   viewer.document.body.textContent=tr('جارٍ تحميل الصلاحيات من البوابات الثلاث…','Loading saved permissions from all three workspaces…');
   print.disabled=true;
   await requireTreeSession(rpc);
   const rows=await allSavedAssignmentRows(user,rpc);
   if(seq!==run||viewer.closed){if(!viewer.closed)viewer.close();return;}
   window.openPrasPermissionsPdf({name:nameOf(user),workspaceRole:tr('الصلاحيات المحفوظة · كل البوابات','Saved permissions · all workspaces'),rows,existingViewer:viewer,language:language()});
  }catch(error){if(viewer&&!viewer.closed)viewer.close();if(seq===run)status.textContent=error.message||'The permissions PDF could not be opened.';}
  finally{if(seq===run)print.disabled=false;}
 }
 async function requireTreeSession(rpc){
  const verified=await rpc('can_manage_users');
  if(verified===true)return;
  const error=new Error('Sign in again as a verified System Administrator to manage assignments.');
  error.treeSession=true;
  throw error;
 }
 const withPricingAncestors=paths=>[...new Set((paths||[]).flatMap(path=>path.split('/').map((_,i,parts)=>parts.slice(0,i+1).join('/'))))];
 async function readAssignmentWorkspaces(rpc,userId){
  const [oldResult,pricingResult]=await Promise.allSettled([
   rpc('tree_read',{p_user:userId}),rpc('pricing_assignment_read',{p_user:userId})
  ]);
  const legacy=oldResult.status==='fulfilled'?oldResult.value:null;
  const pricing=pricingResult.status==='fulfilled'?pricingResult.value:null;
  const catalog={...legacy?.catalog};
  // Never use the retired Pricing catalog as a fallback.
  delete catalog.pricing;
  if(pricing?.catalog?.pricing)catalog.pricing=pricing.catalog.pricing;
  return {legacy,pricing,catalog};
 }
 let run=0
 window.openCentralTree=async(user,rpc,{workspaceOnly=false,portal=null,primaryOnly=false}={})=>{
 const seq=++run
 document.getElementById('pras-central-close').onclick=()=>dialog.close()
 dialog.onclose=()=>{++run}
 dialog.classList.add('matrix');dialog.lang=language();dialog.dir=tr('rtl','ltr');
 root.replaceChildren();summary.textContent='';title.textContent=assignmentTitle();
 el('span',title,tr('إدارة الصلاحيات','Access management'));
 const locale=el('button',title,tr('English','العربية'));locale.type='button';
 locale.setAttribute('aria-label',tr('عرض الشاشة بالإنجليزية','Show this screen in Arabic'));
 locale.onclick=()=>{
   if(root.inert||(!save.disabled&&!confirm(tr('تجاهل الاختيارات غير المحفوظة؟','Discard unsaved selections?'))))return;
   try{localStorage.setItem(localeKey,tr('en','ar'))}catch{return}
   document.querySelectorAll('[data-assignment-label]').forEach(button=>{button.title=assignmentTitle();button.setAttribute('aria-label',button.title)});
   void window.openCentralTree(user,rpc,{workspaceOnly,portal,primaryOnly});
 };
 save.textContent=tr('حفظ التعيينات','Save assignments');print.textContent=tr('فتح ملف الصلاحيات','Open Permissions PDF');
 status.textContent=tr('جارٍ تحميل التعيينات…','Loading assignments…');save.disabled=true;print.disabled=true;print.onclick=null
 document.getElementById('pras-central-close').textContent=tr('إغلاق','Close')
 if(!dialog.open)dialog.showModal()
 save.hidden=workspaceOnly; root.hidden=workspaceOnly
 if(workspaceOnly){status.textContent=tr('هذا الحساب مخصّص لإدارة النظام، ولا تُمنح له صلاحيات تشغيل البوابات.','The System Administrator cannot be assigned portal workflow permissions.');print.disabled=false;print.onclick=()=>printable(user,null,null);return}
 try{
 await requireTreeSession(rpc)
 if(seq!==run)return
 print.disabled=false;print.onclick=()=>openAllSavedPdf(user,rpc,seq);
 const requestedPortal=portal||(primaryOnly&&sessionStorage.getItem('pras-first-entry-company')?'pras':'pricing');
 const loadSelected=async()=>{
  if(!primaryOnly)return readAssignmentWorkspaces(rpc,user.user_id);
  try{
   if(requestedPortal==='pras')await rpc('pras_touch_session');
   const result=requestedPortal==='pricing'
    ?await rpc('pricing_assignment_read',{p_user:user.user_id})
    :await rpc('primary_portal_assignment_read',{p_user:user.user_id,p_portal:requestedPortal});
   return {legacy:requestedPortal==='pricing'?null:result,pricing:requestedPortal==='pricing'?result:null,catalog:result?.catalog||{}};
  }catch{return {legacy:null,pricing:null,catalog:{}};}
 };
 const [{legacy,pricing:pricingData,catalog},org]=await Promise.all([
  loadSelected(),
  primaryOnly?rpc('employee_home_read',{p_user:user.user_id}).catch(()=>null):Promise.resolve(null)
 ]);
 if(seq!==run)return;
 const fixedTabs={pricing:{title:'Supplier Pricing'},budget:{title:'Project Budgeting'},pras:{title:'PRAS'}};
 const allPortals=Object.entries(primaryOnly?{...fixedTabs,...catalog}:catalog);
 const portalKeys=allPortals.map(([key])=>key);
 if(portal&&!portalKeys.includes(portal))throw Error('Unavailable workspace');
 const pending=sessionStorage.getItem('pras-first-entry-company');
 portal=portal||(primaryOnly?requestedPortal:pending&&portalKeys.includes('pras')?'pras':portalKeys[0]);
 if(!portal)throw Error('No configured workspaces');
 const tabs=el('div',root,'','workspace-tabs');tabs.setAttribute('role','group');tabs.setAttribute('aria-label',tr('تعيينات البوابات','Workspace assignments'));
 for(const [key,meta] of allPortals){
  const tab=el('button',tabs,portalLabel(key,meta)||key,'workspace-tab');tab.type='button';
  tab.dataset.workspace=key;tab.setAttribute('aria-pressed',String(key===portal));
  tab.onclick=()=>{
   if(key===portal)return;
   if(root.inert||(!save.disabled&&!confirm(tr('تجاهل الاختيارات غير المحفوظة لهذه البوابة؟','Discard unsaved selections in this workspace?'))))return;
   void window.openCentralTree(user,rpc,{workspaceOnly,portal:key,primaryOnly});
  };
 }
 if(primaryOnly){
  const header=el('div',root,'','rail');
  el('strong',header,user.display_name||user.username||user.email);
  if(pending){
   const back=el('button',header,tr('العودة إلى براس','Return to PRAS'));back.type='button';
   back.onclick=()=>{
    if(root.inert||(!save.disabled&&!confirm(tr('تجاهل الاختيارات غير المحفوظة؟','Discard unsaved selections?'))))return;
    sessionStorage.removeItem('pras-first-entry-company');
    window.top.location.href='./payments-management.html?first_entry_company='+encodeURIComponent(pending);
   };
  }
  if(!org){status.textContent=tr('تعذّر قراءة الشركة والقسم الأساسيين.','Could not load the primary company and department.');return;}
  if(!org.home){status.textContent=tr('حدّد الشركة والقسم الأساسيين في تعديل المستخدم أولاً.','Set the primary company and department in Edit User first.');return;}
  const company=org.choices?.find(c=>c.id===org.home.company_id);
  const dept=company?.departments?.find(d=>String(d.id)===String(org.home.department_id));
  el('span',header,[company?.name,dept?.name].filter(Boolean).join(' / '));
 }
 if(!catalog[portal]){
  status.textContent=tr('تعيينات هذه البوابة غير متاحة لهذا الحساب حالياً. لم يتغيّر أي وصول.','Assignment management for this workspace is unavailable to this account. No access changed.');
  return;
 }
 let data=portal==='pricing'
  ?{...pricingData,keys:withPricingAncestors(pricingData.active_paths)}
  :{...legacy,centers:[...(legacy.centers||[]),...(legacy.directory_only||[])].sort((a,b)=>
    a.company.localeCompare(b.company)||a.company_id.localeCompare(b.company_id)||a.department.localeCompare(b.department))};
 data.catalog={[portal]:catalog[portal]};
 const home=primaryOnly?org.home:data.home_organization;
 if(primaryOnly){
  data.centers=data.centers.filter(x=>x.company_id===home.company_id&&String(x.shared_department_id??x.department_id)===String(home.department_id));
  if(!data.centers.length){
   status.textContent=tr('هذه البوابة لا تتوفر للقسم الأساسي.','This workspace is not available for the primary department.');return;
  }
 }else if(home)data.centers.sort((a,b)=>Number(b.company_id===home.company_id&&b.department_id===home.department_id)-Number(a.company_id===home.company_id&&a.department_id===home.department_id));
 const allowed=Array.isArray(data.available_paths)?new Set(data.available_paths):null;
 const canSave=!primaryOnly||data.editable!==false;
 const values=new Set(data.keys),opened=new Set(),nodes=new Map(),reportMirrors=new Map(),rolePresets=new Map()
 let old=new Set(values)

 const effective=k=>k.split('/').every((x,i,t)=>portal&&i<3||values.has(t.slice(0,i+1).join('/')))
 const diff=()=>{
  const edits=new Map([...nodes.keys()].filter(k=>old.has(k)!==values.has(k)).map(path=>[path,{path,checked:values.has(path)}]));
  if(portal)for(const {path,checked} of [...edits.values()]){
   const parts=path.split('/');
   if(checked)for(let i=1;i<=3;i++){
    const ancestor=parts.slice(0,i).join('/');
    if(!old.has(ancestor))edits.set(ancestor,{path:ancestor,checked:true});
   }
  }
  return [...edits.values()];
 }
 const help=tr('افتح الفرع بالسهم، وحدّد الصلاحيات المطلوبة واحفظ. الإجراءات غير الجاهزة تبقى مقفلة.','Expand with the arrow. Select permissions and save. Unsupported actions stay locked.')
 function sync(){
 let roles=0,permissions=0
 for(const [path,{box,mark}] of nodes){
 const depth=path.split('/').length
 box.checked=values.has(path)
 const on=effective(path)
 if(on&&depth===5)permissions++
 if(on&&depth===4&&!(path.split('/')[2]==='budget'&&budgetDirect[path.split('/')[3]])&&!(path.split('/')[2]==='pras'&&path.split('/')[3]==='report'))roles++
 if(mark){
 const count=[...values].filter(k=>k.startsWith(path+'/')&&k.split('/').length===5&&effective(k)).length
 mark.className=count?'mark':''
 mark.textContent=count?tr(count+' محددة',count+' selected'):box.checked&&!on?tr('بانتظار تفعيل الفرع','Parent not selected'):depth===4?tr('دون صلاحيات','No permissions'):tr(['','','شركة','قسم','بوابة'][depth]||'',['','','Company','Department','Portal'][depth]||'')
 }}
 summary.textContent=tr(roles+' أدوار محددة • '+permissions+' صلاحيات محددة',roles+' selected roles • '+permissions+' selected permissions')
 for(const [path,list] of reportMirrors)for(const box of list)box.checked=values.has(path);
 save.disabled=!canSave||!diff().length
 }
 function check(parent,path,name){
 const box=el('input',parent);box.type='checkbox';box.disabled=!canSave;box.dataset.key=path;box.setAttribute('aria-label',name)
 nodes.set(path,{box})
 box.onchange=()=>{
  if(box.checked){values.add(path);for(const key of rolePresets.get(path)||[]){values.add(key);values.add(key.split('/').slice(0,4).join('/'));}}
  else for(const key of [...values])if(key===path||key.startsWith(path+'/'))values.delete(key);
  status.textContent=help;sync()
 }
 }
 function appendReportChoices(parent,storageParent,pk,meta,portalKey){
 const labels=reportChoices[portalKey];
 const reportRole=pk+'/report';
 const actions=(meta.roles?.report||[]).slice(1).filter(action=>labels[action]&&(!allowed||allowed.has(reportRole+'/'+action)));
 if(!actions.length)return [];
 if(!nodes.has(reportRole)){
  const storage=el('div',storageParent);storage.hidden=true;check(storage,reportRole,'');
  for(const action of actions)check(storage,reportRole+'/'+action,'');
 }
 for(const action of actions){
  const path=reportRole+'/'+action,text=tr(...labels[action]),row=el('label',parent);
  const box=el('input',row);box.type='checkbox';box.disabled=!canSave;box.dataset.reportPermission=path;
  box.setAttribute('aria-label',text);row.append(text);
  if(!reportMirrors.has(path))reportMirrors.set(path,[]);
  reportMirrors.get(path).push(box);
  box.onchange=()=>{
   if(!canSave)return;
   if(box.checked)values.add(path);else values.delete(path);
   if(actions.some(x=>values.has(reportRole+'/'+x)))values.add(reportRole);else values.delete(reportRole);
   status.textContent=help;sync();
  };
 }
 return actions.map(action=>reportRole+'/'+action);
 }
 function branch(parent,path,name,open=false){
 const depth=path.split('/').length
 const wrap=el('div',parent,'','limb level'+depth),rail=el('div',wrap,'','rail')
 const fold=el('button',rail,'‹','fold');fold.type='button';fold.dataset.fold=path;fold.setAttribute('aria-label',tr('فتح أو إغلاق ','Expand or collapse ')+name)
 if(!portal||depth>2)check(rail,path,name);el('span',rail,name);if(nodes.has(path))nodes.get(path).mark=el('small',rail)
 const nest=el('div',wrap,'',depth===4?'nest perms':'nest')
 function expand(v){nest.hidden=!v;fold.setAttribute('aria-expanded',String(v));if(v)opened.add(path);else opened.delete(path)}
 expand(open)
 fold.onclick=()=>expand(!opened.has(path))
 return nest
 }
 dialog.classList.remove('assigned')
 const identity=el('div',root,'','rail');identity.hidden=primaryOnly;const toggle=el('button',identity,'‹','fold');toggle.type='button';toggle.setAttribute('aria-expanded','true');toggle.setAttribute('aria-label',tr('الموظف','Employee'))
 el('strong',identity,data.name);el('small',identity,tr('الموظف','Employee'))
 const filter=el('button',identity,tr('عرض الأدوار المعيّنة فقط','Show assigned roles only'),'role-filter')
 filter.type='button'
 filter.onclick=()=>{
 const filtered=dialog.classList.toggle('assigned')
 filter.setAttribute('aria-pressed',String(filtered))
 filter.textContent=filtered?tr('عرض كل الأدوار','Show all roles'):tr('عرض الأدوار المعيّنة فقط','Show assigned roles only')
 }
 if(pending && data.centers.some(x=>x.company_id===pending)){
   const back=el('button',identity,tr('العودة إلى براس','Return to PRAS'))
   back.type='button'
   back.onclick=()=>{
     sessionStorage.removeItem('pras-first-entry-company')
     window.top.location.href='./payments-management.html?first_entry_company='+encodeURIComponent(pending)
   }
   data.centers.sort((a,b)=>Number(b.company_id===pending)-Number(a.company_id===pending))
 }
 const companies=el('div',root);toggle.onclick=()=>{companies.hidden=!companies.hidden;toggle.setAttribute('aria-expanded',String(!companies.hidden))}
 const groups=new Map()
 for(const x of data.centers){
 if(!primaryOnly&&!groups.has(x.company_id))groups.set(x.company_id,branch(companies,x.company_id,x.company,true))
 const dp=x.company_id+'/'+x.department_id
 if(Array.isArray(x.portals)&&x.portals.length===0){
   const row=el('div',primaryOnly?companies:groups.get(x.company_id),'','rail directory-only');
   el('span',row,x.department);
   el('small',row,tr('لا توجد بوابة متاحة للتعيين','No workspace available for assignment'));
   continue;
 }
 if(portal&&Array.isArray(x.portals)&&!x.portals.includes(portal))continue;
 const dept=primaryOnly?companies:branch(groups.get(x.company_id),dp,x.department,!!home&&x.company_id===home.company_id&&x.department_id===home.department_id)
 for(const [portalKey,meta] of Object.entries(data.catalog)){
 if(Array.isArray(x.portals)&&!x.portals.includes(portalKey))continue
 const pk=dp+'/'+portalKey,sub=portal?dept:branch(dept,pk,meta.title,false)
 const roleEntries=Object.entries(meta.roles).filter(([role])=>portalKey!=='budget'||['controller','entry','reviewer','approver','report'].includes(role));
 if(portalKey==='budget'){
  const order=['controller','entry','reviewer','procurement_manager','approver','actuals','report'];
  const orderOf=key=>order.includes(key)?order.indexOf(key):order.length;
  roleEntries.sort(([l],[r])=>orderOf(l)-orderOf(r));
 }
 for(const [role,[label,...actions]] of roleEntries){
 if(reportChoices[portalKey]&&role==='report')continue;
 const key=pk+'/'+role, visible=(allowed?actions.filter(a=>allowed.has(key+'/'+a)):actions).filter(a=>portalKey!=='budget'||role!=='reviewer'||a==='review');
 const direct=portalKey==='budget'?budgetDirect[role]:null;
 if(direct){
  if(!visible.length)continue;
  const group=el('div',sub,'','limb level4');el('strong',group,tr('صلاحيات مستقلة','Independent permissions'));
  const storage=el('div',group);storage.hidden=true;check(storage,key,'');
  const list=el('div',group,'','nest perms');
  for(const a of visible){
   const path=key+'/'+a,lab=el('label',list),title=direct[a]?tr(...direct[a]):permissionLabel(portalKey,a,data.labels[a]);
   check(lab,path,title);lab.append(title);
   const box=nodes.get(path).box,onChange=box.onchange;
   box.onchange=()=>{onChange();if(visible.some(action=>values.has(key+'/'+action)))values.add(key);else values.delete(key);sync();};
  }
  continue;
 }
 if(!visible.length){
  if(primaryOnly){
   const row=el('div',sub,'','rail directory-only');
   el('span',row,roleLabel(portalKey,role,label));
   el('small',row,tr('غير متاح لهذا القسم','Unavailable for this department'));
  }
  continue;
 }
 const items=branch(sub,key,roleLabel(portalKey,role,label),false);
 for(const a of visible){const lab=el('label',items),label=permissionLabel(portalKey,a,data.labels[a]);check(lab,key+'/'+a,label);lab.append(label)}
 if(portalKey==='budget'){
  el('small',items,role==='controller'?tr('جميع أقسام الشركة: إنشاء وتعديل وإرسال ومتابعة الموازنات وإدخال التكاليف الفعلية دون اعتماد.','All company departments: create, edit, submit, follow up and enter actual costs without approval.'):role==='approver'?tr('المدير المالي يرى التقارير الخمسة تلقائياً ضمن شركته؛ التصدير مستقل.','Finance Manager sees all five reports automatically within the assigned company; export is independent.'):role==='reviewer'?tr('عرض موازنات القسم فقط، دون تعديل أو اعتماد.','View department budgets only; no edit or approval.'):tr('إنشاء وعرض موازنات القسم المصرّح به.','Create and view budgets in the assigned department.'));
 }
 const reports=role!=='controller'&&reportChoices[portalKey]&&(portalKey!=='budget'||role==='approver')?appendReportChoices(items,sub,pk,meta,portalKey):[];
 // Checking a Budget workflow role must not automatically select any report.
 rolePresets.set(key,[...visible.map(a=>key+'/'+a),...(portalKey==='budget'?[]:reports)]);
 }
 }}
 status.textContent=canSave?help:tr('عرض فقط. جلسة التحقق غير نشطة. سجّل الدخول من الرئيسية من جديد.','Read only. Your verified session is not active. Sign in again from Workspace Home.');sync()
 save.onclick=async()=>{
 const edits=diff();if(!canSave||!edits.length)return
 const portals=[...new Set(edits.map(e=>e.path.split('/')[2]).filter(Boolean))]
 if(portals.length && !confirm(tr('حفظ التعيينات لهذه البوابة؟','Save assignments for this workspace?')+'\n'+portals.map(k=>portalLabel(k,data.catalog[k])).join(', ')))return
 save.disabled=true;root.inert=true
 try{
 await requireTreeSession(rpc)
 if(seq!==run)return
 const selectedPricing=()=>[...new Set([
  ...[...values].filter(path=>path.split('/').length===5&&path.split('/')[2]==='pricing'&&allowed?.has(path)&&effective(path)),
  ...(primaryOnly?(data.active_paths||[]).filter(path=>!path.startsWith(home.company_id+'/'+home.department_id+'/')):[])
 ])]
 const fresh=portal==='pricing'
  ?await rpc('pricing_assignment_save',{p_user:user.user_id,p_version:data.version,p_paths:selectedPricing()})
  :primaryOnly?await rpc('primary_portal_assignment_save',{p_user:user.user_id,p_portal:portal,p_version:data.version,p_edits:edits.filter(edit=>edit.path.split('/').length>=3)})
  :await rpc('tree_save',{p_user:user.user_id,p_version:data.version,p_edits:edits})
 if(seq!==run)return
 data.version=fresh.version;if(portal==='pricing')data.active_paths=fresh.active_paths;old=new Set(portal==='pricing'?withPricingAncestors(fresh.active_paths):fresh.keys);values.clear();for(const k of old)values.add(k)
 status.textContent=tr('تم حفظ التعيينات','Assignments saved')

 }catch(error){if(seq===run)status.textContent=error.treeSession?error.message:tr('تعذّر الحفظ. أعد فتح الشاشة للتحقق من أحدث التعيينات.','Could not save. Reopen the screen to check the latest assignments.')}
 finally{root.inert=false;sync()}
 }
 }catch(error){if(seq===run)status.textContent=error.treeSession?error.message:tr('تعذّر فتح تعيينات الموظف.','Could not open employee assignments.')}
 }
})()
