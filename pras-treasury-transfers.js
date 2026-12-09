window.createPrasTreasuryTransfers = ({rpc,feedback,fillSelect,confirmReviewIdentity,refreshTreasury}) => {
  const $ = selector => document.querySelector(selector);
  const panel = $('#internal-transfers');
  const dialog = $('#transfer-dialog');
  const form = $('#transfer-form');
  const create = $('#transfer-new');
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
    return [row.source + ' → ' + row.destination,'SAR ' + row.amount_sar,row.purpose].join(' · ');
  }

  function render(row) {
    const li = document.createElement('li');
    li.textContent = [row.record_number,description(row),labels[row.status],row.executed_on,row.execution_reference,row.return_reason].filter(Boolean).join(' · ') + ' ';
    if (row.actionable) {
      const treasury = company.role === 'treasury';
      li.append(button(treasury ? 'Record Execution' : 'Approve',() => show(treasury ? 'execute' : 'approve',row)),
        button('Return',() => show('return',row)));
    }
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
      const rows = await rpc('transfers',{p_company:company.id,p_page:target});
      if (id !== request) return;
      page = target;
      list.replaceChildren(...rows.slice(0,25).map(render));
      prev.hidden = target === 0;
      next.hidden = rows.length <= 25;
      feedback(status,message || (rows.length ? '' : 'No internal transfers for this company.'));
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
    const dated = kind === 'execute';
    const note = dated || kind === 'return';
    const title = {submit:'New Internal Transfer',execute:'Record Transfer Execution',approve:'Approve Transfer',return:'Return Transfer'}[kind];
    $('#transfer-title').textContent = title;
    confirm.textContent = entry ? 'Send to Finance' : title;
    confirm.disabled = entry;
    $('#transfer-description').textContent = entry ? '' : description(row);
    $('#transfer-entry').hidden = !entry;
    $('#transfer-date').hidden = !dated;
    $('#transfer-note').hidden = !note;
    $('#transfer-note-label').textContent = dated ? 'Execution Reference' : 'Return Reason';
    form.elements.namedItem('note').maxLength = dated ? 120 : 500;
    for (const [fields,enabled] of [[['source','destination','amount','purpose'],entry],[['date'],dated],[['note'],note]]) {
      for (const name of fields) {
        const field = form.elements.namedItem(name);
        field.disabled = !enabled;
        field.required = enabled;
      }
    }
    task = {kind,assignment:company,id:entry ? crypto.randomUUID() : row.id};
    dialog.showModal();
    if (!entry) return;
    feedback(notice,'Loading active accounts…');
    try {
      const accounts = await rpc('transfer_accounts',{p_company:company.id});
      if (version !== dialogVersion) return;
      const options = accounts.map(account => [account.id,account.label]);
      for (const name of ['source','destination']) fillSelect(form.elements.namedItem(name),options,'Select account','');
      confirm.disabled = options.length<2;
      feedback(notice,confirm.disabled ? 'At least two active accounts are required.' : '');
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
    const {kind,assignment,id} = task;
    const version = dialogVersion;
    const value = name => form.elements.namedItem(name).value;
    const entry = kind === 'submit';
    if (entry && value('source') === value('destination')) {
      feedback(notice,'Choose different source and destination accounts.',true);
      return;
    }
    const params = {p_company:assignment.id,p_id:id};
    if (entry) Object.assign(params,{p_source:value('source'),p_destination:value('destination'),p_amount:value('amount'),p_purpose:value('purpose')});
    else Object.assign(params,{p_action:kind,p_note:value('note') || null,p_on:value('date') || null});
    saving = true;
    confirm.disabled = true;
    close.disabled = true;
    feedback(notice,'');
    try {
      await confirmReviewIdentity(value('code'));
      if (version !== dialogVersion) return;
      await rpc(entry ? 'submit_transfer' : 'act_transfer',params);
      if (version !== dialogVersion) return;
      dismiss();
      if (kind === 'execute') void refreshTreasury(assignment);
      await load(0,entry ? 'Transfer sent to Finance.' : kind === 'execute' ? 'Transfer recorded and both balances updated.' : kind === 'return' ? 'Transfer returned.' : 'Approval recorded.');
    } catch (error) {
      if (version === dialogVersion) feedback(notice,error.message,true);
    } finally {
      if (version === dialogVersion) form.elements.namedItem('code').value = '';
      close.disabled = false;
      confirm.disabled = false;
      saving = false;
    }
  };

  create.onclick = () => show('submit');
  close.onclick = dismiss;
  $('#transfer-refresh').onclick = () => load();
  prev.onclick = () => load(page-1);
  next.onclick = () => load(page+1);
  panel.addEventListener('toggle',() => { if (panel.open) void load(); });
  dialog.addEventListener('cancel',event => { event.preventDefault(); if (!saving) dismiss(); });
  return {selectCompany};
};
