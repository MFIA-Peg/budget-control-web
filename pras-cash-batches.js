window.createPrasCashBatches = ({rpc,feedback,fillSelect,documents,readProof,loadWorkspace,editCash,registerCashBeneficiary}) => {
  const get = id => document.getElementById(id);
  const createDialog = get('draft-dialog');
  const createForm = get('pras-cash-create-form');
  const reviewDialog = get('pras-workflow-review-dialog');
  const reviewForm = get('pras-workflow-review-form');
  const lines = get('pras-cash-movements');
  const stages = {
    draft: 'Draft',
    manager: 'Manager Approval',
    treasury: 'Treasury Review',
    accounting_audit: 'Accounting Audit',
    finance: 'Finance Approval',
    accounting_posting: 'Ready for External Posting',
    posted: 'Posted',
    returned: 'Returned to Creator'
  };
  const queues = {
    manager: {action:'manager_payment_queue',page:0,run:0},
    cash: {page:0,run:0}
  };
  const generation = get('pras-cash-generation');
  const filing = window.createPrasNativeFiling({form:createForm,rpc,fillSelect,
    feedback:(_target,text,error)=>feedback('#pras-cash-create-status',text,error)});
  const cashSave = createForm.querySelector('[value=draft]');
  const cashSend = createForm.querySelector('[value=send]');
  const formSelection = createForm.elements;
  let savingCash = false;
  let review;
  let batchId;
  let batchVersion;
  let paidCorrection = false;
  let preparing = 0;
  const savedLines = new WeakMap();
  let nextBeneficiaryList = 0;
  let revision = 0;

  function button(label, action) {
    const node = document.createElement('button');
    node.type = 'button';
    node.textContent = label;
    node.onclick = action;
    return node;
  }

  function enableCashSave() {
    const allowed=filing.updateSave() && !savingCash;
    cashSave.disabled=cashSend.disabled=!allowed;
    return allowed;
  }

  function showCashAdvisory(container,items=[]) {
    for (const item of (items??[])) {
      const advisory=window.PrasBudgetAdvisory?.element(item);
      if (!advisory) continue;
      const month=document.createElement('p');
      month.textContent=item.period.slice(0,7);
      container.append(month,advisory);
    }
  }

  function addMovement(saved,record) {
    if (lines.childElementCount >= 30) return;
    const movement = document.createElement('fieldset');
    movement.innerHTML = [
      '<legend>Cash Movement</legend>',
      '<label>Movement Date <input name="movement_on" type="date" required></label>',
      '<label>Beneficiary <input name="beneficiary" maxlength="180" required></label>',
      '<label>Purpose <textarea name="purpose" maxlength="1000" required></textarea></label>',
      '<label>Amount (SAR) <input name="amount_sar" inputmode="decimal" pattern="[0-9]{1,12}(\\.[0-9]{1,2})?" required></label>',
      '<label>Supporting Documents <input name="documents" type="file" accept=".pdf,.png,.jpeg,.jpg" multiple></label>'
    ].join('');
    const beneficiary = movement.querySelector('[name=beneficiary]');
    const matches = document.createElement('datalist');
    matches.id = 'cash-beneficiary-matches-'+ ++nextBeneficiaryList;
    beneficiary.setAttribute('list',matches.id);
    movement.append(matches);
    const company = () => formSelection.company.value;
    let search = 0;
    let timer;
    beneficiary.oninput = () => {
      clearTimeout(timer);
      const id = ++search;
      const query = beneficiary.value.trim();
      const companyId = company();
      matches.replaceChildren();
      if (!companyId || query.length<2) return;
      timer = setTimeout(async () => {
        try {
          const records = await rpc('beneficiaries',{p_company_id:companyId,p_query:query,p_page:0,p_for_draft:true});
          if (id===search && movement.isConnected && companyId===company()) {
            matches.replaceChildren(...records.map(record=>new Option(record.name,record.name)));
          }
        } catch (error) {
          if (id===search && movement.isConnected) feedback('#pras-cash-create-status',error.message,true);
        }
      },250);
    };
    if (!paidCorrection && typeof registerCashBeneficiary==='function') movement.append(button('+ Add Beneficiary',()=>{
      if (company()) registerCashBeneficiary(company(),beneficiary);
      else feedback('#pras-cash-create-status','Select a company first.',true);
    }));
    if (paidCorrection) {
      for (const field of movement.querySelectorAll('[name]:not([type=file])')) field.readOnly = true;
    }
    if (saved) {
      for (const field of movement.querySelectorAll('[name]:not([type=file])')) field.value = saved[field.name];
      if (saved.documents.length) {
        const attachments = document.createElement('p');
        attachments.textContent = 'Attached: ' + saved.documents.map(file=>file.filename).join(', ');
        movement.append(attachments);
      }
      savedLines.set(movement,{saved,record});
    }
    if (!paidCorrection) movement.append(button('Remove Movement',() => {
      if (lines.childElementCount > 1) movement.remove();
    }));
    lines.append(movement);
  }

  async function prepareCash(record) {
    const id = ++preparing;
    createForm.reset();
    batchId = record?.id ?? crypto.randomUUID();
    batchVersion = record?.version ?? null;
    lines.replaceChildren();
    const custody=get('pras-cash-linked-custody');
    custody?.replaceChildren();
    const submit = [...createForm.querySelectorAll('[type=submit]')];
    submit.forEach(button=>{button.disabled=true;});
    feedback('#pras-cash-create-status','Loading payment details…');
    try {
      if (record && !record.native) throw new Error('Previous cash records cannot be changed in the native cash form.');
      const [origins,detail] = await Promise.all([
        rpc('native_filing_origins'),record ? rpc('native_cash_detail',{p_id:record.id}) : null
      ]);
      if (id !== preparing || !createDialog.open || createForm.hidden) return;
      paidCorrection = !!detail?.paid_out;
      get('pras-cash-add-movement').hidden = paidCorrection;
      formSelection.title.readOnly = paidCorrection;
      cashSend.textContent = paidCorrection ? 'Send Documents to Accounting' : 'Send to Manager';
      await filing.open(origins,detail ? {...detail,charged_department_id:detail.department_id} : null);
      if (id !== preparing || !createDialog.open || createForm.hidden) return;
      if (paidCorrection) {formSelection.department.disabled=true;formSelection.project.disabled=true;}
      formSelection.title.value = detail?.title ?? '';
      if(custody && detail){
        if(['draft','returned'].includes(detail.status))custody.append(button('Attach Petty Cash Transfer',()=>{
          createDialog.close();
          window.dispatchEvent(new CustomEvent('pras-open-cash-funding-batch',{detail:{id:record.id}}));
        }));
        for(const movement of detail.custody_transfers??[]){
          const chip=document.createElement('span');chip.textContent=[movement.reference,movement.source,movement.destination,'SAR '+movement.amount_sar,movement.status].join(' · ');custody.append(chip);
        }
      }
      if (detail) detail.lines.forEach(line=>addMovement(line,record));
      else addMovement();
      if (!origins.length) feedback('#pras-cash-create-status','No originating department is assigned for cash filing.',true);
      else if (paidCorrection) feedback('#pras-cash-create-status','Cash was paid. Correct the documents and send them back to Accounting.');
      enableCashSave();
      return true;
    } catch (error) {
      if (id === preparing && createDialog.open) feedback('#pras-cash-create-status',error.message,true);
    }
  }

  createForm.onsubmit = async event => {
    event.preventDefault();
    const token = revision;
    if (savingCash || !enableCashSave()) return;
    const {title} = formSelection;
    const submit = event.submitter;
    const buttons = [...createForm.querySelectorAll('[type=submit]')];
    savingCash=true;
    buttons.forEach(button=>{button.disabled=true;});
    const send = submit.value==='send';
    try {
      const target=filing.payload();
      const titleValue=title.value;
      cashSave.disabled=cashSend.disabled=true;
      const nodes = [...lines.children];
      const inputs = [...lines.children].map(line => Object.fromEntries(
        [...line.querySelectorAll('[name]')].map(field => [field.name,field.type === 'file' ? [...field.files] : field.value])));
      const size = inputs.flatMap(line => line.documents).reduce((sum,file) => sum + file.size,0);
      if (size > 6000000 || inputs.some((line,index) => line.documents.length > 3 || (send && !line.documents.length && !savedLines.get(nodes[index])?.saved.documents.length))) {
        throw new Error('Attach 1 to 3 documents per movement, up to 6 MB for the batch.');
      }
      const movements = [];
      for (const [index,{documents:files,...movement}] of inputs.entries()) {
        const attachments = [];
        for (const file of files) {
          const proof = await readProof(file);
          attachments.push({name:proof.p_proof_name,mime:proof.p_proof_mime,base64:proof.p_proof_base64});
        }
        const previous=savedLines.get(nodes[index]);
        if (!files.length && previous) {
          const {saved,record} = previous;
          for (const attachment of saved.documents) {
            const proof = await rpc('native_cash_document',{p_id:record.id,p_line:saved.line,p_document:attachment.number});
            attachments.push({name:proof.filename,mime:proof.mime,base64:proof.base64});
          }
        }
        movements.push({...movement,documents:attachments});
      }
      if (token !== revision || !createDialog.open) return;
      await rpc('save_native_cash',{p_id:batchId,...target,
        p_title:titleValue,p_lines:movements,p_version:batchVersion,p_send:send});
      if (token !== revision) return;
      createDialog.close();
      generation.value='native';
      await loadQueue('cash',0,send ? (paidCorrection ? 'Documents sent to Accounting.' : 'Sent to the assigned manager.') : 'Cash payment saved.');
    } catch (error) {
      if (token === revision && createDialog.open) feedback('#pras-cash-create-status',error.message,true);
    } finally {
      savingCash=false;
      if (token === revision && createDialog.open) enableCashSave();
    }
  };

  async function downloadDocument(record,line,attachment) {
    const token = revision;
    try {
      const file = await rpc(record.native?'native_cash_document':'cash_batch_document',{p_id:record.id,p_line:line.line,p_document:attachment.number});
      if (token !== revision || review?.record !== record) return;
      const bytes = Uint8Array.from(atob(file.base64),char => char.charCodeAt(0));
      const url = URL.createObjectURL(new Blob([bytes],{type:file.mime}));
      const link = document.createElement('a');
      link.href = url;
      link.download = file.filename;
      link.click();
      setTimeout(() => URL.revokeObjectURL(url),1000);
    } catch (error) {
      if (token === revision && review?.record === record) feedback('#pras-workflow-review-status',error.message,true);
    }
  }

  async function openReview(kind,record) {
    review = {kind,record};
    const current = review;
    reviewForm.reset();
    const readOnly = kind === 'cash' && (record.role === 'creator' || record.status === 'posted' || queues.cash.scope === 'history');
    get('pras-workflow-decision').hidden = readOnly;
    const confirm = get('pras-workflow-confirm');
    confirm.hidden = readOnly;
    confirm.textContent = kind==='cash' && record.status==='treasury' ? 'Confirm Cash Decision' : 'Confirm';
    reviewForm.elements.decision.options[0].textContent = kind==='cash' && record.status==='treasury'
      ? 'Cash paid. Send to Accounting' : 'Approve and Send';
    confirm.disabled = kind === 'cash';
    get('pras-workflow-review-title').textContent = record.title ?? record.reference;
    get('pras-workflow-note-title').textContent = kind === 'cash' && record.status === 'accounting_posting'
      ? 'Posting Reference or Return Reason' : 'Notes';
    const detail = get('pras-workflow-detail');
    detail.replaceChildren();
    feedback('#pras-workflow-review-status','');
    reviewDialog.showModal();
    if (kind === 'manager') {
      detail.append([record.company,record.requester,record.department,record.project_name,record.beneficiary,record.currency+' '+record.amount,
        record.due_date,record.purpose].filter(Boolean).join(' · '),' ',documents.button(record.id,record.reference));
      if (record.native_request && queues.manager.scope==='department') {
        const advisory=window.PrasBudgetAdvisory?.element(record.budget_advisory);
        if (advisory) detail.append(advisory);
      }
      return;
    }
    try {
      const data = await rpc(record.native?'native_cash_detail':'cash_batch_detail',{p_id:record.id});
      if (review !== current || !reviewDialog.open) return;
      const list = document.createElement('ol');
      for (const line of data.lines) {
        const entry = document.createElement('li');
        entry.textContent = [line.movement_on,line.beneficiary,'SAR '+line.amount_sar,line.purpose].join(' · ')+' ';
        for (const attachment of line.documents) if (record.role || record.can_open_documents) entry.append(button(attachment.filename,() => downloadDocument(record,line,attachment)));
        list.append(entry);
      }
      showCashAdvisory(detail,record.budget_advisory);
      detail.append(list);
      if(data.custody_transfers?.length){
        const h=document.createElement('h3');h.textContent='Custody Transfers (not expenses)';detail.append(h);
        const linked=document.createElement('ol');
        for(const t of data.custody_transfers){
          const line=document.createElement('li');line.textContent=[t.reference,t.source,t.destination,'SAR '+t.amount_sar,t.status].join(' · ')+' ';
          if(t.has_proof)line.append(button('Open Signed Receipt',async()=>{
            const viewer=window.open('about:blank','_blank');
            if(!viewer){feedback('#pras-workflow-review-status','Allow popups to open the receipt.',true);return;}
            try{
              viewer.opener=null;
              const f=await rpc('native_cash_funding_proof',{p_id:t.id});
              if(!['application/pdf','image/png','image/jpeg'].includes(f.mime))throw Error('Unsupported receipt');
              const bytes=Uint8Array.from(atob(f.content),v=>v.charCodeAt(0));
              const url=URL.createObjectURL(new Blob([bytes],{type:f.mime}));
              viewer.location.replace(url);setTimeout(()=>URL.revokeObjectURL(url),60000);
            }catch(e){viewer.close();feedback('#pras-workflow-review-status',e.message,true);}
          }));
          linked.append(line);
        }detail.append(linked);
      }
      if (queues.cash.scope === 'history') {
        const history = document.createElement('ol');
        for (const event of data.events) {
          const entry = document.createElement('li');
          entry.textContent = [stages[event.status] ?? event.status,event.actor,event.at && new Date(event.at).toLocaleString('en-SA',{timeZone:'Asia/Riyadh'}),event.note].filter(Boolean).join(' · ');
          history.append(entry);
        }
        detail.append(history);
      }
      confirm.disabled = false;
    } catch (error) {
      if (review === current) feedback('#pras-workflow-review-status',error.message,true);
    }
  }

  reviewForm.onsubmit = async event => {
    event.preventDefault();
    const current = review;
    if (!current || event.submitter.disabled || event.submitter.hidden) return;
    const {kind,record} = current;
    const {decision,note} = reviewForm.elements;
    const approved = decision.value === 'approve';
    if (!approved && !note.value.trim()) {
      feedback('#pras-workflow-review-status','Enter a return reason.',true);
      return;
    }
    event.submitter.disabled = true;
    try {
      if (review !== current || !reviewDialog.open) return;
      const action=kind==='cash' ? (record.native?'decide_native_cash':'decide_cash_batch')
        : record.native_request ? 'decide_native_manager' : 'decide_manager_payment';
      await rpc(action,
        {p_id:record.id,p_version:record.version,p_approved:approved,p_note:note.value});
      if (review !== current) return;
      reviewDialog.close();
      const message = !approved ? 'Returned to the creator.' : kind === 'manager' ? 'Sent to Finance.'
        : ({manager:'Sent to Treasury.',treasury:'Sent to Accounting for audit.',
          accounting_audit:'Sent to Finance.',finance:'Sent to Accounting for external posting.',accounting_posting:'Cash batch posted.'})[record.status];
      await loadQueue(kind,0,message);
      if (kind === 'manager') await loadWorkspace();
    } catch (error) {
      if (review === current && reviewDialog.open) feedback('#pras-workflow-review-status',error.message,true);
    } finally {
      if (review === current) {
        event.submitter.disabled = false;
      }
    }
  };

  async function loadQueue(kind,page = 0,message = '') {
    const queue = queues[kind];
    const run = ++queue.run;
    const status = '#pras-'+kind+'-status';
    try {
      const legacy = kind==='cash' && generation.value==='legacy';
      const action=kind==='cash' ? (legacy?'cash_batch_workspace':'native_cash_workspace') : queue.action;
      const result = await rpc(action,{p_page:page,p_scope:queue.scope || (kind==='cash'?'creator_drafts':null)});
      if (run !== queue.run) return;
      const rows = legacy ? result.batches : result;
      queue.page = page;
      if (kind === 'cash') {
        get('pras-cash-heading').dataset.queue = queue.scope;
      }
      get('pras-'+kind+'-list').replaceChildren(...rows.slice(0,25).map(record => {
        const line = document.createElement('li');
        line.textContent = (kind === 'cash'
          ? [record.title,record.department,record.project,'SAR '+record.total_sar,stages[record.status],record.note]
          : [record.reference,record.company,record.requester,record.purpose,record.currency+' '+record.amount]
        ).filter(Boolean).join(' · ')+' ';
        line.append(button(kind === 'cash' ? 'Open Payment' : 'Review',() => openReview(kind,record)));
        if (kind==='cash' && queue.scope!=='history' && record.native && record.editable) {
          line.append(button('Edit',()=>editCash(record)));
          if (record.can_delete) line.append(button('Delete',async () => {
            if (!confirm('Delete this unpaid cash payment request?')) return;
            try {
              await rpc('delete_native_cash',{p_id:record.id,p_version:record.version});
              await loadQueue(kind,page,'Cash payment request deleted.');
            } catch (error) { feedback(status,error.message,true); }
          }));
        }
        return line;
      }));
      get('pras-'+kind+'-prev').hidden = page === 0;
      get('pras-'+kind+'-next').hidden = rows.length <= 25;
      feedback(status,message || (rows.length ? '' : 'No batches or payments in this queue.'));
    } catch (error) {
      if (run === queue.run) feedback(status,error.message,true);
    }
  }

  formSelection.company.onchange=async()=>{await filing.companyChanged();enableCashSave();};
  formSelection.origin_department.onchange=async()=>{await filing.refresh();enableCashSave();};
  formSelection.department.onchange=()=>{filing.projectChanged();enableCashSave();};
  formSelection.project.onchange=enableCashSave;
  generation.onchange=()=>loadQueue('cash');
  createDialog.addEventListener('close',()=>{++preparing;filing.close();cashSend.disabled=true;});
  get('pras-cash-add-movement').onclick = () => addMovement();
  get('pras-cash-create-close').onclick = () => createDialog.close();
  get('pras-workflow-review-close').onclick = () => reviewDialog.close();
  reviewDialog.addEventListener('close',() => {review = undefined; reviewForm.reset();});
  for (const kind of Object.keys(queues)) {
    const panel = get(kind==='cash' ? 'pras-cash-batches' : 'pras-manager-payments');
    panel.addEventListener('pras-queue-scope',event => {
      queues[kind].scope = ['drafts','sent','returned'].includes(event.detail) ? 'creator_'+event.detail : event.detail;
      get('pras-'+kind+'-list').replaceChildren();
      feedback('#pras-'+kind+'-status','Loading…');
      void loadQueue(kind);
    });
    get('pras-'+kind+'-refresh').onclick = () => loadQueue(kind);
    get('pras-'+kind+'-prev').onclick = () => loadQueue(kind,queues[kind].page-1);
    get('pras-'+kind+'-next').onclick = () => loadQueue(kind,queues[kind].page+1);
  }
  return {
    prepareCash,
    async refresh(discoveredRoles) {
      const token = revision;
      let roles;
      try { roles = discoveredRoles ? [...new Set(await discoveredRoles)] : [...new Set((await Promise.all([rpc('operational_tabs'),rpc('native_cash_tabs')])).flat())]; }
      catch (error) {
        if (token === revision) feedback('#access-status',error.message,true);
        return;
      }
      if (token !== revision) return;
      const cash = get('pras-cash-batches');
      const manager = get('pras-manager-payments');
      cash.dataset.roles = roles.join(' ');
      manager.dataset.roles = roles.filter(role=>role==='project' || role==='department').join(' ');
      for (const panel of [cash,manager]) {
        panel.dataset.ready = 'yes';
        panel.hidden = false;
      }
    },
    reset() {
      revision++;
      review = undefined;
      for (const kind of Object.keys(queues)) {
        queues[kind].run++;
        get('pras-'+kind+'-list').replaceChildren();
        feedback('#pras-'+kind+'-status','');
      }
      filing.close();
      generation.value='native';
      for (const id of ['pras-cash-batches','pras-manager-payments']) {
        get(id).hidden = true;
        delete get(id).dataset.ready;
        delete get(id).dataset.scope;
      }
      if (createDialog.open) createDialog.close();
      if (reviewDialog.open) reviewDialog.close();
      for (const form of [createForm,reviewForm]) {
        form.reset();
        form.querySelector('[type=submit]').disabled = false;
      }
      get('pras-workflow-detail').replaceChildren();
      lines.replaceChildren();
    }
  };
};
