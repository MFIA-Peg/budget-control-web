window.createPrasTreasury = ({ rpc, feedback, fillSelect, execution, receipts, statement, overdraft, documents, refreshHandoff }) => {
  const $ = selector => document.querySelector(selector);
  const panel = $('#treasury-panel');
  const dialog = $('#treasury-dialog');
  const form = $('#treasury-form');
  const close = $('#treasury-close');
  const status = {pending_finance:'Pending Finance Approval',active:'Active',returned:'Returned'};
  const movements = [['local','Local Transfer'],['international','International Transfer'],['fast','Fast Transfer'],['sadad','SADAD']];
  let company;
  let request = 0;
  let dialogRequest = 0;
  let accountsPage = 0;
  let paymentsPage = 0;
  let task;
  let busy = false;

  function button(text, handler) {
    const element = document.createElement('button');
    element.type = 'button';
    element.textContent = text;
    if (['Record Receipt','Request Overdraft','Approve Opening Balance','Return'].includes(text)) element.classList.add('pras-account-maintenance');
    element.onclick = handler;
    return element;
  }

  function row(text) {
    const element = document.createElement('li');
    element.textContent = text;
    return element;
  }

  function accountRows(records) {
    return records.slice(0,25).map(account => {
      const type = account.account_type === 'cash' ? 'Cash Box' : 'Bank Account';
      const line = row([account.label,type,status[account.status],
        'Opening SAR ' + account.opening_sar,'Minimum SAR ' + account.minimum_sar,
        account.status === 'active' ? 'Available SAR ' + account.available_sar + ' · Reserved SAR ' + account.reserved_sar : '',
        Number(account.overdraft_limit_sar)>0 ? 'Overdraft Limit SAR ' + account.overdraft_limit_sar : '',
        Number(account.overdraft_used_sar)>0 ? 'Overdraft Used SAR ' + account.overdraft_used_sar : '',
        account.decision_note].filter(Boolean).join(' · ') + ' ');
      if (account.status === 'active') line.append(button('Account Statement', () => statement.open(company,account)));
      if (company.role === 'treasury' && account.status === 'active') {
        line.append(button('Record Receipt', () => receipts.record(account)));
        if (account.account_type==='bank') line.append(button('Request Overdraft',() => overdraft.requestFacility(account)));
      }
      if (company.role === 'finance' && account.status === 'pending_finance' && account.independent) {
        line.append(button('Approve Opening Balance', () => openDialog('approve', account)),
          button('Return', () => openDialog('return', account)));
      }
      return line;
    });
  }

  function paymentRows(records) {
    return records.slice(0,25).map(record => {
      const line = row([record.reference,record.purpose,record.third_party_original ? 'On behalf of ' + record.third_party_original : '',record.account_label,'Payment SAR ' + record.amount_sar,
        'Available SAR ' + record.available_sar].join(' · ') + ' ');
      line.append(documents.button(record.id,record.reference));
      if (record.actionable && record.can_approve!==false) line.append(button('Allocate', () => openDialog('allocate', record)));
      if (record.actionable && record.can_return!==false) line.append(button(record.payment_method === 'bank_transfer' ? 'Return to Creator' : 'Return to Finance', () => openDialog('return_payment', record)));
      return line;
    });
  }

  async function open(assignment, accountPage = 0, paymentPage = 0, message = '', refreshExecution = true) {
    const id = ++request;
    if (company?.id !== assignment?.id || company?.role !== assignment?.role) statement.reset();
    company = assignment;
    const nativeOnly=assignment?.nativeOnly===true;
    const treasury=assignment?.role==='treasury';
    const allocation=treasury&&(!nativeOnly||assignment.permissions?.includes('bank/upload'));
    const proof=treasury&&(!nativeOnly||assignment.permissions?.includes('bank/proof'));
    const accountsView=!nativeOnly&&(treasury||['finance','accounting'].includes(assignment?.role));
    if (refreshExecution) void execution.open(proof?assignment:null);
    receipts.selectCompany(nativeOnly?null:assignment);
    overdraft.selectCompany(nativeOnly?null:assignment);
    panel.dataset.role = assignment?.role || '';
    panel.hidden=!(accountsView||allocation||proof);
    $('#treasury-account-area').hidden=!accountsView;
    $('#treasury-new').hidden=!(accountsView&&treasury);
    $('#treasury-payment-section').hidden=!allocation;
    for (const group of ['account','payment']) {
      $('#treasury-' + group + '-list').replaceChildren();
      $('#treasury-' + group + '-prev').hidden = true;
      $('#treasury-' + group + '-next').hidden = true;
      feedback('#treasury-' + group + '-feedback', '');
    }
    if (!accountsView && !allocation) return;
    if (accountsView) feedback('#treasury-account-feedback', 'Loading accounts…');
    if (allocation) feedback('#treasury-payment-feedback', 'Loading allocation queue…');
    const filter = { p_company: assignment.id };
    const [accounts,payments] = await Promise.allSettled([
      accountsView?rpc('treasury_accounts',{...filter,p_page:accountPage}):Promise.resolve([]),
      allocation?rpc('treasury_payment_queue',{...filter,p_page:paymentPage}):Promise.resolve([])
    ]);
    if (id !== request) return;
    if (accountsView && accounts.status === 'fulfilled') {
      accountsPage = accountPage;
      $('#treasury-account-list').replaceChildren(...accountRows(accounts.value));
      $('#treasury-account-prev').hidden = accountPage === 0;
      $('#treasury-account-next').hidden = accounts.value.length <= 25;
      feedback('#treasury-account-feedback', accounts.value.length ? '' : 'No Treasury accounts for this company.');
    } else if (accountsView) feedback('#treasury-account-feedback', accounts.reason.message, true);
    if (allocation && payments.status === 'fulfilled') {
      paymentsPage = paymentPage;
      $('#treasury-payment-list').replaceChildren(...paymentRows(payments.value));
      $('#treasury-payment-prev').hidden = paymentPage === 0;
      $('#treasury-payment-next').hidden = payments.value.length <= 25;
      feedback('#treasury-payment-feedback', payments.value.length ? '' : 'No payments awaiting allocation.');
    } else if (allocation) feedback('#treasury-payment-feedback', payments.reason.message, true);
    if (message) feedback('#treasury-account-feedback', message);
  }

  function configure(field, enabled, required = enabled) {
    const input = form.elements.namedItem(field);
    input.disabled = !enabled;
    input.required = required;
  }

  function openDialog(kind, record) {
    ++dialogRequest;
    task = {kind, record, company};
    const title = {create:'Submit Opening Balance',approve:'Approve Opening Balance',return:'Return Opening Balance',allocate:'Reserve Liquidity',return_payment:record?.payment_method === 'bank_transfer' ? 'Return Payment to Creator' : 'Return Payment to Finance'}[kind];
    const create = kind === 'create';
    const allocate = kind === 'allocate';
    const returnPayment = kind === 'return_payment';
    form.reset();
    for (const field of ['definition','opening','minimum','evidence']) configure(field,create);
    if (create) {
      form.elements.namedItem('definition').disabled = true;
      form.elements.namedItem('minimum').value = '0';
    }
    configure('movement',allocate);
    configure('note',kind === 'return' || kind === 'approve' || returnPayment,kind === 'return' || returnPayment);
    if (allocate) {
      const cash = record.payment_method === 'cash';
      fillSelect(form.elements.namedItem('movement'), cash ? [['cash','Cash']] : movements,'Select movement type',cash ? 'cash' : '');
    }
    $('#treasury-create-fields').hidden = !create;
    $('#treasury-movement-label').hidden = !allocate;
    $('#treasury-note-label').hidden = kind !== 'return' && kind !== 'approve' && !returnPayment;
    $('#treasury-title').textContent = title;
    $('#treasury-confirm').textContent = title;
    $('#treasury-confirm').disabled = create;
    $('#treasury-description').textContent = create ? company.label : allocate
      ? [record.reference,record.account_label,'Requested SAR ' + record.amount_sar,
        'Available SAR ' + record.available_sar,'Partial or zero coverage is recorded as a shortfall.'].join(' · ')
      : returnPayment ? record.reference + (record.payment_method === 'bank_transfer' ? ' · The budget reservation will be released.' : ' · The budget reservation stays in place.')
      : [record.label,'Opening SAR ' + record.opening_sar,'Minimum SAR ' + record.minimum_sar,'Evidence: ' + record.evidence_reference].join(' · ');
    feedback('#treasury-feedback', '');
    dialog.showModal();
    if (create) void loadOpeningAccounts(dialogRequest,company.id);
  }

  async function loadOpeningAccounts(id,companyId) {
    const select = form.elements.namedItem('definition');
    const confirm = $('#treasury-confirm');
    fillSelect(select,[],'Loading defined accounts…');
    confirm.disabled = true;
    try {
      const accounts = await rpc('pending_opening_accounts',{p_company:companyId});
      if (id!==dialogRequest || !dialog.open) return;
      fillSelect(select,accounts.map(account=>[account.id,account.label+' · '+(account.account_type==='cash' ? 'Cash Box' : 'Bank Account')]),
        'Select a defined account');
      select.disabled = confirm.disabled = accounts.length===0;
      if (!accounts.length) feedback('#treasury-feedback','Define an account in System Administration before submitting its opening balance.');
    } catch (error) {
      if (id===dialogRequest && dialog.open) feedback('#treasury-feedback',error.message,true);
    }
  }

  form.onsubmit = async event => {
    event.preventDefault();
    if (!task || busy) return;
    const id = dialogRequest;
    const {kind,record,company: selected} = task;
    const value = name => form.elements.namedItem(name).value;
    const button = event.submitter;
    const payload = {p_company:selected.id};
    let action, message;
    if (kind === 'create') {
      action = 'submit_treasury_opening_balance';
      Object.assign(payload,{p_id:value('definition'),
        p_opening:value('opening'),p_minimum:value('minimum'),p_evidence:value('evidence')});
      message = 'Opening balance sent to Finance.';
    } else if (kind === 'allocate') {
      action = 'allocate_payment';
      Object.assign(payload,{p_id:record.id,p_version:record.version,p_movement:value('movement')});
    } else if (kind === 'return_payment') {
      const bankPayment = record.payment_method === 'bank_transfer';
      action = bankPayment ? 'return_bank_to_creator' : 'return_treasury_payment';
      Object.assign(payload,{p_id:record.id,p_version:record.version});
      Object.assign(payload,bankPayment ? {p_stage:'allocation',p_note:value('note'),p_unpaid:true} : {p_reason:value('note')});
      message = bankPayment ? 'Payment returned to the creator.' : 'Payment returned to Finance.';
    } else {
      action = 'decide_treasury_account';
      Object.assign(payload,{p_id:record.id,p_approve:kind === 'approve',p_note:value('note')});
      message = kind === 'approve' ? 'Opening balance approved.' : 'Opening balance returned.';
    }
    busy = true;
    close.disabled = true;
    button.disabled = true;
    feedback('#treasury-feedback', '');
    try {
      if (id !== dialogRequest) return;
      const result = await rpc(action,payload);
      if (id !== dialogRequest) return;
      dialog.close();
      form.reset();
      if (kind === 'allocate') {
        const next = record.executive_approval_required === false ? 'Finance final approval recorded.' : 'Awaiting Executive approval.';
        message = 'Reserved SAR ' + result + ' of ' + record.amount_sar + '. ' + next;
        if (Number(result)<Number(record.amount_sar)) message += ' Liquidity shortfall recorded.';
      }
      if (company?.id === selected.id && company.role === selected.role) {
        if (kind === 'allocate') {
          await Promise.all([open(selected,0,0,message),refreshHandoff(selected)]);
        } else {
          await open(selected,0,0,message);
        }
      }
    } catch (error) {
      if (id === dialogRequest) feedback('#treasury-feedback',error.message,true);
    } finally {
      busy = false;
      close.disabled = false;
      button.disabled = false;
    }
  };

  $('#treasury-new').onclick = () => openDialog('create');
  $('#treasury-account-prev').onclick = () => open(company,accountsPage-1,paymentsPage);
  $('#treasury-account-next').onclick = () => open(company,accountsPage+1,paymentsPage);
  $('#treasury-payment-prev').onclick = () => open(company,accountsPage,paymentsPage-1);
  $('#treasury-payment-next').onclick = () => open(company,accountsPage,paymentsPage+1);
  close.onclick = () => { form.reset(); dialog.close(); };
  dialog.addEventListener('cancel',event => { if (busy) event.preventDefault(); else form.reset(); });

  function reset() {
    ++dialogRequest;
    task = undefined;
    form.reset();
    $('#treasury-description').textContent = '';
    feedback('#treasury-feedback','');
    if (dialog.open) dialog.close();
    void open(null);
  }

  return { open, reset };
};
