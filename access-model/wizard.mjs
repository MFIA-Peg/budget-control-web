export function createAssignmentWizard(catalog) {
  const state = {departmentIds:[],portalIds:[],roleIds:{},permissions:{}};
  const copy = () => structuredClone(state);
  const find = (items,id) => items.find(item=>item.id===id);
  const requireValue = (condition,message) => {if(!condition)throw new Error(message);};
  const unique = items => [...new Set(items)];
  const availablePortals = () => catalog.portals.filter(portal =>
    catalog.departments.some(department => state.departmentIds.includes(department.id) && department.portalIds.includes(portal.id)));
  function chooseDepartments(ids) {
    requireValue(ids.length && ids.every(id=>find(catalog.departments,id)),'اختر قسمًا متاحًا واحدًا على الأقل.');
    state.departmentIds=unique(ids);
    const available=availablePortals();
    choosePortals(state.portalIds.filter(id=>find(available,id)));
  }
  function choosePortals(ids) {
    requireValue(state.departmentIds.length,'اختر قسمًا أولًا.');
    const available=availablePortals();
    requireValue(ids.every(id=>find(available,id)),'توجد بوابة غير متاحة للأقسام المختارة.');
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
    return catalog.projects.filter(project=>project.departmentIds.some(id=>state.departmentIds.includes(id)));
  }
  function buildAssignment() {
    requireValue(state.departmentIds.length,'اختر قسمًا أولًا.');
    if(state.portalIds.length)requireValue(state.portalIds.every(id=>state.roleIds[id]?.length),'اختر دورًا واحدًا على الأقل لكل بوابة.');
    return copy();
  }
  return {chooseDepartments,availablePortals,choosePortals,chooseRoles,choosePermissions,projectList,buildAssignment,state:copy};
}

export function attachAssignmentWizard(dialog,catalog,onSave) {
  const form=dialog.querySelector('form');
  const content=form.querySelector('[data-fields]');
  const heading=form.querySelector('h2');
  const status=form.querySelector('[role=status]');
  const back=form.querySelector('[data-back]');
  const next=form.querySelector('[type=submit]');
  const cancel=form.querySelector('[data-close]');
  const labels=['الأقسام','البوابات المسموح بها','الأدوار الوظيفية','صلاحيات كل دور'];
  let wizard,step=0,busy=false;
  function node(tag,text,parent) {
    const el=document.createElement(tag);
    if(text)el.textContent=text;
    parent.append(el);
    return el;
  }
  function checks(host,legend,options,checked,group) {
    const field=node('details','',host);
    field.open=true;
    const summary=node('summary','',field);
    const selectAll=node('input','',summary);
    selectAll.type='checkbox';
    selectAll.setAttribute('aria-label','تحديد الكل · '+legend);
    summary.append(' '+legend);
    const children=node('div','',field);
    children.style.paddingInlineStart='1.5rem';
    const controls=options.map(item=>{
      const label=node('label','',children),control=node('input','',label);
      control.type='checkbox';control.name=group;control.value=item.id;
      control.checked=checked.includes(item.id);
      label.append(' '+item.label);
      return control;
    });
    const sync=()=>{
      const count=controls.filter(control=>control.checked).length;
      selectAll.disabled=controls.length===0;
      selectAll.checked=count>0 && count===controls.length;
      selectAll.indeterminate=count>0 && count<controls.length;
    };
    children.addEventListener('change',sync);
    selectAll.addEventListener('click',event=>event.stopPropagation());
    selectAll.addEventListener('change',()=>{
      for(const control of controls)control.checked=selectAll.checked;
      sync();
    });
    sync();
  }
  function render() {
    const state=wizard.state();
    content.replaceChildren();status.textContent='';
    heading.textContent=labels[step];
    back.hidden=step===0;
    next.textContent=step===3?'حفظ التعيينات':'التالي';
    if(step===0){
      checks(content,'اختر الأقسام',catalog.departments,state.departmentIds,'department');
    }
    if(step===1){
      checks(content,'اختر البوابات',wizard.availablePortals(),state.portalIds,'portal');
    }
    for(const portalId of step>=2?state.portalIds:[]){
      const portal=catalog.portals.find(p=>p.id===portalId);
      if(step===2)checks(content,portal.label,portal.roles,state.roleIds[portalId]??[],portalId);
      else {
        const portalBranch=node('details','',content);
        portalBranch.open=true;
        node('summary',portal.label,portalBranch);
        const roles=node('div','',portalBranch);
        roles.style.paddingInlineStart='1.5rem';
        for(const roleId of state.roleIds[portalId]){
          const role=portal.roles.find(r=>r.id===roleId);
          checks(roles,role.label,catalog.permissions.filter(p=>role.permissionIds.includes(p.id)),
            state.permissions[portalId]?.[roleId]??[],portalId+'::'+roleId);
        }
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
      if(step===0)wizard.chooseDepartments(data.getAll('department'));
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
