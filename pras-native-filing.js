window.createPrasNativeFiling = ({form,rpc,fillSelect,feedback}) => {
  const {company,origin_department:origin,department,project,request_kind:kind,amount}=form.elements;
  const directFields=form.querySelector('[data-bank-direct-fields]');
  const payrollFields=form.querySelector('[data-bank-payroll-fields]');
  const payrollContainer=form.querySelector('[data-payroll-allocation]');
  const payrollMode=()=>kind?.value==='payroll' && Boolean(payrollContainer);
  const submit=form.querySelector('[type=submit]');
  let origins=[], rows=[], serial=0, mode='add', active=false;
  let payrollResult={error:'missing'};
  const payroll=payrollContainer ? window.PrasPayrollAllocation.create({
    container:payrollContainer,getTotal:()=>amount.value,
    onChange:result=>{payrollResult=result;updateSave();},language:form.ownerDocument.documentElement.lang
  }) : null;

  function companyList() {
    return [...new Map(origins.filter(row=>mode==='edit'?row.can_edit:row.can_add)
      .map(row=>[row.company_id,[row.company_id,[row.company_code,row.company_name].filter(Boolean).join(' · ')]]))
      .values()];
  }

  function originList() {
    return origins.filter(row=>row.company_id===company.value && (mode==='edit'?row.can_edit:row.can_add))
      .map(row=>[row.department_id,row.department_name]);
  }

  function updateSave() {
    const destination=rows.find(row=>row.department_id===department.value);
    const valid=payrollMode() ? !payrollResult.error && !!payrollResult.allocations?.length : !!destination && (project.value
      ? destination.projects.some(item=>item.id===project.value) : destination.can_file_without_project===true);
    submit.disabled=!(active && company.value && origin.value && valid);
    return valid;
  }

  function projectChanged(selected='') {
    const destination=rows.find(row=>row.department_id===department.value);
    const projects=destination?.projects??[];
    project.required=!!destination && !destination.can_file_without_project;
    fillSelect(project,projects.map(item=>[item.id,item.name]),project.required?'Select a project':'No project',selected);
    project.disabled=!projects.length;
    updateSave();
  }

  async function refresh(selectedDepartment='',selectedProject='',previousAllocations=[]) {
    const request=++serial;
    rows=[];
    fillSelect(department,[],'Select charged department');
    department.disabled=true;
    projectChanged();
    const isPayroll=payrollMode();
    if (isPayroll) { payroll.setAllocations([]); payroll.setDepartments([]); }
    if (!active || !company.value || !origin.value) return;
    const input={p_company:company.value,p_origin:origin.value,p_action:mode};
    feedback('#draft-form-feedback',isPayroll?'Loading authorized payroll departments…':'Loading available departments and projects…');
    try {
      const result=await rpc(isPayroll?'native_payroll_departments':'native_filing_choices',input);
      if (serial!==request || !active) return;
      rows=Array.isArray(result)?result:[];
      if (isPayroll) {
        payroll.setDepartments(rows);
        if (previousAllocations.length) payroll.setAllocations(previousAllocations);
        feedback('#draft-form-feedback',rows.length?'':'No departments are available for payroll filing.',!rows.length);
        return;
      }
      fillSelect(department,rows.map(row=>[row.department_id,row.department_name]),'Select charged department',selectedDepartment);
      department.disabled=!rows.length;
      projectChanged(selectedProject);
      const missing=(selectedDepartment && !department.value) || (selectedProject && !project.value);
      feedback('#draft-form-feedback',missing?'The previous department or project is no longer in your filing scope.'
        :rows.length?'':'No departments or projects are available for the selected origin.',!!missing || !rows.length);
    } catch(error) {
      if (serial===request && active) feedback('#draft-form-feedback',error.message,true);
    }
  }

  function companyChanged(selectedOrigin='') {
    const options=originList();
    fillSelect(origin,options,'Select originating department',selectedOrigin || (options.length===1?options[0][0]:''));
    origin.disabled=mode==='edit' || !options.length;
    return refresh();
  }

  function applyKind() {
    if (directFields) {directFields.hidden=payrollMode();directFields.disabled=payrollMode();}
    if (payrollFields) payrollFields.hidden=!payrollMode();
    const amountLabel=form.querySelector('[data-bank-amount-label]');
    if (amountLabel) amountLabel.textContent=payrollMode()?'Payroll Total (SAR)':'Amount';
    payroll?.setPayroll(payrollMode());
  }

  function kindChanged() {
    applyKind();
    return refresh();
  }

  function open(availableOrigins,record) {
    active=true;
    if (kind) {
      kind.value=record?.request_kind==='payroll'?'payroll':'direct';
      kind.disabled=!!record;
    }
    applyKind();
    mode=record?'edit':'add';
    origins=availableOrigins;
    const companies=companyList();
    fillSelect(company,companies,'Select company',record?.company_id || (companies.length===1?companies[0][0]:''));
    company.disabled=!!record || !companies.length;
    const options=originList();
    fillSelect(origin,options,'Select originating department',record?.origin_department_id || (options.length===1?options[0][0]:''));
    origin.disabled=!!record || !options.length;
    return refresh(record?.charged_department_id,record?.project_id,record?.payroll_allocations??[]);
  }

  function ready() {
    return active && !!company.value && !!origin.value && updateSave();
  }

  function close() {
    ++serial;
    active=false;
    rows=[];
    origins=[];
    payroll?.setPayroll(false);
    payroll?.setDepartments([]);
    submit.disabled=true;
  }

  function payload() {
    if (payrollMode()) {
      if (!active || !company.value || !origin.value) throw new Error('Select a company and originating department.');
      return {p_company:company.value,p_origin:origin.value,p_allocations:payroll.serialize()};
    }
    if (!ready()) throw new Error('Select an authorized originating and charged department, and project when required.');
    return {p_company:company.value,p_origin:origin.value,p_department:department.value,p_project:project.value||null};
  }

  return {open,close,companyChanged,refresh,projectChanged,updateSave,payload,kindChanged,payrollMode,amountChanged:()=>payroll?.refresh()};
};
