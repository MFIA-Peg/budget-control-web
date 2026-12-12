window.createPrasPaymentHandoff = ({rpc,feedback,confirmReviewIdentity,documents,refreshExecution,proofButton}) => {
  const $ = selector => document.querySelector(selector);
  const dialog = $('#pras-handoff-dialog');
  const form = $('#pras-handoff-form');
  const prefix = {treasury:'treasury-handoff',finance:'bank-authorization',accounting:'accounting-proof'};
  const bankOperations = {
    internal:'Within Bank',local:'Local Transfer',international:'International Transfer',
    government:'Government Payment',sadad:'SADAD Bill Payment',fast:'Fast Local Payment',payroll:'Payroll File'
  };
  let company;
  let page = 0;
  let query = 0;
  let task;

  function clear(role) {
    const id = prefix[role];
    $(`#${id}-list`).replaceChildren();
    $(`#${id}-prev`).hidden = true;
    $(`#${id}-next`).hidden = true;
    feedback(`#${id}-feedback`,'');
  }

  async function open(assignment, target = 0, message = '') {
    const request = ++query;
    const same = company?.id === assignment?.id && company?.role === assignment?.role;
    company = assignment;
    if (!same && dialog.open) dialog.close();
    for (const role of Object.keys(prefix)) {
      $(`#${prefix[role]}-panel`).hidden = assignment?.role !== role;
      clear(role);
    }
    const treasury = assignment?.role === 'treasury';
    const accounting = assignment?.role === 'accounting';
    const id = prefix[assignment?.role];
    if (!id) return;
    const status = `#${id}-feedback`;
    feedback(status,'Loading payments…');
    try {
      const args = {p_company:assignment.id,p_page:target};
      const action = treasury ? 'payment_execution_stage_queue' : accounting ? 'payment_report_by' : 'bank_authorization_queue';
      const filters = treasury ? {p_stage:'treasury'} : accounting ? {p_view:'paid',p_from:null,p_to:null,p_dimension:'all',p_term:null} : {};
      const rows = await rpc(action,{...args,...filters});
      if (request !== query) return;
      page = target;
      $(`#${id}-list`).replaceChildren(...rows.slice(0,25).map(record => accounting ? renderProof(record,status) : render(record,treasury)));
      $(`#${id}-prev`).hidden = target === 0;
      $(`#${id}-next`).hidden = rows.length <= 25;
      feedback(status,message || (rows.length ? '' : accounting ? 'No payment proofs have been recorded for this company.' : 'No payments awaiting this step.'));
    } catch (error) {
      if (request === query) feedback(status,error.message,true);
    }
  }

  function renderProof(record,status) {
    const row = document.createElement('li');
    row.textContent = [record.reference,record.beneficiary,record.funding_account,'SAR ' + record.amount_sar,
      record.report_date,record.payment_reference].filter(Boolean).join(' · ') + ' ';
    row.append(documents.button(record.id,record.reference),proofButton(record.id,status));
    return row;
  }

  function title(record, treasury) {
    if (!treasury) return 'Record Initial Bank Approval and Route Payment';
    return record.payment_method === 'cash' ? 'Confirm Cash Payment' : 'Confirm Bank Upload';
  }

  function describe(record) {
    return [record.reference,record.beneficiary,record.purpose,record.funding_account,'SAR ' + record.amount_sar,
      record.scheduled_payment_on && 'Scheduled ' + record.scheduled_payment_on,
      record.treasury_handoff_reference && 'Bank or receipt reference ' + record.treasury_handoff_reference,
      bankOperations[record.bank_operation],record.bank_beneficiary_name && 'Bank beneficiary: ' + record.bank_beneficiary_name
    ].filter(Boolean).join(' · ');
  }

  function render(record,treasury) {
    const row = document.createElement('li');
    row.textContent = describe(record) + ' ';
    row.append(documents.button(record.id,record.reference));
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
    $('#pras-handoff-title').textContent = title(record,treasury);
    $('#pras-handoff-description').textContent = describe(record);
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
      await confirmReviewIdentity(form.elements.code.value);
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
      if (current === task) form.elements.code.value = '';
    }
  };

  for (const id of Object.values(prefix)) {
    $(`#${id}-prev`).onclick = () => open(company,Math.max(page-1,0));
    $(`#${id}-next`).onclick = () => open(company,page+1);
  }
  $('#pras-handoff-close').onclick = () => dialog.close();
  dialog.addEventListener('close',() => {task = undefined; form.reset();});
  return {open};
};
