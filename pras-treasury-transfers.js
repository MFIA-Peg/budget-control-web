window.createPrasTreasuryTransfers = ({rpc,feedback,fillSelect,confirmReviewIdentity,refreshTreasury}) => {
  const $ = selector => document.querySelector(selector);
  const panel = $('#internal-transfers');
  const dialog = $('#transfer-dialog');
  const form = $('#transfer-form');
  const create = $('#transfer-new');
  const view = $('#transfer-view');
  const confirm = $('#transfer-submit');
  const close = $('#transfer-close');
  const prev = $('#transfer-prev');
  const next = $('#transfer-next');
  const list = $('#transfer-list');
  const status = '#transfer-feedback';
  const notice = '#transfer-dialog-feedback';
  const roles = ['treasury','finance','executive_first','executive_second'];
  const labels = {
    pending_finance:'Pending Finance Approval',pending_executive_first:'Pending Executive Approval 1',
    pending_executive_second:'Pending Executive Approval 2',approved:'Approved for Execution',returned:'Returned',executed:'Executed'
  };
  let company, task, page = 0, request = 0, dialogVersion = 0, saving = false;

  function button(label, handler) {
    const control = document.createElement('button');
    control.type = 'button';
    control.textContent = label;
    control.onclick = handler;
    return control;
  }

  function description(row) {
    const route = row.source_company ? row.source_company + ' → ' + row.receiving_company : row.source + ' → ' + row.destination;
    return [route,'SAR ' + row.amount_sar,row.purpose].join(' · ');
  }

  function render(row) {
    const li = document.createElement('li');
    const receipt = {approved:'Receipt approved',pending_finance:'Receipt pending Finance approval',returned:'Receipt returned'}[row.receipt_status];
    li.textContent = [row.record_number,description(row),labels[row.status],receipt,row.executed_on,row.execution_reference,row.return_reason].filter(Boolean).join(' · ') + ' ';
    if (row.actionable) {
      const treasury = company.role === 'treasury';
      li.append(button(treasury ? 'Record Execution' : 'Approve',() => show(treasury ? 'execute' : 'approve',row)),
        button('Return',() => show('return',row)));
    }
    if (row.can_receive) li.append(button('Record Incoming Receipt',() => show('receive',row)));
    return li;
  }

  function clearRows() {
    list.replaceChildren();
    prev.hidden = true;
    next.hidden = true;
  }

  async function load(target = 0, message = '') {
    if (!company || !panel.open) return;
    const id = ++request;
    clearRows();
    feedback(status,'Loading internal transfers…');
    try {
      const rows = await rpc(view.value === 'intercompany' ? 'intercompany_transfers' : 'transfers',{p_company:company.id,p_page:target});
      if (id !== request) return;
      page = target;
      list.replaceChildren(...rows.slice(0,25).map(render));
      prev.hidden = target === 0;
      next.hidden = rows.length <= 25;
      feedback(status,message || (rows.length ? '' : 'No transfers of this type for this company.'));
    } catch (error) {
      if (id === request) feedback(status,error.message,true);
    }
  }

  function dismiss() {
    ++dialogVersion;
    task = undefined;
    form.reset();
    for (const name of ['source','destination']) form.elements.namedItem(name).replaceChildren();
    feedback(notice,'');
    if (dialog.open) dialog.close();
  }

  async function show(kind,row) {
    if (!company || saving) return;
    dismiss();
    const version = dialogVersion;
    const entry = kind === 'submit';
    const receiving = kind === 'receive';
    const intercompany = view.value === 'intercompany';
    const external = entry && intercompany;
    const dated = kind === 'execute' || receiving;
    const note = kind === 'execute' || kind === 'return';
    const title = {submit:'New Internal Transfer',execute:'Record Transfer Execution',approve:'Approve Transfer',return:'Return Transfer',receive:'Record Incoming Receipt'}[kind];
    $('#transfer-title').textContent = title;
    confirm.textContent = entry || receiving ? 'Send to Finance' : title;
    confirm.disabled = entry || receiving;
    $('#transfer-description').textContent = entry ? '' : description(row);
    $('#transfer-entry').hidden = !(entry || receiving);
    $('#transfer-source-label').textContent = receiving ? 'Receiving Account' : 'Source Account';
    $('#transfer-destination-account').hidden = !entry || external;
    $('#transfer-destination-company').hidden = !external;
    $('#transfer-amount').hidden = !entry;
    $('#transfer-purpose').hidden = !entry;
    $('#transfer-date-label').textContent = receiving ? 'Receipt Date' : 'Execution Date';
    $('#transfer-date').hidden = !dated;
    $('#transfer-note').hidden = !note;
    $('#transfer-note-label').textContent = dated ? 'Execution Reference' : 'Return Reason';
    form.elements.namedItem('note').maxLength = dated ? 120 : 500;
    for (const [fields,enabled] of [[['source'],entry || receiving],[['destination'],entry && !external],
      [['company_code'],external],[['amount','purpose'],entry],[['date'],dated],[['note'],note]]) {
      for (const name of fields) {
        const field = form.elements.namedItem(name);
        field.disabled = !enabled;
        field.required = enabled;
      }
    }
    task = {kind,intercompany,assignment:company,id:entry ? crypto.randomUUID() : row.id,receipt:receiving ? crypto.randomUUID() : null};
    dialog.showModal();
    if (!entry && !receiving) return;
    feedback(notice,'Loading active accounts…');
    try {
      const accounts = await rpc('transfer_accounts',{p_company:company.id});
      if (version !== dialogVersion) return;
      const options = accounts.map(account => [account.id,account.label]);
      for (const name of ['source','destination']) fillSelect(form.elements.namedItem(name),options,'Select account','');
      const required = intercompany || receiving ? 1 : 2;
      confirm.disabled = options.length<required;
      feedback(notice,confirm.disabled ? 'The company has too few active accounts for this action.' : '');
    } catch (error) {
      if (version === dialogVersion) feedback(notice,error.message,true);
    }
  }

  function selectCompany(assignment) {
    const selected = roles.includes(assignment?.role) ? assignment : undefined;
    if (selected?.id === company?.id && selected?.role === company?.role) return;
    ++request;
    dismiss();
    company = selected;
    clearRows();
    feedback(status,'');
    panel.hidden = !company;
    create.hidden = company?.role !== 'treasury';
    if (!company) panel.open = false;
    if (company && panel.open) void load();
  }

  form.onsubmit = async event => {
    event.preventDefault();
    if (!task || saving || confirm.disabled) return;
    const {kind,intercompany,assignment,id,receipt} = task;
    const version = dialogVersion;
    const value = name => form.elements.namedItem(name).value;
    const entry = kind === 'submit';
    if (entry && !intercompany && value('source') === value('destination')) {
      feedback(notice,'Choose different source and destination accounts.',true);
      return;
    }
    const params = {p_company:assignment.id};
    let endpoint = 'act_transfer';
    if (entry) {
      endpoint = intercompany ? 'submit_intercompany_transfer' : 'submit_transfer';
      Object.assign(params,{p_id:id,p_source:value('source'),p_amount:value('amount'),p_purpose:value('purpose')});
      if (intercompany) params.p_destination_code = value('company_code');
      else params.p_destination = value('destination');
    } else if (kind === 'receive') {
      endpoint = 'receive_intercompany_transfer';
      Object.assign(params,{p_transfer:id,p_receipt:receipt,p_account:value('source'),p_on:value('date')});
    } else Object.assign(params,{p_id:id,p_action:kind,p_note:value('note') || null,p_on:value('date') || null});
    saving = true;
    confirm.disabled = true;
    close.disabled = true;
    feedback(notice,'');
    try {
      await confirmReviewIdentity(value('code'));
      if (version !== dialogVersion) return;
      await rpc(endpoint,params);
      if (version !== dialogVersion) return;
      dismiss();
      if (kind === 'execute') void refreshTreasury(assignment);
      const executed = intercompany ? 'Outgoing transfer recorded. The receiving company can now record its receipt.' : 'Transfer recorded and both balances updated.';
      const message = {submit:'Transfer sent to Finance.',execute:executed,return:'Transfer returned.',
        approve:'Approval recorded.',receive:'Incoming receipt sent to the receiving company Finance queue.'}[kind];
      await load(0,message);
    } catch (error) {
      if (version === dialogVersion) feedback(notice,error.message,true);
    } finally {
      if (version === dialogVersion) form.elements.namedItem('code').value = '';
      close.disabled = false;
      confirm.disabled = false;
      saving = false;
    }
  };

  view.onchange = () => { dismiss(); return load(); };
  create.onclick = () => show('submit');
  close.onclick = dismiss;
  $('#transfer-refresh').onclick = () => load();
  prev.onclick = () => load(page-1);
  next.onclick = () => load(page+1);
  panel.addEventListener('toggle',() => { if (panel.open) void load(); });
  dialog.addEventListener('cancel',event => { event.preventDefault(); if (!saving) dismiss(); });
  return {selectCompany};
};
