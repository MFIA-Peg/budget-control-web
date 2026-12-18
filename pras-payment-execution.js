window.createPrasPaymentExecution = ({ rpc, feedback, refreshTreasury, documents }) => {
  const $ = selector => document.querySelector(selector);
  const dialog = $('#execution-dialog');
  const form = $('#execution-form');
  const check = $('#execution-fx-check');
  const close = $('#execution-close');
  const mimeTypes = new Set(['application/pdf','image/png','image/jpeg']);
  const movement = {cash:'Cash',local:'Local Transfer',international:'International Transfer',fast:'Fast Transfer',sadad:'SADAD'};
  let company;
  let page = 0;
  let request = 0;
  let dialogId = 0;
  let task;
  let saving = false;

  function button(label, action) {
    const control = document.createElement('button');
    control.type = 'button';
    control.textContent = label;
    control.onclick = action;
    return control;
  }

  function proofButton(id, feedbackId, {openInBrowser=false} = {}) {
    return button(openInBrowser ? 'Open Treasury Payment Proof' : 'Download Payment Proof', async event => {
      const control = event.currentTarget;
      control.disabled = true;
      let preview;
      try {
        if (openInBrowser) {
          preview = window.open('about:blank','_blank');
          if (!preview) throw new Error('Allow pop-ups to open the payment proof.');
          preview.opener = null;
        }
        const proof = await rpc('payment_proof', {p_id:id});
        if (!control.isConnected) { preview?.close(); return; }
        if (!mimeTypes.has(proof.mime)) throw new Error('Unsupported proof format.');
        const file = new Blob([Uint8Array.from(atob(proof.content), character => character.charCodeAt(0))], {type:proof.mime});
        const url = URL.createObjectURL(file);
        const link = document.createElement('a');
        link.href = url;
        if (preview) preview.location.replace(url);
        else {
          link.download = proof.name;
          link.click();
        }
        setTimeout(() => URL.revokeObjectURL(url), 30000);
      } catch (error) {
        preview?.close();
        if (control.isConnected) feedback(feedbackId,error.message,true);
      } finally {
        control.disabled = false;
      }
    });
  }

  function listRow(record) {
    const line = document.createElement('li');
    const labels = [record.reference,record.beneficiary,record.department,record.project ?? record.project_name,record.purpose,'SAR ' + record.amount_sar,record.funding_account,
      movement[record.movement_type],record.beneficiary_last_four ? 'Beneficiary account ending ' + record.beneficiary_last_four : ''];
    if (record.scheduled_payment_on) labels.push('Scheduled ' + record.scheduled_payment_on);
    if (record.treasury_handoff_reference) labels.push('Submission reference ' + record.treasury_handoff_reference);
    if (record.currency !== 'SAR') labels.push(record.currency + ' ' + record.original_amount);
    if (record.paid && record.actual_fx_rate) labels.push('Rate ' + record.actual_fx_rate,'Fees SAR ' + record.actual_fx_fee);
    if (record.paid) labels.push('Paid',record.executed_on,record.record_number,record.payment_reference);
    else if (record.beneficiary_on_hold) labels.push('Beneficiary on payment hold');
    else if (record.destination_blocked) labels.push('Payment details require reapproval');
    else if (Number(record.shortfall_sar)>0) labels.push('Liquidity shortfall SAR ' + record.shortfall_sar);
    else labels.push(record.payment_method === 'cash' ? 'Cash payment confirmed by Treasury' : 'Bank authorization confirmed by Finance');
    line.textContent = labels.filter(Boolean).join(' · ') + ' ';
    line.append(documents.button(record.id,record.reference));
    if (record.paid) line.append(proofButton(record.id,'#execution-queue-feedback'));
    else if (record.actionable) {
      if (record.can_approve!==false && !record.destination_blocked && (record.currency !== 'SAR' || Number(record.shortfall_sar)===0)) line.append(button(record.currency !== 'SAR' ? 'Check or Record FX Payment' : 'Record Paid',() => openDialog('record',record)));
      if (record.can_return!==false) line.append(button('Return for Reapproval',() => openDialog('return',record)));
    }
    return line;
  }

  async function open(assignment, nextPage = 0, message = '') {
    const id = ++request;
    company = assignment;
    const rows = $('#execution-list');
    rows.replaceChildren();
    $('#execution-prev').hidden = true;
    $('#execution-next').hidden = true;
    $('#execution-panel').hidden = assignment?.role !== 'treasury';
    feedback('#execution-queue-feedback','');
    if ($('#execution-panel').hidden) {
      ++dialogId;
      task = undefined;
      form.reset();
      if (dialog.open) dialog.close();
      return;
    }
    feedback('#execution-queue-feedback','Loading payments awaiting proof…');
    try {
      const items = await rpc('payment_execution_stage_queue',{p_company:assignment.id,p_page:nextPage,p_stage:'proof'});
      if (id !== request) return;
      page = nextPage;
      rows.replaceChildren(...items.slice(0,25).map(listRow));
      $('#execution-prev').hidden = nextPage === 0;
      $('#execution-next').hidden = items.length <= 25;
      feedback('#execution-queue-feedback',message || (items.length ? '' : 'No authorized bank payments awaiting proof.'));
    } catch (error) {
      if (id === request) feedback('#execution-queue-feedback',error.message,true);
    }
  }

  function openDialog(kind,record) {
    ++dialogId;
    task = {kind,record,company};
    form.reset();
    const entry = kind === 'record';
    const date = form.elements.namedItem('execution_date');
    date.min = entry ? record.scheduled_payment_on || '' : '';
    if (entry) form.elements.namedItem('reference').value = record.treasury_handoff_reference || '';
    const verifyBank = entry && record.payment_method === 'bank_transfer';
    const externalExecutive = verifyBank && record.single_external_bank_executive === true;
    const externalRef = form.elements.namedItem('external_exec_ref');
    externalRef.disabled = !externalExecutive;
    externalRef.required = externalExecutive;
    $('#execution-external-executive').hidden = !externalExecutive;
    $('#execution-bank-verification-text').textContent = externalExecutive
      ? 'I verified the payment and the single final executive approval in the bank portal.'
      : 'I verified the completed payment in the bank portal.';
    const confirmation = form.elements.namedItem('bank_verified');
    confirmation.disabled = !verifyBank;
    confirmation.required = verifyBank;
    $('#execution-bank-verification').hidden = !verifyBank;
    const foreign = entry && record.currency !== 'SAR';
    $('#execution-fx').hidden = !foreign;
    $('#execution-fx-approval').textContent = foreign ? [record.currency + ' ' + record.original_amount,
      'Approved SAR per unit ' + record.approved_rate,'Estimated fees SAR ' + record.fx_estimated_fee,
      'Rate tolerance ' + record.fx_rate_tol + '%','Additional fee tolerance SAR ' + record.fx_fee_tol].join(' · ') : '';
    for (const name of ['actual_rate','actual_fee']) {
      const field = form.elements.namedItem(name);
      field.disabled = !foreign;
      field.required = foreign;
    }
    $('#execution-proof-fields').hidden = !entry;
    $('#execution-return-fields').hidden = entry;
    for (const field of ['execution_date','reference','proof','reason','unpaid']) {
      const enable = ['execution_date','reference','proof'].includes(field) === entry;
      form.elements.namedItem(field).disabled = !enable;
      form.elements.namedItem(field).required = enable;
    }
    const title = entry ? 'Record Payment and Send Proof' : 'Return Payment for Reapproval';
    $('#execution-title').textContent = title;
    $('#execution-confirm').textContent = title;
    $('#execution-description').textContent = [record.reference,record.beneficiary,
      'SAR ' + record.amount_sar,record.funding_account,
      entry ? foreign ? 'Check the bank terms before paying, then attach proof after payment.' : 'Enter the date and receipt for the completed manual payment.' : record.payment_method === 'bank_transfer' ? 'Confirm the bank payment is unpaid and any active bank submission has been cancelled.' : 'Returning releases the Treasury reservation and sends the request to Finance.'].join(' · ');
    feedback('#execution-feedback','');
    dialog.showModal();
  }

  async function readProof(file) {
    if (!file || file.size>2097152) throw new Error('Attach proof up to 2 MB.');
    const ext = file.name.split('.').at(-1).toLowerCase();
    const mime = file.type || ({pdf:'application/pdf',png:'image/png',jpeg:'image/jpeg',jpg:'image/jpeg'})[ext];
    if (!mimeTypes.has(mime)) throw new Error('Choose a PDF, PNG or JPEG proof.');
    const bytes = new Uint8Array(await file.arrayBuffer());
    let binary = '';
    for (let pos = 0; pos < bytes.length; pos += 32768) binary += String.fromCharCode(...bytes.subarray(pos,pos+32768));
    return {p_proof_name:file.name,p_proof_mime:mime,p_proof_base64:btoa(binary)};
  }

  check.onclick = async () => {
    if (!task || task.kind!=='record' || task.record.currency==='SAR' || saving) return;
    const {record,company:selected} = task;
    const id = dialogId;
    const [date,rate,fee] = ['execution_date','actual_rate','actual_fee'].map(name => form.elements.namedItem(name));
    if (![date,rate,fee].every(field => field.reportValidity())) return;
    const values = [date.value,rate.value,fee.value];
    const stillCurrent = () => id === dialogId && dialog.open && [date,rate,fee].every((field,index) => field.value===values[index]);
    check.disabled = true;
    feedback('#execution-feedback','Checking payment terms…');
    try {
      await rpc('check_fx_payment',{p_company:selected.id,p_id:record.id,p_version:record.version,
        p_executed_on:date.value,p_rate:rate.value,p_fee:fee.value});
      if (stillCurrent()) feedback('#execution-feedback',
        'Quote passed the current budget, liquidity and approval checks. Checks run again when payment is recorded.');
    } catch (error) {
      if (id === dialogId && dialog.open) feedback('#execution-feedback',error.message,true);
    } finally {
      check.disabled = false;
    }
  };

  form.addEventListener('input',event => {
    if (['execution_date','actual_rate','actual_fee'].includes(event.target.name)) feedback('#execution-feedback','');
  });

  form.onsubmit = async event => {
    event.preventDefault();
    if (!task || saving) return;
    const {kind,record,company:selected} = task;
    const id = dialogId;
    const control = event.submitter;
    const fields = form.elements;
    const foreign = kind === 'record' && record.currency !== 'SAR';
    saving = true;
    control.disabled = true;
    close.disabled = true;
    feedback('#execution-feedback','');
    try {
      const params = {p_company:selected.id,p_id:record.id,p_version:record.version};
      if (kind === 'record') {
        params.p_executed_on = fields.namedItem('execution_date').value;
        params.p_reference = fields.namedItem('reference').value;
        if (record.single_external_bank_executive === true) {
          if (!fields.namedItem('bank_verified').checked) throw new Error('Verify the final executive approval in the bank.');
          params.p_external_approval_reference = fields.namedItem('external_exec_ref').value.trim();
          if (!params.p_external_approval_reference) throw new Error('Enter the final executive bank approval reference.');
        }
        if (foreign) {
          params.p_rate = fields.namedItem('actual_rate').value;
          params.p_fee = fields.namedItem('actual_fee').value;
        }
        Object.assign(params,await readProof(fields.namedItem('proof').files[0]));
      } else {
        if (!fields.namedItem('unpaid').checked) throw new Error('Confirm the request is unpaid before returning it.');
        if (record.payment_method === 'bank_transfer') {
          params.p_stage = 'execute';
          params.p_note = fields.namedItem('reason').value;
          params.p_unpaid = true;
        } else params.p_reason = fields.namedItem('reason').value;
      }
      if (id !== dialogId) return;
      const action = kind === 'record' ? record.single_external_bank_executive === true ? 'record_external_executive_payment'
        : foreign ? 'record_fx_payment' : 'record_executed_payment'
        : record.payment_method === 'bank_transfer' ? 'return_bank_to_creator' : 'return_approved_payment';
      await rpc(action,params);
      if (id !== dialogId) return;
      form.reset();
      dialog.close();
      if (company?.id === selected.id) {
        void refreshTreasury(selected);
        await open(selected,0,kind === 'record' ? 'Payment recorded and balances updated.' : record.payment_method === 'bank_transfer' ? 'Unpaid request returned to the creator.' : 'Unpaid request returned to Finance.');
      }
    } catch (error) {
      if (id === dialogId) feedback('#execution-feedback',error.message,true);
    } finally {
      saving = false;
      close.disabled = false;
      control.disabled = false;
    }
  };

  close.onclick = () => { form.reset(); dialog.close(); };
  dialog.addEventListener('cancel',event => { if (saving) event.preventDefault(); else form.reset(); });
  $('#execution-prev').onclick = () => open(company,page-1);
  $('#execution-next').onclick = () => open(company,page+1);
  return {open,proofButton,readProof};
};
