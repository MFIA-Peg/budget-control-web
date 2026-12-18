window.createPrasBeneficiaryReview = ({ rpc, feedback, fillSelect, bankAccounts, paymentRequests, treasury, reports, transfers, holds, reviewerWork, fxRates, handoff }) => {
  const $ = selector => document.querySelector(selector);
  const panel = $('#beneficiary-review');
  const company = $('#review-company');
  const operatingRole = $('#review-operating-role');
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

  function companyRoles() {
    return (access?.companies??[]).filter(item=>item.id===company.value&&item.role);
  }

  function populateRoles() {
    const role=operatingRole?.value;
    if (!operatingRole) return;
    const roles=companyRoles();
    const rows=roles.map(item=>[item.role,item.nativeOnly
      ? ({finance:'Finance Manager',treasury:'Bank Officer',accounting:'Accounting'}[item.role]??item.role)
      : labels[item.role]??item.role]);
    fillSelect(operatingRole,rows,'Select operating role',rows.some(([key])=>key===role)?role:rows[0]?.[0]);
    operatingRole.disabled=roles.length<2;
    if (roles.length>1) operatingRole.dataset.multiple='yes';
    else delete operatingRole.dataset.multiple;
  }

  async function load() {
    const id = ++request;
    const roles=companyRoles();
    const assignment=roles.find(item=>item.role===operatingRole?.value)??roles[0]??
      access?.companies.find(item=>item.id===company.value);
    const legacy=assignment?.nativeOnly?null:assignment;
    company.dataset.operatingRole=assignment?.role??'';
    company.dataset.nativeOnly=assignment?.nativeOnly?'yes':'no';
    company.dataset.nativePermissions=(assignment?.permissions??[]).join(' ');
    clearSettings();
    feedback('#review-role-feedback', '');
    bankAccounts.openQueue(['executive_first','executive_second','accounting'].includes(legacy?.role) ? null : legacy);
    paymentRequests.openQueue(assignment);
    treasury.open(assignment);
    handoff.open(assignment);
    reports.selectCompany(legacy);
    transfers.selectCompany(legacy);
    holds.selectCompany(legacy);
    reviewerWork.selectCompany(legacy);
    fxRates.selectCompany(legacy);
    company.dispatchEvent(new Event('pras-operating-selection'));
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
      button.disabled = false;
    }
  };

  close.onclick = () => dialog.close();
  company.onchange = () => {populateRoles();void load();};
  if (operatingRole) operatingRole.onchange=()=>void load();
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
    for (const key of ['operatingRole','nativeOnly','nativePermissions']) delete company.dataset[key];
    if (operatingRole) {operatingRole.replaceChildren();delete operatingRole.dataset.multiple;}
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
    const companies=[...new Map(access.companies.map(item=>[item.id,item.label])).entries()];
    fillSelect(company,companies,'Select company',preferred.id);
    populateRoles();
    return load();
  }

  return { open, reset, history };
};
