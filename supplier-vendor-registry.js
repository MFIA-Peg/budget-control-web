(()=>{'use strict';
const norm=x=>String(x??'').trim().toLowerCase();
const identity=x=>String(x??'');
const exists=(rows,c,r,p,d=null)=>rows.some(x=>identity(x.company_id)===identity(c)&&x.role_code===r&&x.permission_code===p&&(d===null||identity(x.department_id)===identity(d)));
window.SupplierVendorRegistry={
 boot({rpc,onCatalogChanged}){
  const n=(tag,txt='',host)=>{const el=document.createElement(tag);el.textContent=txt;if(host)host.append(el);return el;};
  let dialog,root,grants=[],companies=[],seq=0,preserveComparison=false;
  async function paint(c, correction=null){
   const generation=++seq;
   root.replaceChildren();
   n('h2','Vendor Registry',root);const status=n('p','Loading…',root);
   const select=n('select','',n('label','Company ',root));select.setAttribute('aria-label','Company');
   for(const entry of companies){const o=n('option',entry.name,select);o.value=entry.id;}
   select.value=c;select.onchange=()=>void paint(select.value);
   const close=n('button','Close',root);close.type='button';close.onclick=()=>dialog.close();
   n('p','Initial bank details and proof are submitted securely with the request. Do not use the vendor for payment until final approval and PRAS verification.',root);
   const rows=await rpc('vendor_request_queue',{p_company:c});
   if(generation!==seq||!dialog.open)return;
   status.textContent='';
   const dept=grants.find(x=>identity(x.company_id)===identity(c)&&norm(x.department)==='procurement'&&x.role_code==='entry'&&x.permission_code==='add');
   const mutate=async(button,operation)=>{
    button.disabled=true;
    try{await operation();try{if(!preserveComparison)await onCatalogChanged?.();}catch{}if(dialog.open)await paint(c);}
    catch(e){status.textContent=e.message;button.disabled=false;}
   };
   if(dept){
    const form=n('form','',root),mode=n('select','',n('label','Existing vendor (optional) ',form));
    mode.setAttribute('aria-label','Existing vendor');n('option','New registration',mode).value='';
    const field=(label,type='text')=>{const box=n('input','',n('label',label+' ',form));box.type=type;box.setAttribute('aria-label',label);return box};
    const name=field('Vendor name'),phone=field('Phone','tel'),email=field('Email','email'),currency=field('Currency');
    name.required=currency.required=true;currency.pattern='[A-Za-z]{3}';currency.maxLength=3;
    const legal=field('Legal registration country code'),commercial=field('Business / Commercial Registration number'),tax=field('Tax Registration / VAT number');
    legal.maxLength=2;legal.pattern='[A-Za-z]{2}';
    commercial.maxLength=tax.maxLength=40;
    phone.required=email.required=legal.required=commercial.required=true;
    const evidenceTitles={commercial:'Commercial Registration certificate',zakat:'Zakat certificate',address:'National Address',vat:'VAT registration certificate'};
    const taxStatus=n('select','',n('label','Tax registration status ',form));taxStatus.setAttribute('aria-label','Tax registration status');taxStatus.required=true;
    for(const [value,title] of [['','Choose tax status'],['registered','Registered'],['not_registered','Not registered'],['not_applicable','Not applicable']])n('option',title,taxStatus).value=value;
    const evidence=n('fieldset','',form);n('legend','Supplier registration documents',evidence);
    n('p','Upload PDF, JPEG or PNG, up to 2 MiB each. Foreign suppliers can attach an equivalent or explain why Zakat or National Address does not apply.',evidence);
    const docs={};
    for(const [kind,title] of Object.entries(evidenceTitles)){
     const row=n('div','',evidence);
     const upload=n('input','',n('label',title+' ',row));upload.type='file';upload.accept='application/pdf,image/jpeg,image/png';upload.setAttribute('aria-label',title);
     const reason=(kind==='zakat'||kind==='address')?n('input','',n('label',title+' not applicable reason ',row)):null;
     if(reason){reason.maxLength=500;reason.setAttribute('aria-label',title+' not applicable reason');reason.oninput=()=>updateTax();}
     docs[kind]={upload,reason,row};
    }
    function updateTax(){
     const registered=taxStatus.value==='registered';tax.disabled=!(tax.required=registered);if(tax.disabled)tax.value='';
     docs.vat.row.hidden=docs.vat.upload.disabled=!registered;docs.vat.upload.required=registered;
     const foreign=legal.value.trim().length===2&&legal.value.trim().toUpperCase()!=='SA';
     for(const k of ['zakat','address']){
      const d=docs[k];d.reason.disabled=d.reason.parentElement.hidden=!foreign;
      d.upload.required=!(foreign&&d.reason.value.trim());
     }
     docs.commercial.upload.required=true;
    }
    taxStatus.onchange=legal.oninput=updateTax;updateTax();
    async function registrationDocuments(){
     const data={};
     for(const [k,d] of Object.entries(docs)){
      if(d.upload.disabled)continue;
      const reason=!d.reason?.disabled?d.reason?.value.trim():null;
      const file=d.upload.files[0];
      if(reason&&file)throw Error('Choose a document or give a reason, not both: '+evidenceTitles[k]+'.');
      if(reason){data[k]={reason};continue;}
      if(!file||file.size>2097152||!['application/pdf','image/jpeg','image/png'].includes(file.type))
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
    const bankName=secureField('Bank name'),holder=secureField('Account holder'),country=secureField('Bank country code'),bic=secureField('SWIFT / BIC','text',false),number=secureField('IBAN or account number','password'),secondary=secureField('Secondary account number','password',false);
    country.value='SA';country.pattern='[A-Za-z]{2}';
    const intermediary=secureField('Intermediary bank name','text',false),intermediaryBic=secureField('Intermediary SWIFT / BIC','text',false);
    const kind=n('select','',n('label','Account ID format ',bank));kind.setAttribute('aria-label','Account ID format');n('option','IBAN',kind).value='iban';n('option','Account number',kind).value='account';
    const proof=secureField('Bank proof','file');proof.accept='application/pdf,image/jpeg,image/png';
    function resetSensitive(){number.value='';secondary.value='';proof.value='';}
    dialog.addEventListener('close',resetSensitive,{once:true});
    mode.onchange=()=>{const x=current.get(mode.value);name.readOnly=!!x;history.hidden=history.disabled=!!x;result.value='';commercial.value=x?.commercial_registration||'';legal.value=x?.legal_registration_country||'';taxStatus.value=x?.tax_registration_status||'';updateTax();tax.value=x?.tax_registration||'';name.value=x?.name||'';phone.value=x?.phone||'';email.value=x?.email||'';currency.value=x?.currency||'';bank.hidden=bank.disabled=!!x;resetSensitive();};
    if(correction){
      mode.disabled=history.disabled=history.hidden=true;name.readOnly=true;commercial.value=correction.commercial_registration||'';legal.value=correction.legal_registration_country||'';taxStatus.value=correction.tax_registration_status||'';updateTax();tax.value=correction.tax_registration||'';
      name.value=correction.vendor_name;phone.value=correction.phone||'';email.value=correction.email||'';currency.value=correction.currency||'';
      bank.hidden=bank.disabled=correction.expected_version>0;
      n('p','Correct this same request. For initial enrollment, provide fresh bank proof. Return reason: '+(correction.note||'—'),form);
    }
    const submit=n('button',correction?'Resubmit to Procurement review':'Send to Procurement review',form);
    form.onsubmit=e=>{e.preventDefault();const x=current.get(mode.value);const initial=correction?!(correction.expected_version>0):!x;void mutate(submit,async()=>{
      let sealedPayload=null;
      try{
        const registration=await registrationDocuments();
        if(initial){
          const f=proof.files[0];if(!f||!['application/pdf','image/jpeg','image/png'].includes(f.type)||f.size>4000000)throw Error('Provide a PDF, JPEG or PNG bank proof up to 4 MB.');
          const proofData=await new Promise((resolve,reject)=>{const reader=new FileReader();reader.onerror=()=>reject(Error('Could not read bank proof.'));reader.onload=()=>resolve(String(reader.result).split(',')[1]);reader.readAsDataURL(f);});
          sealedPayload={bank:bankName.value,holder:holder.value,country:country.value.toUpperCase(),currency:currency.value.toUpperCase(),bic:bic.value||null,intermediary:intermediary.value||null,intermediary_bic:intermediaryBic.value||null,kind:kind.value,number:number.value,account_number:secondary.value||null,proof_name:f.name,proof_mime:f.type,proof_base64:proofData};
        }
        if(correction){
          const args={p_company:c,p_id:correction.id,p_revision:correction.request_revision,p_phone:phone.value||null,p_email:email.value||null,p_currency:currency.value,p_commercial_registration:commercial.value||null,p_tax_registration:tax.value||null,p_legal_registration_country:legal.value.toUpperCase(),p_tax_registration_status:taxStatus.value,p_documents:registration};
          if(initial)await rpc('vendor_request_resubmit_with_bank',{...args,p_bank:sealedPayload});
          else await rpc('vendor_contact_resubmit',args);
          return;
        }
        await rpc('vendor_request_submit_with_bank',{
           p_company:c,p_department:dept.department_id,p_id:crypto.randomUUID(),p_name:name.value,p_phone:phone.value||null,p_email:email.value||null,p_currency:currency.value,p_supplier:x?.id||hits.get(result.value)?.id||null,p_expected_version:x?.version||0,p_bank:sealedPayload,p_commercial_registration:commercial.value||null,p_tax_registration:tax.value||null,p_legal_registration_country:legal.value.toUpperCase(),p_tax_registration_status:taxStatus.value,p_documents:registration
        });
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
     if(x.expected_version===0){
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
   preserveComparison=options.preserveComparison===true;
   if(!dialog){dialog=n('dialog','',document.body);root=n('div','',dialog);}
   dialog.showModal();root.replaceChildren();const t=n('p','Loading…',root);
   const bailout=n('button','Close',root);bailout.onclick=()=>dialog.close();
   try{
    grants=await rpc('my_pricing_assignments');
    companies=[...new Map((grants||[]).filter(x=>['entry','reviewer','approver'].includes(x.role_code)).map(x=>[identity(x.company_id),{id:identity(x.company_id),name:x.company||identity(x.company_id)}])).values()];
    if(!companies.length)throw Error('No verified Supplier Pricing permissions.');
    const inComparison=preserveComparison&&grants.filter(g=>identity(g.department_id)===identity(options.department)&&g.role_code==='entry');
    const scope=inComparison&&[...new Set(inComparison.map(g=>identity(g.company_id)))];
    if(dialog.open)await paint(scope?.length===1?scope[0]:companies[0].id);
   }catch(e){t.textContent=e.message;if(!t.isConnected){root.replaceChildren();n('p',e.message,root);n('button','Close',root).onclick=()=>dialog.close();}}
  }};
  const addSupplier=document.getElementById('add-supplier');
  if(addSupplier&&onCatalogChanged){
   const shortcut=n('button','Supplier not listed? Request registration');shortcut.type='button';shortcut.className='secondary';
   addSupplier.after(shortcut);
   shortcut.onclick=()=>void registry.open({preserveComparison:true,department:document.getElementById('department-id')?.value});
  }
  return registry;
 }
};
})();


