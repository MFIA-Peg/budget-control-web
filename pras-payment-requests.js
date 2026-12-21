window.createPrasPaymentRequests = ({ rpc, feedback, fillSelect, loadWorkspace, documents }) => {
  const $ = selector => document.querySelector(selector);
  const nativeBudget = window.createPrasNativeBudgetAdmin?.({rpc,feedback,fillSelect});
  const policy = $('#payment-policy-form');
  const policySave = policy.querySelector('[type=submit]');
  const dialog = $('#payment-request-dialog');
  const decision = $('#payment-request-form');
  const dismiss = $('#payment-request-close');
  const status = {
    draft: 'Draft', pending_manager: 'Pending Manager Review', pending_finance: 'Pending Finance Review', withdrawn: 'Withdrawn',
    returned: 'Returned to Requester', pending_treasury: 'Pending Treasury Allocation', pending_executive: 'Pending Executive Approval 1',
    pending_executive_second: 'Pending Executive Approval 2', approved: 'Approved', paid: 'Paid'
  };
  let workspace;
  let company;
  let goal;
  let queueRequest = 0;
  let dialogRequest = 0;
  let queuePage = 0;
  let decisionBusy = false;
  let policyBusy = false;
  let policyRequest = 0;
  let currentPolicy = null;

  function button(text, action) {
    const element = document.createElement('button');
    element.type = 'button';
    element.textContent = text;
    element.onclick = action;
    return element;
  }

  function statusLabel(code, executiveRequired) {
    if (executiveRequired === false && code === 'pending_treasury') return 'Finance Approved · Pending Treasury Allocation';
    if (executiveRequired === false && code === 'approved') return 'Approved by Finance';
    return status[code] || status.draft;
  }

  function updateBudgetSelectors(data) {
    workspace = data;
    const companies = data.companies.map(item => [item.id, item.code + ' · ' + item.name]);
    const policyCompany = policy.elements.company;
    fillSelect(policyCompany, companies, 'Select company',
      policyCompany.value || (companies.length === 1 ? companies[0][0] : ''));
    void loadPolicy();
  }

  function setFinanceBudgetCompanies(values) {
    const panel=$('#payment-budget');
    panel.hidden=!values.length;
    if(values.length)nativeBudget?.setCompanies(values);
    else nativeBudget?.reset();
  }

  function showPolicy() {
    const current = workspace?.companies.find(item => item.id === policy.elements.company.value);
    for(const option of policy.elements.mode.querySelectorAll('[value^="external_one"]')) option.hidden = option.disabled = current?.code !== 'PEG';
    policy.elements.mode.disabled = !current || !currentPolicy || policyBusy;
    policySave.disabled = policy.elements.mode.disabled;
    policy.elements.mode.value = currentPolicy || '';
  }

  async function loadPolicy() {
    const id = ++policyRequest;
    const companyId = policy.elements.company.value;
    currentPolicy = null;
    feedback('#payment-policy-feedback', '');
    showPolicy();
    if (!companyId) return;
    try {
      const mode = await rpc('payment_approval_mode', {p_company: companyId});
      if (id === policyRequest) currentPolicy = mode;
    } catch (error) {
      if (id === policyRequest) feedback('#payment-policy-feedback', error.message, true);
    } finally {
      if (id === policyRequest) showPolicy();
    }
  }

  policy.elements.company.onchange = loadPolicy;

  policy.onsubmit = async event => {
    event.preventDefault();
    const selected = workspace?.companies.find(item => item.id === policy.elements.company.value);
    if (!selected || !currentPolicy || policyBusy) return;
    const id = policyRequest;
    const mode = policy.elements.mode.value;
    const expected = currentPolicy;
    policyBusy = true;
    policy.elements.mode.disabled = true;
    policySave.disabled = true;
    feedback('#payment-policy-feedback', '');
    try {
      const changed = await rpc('set_payment_approval_mode', {
        p_company: selected.id, p_mode: mode, p_expected: expected
      });
      if (id !== policyRequest) return;
      currentPolicy = mode;
      feedback('#payment-policy-feedback', changed ? 'Approval workflow saved.' : 'Approval workflow is already set.');
      if (company?.id === selected.id && company.role === 'finance') await openQueue(company);
    } catch (error) {
      if (id === policyRequest) feedback('#payment-policy-feedback', error.message, true);
    } finally {
      policyBusy = false;
      showPolicy();
    }
  };

  function executiveRole(role) {
    return role === 'executive_first' || role === 'executive_second';
  }

  async function openQueue(assignment, page = 0, message = '') {
    const id = ++queueRequest;
    company = assignment;
    const panel = $('#payment-finance-queue');
    const rows = $('#payment-finance-list');
    const executive = executiveRole(assignment?.role);
    rows.replaceChildren();
    $('#payment-finance-prev').hidden = true;
    $('#payment-finance-next').hidden = true;
    panel.dataset.reviewStage = executive ? 'final' : 'initial';
    panel.hidden = !executive && assignment?.role !== 'finance';
    if (panel.hidden) return;
    $('#payment-finance-heading').textContent = executive
      ? 'Payment Executive Approval ' + (assignment.role === 'executive_first' ? '1' : '2') : 'Initial Finance Approval';
    feedback('#payment-finance-feedback', 'Loading payment requests…');
    try {
      const records = await rpc(executive ? 'payment_executive_queue' : 'payment_finance_queue',
        { [executive ? 'p_company' : 'p_company_id']: assignment.id, p_page: page });
      if (id !== queueRequest) return;
      queuePage = page;
      for (const record of records.slice(0, 25)) {
        const line = document.createElement('li');
        const destination = record.payment_method === 'cash' ? 'Cash' : record.bank_name + ' · Ending ' + record.last_four;
        const detail = executive
          ? [record.funding_account, 'Reserved SAR ' + record.covered_sar,
            Number(record.shortfall_sar) > 0 ? 'Shortfall SAR ' + record.shortfall_sar : '',
            record.first_approver ? 'First approver: ' + record.first_approver : '',
            record.review_note ? 'Previous note: ' + record.review_note : '',
            record.destination_blocked ? 'Payment details require correction' : '']
          : [destination, record.funding_note];
        line.textContent=[record.reference,record.beneficiary].filter(Boolean).join(' · ')+' ';
        if(!executive&&record.registration_proof_pending===true){
          const warning=document.createElement('strong');warning.style.color='#b91c1c';warning.textContent='Beneficiary not approved for bank upload — ownership certificate missing';line.append(warning,' · ');
        }else line.append('· ');
        line.append([record.purpose, record.department, record.project ?? record.project_name, record.due_date,
          'SAR ' + record.amount_sar, record.currency !== 'SAR' ? record.currency + ' ' + record.original_amount + ' · Estimated fees SAR ' + record.fx_estimated_fee : '', ...detail,
          !executive && record.executive_approval_required === false ? 'Final Finance approval' : ''].filter(Boolean).join(' · ') + ' ');
        if (record.actionable && executive) {
          if (!record.destination_blocked && record.can_approve!==false) line.append(button('Approve', () => openDecision('exec_approve', record)));
          if (record.can_return!==false) line.append(button('Return to Finance', () => openDecision('exec_return', record)));
        } else if (record.actionable) {
          const legacyApproval = record.finance_status === 'pending_treasury';
          if (record.can_approve!==false) line.append(button(legacyApproval ? 'Select Funding Account' : record.executive_approval_required === false ? 'Approve and Send to Treasury' : 'Approve to Treasury', () => openDecision('approve', record)));
          if (!legacyApproval && record.can_return!==false) line.append(button('Reject and Return', () => openDecision('return', record)));
        }
        line.append(documents.button(record.id,record.reference));
        rows.append(line);
      }
      $('#payment-finance-prev').hidden = page === 0;
      $('#payment-finance-next').hidden = records.length <= 25;
      feedback('#payment-finance-feedback', message || (records.length ? '' : 'No payments awaiting your review.'));
    } catch (error) {
      if (id === queueRequest) feedback('#payment-finance-feedback', error.message, true);
    }
  }

  function renderAction(cell, record) {
    if (record.can_withdraw) cell.append(button('Withdraw', () => openDecision('withdraw', record)));
    if ((record.can_submit ?? record.editable) && record.payment_method && !record.payment_warning && (record.currency === 'SAR' || record.payment_method === 'bank_transfer')) {
      cell.append(button('Submit to Manager', () => openDecision('submit', record)));
    }
  }

  async function loadFundingOptions(record, id) {
    const select = decision.elements.funding;
    const confirm = $('#payment-request-confirm');
    select.disabled = true;
    confirm.disabled = true;
    fillSelect(select, [], 'Loading approved accounts…');
    try {
      const bank = record.payment_method==='bank_transfer';
      const [rows,operators] = await Promise.all([
        record.native_request ? rpc('native_bank_funding_options',{p_company:company.id,p_id:record.id}) :
          rpc('payment_funding_options',{p_company:company.id,p_method:record.payment_method}),
        bank ? rpc('bank_dispatch_choices',{p_company:company.id,p_id:record.id}) : []
      ]);
      if (id !== dialogRequest || !dialog.open) return;
      fillSelect(select, rows.map(item => [item.id, item.label]), 'Select approved account');
      select.disabled = !rows.length;
      fillSelect(decision.elements.bank_operator,operators.map(item=>[item.id,item.name]),'Select bank officer');
      decision.elements.bank_operator.disabled = !bank || !operators.length;
      confirm.disabled = !rows.length || (bank && !operators.length);
      if (!rows.length) feedback('#payment-request-feedback','No approved funding source matches this payment method.',true);
      else if (bank && !operators.length) feedback('#payment-request-feedback','No independent bank officer is assigned to this company.',true);
    } catch (error) {
      if (id === dialogRequest && dialog.open) feedback('#payment-request-feedback', error.message, true);
    }
  }

  function updateSubmitButton() {
    const {record,quote} = goal;
    $('#payment-request-confirm').disabled = record.currency !== 'SAR' && !quote;
  }

  async function loadFxQuote(record, id) {
    try {
      const quote = await rpc(record.native ? 'native_bank_quote' : 'payment_fx_quote',{p_id:record.id});
      if (id !== dialogRequest || !dialog.open) return;
      if (!quote) {
        feedback('#payment-request-feedback','An approved exchange quote is required for this currency.',true);
        return;
      }
      goal.quote = quote;
      $('#payment-request-quote').textContent = ['SAR ' + quote.principal_sar + ' before fees',
        quote.rate + ' SAR per ' + record.currency,quote.date,quote.source].join(' · ');
      updateSubmitButton();
    } catch (error) {
      if (id === dialogRequest && dialog.open) feedback('#payment-request-feedback',error.message,true);
    }
  }

  function openDecision(kind, record) {
    ++dialogRequest;
    goal = { kind, record };
    const review = !['submit','withdraw'].includes(kind);
    const title = {
      submit: 'Submit to Manager', withdraw: 'Withdraw Payment Request',
      approve: record.finance_status === 'pending_treasury' ? 'Select Funding Account' : record.executive_approval_required === false
        ? 'Approve and Send to Treasury' : 'Approve to Treasury', return: 'Reject and Return to Requester',
      exec_approve: 'Confirm Executive Approval', exec_return: 'Return to Finance'
    }[kind];
    const hint = {
      submit: 'The request will reserve budget for its due month.',
      withdraw: 'Withdrawal releases the reserved budget.',
      approve: 'The request will wait for Treasury allocation.',
      return: 'Returning the request releases its budget reservation.',
      exec_approve: record.status === 'pending_executive' ? 'This sends the request to Executive Approver 2.' : 'This records final Executive approval.',
      exec_return: 'This releases reserved liquidity. The budget reservation stays in place.'
    }[kind];
    $('#payment-decision-fields').hidden = false;
    $('#pras-handoff-form').hidden = true;
    $('#payment-request-documents').replaceChildren();
    if (review) {
      const area = $('#payment-request-documents');
      const warning = !kind.startsWith('exec_') ? window.PrasBudgetAdvisory?.element(record.budget_advisory) : null;
      if (warning) area.append(warning);
      area.append(documents.button(record.id,record.reference));
    }
    $('#payment-request-title').textContent = title;
    $('#payment-request-description').textContent = [
      record.reference || record.request_reference, record.purpose, record.due_date,
      record.amount_sar ? 'SAR ' + record.amount_sar : record.currency + ' ' + record.amount, hint
    ].filter(Boolean).join(' · ');
    $('#payment-request-confirm').textContent = title;
    decision.reset();
    const funding = kind === 'approve';
    const foreign = kind === 'submit' && record.currency !== 'SAR';
    $('#payment-request-fx').hidden = !foreign;
    $('#payment-request-quote').textContent = '';
    decision.elements.fx_fee.required = foreign;
    decision.elements.fx_fee.disabled = !foreign;
    decision.elements.fx_fee.value = foreign ? '0.00' : '';
    $('#payment-funding-label').hidden = !funding;
    $('#payment-date-label').hidden = !funding;
    const assignBank = funding && record.payment_method==='bank_transfer';
    $('#payment-operator-label').hidden = !assignBank;
    decision.elements.bank_operator.required = assignBank;
    decision.elements.bank_operator.disabled = true;
    const paymentDate = decision.elements.payment_on;
    paymentDate.disabled = !funding;
    paymentDate.required = funding;
    if (funding) {
      const today = new Intl.DateTimeFormat('sv-SE',{timeZone:'Asia/Riyadh',year:'numeric',month:'2-digit',day:'2-digit'}).format(new Date());
      paymentDate.min = today;
      paymentDate.value = record.due_date >= today ? record.due_date : today;
    }
    decision.elements.funding.required = funding;
    decision.elements.funding.disabled = true;
    $('#payment-request-confirm').disabled = foreign;
    decision.elements.note.required = kind === 'return' || kind === 'exec_return';
    $('#payment-request-note-label').hidden = !review;
    feedback('#payment-request-feedback', '');
    dialog.showModal();
    if (funding) void loadFundingOptions(record, dialogRequest);
    if (foreign) void loadFxQuote(record,dialogRequest);
  }

  decision.onsubmit = async event => {
    event.preventDefault();
    if (!goal || decisionBusy || event.submitter.disabled) return;
    const {kind, record, quote} = goal;
    const id = dialogRequest;
    const currentQueue = company;
    const button = event.submitter;
    const review = !['submit','withdraw'].includes(kind);
    const executive = kind.startsWith('exec_');
    const payload = { p_id: record.id, p_version: record.version };
    decisionBusy = true;
    button.disabled = true;
    dismiss.disabled = true;
    feedback('#payment-request-feedback', '');
    try {
      if (review) {
        if (kind === 'approve') {
          if (!decision.elements.funding.value) throw new Error('Select an approved funding source.');
          payload.p_account = decision.elements.funding.value;
          payload.p_payment_on = decision.elements.payment_on.value;
          if (record.payment_method==='bank_transfer') {
            payload.p_operator = decision.elements.bank_operator.value;
            payload.p_company = currentQueue.id;
          }
        } else if (executive) {
          payload.p_company = currentQueue.id;
          payload.p_decision = kind === 'exec_approve' ? 'approve' : 'return';
        } else payload.p_decision = kind;
        payload.p_note = decision.elements.note.value;
      }
      if (id !== dialogRequest) return;
      let action = { approve: record.payment_method==='bank_transfer' ? 'dispatch_bank_payment' : 'schedule_funded_payment', return: 'decide_payment_finance', submit: 'submit_payment', withdraw: 'withdraw_payment',
        exec_approve: 'decide_payment_executive', exec_return: 'decide_payment_executive' }[kind];
      if (kind === 'submit' && record.currency !== 'SAR') {
        if (!quote) throw new Error('Load the approved exchange quote first.');
        action = record.native ? 'submit_native_bank' : 'submit_fx_payment';
        payload.p_quote = quote.id;
        payload.p_fee = decision.elements.fx_fee.value;
      }
      if (kind==='submit' && record.native) action='submit_native_bank';
      const result = await rpc(action, payload);
      if (id !== dialogRequest) return;
      dialog.close();
      decision.reset();
      if (review && currentQueue === company) {
        const messages = { approve: 'Approved for Treasury allocation.', return: 'Returned to requester.',
          exec_return: 'Returned to Finance. Treasury reservation released.',
          exec_approve: record.status === 'pending_executive' ? 'Sent to Executive Approver 2.' : 'Final Executive approval recorded.' };
        await openQueue(currentQueue, 0, messages[kind]);
      } else if (!review) {
        const message = kind === 'submit' ? 'Submitted ' + result + ' to the assigned manager.' : 'Request withdrawn. Budget reservation released.';
        try {
          if (await loadWorkspace() === 'ready' && id === dialogRequest) feedback('#draft-feedback', message);
          await nativeBudget?.refresh();
        } catch {
          if (id === dialogRequest) feedback('#draft-feedback', message + ' Reload to see the updated list.');
        }
      }
    } catch (error) {
      if (id === dialogRequest) feedback('#payment-request-feedback', error.message, true);
    } finally {
      decisionBusy = false;
      button.disabled = false;
      dismiss.disabled = false;
    }
  };

  dismiss.onclick = () => { decision.reset(); dialog.close(); };
  dialog.addEventListener('cancel', event => { if (decisionBusy) event.preventDefault(); else decision.reset(); });
  $('#payment-finance-prev').onclick = () => openQueue(company, queuePage - 1);
  $('#payment-finance-next').onclick = () => openQueue(company, queuePage + 1);

  function reset() {
    ++policyRequest;
    ++dialogRequest;
    workspace = undefined;
    goal = undefined;
    setFinanceBudgetCompanies([]);
    policy.reset();
    policy.elements.company.replaceChildren();
    showPolicy();
    feedback('#payment-policy-feedback', '');
    decision.reset();
    $('#payment-request-description').textContent = '';
    feedback('#payment-finance-feedback', '');
    feedback('#payment-request-feedback', '');
    if (dialog.open) dialog.close();
    void openQueue(null);
  }

  return { openQueue, reset, statusLabel, renderAction, updateBudgetSelectors, setFinanceBudgetCompanies };
};
