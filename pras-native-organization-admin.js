window.createPrasNativeOrganizationAdmin = ({rpc,feedback,fillSelect,refreshWorkspace}) => {
  const $=selector=>document.querySelector(selector);
  const panel=$('#pras-native-organization');
  const company=$('#pras-native-organization-company');
  const departmentForm=$('#pras-native-organization-department-form');
  const projectForm=$('#pras-native-organization-project-form');
  const department=departmentForm.elements.department;
  const projectDepartment=projectForm.elements.department;
  const project=projectForm.elements.project;
  const addDepartment=departmentForm.querySelector('button');
  const addProject=projectForm.querySelector('button');
  const report='#pras-native-organization-feedback';
  const heading=$('#pras-heading');
  const labels={
    en:{title:'Company Departments and Project Links', intro:'Projects are defined and approved in Project Budgeting. This screen only links existing records to the selected company and department; it never grants employee permissions.',
      company:'Company',department:'Department',project:'Project',addDepartment:'Add Department',addProject:'Link Existing Project',reload:'Reload',
      departmentList:'Departments for this company',projectList:'Approved project links for this company',chooseCompany:'Select company',chooseDepartment:'Select department',
      chooseProject:'Select project',active:'Active',inactive:'Inactive',planned:'Planned',on_hold:'On Hold',completed:'Completed',cancelled:'Cancelled',
      pick:'Select a company.',loading:'Loading departments and projects…',none:'No departments are configured for this company.',
      savedDepartment:'Department added to the selected company.',savedProject:'Project added to the selected department.',
      noChange:'This membership is already set.',changed:'Organization setup changed. Reload and check the selected department or project.',
      invalid:'Choose a valid company, department and eligible project.',denied:'Verified administrator access is required.',
      reloadWorkspace:'Membership saved. Reload the workspace to refresh other lists.',
      failed:'The organization setup could not be loaded or saved.'},
    ar:{title:'أقسام وروابط مشاريع الشركة',intro:'تُعرّف المشاريع وتعتمد في Project Budgeting. هذه الشاشة تربط السجلات الموجودة بالشركة والقسم فقط ولا تمنح صلاحيات.',
      company:'الشركة',department:'القسم',project:'المشروع',addDepartment:'إضافة قسم',addProject:'ربط مشروع موجود',reload:'إعادة التحميل',
      departmentList:'أقسام هذه الشركة',projectList:'المشاريع المعتمدة المرتبطة بالشركة',chooseCompany:'اختر الشركة',chooseDepartment:'اختر القسم',
      chooseProject:'اختر المشروع',active:'فعّال',inactive:'غير فعّال',planned:'مخطط',on_hold:'متوقف',completed:'مكتمل',cancelled:'ملغى',
      pick:'اختر الشركة.',loading:'جارٍ تحميل الأقسام والمشاريع…',none:'لم تُعرّف أقسام لهذه الشركة.',
      savedDepartment:'أُضيف القسم للشركة المختارة.',savedProject:'أُضيف المشروع للقسم المختار.',
      noChange:'هذا الربط موجود مسبقًا.',changed:'تغيّر الإعداد. أعد التحميل وتحقّق من القسم أو المشروع المختار.',
      invalid:'اختر شركة وقسمًا صالحين ومشروعًا مؤهلًا.',denied:'يتطلب الإجراء دخول مدير النظام المتحقق منه.',
      reloadWorkspace:'تم حفظ الربط. أعد تحميل البوابة لتحديث القوائم الأخرى.',
      failed:'تعذّر تحميل إعداد الشركة أو حفظه.'}
  };
  let companies=[], state, request=0, saving=false, statusKey='';
  const lang=()=>heading?.lang==='ar' ? 'ar' : 'en';
  const copy=key=>labels[lang()][key] || key;
  const reportState=key=>{statusKey=key;feedback(report,key?copy(key):'',['changed','invalid','denied','failed'].includes(key));};
  function errorKey(error) {
    if (error.code==='P0001' || /already has an owning/i.test(error.message)) return 'changed';
    if (error.code==='42501' || /administrator|sign in again/i.test(error.message)) return 'denied';
    if (error.code==='22023' || /select an|add this/i.test(error.message)) return 'invalid';
    return 'failed';
  }
  function updateActions() {
    department.disabled=!state?.department_choices.length || saving;
    projectDepartment.disabled=!state?.linked_departments.some(row=>row.active) || saving;
    project.disabled=!state?.project_choices.some(row=>row.department_id===projectDepartment.value) || saving;
    addDepartment.disabled=department.disabled || !department.value;
    addProject.disabled=project.disabled || !project.value;
  }
  function choicesForProject() {
    const eligible=(state?.project_choices||[]).filter(row=>row.department_id===projectDepartment.value);
    fillSelect(project,eligible.map(row=>[row.id,row.name]),copy('chooseProject'),project.value);
    updateActions();
  }
  function draw() {
    fillSelect(company,companies.map(row=>[row.id,row.code+' · '+row.name]),copy('chooseCompany'),
      company.value|| (companies.length===1 ? companies[0].id : ''));
    fillSelect(department,(state?.department_choices ?? []).map(row=>[row.id,row.name]),copy('chooseDepartment'),department.value);
    fillSelect(projectDepartment,(state?.linked_departments ?? []).filter(row=>row.active).map(row=>[row.id,row.name]),
      copy('chooseDepartment'),projectDepartment.value);
    choicesForProject();
    function fillList(selector,groups) {
      $(selector).replaceChildren(...groups.map(parts=>{
        const row=document.createElement('li');row.textContent=parts.join(' · ');return row;
      }));
    }
    fillList('#pras-native-organization-departments',(state?.linked_departments??[]).map(row=>[row.name,copy(row.active?'active':'inactive')]));
    fillList('#pras-native-organization-projects',(state?.linked_projects??[]).map(row=>[
      row.name,row.department,copy(row.status),...(!row.department_active ? [copy('inactive')] : [])]));
  }
  function translate() {
    panel.lang=lang();panel.dir=lang()==='ar'?'rtl':'ltr';
    panel.querySelectorAll('[data-pras-org-copy]').forEach(el=>{el.textContent=copy(el.dataset.prasOrgCopy);});
    draw();reportState(statusKey);
  }
  if (heading) new MutationObserver(translate).observe(heading,{attributes:true,attributeFilter:['lang']});
  async function load(message='') {
    const id=++request;
    state=undefined;draw();
    if (!companies.length || panel.hidden || !panel.open || !company.value) {reportState('pick');return;}
    const companyId=company.value;
    reportState('loading');
    try {
      const directory=await rpc('native_organization_directory',{p_company:companyId});
      if (id!==request) return;
      state=directory;draw();
      reportState(message || (state.linked_departments.length ? '' : 'none'));
    } catch(error) {if(id===request)reportState(errorKey(error));}
  }
  async function save(event,isProject) {
    event.preventDefault();
    const deptValue=(isProject?projectDepartment:department).value;
    const projectValue=isProject?project.value:null;
    if (!state || saving || !company.value || !deptValue || (isProject && !projectValue)) return;
    const selected=company.value;
    saving=true;company.disabled=true;updateActions();
    try {
      const changed=await rpc('save_native_organization_membership',{p_company:selected,p_department:deptValue,p_project:projectValue});
      if (company.value!==selected || panel.hidden) return;
      await load(changed?(isProject?'savedProject':'savedDepartment'):'noChange');
      if (changed) {
        try { await refreshWorkspace(); }
        catch { if(company.value===selected && !panel.hidden) reportState('reloadWorkspace'); }
      }
    } catch(error) {if(company.value===selected && !panel.hidden)reportState(errorKey(error));}
    finally {saving=false;company.disabled=false;updateActions();}
  }
  departmentForm.onsubmit=event=>save(event,false);
  projectForm.onsubmit=event=>save(event,true);
  company.onchange=()=>load();
  department.onchange=project.onchange=updateActions;
  projectDepartment.onchange=choicesForProject;
  $('#pras-native-organization-reload').onclick=()=>load();
  panel.addEventListener('toggle',()=>{if(panel.open && !panel.hidden)void load();});
  function reset() {
    ++request;companies=[];state=undefined;
    panel.hidden=true;panel.open=false;draw();reportState('');
  }
  function configure(workspace) {
    if (!workspace.administrator) return reset();
    const previous=company.value;
    companies=workspace.companies;
    panel.hidden=false;draw();
    if (company.value!==previous && panel.open) void load();
  }
  translate();
  return {reset,configure};
};
