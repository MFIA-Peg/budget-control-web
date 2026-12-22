window.installPrasNativePayrollProcessing = ({rpc,overview,readProof}) => {
  const panel=document.getElementById('pras-native-payroll-processing');
  if (!panel || !overview) return;
  const output=panel.querySelector('ul');
  const status=panel.querySelector('[role=status]');
  const reload=panel.querySelector('button');
  const nav=document.createElement('div');nav.className='pras-actions';
  const previous=document.createElement('button'),nextPage=document.createElement('button');
  previous.type=nextPage.type='button';previous.hidden=nextPage.hidden=true;nav.append(previous,nextPage);output.after(nav);
  const dialog=document.getElementById('pras-native-payroll-action');
  const form=dialog.querySelector('form');
  const fields=form.querySelector('[data-payroll-fields]');
  const confirm=form.querySelector('button[type=submit]');
  const cancel=form.querySelector('button[type=button]');
  const dialogStatus=form.querySelector('[role=status]');
  const stages={'initial/queue':'fund','initial/authorization':'verify','handoff/incoming':'handoff',
    'handoff/sent':'proof','accounting/records':'post'};
  const names={
    fund:['Approve payroll funding','اعتماد تمويل الرواتب'],
    return:['Return payroll to requester','إرجاع مسير الرواتب إلى المنشئ'],
    handoff:['Record payroll batch sent to the bank','تسجيل رفع مسير الرواتب إلى البنك'],
    verify:['Verify the payroll batch at the bank','مطابقة مسير الرواتب على البنك'],
    proof:['Record paid payroll and attach bank proof','تسجيل صرف الرواتب وإرفاق إثبات البنك'],
    post:['Record external accounting posting','تسجيل القيد المحاسبي الخارجي']
  };
  let current,action,run=0,saving=false,page=0;
  const arabic=()=>String(document.documentElement.lang||'').startsWith('ar');
  const pick=(en,ar)=>arabic()?ar:en;
  function input(name,en,ar,type='text',options) {
    const label=document.createElement('label'); label.textContent=pick(en,ar);
    const node=document.createElement(options?'select':'input'); node.name=name; node.required=true;
    if (options) node.replaceChildren(new Option(pick('Choose…','اختر…'),''),...options.map(item=>new Option(item.label??item.name,item.id)));
    else {
      node.type=type;
      if (type==='text') node.maxLength=120;
      if (type==='file') node.accept='application/pdf,image/png,image/jpeg';
    }
    label.append(node); fields.append(label); return node;
  }
  function open(record,override) {
    if (!current) return;
    action={...current,stage:override??current.stage,record};
    const stage=action.stage;
    fields.replaceChildren();
    dialogStatus.textContent='';
    dialog.querySelector('h3').textContent=pick(...names[stage]);
    dialog.querySelector('[data-payroll-reference]').textContent=record.reference+' · SAR '+record.total_sar;
    const date=()=>new Intl.DateTimeFormat('sv-SE',{timeZone:'Asia/Riyadh',year:'numeric',month:'2-digit',day:'2-digit'}).format(new Date());
    if (stage==='fund') {
      input('account','Approved payroll funding account','حساب التمويل البنكي المعتمد','',record.funding_accounts||[]);
      input('officer','Assigned bank officer','مسؤول البنوك المكلّف','',record.bank_officers||[]);
      const when=input('date','Scheduled payment date','موعد الصرف','date'); when.value=date(); when.min=date();
    } else if (stage==='return') {
      input('note','Return reason','سبب الإرجاع').maxLength=1000;
    } else if (stage==='handoff' || stage==='verify') {
      input('reference','Bank payroll batch reference','مرجع مسير الرواتب في البنك');
      if (stage==='verify') input('total','Amount shown at the bank in SAR','إجمالي المسير الظاهر في البنك بالريال').inputMode='decimal';
    } else if (stage==='proof') {
      if (record.require_external_executive) input('reference','Final executive approval reference on the bank','مرجع الاعتماد التنفيذي النهائي في البنك');
      const when=input('date','Actual paid date','تاريخ الصرف الفعلي','date'); when.value=date(); when.max=date();
      input('total','Total paid in SAR','إجمالي المدفوع بالريال').inputMode='decimal';
      input('file','Aggregate bank proof only (no individual salary details)','إثبات البنك الإجمالي فقط (بدون تفاصيل رواتب الأفراد)','file');
    } else if (stage==='post') {
      input('reference','External accounting reference','مرجع القيد الخارجي');
    }
    confirm.textContent=pick('Confirm','تأكيد'); cancel.textContent=pick('Close','إغلاق');
    dialog.showModal();
  }
  async function showReceipt(record) {
    try {
      const result=await rpc('native_payroll_receipt',{p_id:record.id});
      const bytes=Uint8Array.from(atob(result.content),s=>s.charCodeAt(0));
      const url=URL.createObjectURL(new Blob([bytes],{type:result.mime}));
      window.open(url,'_blank','noopener,noreferrer');
      setTimeout(()=>URL.revokeObjectURL(url),60000);
    } catch(error) { status.textContent=error.message; }
  }
  async function refresh(target=0) {
    const token=++run;
    output.replaceChildren(); status.textContent='';previous.hidden=nextPage.hidden=true;
    panel.hidden=!current;
    if (!current) return;
    status.textContent=pick('Loading consolidated payroll runs…','جارٍ تحميل مسيرات الرواتب…');
    try {
      const rows=await rpc('native_payroll_processing_queue',{p_company:current.company,p_stage:current.stage,p_page:target});
      if (token!==run) return;
      if(!Array.isArray(rows)||rows.length>26)throw Error('Invalid payroll queue page.');
      page=target;previous.hidden=page===0;nextPage.hidden=rows.length<=25;
      previous.textContent=pick('Previous','السابق');nextPage.textContent=pick('Next','التالي');
      status.textContent=rows.length?pick('Page ','صفحة ')+(page+1):pick('No consolidated payroll runs for this stage.','لا توجد مسيرات في هذه المرحلة.');
      for (const record of rows.slice(0,25)) {
        const row=document.createElement('li');
        const summary=document.createElement('p');
        summary.textContent=[record.reference,record.period,'SAR '+record.total_sar].filter(Boolean).join(' · ');
        row.append(summary);
        for(const dept of record.department_totals||[]) {
          const detail=document.createElement('div'); detail.textContent=dept.department+' · SAR '+dept.amount_sar;
          const warning=window.PrasBudgetAdvisory?.element(dept.advisory);
          if (warning) detail.append(warning);
          row.append(detail);
        }
        if (current.stage==='post') {
          const receipt=document.createElement('button'); receipt.type='button';
          receipt.textContent=pick('Open bank proof','فتح إثبات البنك'); receipt.onclick=()=>void showReceipt(record);
          row.append(receipt);
        }
        const button=document.createElement('button'); button.type='button';
        button.textContent=pick(...names[current.stage]);button.onclick=()=>open(record); row.append(button);
        if (current.stage==='fund') {
          const returnButton=document.createElement('button');returnButton.type='button';
          returnButton.textContent=pick(...names.return);returnButton.onclick=()=>open(record,'return');row.append(returnButton);
        }
        output.append(row);
      }
    } catch(error) {
      if (token===run){status.textContent=error.message;previous.hidden=page===0;}
    }
  }
  form.addEventListener('submit',async e=>{
    e.preventDefault();
    if (!action || saving) return;
    const snapshot=action; const {stage,record}=snapshot;
    saving=true; confirm.disabled=true; cancel.disabled=true;dialogStatus.textContent='';
    const value=name=>String(form.elements[name]?.value||'').trim();
    try {
      if (stage==='fund') {
        await rpc('fund_native_payroll',{p_id:record.id,p_attempt:record.attempt,p_account:value('account'),
          p_officer:value('officer'),p_date:value('date')});
      } else if (stage==='return') {
        await rpc('return_native_payroll_finance',{p_id:record.id,p_attempt:record.attempt,p_note:value('note')});
      } else {
        const payload={p_id:record.id,p_version:record.version,p_action:stage,p_reference:value('reference')||null};
        if (stage==='proof') {
          const file=form.elements.file.files[0];
          if (!file) throw Error(pick('Attach the aggregate proof.','أرفق إثبات الصرف الإجمالي.'));
          const proof=await readProof(file);
          Object.assign(payload,{p_receipt_name:file.name,p_receipt_mime:proof.p_proof_mime,p_receipt_base64:proof.p_proof_base64,
            p_paid_on:value('date'),p_confirmed_bank_amount:value('total')});
        }
        if (stage==='verify') payload.p_confirmed_bank_amount=value('total');
        await rpc('advance_native_payroll',payload);
      }
      if (action===snapshot) {dialog.close();await refresh();}
    } catch(error) {
      if (action===snapshot) dialogStatus.textContent=error.message;
    } finally {saving=false;confirm.disabled=false;cancel.disabled=false;}
  });
  cancel.addEventListener('click',()=>dialog.close());
  dialog.addEventListener('cancel',event=>{if(saving) event.preventDefault();});
  dialog.addEventListener('close',()=>{action=null;});
  window.addEventListener('pras-operating-scope',event=>{
    const stage=stages[event.detail.scope];
    const permission={fund:'finance/approve',verify:'finance/approve',handoff:'bank/upload',proof:'bank/proof',post:'accounting/post'}[stage];
    const permitted=!event.detail.nativeOnly || event.detail.permissions?.includes(permission);
    const next=stage&&event.detail.company&&permitted?{stage,company:event.detail.company}:null;
    if (next?.stage===current?.stage && next?.company===current?.company) return;
    current=next;
    if (dialog.open && !saving) dialog.close(); void refresh();
  });
  reload.addEventListener('click',()=>void refresh());
  previous.onclick=()=>{if(page>0)void refresh(page-1);};
  nextPage.onclick=()=>void refresh(page+1);
  return {reset(){current=null;action=null;++run;panel.hidden=true;output.replaceChildren();if(dialog.open) dialog.close();}};
};
