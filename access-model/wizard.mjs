export function createAssignmentWizard(catalog) {
  const state = {departmentId:'',portalIds:[],roleIds:{},permissions:{}};
  const copy = () => structuredClone(state);
  const find = (items,id) => items.find(item=>item.id===id);
  const requireValue = (condition,message) => {if(!condition)throw new Error(message);};
  const unique = items => [...new Set(items)];
  function chooseDepartment(id) {
    requireValue(find(catalog.departments,id),'اختر قسمًا متاحًا.');
    if (state.departmentId!==id) Object.assign(state,{departmentId:id,portalIds:[],roleIds:{},permissions:{}});
  }
  function choosePortals(ids) {
    const department=find(catalog.departments,state.departmentId);
    requireValue(department,'اختر القسم أولًا.');
    requireValue(ids.every(id=>department.portalIds.includes(id)&&find(catalog.portals,id)),'توجد بوابة غير متاحة لهذا القسم.');
    for (const id of state.portalIds.filter(id=>!ids.includes(id))) {
      delete state.roleIds[id];
      delete state.permissions[id];
    }
    state.portalIds=unique(ids);
  }
  function chooseRoles(portalId,ids) {
    requireValue(state.portalIds.includes(portalId),'اختر البوابة أولًا.');
    const portal=find(catalog.portals,portalId);
    requireValue(ids.every(id=>find(portal.roles,id)),'الدور غير متاح لهذه البوابة.');
    const permissions=state.permissions[portalId]??={};
    for(const id of Object.keys(permissions).filter(id=>!ids.includes(id)))delete permissions[id];
    state.roleIds[portalId]=unique(ids);
  }
  function choosePermissions(portalId,roleId,ids) {
    requireValue(state.roleIds[portalId]?.includes(roleId),'اختر الدور أولًا.');
    const role=find(find(catalog.portals,portalId).roles,roleId);
    requireValue(ids.every(id=>role.permissionIds.includes(id)&&find(catalog.permissions,id)),'الصلاحية غير متاحة لهذا الدور.');
    (state.permissions[portalId]??={})[roleId]=unique(ids);
  }
  function projectList() {
    const department=find(catalog.departments,state.departmentId);
    return catalog.projects.filter(project=>department&&project.departmentIds.includes(department.id));
  }
  function buildAssignment() {
    requireValue(state.departmentId,'اختر القسم أولًا.');
    if(state.portalIds.length)requireValue(state.portalIds.every(id=>state.roleIds[id]?.length),'اختر دورًا واحدًا على الأقل لكل بوابة.');
    return copy();
  }
  return {chooseDepartment,choosePortals,chooseRoles,choosePermissions,projectList,buildAssignment,state:copy};
}

export function attachAssignmentWizard(dialog,catalog,onSave) {
  const form=dialog.querySelector('form');
  const content=form.querySelector('[data-fields]');
  const heading=form.querySelector('h2');
  const status=form.querySelector('[role=status]');
  const back=form.querySelector('[data-back]');
  const next=form.querySelector('[type=submit]');
  const cancel=form.querySelector('[data-close]');
  const labels=['القسم والمشاريع التابعة له','البوابات المسموح بها','الأدوار الوظيفية','صلاحيات كل دور'];
  let wizard,step=0,busy=false;
  function node(tag,text,parent) {
    const el=document.createElement(tag);
    if(text)el.textContent=text;
    parent.append(el);
    return el;
  }
  function checks(host,legend,options,checked,group) {
    const field=node('fieldset','',host);
    node('legend',legend,field);
    for(const item of options) {
      const label=node('label','',field),control=node('input','',label);
      control.type='checkbox';control.name=group;control.value=item.id;
      control.checked=checked.includes(item.id);
      label.append(' '+item.label);
    }
  }
  function render() {
    const state=wizard.state();
    content.replaceChildren();status.textContent='';
    heading.textContent=labels[step];
    back.hidden=step===0;
    next.textContent=step===3?'حفظ التعيينات':'التالي';
    if(step===0){
      const label=node('label','القسم',content),select=node('select','',label);
      select.name='department';select.required=true;
      select.append(new Option('اختر القسم',''),...catalog.departments.map(d=>new Option(d.label,d.id)));
      select.value=state.departmentId;
      const preview=node('ul','',content);
      const update=()=>{
        if(select.value)wizard.chooseDepartment(select.value);
        preview.replaceChildren();
        for(const project of select.value?wizard.projectList():[])node('li',project.label,preview);
      };
      select.onchange=update;update();
    }
    if(step===1){
      const department=catalog.departments.find(d=>d.id===state.departmentId);
      checks(content,'اختر البوابات',catalog.portals.filter(p=>department.portalIds.includes(p.id)),state.portalIds,'portal');
    }
    for(const portalId of step>=2?state.portalIds:[]){
      const portal=catalog.portals.find(p=>p.id===portalId);
      if(step===2)checks(content,portal.label,portal.roles,state.roleIds[portalId]??[],portalId);
      else for(const roleId of state.roleIds[portalId]){
        const role=portal.roles.find(r=>r.id===roleId);
        checks(content,portal.label+' — '+role.label,catalog.permissions.filter(p=>role.permissionIds.includes(p.id)),
          state.permissions[portalId]?.[roleId]??[],portalId+'::'+roleId);
      }
    }
    if(step===3&&!state.portalIds.length)node('p','سيُحفظ المستخدم دون وصول إلى أي بوابة.',content);
  }
  back.onclick=()=>{if(!busy&&step>0){step--;render();}};
  cancel.onclick=()=>{if(!busy)dialog.close();};
  dialog.addEventListener('cancel',event=>{if(busy)event.preventDefault();});
  form.onsubmit=async event=>{
    event.preventDefault();
    if(busy)return;
    try {
      const data=new FormData(form), state=wizard.state();
      if(step===0)wizard.chooseDepartment(data.get('department'));
      if(step===1)wizard.choosePortals(data.getAll('portal'));
      if(step===2) {
        for(const portal of state.portalIds)wizard.chooseRoles(portal,data.getAll(portal));
        wizard.buildAssignment();
      }
      if(step<3){step++;render();return;}
      for(const portal of state.portalIds)for(const role of state.roleIds[portal])
        wizard.choosePermissions(portal,role,data.getAll(portal+'::'+role));
      busy=next.disabled=back.disabled=cancel.disabled=true;
      await onSave(wizard.buildAssignment());
      dialog.close();
    }catch(error){status.textContent=error.message;}
    finally{busy=next.disabled=back.disabled=cancel.disabled=false;}
  };
  return ()=>{wizard=createAssignmentWizard(catalog);step=0;render();dialog.showModal();};
}
