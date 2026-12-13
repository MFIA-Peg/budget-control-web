window.createPrasBeneficiaryReview = ({ rpc, feedback, fillSelect, confirmReviewIdentity, bankAccounts, paymentRequests, treasury, reports, transfers, holds, reviewerWork, fxRates, handoff }) => {
  const $ = selector => document.querySelector(selector);
  const panel = $('#beneficiary-review');
  const company = $('#review-company');
  const settings = $('#review-settings');
  const roleForm = $('#review-role-form');
  const dialog = $('#review-dialog');
  const close = $('#review-close');
  const labels = {
    treasury: 'Treasury Reviewer', finance: 'Finance Approver', accounting: 'Accounting (read-only)', executive: 'Executive Bank Approver', executive_first: 'Payment Executive Approver 1', executive_second: 'Payment Executive Approver 2', remove: 'Remove Review Role',
    pending_treasury: 'Pending Treasury Verification', pending_finance: 'Pending Finance Approval',
    returned: 'Returned', approved: 'Approved'
  };
  let access;
  let request = 0;
  let dialogRequest = 0;

  function row(label) {
    const item = document.createElement('li');
    item.textContent = label;
    return item;
  }

  function clearSettings() {
    $('#review-role-list').replaceChildren();
  }

  async function load() {
    const id = ++request;
    const assignment = access?.companies.find(item => item.id === company.value);
    clearSettings();
    feedback('#review-role-feedback', '');
    bankAccounts.openQueue(['executive_first','executive_second','accounting'].includes(assignment?.role) ? null : assignment);
    paymentRequests.openQueue(assignment);
    treasury.open(assignment);
    handoff.open(assignment);
    reports.selectCompany(assignment);
    transfers.selectCompany(assignment);
    holds.selectCompany(assignment);
    reviewerWork.selectCompany(assignment);
    fxRates.selectCompany(assignment);
    if (!assignment || !access.admin) return;
    try {
      const permissions = await rpc('beneficiary_role_settings',{p_company_id:assignment.id});
      if (id === request) renderRoles(permissions);
    } catch (error) {
      if (id === request) feedback('#review-role-feedback',error.message,true);
    }
  }

  function renderRoles({ roles }) {
    const entries = roles.map(entry => row(entry.name + ' · ' + labels[entry.role] + (entry.active ? '' : ' (Inactive)')));
    $('#review-role-list').replaceChildren(...(entries.length ? entries : [row('No assignments.')]));
  }

  async function history(record) {
    const id = ++dialogRequest;
    $('#review-dialog-subtitle').textContent = (record.reference || 'BEN-' + record.number) + ' · ' + record.name;
    $('#review-history').replaceChildren();
    feedback('#review-dialog-feedback','');
    dialog.showModal();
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
  company.onchange = () => load();
  $('#refresh-review').onclick = () => load();

  function reset() {
    bankAccounts.reset();
    paymentRequests.reset();
    treasury.reset();
    reports.selectCompany(null);
    handoff.open(null);
    transfers.selectCompany(null);
    holds.selectCompany(null);
    reviewerWork.selectCompany(null);
    fxRates.selectCompany(null);
    ++request;
    ++dialogRequest;
    access = undefined;
    company.replaceChildren();
    clearSettings();
    roleForm.reset();
    $('#review-history').replaceChildren();
    $('#review-dialog-subtitle').textContent = '';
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
