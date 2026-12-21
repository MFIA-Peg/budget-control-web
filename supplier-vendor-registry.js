(()=>{'use strict';
const norm=x=>String(x??'').trim().toLowerCase();
const identity=x=>String(x??'');
// ISO alpha-2 country codes, matching the existing PRAS bank-account country register.
const countryCodes='AD AE AF AG AI AL AM AO AQ AR AS AT AU AW AX AZ BA BB BD BE BF BG BH BI BJ BL BM BN BO BQ BR BS BT BV BW BY BZ CA CC CD CF CG CH CI CK CL CM CN CO CR CU CV CW CX CY CZ DE DJ DK DM DO DZ EC EE EG EH ER ES ET FI FJ FK FM FO FR GA GB GD GE GF GG GH GI GL GM GN GP GQ GR GS GT GU GW GY HK HM HN HR HT HU ID IE IL IM IN IO IQ IR IS IT JE JM JO JP KE KG KH KI KM KN KP KR KW KY KZ LA LB LC LI LK LR LS LT LU LV LY MA MC MD ME MF MG MH MK ML MM MN MO MP MQ MR MS MT MU MV MW MX MY MZ NA NC NE NF NG NI NL NO NP NR NU NZ OM PA PE PF PG PH PK PL PM PN PR PS PT PW PY QA RE RO RS RU RW SA SB SC SD SE SG SH SI SJ SK SL SM SN SO SR SS ST SV SX SY SZ TC TD TF TG TH TJ TK TL TM TN TO TR TT TV TW TZ UA UG UM US UY UZ VA VC VE VG VI VN VU WF WS YE YT ZA ZM ZW'.split(' ');
const regionName=typeof Intl.DisplayNames==='function'?new Intl.DisplayNames(['en'],{type:'region'}):null;
const countryLabel=code=>(regionName?.of(code)||code)+' ('+code+')';
const countryOptions=countryCodes.map(code=>({code,label:countryLabel(code)})).sort((a,b)=>a.label.localeCompare(b.label,'en'));
function setCountry(control,value){
 const code=String(value??'').trim().toUpperCase();
 // Keep existing saved codes available, without allowing invented codes in a new record.
 if(/^[A-Z]{2}$/.test(code)&&!Array.from(control.options).some(x=>x.value===code)){
  control.add(new Option(code+' (saved country code)',code));
 }
 const changed=control.value!==code;control.value=code;
 if(changed)control.dispatchEvent(new Event('change',{bubbles:true}));
}
function countryLock(control,locked){
 control.disabled=locked;
 if(!locked)window.enhancePortalDropdowns?.(control.parentElement);
}

const exists=(rows,c,r,p,d=null)=>rows.some(x=>identity(x.company_id)===identity(c)&&x.role_code===r&&x.permission_code===p&&(d===null||identity(x.department_id)===identity(d)));
window.SupplierVendorRegistry={
 async notice({rpc,registry,comparisonId,host}){
  const warning=document.createElement('section');warning.className='panel vendor-approval-warning';warning.setAttribute('role','status');
  warning.style.cssText='padding:.65rem;border:1px solid #b91c1c;border-radius:5px;background:#fff2f2;margin:.5rem 0;color:#991b1b';
  warning.textContent='Checking vendor approval…';host.append(warning);
  const paint=async()=>{
   try{
    const data=await rpc('vendor_comparison_status',{p_comparison_id:comparisonId});
    if(!warning.isConnected)return;
    const pending=(data.vendors||[]).filter(v=>v.status!=='approved'||v.bank_proof_pending===true);
    warning.hidden=!pending.length;warning.replaceChildren();
    if(!pending.length)return;
    const title=document.createElement('strong');title.textContent='Supplier / beneficiary registration alerts';warning.append(title);
    for(const v of pending){
     const row=document.createElement('div');row.textContent=v.name+' — '+(v.status==='approved'?'Beneficiary bank ownership proof missing':({pending_review:'Supplier not approved — Awaiting Procurement review',pending_finance:'Supplier not approved — Awaiting Finance approval',returned:'Supplier not approved — Returned for correction',needs_completion:'Supplier not approved — Registration incomplete'}[v.status]||'Supplier not approved'))+(v.bank_proof_pending&&v.status!=='approved'?' · Beneficiary bank ownership proof missing':'');
     if(v.request_id){const button=document.createElement('button');button.type='button';button.className='secondary';button.textContent='Review vendor';button.onclick=()=>void registry.open({company:data.company_id,requestId:v.request_id,onClosed:paint,preserveComparison:true,reviewOnly:true});row.append(' ',button);}
     warning.append(row);
    }
    const refresh=document.createElement('button');refresh.type='button';refresh.className='secondary';refresh.textContent='Refresh vendor status';refresh.onclick=paint;warning.append(refresh);
   }catch(e){if(warning.isConnected){warning.hidden=false;warning.textContent='Vendor approval could not be checked. Final approval still requires approved vendors. '+e.message;}}
  };
  await paint();
 },
 boot({rpc,onCatalogChanged,getCompany,central=false}){
  const n=(tag,txt='',host)=>{const el=document.createElement(tag);el.textContent=txt;if(host)host.append(el);return el;};
  let dialog,root,grants=[],companies=[],seq=0,preserveComparison=false,openOptions={};
  async function paint(c, correction=null,preselected=null){
   const generation=++seq;
   root.replaceChildren();
   const header=n('header','',root);header.className='vr-header';
   const heading=n('h2',central?'Shared Data · Suppliers':openOptions.reviewOnly?'Vendor registration reviews':'Complete existing supplier',header);heading.id='vr-title';
   const tools=n('div','',header);tools.className='vr-tools';
   const select=n('select','',n('label','Company ',tools));select.setAttribute('aria-label','Company');
   for(const entry of companies){const o=n('option',entry.name,select);o.value=entry.id;}
   select.value=c;select.disabled=!!openOptions.requestId||!!preselected;select.onchange=()=>void paint(select.value);
   const close=n('button','Close',tools);close.type='button';close.className='secondary';close.onclick=()=>dialog.close();
   const status=n('p','Loading…',root);status.className='vr-status';status.setAttribute('role','status');status.setAttribute('aria-live','polite');
   const body=n('div','',root);body.className='vr-body';
   const queue=n('section','',body);queue.className='vr-queue';n('h3','Registration requests',queue);
   const rows=await rpc('vendor_request_queue',{p_company:c,...(openOptions.requestId?{p_request:openOptions.requestId}:{})});
   if(generation!==seq||!dialog.open)return;
   status.textContent='';
   if(openOptions.requestId&&!rows.length)status.textContent='This request is not yet available for your review. Procurement may need to review it first.';
   const dept=grants.find(x=>identity(x.company_id)===identity(c)&&norm(x.department)==='procurement'&&x.role_code==='entry'&&x.permission_code==='add');
   const centralScope=central?grants.find(x=>identity(x.company_id)===identity(c)):null;
   const canAdd=centralScope?.shared_add===true,canEdit=centralScope?.shared_edit===true;
   const temporary=!central&&!openOptions.reviewOnly&&preselected?.can_complete===true;
   const mayManage=!!dept&&(central&&(canAdd||canEdit)||temporary);
   if(central&&centralScope?.shared_read===true){
    const records=await rpc('vendor_pricing_options',{p_company:c});
    if(generation!==seq||!dialog.open)return;
    const list=n('details','',body);n('summary','Supplier list ('+records.length+')',list);
    const search=n('input','',list);search.type='search';search.placeholder='Search suppliers';search.setAttribute('aria-label','Search suppliers');
    const found=n('div','',list);
    function filter(){
     const term=norm(search.value);found.replaceChildren();
     for(const record of records.filter(r=>norm(r.name).includes(term))){
      const item=n('p',record.name+' · '+({approved:'Approved',needs_completion:'Registration incomplete',returned:'Returned',pending_review:'Awaiting Procurement review',pending_finance:'Awaiting Finance approval'}[record.status]||record.status),found);
      if(canEdit&&['approved','needs_completion'].includes(record.status)&&dept){const b=n('button','Edit',item);b.type='button';b.onclick=()=>void paint(c,null,record).catch(e=>status.textContent=e.message);}
     }
    }
    search.oninput=filter;filter();
   }
   const mutate=async(button,operation)=>{
    button.disabled=true;
    try{
     const registered=await operation();
     if(registered?.registered&&openOptions.onRegistered){
      await openOptions.onRegistered(registered);if(dialog.open)dialog.close();return;
     }
     try{if(!preserveComparison||registered?.registered)await onCatalogChanged?.();}catch{}
     if(dialog.open)await paint(c);
    }
    catch(e){status.textContent=e.message;button.disabled=false;}
   };
   if(mayManage&&(!openOptions.requestId||correction||rows.some(x=>x.state==='returned'&&identity(x.supplier_id)===identity(preselected?.id)))){
    if(!correction&&preselected?.status==='returned')correction=rows.find(x=>x.state==='returned'&&identity(x.supplier_id)===identity(preselected.id)&&(!temporary||!x.intake_created_supplier))||null;
    if(preselected?.status==='returned'&&!correction){status.textContent='This returned request must be corrected by its original authorized creator in Shared Data.';return;}
    const form=n('form','',body),mode=n('select','',n('label','Existing vendor (optional) ',form));form.className='vr-wizard';form.noValidate=true;form.hidden=true;
    mode.setAttribute('aria-label','Existing vendor');n('option',canAdd?'New registration':'Choose existing supplier',mode).value='';
    const field=(label,type='text')=>{const box=n('input','',n('label',label+' ',form));box.type=type;box.setAttribute('aria-label',label);return box};
    const name=field('Vendor name'),phone=field('Phone','tel'),email=field('Email','email'),currency=field('Currency');
    const kindSelect=n('select','',n('label','Supplier type ',form));kindSelect.setAttribute('aria-label','Supplier type');kindSelect.required=true;
    for(const [v,label] of [['','Select supplier type'],['local_individual','Local individual'],['local_company','Local company'],['international','International supplier']])n('option',label,kindSelect).value=v;
    const entityType=n('select','',n('label','Entity type ',form));entityType.setAttribute('aria-label','Entity type');
    for(const [v,label] of [['','Select type'],['company','Company'],['individual','Individual']])n('option',label,entityType).value=v;
    const nationalAddress=field('National address'),bankAddress=field('Bank address'),beneficiaryAddress=field('Beneficiary address');
    for(const f of [nationalAddress,bankAddress,beneficiaryAddress])f.maxLength=500;
    name.required=true;currency.pattern='[A-Za-z]{3}';currency.maxLength=3;
    const makeCountry=(host,title,required=false)=>{
      const control=n('select','',n('label',title+' ',host));control.setAttribute('aria-label',title);
      control.dataset.alwaysSearch='true';control.required=required;control.add(new Option('Select country',''));
      for(const option of countryOptions)control.add(new Option(option.label,option.code));
      return control;
    };
    const legal=makeCountry(form,'Legal registration country code'),commercial=field('Business / Commercial Registration number'),tax=field('Tax Registration / VAT number');
    commercial.maxLength=tax.maxLength=40;

    const evidenceTitles={commercial:'Commercial Registration certificate',zakat:'Zakat certificate',address:'National Address',vat:'VAT registration certificate'};
    const taxStatus=n('select','',n('label','Tax registration status ',form));taxStatus.setAttribute('aria-label','Tax registration status');
    for(const [value,title] of [['','Choose tax status'],['registered','Registered'],['not_registered','Not registered'],['not_applicable','Not applicable']])n('option',title,taxStatus).value=value;
    const evidence=n('fieldset','',form);n('legend','Supplier registration documents',evidence);
    n('p','All registration attachments are optional. PDF, JPEG or PNG, up to 2 MiB each.',evidence);
    const docs={};
    for(const [kind,title] of Object.entries(evidenceTitles)){
     const row=n('div','',evidence);
     const upload=n('input','',n('label',title+' ',row));upload.type='file';upload.accept='application/pdf,image/jpeg,image/png';upload.setAttribute('aria-label',title);
     const reason=(kind==='zakat'||kind==='address')?n('input','',n('label',title+' not applicable reason ',row)):null;
     if(reason){reason.maxLength=500;reason.setAttribute('aria-label',title+' not applicable reason');reason.oninput=()=>updateTax();}
     docs[kind]={upload,reason,row};
    }
    function updateTax(){
     const type=kindSelect.value,local=type.startsWith('local_'),international=type==='international';
     if(local){setCountry(legal,'SA');if(!currency.value)currency.value='SAR';}
     countryLock(legal,local);
     phone.required=email.required=currency.required=entityType.required=bankAddress.required=beneficiaryAddress.required=international;
     entityType.parentElement.hidden=bankAddress.parentElement.hidden=beneficiaryAddress.parentElement.hidden=!international;
     nationalAddress.parentElement.hidden=!local;
     commercial.required=type==='local_company';
     tax.required=false;tax.disabled=false;
     for(const d of Object.values(docs)){d.upload.required=false;if(d.reason){d.reason.parentElement.hidden=true;d.reason.disabled=true;}}
     docs.vat.row.hidden=false;docs.vat.upload.disabled=false;
    }
    taxStatus.onchange=legal.onchange=updateTax;kindSelect.onchange=()=>{updateTax();if(bank)bankRequirements();};updateTax();
    async function registrationDocuments(){
     const data={};
     for(const [k,d] of Object.entries(docs)){
      if(d.upload.disabled)continue;
      const reason=!d.reason?.disabled?d.reason?.value.trim():null;
      const file=d.upload.files[0];
      if(reason&&file)throw Error('Choose a document or give a reason, not both: '+evidenceTitles[k]+'.');
      if(reason){data[k]={reason};continue;}
      if(!file)continue;
      if(file.size>2097152||!['application/pdf','image/jpeg','image/png'].includes(file.type))
       throw Error(evidenceTitles[k]+': attach a PDF, JPEG or PNG up to 2 MiB.');
      const content=await new Promise((resolve,reject)=>{const reader=new FileReader();reader.onerror=()=>reject(Error('Could not read document.'));reader.onload=()=>resolve(String(reader.result).split(',')[1]);reader.readAsDataURL(file);});
      data[k]={filename:file.name,mime:file.type,content_base64:content};
     }
     return data;
    }
    const history=n('fieldset','',form);n('legend','Find an existing historical supplier',history);
    const query=n('input','',n('label','Supplier name search ',history));query.setAttribute('aria-label','Historical supplier name');query.maxLength=150;
    const find=n('button','Search historical suppliers',history);find.type='button';
    const result=n('select','',n('label','Historical supplier ',history));result.setAttribute('aria-label','Historical supplier');
    n('option','Select a matching supplier',result).value='';
    const hits=new Map();
    find.onclick=async()=>{
      if(query.value.trim().length<2){status.textContent='Enter at least two letters from the supplier name.';return;}
      find.disabled=true;
      try{
       const matches=await rpc('vendor_search_historical',{p_company:c,p_department:dept.department_id,p_name:query.value.trim()});
       if(generation!==seq||!dialog.open)return;
       hits.clear();result.replaceChildren();n('option','Select a matching supplier',result).value='';
       for(const match of matches){hits.set(identity(match.id),match);n('option',match.name,result).value=identity(match.id);}
       name.readOnly=!canAdd;name.value='';
       status.textContent=matches.length?matches.length+' matching historical suppliers. Select the matching record.':'No matching historical supplier is available for this company.';
      }catch(e){status.textContent=e.message;}finally{find.disabled=false;}
    };
    result.onchange=()=>{const match=hits.get(result.value);name.value=match?.name||'';name.readOnly=!!match||!canAdd;};
    const catalog=canAdd&&!canEdit&&!temporary?[]:await rpc('vendor_company_catalog',{p_company:c,p_include_incomplete:true});
    if(generation!==seq||!dialog.open)return;
    const current=new Map(catalog.map(x=>[identity(x.id),x]));
    for(const x of catalog)if(canEdit||temporary)n('option',x.name,mode).value=identity(x.id);
    const bank=n('fieldset','',form);n('legend','Initial bank details and proof',bank);
    const secureField=(title,type='text',needed=true)=>{const e=n('input','',n('label',title+' ',bank));e.type=type;e.required=needed;e.autocomplete='off';e.setAttribute('aria-label',title);return e};
    const bankName=secureField('Bank name'),holder=secureField('Account holder'),country=makeCountry(bank,'Bank country code',true),bic=secureField('SWIFT / BIC','text',false),number=secureField('IBAN or account number','password'),secondary=secureField('Account number alongside IBAN','password',false);
    setCountry(country,'SA');
    n('small','Enter the IBAN if the account uses IBAN; otherwise enter the domestic account number.',number.parentElement);
    n('small','Enter the domestic bank account number separately when an IBAN is used.',secondary.parentElement);
    const intermediary=secureField('Intermediary bank name','text',false),intermediaryBic=secureField('Intermediary SWIFT / BIC','text',false);
    const kind=n('select','',n('label','Account ID format ',bank));kind.setAttribute('aria-label','Account ID format');n('option','IBAN',kind).value='iban';n('option','Account number',kind).value='account';
    const proof=secureField('Bank proof (optional at registration)','file',false);proof.accept='application/pdf,image/jpeg,image/png';
    function bankRequirements(){
      const local=kindSelect.value.startsWith('local_');
      if(local){setCountry(country,'SA');kind.value='iban';}
      countryLock(country,local);kind.disabled=local;
      bankName.required=!bank.disabled&&kindSelect.value!=='local_individual';
      secondary.required=!bank.disabled&&local;
      bic.required=!bank.disabled&&!local&&kind.value==='account';
      proof.required=false;
    }
    country.onchange=kind.onchange=bankRequirements;bankRequirements();
    function resetSensitive(){number.value='';secondary.value='';proof.value='';}
    dialog.addEventListener('close',resetSensitive,{once:true});
    function setPolicy(x){
      const p=x?.registration_policy||{};kindSelect.value=p.kind||'';
      kindSelect.disabled=!!p.kind;entityType.value=p.entity_type||'';nationalAddress.value=p.national_address||'';bankAddress.value=p.bank_address||'';beneficiaryAddress.value=p.beneficiary_address||'';
    }
    mode.onchange=()=>{const x=current.get(mode.value);setPolicy(x);name.readOnly=!!x||!canAdd;history.hidden=history.disabled=!!x;result.value='';commercial.value=x?.commercial_registration||'';setCountry(legal,x?.legal_registration_country||'');taxStatus.value=x?.tax_registration_status||'';updateTax();tax.value=x?.tax_registration||'';name.value=x?.name||'';phone.value=x?.phone||'';email.value=x?.email||'';currency.value=x?.currency||'';bank.hidden=bank.disabled=!!x;bankRequirements();resetSensitive();};
    if(preselected&&!correction){
      const existing=current.get(identity(preselected.id));
      if(existing){mode.value=identity(preselected.id);mode.onchange();}
      else if(preselected.status==='needs_completion'){
       hits.set(identity(preselected.id),preselected);n('option',preselected.name,result).value=identity(preselected.id);
       result.value=identity(preselected.id);result.onchange();query.value=preselected.name;
       status.textContent='Complete the selected supplier registration and bank details to use it in this comparison.';
      }
    }
    if(correction){
      mode.disabled=history.disabled=history.hidden=true;setPolicy(correction);name.readOnly=true;commercial.value=correction.commercial_registration||'';setCountry(legal,correction.legal_registration_country||'');taxStatus.value=correction.tax_registration_status||'';updateTax();tax.value=correction.tax_registration||'';
      name.value=correction.vendor_name;phone.value=correction.phone||'';email.value=correction.email||'';currency.value=correction.currency||'';
      bank.hidden=bank.disabled=correction.expected_version>0;bankRequirements();
      const correctionNote=n('p','Correct this same request. For initial enrollment, provide fresh bank proof. Return reason: '+(correction.note||'—'),form);correctionNote.className='vr-correction';
    }
    if(!canAdd&&!preselected&&!correction)name.readOnly=true;
    if(temporary){mode.disabled=true;mode.parentElement.hidden=true;history.hidden=history.disabled=true;}
    if(!canEdit&&!temporary){mode.parentElement.hidden=mode.disabled=true;history.hidden=history.disabled=true;}
    const banner=n('div','',form);banner.className='vr-step-header';
    const progress=n('ol','',banner);progress.className='vr-progress';progress.setAttribute('aria-label','Registration steps');
    const stepNames=['Vendor identity','Contact & registration','Bank details','Documents & submission'];
    const stepHints=[temporary?'Complete the selected existing supplier.':canAdd&&canEdit?'Choose an existing supplier or register a new one.':canAdd?'Register a new supplier.':'Choose an existing supplier.','Enter contact, commercial and tax information. Required fields depend on supplier type.','Enter the account information required for this supplier. Existing verified accounts are not changed here.','Attach available registration records and review before sending.'];
    const steps=stepNames.map((title,i)=>{
      const indicator=n('li','',progress);n('span',String(i+1),indicator);n('span',title,indicator);
      const section=n('section','',form);section.className='vr-step';section.setAttribute('aria-label',title);
      const stepTitle=n('h3',(i+1)+'. '+title,section);stepTitle.tabIndex=-1;
      n('p',stepHints[i],section).className='vr-step-hint';
      const grid=n('div','',section);grid.className='vr-fields';
      return {indicator,section,stepTitle,grid};
    });
    const place=(step,...elements)=>{for(const element of elements)steps[step].grid.append(element);};
    const historyPanel=n('details','',steps[0].grid);historyPanel.className='vr-history';
    n('summary','Find an existing historical supplier',historyPanel);historyPanel.append(history);
    history.querySelector('legend').hidden=true;
    historyPanel.hidden=history.hidden;
    mode.addEventListener('change',()=>{historyPanel.hidden=history.hidden;});
    place(0,mode.parentElement,historyPanel,name.parentElement,kindSelect.parentElement,entityType.parentElement,legal.parentElement);
    place(1,phone.parentElement,email.parentElement,currency.parentElement,nationalAddress.parentElement,beneficiaryAddress.parentElement,commercial.parentElement,taxStatus.parentElement,tax.parentElement);
    place(2,bank,bankAddress.parentElement);
    if(!legal.disabled)countryLock(legal,false);if(!country.disabled)countryLock(country,false);
    // Account format first; retain the original inputs, existing disabled state and policy.
    bank.insertBefore(kind.parentElement,bankName.parentElement);
    const bankHint=n('p','Bank account details are submitted securely. A bank ownership certificate is optional at intake, but payment upload is blocked until the creator supplies it.',steps[2].section);bankHint.className='vr-notice';
    const existingHint=n('p','Existing account details are maintained in the authorized payment workflow.',steps[2].section);existingHint.className='vr-notice';
    place(3,evidence);
    const summary=n('p','',steps[3].section);summary.className='vr-notice';
    const correctionNote=form.querySelector('.vr-correction');if(correctionNote)form.prepend(correctionNote);
    form.prepend(banner);
    const nav=n('div','',form);nav.className='vr-nav';
    const previous=n('button','Previous',nav);previous.type='button';previous.className='secondary';
    const position=n('span','',nav);position.className='vr-position';position.setAttribute('aria-live','polite');
    const next=n('button','Next',nav);next.type='button';
    const submit=n('button',correction?'Resubmit to Procurement review':'Send to Procurement review',nav);submit.type='submit';
    let stepIndex=0,submitting=false;
    function showStep(index,focus=true){
      stepIndex=Math.max(0,Math.min(steps.length-1,index));
      for(let i=0;i<steps.length;i++){
       steps[i].section.hidden=i!==stepIndex;
       steps[i].indicator.classList.toggle('is-current',i===stepIndex);
       steps[i].indicator.classList.toggle('is-complete',i<stepIndex);
       if(i===stepIndex)steps[i].indicator.setAttribute('aria-current','step');else steps[i].indicator.removeAttribute('aria-current');
      }
      previous.disabled=stepIndex===0||submitting;next.hidden=stepIndex===steps.length-1;
      submit.hidden=stepIndex!==steps.length-1;position.textContent='Step '+(stepIndex+1)+' of '+steps.length;
      existingHint.hidden=!bank.disabled;bankHint.hidden=bank.disabled;
      summary.textContent='Supplier: '+(name.value.trim()||'—')+' · '+(kindSelect.selectedOptions[0]?.textContent||'—')+' · '+(currency.value.trim()||'Currency not specified')+'. Only submission sends the request for review.';
      if(focus)steps[stepIndex].stepTitle.focus({preventScroll:true});
      if(focus)dialog.scrollTop=0;
    }
    function invalidAt(index){
      // The step itself may be hidden. Ignore only policy-hidden/disabled descendants.
      return [...steps[index].section.querySelectorAll('input,select,textarea')].find(control=>{
       if(!control.willValidate)return false;
       for(let e=control;e&&e!==steps[index].section;e=e.parentElement)if(e.hidden)return false;
       if(control.type==='file'&&control.files[0]&&(control.files[0].size>2097152||!['application/pdf','image/jpeg','image/png'].includes(control.files[0].type)))return true;
       return !control.validity.valid;
      });
    }
    function revealInvalid(index,control){
      showStep(index,false);
      status.textContent='Check '+(control.getAttribute('aria-label')||'the highlighted field')+'.';
      if(control.type==='file'&&control.files[0]&&(control.files[0].size>2097152||!['application/pdf','image/jpeg','image/png'].includes(control.files[0].type)))status.textContent+=' Attach a PDF, JPEG or PNG up to 2 MiB.';
      else control.reportValidity();
      control.focus();
    }
    function forward(){
      if(submitting)return;
      const invalid=invalidAt(stepIndex);
      if(invalid){revealInvalid(stepIndex,invalid);return;}
      status.textContent='';showStep(stepIndex+1);
    }
    form.addEventListener('input',()=>{if(status.textContent.startsWith('Check '))status.textContent='';});
    previous.onclick=()=>{if(!submitting){status.textContent='';showStep(stepIndex-1);}};
    next.onclick=forward;showStep(0,false);
    // Requests and registration remain separate views; toggling never rebuilds the form.
    const sectionToggle=n('div','',header);sectionToggle.className='vr-view-toggle';
    const registerTab=n('button',correction?'Correct registration':temporary?'Complete existing supplier':canAdd&&canEdit?'Register / update supplier':canAdd?'Register supplier':'Update supplier',sectionToggle);registerTab.type='button';registerTab.className='secondary';registerTab.setAttribute('aria-pressed','true');
    const requestTab=n('button','Registration requests ('+rows.length+')',sectionToggle);requestTab.hidden=temporary;requestTab.type='button';requestTab.className='secondary';requestTab.setAttribute('aria-pressed','false');
    function showView(registration){
      if(submitting)return;form.hidden=!registration;queue.hidden=registration;
      registerTab.setAttribute('aria-pressed',String(registration));requestTab.setAttribute('aria-pressed',String(!registration));
    }
    registerTab.onclick=()=>showView(true);requestTab.onclick=()=>showView(false);showView(true);
    form.onsubmit=e=>{e.preventDefault();if(submitting)return;if(stepIndex!==steps.length-1){forward();return;}
     for(let i=0;i<steps.length;i++){const invalid=invalidAt(i);if(invalid){revealInvalid(i,invalid);return;}}
     const selectedSupplier=current.get(mode.value)?.id||hits.get(result.value)?.id||correction?.supplier_id||null;
     if(temporary&&(!selectedSupplier||identity(selectedSupplier)!==identity(preselected.id)||correction?.intake_created_supplier)){status.textContent='Only the selected existing supplier can be completed here.';return;}
     const adding=correction?.intake_created_supplier||!selectedSupplier;
     if(!temporary&&(adding?!canAdd:!canEdit)){status.textContent='You do not have permission for this supplier update.';return;}
     submitting=true;previous.disabled=next.disabled=true;registerTab.disabled=requestTab.disabled=true;close.disabled=true;select.disabled=true;
     const x=current.get(mode.value);const initial=correction?!(correction.expected_version>0):!x;void mutate(submit,async()=>{
      let sealedPayload=null;
      try{
        const registration=await registrationDocuments();
        registration.policy={kind:kindSelect.value,entity_type:entityType.value,national_address:nationalAddress.value,bank_address:bankAddress.value,beneficiary_address:beneficiaryAddress.value};
        if(kindSelect.value.startsWith('local_')&&!currency.value.trim())currency.value='SAR';
        if(initial){
          const f=proof.files[0];if(f&&(!['application/pdf','image/jpeg','image/png'].includes(f.type)||f.size>2097152))throw Error('Provide a PDF, JPEG or PNG bank proof up to 2 MiB.');
          const proofData=f?await new Promise((resolve,reject)=>{const reader=new FileReader();reader.onerror=()=>reject(Error('Could not read bank proof.'));reader.onload=()=>resolve(String(reader.result).split(',')[1]);reader.readAsDataURL(f);}):null;
          sealedPayload={bank:bankName.value,holder:holder.value,country:country.value.toUpperCase(),currency:currency.value.toUpperCase(),bic:bic.value||null,intermediary:intermediary.value||null,intermediary_bic:intermediaryBic.value||null,kind:kind.value,number:number.value,account_number:secondary.value||null,proof_name:f?.name||null,proof_mime:f?.type||null,proof_base64:proofData};
        }
        if(correction){
          const args={p_company:c,p_id:correction.id,p_revision:correction.request_revision,p_phone:phone.value||null,p_email:email.value||null,p_currency:currency.value,p_commercial_registration:commercial.value||null,p_tax_registration:tax.value||null,p_legal_registration_country:legal.value.toUpperCase(),p_tax_registration_status:taxStatus.value,p_documents:registration};
          if(initial)await rpc('vendor_request_resubmit_with_bank',{...args,p_bank:sealedPayload});
          else await rpc('vendor_contact_resubmit',args);
          return {registered:true,id:correction.supplier_id,name:correction.vendor_name};
        }
        await rpc('vendor_request_submit_with_bank',{
           p_company:c,p_department:dept.department_id,p_id:crypto.randomUUID(),p_name:name.value,p_phone:phone.value||null,p_email:email.value||null,p_currency:currency.value,p_supplier:x?.id||hits.get(result.value)?.id||null,p_expected_version:x?.version||0,p_bank:sealedPayload,p_commercial_registration:commercial.value||null,p_tax_registration:tax.value||null,p_legal_registration_country:legal.value.toUpperCase(),p_tax_registration_status:taxStatus.value,p_documents:registration
        });
        return {registered:true,id:x?.id||hits.get(result.value)?.id||null,name:name.value};
      }finally{sealedPayload=null;resetSensitive();}
    },submit).finally(()=>{if(generation===seq&&dialog.open){submitting=false;previous.disabled=stepIndex===0;next.disabled=false;registerTab.disabled=requestTab.disabled=close.disabled=false;select.disabled=!!openOptions.requestId||!!preselected;}});};
   }
   if(!rows.length)n('p','No registration requests are awaiting action in this view.',queue).className='vr-empty';
   for(const x of rows){
    const row=n('article','',queue);row.className='vr-request-card';n('h4',x.vendor_name,row);
    n('p',[x.phone,x.email,x.currency,x.commercial_registration?'Commercial Registration: '+x.commercial_registration:null,x.legal_registration_country?'Legal registration country: '+x.legal_registration_country:null,x.tax_registration_status?'Tax status: '+x.tax_registration_status.replaceAll('_',' '):null,x.tax_registration?'Tax Registration / VAT: '+x.tax_registration:null,{review:'Awaiting Procurement review',finance:'Awaiting Finance approval',approved:'Registry approved · See PRAS for payment verification',returned:'Returned'}[x.state],x.note].filter(Boolean).join(' · '),row);
    if(mayManage&&x.state==='returned'&&x.request_revision!=null&&((temporary&&identity(x.supplier_id)===identity(preselected.id)&&!x.intake_created_supplier)||(central&&(x.intake_created_supplier?canAdd:canEdit)))){
      const correctionButton=n('button','Correct and resubmit',row);correctionButton.type='button';
      correctionButton.onclick=()=>void paint(c,x).catch(e=>{status.textContent=e.message;});
    }
    let stage=x.state==='review'&&exists(grants,c,'reviewer','review',x.department_id)?'review':x.state==='finance'&&exists(grants,c,'approver','approve')?'approve':null;
    const mayOpen=stage||(mayManage&&x.state==='returned');
    if(mayOpen){
     const documents={commercial:'Commercial Registration certificate',zakat:'Zakat certificate',address:'National Address',vat:'VAT registration certificate'};
     for(const [kind,title] of Object.entries(documents)){
      if(kind==='vat'&&x.tax_registration_status!=='registered')continue;
      const evidence=n('button','Open '+title,row);evidence.type='button';
      evidence.onclick=async()=>{
       evidence.disabled=true;
       try{
        const doc=await rpc('vendor_open_registration_evidence',{p_company:c,p_id:x.id,p_kind:kind});
        if(doc.reason){status.textContent=title+' not applicable: '+doc.reason;return;}
        if(!['application/pdf','image/jpeg','image/png'].includes(doc?.mime))throw Error('Unsupported evidence format.');
        const bytes=Uint8Array.from(atob(doc.content_base64),ch=>ch.charCodeAt(0));
        const href=URL.createObjectURL(new Blob([bytes],{type:doc.mime}));
        const link=n('a','',row);link.href=href;link.download=String(doc.filename||'supplier-document').replace(/[^A-Za-z0-9._-]/g,'_');link.click();link.remove();
        setTimeout(()=>URL.revokeObjectURL(href),3000);
       }catch(e){status.textContent=e.message;}finally{evidence.disabled=false;}
      };
     }
    }
    if(stage){
     if(x.expected_version===0&&x.registration_policy?.bank_proof_pending===true){
      const message=n('p','Beneficiary bank ownership proof missing. Payment upload will be blocked until the creator completes it.',row);message.style.color='#991b1b';
     }
     if(x.expected_version===0&&x.registration_policy?.bank_proof_pending!==true){
      const evidence=n('button','Open masked bank proof',row);evidence.type='button';
      evidence.onclick=async()=>{
       evidence.disabled=true;
       try{
        const xProof=await rpc('vendor_open_bank_evidence',{p_company:c,p_id:x.id});
        if(!['application/pdf','image/jpeg','image/png'].includes(xProof?.mime))throw Error('Unsupported evidence format.');
        const bytes=Uint8Array.from(atob(xProof.content_base64),ch=>ch.charCodeAt(0));
        const objectUrl=URL.createObjectURL(new Blob([bytes],{type:xProof.mime}));
        const link=n('a','',row);link.href=objectUrl;link.download=String(xProof.filename||'bank-proof').replace(/[^A-Za-z0-9._-]/g,'_');link.click();link.remove();
        setTimeout(()=>URL.revokeObjectURL(objectUrl),3000);
        status.textContent=xProof.last_four?'Bank evidence opened for account ending '+xProof.last_four+'.':'Bank evidence opened.';
       }catch(e){status.textContent=e.message;}finally{evidence.disabled=false;}
      };
     }
     const reason=n('input','',n('label','Decision note ',row));reason.setAttribute('aria-label','Decision note');
     for(const a of [stage,'return']){const b=n('button',{review:'Complete Procurement review',approve:'Finalize Vendor approval',return:'Return request'}[a],row);b.type='button';b.onclick=()=>void mutate(b,()=>rpc('vendor_request_decide',{p_company:c,p_id:x.id,p_action:a,p_note:reason.value||null}));}
    }
   }
  }
  const registry={async open(options={}){
   preserveComparison=options.preserveComparison===true;openOptions=options;
   if(!central&&!options.reviewOnly&&(!options.preselected||options.preselected.can_complete!==true))throw Error('Use Shared Data to register a new supplier.');
   if(!dialog){dialog=n('dialog','',document.body);dialog.className='vendor-registry-dialog';dialog.setAttribute('aria-labelledby','vr-title');root=n('div','',dialog);root.className='vr-root';}
   dialog.showModal();if(options.onClosed)dialog.addEventListener('close',()=>void options.onClosed(),{once:true});root.replaceChildren();const t=n('p','Loading…',root);
   const bailout=n('button','Close',root);bailout.onclick=()=>dialog.close();
   try{
    grants=await rpc(central?'shared_vendor_access':'my_pricing_assignments');
    companies=[...new Map((grants||[]).filter(x=>central||['entry','reviewer','approver'].includes(x.role_code)).map(x=>[identity(x.company_id),{id:identity(x.company_id),name:x.company||identity(x.company_id)}])).values()];
    if(!companies.length)throw Error(central?'No Shared Data supplier permissions.':'No verified Supplier Pricing permissions.');
    const inComparison=preserveComparison&&grants.filter(g=>identity(g.department_id)===identity(options.department)&&g.role_code==='entry');
    const scope=inComparison&&[...new Set(inComparison.map(g=>identity(g.company_id)))];
    const requested=options.company&&companies.find(x=>identity(x.id)===identity(options.company));
    if(options.company&&!requested)throw Error('Company is outside your assigned Supplier Pricing access.');
    if(dialog.open)await paint(requested?.id||(scope?.length===1?scope[0]:companies[0].id),null,options.preselected||null);
   }catch(e){t.textContent=e.message;if(!t.isConnected){root.replaceChildren();n('p',e.message,root);n('button','Close',root).onclick=()=>dialog.close();}}
  }};
  return registry;
 }
};
})();


