window.createPrasCashBatches = ({rpc,feedback,fillSelect,confirmReviewIdentity,documents,readProof,loadWorkspace}) => {
  const get = id => document.getElementById(id);
  const createDialog = get('pras-cash-create-dialog');
  const createForm = get('pras-cash-create-form');
  const reviewDialog = get('pras-workflow-review-dialog');
  const reviewForm = get('pras-workflow-review-form');
  const managerForm = get('pras-line-manager-form');
  const lines = get('pras-cash-movements');
  const stages = {
    manager: 'Manager Approval',
    accounting_audit: 'Accounting Audit',
    finance: 'Finance Approval',
    accounting_posting: 'Ready for External Posting',
    returned: 'Returned to Treasury'
  };
  const queues = {
    manager: {action:'manager_payment_queue',page:0,run:0},
    cash: {action:'cash_batch_workspace',page:0,run:0}
  };
  let centers = [];
  let review;
  let batchId;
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

  function addMovement() {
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
    movement.append(button('Remove Movement',() => {
      if (lines.childElementCount > 1) movement.remove();
    }));
    lines.append(movement);
  }

  function openCreate() {
    createForm.reset();
    batchId = crypto.randomUUID();
    lines.replaceChildren();
    fillSelect(createForm.elements.cost_center,centers.map(c => [c.id,c.label]),'Select cost center',
      centers.length === 1 ? centers[0].id : '');
    fillProjects();
    addMovement();
    feedback('#pras-cash-create-status','');
    createDialog.showModal();
  }

  createForm.onsubmit = async event => {
    event.preventDefault();
    const token = revision;
    const {cost_center,project,title,code} = createForm.elements;
    const submit = event.submitter;
    submit.disabled = true;
    try {
      const inputs = [...lines.children].map(line => Object.fromEntries(
        [...line.querySelectorAll('[name]')].map(field => [field.name,field.type === 'file' ? [...field.files] : field.value])));
      const size = inputs.flatMap(line => line.documents).reduce((sum,file) => sum + file.size,0);
      if (size > 6000000 || inputs.some(line => !line.documents.length || line.documents.length > 3)) {
        throw new Error('Attach 1 to 3 documents per movement, up to 6 MB for the batch.');
      }
      const movements = [];
      for (const {documents:files,...movement} of inputs) {
        const attachments = [];
        for (const file of files) {
          const proof = await readProof(file);
          attachments.push({name:proof.p_proof_name,mime:proof.p_proof_mime,base64:proof.p_proof_base64});
        }
        movements.push({...movement,documents:attachments});
      }
      if (token !== revision || !createDialog.open) return;
      await confirmReviewIdentity(code.value);
      if (token !== revision || !createDialog.open) return;
      await rpc('submit_cash_batch',{p_id:batchId,p_center:cost_center.value,p_project:project.value || null,
        p_title:title.value,p_lines:movements});
      if (token !== revision) return;
      createDialog.close();
      await loadQueue('cash',0,'The full batch was sent to the assigned manager.');
    } catch (error) {
      if (token === revision && createDialog.open) feedback('#pras-cash-create-status',error.message,true);
    } finally {
      if (token === revision) {
        submit.disabled = false;
        code.value = '';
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
    const readOnly = kind === 'cash' && (record.role === 'creator' || record.status === 'accounting_posting');
    get('pras-workflow-decision').hidden = readOnly;
    reviewForm.elements.code.required = !readOnly;
    const confirm = get('pras-workflow-confirm');
    confirm.hidden = readOnly;
    confirm.disabled = kind === 'cash';
    get('pras-workflow-review-title').textContent = record.title ?? record.reference;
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
        for (const attachment of line.documents) entry.append(button(attachment.filename,() => downloadDocument(record,line,attachment)));
        list.append(entry);
      }
      detail.append(list);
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
    const {decision,note,code} = reviewForm.elements;
    const approved = decision.value === 'approve';
    if (!approved && !note.value.trim()) {
      feedback('#pras-workflow-review-status','Enter a return reason.',true);
      return;
    }
    event.submitter.disabled = true;
    try {
      await confirmReviewIdentity(code.value);
      if (review !== current || !reviewDialog.open) return;
      await rpc(kind === 'cash' ? 'decide_cash_batch' : 'decide_manager_payment',
        {p_id:record.id,p_version:record.version,p_approved:approved,p_note:note.value});
      if (review !== current) return;
      reviewDialog.close();
      const message = !approved ? 'Returned to the creator.' : kind === 'manager' ? 'Sent to Finance.'
        : ({manager:'Sent to Accounting for audit.',accounting_audit:'Sent to Finance.',
          finance:'Sent to Accounting for external posting.'})[record.status];
      await loadQueue(kind,0,message);
      if (kind === 'manager') await loadWorkspace();
    } catch (error) {
      if (review === current && reviewDialog.open) feedback('#pras-workflow-review-status',error.message,true);
    } finally {
      if (review === current) {
        event.submitter.disabled = false;
        code.value = '';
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
        get('pras-cash-create').hidden = !centers.length || queue.scope !== 'cash';
      }
      get('pras-'+kind+'-list').replaceChildren(...rows.slice(0,25).map(record => {
        const line = document.createElement('li');
        line.textContent = (kind === 'cash'
          ? [record.title,record.center,record.project,'SAR '+record.total_sar,stages[record.status],record.note]
          : [record.reference,record.company,record.requester,record.purpose,record.currency+' '+record.amount]
        ).filter(Boolean).join(' · ')+' ';
        line.append(button(kind === 'cash' ? 'Open Batch' : 'Review',() => openReview(kind,record)));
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
    const {company,requester,manager,code} = managerForm.elements;
    event.submitter.disabled = true;
    try {
      await confirmReviewIdentity(code.value);
      if (token !== revision) return;
      await rpc('set_line_manager',{p_company:company.value,p_requester:requester.value,p_manager:manager.value});
      if (token === revision) feedback('#pras-line-manager-status','Line manager assigned.');
    } catch (error) {
      if (token === revision) feedback('#pras-line-manager-status',error.message,true);
    } finally {
      if (token === revision) {
        code.value = '';
        event.submitter.disabled = false;
      }
    }
  };

  createForm.elements.cost_center.onchange = fillProjects;
  get('pras-cash-add-movement').onclick = addMovement;
  get('pras-cash-create').onclick = openCreate;
  get('pras-cash-create-close').onclick = () => createDialog.close();
  get('pras-workflow-review-close').onclick = () => reviewDialog.close();
  reviewDialog.addEventListener('close',() => {review = undefined; reviewForm.reset();});
  for (const kind of Object.keys(queues)) {
    const panel = get(kind==='cash' ? 'pras-cash-batches' : 'pras-manager-payments');
    panel.addEventListener('pras-queue-scope',event => {
      queues[kind].scope = event.detail;
      get('pras-'+kind+'-list').replaceChildren();
      get('pras-cash-create').hidden = true;
      feedback('#pras-'+kind+'-status','Loading…');
      void loadQueue(kind);
    });
    get('pras-'+kind+'-refresh').onclick = () => loadQueue(kind);
    get('pras-'+kind+'-prev').onclick = () => loadQueue(kind,queues[kind].page-1);
    get('pras-'+kind+'-next').onclick = () => loadQueue(kind,queues[kind].page+1);
  }
  return {
    refresh() {
      for (const id of ['pras-cash-batches','pras-manager-payments']) {
        get(id).dataset.ready = 'yes';
        get(id).hidden = false;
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
