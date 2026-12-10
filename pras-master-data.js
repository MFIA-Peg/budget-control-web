window.createPrasMasterData = ({rpc,feedback,refreshWorkspace}) => {
  const $ = selector => document.querySelector(selector);
  const panel = $('#pras-master-data');
  const title = $('#pras-master-title');
  const search = $('#pras-master-search');
  const add = $('#pras-master-add');
  const table = $('#pras-master-table');
  const header = $('#pras-master-columns');
  const rows = $('#pras-master-rows');
  const prev = $('#pras-master-prev');
  const next = $('#pras-master-next');
  const count = $('#pras-master-count');
  const dialog = $('#pras-master-dialog');
  const form = $('#pras-master-form');
  const fields = $('#pras-master-fields');
  const save = $('#pras-master-save');
  const description = $('#pras-master-description');
  const registers = {
    companies:{title:'Companies',one:'Company',columns:[['code','Code'],['name','Company Name']]},
    departments:{title:'Departments',one:'Department',columns:[['code','Code'],['name','Department Name']]},
    centers:{title:'Cost Centers',one:'Cost Center',columns:[['code','Code'],['name','Cost Center Name'],['company','Company'],['department','Department']]},
    projects:{title:'Projects',one:'Project',columns:[['name','Project Name'],['customer','Customer'],['department','Department'],['status','Status']]},
    banks:{title:'Bank Accounts',one:'Bank Account',treasuryKind:'bank',columns:[['name','Bank Account Name'],['company','Company'],['status','Status']]},
    cash_boxes:{title:'Cash Boxes',one:'Cash Box',treasuryKind:'cash',columns:[['name','Cash Box Name'],['company','Company'],['status','Status']]}
  };
  const projectStatuses = [
    {id:'planned',name:'Planned'},{id:'active',name:'Active'},{id:'on_hold',name:'On Hold'},
    {id:'completed',name:'Completed'},{id:'cancelled',name:'Cancelled'}
  ];
  const treasuryStatuses = {defined:'Defined',pending_finance:'Pending Finance Approval',active:'Active',returned:'Returned'};
  const pageSize = 25;
  let register;
  let directory;
  let page = 0;
  let request = 0;
  let task;
  let busy = false;

  function control(label,action,style) {
    const item = document.createElement('button');
    item.type = 'button';
    item.textContent = label;
    if (style) item.classList.add(style);
    item.onclick = action;
    return item;
  }

  function projectDepartment(record) {
    if (register !== 'projects') return record.department;
    return directory.departments.find(item => String(item.id)===String(record.department_id))?.name;
  }

  function value(record,name) {
    if (name==='department') return projectDepartment(record);
    if (name==='status') return registers[register].treasuryKind ? treasuryStatuses[record.status] || record.status
      : projectStatuses.find(item => item.id===record.status)?.name || record.status;
    return record[name];
  }

  function renderRows() {
    if (!directory || !register) return;
    const settings = registers[register];
    const term = search.value.trim().toLowerCase();
    const matching = directory.records.filter(record => settings.columns.some(([key]) => String(value(record,key) ?? '').toLowerCase().includes(term)));
    page = Math.min(page,Math.max(0,Math.ceil(matching.length/pageSize)-1));
    const offset = page*pageSize;
    rows.replaceChildren();
    for (const record of matching.slice(offset,offset+pageSize)) {
      const line = document.createElement('tr');
      for (const [key] of settings.columns) {
        const cell = line.insertCell();
        cell.textContent = value(record,key) || '—';
      }
      const actions = line.insertCell();
      actions.className='pras-master-actions';
      const edit = control('Edit',() => open('edit',record));
      const remove = control('Delete',() => open('delete',record),'pras-delete-control');
      edit.setAttribute('aria-label','Edit '+record.name);
      remove.setAttribute('aria-label','Delete '+record.name);
      if (settings.treasuryKind && record.status!=='defined') {
        remove.disabled = true;
        remove.title = 'Only definitions that have not entered Finance approval can be deleted.';
      }
      actions.append(edit,remove);
      rows.append(line);
    }
    table.hidden = !matching.length;
    count.textContent = matching.length ? (offset+1)+'–'+Math.min(offset+pageSize,matching.length)+' of '+matching.length : 'No matching records.';
    prev.disabled = page===0;
    next.disabled = offset+pageSize>=matching.length;
  }

  async function load(message = '') {
    const key = register;
    const id = ++request;
    directory = undefined;
    add.disabled = true;
    search.disabled = true;
    table.hidden = true;
    prev.disabled = next.disabled = true;
    count.textContent = '';
    feedback('#pras-master-feedback','Loading records…');
    try {
      const treasuryKind = registers[key]?.treasuryKind;
      const list = treasuryKind ? await rpc('treasury_definitions',{p_kind:treasuryKind})
        : await rpc('admin_records',{p_register:key});
      if (id!==request) return;
      directory = list;
      add.disabled = false;
      search.disabled = false;
      renderRows();
      feedback('#pras-master-feedback',message);
    } catch (error) {
      if (id===request) feedback('#pras-master-feedback',error.message,true);
    }
  }

  function select(key) {
    if (!registers[key] || register===key) return;
    register = key;
    const settings = registers[key];
    title.textContent = settings.title;
    add.textContent = 'Add New '+settings.one;
    header.replaceChildren(...[...settings.columns.map(([,label])=>label),'Actions'].map(label=>{
      const cell = document.createElement('th');
      cell.scope = 'col';
      cell.textContent = label;
      return cell;
    }));
    search.value = '';
    page = 0;
    return load();
  }

  function appendInput(name,label,init,options = {}) {
    const wrapper = document.createElement('label');
    wrapper.textContent = label;
    const input = document.createElement(options.choices ? 'select' : 'input');
    input.name = name;
    input.required = !!options.required;
    if (options.choices) {
      input.append(new Option('Select '+label.toLowerCase(),''));
      for (const item of options.choices) input.append(new Option(item.name,item.id));
    } else {
      input.type = options.type || 'text';
      if (options.max) input.maxLength = options.max;
      if (options.pattern) input.pattern = options.pattern;
    }
    input.value = init ?? '';
    wrapper.append(input);
    fields.append(wrapper);
    return input;
  }

  function open(action,record) {
    if (!directory || busy) return;
    const settings = registers[register];
    task = {action,record,key:register};
    form.reset();
    fields.replaceChildren();
    const deleting = action==='delete';
    $('#pras-master-dialog-title').textContent = (deleting ? 'Delete ' : record ? 'Edit ' : 'Add New ')+settings.one;
    save.textContent = deleting ? 'Delete' : 'Save';
    save.classList.toggle('pras-delete-control',deleting);
    description.hidden = !deleting;
    description.textContent = deleting ? 'Delete '+record.name+'? Records linked to other data are protected.' : '';
    feedback('#pras-master-dialog-feedback','');
    if (!deleting) {
      const data = record ?? {};
      const shared = ['departments','projects'].includes(register);
      appendInput('name',settings.one+' Name',data.name,{required:true,max:settings.treasuryKind ? 120 : 150});
      if (register!=='projects' && !settings.treasuryKind) appendInput('code',settings.one+' Code',data.code,
        shared ? {max:50} : {max:16,pattern:'[A-Za-z0-9](?:[A-Za-z0-9]|-){1,15}',required:true});
      if (settings.treasuryKind) {
        const company = appendInput('company_id','Company',data.company_id,{choices:directory.companies,required:true});
        company.disabled = !!record;
      }
      if (register==='centers') {
        const company = appendInput('company_id','Company',data.company_id,{choices:directory.companies,required:true});
        const departments = data.department_missing && data.in_use
          ? [...directory.departments,{id:data.department_id,name:data.department+' (Unavailable)'}] : directory.departments;
        const department = appendInput('department_id','Department',data.department_id,{choices:departments,required:true});
        company.disabled = department.disabled = data.in_use===true;
      }
      if (register==='projects') {
        if (!record) {
          appendInput('customer_id','Customer',data.customer_id,{choices:directory.customers,required:true});
          appendInput('department_id','Department',data.department_id,{choices:directory.departments,required:true});
        }
        appendInput('status','Status',data.status || 'planned',{choices:projectStatuses,required:true});
        appendInput('start_date','Start Date',data.start_date,{type:'date'});
        appendInput('end_date','End Date',data.end_date,{type:'date'});
      }
    }
    dialog.showModal();
  }

  form.onsubmit = async event => {
    event.preventDefault();
    if (!task || busy) return;
    const current = task;
    const {action,record,key} = current;
    const params = {p_register:key,p_id:record ? String(record.id) : null};
    const treasuryKind = registers[key].treasuryKind;
    busy = true;
    save.disabled = true;
    $('#pras-master-cancel').disabled = true;
    feedback('#pras-master-dialog-feedback','');
    try {
      if (treasuryKind) {
        if (action==='delete') await rpc('delete_treasury_definition',{p_kind:treasuryKind,p_id:params.p_id});
        else await rpc('save_treasury_definition',{p_kind:treasuryKind,p_id:params.p_id,
          p_company:record?.company_id ?? form.elements.company_id.value,p_name:form.elements.namedItem('name').value,
          p_expected_name:record?.name ?? null});
      } else if (action==='delete') await rpc('delete_admin_record',params);
      else {
        const data = Object.fromEntries(new FormData(form));
        if (key==='centers' && record?.in_use) {
          data.company_id = record.company_id;
          data.department_id = record.department_id;
        }
        await rpc('save_admin_record',{...params,p_data:data,p_expected:record ?? null});
      }
      if (task!==current) return;
      dialog.close();
      const message = action==='delete' ? 'Record deleted.' : 'Record saved.';
      await load(message);
      try {
        if (!treasuryKind) await refreshWorkspace();
      } catch (error) {
        if (register===key) feedback('#pras-master-feedback',message+' Refresh the workspace to update other lists.',true);
      }
    } catch (error) {
      if (task===current) feedback('#pras-master-dialog-feedback',error.message,true);
    } finally {
      busy = false;
      save.disabled = false;
      $('#pras-master-cancel').disabled = false;
    }
  };
  dialog.addEventListener('cancel',event => {if (busy) event.preventDefault();});
  dialog.addEventListener('close',() => {task=undefined;});
  search.oninput = () => {page=0;renderRows();};
  prev.onclick = () => {page--;renderRows();};
  next.onclick = () => {page++;renderRows();};
  add.onclick = () => open('add');
  $('#pras-master-reload').onclick = () => load();
  $('#pras-master-cancel').onclick = () => dialog.close();
  panel.addEventListener('pras-register',event => {if (!panel.hidden) void select(event.detail);});

  function reset() {
    ++request;
    register = undefined;
    directory = undefined;
    task = undefined;
    rows.replaceChildren();
    table.hidden = true;
    if (dialog.open) dialog.close();
  }
  return {reset};
};
