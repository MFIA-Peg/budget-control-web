/* Payroll department-review surface. It renders only the selected manager scope. */
(function(root) {
  'use strict';
  function createManagerPanel({container,rpc,onChanged=()=>{}}) {
    const doc=container.ownerDocument;
    const make=(tag,text)=>{const item=doc.createElement(tag);if(text)item.textContent=text;return item;};
    const control=(label,click)=>{const item=make('button',label);item.type='button';item.onclick=click;return item;};
    const picker=make('select');
    const pickerLabel=make('label','Company and department ');
    pickerLabel.append(picker);
    const status=make('p');
    status.setAttribute('role','status');
    const rows=make('ul');
    const heading=make('h2','Department Payroll Review');
    const refresh=control('Refresh Payroll Review',()=>void open());
    const previous=control('Previous',()=>void load(page-1));
    const next=control('Next',()=>void load(page+1));
    previous.hidden=true;
    next.hidden=true;
    container.replaceChildren(heading,pickerLabel,refresh,status,rows,previous,next);
    let scopes=[],page=0,generation=0,busy=false,active=true;
    function message(copy,error=false) {
      status.textContent=copy;
      status.dataset.error=error?'true':'false';
    }
    function advisory(value) {
      if (value?.state==='missing_budget') return 'This department has no approved payroll budget. Review may continue.';
      if (value?.state==='over_budget') {
        const extra=typeof value.shortfall_sar==='string' && /^\d{1,14}(\.\d{1,2})?$/.test(value.shortfall_sar)
          ? ' by SAR '+value.shortfall_sar : '';
        return 'This department is outside its payroll budget'+extra+'. Review may continue.';
      }
      return '';
    }
    async function decide(scope,record,approved,note,buttons) {
      if (busy || !active) return;
      busy=true;
      const req=++generation;
      for (const button of buttons) button.disabled=true;
      picker.disabled=true; refresh.disabled=true; previous.hidden=true; next.hidden=true;
      message('Recording department payroll review…');
      try {
        const result=await rpc('decide_native_payroll_review',{p_id:record.id,p_attempt:record.attempt,
          p_department:scope.department_id,p_version:record.version,p_approved:approved,p_note:note});
        if (req!==generation || !active) return;
        if (result!==(approved?'approved':'returned')) throw new Error('Unexpected review outcome. Refresh and verify.');
        const copy=approved?'Department payroll review approved.':'Payroll returned to its creator.';
        busy=false;
        picker.disabled=false; refresh.disabled=false;
        await load(page,copy);
        onChanged();
      } catch(error) {
        if (req!==generation || !active) return;
        busy=false;
        picker.disabled=false;refresh.disabled=false;
        for (const button of buttons) button.disabled=false;
        message(error.message,true);
      }
    }
    function makeRow(scope,record) {
      const item=make('li');
      const summary=make('p',[record.reference,scope.department_name,record.period,'SAR '+record.amount_sar].join(' · '));
      item.append(summary);
      const warning=advisory(record.budget_advisory);
      if (warning) item.append(make('p',warning));
      const returnLabel=make('label','Return reason ');
      const note=make('textarea');
      note.maxLength=1000;
      returnLabel.append(note);
      const approve=control('Approve Department Payroll',()=>void decide(scope,record,true,null,[approve,sendBack]));
      const sendBack=control('Return Payroll for Correction',()=>{
        const reason=note.value.trim();
        if (!reason) {note.focus(); message('Enter a reason to return the payroll request.',true);return;}
        void decide(scope,record,false,reason,[approve,sendBack]);
      });
      item.append(returnLabel,approve,sendBack);
      return item;
    }
    async function load(target=0,notice='') {
      if(!active || busy) return;
      const scope=scopes[Number(picker.value)];
      const req=++generation;
      rows.replaceChildren(); previous.hidden=true; next.hidden=true;
      if (!scope || !picker.value) {message(notice||'Select a department to review.');return;}
      message('Loading payroll requests for this department…');
      try {
        const result=await rpc('native_payroll_manager_queue',{p_company:scope.company_id,p_department:scope.department_id,p_page:target});
        if(req!==generation || !active) return;
        const list=Array.isArray(result)?result:[];
        if (list.some(record=>record.department_id!==scope.department_id)) throw new Error('Unable to verify this payroll queue’s department.');
        page=target;
        rows.replaceChildren(...list.slice(0,25).map(record=>makeRow(scope,record)));
        previous.hidden=target<=0;
        next.hidden=list.length<=25;
        message(notice || (list.length?'':'No payroll requests pending for this department.'));
      } catch(error) {
        if(req===generation && active) message(error.message,true);
      }
    }
    async function open() {
      if (busy) return;
      active=true;
      const current=picker.value?scopes[Number(picker.value)]:null,req=++generation;
      rows.replaceChildren();previous.hidden=true;next.hidden=true;
      picker.disabled=true;
      message('Checking your payroll review scopes…');
      try {
        const result=await rpc('native_payroll_manager_scopes');
        if(req!==generation || !active) return;
        scopes=Array.isArray(result)?result:[];
        picker.replaceChildren(new Option('Select company and department',''),...scopes.map((scope,i)=>new Option(
          scope.company_name+' · '+scope.department_name,String(i))));
        const selected=scopes.findIndex(s=>s.company_id===current?.company_id&&s.department_id===current?.department_id);
        if (selected>=0 || scopes.length===1) picker.value=String(Math.max(selected,0));
        picker.disabled=!scopes.length;
        if (scopes.length) void load();
        else message('No payroll departments are assigned to you.');
      } catch(error) {if(req===generation && active) message(error.message,true);}
    }
    function reset() {
      active=false;busy=false;++generation;scopes=[];page=0;
      rows.replaceChildren();picker.replaceChildren();picker.disabled=true;refresh.disabled=false;
      previous.hidden=true;next.hidden=true;message('');
    }
    picker.onchange=()=>void load();
    return {open,reset};
  }

  function ownerButton({record,rpc,onDone=()=>{},onError=()=>{}}) {
    if (record?.request_kind!=='payroll' || record.can_submit_payroll!==true ||
        !['draft','returned'].includes(record.request_status)) return null;
    const button=document.createElement('button');
    button.type='button';
    button.textContent='Send Payroll for Department Review';
    button.onclick=async()=>{
      if(button.disabled)return;
      button.disabled=true;
      try {
        const result=await rpc('submit_native_payroll_review',{p_id:record.id,p_version:record.version});
        if(!result?.reference || !['pending_manager','pending_finance'].includes(result.status))
          throw new Error('Payroll review was not confirmed. Refresh and verify.');
        onDone(result);
      } catch(error) {button.disabled=false;onError(error);}
    };
    return button;
  }

  root.PrasNativePayrollReview={createManagerPanel,ownerButton};
})(window);
