window.createPrasPaymentBackup = ({rpc, feedback, documents}) => {
  const $ = id => document.getElementById('payment-backup-' + id);
  const panel = $('panel');
  const company = $('company');
  const rows = $('rows');
  const dialog = $('dialog');
  const form = $('form');
  const history = $('history');
  const stages = {
    draft:'Requester · Draft',withdrawn:'Requester · Withdrawn',
    returned:'Requester · Returned',pending_finance:'Finance Review',finance_funding:'Finance Funding Selection',pending_treasury:'Treasury Allocation',
    pending_executive:'First Executive Approval',pending_executive_second:'Second Executive Approval',approved:'Treasury Execution'
  };
  const actions = {
    submit_request:'Submit to Finance',approve_finance:'Approve and Send to Treasury',return_finance:'Return to Requester',
    allocate_treasury:'Allocate Funds',return_treasury:'Return to Finance',
    approve_executive:'Approve Executive Step',return_executive:'Return to Finance',
    record_execution:'Record Manual Payment',return_execution:'Return Unpaid to Finance'
  };
  const choices = {
    draft:['submit_request'],returned:['submit_request'],withdrawn:['submit_request'],
    pending_finance:['approve_finance','return_finance'],finance_funding:['approve_finance'],pending_treasury:['allocate_treasury','return_treasury'],
    pending_executive:['approve_executive','return_executive'],pending_executive_second:['approve_executive','return_executive'],
    approved:['record_execution','return_execution']
  };
  let generation = 0, resultId = 0, historyId=0, page = 0, current, busy = false, selected=false;
  const option = (value, label) => new Option(label, value);
  const label = e => feedback('#' + $('feedback').id, e, true);
  const formMessage = (msg, error = false) => feedback('#' + $('form-feedback').id, msg, error);
  const reportMessage = (msg, error = false) => feedback('#' + $('feedback').id, msg, error);

  function reset() {
    generation++;
    resultId++;historyId++;
    page = 0;
    panel.hidden = true;
    company.replaceChildren();
    rows.replaceChildren();
    history.replaceChildren();
    form.reset();
    current = undefined;
    if (dialog.open) dialog.close();
    reportMessage('');
  }

  function updateForm() {
    const action = form.elements.action.value;
    const toggle = (id, input, enabled) => {
      $(id).hidden = !enabled;
      form.elements[input].disabled = !enabled;
      form.elements[input].required = enabled;
    };
    toggle('funding-field', 'account', action === 'approve_finance');
    toggle('movement-field', 'movement', action === 'allocate_treasury');
    $('proof-fields').hidden = action !== 'record_execution';
    for (const field of ['date','reference','proof']) {
      form.elements[field].disabled = action !== 'record_execution';
      form.elements[field].required = action === 'record_execution';
    }
    toggle('unpaid-field', 'unpaid', action === 'return_execution');
    $('save').disabled = busy || (action === 'approve_finance' && !current?.funding_accounts?.length);
    formMessage($('save').disabled && !busy ? 'No approved matching funding account is available. You can still return this request.' : '');
  }

  async function loadHistory(targetCompany = company.value, activeGeneration = generation) {
    if(!selected||panel.hidden||!targetCompany)return;
    const ticket=++historyId;
    const results = await rpc('payment_backup_history',{p_company:targetCompany,p_id:null});
    if (activeGeneration !== generation || ticket!==historyId || !selected || company.value !== targetCompany) return;
    history.replaceChildren();
    for (const result of results) {
      const who = result.prior_user || result.prior_role.replaceAll('_',' ');
      const line = document.createElement('li');
      const time = new Date(result.occurred_at).toLocaleString('en-SA',{timeZone:'Asia/Riyadh'});
      line.textContent = time + ' (Riyadh) · ' + (result.reference ? result.reference + ' · ' : '') + result.actor + ' on behalf of ' + who + ' · ' +
        (actions[result.action_code] || result.action_code) + ': ' + result.reason;
      history.append(line);
    }
    $('history-panel').hidden = !history.children.length;
  }

  function open(entry) {
    current = entry;
    form.reset();
    $('record').textContent = [entry.reference || 'Unsubmitted draft', stages[entry.stage], entry.purpose].join(' · ');
    const details = [['Amount',entry.amount + ' ' + entry.currency],['Beneficiary',entry.beneficiary],
      ['Department',entry.department],['Project',entry.project ?? entry.project_name],['Due Date',entry.due_date],['Paying Bank or Cash Box',entry.current_funding_account],
      ['Destination',entry.destination_bank && entry.destination_bank + (entry.destination_last_four ? ' •••• ' + entry.destination_last_four : '')]];
    $('record-details').replaceChildren(...details.filter(([,value]) => value).map(([key,value]) => {
      const line = document.createElement('li');
      line.textContent = key + ': ' + value;
      return line;
    }));
    form.elements.action.replaceChildren(...choices[entry.stage].map(action => option(action,entry.stage === 'finance_funding' ? 'Select Paying Account' : actions[action])));
    form.elements.account.replaceChildren(option('','Select an approved funding account'),
      ...(entry.funding_accounts || []).map(account => option(account.id,account.label)));
    const movement = entry.payment_method === 'cash' ? [['cash','Cash']] :
      [['local','Local Bank Transfer'],['international','International Bank Transfer'],['fast','Instant Bank Transfer'],['sadad','SADAD']];
    form.elements.movement.replaceChildren(...movement.map(([id, name]) => option(id,name)));
    updateForm();
    dialog.showModal();
  }

  async function refresh(targetPage = page, preserveResult = false) {
    const id = generation, request = ++resultId, selectedCompany = company.value;
    if (!selected || !selectedCompany || panel.hidden) return;
    if (!preserveResult) {
      rows.replaceChildren();
      reportMessage('Loading…');
    }
    try {
      const result = await rpc('payment_backup_queue',{p_company:selectedCompany,p_page:targetPage});
      if (id !== generation || request !== resultId || selectedCompany !== company.value) return;
      if (!result.length && targetPage > 0) return refresh(targetPage - 1, preserveResult);
      page = targetPage;
      rows.replaceChildren();
      for (const entry of result.slice(0,25)) {
        if (!choices[entry.stage]) continue;
        const row = document.createElement('tr');
        for (const value of [entry.reference || 'Unsubmitted draft',entry.requester || 'Unavailable',
          entry.purpose,entry.amount + ' ' + entry.currency,stages[entry.stage]]) {
          const cell = document.createElement('td');
          cell.textContent = value;
          row.append(cell);
        }
        const cell = row.insertCell();
        const button = document.createElement('button');
        button.type = 'button';
        button.textContent = 'Act on Behalf';
        button.onclick = () => open(entry);
        cell.append(button);
        if (['pending_finance','finance_funding','pending_treasury','pending_executive','pending_executive_second','approved'].includes(entry.stage)) {
          cell.append(documents.button(entry.id,entry.reference));
        }
        rows.append(row);
      }
      $('table').hidden = !rows.children.length;
      $('prev').hidden = page === 0;
      $('next').hidden = result.length < 26;
      if (!preserveResult) reportMessage(rows.children.length ? '' : 'No eligible payment steps in this company.');
    } catch (error) {
      if (id === generation && request === resultId) label(error.message);
    }
  }

  async function initialize() {
    const id = generation;
    let options;
    try {
      options = await rpc('payment_backup_companies');
    } catch {
      return; // Frontend may be deployed before the database; do not disturb normal PRAS operations.
    }
    if (id !== generation || !options.length) return;
    company.replaceChildren(...options.map(item => option(item.id,item.label)));
    panel.hidden = false;
    if(selected){void refresh(0);void loadHistory().catch(() => {});}
  }
  window.addEventListener('pras-operating-scope',event=>{
    const next=event.detail.scope==='reports/backup';
    if(next===selected)return;
    selected=next;
    if(next&&!panel.hidden){void refresh(0);void loadHistory().catch(()=>{});}
    else {++resultId;++historyId;}
  });

  form.elements.action.onchange = updateForm;
  $('cancel').onclick = () => dialog.close();
  $('prev').onclick = () => { if (page > 0) void refresh(page - 1); };
  $('next').onclick = () => { void refresh(page + 1); };
  $('refresh').onclick = () => { void refresh(); void loadHistory().catch(() => {}); };
  company.onchange = () => {
    $('history-panel').hidden = true;
    history.replaceChildren();
    if (dialog.open) dialog.close();
    void refresh(0);
    void loadHistory().catch(() => {});
  };
  dialog.addEventListener('cancel', event => { if (busy) event.preventDefault(); });

  async function encodeProof(file) {
    if (!file || !['application/pdf','image/png','image/jpeg'].includes(file.type) || file.size < 1 || file.size > 2*1024*1024) {
      throw new Error('Select a PDF, PNG or JPEG proof up to 2 MB.');
    }
    return new Promise((resolve,reject) => {
      const reader = new FileReader();
      reader.onerror = () => reject(new Error('Could not read the payment proof.'));
      reader.onload = () => resolve(String(reader.result).split(',')[1]);
      reader.readAsDataURL(file);
    });
  }

  form.addEventListener('submit', async event => {
    event.preventDefault();
    if (busy || !current) return;
    const entry = current, id = generation, targetCompany = company.value;
    const inputs = form.elements;
    const action = inputs.action.value, reason = inputs.reason.value.trim();
    if (!reason) return formMessage('Enter the reason for acting on behalf.', true);
    busy = true;
    $('save').disabled = $('cancel').disabled = true;
    formMessage('Verifying your identity and saving…');
    try {
      let details = {};
      if (action === 'approve_finance') details = {account:inputs.account.value};
      else if (action === 'allocate_treasury') details = {movement:inputs.movement.value};
      else if (action === 'return_execution') details = {unpaid:inputs.unpaid.checked};
      else if (action === 'record_execution') {
        const file = inputs.proof.files[0];
        const proofBase64 = await encodeProof(file);
        details = {date:inputs.date.value,reference:inputs.reference.value.trim(),
          proof_name:file.name,proof_mime:file.type,proof_base64:proofBase64};
      }
      if (id !== generation || company.value !== targetCompany) return;
      if (id !== generation || company.value !== targetCompany) return;
      await rpc('payment_backup_act',{p_company:targetCompany,p_id:entry.id,p_version:entry.version,
        p_action:action,p_reason:reason,p_data:details});
      if (id !== generation || company.value !== targetCompany) return;
      dialog.close();
      reportMessage('Step completed and recorded under your name as an action on behalf of the assigned role.');
      await Promise.allSettled([refresh(page,true),loadHistory(targetCompany,id)]);
    } catch (error) {
      if (id === generation && company.value === targetCompany) formMessage(error.message,true);
    } finally {
      busy = false;
      $('cancel').disabled = false;
      $('save').disabled = false;
    }
  });
  return {initialize,reset};
};
