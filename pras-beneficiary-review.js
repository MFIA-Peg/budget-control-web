window.createPrasBeneficiaryReview = ({ rpc, feedback, fillSelect, confirmReviewIdentity, bankAccounts, paymentRequests, treasury, reports, transfers, holds, reviewerWork, fxRates, handoff }) => {
  const $ = selector => document.querySelector(selector);
  const panel = $('#beneficiary-review');
  const company = $('#review-company');
  const settings = $('#review-settings');
  const roleForm = $('#review-role-form');
  const dialog = $('#review-dialog');
  const decisionForm = $('#review-decision-form');
  const close = $('#review-close');
  const labels = {
    treasury: 'Treasury Reviewer', finance: 'Finance Approver', accounting: 'Accounting (read-only)', executive: 'Executive Bank Approver', executive_first: 'Payment Executive Approver 1', executive_second: 'Payment Executive Approver 2', remove: 'Remove Review Role',
    pending_treasury: 'Pending Treasury Verification', pending_finance: 'Pending Finance Approval',
    returned: 'Returned', approved: 'Approved'
  };
  let access;
  let page = 0;
  let request = 0;
  let dialogRequest = 0;
  let decision;
  let saving = false;

  function button(label, action, disabled = false) {
    const element = document.createElement('button');
    element.type = 'button';
    element.textContent = label;
    element.disabled = disabled;
    element.onclick = action;
    return element;
  }

  function row(label) {
    const item = document.createElement('li');
    item.textContent = label;
    return item;
  }

  function clearQueue() {
    $('#review-rows').replaceChildren();
    $('#review-table').hidden = true;
    $('#review-prev').hidden = true;
    $('#review-next').hidden = true;
  }

  function clearSettings() {
    $('#review-role-list').replaceChildren();
  }

  async function load(pageNumber = 0, message = '') {
    const id = ++request;
    const assignment = access?.companies.find(item => item.id === company.value);
    clearQueue();
    clearSettings();
    feedback('#review-feedback', '');
    feedback('#review-role-feedback', '');
    bankAccounts.openQueue(['executive_first','executive_second','accounting'].includes(assignment?.role) ? null : assignment);
    paymentRequests.openQueue(assignment);
    treasury.open(assignment);
    handoff.open(assignment);
    $('#beneficiary-review-area').dataset.role = assignment?.role || '';
    reports.selectCompany(assignment);
    transfers.selectCompany(assignment);
    holds.selectCompany(assignment);
    reviewerWork.selectCompany(assignment);
    fxRates.selectCompany(assignment);
    if (!assignment) return;
    const beneficiaryReviewer = ['treasury', 'finance'].includes(assignment.role);

    const filter = { p_company_id: assignment.id };
    if (!beneficiaryReviewer && assignment.role !== 'accounting') feedback('#review-feedback', ['executive_first','executive_second'].includes(assignment.role) ? 'Payment decisions are listed under Payment Executive Approval.' : assignment.role === 'executive' ? 'Executive bank decisions are listed under Bank Account Review.' : 'Select an assigned company to work on its review queue.');
    else feedback('#review-feedback', 'Loading review queue…');
    const [queue, permissions] = await Promise.allSettled([
      beneficiaryReviewer ? rpc('beneficiary_review_queue', { ...filter, p_page: pageNumber }) : Promise.resolve(null),
      access.admin ? rpc('beneficiary_role_settings', filter) : Promise.resolve(null)
    ]);
    if (id !== request) return;
    if (queue.status === 'rejected') feedback('#review-feedback', queue.reason.message, true);
    else if (queue.value) {
      page = pageNumber;
      renderQueue(queue.value);
      feedback('#review-feedback', message || (queue.value.length ? '' : 'No registrations awaiting your review.'));
    }
    if (permissions.status === 'rejected') feedback('#review-role-feedback', permissions.reason.message, true);
    else if (permissions.value) renderRoles(permissions.value);
  }

  function renderQueue(records) {
    const rows = $('#review-rows');
    for (const record of records.slice(0, 25)) {
      const item = rows.insertRow();
      const details = [record.reference, record.name, record.beneficiary_type === 'company' ? 'Company' : 'Individual',
        (record.document_expiry || '—') + (record.expired ? ' (Expired)' : '')];
      for (const text of details) item.insertCell().textContent = text;
      const actions = item.insertCell();
      actions.append(button('History', () => history(record)));
      if (record.actionable) {
        const label = record.role === 'treasury' ? 'Verify' : 'Approve';
        actions.append(button(label, () => openDecision(record, 'advance'), record.expired),
          button('Return', () => openDecision(record, 'return')));
      }
    }
    $('#review-table').hidden = !records.length;
    $('#review-prev').hidden = page === 0;
    $('#review-next').hidden = records.length <= 25;
  }

  function renderRoles({ roles }) {
    const entries = roles.map(entry => row(entry.name + ' · ' + labels[entry.role] + (entry.active ? '' : ' (Inactive)')));
    $('#review-role-list').replaceChildren(...(entries.length ? entries : [row('No assignments.')]));
  }

  function showDialog(title, subtitle, action) {
    ++dialogRequest;
    decision = action;
    $('#review-dialog-title').textContent = title;
    $('#review-dialog-subtitle').textContent = subtitle;
    $('#review-history').replaceChildren();
    feedback('#review-dialog-feedback', '');
    decisionForm.reset();
    decisionForm.hidden = !action;
    if (action) {
      $('#review-note-field').hidden = !action.note;
      decisionForm.elements.note.required = action.note === 'required';
      $('#review-code-field').hidden = !action.code;
      decisionForm.elements.code.required = !!action.code;
      $('#review-confirm').textContent = title;
    }
    dialog.showModal();
  }

  async function history(record) {
    showDialog('Review History', (record.reference || 'BEN-' + record.number) + ' · ' + record.name);
    const id = dialogRequest;
    try {
      const events = await rpc('beneficiary_review_history', { p_id: record.id });
      if (id !== dialogRequest || !dialog.open) return;
      const entries = events.map(event => row([
        new Date(event.decided_at).toLocaleString('en-SA', { timeZone: 'Asia/Riyadh' }),
        labels[event.to_status], event.actor_name, event.note
      ].filter(Boolean).join(' · ')));
      $('#review-history').replaceChildren(...(entries.length ? entries : [row('No review decisions recorded.')]));
    } catch (error) {
      if (id === dialogRequest && dialog.open) feedback('#review-dialog-feedback', error.message, true);
    }
  }

  function openDecision(record, choice) {
    const returning = choice === 'return';
    const treasury = record.role === 'treasury';
    const title = returning ? 'Return Registration' : treasury ? 'Verify Registration' : 'Approve Beneficiary';
    const previousNote = record.review_note ? ' · Prior review note: ' + record.review_note : '';
    showDialog(title, record.reference + ' · ' + record.name + previousNote, {
      note: returning || treasury ? 'required' : 'optional', code: !returning && !treasury,
      name: 'decide_beneficiary', payload: { p_id: record.id, p_version: record.version, p_decision: choice },
      message: returning ? 'Registration returned for correction.' : treasury ? 'Verified and queued for Finance approval.' : 'Beneficiary approved.'
    });
  }

  decisionForm.onsubmit = async event => {
    event.preventDefault();
    if (!decision || saving) return;
    const id = dialogRequest;
    const action = decision;
    const button = event.submitter;
    saving = true;
    button.disabled = true;
    close.disabled = true;
    feedback('#review-dialog-feedback', '');
    try {
      const payload = { ...action.payload };
      if (action.note) payload.p_note = decisionForm.elements.note.value;
      if (action.code) await confirmReviewIdentity(decisionForm.elements.code.value);
      if (id !== dialogRequest) return;
      await rpc(action.name, payload);
      if (id !== dialogRequest) return;
      dialog.close();
      await load(0, action.message);
    } catch (error) {
      if (id === dialogRequest) feedback('#review-dialog-feedback', error.message, true);
    } finally {
      saving = false;
      button.disabled = false;
      close.disabled = false;
    }
  };

  roleForm.onsubmit = async event => {
    event.preventDefault();
    const button = event.submitter;
    const selected = company.value;
    const id = request;
    if (button.disabled || !selected) return;
    const payload = {
      p_company_id: selected, p_email: roleForm.elements.email.value, p_role: roleForm.elements.role.value
    };
    button.disabled = true;
    feedback('#review-role-feedback', '');
    try {
      await confirmReviewIdentity(roleForm.elements.code.value);
      roleForm.elements.code.value = '';
      if (id !== request) return;
      const changed = await rpc('set_beneficiary_role', payload);
      if (id !== request) return;
      roleForm.reset();
      const updated = await rpc('beneficiary_review_access');
      if (id !== request) return;
      await open(updated, selected);
      if (access && selected === company.value) {
        const message = !changed ? 'No change needed.' : payload.p_role === 'remove' ? 'Review role removed.' : 'Review role saved.';
        feedback('#review-role-feedback', message);
      }
    } catch (error) {
      if (id === request) feedback('#review-role-feedback', error.message, true);
    } finally {
      roleForm.elements.code.value = '';
      button.disabled = false;
    }
  };

  close.onclick = () => dialog.close();
  dialog.addEventListener('cancel', event => { if (saving) event.preventDefault(); });
  company.onchange = () => load();
  $('#refresh-review').onclick = () => load(page);
  $('#review-prev').onclick = () => load(page - 1);
  $('#review-next').onclick = () => load(page + 1);

  function reset() {
    bankAccounts.reset();
    paymentRequests.reset();
    treasury.reset();
    reports.selectCompany(null);
    handoff.open(null);
    $('#beneficiary-review-area').dataset.role = '';
    transfers.selectCompany(null);
    holds.selectCompany(null);
    reviewerWork.selectCompany(null);
    fxRates.selectCompany(null);
    ++request;
    ++dialogRequest;
    page = 0;
    access = undefined;
    decision = undefined;
    company.replaceChildren();
    clearQueue();
    clearSettings();
    roleForm.reset();
    decisionForm.reset();
    $('#review-history').replaceChildren();
    $('#review-dialog-subtitle').textContent = '';
    feedback('#review-feedback', '');
    feedback('#review-role-feedback', '');
    feedback('#review-dialog-feedback', '');
    if (dialog.open) dialog.close();
    settings.open = false;
    panel.hidden = true;
  }

  function open(result, selected) {
    access = result;
    if (!access?.companies?.length) {
      reset();
      return;
    }
    settings.hidden = !access.admin;
    panel.hidden = false;
    const preferred = access.companies.find(item => item.id === selected) || access.companies.find(item => item.role) || access.companies[0];
    fillSelect(company, access.companies.map(item => [item.id, item.label + (item.role ? ' · ' + labels[item.role] : '')]), 'Select company', preferred.id);
    return load();
  }

  return { open, reset, history };
};
