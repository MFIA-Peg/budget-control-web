(()=>{
 const dialog=document.getElementById('pras-central')
 const root=document.getElementById('pras-central-tree'),title=document.getElementById('pras-central-title'),status=document.getElementById('pras-central-instruction')
 const footer=dialog.querySelector('.actions')
 const css=document.createElement('style')
 css.textContent=`
 #pras-central.matrix{direction:rtl;background:white;border:1px solid #d4dfe7;border-radius:17px;padding:0;width:min(990px,96vw);max-width:96vw;max-height:95vh;box-shadow:0 20px 80px #0a23354a;font:15px/1.5 "Segoe UI",Tahoma,Arial;color:#173348;overflow:hidden;text-align:right}
 #pras-central.matrix[open]{display:flex;flex-direction:column}
 #pras-central.matrix::backdrop{background:#102c4099;backdrop-filter:blur(3px)}
 .matrix #pras-central-title{margin:0;color:#fff;background:#112f43;font:700 21px "Segoe UI",Arial;padding:15px 25px;display:flex;align-items:center;gap:13px}
 .matrix #pras-central-title span{font-size:13px;font-weight:500;color:#aae3d4;margin-inline-start:auto}
 .matrix #pras-central-instruction{background:#edf6f6;color:#23575e;margin:0;padding:10px 25px;font-size:14px}
 .matrix #pras-central-tree{display:block;overflow:auto;flex:1;padding:12px 22px;max-height:none;background:white;margin:0}
 .matrix .limb{margin:0;padding:0;background:transparent;border:0}
 .matrix .nest{margin:0 17px 1px 0;padding:0 16px 0 0;border-right:1px solid #c7d7df}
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
 const rolesEn={treasury:'Treasury Reviewer',bank:'Bank Officer',creator:'Requester',manager:'Department Manager',
   project:'Project Manager',finance:'Finance Approver',final:'Final Approver',procurement:'Purchasing Manager',
   cash:'Cash Custodian',accounting:'Accounting',report:'Reports',reviewer:'Reviewer',
   issuer:'Vendor PO Issuer',entry:'Data Entry',approver:'Final Approver'};
 const permissionsEn={add:'Add',edit:'Edit',delete:'Delete',review:'Review',approve:'Approve',post:'Post accounting entry',
   upload:'Upload bank transfer',proof:'Attach proof',issue:'Issue vendor purchase order',return:'Return',export:'Export',read:'Read'};
 const nameOf=u=>u.display_name||u.username||'User';
 const roleOf=u=>u.system_admin?'System Administrator':u.finance_admin?'Finance Manager':'Scoped portal roles only';
 function savedRows(data,keys){
   const rootNode={children:new Map()};
   for(const section of data.centers||[]){
     const company=String(section.company_id),department=String(section.department_id);
     for(const [portal,meta] of Object.entries(data.catalog||{})){
       if(Array.isArray(section.portals)&&!section.portals.includes(portal))continue;
       for(const [role,[, ...permissions]] of Object.entries(meta.roles||{})){
         for(const permission of permissions){
           const parts=[company,department,portal,role,permission];
           if(!parts.every((_,idx)=>keys.has(parts.slice(0,idx+1).join('/'))))continue;
           const display=[section.company,section.department,portalsEn[portal]||portal,rolesEn[role]||role,permissionsEn[permission]||permission];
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
    window.openPrasPermissionsPdf({name:data?.name||nameOf(user),workspaceRole:'Workspace role: '+roleOf(user),rows:data?savedRows(data,saved):[]});
   }catch(error){status.textContent=error.message||'The permissions PDF could not be opened.';}
 }
 async function requireTreeSession(rpc){
  const result=await rpc('pras_touch_session');
  if(result?.state==='ready')return;
  const error=new Error(result?.state==='denied'
   ?'لا تملك صلاحية إدارة التعيينات في براس.'
   :'جدّد تسجيل دخول مدير النظام برمز تطبيق المصادقة، ثم افتح التعيينات من جديد.');
  error.treeSession=true;
  throw error;
 }
 let run=0
 window.openCentralTree=async(user,rpc,{workspaceOnly=false}={})=>{
 const seq=++run
 document.getElementById('pras-central-close').onclick=()=>dialog.close()
 dialog.onclose=()=>{++run}
 dialog.classList.add('matrix');root.replaceChildren();summary.textContent='';title.textContent='تعيينات المستخدم';el('span',title,'إدارة الصلاحيات')
 status.textContent='جارٍ تحميل التعيينات…';save.disabled=true;print.disabled=true;print.onclick=null
 document.getElementById('pras-central-close').textContent='إغلاق'
 if(!dialog.open)dialog.showModal()
 save.hidden=workspaceOnly; root.hidden=workspaceOnly
 if(workspaceOnly){status.textContent='هذا الحساب مخصّص لإدارة النظام، ولا تُمنح له صلاحيات تشغيل البوابات.';print.disabled=false;print.onclick=()=>printable(user,null,null);return}
 try{
 await requireTreeSession(rpc)
 if(seq!==run)return
 const data=await rpc('tree_read',{p_user:user.user_id})
 if(seq!==run)return
 data.centers=[...(data.centers||[]),...(data.directory_only||[])].sort((a,b)=>
  a.company.localeCompare(b.company)||a.company_id.localeCompare(b.company_id)||a.department.localeCompare(b.department));
 const values=new Set(data.keys),opened=new Set(),nodes=new Map()
 let old=new Set(values)
 print.disabled=false;print.onclick=()=>printable(user,data,old)
 const effective=k=>k.split('/').every((x,i,t)=>values.has(t.slice(0,i+1).join('/')))
 const diff=()=>[...nodes.keys()].filter(k=>old.has(k)!==values.has(k)).map(path=>({path,checked:values.has(path)}))
 const help='السهم لفتح الفرع وإغلاقه فقط. في براس تُمنح فقط الصلاحيات التي تحدّدها لكل شركة وقسم. الموازنات والتسعير قد تحتاجان تفعيل الوصول الأساسي من إعدادات البوابات الحالية.'
 function sync(){
 let roles=0,permissions=0
 for(const [path,{box,mark}] of nodes){
 const depth=path.split('/').length
 box.checked=values.has(path)
 const on=effective(path)
 if(on&&depth===5)permissions++
 if(on&&depth===4)roles++
 if(mark){
 const count=[...values].filter(k=>k.startsWith(path+'/')&&k.split('/').length===5&&effective(k)).length
 mark.className=count?'mark':''
 mark.textContent=count?(count===1?'صلاحية واحدة':count===2?'صلاحيتان':count+' صلاحيات'):box.checked&&!on?'بانتظار تفعيل الفرع':depth===4?'دون صلاحيات':['','شركة','قسم','بوابة'][depth]
 }}
 summary.textContent=roles+' أدوار مفعّلة   •   '+permissions+' صلاحيات نافذة'
 save.disabled=!diff().length
 }
 function check(parent,path,name){
 const box=el('input',parent);box.type='checkbox';box.dataset.key=path;box.setAttribute('aria-label',name)
 nodes.set(path,{box})
 box.onchange=()=>{if(box.checked)values.add(path);else values.delete(path);status.textContent=help;sync()}
 }
 function branch(parent,path,name,open=false){
 const depth=path.split('/').length
 const wrap=el('div',parent,'','limb level'+depth),rail=el('div',wrap,'','rail')
 const fold=el('button',rail,'‹','fold');fold.type='button';fold.dataset.fold=path;fold.setAttribute('aria-label','فتح أو إغلاق '+name)
 check(rail,path,name);el('span',rail,name);nodes.get(path).mark=el('small',rail)
 const nest=el('div',wrap,'',depth===4?'nest perms':'nest')
 function expand(v){nest.hidden=!v;fold.setAttribute('aria-expanded',String(v));if(v)opened.add(path);else opened.delete(path)}
 expand(open)
 fold.onclick=()=>expand(!opened.has(path))
 return nest
 }
 dialog.classList.remove('assigned')
 const identity=el('div',root,'','rail');const toggle=el('button',identity,'‹','fold');toggle.type='button';toggle.setAttribute('aria-expanded','true');toggle.setAttribute('aria-label','المستخدم')
 el('strong',identity,data.name);el('small',identity,'المستخدم')
 const filter=el('button',identity,'عرض الأدوار المعيّنة فقط','role-filter')
 filter.type='button'
 filter.onclick=()=>{
 const filtered=dialog.classList.toggle('assigned')
 filter.setAttribute('aria-pressed',String(filtered))
 filter.textContent=filtered?'عرض كل الأدوار':'عرض الأدوار المعيّنة فقط'
 }
 const pending=sessionStorage.getItem('pras-first-entry-company')
 if(pending && data.centers.some(x=>x.company_id===pending)){
   const back=el('button',identity,'العودة إلى براس')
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
 if(!groups.has(x.company_id))groups.set(x.company_id,branch(companies,x.company_id,x.company,true))
 const dp=x.company_id+'/'+x.department_id
 if(Array.isArray(x.portals)&&x.portals.length===0){
   const row=el('div',groups.get(x.company_id),'','rail directory-only');
   el('span',row,x.department);
   el('small',row,'No workspace available for assignment');
   continue;
 }
 const dept=branch(groups.get(x.company_id),dp,x.department,false)
 for(const [portal,meta] of Object.entries(data.catalog)){
 if(Array.isArray(x.portals)&&!x.portals.includes(portal))continue
 const pk=dp+'/'+portal,sub=branch(dept,pk,meta.title,false)
 for(const [role,[label,...actions]] of Object.entries(meta.roles)){
 const displayLabel=portal==='pras'&&role==='finance'?'Finance Manager (Finance Approver)':label
 const key=pk+'/'+role,items=branch(sub,key,displayLabel,false)
 for(const a of actions){const lab=el('label',items);check(lab,key+'/'+a,data.labels[a]);lab.append(data.labels[a])}
 }
 }}
 status.textContent=help;sync()
 save.onclick=async()=>{
 const edits=diff();if(!edits.length)return
 const portals=[...new Set(edits.map(e=>e.path.split('/')[2]).filter(Boolean))]
 if(portals.length && !confirm('حفظ التعيينات للبوابات التالية فقط؟ راجع الشركة والقسم والدور والصلاحيات قبل الحفظ.\n'+portals.map(k=>data.catalog[k].title).join('، ')))return
 save.disabled=true;root.inert=true
 try{
 await requireTreeSession(rpc)
 if(seq!==run)return
 const fresh=await rpc('tree_save',{p_user:user.user_id,p_version:data.version,p_edits:edits})
 if(seq!==run)return
 data.version=fresh.version;old=new Set(fresh.keys);values.clear();for(const k of old)values.add(k)
 status.textContent='تم حفظ التعيينات'

 }catch(error){if(seq===run)status.textContent=error.treeSession?error.message:'تعذّر الحفظ. تحقّق من فصل المهام وحداثة التعيينات. أعد فتح الشجرة للتحقق من آخر التعديلات.'}
 finally{root.inert=false;sync()}
 }
 }catch(error){if(seq===run)status.textContent=error.treeSession?error.message:'تعذّر فتح صلاحيات هذا المستخدم. تأكّد أنه حساب نشط بغير دور مدير النظام.'}
 }
})()
