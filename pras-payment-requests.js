window.createPrasPaymentRequests = ({ rpc, feedback, fillSelect, confirmReviewIdentity, loadWorkspace }) => {
  const $ = selector => document.querySelector(selector);
  const budget = $('#payment-limit-form');
  const budgetSave = budget.querySelector('[type=submit]');
  const budgetPanel = $('#payment-budget');
  const dialog = $('#payment-request-dialog');
  const decision = $('#payment-request-form');
  const dismiss = $('#payment-request-close');
  const status = {
    draft: 'Draft', pending_finance: 'Pending Finance Review', withdrawn: 'Withdrawn',
    returned: 'Returned by Finance', pending_treasury: 'Pending Treasury Allocation', pending_executive: 'Pending Executive Approval'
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
  let financeBusy = false;
  let budgetBusy = false;

  function button(text, action) {
    const element = document.createElement('button');
    element.type = 'button';
    element.textContent = text;
    element.onclick = action;
    return element;
  }

  function statusLabel(code) {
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
  }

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
      const balance = record ? 'Available SAR ' + record.available_sar + ' · Reserved SAR ' + record.reserved_sar : 'No limit recorded for this month.';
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

  async function openQueue(assignment, page = 0, message = '') {
    const id = ++queueRequest;
    company = assignment;
    const panel = $('#payment-finance-queue');
    const rows = $('#payment-finance-list');
    rows.replaceChildren();
    $('#payment-finance-prev').hidden = true;
    $('#payment-finance-next').hidden = true;
    panel.hidden = assignment?.role !== 'finance';
    if (panel.hidden) return;
    feedback('#payment-finance-feedback', 'Loading payment requests…');
    try {
      const records = await rpc('payment_finance_queue', { p_company_id: assignment.id, p_page: page });
      if (id !== queueRequest) return;
      queuePage = page;
      for (const record of records.slice(0, 25)) {
        const line = document.createElement('li');
        const destination = record.payment_method === 'cash' ? 'Cash' : record.bank_name + ' · Ending ' + record.last_four;
        line.textContent = [record.reference, record.beneficiary, record.purpose, record.cost_center, record.due_date,
          'SAR ' + record.amount_sar, destination, record.funding_note].filter(Boolean).join(' · ') + ' ';
        if (record.actionable) {
          const legacyApproval = record.finance_status === 'pending_treasury';
          line.append(button(legacyApproval ? 'Select Funding Account' : 'Approve to Treasury', () => openDecision('approve', record)));
          if (!legacyApproval) line.append(button('Return', () => openDecision('return', record)));
        }
        rows.append(line);
      }
      $('#payment-finance-prev').hidden = page === 0;
      $('#payment-finance-next').hidden = records.length <= 25;
      feedback('#payment-finance-feedback', message || (records.length ? '' : 'No payments awaiting Finance review.'));
    } catch (error) {
      if (id === queueRequest) feedback('#payment-finance-feedback', error.message, true);
    }
  }

  function renderAction(cell, record) {
    if (record.can_withdraw) cell.append(button('Withdraw', () => openDecision('withdraw', record)));
    if (record.editable && record.payment_method && !record.payment_warning && record.currency === 'SAR') {
      cell.append(button('Submit to Finance', () => openDecision('submit', record)));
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

  function openDecision(kind, record) {
    ++dialogRequest;
    goal = { kind, record };
    const finance = kind === 'approve' || kind === 'return';
    const title = {
      submit: 'Submit to Finance', withdraw: 'Withdraw Payment Request', approve: 'Approve to Treasury', return: 'Return to Requester'
    }[kind];
    const hint = {
      submit: 'The request will reserve budget for its due month.',
      withdraw: 'Withdrawal releases the reserved budget.',
      approve: 'The request will wait for Treasury allocation.',
      return: 'Returning the request releases its budget reservation.'
    }[kind];
    $('#payment-request-title').textContent = title;
    $('#payment-request-description').textContent = [
      record.reference || record.request_reference, record.purpose, record.due_date, 'SAR ' + (record.amount_sar || record.amount), hint
    ].filter(Boolean).join(' · ');
    $('#payment-request-confirm').textContent = title;
    decision.reset();
    const funding = kind === 'approve';
    $('#payment-funding-label').hidden = !funding;
    decision.elements.funding.required = funding;
    decision.elements.funding.disabled = true;
    $('#payment-request-confirm').disabled = false;
    decision.elements.note.required = kind === 'return';
    decision.elements.code.required = finance;
    $('#payment-request-note-label').hidden = !finance;
    $('#payment-request-code-label').hidden = !finance;
    feedback('#payment-request-feedback', '');
    dialog.showModal();
    if (funding) void loadFundingOptions(record, dialogRequest);
  }

  decision.onsubmit = async event => {
    event.preventDefault();
    if (!goal || financeBusy || event.submitter.disabled) return;
    const {kind, record} = goal;
    const id = dialogRequest;
    const currentQueue = company;
    const button = event.submitter;
    const finance = kind === 'approve' || kind === 'return';
    const payload = { p_id: record.id, p_version: record.version };
    financeBusy = true;
    button.disabled = true;
    dismiss.disabled = true;
    feedback('#payment-request-feedback', '');
    try {
      if (finance) {
        if (kind === 'approve') {
          if (!decision.elements.funding.value) throw new Error('Select an approved funding source.');
          payload.p_account = decision.elements.funding.value;
        } else payload.p_decision = kind;
        payload.p_note = decision.elements.note.value;
        await confirmReviewIdentity(decision.elements.code.value);
      }
      if (id !== dialogRequest) return;
      const action = { approve: 'approve_funded_payment', return: 'decide_payment_finance', submit: 'submit_payment', withdraw: 'withdraw_payment' }[kind];
      const result = await rpc(action, payload);
      if (id !== dialogRequest) return;
      dialog.close();
      decision.reset();
      if (finance && currentQueue === company) {
        await openQueue(currentQueue, 0, kind === 'approve' ? 'Approved for Treasury allocation.' : 'Returned to requester.');
      } else if (!finance) {
        const message = kind === 'submit' ? 'Submitted ' + result + ' to Finance.' : 'Request withdrawn. Budget reservation released.';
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
      financeBusy = false;
      button.disabled = false;
      dismiss.disabled = false;
      decision.elements.code.value = '';
    }
  };

  dismiss.onclick = () => { decision.reset(); dialog.close(); };
  dialog.addEventListener('cancel', event => { if (financeBusy) event.preventDefault(); else decision.reset(); });
  $('#payment-finance-prev').onclick = () => openQueue(company, queuePage - 1);
  $('#payment-finance-next').onclick = () => openQueue(company, queuePage + 1);

  function reset() {
    ++budgetRequest;
    ++dialogRequest;
    workspace = undefined;
    goal = undefined;
    loadedLimit = false;
    budget.reset();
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
