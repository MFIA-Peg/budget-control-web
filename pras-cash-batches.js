window.createPrasCashBatches = ({rpc,feedback,fillSelect,documents,readProof,loadWorkspace,editCash,registerCashBeneficiary}) => {
  const get = id => document.getElementById(id);
  const createDialog = get('draft-dialog');
  const createForm = get('pras-cash-create-form');
  const reviewDialog = get('pras-workflow-review-dialog');
  const reviewForm = get('pras-workflow-review-form');
  const managerForm = get('pras-line-manager-form');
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
    cash: {action:'cash_batch_workspace',page:0,run:0}
  };
  let centers = [];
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

  function fillProjects() {
    const center = centers.find(item => item.id === createForm.elements.cost_center.value);
    const project = createForm.elements.project;
    project.required = !!center && !center.without_project;
    fillSelect(project,(center?.projects ?? []).map(item => [item.id,item.name]),
      project.required ? 'Select assigned project' : 'No project');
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
      '<label>Supporting Documents <input name="documents" type="file" accept=".pdf,.png,.jpeg,.jpg" multiple required></label>'
    ].join('');
    const beneficiary = movement.querySelector('[name=beneficiary]');
    const matches = document.createElement('datalist');
    matches.id = 'cash-beneficiary-matches-'+ ++nextBeneficiaryList;
    beneficiary.setAttribute('list',matches.id);
    movement.append(matches);
    const company = () => centers.find(center=>center.id===createForm.elements.cost_center.value)?.company;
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
    if (!paidCorrection) movement.append(button('+ Add Beneficiary',()=>{
      if (company()) registerCashBeneficiary(company(),beneficiary);
      else feedback('#pras-cash-create-status','Select a department budget first.',true);
    }));
    if (paidCorrection) {
      for (const field of movement.querySelectorAll('[name]:not([type=file])')) field.readOnly = true;
    }
    if (saved) {
      for (const field of movement.querySelectorAll('[name]:not([type=file])')) field.value = saved[field.name];
      movement.querySelector('[type=file]').required = !saved.documents.length;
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
    const submit = [...createForm.querySelectorAll('[type=submit]')];
    submit.forEach(button=>{button.disabled=true;});
    feedback('#pras-cash-create-status','Loading payment details…');
    try {
      const workspace = await rpc('cash_batch_workspace',{p_page:0,p_scope:'creator_drafts'});
      const detail = record ? await rpc('cash_batch_detail',{p_id:record.id}) : null;
      if (id !== preparing || !createDialog.open || createForm.hidden) return;
      centers = workspace.centers;
      paidCorrection = !!detail?.paid_out;
      get('pras-cash-add-movement').hidden = paidCorrection;
      createForm.elements.cost_center.disabled = paidCorrection;
      createForm.elements.project.disabled = paidCorrection;
      createForm.elements.title.readOnly = paidCorrection;
      createForm.querySelector('[value=send]').textContent = paidCorrection ? 'Send Documents to Accounting' : 'Send to Manager';
      fillSelect(createForm.elements.cost_center,centers.map(c => [c.id,c.label]),'Select department budget',
        detail?.center_id ?? (centers.length===1 ? centers[0].id : ''));
      for (const option of createForm.elements.cost_center.options) {
        option.dataset.company = centers.find(center=>center.id===option.value)?.company ?? '';
      }
      fillProjects();
      createForm.elements.project.value = detail?.project_id ?? '';
      createForm.elements.title.value = detail?.title ?? '';
      if (detail) detail.lines.forEach(line=>addMovement(line,record));
      else addMovement();
      feedback('#pras-cash-create-status',centers.length ? (paidCorrection ? 'Cash was paid. Correct the documents and send them back to Accounting.' : '') : 'No assigned department budget is available.');
      submit.forEach(button=>{button.disabled=!centers.length;});
      return true;
    } catch (error) {
      if (id === preparing && createDialog.open) feedback('#pras-cash-create-status',error.message,true);
    }
  }

  createForm.onsubmit = async event => {
    event.preventDefault();
    const token = revision;
    const {cost_center,project,title} = createForm.elements;
    const submit = event.submitter;
    const buttons = [...createForm.querySelectorAll('[type=submit]')];
    buttons.forEach(button=>{button.disabled=true;});
    const send = submit.value==='send';
    try {
      const nodes = [...lines.children];
      const inputs = [...lines.children].map(line => Object.fromEntries(
        [...line.querySelectorAll('[name]')].map(field => [field.name,field.type === 'file' ? [...field.files] : field.value])));
      const size = inputs.flatMap(line => line.documents).reduce((sum,file) => sum + file.size,0);
      if (size > 6000000 || inputs.some((line,index) => line.documents.length > 3 || (!line.documents.length && !savedLines.get(nodes[index])?.saved.documents.length))) {
        throw new Error('Attach 1 to 3 documents per movement, up to 6 MB for the batch.');
      }
      const movements = [];
      for (const [index,{documents:files,...movement}] of inputs.entries()) {
        const attachments = [];
        for (const file of files) {
          const proof = await readProof(file);
          attachments.push({name:proof.p_proof_name,mime:proof.p_proof_mime,base64:proof.p_proof_base64});
        }
        if (!files.length) {
          const {saved,record} = savedLines.get(nodes[index]);
          for (const attachment of saved.documents) {
            const proof = await rpc('cash_batch_document',{p_id:record.id,p_line:saved.line,p_document:attachment.number});
            attachments.push({name:proof.filename,mime:proof.mime,base64:proof.base64});
          }
        }
        movements.push({...movement,documents:attachments});
      }
      if (token !== revision || !createDialog.open) return;
      await rpc('save_cash_request',{p_id:batchId,p_center:cost_center.value,p_project:project.value || null,
        p_title:title.value,p_lines:movements,p_version:batchVersion,p_send:send});
      if (token !== revision) return;
      createDialog.close();
      await loadQueue('cash',0,send ? (paidCorrection ? 'Documents sent to Accounting.' : 'Sent to the assigned manager.') : 'Cash payment saved.');
    } catch (error) {
      if (token === revision && createDialog.open) feedback('#pras-cash-create-status',error.message,true);
    } finally {
      if (token === revision) {
        buttons.forEach(button=>{button.disabled=false;});
      }
    }
  };

  async function downloadDocument(record,line,attachment) {
    const token = revision;
    try {
      const file = await rpc('cash_batch_document',{p_id:record.id,p_line:line.line,p_document:attachment.number});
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
      detail.append([record.company,record.requester,record.project_name,record.beneficiary,record.currency+' '+record.amount,
        record.due_date,record.purpose].filter(Boolean).join(' · '),' ',documents.button(record.id,record.reference));
      return;
    }
    try {
      const data = await rpc('cash_batch_detail',{p_id:record.id});
      if (review !== current || !reviewDialog.open) return;
      const list = document.createElement('ol');
      for (const line of data.lines) {
        const entry = document.createElement('li');
        entry.textContent = [line.movement_on,line.beneficiary,'SAR '+line.amount_sar,line.purpose].join(' · ')+' ';
        for (const attachment of line.documents) if (record.role) entry.append(button(attachment.filename,() => downloadDocument(record,line,attachment)));
        list.append(entry);
      }
      detail.append(list);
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
      await rpc(kind === 'cash' ? 'decide_cash_batch' : 'decide_manager_payment',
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
      const result = await rpc(queue.action,{p_page:page,p_scope:queue.scope});
      if (run !== queue.run) return;
      const rows = kind === 'cash' ? result.batches : result;
      queue.page = page;
      if (kind === 'cash') {
        centers = result.centers;
        get('pras-cash-heading').dataset.queue = queue.scope;
      }
      get('pras-'+kind+'-list').replaceChildren(...rows.slice(0,25).map(record => {
        const line = document.createElement('li');
        line.textContent = (kind === 'cash'
          ? [record.title,record.center,record.project,'SAR '+record.total_sar,stages[record.status],record.note]
          : [record.reference,record.company,record.requester,record.purpose,record.currency+' '+record.amount]
        ).filter(Boolean).join(' · ')+' ';
        line.append(button(kind === 'cash' ? 'Open Payment' : 'Review',() => openReview(kind,record)));
        if (kind==='cash' && queue.scope!=='history' && record.editable) {
          line.append(button('Edit',()=>editCash(record)));
          if (record.can_delete) line.append(button('Delete',async () => {
            if (!confirm('Delete this unpaid cash payment request?')) return;
            try {
              await rpc('delete_cash_request',{p_id:record.id,p_version:record.version});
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

  managerForm.onsubmit = async event => {
    event.preventDefault();
    const token = revision;
    const {company,requester,manager} = managerForm.elements;
    event.submitter.disabled = true;
    try {
      if (token !== revision) return;
      await rpc('set_line_manager',{p_company:company.value,p_requester:requester.value,p_manager:manager.value});
      if (token === revision) feedback('#pras-line-manager-status','Line manager assigned.');
    } catch (error) {
      if (token === revision) feedback('#pras-line-manager-status',error.message,true);
    } finally {
      if (token === revision) {
        event.submitter.disabled = false;
      }
    }
  };

  createForm.elements.cost_center.onchange = fillProjects;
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
    async refresh() {
      const token = revision;
      let roles;
      try { roles = await rpc('operational_tabs'); }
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
    configure(administrator,companies) {
      get('pras-line-managers').hidden = !administrator;
      if (administrator) fillSelect(managerForm.elements.company,companies,'Select company',
        managerForm.elements.company.value || (companies.length === 1 ? companies[0][0] : ''));
    },
    reset() {
      revision++;
      review = undefined;
      for (const kind of Object.keys(queues)) {
        queues[kind].run++;
        get('pras-'+kind+'-list').replaceChildren();
        feedback('#pras-'+kind+'-status','');
      }
      centers = [];
      for (const id of ['pras-cash-batches','pras-manager-payments','pras-line-managers']) {
        get(id).hidden = true;
        delete get(id).dataset.ready;
        delete get(id).dataset.scope;
      }
      if (createDialog.open) createDialog.close();
      if (reviewDialog.open) reviewDialog.close();
      for (const form of [createForm,reviewForm,managerForm]) {
        form.reset();
        form.querySelector('[type=submit]').disabled = false;
      }
      get('pras-workflow-detail').replaceChildren();
      lines.replaceChildren();
    }
  };
};
