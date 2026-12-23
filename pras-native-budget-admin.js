window.createPrasNativeBudgetAdmin = ({rpc,feedback,fillSelect}) => {
  const $ = selector => document.querySelector(selector);
  const panel = $('#payment-budget');
  const form = $('#payment-limit-form');
  const save = form.querySelector('[type=submit]');
  const reload = $('#payment-native-budget-reload');
  const status = '#payment-limit-feedback';
  const {company,department,project,kind,period,amount,source} = form.elements;
  const copy = {
    en: {title:'Monthly Payment Budget',help:'Set an approved SAR limit for a department or project. Payroll uses the department only.',
      company:'Company',department:'Charge Department',project:'Project (optional)',kind:'Budget Category',period:'Budget Month',
      amount:'Approved Limit (SAR)',source:'Approved Budget Reference',operating:'Operating',payroll:'Payroll',save:'Save Approved Limit',reload:'Reload',
      selectCompany:'Select company',selectDepartment:'Select department',noProject:'No project (department budget)',
      pick:'Select a charge department and month.',directory:'Loading company departments…',loading:'Loading the selected budget…',
      empty:'No active PRAS departments have been configured for this company.',
      missing:'No approved budget for this selection and month. This is not a zero budget.',
      saved:'Approved budget saved.',stale:'Another user changed this budget. Reload before saving.',
      invalid:'Check the department, project, month, amount and approval reference.',
      denied:'Verified Finance permissions are required for this scope.',unavailable:'The budget could not be loaded or saved.',
      available:'Available SAR',spent:'Spent SAR',reserved:'Reserved SAR',shortfall:'Above the approved limit SAR'},
    ar: {title:'موازنة الصرف الشهرية',help:'حدّد سقف الصرف المعتمد بالريال للقسم أو المشروع. الرواتب تُحمّل على القسم فقط.',
      company:'الشركة',department:'القسم المتحمّل للتكلفة',project:'المشروع (اختياري)',kind:'نوع الموازنة',period:'شهر الموازنة',
      amount:'السقف المعتمد (ريال)',source:'مرجع اعتماد الموازنة',operating:'تشغيلية',payroll:'رواتب',save:'حفظ السقف المعتمد',reload:'إعادة التحميل',
      selectCompany:'اختر الشركة',selectDepartment:'اختر القسم',noProject:'بلا مشروع (موازنة القسم)',
      pick:'اختر القسم المتحمّل للتكلفة والشهر.',directory:'جارٍ تحميل أقسام الشركة…',loading:'جارٍ تحميل الموازنة المحددة…',
      empty:'لم تُعرّف أقسام براس فعّالة لهذه الشركة.',
      missing:'لا توجد موازنة معتمدة لهذا الاختيار والشهر. هذا لا يعني أن الموازنة صفر.',
      saved:'تم حفظ الموازنة المعتمدة.',stale:'عدّل مستخدم آخر هذه الموازنة. أعد التحميل قبل الحفظ.',
      invalid:'تحقّق من القسم والمشروع والشهر والمبلغ ومرجع الاعتماد.',
      denied:'يتطلب الإجراء صلاحية مالية مؤكّدة لهذا النطاق.',unavailable:'تعذّر تحميل الموازنة أو حفظها.',
      available:'المتاح بالريال',spent:'المصروف بالريال',reserved:'المحجوز بالريال',shortfall:'تجاوز السقف المعتمد بالريال'}
  };
  let companies=[], departments=[], sequence=0, companySequence=0, loaded=null, saving=false, dirty=false, directoryCompany='', directoryLoading=false;
  let sectionActive=false;
  let display={type:'',value:null};
  const heading=$('#pras-heading');
  const language=()=>heading?.lang==='ar' ? 'ar' : 'en';
  const text=key=>copy[language()][key];
  const picker=window.createPrasPagedProjectPicker({select:project,rpc,kind:'budget',language});
  const visible=()=>sectionActive && !panel.hidden;
  function show(type,value=null) {
    display={type,value};
    const parts=[];
    if (type) parts.push(text(type));
    if (value) {
      if (value.state==='missing_budget') parts.push(text('missing'));
      else parts.push(text('available') + ' ' + value.available_sar);
      parts.push(text('reserved') + ' ' + value.reserved_sar,text('spent') + ' ' + value.spent_sar);
      if (Number(value.shortfall_sar)>0) parts.push(text('shortfall') + ' ' + value.shortfall_sar);
    }
    feedback(status,parts.join(' · '),['invalid','denied','stale','unavailable'].includes(type));
  }
  function loadError(error) {
    if (error.code==='P0001' || /Reload before saving|Reload the latest plan/i.test(error.message)) return 'stale';
    if (error.code==='42501' || /finance approval access|sign in again/i.test(error.message)) return 'denied';
    if (error.code==='22023' || /Choose a valid month|Enter a SAR limit|Choose an active native PRAS/i.test(error.message)) return 'invalid';
    return 'unavailable';
  }
  function showFields(enabled) {
    amount.disabled=source.disabled=save.disabled=!enabled || saving;
  }
  function fillProjects() {
    const scope=kind.value!=='payroll' && departments.some(row=>row.id===department.value)
      ? {company:company.value,department:department.value} : null;
    picker.configure(scope,text('noProject'));
  }
  function fillDepartments() {
    fillSelect(department,departments.map(row=>[row.id,row.name]),text('selectDepartment'),department.value);
    department.disabled=!departments.length;
    fillProjects();
  }
  function fillCompanies() {
    fillSelect(company,companies.map(row=>[row.id,row.code ? row.code+' · '+row.name : row.name]),text('selectCompany'),
      company.value || (companies.length===1 ? companies[0].id : ''));
  }
  function translate() {
    panel.lang=language();
    panel.dir=language()==='ar' ? 'rtl' : 'ltr';
    panel.querySelectorAll('[data-budget-copy]').forEach(node=>{node.textContent=text(node.dataset.budgetCopy);});
    fillCompanies();fillDepartments();show(display.type,display.value);
  }
  if (heading) new MutationObserver(translate).observe(heading,{attributes:true,attributeFilter:['lang']});
  function key() {
    if (!company.value || !department.value || !period.value) return null;
    return {p_company:company.value,p_department:department.value,p_project:kind.value==='payroll' ? null : project.value || null,
      p_kind:kind.value,p_period:period.value+'-01'};
  }
  async function read(message='') {
    const current=++sequence;
    const scope=key();
    loaded=null;dirty=false;showFields(false);
    amount.value=source.value='';
    if (!visible()) return;
    if (!scope) {show(departments.length ? 'pick' : company.value ? 'empty' : '');return;}
    show('loading');
    try {
      const details=await rpc('native_budget_plan',scope);
      if (current!==sequence) return;
      loaded={scope,version:details.version};
      amount.value=details.approved_sar??'';
      source.value=details.approved_reference??'';
      showFields(true);
      show(message,details);
    } catch(error) { if (current===sequence) show(loadError(error)); }
  }
  async function readDirectory() {
    if (!visible()) return;
    const current=++companySequence;
    const companyId=company.value;
    directoryCompany='';directoryLoading=true;
    const previous=department.value;
    ++sequence;departments=[];loaded=null;dirty=false;
    amount.value=source.value='';showFields(false);fillDepartments();
    if (!companyId) {directoryLoading=false;show('');return;}
    show('directory');
    try {
      const records=await rpc('native_budget_departments',{p_company:companyId});
      if (current!==companySequence) return;
      departments=records;directoryCompany=companyId;
      fillDepartments();
      if (records.some(row=>row.id===previous)) {department.value=previous;fillProjects();}
      void read();
    } catch(error) {if (current===companySequence) show(loadError(error));}
    finally {if(current===companySequence)directoryLoading=false;}
  }
  company.onchange=readDirectory;
  department.onchange=()=>{fillProjects();void read();};
  kind.onchange=()=>{fillProjects();void read();};
  project.onchange=period.onchange=()=>read();
  amount.oninput=source.oninput=()=>{dirty=true;};
  reload.onclick=()=>company.value && departments.length ? read() : readDirectory();

  form.onsubmit=async event=>{
    event.preventDefault();
    if (saving || !loaded || !form.reportValidity()) return;
    const current=sequence;
    const scope={...loaded.scope,p_limit:amount.value,p_source:source.value,p_version:loaded.version};
    saving=true;showFields(false);
    try {
      await rpc('save_native_budget_plan',scope);
      if (current===sequence) await read('saved');
    } catch(error) {
      if (current===sequence) {
        const type=loadError(error);
        if (type==='stale') loaded=null;
        show(type);
      }
    } finally {saving=false;showFields(Boolean(loaded));}
  };
  function setCompanies(values) {
    const previous=company.value;
    companies=values;
    fillCompanies();
    if(company.value!==previous){
      ++companySequence;++sequence;directoryCompany='';directoryLoading=false;
      departments=[];loaded=null;fillDepartments();showFields(false);
    }
    if(visible() && directoryCompany!==company.value && !directoryLoading)void readDirectory();
  }
  function reset() {
    ++sequence;++companySequence;
    form.reset();companies=[];departments=[];loaded=null;dirty=false;
    directoryCompany='';directoryLoading=false;
    picker.configure(null,text('noProject'),true,true);
    fillCompanies();fillDepartments();showFields(false);show('');
  }
  window.addEventListener('pras-operating-scope',event=>{
    const next=event.detail.scope==='initial/monthly-budget';
    if(next===sectionActive)return;
    sectionActive=next;
    if(!next){picker.close();return;}
    if(visible()&&!directoryLoading){
      if(directoryCompany!==company.value)void readDirectory();
      else if(key()&&!loaded)void read();
    }
  });
  translate();showFields(false);
  return {setCompanies,reset,refresh:()=>{if (visible() && panel.open && !dirty && !saving && loaded) return read();}};
};
