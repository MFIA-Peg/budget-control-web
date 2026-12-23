window.createPrasNativeFilingAdmin = ({rpc,feedback,fillSelect}) => {
  const $=selector=>document.querySelector(selector);
  const panel=$('#pras-native-filing-admin');
  const heading=$('#pras-heading');
  const form=$('#pras-filing-admin-form');
  const {company,origin,member,department,project}=form.elements;
  const submit=form.querySelector('button[type=submit]');
  const status='#pras-filing-admin-status';
  const table=$('#pras-filing-admin-table');
  const tableBody=$('#pras-filing-admin-rows');
  let companies=[],directory=null,revision=0,saving=false,state='';
  let grantRevision=0,grantPage=0,grantCursors=[null],grantNext=null,grantLoading=false,grantError='',timer;
  const pagination=document.createElement('div');pagination.className='pras-actions';
  const search=document.createElement('input');search.type='search';search.maxLength=150;
  const previous=document.createElement('button'),next=document.createElement('button');previous.type=next.type='button';
  const pageStatus=document.createElement('span');pageStatus.setAttribute('role','status');
  pagination.append(search,previous,next,pageStatus);table.closest('.table-wrap').before(pagination);
  const copy={
    en:{title:'Cross-department Filing',intro:'Procurement Officers with existing PRAS Initiator access can already file direct payment requests for any department in their company. Use this screen for specific filing grants to other employees. Filing does not grant access to other requests or approval rights.',
      company:'Company',origin:'Originating Department',member:'Employee',department:'Charged Department',project:'Project (optional)',state:'Status',actions:'Actions',
      chooseCompany:'Select company',chooseOrigin:'Select originating department',chooseMember:'Select employee',chooseDepartment:'Select charged department',noProject:'Department only, no project',
      grant:'Grant Filing Only',revoke:'Revoke Filing',reload:'Reload',active:'Active',expired:'Unavailable',loading:'Loading authorized scopes…',
      empty:'No existing cross-department filing grants.',noEligible:'Assign creator access in the employee’s own department first.',
      created:'Filing permission granted.',removed:'Filing permission revoked.',
      duplicate:'This employee already has this exact filing permission.',stale:'Filing authority changed. Reload before saving.',
      invalid:'Choose an eligible employee, department and project in the same company.',denied:'Verified administrator or employee creator access is required.',
      failed:'Could not load or save filing permission.',confirm:'Revoke this exact filing permission? Existing requests will be kept.',search:'Search filing grants',previous:'Previous',next:'Next',page:'Page',noMatch:'No matching grants'},
    ar:{title:'صلاحية الإنشاء لأقسام أخرى',intro:'يستطيع مسؤول المشتريات المعيّن كمنشئ في PRAS رفع طلبات دفع مباشرة لجميع أقسام شركته. استخدم هذه الشاشة لمنح الموظفين الآخرين صلاحية إنشاء محددة. لا تمنح صلاحية الإنشاء الاطلاع على طلبات الآخرين أو الاعتماد.',
      company:'الشركة',origin:'القسم المنشئ',member:'الموظف',department:'القسم المتحمّل للتكلفة',project:'المشروع (اختياري)',state:'الحالة',actions:'الإجراءات',
      chooseCompany:'اختر الشركة',chooseOrigin:'اختر القسم المنشئ',chooseMember:'اختر الموظف',chooseDepartment:'اختر القسم المتحمّل',noProject:'القسم فقط، بلا مشروع',
      grant:'منح صلاحية الإنشاء فقط',revoke:'إلغاء صلاحية الإنشاء',reload:'إعادة التحميل',active:'فعّالة',expired:'غير متاحة',loading:'جارٍ تحميل النطاقات المصرّح بها…',
      empty:'لا توجد صلاحيات إنشاء لأقسام أخرى.',noEligible:'عيّن للموظف صلاحية الإنشاء في قسمه أولًا.',
      created:'تم منح صلاحية الإنشاء.',removed:'تم إلغاء صلاحية الإنشاء.',
      duplicate:'هذه الصلاحية موجودة فعليًا للموظف.',stale:'تغيّرت صلاحية الإنشاء. أعد التحميل قبل الحفظ.',
      invalid:'اختر موظفًا وقسمًا ومشروعًا مؤهلين في نفس الشركة.',denied:'يلزم دخول مدير نظام مُتحقّق منه أو صلاحية إنشاء للموظف.',
      failed:'تعذّر تحميل صلاحية الإنشاء أو حفظها.',confirm:'تلغي صلاحية الإنشاء هذه فقط؟ ستبقى الطلبات الموجودة.',search:'ابحث عن صلاحيات الإنشاء',previous:'السابق',next:'التالي',page:'الصفحة',noMatch:'لا توجد صلاحيات مطابقة'}
  };
  const language=()=>heading?.lang==='ar'?'ar':'en';
  const text=k=>copy[language()][k];
  const picker=window.createPrasPagedProjectPicker({select:project,rpc,kind:'filing',language});
  const current=id=>directory?.departments.find(row=>row.id===id);
  function message(key) {
    state=key;
    feedback(status,key?text(key):'', ['stale','invalid','denied','failed'].includes(key));
  }
  function fail(error) {
    if(error.code==='P0001' || /authority changed/i.test(error.message))return 'stale';
    if(error.code==='42501' || /administrator|creator access|sign in again/i.test(error.message))return 'denied';
    if(error.code==='22023' || /choose an|choose a/i.test(error.message))return 'invalid';
    return 'failed';
  }
  function validity() {
    return Boolean(directory && company.value && origin.value && member.value && department.value && origin.value!==department.value);
  }
  function controls() {
    company.disabled=saving;
    origin.disabled=saving || !directory?.departments.some(row=>row.employees.length);
    member.disabled=origin.disabled || !current(origin.value)?.employees.length;
    department.disabled=saving || !origin.value || !directory?.departments.some(row=>row.id!==origin.value);
    project.disabled=department.disabled || !current(department.value);
    submit.disabled=saving || !validity();
    tableBody.querySelectorAll('button').forEach(button=>{button.disabled=saving;});
  }
  function projects() {
    const scope=current(department.value)?{company:company.value,department:department.value}:null;
    picker.configure(scope,text('noProject'),saving);
    controls();
  }
  function scopes() {
    fillSelect(member,(current(origin.value)?.employees||[]).map(row=>[row.id,row.name]),text('chooseMember'),member.value);
    fillSelect(department,(directory?.departments||[]).filter(row=>row.id!==origin.value).map(row=>[row.id,row.name]),text('chooseDepartment'),department.value);
    projects();
  }
  function view() {
    fillSelect(company,companies.map(row=>[row.id,row.code+' · '+row.name]),text('chooseCompany'),
      company.value||(companies.length===1?companies[0].id:''));
    const eligible=(directory?.departments||[]).filter(row=>row.employees.length);
    fillSelect(origin,eligible.map(row=>[row.id,row.name]),text('chooseOrigin'),origin.value || (eligible.length===1?eligible[0].id:''));
    scopes();
    drawGrants();
  }
  function drawGrants(){
    tableBody.replaceChildren();
    for (const row of directory?.delegations||[]) {
      const line=tableBody.insertRow();
      for(const value of [row.name,row.origin,row.department,row.project||text('noProject'),text(row.eligible?'active':'expired')])
        line.insertCell().textContent=value;
      const revoke=document.createElement('button');
      revoke.type='button';
      revoke.textContent=text('revoke');
      revoke.setAttribute('aria-label',text('revoke')+': '+[row.name,row.origin,row.department,row.project].filter(Boolean).join(' · '));
      revoke.onclick=()=>{
        if(!saving && window.confirm(text('confirm')))void change('revoke',row);
      };
      line.insertCell().append(revoke);
    }
    table.hidden=!directory?.delegations.length;
    search.placeholder=text('search');search.setAttribute('aria-label',text('search'));
    previous.textContent=text('previous');next.textContent=text('next');
    search.disabled=!directory||saving;
    previous.disabled=!directory||grantLoading||grantPage===0||saving;
    next.disabled=!directory||grantLoading||!grantNext||saving;
    pageStatus.textContent=grantError||(!directory?'':grantLoading?text('loading'):directory.delegations.length?text('page')+' '+(grantPage+1):text('noMatch'));
    controls();
  }
  function clearGrants(){
    ++grantRevision;clearTimeout(timer);grantPage=0;grantCursors=[null];grantNext=null;grantLoading=false;grantError='';
    if(directory)directory.delegations=[];
    drawGrants();
  }
  async function loadGrants(page=0){
    if(!directory||panel.hidden||!panel.open)return;
    const token=++grantRevision,selected=company.value,term=search.value.trim(),cursor=grantCursors[page]??null;
    grantLoading=true;grantError='';directory.delegations=[];drawGrants();
    try{
      const result=await rpc('native_filing_grants_page',{p_company:selected,p_search:term,p_after:cursor,p_limit:50});
      if(token!==grantRevision||selected!==company.value||term!==search.value.trim()||panel.hidden||!panel.open)return;
      if(!Array.isArray(result?.rows))throw Error('Invalid filing grants page');
      directory.delegations=result.rows;grantNext=result.next;grantPage=page;
      grantCursors=grantCursors.slice(0,page+1);if(result.next)grantCursors.push(result.next);
    }catch(error){if(token===grantRevision)grantError=error.message;}
    finally{if(token===grantRevision){grantLoading=false;drawGrants();}}
  }
  previous.onclick=()=>void loadGrants(Math.max(0,grantPage-1));
  next.onclick=()=>{if(grantNext)void loadGrants(grantPage+1);};
  search.oninput=()=>{clearGrants();timer=setTimeout(()=>void loadGrants(),250);};
  function translate() {
    panel.lang=language();
    panel.dir=language()==='ar'?'rtl':'ltr';
    panel.querySelectorAll('[data-filing-admin-copy]').forEach(node=>{node.textContent=text(node.dataset.filingAdminCopy);});
    view();message(state);
  }
  if(heading)new MutationObserver(translate).observe(heading,{attributes:true,attributeFilter:['lang']});
  async function load(success='') {
    const token=++revision;
    const selected=company.value;
    directory=null;clearGrants();view();
    if(panel.hidden || !panel.open || !selected){message('');return;}
    message('loading');
    try {
      const result=await rpc('native_filing_departments',{p_company:selected});
      if(token!==revision)return;
      directory={departments:result,delegations:[]};view();
      await loadGrants();
      if(token!==revision)return;
      message(success||(!result.some(row=>row.employees.length)?'noEligible':''));

    } catch(error){if(token===revision)message(fail(error));}
  }
  async function change(action,row=null) {
    if(saving||!directory||(action==='grant'&&!validity()))return;
    const token=revision;
    const selected=company.value;
    const target=row ? {p_member:row.member,p_origin:row.origin_id,p_department:row.department_id,p_project:row.project_id,p_expected_id:row.id}
      : {p_member:member.value,p_origin:origin.value,p_department:department.value,p_project:project.value||null,p_expected_id:null};
    if(action==='grant'&&directory.delegations.some(g=>g.member===target.p_member&&g.origin_id===target.p_origin&&
      g.department_id===target.p_department&&g.project_id===target.p_project)){message('duplicate');return;}
    saving=true;controls();
    try {
      await rpc('set_native_filing_delegation',{...target,p_company:selected,p_action:action});
      if(token===revision)await load(action==='grant'?'created':'removed');
    } catch(error){if(token===revision)message(fail(error));}
    finally {saving=false;controls();}
  }
  form.onsubmit=event=>{event.preventDefault();return change('grant');};
  company.onchange=()=>{search.value='';void load();};
  origin.onchange=()=>{department.value='';project.value='';member.value='';scopes();};
  department.onchange=()=>{project.value='';projects();};
  member.onchange=project.onchange=controls;
  $('#pras-filing-admin-reload').onclick=()=>load();
  panel.addEventListener('toggle',()=>{if(panel.open&&!panel.hidden)void load();else {++revision;picker.close();clearGrants();}});
  function reset() {
    ++revision;panel.hidden=true;panel.open=false;form.reset();
    companies=[];directory=null;search.value='';clearGrants();picker.configure(null,text('noProject'),true,true);view();message('');
  }
  function configure(workspace) {
    if(!workspace.administrator)return reset();
    const previous=company.value;
    companies=workspace.companies;
    panel.hidden=false;view();
    if(panel.open&&company.value!==previous)void load();
  }
  translate();
  return {configure,reset};
};
