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
 #pras-central.matrix.assigned .level4:not(:has(>.rail input:checked)){display:none}
 #pras-central.matrix .role-filter{border:1px solid #b8cfd4;background:white;box-shadow:none;color:#17525d;padding:4px 11px;border-radius:6px;cursor:pointer;font:600 13px "Segoe UI",Arial}
 #pras-central.matrix .actions{display:flex;align-items:center;background:#f6f9fb;margin:0;padding:12px 22px;gap:9px;border-top:1px solid #dce6ec}
 #pras-central.matrix .actions button{width:auto;min-width:96px;border-radius:8px;padding:8px 18px;font:600 15px "Segoe UI",Arial;margin:0;cursor:pointer;box-shadow:none}
 #pras-central.matrix #tree-save{background:#08695e;border:0;color:white}
 .matrix #tree-summary{margin-inline-end:auto;color:#405e72;font-size:14px}
 @media(max-width:620px){.matrix .nest{padding-right:4px;margin-right:6px}.matrix .rail{gap:5px}.matrix .rail small{display:none}.matrix #pras-central-tree{padding:8px}.matrix #tree-summary{font-size:11px}}
 `
 document.head.append(css)
 function el(tag,parent,text,cls){const e=document.createElement(tag);if(text)e.textContent=text;if(cls)e.className=cls;parent.append(e);return e}
 const save=el('button',footer,'إضافة الدور المحدد');save.type='button';save.id='tree-save'
 const summary=el('span',footer);summary.id='tree-summary';footer.prepend(summary)
 let run=0
 window.openCentralTree=async(user,rpc)=>{
 const seq=++run
 dialog.classList.add('matrix');root.replaceChildren();summary.textContent='';title.textContent='تعيينات المستخدم';el('span',title,'براس   /   إدارة الصلاحيات')
 status.textContent='جارٍ تحميل التعيينات…';save.disabled=true
 document.getElementById('pras-central-close').textContent='إغلاق'
 if(!dialog.open)dialog.showModal()
 try{
 const [companies,directory]=await Promise.all([rpc('pras_first_entry'),rpc('pras_functional_directory')])
 if(seq!==run)return
 const member=directory.users.find(m=>m.id===user.user_id)
 if(!member)throw Error('Unavailable member')
 const pending=sessionStorage.getItem('pras-first-entry-company')
 const assigned=directory.assignments.filter(a=>a.user_id===member.id)
 el('strong',root,member.name || member.email)
 let selected
 function branch(parent,name,open){
   const section=el('details',parent,'','limb')
   section.open=open
   el('summary',section,name,'rail')
   return el('div',section,'','nest')
 }
 for(const c of companies){
   if(pending && pending!==c.id)continue
   const company=branch(root,c.name,true)
   const current=assigned.filter(a=>a.company_id===c.id)
   for(const a of current){
     const role=directory.roles.find(r=>r.id===a.role_id)
     const dept=directory.departments.find(d=>d.id===String(a.department_id))
     const project=directory.projects.find(p=>p.id===String(a.project_id))
     const unit=directory.units.find(u=>u.id===a.unit_id)
     el('p',company,['تعيين قائم',role?.name,unit?.name,dept?.name,project?.name].filter(Boolean).join(' · '))
   }
   if(![c.departments,c.banks,c.budgets,c.roles,c.policy].every(Boolean)){
     el('p',company,'أكمل تعريفات الشركة في براس أولًا.')
     continue
   }
   for(const id of c.centers){
     const dept=directory.departments.find(d=>d.id===id)
     if(!dept)continue
     const portal=branch(branch(company,dept.name,false),'PRAS',true)
     for(const role of directory.roles){
       const label=el('label',portal,'','rail')
       const box=el('input',label)
       box.type='radio'
       box.name='pras-new-role'
       const exists=current.some(a=>a.role_id===role.id && String(a.department_id)===id && a.project_id==null)
       box.disabled=exists
       el('span',label,role.name+(exists?' · معيّن':''))
       el('small',label,Object.entries(role.permissions).map(([key,v])=>key+' ('+Array.isArray(v)?v.join(', '):String(v)+')').join(' · '))
       box.onchange=()=>{
         selected={p_id:null,p_user:member.id,p_role:role.id,p_company:c.id,p_department:id,p_project:null,p_grant:!member.pras_access}
         summary.textContent=[c.name,dept.name,role.name].join(' · ')
         save.disabled=false
       }
     }
   }
 }
 if(pending){
   const back=el('button',root,'العودة إلى براس')
   back.type='button'
   back.onclick=()=>{
     sessionStorage.removeItem('pras-first-entry-company')
     window.top.location.href='./payments-management.html?first_entry_company='+encodeURIComponent(pending)
   }
 }
 status.textContent='اختر دورًا لإضافته على مستوى القسم. تبقى التعيينات الحالية كما هي.'+
   (member.pras_access?'':' سيمنح الحفظ أيضًا حق دخول براس.')
 save.onclick=async()=>{
   if(seq!==run || !selected)return
   if(!member.pras_access && !confirm('منح '+(member.name || member.email)+' حق دخول براس مع الدور المحدد؟'))return
   save.disabled=true
   root.inert=true
   try{
     await rpc('pras_save_scoped_assignment',selected)
     if(seq===run)await window.openCentralTree(user,rpc)
   }catch{
     if(seq===run)status.textContent='تعذّر حفظ الدور. تحقّق من الصلاحيات والمصادقة وأعد فتح الشجرة.'
   }finally{root.inert=false}
 }
 }catch{if(seq===run)status.textContent='تعذّر فتح صلاحيات هذا المستخدم.'}
 }
})()
