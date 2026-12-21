(()=>{'use strict';
const norm=x=>String(x??'').trim().toLowerCase();
const identity=x=>String(x??'');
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
     if(v.request_id){const button=document.createElement('button');button.type='button';button.className='secondary';button.textContent='Review vendor';button.onclick=()=>void registry.open({company:data.company_id,requestId:v.request_id,onClosed:paint,preserveComparison:true});row.append(' ',button);}
     warning.append(row);
    }
    const refresh=document.createElement('button');refresh.type='button';refresh.className='secondary';refresh.textContent='Refresh vendor status';refresh.onclick=paint;warning.append(refresh);
   }catch(e){if(warning.isConnected){warning.hidden=false;warning.textContent='Vendor approval could not be checked. Final approval still requires approved vendors. '+e.message;}}
  };
  await paint();
 },
 boot({rpc,onCatalogChanged,getCompany}){
  const n=(tag,txt='',host)=>{const el=document.createElement(tag);el.textContent=txt;if(host)host.append(el);return el;};
  let dialog,root,grants=[],companies=[],seq=0,preserveComparison=false,openOptions={};
  async function paint(c, correction=null,preselected=null){
   const generation=++seq;
   root.replaceChildren();
   n('h2','Vendor Registry',root);const status=n('p','Loading…',root);
   const select=n('select','',n('label','Company ',root));select.setAttribute('aria-label','Company');
   for(const entry of companies){const o=n('option',entry.name,select);o.value=entry.id;}
   select.value=c;select.disabled=!!openOptions.requestId||!!preselected;select.onchange=()=>void paint(select.value);
   const close=n('button','Close',root);close.type='button';close.onclick=()=>dialog.close();
   n('p','Bank account details are submitted securely. Registration documents and bank certificate are optional at intake; the payment cannot be uploaded to the bank until the creator supplies its ownership certificate.',root);
   const rows=await rpc('vendor_request_queue',{p_company:c,...(openOptions.requestId?{p_request:openOptions.requestId}:{})});
   if(generation!==seq||!dialog.open)return;
   status.textContent='';
   if(openOptions.requestId&&!rows.length)status.textContent='This request is not yet available for your review. Procurement may need to review it first.';
   const dept=grants.find(x=>identity(x.company_id)===identity(c)&&norm(x.department)==='procurement'&&x.role_code==='entry'&&x.permission_code==='add');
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
   if(dept&&(!openOptions.requestId||correction||rows.some(x=>x.state==='returned'&&identity(x.supplier_id)===identity(preselected?.id)))){
    if(!correction&&preselected?.status==='returned')correction=rows.find(x=>x.state==='returned'&&identity(x.supplier_id)===identity(preselected.id))||null;
    const form=n('form','',root),mode=n('select','',n('label','Existing vendor (optional) ',form));
    mode.setAttribute('aria-label','Existing vendor');n('option','New registration',mode).value='';
    const field=(label,type='text')=>{const box=n('input','',n('label',label+' ',form));box.type=type;box.setAttribute('aria-label',label);return box};
    const name=field('Vendor name'),phone=field('Phone','tel'),email=field('Email','email'),currency=field('Currency');
    const kindSelect=n('select','',n('label','Supplier type ',form));kindSelect.setAttribute('aria-label','Supplier type');kindSelect.required=true;
    for(const [v,label] of [['','Select supplier type'],['local_individual','Local individual'],['local_company','Local company'],['international','International supplier']])n('option',label,kindSelect).value=v;
    const entityType=n('select','',n('label','Entity type ',form));entityType.setAttribute('aria-label','Entity type');
    for(const [v,label] of [['','Select type'],['company','Company'],['individual','Individual']])n('option',label,entityType).value=v;
    const nationalAddress=field('National address'),bankAddress=field('Bank address'),beneficiaryAddress=field('Beneficiary address');
    for(const f of [nationalAddress,bankAddress,beneficiaryAddress])f.maxLength=500;
    name.required=true;currency.pattern='[A-Za-z]{3}';currency.maxLength=3;
    const legal=field('Legal registration country code'),commercial=field('Business / Commercial Registration number'),tax=field('Tax Registration / VAT number');
    legal.maxLength=2;legal.pattern='[A-Za-z]{2}';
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
     if(local){legal.value='SA';if(!currency.value)currency.value='SAR';}
     legal.readOnly=local;
     phone.required=email.required=currency.required=entityType.required=bankAddress.required=beneficiaryAddress.required=international;
     entityType.parentElement.hidden=bankAddress.parentElement.hidden=beneficiaryAddress.parentElement.hidden=!international;
     nationalAddress.parentElement.hidden=!local;
     commercial.required=type==='local_company';
     tax.required=false;tax.disabled=false;
     for(const d of Object.values(docs)){d.upload.required=false;if(d.reason){d.reason.parentElement.hidden=true;d.reason.disabled=true;}}
     docs.vat.row.hidden=false;docs.vat.upload.disabled=false;
    }
    taxStatus.onchange=legal.oninput=updateTax;kindSelect.onchange=()=>{updateTax();if(bank)bankRequirements();};updateTax();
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
       name.readOnly=false;name.value='';
       status.textContent=matches.length?matches.length+' matching historical suppliers. Select the matching record.':'No matching historical supplier is available for this company.';
      }catch(e){status.textContent=e.message;}finally{find.disabled=false;}
    };
    result.onchange=()=>{const match=hits.get(result.value);name.value=match?.name||'';name.readOnly=!!match;};
    const catalog=await rpc('vendor_company_catalog',{p_company:c,p_include_incomplete:true});
    if(generation!==seq||!dialog.open)return;
    const current=new Map(catalog.map(x=>[identity(x.id),x]));
    for(const x of catalog)n('option',x.name,mode).value=identity(x.id);
    const bank=n('fieldset','',form);n('legend','Initial bank details and proof',bank);
    const secureField=(title,type='text',needed=true)=>{const e=n('input','',n('label',title+' ',bank));e.type=type;e.required=needed;e.autocomplete='off';e.setAttribute('aria-label',title);return e};
    const bankName=secureField('Bank name'),holder=secureField('Account holder'),country=secureField('Bank country code'),bic=secureField('SWIFT / BIC','text',false),number=secureField('IBAN or account number','password'),secondary=secureField('Account number alongside IBAN','password',false);
    country.value='SA';country.pattern='[A-Za-z]{2}';
    const intermediary=secureField('Intermediary bank name','text',false),intermediaryBic=secureField('Intermediary SWIFT / BIC','text',false);
    const kind=n('select','',n('label','Account ID format ',bank));kind.setAttribute('aria-label','Account ID format');n('option','IBAN',kind).value='iban';n('option','Account number',kind).value='account';
    const proof=secureField('Bank proof (optional at registration)','file',false);proof.accept='application/pdf,image/jpeg,image/png';
    function bankRequirements(){
      const local=kindSelect.value.startsWith('local_');
      if(local){country.value='SA';kind.value='iban';}
      country.readOnly=local;kind.disabled=local;
      bankName.required=!bank.disabled&&kindSelect.value!=='local_individual';
      secondary.required=!bank.disabled&&local;
      bic.required=!bank.disabled&&!local&&kind.value==='account';
      proof.required=false;
    }
    country.oninput=kind.onchange=bankRequirements;bankRequirements();
    function resetSensitive(){number.value='';secondary.value='';proof.value='';}
    dialog.addEventListener('close',resetSensitive,{once:true});
    function setPolicy(x){
      const p=x?.registration_policy||{};kindSelect.value=p.kind||'';
      kindSelect.disabled=!!p.kind;entityType.value=p.entity_type||'';nationalAddress.value=p.national_address||'';bankAddress.value=p.bank_address||'';beneficiaryAddress.value=p.beneficiary_address||'';
    }
    mode.onchange=()=>{const x=current.get(mode.value);setPolicy(x);name.readOnly=!!x;history.hidden=history.disabled=!!x;result.value='';commercial.value=x?.commercial_registration||'';legal.value=x?.legal_registration_country||'';taxStatus.value=x?.tax_registration_status||'';updateTax();tax.value=x?.tax_registration||'';name.value=x?.name||'';phone.value=x?.phone||'';email.value=x?.email||'';currency.value=x?.currency||'';bank.hidden=bank.disabled=!!x;bankRequirements();resetSensitive();};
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
      mode.disabled=history.disabled=history.hidden=true;setPolicy(correction);name.readOnly=true;commercial.value=correction.commercial_registration||'';legal.value=correction.legal_registration_country||'';taxStatus.value=correction.tax_registration_status||'';updateTax();tax.value=correction.tax_registration||'';
      name.value=correction.vendor_name;phone.value=correction.phone||'';email.value=correction.email||'';currency.value=correction.currency||'';
      bank.hidden=bank.disabled=correction.expected_version>0;bankRequirements();
      n('p','Correct this same request. For initial enrollment, provide fresh bank proof. Return reason: '+(correction.note||'—'),form);
    }
    const submit=n('button',correction?'Resubmit to Procurement review':'Send to Procurement review',form);
    form.onsubmit=e=>{e.preventDefault();const x=current.get(mode.value);const initial=correction?!(correction.expected_version>0):!x;void mutate(submit,async()=>{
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
    },submit);};
   }
   for(const x of rows){
    const row=n('article','',root);n('h3',x.vendor_name,row);
    n('p',[x.phone,x.email,x.currency,x.commercial_registration?'Commercial Registration: '+x.commercial_registration:null,x.legal_registration_country?'Legal registration country: '+x.legal_registration_country:null,x.tax_registration_status?'Tax status: '+x.tax_registration_status.replaceAll('_',' '):null,x.tax_registration?'Tax Registration / VAT: '+x.tax_registration:null,{review:'Awaiting Procurement review',finance:'Awaiting Finance approval',approved:'Registry approved · See PRAS for payment verification',returned:'Returned'}[x.state],x.note].filter(Boolean).join(' · '),row);
    if(dept&&x.state==='returned'&&x.request_revision!=null){
      const correctionButton=n('button','Correct and resubmit',row);correctionButton.type='button';
      correctionButton.onclick=()=>void paint(c,x).catch(e=>{status.textContent=e.message;});
    }
    let stage=x.state==='review'&&exists(grants,c,'reviewer','review',x.department_id)?'review':x.state==='finance'&&exists(grants,c,'approver','approve')?'approve':null;
    const mayOpen=stage||(dept&&x.state==='returned');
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
   if(!dialog){dialog=n('dialog','',document.body);root=n('div','',dialog);}
   dialog.showModal();if(options.onClosed)dialog.addEventListener('close',()=>void options.onClosed(),{once:true});root.replaceChildren();const t=n('p','Loading…',root);
   const bailout=n('button','Close',root);bailout.onclick=()=>dialog.close();
   try{
    grants=await rpc('my_pricing_assignments');
    companies=[...new Map((grants||[]).filter(x=>['entry','reviewer','approver'].includes(x.role_code)).map(x=>[identity(x.company_id),{id:identity(x.company_id),name:x.company||identity(x.company_id)}])).values()];
    if(!companies.length)throw Error('No verified Supplier Pricing permissions.');
    const inComparison=preserveComparison&&grants.filter(g=>identity(g.department_id)===identity(options.department)&&g.role_code==='entry');
    const scope=inComparison&&[...new Set(inComparison.map(g=>identity(g.company_id)))];
    const requested=options.company&&companies.find(x=>identity(x.id)===identity(options.company));
    if(options.company&&!requested)throw Error('Company is outside your assigned Supplier Pricing access.');
    if(dialog.open)await paint(requested?.id||(scope?.length===1?scope[0]:companies[0].id),null,options.preselected||null);
   }catch(e){t.textContent=e.message;if(!t.isConnected){root.replaceChildren();n('p',e.message,root);n('button','Close',root).onclick=()=>dialog.close();}}
  }};
  const addSupplier=document.getElementById('add-supplier');
  if(addSupplier&&onCatalogChanged){
   const shortcut=n('button','Supplier not listed? Request registration');shortcut.type='button';shortcut.className='secondary';
   addSupplier.after(shortcut);
   shortcut.onclick=()=>void registry.open({preserveComparison:true,company:getCompany?.(),department:document.getElementById('department-id')?.value});
  }
  return registry;
 }
};
})();


