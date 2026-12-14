window.createPrasFunctionalAccess = ({rpc,feedback}) => {
  const $ = id => document.getElementById(id);
  const panel = $('pras-functional-configuration');
  const dialog = $('pras-functional-dialog');
  const form = $('pras-functional-form');
  const fields = $('pras-functional-fields');
  const table = $('pras-functional-table');
  const save = $('pras-functional-save');
  const cancel = $('pras-functional-cancel');
  const labels = {create:'Create',review:'Review',initial_approval:'Initial Approval',final_approval:'Final Approval'};
  const actions = {new:'New',edit:'Edit',delete:'Delete'};
  const sections = {
    roles:{title:'Functional Roles',unit:'Functional Role',columns:['Role','Permissions']},
    assignments:{title:'User Assignments',unit:'User Assignment',columns:['User','Role','Company','Department','Project']}
  };
  let section;
  let directory;
  let request = 0;
  let task;
  let busy = false;
  let selectedUser = null;
  let assignmentScope = '';

  function element(tag,text,parent) {
    const node = document.createElement(tag);
    if (text) node.textContent = text;
    if (parent) parent.append(node);
    return node;
  }

  function present(entries,id,fallback = '—') {
    return entries.find(item=>String(item.id)===String(id))?.name || fallback;
  }

  function assignedDepartments(row) {
    if (row.department_id != null) return present(directory.departments,row.department_id);
    if (!row.unit_id) return 'All Departments';
    const departments = legacyDepartmentIds(row);
    return departments.length ? departments.map(id=>present(directory.departments,id)).join(', ') : 'Department scope unavailable';
  }

  function legacyDepartmentIds(row) {
    return directory.units?.find(unit=>String(unit.id)===String(row.unit_id) &&
      String(unit.company_id)===String(row.company_id))?.departments?.map(String) ?? [];
  }

  function requiresDepartment(row,companyId) {
    return !!row?.unit_id && row.department_id == null && String(row.company_id)===String(companyId);
  }

  function values(row) {
    if (section==='roles') return [row.name,Object.entries(row.permissions)
      .map(([key,value])=>labels[key]+' ('+value.map(action=>actions[action]).join(', ')+')').join(' · ') || 'No permissions'];
    return [row.user_name || row.user_email,present(directory.roles,row.role_id),present(directory.companies,row.company_id),
      assignedDepartments(row),present(directory.projects,row.project_id,'All Projects')];
  }

  function render() {
    const compact = assignmentScope==='departments' || assignmentScope==='projects';
    const names = compact ? (assignmentScope==='departments' ? ['Department','Company','Role'] : ['Project','Department','Company','Role']) : sections[section].columns;
    const records = selectedUser && section==='assignments' ? directory.assignments.filter(row=>row.user_id===selectedUser
      && (assignmentScope==='departments' ? !row.project_id : assignmentScope==='projects' ? !!row.project_id : true)) : directory[section];
    $('pras-functional-clear-user').hidden = !selectedUser || section!=='assignments';
    const columns = $('pras-functional-columns');
    const body = $('pras-functional-rows');
    columns.replaceChildren();
    body.replaceChildren();
    for (const name of [...names,'Actions']) element('th',name,columns).scope='col';
    for (const row of records) {
      const line = element('tr',null,body);
      const base = values(row);
      const visibleValues = !compact ? base : assignmentScope==='departments' ? [base[3],base[2],base[1]] : [base[4],base[3],base[2],base[1]];
      for (const value of visibleValues) element('td',value,line);
      const cell = element('td',null,line);
      cell.className = 'pras-master-actions';
      const edit = element('button','Edit',cell);
      const remove = element('button','Delete',cell);
      edit.type = remove.type = 'button';
      remove.className = 'pras-delete-control';
      edit.onclick = () => open('edit',row);
      remove.onclick = () => open('delete',row);
    }
    table.hidden = records.length===0;
    if (!records.length) feedback('#pras-functional-feedback','No records found.');
  }

  async function load(message = '') {
    const id = ++request;
    directory = undefined;
    $('pras-functional-add').disabled = true;
    table.hidden = true;
    feedback('#pras-functional-feedback','Loading…');
    try {
      const result = await rpc('functional_directory');
      if (id!==request) return;
      directory = result;
      $('pras-functional-add').disabled = false;
      feedback('#pras-functional-feedback',message);
      render();
    } catch (error) {
      if (id===request) feedback('#pras-functional-feedback',error.message,true);
    }
  }

  function selectOptions(control,choices,empty,value = control.value) {
    control.replaceChildren();
    if (empty!==null) control.append(new Option(empty,''));
    for (const item of choices) control.append(new Option(item.name,item.id));
    if (Array.isArray(value)) {
      for (const option of control.options) option.selected = value.includes(option.value);
    } else {
      control.value = value ?? '';
      if (!control.value && empty!==null) control.selectedIndex = 0;
    }
  }

  function input(name,label,value = '') {
    const control = element('input',null,element('label',label,fields));
    control.name = name;
    control.value = value;
    control.required = true;
    control.maxLength = 100;
    return control;
  }

  function dropdown(name,label,choices,empty,value = '',multiple = false) {
    const control = element('select',null,element('label',label,fields));
    control.name = name;
    control.required = empty?.startsWith('Select') || multiple;
    control.multiple = multiple;
    if (multiple) control.size = Math.min(Math.max(choices.length,4),8);
    selectOptions(control,choices,empty,value);
    return control;
  }

  function checkboxChoices(control,label) {
    const caption=control.closest('label');
    const group=element('fieldset',null,fields);
    element('legend',label,group);
    const list=element('div',null,group);
    caption.hidden=true;
    control.addEventListener('invalid',event=>{
      event.preventDefault();
      list.querySelector('input:not(:disabled)')?.focus();
      feedback('#pras-functional-dialog-feedback','Choose '+label.toLowerCase()+'.',true);
    });
    return ()=>{
      list.replaceChildren();
      for(const option of control.options) {
        if(!option.value && control.required)continue;
        const item=element('label',null,list);
        const check=element('input',null,item);
        check.type='checkbox';
        check.checked=option.selected;
        check.disabled=control.disabled||option.disabled;
        item.append(' '+option.textContent);
        check.onchange=()=>{
          control.value=check.checked?option.value:'';
          for(const input of list.querySelectorAll('input')) {
            if(input!==check)input.checked=false;
          }
          control.dispatchEvent(new Event('change'));
        };
      }
    };
  }

  function roleForm(row) {
    input('name','Role Name',row?.name);
    const matrix = element('table',null,fields);
    matrix.className = 'pras-permission-matrix';
    const header = element('tr',null,element('thead',null,matrix));
    element('th','Permission',header).scope='col';
    for (const title of Object.values(actions)) element('th',title,header).scope='col';
    const body = element('tbody',null,matrix);
    for (const [key,label] of Object.entries(labels)) {
      const line = element('tr',null,body);
      element('th',label,line).scope='row';
      for (const [value,action] of Object.entries(actions)) {
        const check = element('input',null,element('td',null,line));
        check.type = 'checkbox';
        check.name = key;
        check.value = value;
        check.disabled = value==='delete' && key!=='create';
        check.checked = !check.disabled && !!row?.permissions[key]?.includes(value);
        check.setAttribute('aria-label',label+' · '+action);
      }
    }
  }

  function assignmentForm(row) {
    const users = directory.users.map(user=>({...user,name:[user.name,user.email,
      user.pras_access === false ? 'PRAS access required' : ''].filter(Boolean).join(' · ')}));
    const user = dropdown('user','User',users,'Select a user',row?.user_id ?? selectedUser);
    user.disabled = !!row || !!selectedUser;
    const grantLabel = element('label','Enable PRAS access for this user',fields);
    const grant = element('input',null,grantLabel);
    grant.name = 'grant_pras';
    grant.type = 'checkbox';
    function syncUser() {
      const option = users.find(item=>String(item.id)===user.value);
      const needsAccess = option?.pras_access === false;
      grantLabel.hidden = !needsAccess;
      grant.required = needsAccess;
      grant.disabled = !needsAccess;
      grant.checked = false;
    }
    user.onchange = syncUser;
    syncUser();
    const role=dropdown('role','Functional Role',directory.roles,'Select a role',row?.role_id);
    checkboxChoices(role,'Functional Role')();
    const company = dropdown('company','Company',directory.companies,'Select a company',
      row?.company_id ?? (directory.companies.length===1 ? directory.companies[0].id : ''));
    const department = dropdown('department','Department',[],'All Departments');
    const renderDepartments=checkboxChoices(department,'Department');
    const project = dropdown('project','Project',[],'All Projects');
    const departmentOnly = assignmentScope==='departments';
    const projectOnly = assignmentScope==='projects';
    project.closest('label').hidden = departmentOnly;
    project.required = projectOnly;
    const guidance = element('p','',fields);
    guidance.className = 'muted';

    function linkedDepartments(projectId) {
      return (directory.projects.find(item=>String(item.id)===projectId)?.departments ?? []).map(String);
    }

    function syncProjects(selected = project.value) {
      const departments = Array.from(department.options,option=>option.value).filter(Boolean);
      const choices = company.value && !departmentOnly && (!projectOnly || department.value) ? directory.projects.filter(item=>
        linkedDepartments(String(item.id)).some(id=>department.value ? id===department.value : departments.includes(id))) : [];
      selectOptions(project,choices,projectOnly ? 'Select a project' : 'All Projects',selected);
      project.disabled = !company.value || !choices.length;
      const scopedDepartment = requiresDepartment(row,company.value);
      department.required = departmentOnly || projectOnly || scopedDepartment || !!project.value;
      guidance.textContent = departmentOnly ? '' : projectOnly && !department.value && company.value
        ? 'Choose one of this user’s assigned departments first.' : scopedDepartment ? 'Choose a department from this assignment’s current scope.'
        : project.value && !department.value ? 'Choose a department linked to this project.'
        : !choices.length && company.value ? 'No projects are linked to the selected department scope.' : '';
      guidance.hidden = !guidance.textContent;
      renderDepartments();
    }

    function projectDepartmentAllowed(id) {
      return !projectOnly || (directory.requester_departments ?? []).some(grant=>
        grant.user_id===user.value && grant.company_id===company.value && String(grant.department_id)===id)
        || directory.assignments.some(assignment=>assignment.user_id===user.value && assignment.company_id===company.value
          && !assignment.project_id && (assignment.department_id != null ? String(assignment.department_id)===id
            : !assignment.unit_id || legacyDepartmentIds(assignment).includes(id)));
    }

    function syncDepartments(selected = department.value,projectId = project.value) {
      const restrict = requiresDepartment(row,company.value);
      const existing = restrict ? legacyDepartmentIds(row) : [];
      const choices = company.value
        ? directory.departments.filter(item=>(!restrict || existing.includes(String(item.id))) && projectDepartmentAllowed(String(item.id))) : [];
      selectOptions(department,choices,(restrict || departmentOnly || projectOnly) ? 'Select a department' : 'All Departments',selected);
      department.disabled = !company.value;
      syncProjects(projectId);
    }

    company.onchange = () => syncDepartments('','');
    department.onchange = () => syncProjects();
    project.onchange = () => {
      const matching = linkedDepartments(project.value).filter(id =>
        Array.from(department.options).some(option=>option.value===id));
      if (!department.value && matching.length===1) department.value = matching[0];
      syncProjects();
    };
    syncDepartments(row?.department_id,row?.project_id);
  }

  function open(action,row) {
    if (!directory || busy) return;
    task = {section,action,row};
    form.reset();
    fields.replaceChildren();
    const remove = action==='delete';
    $('pras-functional-dialog-title').textContent = (remove ? 'Delete ' : row ? 'Edit ' : 'Add New ')+sections[section].unit;
    save.textContent = remove ? 'Delete' : 'Save';
    save.classList.toggle('pras-delete-control',remove);
    feedback('#pras-functional-dialog-feedback','');
    if (remove) element('p','Delete '+(row.name || row.user_name || row.user_email)+'?',fields);
    else if (section==='roles') roleForm(row);
    else assignmentForm(row);
    dialog.showModal();
  }

  form.onsubmit = async event => {
    event.preventDefault();
    if (!task || busy) return;
    const current = task;
    const {section:key,action,row} = current;
    const data = new FormData(form);

    const value = name => data.get(name) || null;
    const id = row?.id ?? null;
    if (key==='assignments' && action!=='delete' && assignmentScope==='projects' && (!value('department') || !value('project'))) {
      feedback('#pras-functional-dialog-feedback','Select an assigned department and a project.',true);
      return;
    }
    if (key==='assignments' && action!=='delete' && requiresDepartment(row,value('company')) &&
      !legacyDepartmentIds(row).includes(String(value('department')))) {
      feedback('#pras-functional-dialog-feedback','Select a department from the current assignment scope.',true);
      return;
    }
    busy = true;
    save.disabled = cancel.disabled = true;
    feedback('#pras-functional-dialog-feedback','');
    try {
      if (task!==current || !dialog.open) return;
      if (action==='delete') {
        await rpc('remove_functional_entry',{p_kind:{roles:'role',assignments:'assignment'}[key],p_id:id});
      } else if (key==='roles') {
        const permissions = Object.fromEntries(Object.keys(labels).map(name=>[name,data.getAll(name)]).filter(([,options])=>options.length));
        await rpc('save_functional_role',{p_id:id,p_name:value('name'),p_permissions:permissions});
      } else {
        await rpc(assignmentScope==='projects' ? 'save_user_project_assignment' : 'save_scoped_assignment',{p_id:id,p_user:row?.user_id ?? selectedUser ?? value('user'),p_role:value('role'),p_company:value('company'),
          p_department:value('department'),p_project:value('project'),p_grant:data.has('grant_pras')});
      }
      if (task!==current) return;
      dialog.close();
      if (key==='assignments' && action!=='delete' && assignmentScope==='departments' && selectedUser
        && document.documentElement.dataset.sharedAssignments==='true' && window.parent!==window) {
        window.parent.postMessage({type:'shared-user-department-saved',userId:selectedUser},location.origin);
      }
      await load(action==='delete' ? 'Record deleted.' : 'Record saved.');
    } catch (error) {
      if (task===current) feedback('#pras-functional-dialog-feedback',error.message,true);
    } finally {
      busy = false;
      save.disabled = cancel.disabled = false;
    }
  };

  $('pras-functional-clear-user').onclick = () => {
    selectedUser = null;
    assignmentScope = '';
    $('pras-functional-title').textContent = sections[section].title;
    $('pras-functional-add').textContent = 'Add New '+sections[section].unit;
    if (directory) { feedback('#pras-functional-feedback',''); render(); }
  };
  $('pras-functional-add').onclick = () => open('add');
  $('pras-functional-refresh').onclick = () => load();
  cancel.onclick = () => dialog.close();
  dialog.addEventListener('cancel',event=>{if (busy) event.preventDefault();});
  dialog.addEventListener('close',()=>{task=undefined;fields.replaceChildren();});
  panel.addEventListener('pras-functional-section',event=>{
    if (panel.hidden || !sections[event.detail]) return;
    section = event.detail;
    selectedUser = null;
    assignmentScope = '';
    if (section==='assignments') {
      try {
        selectedUser = sessionStorage.getItem('pras-selected-user-assignment');
        sessionStorage.removeItem('pras-selected-user-assignment');
        const scope = sessionStorage.getItem('pras-selected-assignment-scope');
        sessionStorage.removeItem('pras-selected-assignment-scope');
        if (selectedUser && ['departments','projects'].includes(scope)) assignmentScope = scope;
      } catch {}
    }
    $('pras-functional-title').textContent = assignmentScope==='departments' ? 'Department Assignments'
      : assignmentScope==='projects' ? 'Project Assignments' : sections[section].title;
    $('pras-functional-add').textContent = assignmentScope==='departments' ? 'Assign Department'
      : assignmentScope==='projects' ? 'Assign Project' : 'Add New '+sections[section].unit;
    $('pras-functional-guidance').hidden = section!=='roles';
    void load();
  });
  function configure(admin) {
    panel.hidden = !admin;
    if (admin) return;
    ++request;
    section = directory = task = undefined;
    if (dialog.open) dialog.close();
    $('pras-functional-rows').replaceChildren();
    table.hidden = true;
  }
  return {configure};
};
