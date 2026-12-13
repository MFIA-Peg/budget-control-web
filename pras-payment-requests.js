window.createPrasPaymentRequests = ({ rpc, feedback, fillSelect, confirmReviewIdentity, loadWorkspace, documents }) => {
  const $ = selector => document.querySelector(selector);
  const budget = $('#payment-limit-form');
  const budgetSave = budget.querySelector('[type=submit]');
  const policy = $('#payment-policy-form');
  const policySave = policy.querySelector('[type=submit]');
  const budgetPanel = $('#payment-budget');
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
  let limitVersion = null;
  let loadedLimit = false;
  let budgetRequest = 0;
  let queueRequest = 0;
  let dialogRequest = 0;
  let queuePage = 0;
  let decisionBusy = false;
  let budgetBusy = false;
  let policyBusy = false;
  let policyRequest = 0;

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

  function showBudgetFields(enabled) {
    for (const field of ['amount','source','code']) budget.elements[field].disabled = !enabled;
    budgetSave.disabled = !enabled || budgetBusy;
  }

  function fillCenters() {
    const id = budget.elements.company.value;
    const center = budget.elements.center;
    const rows = (workspace?.cost_centers || []).filter(item => item.company_id === id && item.available)
      .map(item => [item.id, item.code + ' · ' + item.name]);
    fillSelect(center, rows, 'Select cost center', center.value);
  }

  function updateBudgetSelectors(data) {
    workspace = data;
    const select = budget.elements.company;
    fillSelect(select, data.companies.map(item => [item.id, item.code + ' · ' + item.name]),
      'Select company', select.value || (data.companies.length === 1 ? data.companies[0].id : ''));
    fillCenters();
    const companies = data.companies.map(item => [item.id, item.code + ' · ' + item.name]);
    const policyCompany = policy.elements.company;
    fillSelect(policyCompany, companies, 'Select company',
      policyCompany.value || (companies.length === 1 ? companies[0][0] : ''));
    showPolicy();
  }

  function showPolicy() {
    const current = workspace?.companies.find(item => item.id === policy.elements.company.value);
    policy.elements.mode.value = current?.executive_approval_enabled ? 'executive' : 'finance';
    policy.elements.mode.disabled = !current || policyBusy;
    policy.elements.code.disabled = !current || policyBusy;
    policySave.disabled = !current || policyBusy;
  }

  policy.elements.company.onchange = () => {
    ++policyRequest;
    policy.elements.code.value = '';
    feedback('#payment-policy-feedback', '');
    showPolicy();
  };

  policy.onsubmit = async event => {
    event.preventDefault();
    const selected = workspace?.companies.find(item => item.id === policy.elements.company.value);
    if (!selected || policyBusy) return;
    const id = policyRequest;
    const enabled = policy.elements.mode.value === 'executive';
    const code = policy.elements.code.value;
    policyBusy = true;
    policy.elements.mode.disabled = true;
    policySave.disabled = true;
    feedback('#payment-policy-feedback', '');
    try {
      await confirmReviewIdentity(code);
      if (id !== policyRequest) return;
      const changed = await rpc('set_payment_approval_policy', {
        p_company: selected.id, p_enabled: enabled, p_expected: selected.executive_approval_enabled
      });
      if (id !== policyRequest) return;
      selected.executive_approval_enabled = enabled;
      const message = changed ? 'Approval workflow saved.' : 'Approval workflow is already set.';
      feedback('#payment-policy-feedback', message);
      if (company?.id === selected.id && company.role === 'finance') await openQueue(company);
    } catch (error) {
      if (id === policyRequest) feedback('#payment-policy-feedback', error.message, true);
    } finally {
      policyBusy = false;
      policy.elements.code.value = '';
      showPolicy();
    }
  };

  async function readLimit(message = '') {
    const id = ++budgetRequest;
    const { center, period, amount, source, code } = budget.elements;
    showBudgetFields(false);
    loadedLimit = false;
    amount.value = '';
    source.value = '';
    code.value = '';
    feedback('#payment-limit-feedback', '');
    if (!center.value || !period.value) return;
    try {
      const record = await rpc('payment_limit', { p_cost_center_id: center.value, p_period: period.value + '-01' });
      if (id !== budgetRequest) return;
      limitVersion = record?.version ?? null;
      loadedLimit = true;
      amount.value = record?.limit_sar ?? '';
      source.value = record?.source_reference ?? '';
      showBudgetFields(true);
      const balance = record ? 'Available SAR ' + record.available_sar + ' · Reserved SAR ' + record.reserved_sar + ' · Spent SAR ' + (record.spent_sar || '0.00') : 'No limit recorded for this month.';
      feedback('#payment-limit-feedback', message ? message + ' ' + balance : balance);
    } catch (error) {
      if (id === budgetRequest) feedback('#payment-limit-feedback', error.message, true);
    }
  }

  budget.elements.company.onchange = () => { fillCenters(); void readLimit(); };
  budget.elements.center.onchange = () => readLimit();
  budget.elements.period.onchange = () => readLimit();
  budget.onsubmit = async event => {
    event.preventDefault();
    if (budgetBusy || !loadedLimit) return;
    const { center, period, amount, source, code } = budget.elements;
    const id = budgetRequest;
    const payload = { p_cost_center_id: center.value, p_period: period.value + '-01',
      p_limit: amount.value, p_source: source.value, p_version: limitVersion };
    budgetBusy = true;
    budgetSave.disabled = true;
    try {
      await confirmReviewIdentity(code.value);
      code.value = '';
      if (id !== budgetRequest) return;
      await rpc('set_payment_limit', payload);
      if (id === budgetRequest) await readLimit('Budget limit saved.');
    } catch (error) {
      if (id === budgetRequest) feedback('#payment-limit-feedback', error.message, true);
    } finally {
      budgetBusy = false;
      budgetSave.disabled = !loadedLimit;
      code.value = '';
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
        line.textContent = [record.reference, record.beneficiary, record.purpose, record.cost_center, record.due_date,
          record.third_party_original ? 'On behalf of ' + record.third_party_original : '',
          'SAR ' + record.amount_sar, record.currency !== 'SAR' ? record.currency + ' ' + record.original_amount + ' · Estimated fees SAR ' + record.fx_estimated_fee : '', ...detail,
          !executive && record.executive_approval_required === false ? 'Final Finance approval' : ''].filter(Boolean).join(' · ') + ' ';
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
      const rows = await rpc('payment_funding_options', { p_company: company.id, p_method: record.payment_method });
      if (id !== dialogRequest || !dialog.open) return;
      fillSelect(select, rows.map(item => [item.id, item.label]), 'Select approved account');
      select.disabled = !rows.length;
      confirm.disabled = !rows.length;
      if (!rows.length) feedback('#payment-request-feedback', 'No approved funding source matches this payment method.', true);
    } catch (error) {
      if (id === dialogRequest && dialog.open) feedback('#payment-request-feedback', error.message, true);
    }
  }

  function updateSubmitButton() {
    const {record,quote,authorizationLoaded} = goal;
    $('#payment-request-confirm').disabled = (record.currency !== 'SAR' && !quote)
      || (record.third_party_original_id && !authorizationLoaded);
  }

  async function loadAuthorization(record,id) {
    const select = decision.elements.authorization_document;
    fillSelect(select,[],'Select the authorization document');
    feedback('#payment-request-authorization-feedback','Loading attached documents…');
    try {
      const data = await rpc('payment_documents',{p_draft:record.id});
      if (id !== dialogRequest || !dialog.open) return;
      fillSelect(select,data.items.map(file => [file.id,file.name]),'Select the authorization document');
      goal.authorizationLoaded = data.items.length>0;
      select.disabled = !goal.authorizationLoaded;
      updateSubmitButton();
      feedback('#payment-request-authorization-feedback',data.items.length ? '' : 'Attach the authorization in Documents first.',!data.items.length);
    } catch (error) {
      if (id === dialogRequest && dialog.open) feedback('#payment-request-authorization-feedback',error.message,true);
    }
  }

  async function loadFxQuote(record, id) {
    try {
      const quote = await rpc('payment_fx_quote',{p_id:record.id});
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
    $('#payment-request-title').textContent = title;
    $('#payment-request-description').textContent = [
      record.reference || record.request_reference, record.purpose, record.due_date,
      record.third_party_original || record.third_party_original_name ? 'Original beneficiary: ' + (record.third_party_original || record.third_party_original_name) : '',
      record.third_party_reason ? 'Third-party reason: ' + record.third_party_reason : '',
      record.third_party_authorization ? 'Authorization: ' + record.third_party_authorization : '', record.amount_sar ? 'SAR ' + record.amount_sar : record.currency + ' ' + record.amount, hint
    ].filter(Boolean).join(' · ');
    $('#payment-request-confirm').textContent = title;
    decision.reset();
    const funding = kind === 'approve';
    const foreign = kind === 'submit' && record.currency !== 'SAR';
    const third = kind === 'submit' && !!record.third_party_original_id;
    $('#payment-request-third-party').hidden = !third;
    decision.elements.authorization_document.required = third;
    decision.elements.authorization_document.disabled = true;
    $('#payment-request-fx').hidden = !foreign;
    $('#payment-request-quote').textContent = '';
    decision.elements.fx_fee.required = foreign;
    decision.elements.fx_fee.disabled = !foreign;
    decision.elements.fx_fee.value = foreign ? '0.00' : '';
    $('#payment-funding-label').hidden = !funding;
    $('#payment-date-label').hidden = !funding;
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
    $('#payment-request-confirm').disabled = foreign || third;
    decision.elements.note.required = kind === 'return' || kind === 'exec_return';
    decision.elements.code.required = review;
    $('#payment-request-note-label').hidden = !review;
    $('#payment-request-code-label').hidden = !review;
    feedback('#payment-request-feedback', '');
    dialog.showModal();
    if (funding) void loadFundingOptions(record, dialogRequest);
    if (foreign) void loadFxQuote(record,dialogRequest);
    if (third) void loadAuthorization(record,dialogRequest);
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
        } else if (executive) {
          payload.p_company = currentQueue.id;
          payload.p_decision = kind === 'exec_approve' ? 'approve' : 'return';
        } else payload.p_decision = kind;
        payload.p_note = decision.elements.note.value;
        await confirmReviewIdentity(decision.elements.code.value);
      }
      if (id !== dialogRequest) return;
      let action = { approve: 'schedule_funded_payment', return: 'decide_payment_finance', submit: 'submit_payment', withdraw: 'withdraw_payment',
        exec_approve: 'decide_payment_executive', exec_return: 'decide_payment_executive' }[kind];
      if (kind === 'submit' && record.currency !== 'SAR') {
        if (!quote) throw new Error('Load the approved exchange quote first.');
        action = 'submit_fx_payment';
        payload.p_quote = quote.id;
        payload.p_fee = decision.elements.fx_fee.value;
      }
      if (kind === 'submit' && record.third_party_original_id) {
        if (!decision.elements.authorization_document.value) throw new Error('Choose the authorization attachment.');
        action = 'submit_third_party_payment';
        payload.p_document = decision.elements.authorization_document.value;
        payload.p_quote = payload.p_quote ?? null;
        payload.p_fee = payload.p_fee ?? null;
      }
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
          if (budgetPanel.open) await readLimit();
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
      decision.elements.code.value = '';
    }
  };

  dismiss.onclick = () => { decision.reset(); dialog.close(); };
  dialog.addEventListener('cancel', event => { if (decisionBusy) event.preventDefault(); else decision.reset(); });
  $('#payment-finance-prev').onclick = () => openQueue(company, queuePage - 1);
  $('#payment-finance-next').onclick = () => openQueue(company, queuePage + 1);

  function reset() {
    ++budgetRequest;
    ++policyRequest;
    ++dialogRequest;
    workspace = undefined;
    goal = undefined;
    loadedLimit = false;
    budget.reset();
    policy.reset();
    policy.elements.company.replaceChildren();
    showPolicy();
    feedback('#payment-policy-feedback', '');
    budget.elements.company.replaceChildren();
    budget.elements.center.replaceChildren();
    showBudgetFields(false);
    decision.reset();
    $('#payment-request-description').textContent = '';
    feedback('#payment-limit-feedback', '');
    feedback('#payment-finance-feedback', '');
    feedback('#payment-request-feedback', '');
    if (dialog.open) dialog.close();
    void openQueue(null);
  }

  return { openQueue, reset, statusLabel, renderAction, updateBudgetSelectors };
};
