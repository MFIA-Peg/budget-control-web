window.createPrasPaymentHandoff = ({rpc,feedback,documents,refreshExecution,proofButton,readProof}) => {
  const $ = selector => document.querySelector(selector);
  const dialog = $('#payment-request-dialog');
  const form = $('#pras-handoff-form');
  const provenance = window.createPrasPaymentProvenance({rpc,feedback});
  const prefix = {treasury:'treasury-handoff',finance:'bank-authorization',accounting:'accounting-proof'};
  const bankOperations = {
    internal:'Within Bank',local:'Local Transfer',international:'International Transfer',
    government:'Government Payment',sadad:'SADAD Bill Payment',fast:'Fast Local Payment',payroll:'Payroll File'
  };
  let company;
  let page = 0;
  let sentPage = 0;
  let sentQuery = 0;
  let query = 0;
  let task;
  let creatorRevision = 0;
  let creatorPage = 0;
  let reviewTask;
  let deciding = false;
  const reviewDialog = $('#bank-workflow-dialog');
  const reviewForm = $('#bank-workflow-form');

  function clear(role) {
    const id = prefix[role];
    $(`#${id}-list`).replaceChildren();
    $(`#${id}-prev`).hidden = true;
    $(`#${id}-next`).hidden = true;
    feedback(`#${id}-feedback`,'');
  }

  async function loadSent(assignment,target = 0) {
    const id = ++sentQuery;
    $('#bank-sent-panel').hidden = assignment?.role !== 'treasury' ||
      (assignment.nativeOnly && !assignment.permissions?.includes('bank/upload'));
    $('#bank-sent-list').replaceChildren();
    $('#bank-sent-prev').hidden = true;
    $('#bank-sent-next').hidden = true;
    if ($('#bank-sent-panel').hidden) return;
    feedback('#bank-sent-feedback','Loading payments…');
    try {
      const rows = await rpc('bank_sent_queue',{p_company:assignment.id,p_page:target});
      if (id !== sentQuery) return;
      $('#bank-sent-list').replaceChildren(...rows.slice(0,25).map(record=>{
        const row = document.createElement('li');
        row.textContent = describe(record)+' ';
        row.append(documents.button(record.id,record.reference));
        return row;
      }));
      sentPage = target;
      $('#bank-sent-prev').hidden = target===0;
      $('#bank-sent-next').hidden = rows.length<=25;
      feedback('#bank-sent-feedback',rows.length ? '' : 'No payments awaiting Finance authorization.');
    } catch (error) {
      if (id===sentQuery) feedback('#bank-sent-feedback',error.message,true);
    }
  }

  $('#bank-sent-prev').onclick = () => loadSent(company,sentPage-1);
  $('#bank-sent-next').onclick = () => loadSent(company,sentPage+1);

  async function open(assignment, target = 0, message = '') {
    const request = ++query;
    const same = company?.id === assignment?.id && company?.role === assignment?.role;
    company = assignment;
    if (!same || target===0) void loadSent(assignment);
    if (!same && task && dialog.open) dialog.close();
    if (!same && reviewDialog.open && reviewTask?.action !== 'resubmit') reviewDialog.close();
    const upload=assignment?.role!=='treasury' || !assignment.nativeOnly || assignment.permissions?.includes('bank/upload');
    for (const role of Object.keys(prefix)) {
      $(`#${prefix[role]}-panel`).hidden = assignment?.role !== role || !upload;
      clear(role);
    }
    const treasury = assignment?.role === 'treasury';
    const accounting = assignment?.role === 'accounting';
    const id = prefix[assignment?.role];
    if (!id || !upload) return;
    const status = `#${id}-feedback`;
    feedback(status,'Loading payments…');
    try {
      const args = {p_company:assignment.id,p_page:target};
      const action = treasury ? 'payment_execution_stage_queue' : accounting ? 'bank_posting_action_queue' : 'bank_authorization_queue';
      const filters = treasury ? {p_stage:'treasury'} : {};
      const rows = await rpc(action,{...args,...filters});
      if (request !== query) return;
      page = target;
      $(`#${id}-list`).replaceChildren(...rows.slice(0,25).map(record => accounting ? renderProof(record,status,assignment) : render(record,treasury)));
      $(`#${id}-prev`).hidden = target === 0;
      $(`#${id}-next`).hidden = rows.length <= 25;
      feedback(status,message || (rows.length ? '' : accounting ? 'No payment proofs have been recorded for this company.' : 'No payments awaiting this step.'));
    } catch (error) {
      if (request === query) feedback(status,error.message,true);
    }
  }

  function requestSummary(row, record) {
    const fields = document.createElement('dl');
    fields.className = 'pras-request-summary';
    const values = [
      ['Request', record.reference], ['Beneficiary', record.beneficiary],
      ['Department', record.department], ['Project', record.project ?? record.project_name],
      ['Amount (SAR)', record.amount_sar == null ? null : Number(record.amount_sar).toLocaleString('en-SA', {minimumFractionDigits:2, maximumFractionDigits:2})],
      ['Purpose', record.purpose], ['Funding account', record.funding_account],
      ['Scheduled payment', record.scheduled_payment_on], ['Bank or receipt reference', record.treasury_handoff_reference],
      ['Bank officer', record.bank_operator], ['Transfer type', bankOperations[record.bank_operation]],
      ['Bank beneficiary', record.bank_beneficiary_name], ['Report date', record.report_date],
      ['Payment reference', record.payment_reference]
    ];
    for (const [label, value] of values) {
      if (value == null || value === '') continue;
      const term = document.createElement('dt');
      const definition = document.createElement('dd');
      term.textContent = label;
      definition.textContent = value;
      fields.append(term, definition);
    }
    row.append(fields);
  }

  function renderProof(record,status,assignment = null) {
    const row = document.createElement('li');
    requestSummary(row, record);
    row.append(documents.button(record.id,record.reference),proofButton(record.id,status,{openInBrowser:Boolean(assignment)}));
    if (assignment?.role === 'accounting') row.append(...provenance.controls(record,status));
    if (record.note) row.append(' · ' + record.note + ' ');
    if (record.stage === 'posted') row.append(' · Posted');
    else if (assignment && record.stage === 'review') {
      row.append(actionButton('Post Payment',() => openReview('post',record,assignment)),
        actionButton('Return File to Creator',() => openReview('return',record,assignment)));
    } else if (assignment) row.append(' · Awaiting creator correction');
    else row.append(actionButton('Resubmit File',() => openReview('resubmit',record)));
    return row;
  }

  function title(record, treasury) {
    if (!treasury) return 'Confirm Finance Authorization in Bank';
    return record.payment_method === 'cash' ? 'Confirm Cash Payment' : 'Confirm Bank Upload';
  }

  function describe(record) {
    return [record.reference,record.beneficiary,record.purpose,record.funding_account,'SAR ' + record.amount_sar,
      record.scheduled_payment_on && 'Scheduled ' + record.scheduled_payment_on,
      record.treasury_handoff_reference && 'Bank or receipt reference ' + record.treasury_handoff_reference,
      record.bank_operator && 'Bank officer: '+record.bank_operator,bankOperations[record.bank_operation],record.bank_beneficiary_name && 'Bank beneficiary: ' + record.bank_beneficiary_name
    ].filter(Boolean).join(' · ');
  }

  function render(record,treasury) {
    const row = document.createElement('li');
    if(treasury&&record.registration_proof_pending===true){
      const name=document.createElement('strong');name.textContent=record.beneficiary||'Beneficiary';row.append(name);
      const notice=document.createElement('p');notice.className='pras-feedback';notice.dataset.error='true';notice.textContent='Contact the payment creator to complete the beneficiary bank ownership certificate. The payment is unavailable for bank upload until the registration is complete.';row.append(notice);
      return row;
    }
    requestSummary(row, record);
    row.append(documents.button(record.id,record.reference));
    if (treasury && record.actionable && record.can_approve!==false && record.payment_method==='bank_transfer') {
      row.append(actionButton('Return to Creator',() => openReview('prepare',record,company)));
    }
    if (treasury && (!record.actionable || record.can_approve===false || record.destination_blocked || Number(record.shortfall_sar) > 0)) {
      row.append(record.destination_blocked ? 'Payment details require review.' : Number(record.shortfall_sar)>0
        ? 'Full liquidity is required.' : 'An independent Treasury operator is required.');
      return row;
    }
    const button = document.createElement('button');
    button.type = 'button';
    button.textContent = title(record,treasury);
    button.onclick = () => start(record,treasury);
    row.append(button);
    if (!treasury) {
      row.append(actionButton('Return to Creator',() => openReview(treasury ? 'prepare' : 'authorize',record,company)));
    }
    return row;
  }

  function start(record,treasury) {
    task = {record,treasury,assignment:company};
    form.reset();
    const cash = record.payment_method === 'cash';
    const showBankFields = treasury && !cash;
    const {bank_operation,bank_beneficiary_name} = form.elements;
    $('#pras-handoff-bank-fields').hidden = !showBankFields;
    for (const field of [bank_operation,bank_beneficiary_name]) {
      field.required = showBankFields;
      field.disabled = !showBankFields;
    }
    const reference = form.elements.handoff_reference;
    reference.required = treasury;
    reference.disabled = !treasury;
    $('#pras-handoff-reference-label').hidden = !treasury;
    $('#pras-handoff-reference-title').textContent = cash ? 'Cash Receipt Reference' : 'Bank Submission Reference';
    $('#payment-decision-fields').hidden = true;
    form.hidden = false;
    $('#payment-request-title').textContent = title(record,treasury);
    $('#payment-request-description').textContent = describe(record);
    $('#payment-request-documents').replaceChildren(documents.button(record.id,record.reference));
    $('#pras-handoff-attestation').textContent = !treasury ? 'I completed the initial approval and routed the payment to the final approver in the bank portal.'
      : cash ? 'I confirm that the cash payment was made.' : 'I confirm that this payment was uploaded to the bank portal.';
    feedback('#pras-handoff-dialog-feedback','');
    dialog.showModal();
  }

  form.onsubmit = async event => {
    event.preventDefault();
    if (!task || event.submitter.disabled) return;
    const current = task;
    const {record,treasury,assignment} = current;
    const button = event.submitter;
    button.disabled = true;
    try {
      if (!dialog.open || current !== task) return;
      await rpc('record_payment_handoff',{p_company:assignment.id,p_id:record.id,p_version:record.version,
        p_step:treasury ? 'treasury' : 'bank',p_reference:treasury ? form.elements.handoff_reference.value : null,
        p_bank_operation:treasury ? form.elements.bank_operation.value || null : null,
        p_bank_beneficiary_name:treasury ? form.elements.bank_beneficiary_name.value || null : null});
      if (current !== task) return;
      dialog.close();
      const message = !treasury ? 'Initial bank approval recorded. Bank staff can follow the final approval and submit proof after payment.'
        : record.payment_method === 'cash' ? 'Cash payment confirmed. Treasury can now attach proof.'
        : 'Bank upload confirmed. Finance can now verify authorization.';
      void open(assignment,0,message);
      if (treasury) void refreshExecution(assignment);
    } catch (error) {
      if (current === task && dialog.open) feedback('#pras-handoff-dialog-feedback',error.message,true);
    } finally {
      button.disabled = false;
    }
  };

  function actionButton(label, action) {
    const button = document.createElement('button');
    button.type = 'button';
    button.textContent = label;
    button.onclick = action;
    return button;
  }

  async function loadCreator(target = 0) {
    const token = ++creatorRevision;
    try {
      const items = await rpc('bank_posting_queue',{p_company:null,p_page:target});
      if (token !== creatorRevision) return;
      creatorPage = target;
      $('#bank-corrections-panel').hidden = !items.length && target === 0;
      $('#bank-corrections-list').replaceChildren(...items.slice(0,25).map(record => renderProof(record,'#bank-corrections-status')));
      $('#bank-corrections-prev').hidden = target === 0;
      $('#bank-corrections-next').hidden = items.length <= 25;
      feedback('#bank-corrections-status',items.length ? '' : 'No bank files awaiting correction.');
    } catch (error) {
      if (token === creatorRevision) feedback('#bank-corrections-status',error.message,true);
    }
  }

  function clearCreator() {
    ++creatorRevision;
    $('#bank-corrections-panel').hidden = true;
    $('#bank-corrections-list').replaceChildren();
    if (reviewDialog.open) reviewDialog.close();
  }

  function openReview(action,record,assignment) {
    reviewForm.reset();
    const unpaid = ['prepare','authorize'].includes(action);
    reviewTask = {action,record,assignment,unpaid};
    const labels = {post:'Post Bank Payment',return:'Return Bank File for Correction',resubmit:'Resubmit Bank File',
      prepare:'Return Unpaid Request',authorize:'Return Unpaid Request'};
    $('#bank-workflow-title').textContent = labels[action];
    $('#bank-workflow-context').textContent = [record.reference,record.beneficiary,record.payment_reference,
      action === 'return' ? 'The recorded transfer and its proof remain on file.' : ''].filter(Boolean).join(' · ');
    $('#bank-workflow-note-label').textContent = action === 'post' ? 'Accounting Posting Reference'
      : action === 'resubmit' ? 'Correction Summary' : 'Return Reason';
    $('#bank-workflow-unpaid').hidden = !unpaid;
    reviewForm.elements.unpaid.required = unpaid;
    $('#bank-workflow-attachment').hidden = action !== 'resubmit';
    feedback('#bank-workflow-feedback','');
    reviewDialog.showModal();
  }

  reviewForm.onsubmit = async event => {
    event.preventDefault();
    if (!reviewTask || deciding) return;
    const pending = reviewTask;
    const {action,record,assignment,unpaid} = pending;
    const button = event.submitter;
    deciding = true;
    button.disabled = true;
    try {
      const p_note = reviewForm.elements.note.value;
      if (unpaid) await rpc('return_bank_to_creator',{
        p_id:record.id,p_version:record.version,p_stage:action,p_company:assignment.id,p_note,
        p_unpaid:reviewForm.elements.unpaid.checked
      });
      else {
        const params = {p_id:record.id,p_version:record.review_version,p_action:action,p_note};
        const file = reviewForm.elements.attachment.files[0];
        if (action === 'resubmit' && file) {
          const proof = await readProof(file);
          if (reviewTask !== pending) return;
          Object.assign(params,{p_name:proof.p_proof_name,p_mime:proof.p_proof_mime,p_base64:proof.p_proof_base64});
        }
        await rpc('decide_bank_posting',params);
      }
      if (reviewTask !== pending) return;
      reviewDialog.close();
      if (action === 'resubmit') await loadCreator();
      else {
        await open(assignment,0,action === 'post' ? 'Bank payment posted.' : 'Returned to the creator.');
        if (unpaid && assignment.role === 'treasury') void refreshExecution(assignment);
      }
    } catch (error) {
      if (reviewTask === pending) feedback('#bank-workflow-feedback',error.message,true);
    } finally {
      deciding = false;
      button.disabled = false;
    }
  };

  $('#bank-workflow-close').onclick = () => { if (!deciding) reviewDialog.close(); };
  reviewDialog.addEventListener('cancel',event => { if (deciding) event.preventDefault(); });
  reviewDialog.addEventListener('close',() => { reviewTask = undefined; reviewForm.reset(); });
  $('#bank-corrections-prev').onclick = () => loadCreator(Math.max(creatorPage-1,0));
  $('#bank-corrections-next').onclick = () => loadCreator(creatorPage+1);

  for (const id of Object.values(prefix)) {
    $(`#${id}-prev`).onclick = () => open(company,Math.max(page-1,0));
    $(`#${id}-next`).onclick = () => open(company,page+1);
  }
  $('#pras-handoff-close').onclick = () => dialog.close();
  dialog.addEventListener('close',() => {task = undefined; form.reset();});
  return {open,loadCreator,clearCreator};
};
