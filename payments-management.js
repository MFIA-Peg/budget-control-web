(() => {
  'use strict';

  const api = 'https://intacxurcibujhozrxoq.supabase.co';
  const key = 'sb_publishable_UQW6bMoj2TKdphp7bU9ldw_QzULlU4D';
  const sessionKey = 'budget-v2-session';
  const $ = selector => document.querySelector(selector);
  const status = $('#access-status');
  const signOut = $('#sign-out');
  const workspace = $('#payments-workspace');
  const operations = $('#pras-operations');
  const mfaPanel = $('#pras-mfa');
  const mfaForm = $('#mfa-form');
  const enrollButton = $('#mfa-enroll');
  const draftDialog = $('#draft-dialog');
  const draftForm = $('#draft-form');
  const newDraft = $('#new-draft');
  const registry = $('#beneficiary-registry');
  const registrySearch = $('#beneficiary-search');
  const beneficiaryDialog = $('#beneficiary-dialog');
  const beneficiaryForm = $('#beneficiary-form');
  const currencyList = typeof Intl.supportedValuesOf === 'function'
    ? Intl.supportedValuesOf('currency') : ['SAR', 'USD', 'EUR', 'GBP', 'AED'];

  let generation = 0;
  let refreshRequest;
  let workspaceRequest = 0;
  let factorId;
  let page = 0;
  let data;
  let draft;
  let savingDraft = false;
  let registryPage = 0;
  let registryRequest = 0;
  let pickerRequest = 0;
  let paymentRequest = 0;
  let paymentEligible = false;
  let pickerTimer;
  let registration;
  let savingRegistration = false;
  const thirdParty = window.createPrasThirdPartyDrafts({rpc,feedback,fillSelect,draftForm,draftDialog});
  const sessionGuard = window.createPrasSessionGuard({touch:() => rpc('touch_session'), expire:expireSession});
  const sessionAudit = window.createPrasSessionAudit({rpc,feedback});
  const bankAccounts = window.createPrasBankAccounts({ rpc, feedback, confirmReviewIdentity });
  const documents = window.createPrasPaymentDocuments({rpc,feedback});
  const paymentBackup = window.createPrasPaymentBackup({rpc, feedback, confirmReviewIdentity, documents});
  const masterReviewBackup = window.createPrasMasterReviewBackup({root:$('#master-review-backup-mount'), rpc, confirmReviewIdentity});
  const paymentRequests = window.createPrasPaymentRequests({ rpc, feedback, fillSelect, confirmReviewIdentity, loadWorkspace, documents });
  const execution = window.createPrasPaymentExecution({ rpc, feedback, confirmReviewIdentity, documents,
    refreshTreasury: assignment => treasury.open(assignment, 0, 0, '', false) });
  const workflow = window.createPrasCashBatches({rpc,feedback,fillSelect,confirmReviewIdentity,
    documents,readProof:execution.readProof,loadWorkspace});
  const handoff = window.createPrasPaymentHandoff({rpc,feedback,confirmReviewIdentity,documents,refreshExecution:execution.open,proofButton:execution.proofButton});
  const masterData = window.createPrasMasterData({rpc,feedback,refreshWorkspace:refreshMasterWorkspace});
  const functionalAccess = window.createPrasFunctionalAccess({rpc,feedback,confirmReviewIdentity});
  const receipts = window.createPrasTreasuryReceipts({ rpc, feedback, confirmReviewIdentity,
    refreshAccounts: assignment => treasury.open(assignment, 0, 0, '', false) });
  const treasuryLimits = window.createPrasTreasuryLimits({ rpc, feedback, fillSelect, confirmReviewIdentity });
  const statement = window.createPrasTreasuryStatement({ rpc, feedback });
  const overdraft = window.createPrasOverdraft({ rpc, feedback, confirmReviewIdentity, refreshAccounts: assignment => treasury.open(assignment) });
  const treasury = window.createPrasTreasury({ rpc, feedback, fillSelect, confirmReviewIdentity, execution, receipts, statement, overdraft, documents, refreshHandoff: assignment => handoff.open(assignment) });
  const projectLinks = window.createPrasProjectLinks({rpc,feedback,fillSelect,confirmReviewIdentity,loadWorkspace});
  const requesterAccess = window.createPrasRequesterAccess({ rpc, feedback, fillSelect, confirmReviewIdentity });
  const notifications = window.createPrasPaymentNotifications({ rpc, feedback });
  const reports = window.createPrasPaymentReports({ rpc, feedback, execution });
  const transfers = window.createPrasTreasuryTransfers({ rpc, feedback, fillSelect, confirmReviewIdentity,
    refreshTreasury: assignment => treasury.open(assignment) });
  const approverLimit = window.createPrasApproverLimits({rpc,feedback,fillSelect,confirmReviewIdentity});
  const fxPolicy = window.createPrasFxPaymentPolicy({rpc,feedback,fillSelect,confirmReviewIdentity});
  const fiscal = window.createPrasFiscalPeriods({rpc,feedback,fillSelect,confirmReviewIdentity});
  const holds = window.createPrasBeneficiaryPaymentHolds({rpc,feedback,confirmReviewIdentity,loadWorkspace});
  const reviewerWork = window.createPrasReviewerWork({rpc});
  const fxRates = window.createPrasFxRates({rpc,feedback,confirmReviewIdentity});
  const beneficiaryReview = window.createPrasBeneficiaryReview({ rpc, feedback, fillSelect, confirmReviewIdentity, bankAccounts, paymentRequests, treasury, reports, transfers, holds, reviewerWork, fxRates, handoff });

  function storedSession() {
    try {
      return JSON.parse(sessionStorage.getItem(sessionKey));
    } catch {
      return null;
    }
  }

  function storeTokens(tokens) {
    if (!tokens.access_token || !tokens.refresh_token || !(tokens.expires_in > 0)) {
      throw new Error('Invalid session response. Sign in again from Workspace Home.');
    }
    const session = {
      token: tokens.access_token,
      refresh: tokens.refresh_token,
      expires: Date.now() + tokens.expires_in * 1000
    };
    sessionStorage.setItem(sessionKey, JSON.stringify(session));
    return session.token;
  }

  async function request(path, payload, token, method = 'POST') {
    const headers = { apikey: key };
    if (token) headers.Authorization = 'Bearer ' + token;
    if (payload !== undefined) headers['Content-Type'] = 'application/json';
    const response = await fetch(api + path, {
      method, cache: 'no-store', keepalive:path.endsWith('/budget_v2_pras_close_session'), headers,
      signal: AbortSignal.timeout(20000),
      body: payload === undefined ? undefined : JSON.stringify(payload)
    });
    const result = await response.json().catch(() => null);
    if (!response.ok) {
      const error = new Error(result?.message || result?.msg || 'Request failed. Try again.');
      error.status = response.status;
      throw error;
    }
    return result;
  }

  async function accessToken() {
    const session = storedSession();
    if (!session?.token) throw new Error('Sign in from Workspace Home to continue.');
    if (session.expires > Date.now() + 30000) return session.token;
    if (!session.refresh) throw new Error('Your session expired. Sign in again from Workspace Home.');
    if (!refreshRequest) {
      refreshRequest = (async () => {
        const tokens = await request('/auth/v1/token?grant_type=refresh_token', { refresh_token: session.refresh });
        if (storedSession()?.token !== session.token) throw new Error('Session changed. Reopen the workspace.');
        return storeTokens(tokens);
      })().finally(() => { refreshRequest = undefined; });
    }
    return refreshRequest;
  }

  async function rpc(name, payload = {}) {
    return request('/rest/v1/rpc/budget_v2_pras_' + name, payload, await accessToken());
  }

  function feedback(selector, message, error = false) {
    const element = $(selector);
    element.textContent = message;
    element.dataset.error = String(error);
  }

  function clearEnrollment() {
    factorId = undefined;
    $('#mfa-setup').hidden = true;
    $('#mfa-qr').hidden = true;
    $('#mfa-qr').removeAttribute('src');
    $('#mfa-secret').textContent = '';
    mfaForm.reset();
    mfaForm.hidden = true;
    enrollButton.hidden = true;
  }

  async function confirmReviewIdentity(code) {
    const id = generation;
    const token = await accessToken();
    const user = await request('/auth/v1/user', undefined, token, 'GET');
    const factor = (user.factors || []).find(item => item.status === 'verified' && item.factor_type === 'totp');
    if (!factor) throw new Error('Set up an authenticator app before approving.');
    const factorPath = '/auth/v1/factors/' + encodeURIComponent(factor.id);
    const challenge = await request(factorPath + '/challenge', {}, token);
    if (id !== generation || storedSession()?.token !== token) throw new Error('Session changed. Reopen the workspace.');
    const tokens = await request(factorPath + '/verify', { challenge_id: challenge.id, code }, token);
    if (id !== generation || storedSession()?.token !== token) throw new Error('Session changed. Reopen the workspace.');
    storeTokens(tokens);
  }

  async function showMfa(id) {
    clearEnrollment();
    $('#mfa-instructions').textContent = 'Use an authenticator app to access protected PRAS features.';
    feedback('#mfa-feedback', '');
    mfaPanel.hidden = false;
    try {
      const user = await request('/auth/v1/user', undefined, await accessToken(), 'GET');
      if (id !== generation) return;
      const factors = (user.factors || []).filter(factor => factor.status === 'verified');
      factorId = factors.find(factor => factor.factor_type === 'totp')?.id;
      mfaForm.hidden = !factorId;
      enrollButton.hidden = factors.length > 0;
      if (factors.length && !factorId) {
        feedback('#mfa-feedback', 'A verified authenticator-app factor is required to continue from this page.', true);
      }
    } catch (error) {
      if (id === generation) feedback('#mfa-feedback', error.message, true);
    }
  }

  enrollButton.onclick = async () => {
    const id = generation;
    enrollButton.disabled = true;
    feedback('#mfa-feedback', '');
    try {
      const result = await request('/auth/v1/factors', {
        factor_type: 'totp',
        issuer: 'Payments Management'
      }, await accessToken());
      if (id !== generation) return;
      factorId = result.id;
      const qr = $('#mfa-qr');
      if (result.totp?.qr_code?.startsWith('<svg')) {
        qr.src = 'data:image/svg+xml;charset=utf-8,' + encodeURIComponent(result.totp.qr_code);
        qr.hidden = false;
      }
      $('#mfa-secret').textContent = result.totp?.secret || '';
      $('#mfa-setup').hidden = false;
      mfaForm.hidden = false;
      enrollButton.hidden = true;
      mfaForm.elements.code.focus();
    } catch (error) {
      if (id === generation) feedback('#mfa-feedback', error.message, true);
    } finally {
      enrollButton.disabled = false;
    }
  };

  mfaForm.onsubmit = async event => {
    event.preventDefault();
    if (!factorId || event.submitter.disabled) return;
    const button = event.submitter;
    const id = generation;
    const factorPath = '/auth/v1/factors/' + encodeURIComponent(factorId);
    button.disabled = true;
    feedback('#mfa-feedback', '');
    try {
      const token = await accessToken();
      const challenge = await request(factorPath + '/challenge', {}, token);
      if (id !== generation) return;
      const result = await request(factorPath + '/verify', {
        challenge_id: challenge.id,
        code: mfaForm.elements.code.value
      }, token);
      if (id !== generation || storedSession()?.token !== token) return;
      storeTokens(result);
      clearEnrollment();
      await initialize();
    } catch (error) {
      if (id === generation) {
        feedback('#mfa-feedback', error.message, true);
        mfaForm.elements.code.select();
      }
    } finally {
      button.disabled = false;
    }
  };

  function fillSelect(select, rows, placeholder, current = '') {
    select.replaceChildren(new Option(placeholder, ''), ...rows.map(([value, label]) => new Option(label, value)));
    if (rows.some(([value]) => value === current)) select.value = current;
  }

  function companyOptions() {
    return data.companies.map(company => [company.id, company.code + ' · ' + company.name]);
  }

  function draftProjectOptions(center,mode) {
    return (data?.project_options ?? []).filter(item => item.center===center
      && (!data.scoped_roles || (mode==='new' ? item.can_create : item.can_edit)));
  }

  function canUseDraftCenter(center, mode) {
    if (!center.available || !center.department_id) return false;
    return canUseDraftCenterWithoutProject(center, mode) || draftProjectOptions(center.id, mode).length > 0;
  }

  function canUseDraftCenterWithoutProject(center, mode) {
    return !data.scoped_roles || (mode === 'new' ? center.can_create_without_project : center.can_edit_without_project);
  }

  function draftDepartmentCenters(company, department) {
    const mode = draft?.version ? 'edit' : 'new';
    return data.cost_centers.filter(center => center.company_id === company
      && (!department || center.department_id === department) && canUseDraftCenter(center, mode));
  }

  function fillDraftDepartments(current = '', project = '') {
    const { company, department } = draftForm.elements;
    const rows = draftDepartmentCenters(company.value);
    const departments = new Map(rows.map(center => [center.department_id, center.department]));
    fillSelect(department, [...departments].sort((a, b) => a[1].localeCompare(b[1])), 'Select department', current);
    department.disabled = !departments.size;
    draftForm.querySelector('[type=submit]').disabled = !departments.size;
    fillDraftProjects(project);
    if (current && !department.value) feedback('#draft-form-feedback', 'Choose a department available in your assigned scope.', true);
  }

  function fillDraftProjects(selected = '') {
    const { company, department, project } = draftForm.elements;
    const mode = draft?.version ? 'edit' : 'new';
    const centers = department.value ? draftDepartmentCenters(company.value, department.value) : [];
    const projects = new Map(centers.flatMap(center => draftProjectOptions(center.id, mode))
      .map(item => [item.id, item.name]));
    project.required = centers.length > 0 && !centers.some(center => canUseDraftCenterWithoutProject(center, mode));
    fillSelect(project, [...projects].sort((a, b) => a[1].localeCompare(b[1])),
      project.required ? 'Select an assigned project' : 'No project', selected);
    if (selected && !project.value) feedback('#draft-form-feedback', 'Choose a project available in your assigned scope.', true);
  }

  function draftBudgetMapping() {
    const { company, department, project } = draftForm.elements;
    if (!department.value) return null;
    const mode = draft?.version ? 'edit' : 'new';
    const candidates = draftDepartmentCenters(company.value, department.value).filter(center => project.value
      ? draftProjectOptions(center.id, mode).some(item => item.id === project.value)
      : canUseDraftCenterWithoutProject(center, mode));
    return candidates.find(center => center.id === draft.originalBudgetMapping)
      ?? (candidates.length === 1 ? candidates[0] : null);
  }

  function openDraft(record) {
    if (!data?.cost_centers.some(center => canUseDraftCenter(center,'new')) && !record) return;
    draft = {
      id: record?.id ?? crypto.randomUUID(),
      version: record?.version ?? null,
      originalBudgetMapping: record?.cost_center_id
    };
    draftForm.reset();
    $('#draft-title').textContent = record ? 'Edit Payment Draft' : 'New Payment Draft';
    const initialCompany = record?.company_id ?? (data.companies.length === 1 ? data.companies[0].id : '');
    fillSelect(draftForm.elements.company, companyOptions(), 'Select company', initialCompany);
    feedback('#draft-form-feedback', '');
    fillDraftDepartments(data.cost_centers.find(center => center.id === record?.cost_center_id)?.department_id, record?.project_id);
    const currency = record?.currency ?? 'SAR';
    const currencies = [...new Set([...currencyList, currency])].sort();
    fillSelect(draftForm.elements.currency, currencies.map(code => [code, code]), 'Select currency', currency);
    draftForm.elements.purpose.value = record?.purpose ?? '';
    draftForm.elements.amount.value = record?.amount ?? '';
    draftForm.elements.due.value = record?.due_date ?? '';
    draftForm.elements.payment_method.value = record?.payment_method ?? '';
    draftDialog.showModal();
    thirdParty.open(record);
    const selected = record?.beneficiary_id
      ? [record.beneficiary_id, 'BEN-' + record.beneficiary_no + ' · ' + record.beneficiary_name] : null;
    void refreshBeneficiaryPicker(selected);
    void refreshPaymentOptions(record?.bank_account_id, record?.payment_warning);
  }

  async function refreshPaymentOptions(currentBank = '', previousWarning = '') {
    const id = ++paymentRequest;
    const { company, beneficiary, currency, payment_method: method, bank_account: bank } = draftForm.elements;
    const isTransfer = method.value === 'bank_transfer';
    const show = $('#draft-bank-field');
    show.hidden = !isTransfer;
    bank.required = isTransfer;
    bank.disabled = true;
    paymentEligible = false;
    fillSelect(bank, [], 'Select an approved account');

    if (!method.value) {
      feedback('#draft-payment-feedback', '');
      return;
    }
    if (!company.value || !beneficiary.value) {
      feedback('#draft-payment-feedback', 'Select an approved beneficiary for the payment method.');
      return;
    }
    if (isTransfer && !currency.value) {
      feedback('#draft-payment-feedback', 'Choose the payment currency.');
      return;
    }
    feedback('#draft-payment-feedback', 'Checking payment options…');
    try {
      const result = await rpc('draft_payment_options', {
        p_company_id: company.value, p_beneficiary_id: beneficiary.value, p_currency: currency.value
      });
      if (id !== paymentRequest || !draftDialog.open) return;
      paymentEligible = result.eligible === true;
      if (!paymentEligible) {
        feedback('#draft-payment-feedback', 'The beneficiary must be approved and its documents current.', true);
        return;
      }
      if (!isTransfer) {
        feedback('#draft-payment-feedback', '');
        return;
      }
      const options = result.accounts.map(account => [account.id, account.bank_name + ' · Ending ' + account.last_four]);
      fillSelect(bank, options, 'Select an approved account', currentBank);
      bank.disabled = !options.length;
      if (!options.length) {
        feedback('#draft-payment-feedback', 'There is no approved account for this beneficiary and currency.', true);
      } else if (currentBank && !bank.value) {
        feedback('#draft-payment-feedback', previousWarning || 'The previous account is unavailable. Select an approved account.', true);
      } else {
        feedback('#draft-payment-feedback', '');
      }
    } catch (error) {
      if (id === paymentRequest) feedback('#draft-payment-feedback', error.message, true);
    }
  }

  function renderDrafts() {
    const rows = $('#draft-rows');
    rows.replaceChildren();
    const departmentByMapping = new Map(data.cost_centers.map(center => [center.id, center.department]));
    for (const record of data.drafts.slice(0, 25)) {
      const row = rows.insertRow();
      const method = record.payment_method === 'cash' ? 'Cash' : record.payment_method === 'bank_transfer'
        ? ['Bank Transfer',record.payment_bank_name,record.payment_bank_last_four && 'Ending ' + record.payment_bank_last_four].filter(Boolean).join(' · ') : 'Undecided';
      const values = [
        record.request_reference || record.id.slice(0, 8).toUpperCase(), record.purpose, record.company_code, departmentByMapping.get(record.cost_center_id) ?? '—',
        record.beneficiary_name ?? '—', method, record.due_date, record.currency + ' ' + record.amount,
        paymentRequests.statusLabel(record.request_status, record.executive_approval_required)
      ];
      for (const value of values) row.insertCell().textContent = value;
      row.cells[7].className = 'amount';
      if (record.project_name) {
        const project = document.createElement('div');
        project.className = 'muted';
        project.textContent = record.project_name;
        row.cells[1].append(project);
      }
      if (record.third_party_original_name) row.cells[4].append(' · On behalf of ' + record.third_party_original_name);
      if (record.fx_total_sar) row.cells[7].append(' · Approved SAR ' + record.fx_total_sar);
      if (record.payment_warning) {
        const warning = document.createElement('div');
        warning.className = 'pras-feedback';
        warning.dataset.error = 'true';
        warning.textContent = record.payment_warning;
        row.cells[5].append(warning);
      }
      if (record.covered_liquidity_sar != null) {
        const liquidity = document.createElement('div');
        liquidity.className = 'muted';
        liquidity.textContent = 'Liquidity reserved: SAR ' + record.covered_liquidity_sar + ' of ' + (record.fx_total_sar ?? record.amount);
        if (record.request_status === 'approved' && Number(record.covered_liquidity_sar) < Number(record.fx_total_sar ?? record.amount)) {
          liquidity.textContent += ' · Awaiting full liquidity';
        }
        row.cells[8].append(liquidity);
      }
      if (record.executed_on) {
        const paid = document.createElement('div');
        paid.textContent = record.executed_on + ' · ' + record.execution_reference + (record.currency !== 'SAR' && record.paid_sar ? ' · Paid SAR ' + record.paid_sar : '');
        row.cells[8].append(paid);
      }
      if (record.request_note) {
        const note = document.createElement('div');
        note.className = 'muted';
        note.textContent = record.request_note;
        row.cells[8].append(note);
      }
      const cell = row.insertCell();
      if (record.editable) {
        const button = document.createElement('button');
        button.type = 'button';
        button.textContent = 'Edit';
        button.setAttribute('aria-label', 'Edit payment draft ' + values[0]);
        button.onclick = () => openDraft(record);
        cell.append(button);
      }
      if (record.can_delete) {
        const remove = document.createElement('button');
        remove.type = 'button';
        remove.textContent = 'Delete';
        remove.className = 'pras-delete-control';
        remove.setAttribute('aria-label','Delete unsubmitted payment draft '+values[0]);
        remove.onclick = async () => {
          if (!confirm('Delete this unsubmitted payment draft?')) return;
          remove.disabled = true;
          try {
            await rpc('delete_unused_draft',{p_id:record.id,p_version:record.version});
            await loadWorkspace(page);
            feedback('#draft-feedback','Draft deleted.');
          } catch (error) {
            feedback('#draft-feedback',error.message,true);
            remove.disabled = false;
          }
        };
        cell.append(remove);
      }
      paymentRequests.renderAction(cell, record);
      if (record.can_view_documents) cell.append(documents.button(record.id,values[0]));
      if (record.can_view_proof) {
        cell.append(execution.proofButton(record.id, '#draft-feedback'));
      }
    }
    $('#draft-table-wrap').hidden = !data.drafts.length;
    $('#draft-prev').hidden = page === 0;
    $('#draft-next').hidden = data.drafts.length <= 25;
    newDraft.disabled = !data.cost_centers.some(center => canUseDraftCenter(center,'new'));
    const message = newDraft.disabled
      ? data.administrator ? 'Link a department to a payment budget to create a draft.' : 'No departments with a payment budget are available in your assigned scope.'
      : !data.drafts.length ? 'No payment drafts yet.' : '';
    feedback('#draft-feedback', message);
  }

  async function refreshMasterWorkspace() {
    const id = generation;
    const selected = $('#review-company').value;
    if (await loadWorkspace(page) !== 'ready' || id !== generation) return;
    const result = await rpc('beneficiary_review_access');
    if (id === generation && result.state === 'ready') beneficiaryReview.open(result,selected);
  }

  async function loadWorkspace(targetPage = 0) {
    const id = generation;
    const requestId = ++workspaceRequest;
    const result = await rpc('draft_workspace', { p_page: targetPage });
    if (id !== generation || requestId !== workspaceRequest) return false;
    if (result?.state !== 'ready') {
      if (operations.hidden) return result?.state;
      await initialize();
      return false;
    }
    data = result;
    page = targetPage;
    renderDrafts();
    for (const id of ['#pras-master-data','#pras-user-setup','#payment-budget','#payment-approval-policy','#pras-treasury-settings']) $(id).hidden = !data.administrator;
    requesterAccess.configure(data);
    workflow.configure(data.administrator,companyOptions());
    functionalAccess.configure(data.administrator);
    projectLinks.configure(data);
    fiscal.configure(data);
    sessionAudit.configure(data.administrator);
    fxPolicy.configure(data);
    approverLimit.configure(data);
    if (data.administrator) {
      treasuryLimits.setCompanies(companyOptions());
      paymentRequests.updateBudgetSelectors(data);
    }
    const registryCompany = registrySearch.elements.company;
    fillSelect(registryCompany, companyOptions(), 'Select company',
      registryCompany.value || (data.companies.length === 1 ? data.companies[0].id : ''));
    $('#new-beneficiary').disabled = !registryCompany.value;
    operations.hidden = false;
    $('#payment-notifications').hidden = false;
    notifications.start();
    return 'ready';
  }

  function clearWorkspace() {
    sessionGuard.reset();
    masterData.reset();
    functionalAccess.configure(false);
    $('#pras-master-data').hidden = true;
    $('#pras-user-setup').hidden = true;
    $('#pras-users-frame').removeAttribute('src');
    documents.reset();
    thirdParty.reset();
    sessionAudit.reset();
    paymentBackup.reset();
    masterReviewBackup.reset();
    treasuryLimits.reset();
    fiscal.reset();
    fxPolicy.reset();
    approverLimit.reset();
    requesterAccess.reset();
    workflow.reset();
    projectLinks.reset();
    notifications.reset();
    $('#payment-notifications').hidden = true;
    beneficiaryReview.reset();
    operations.hidden = true;
    mfaPanel.hidden = true;
    clearEnrollment();
    ++registryRequest;
    ++pickerRequest;
    ++paymentRequest;
    paymentEligible = false;
    clearTimeout(pickerTimer);
    registry.open = false;
    registrySearch.reset();
    registrySearch.elements.company.replaceChildren();
    beneficiaryForm.reset();
    if (beneficiaryDialog.open) beneficiaryDialog.close();
    registration = undefined;
    $('#beneficiary-company').textContent = '';
    clearRegistryResults();
    feedback('#beneficiary-feedback', '');
    feedback('#beneficiary-form-feedback', '');
    feedback('#draft-beneficiary-feedback', '');
    feedback('#draft-payment-feedback', '');
    draft = undefined;
    data = undefined;
    if (draftDialog.open) draftDialog.close();
    draftForm.reset();
    for (const select of draftForm.querySelectorAll('select')) {
      select.replaceChildren();
    }
    $('#draft-rows').replaceChildren();
    feedback('#draft-form-feedback', '');
    feedback('#draft-feedback', '');
  }

  async function initialize() {
    const id = ++generation;
    clearWorkspace();
    workspace.hidden = true;
    status.hidden = false;
    status.textContent = 'Checking workspace access…';
    signOut.hidden = !storedSession()?.token;
    if (signOut.hidden) {
      status.textContent = 'Sign in from Workspace Home to continue.';
      return;
    }
    try {
      const sessionState = await sessionGuard.start();
      if (id !== generation) return;
      if (sessionState === 'expired') { expireSession(); return; }
      if (sessionState === 'denied') {
        status.textContent = 'Your account does not have access to Payments Management.';
        return;
      }
      if (sessionState === 'mfa_required') {
        workspace.hidden = false;
        status.hidden = true;
        await showMfa(id);
        return;
      }
      const state = await loadWorkspace();
      if (id !== generation) return;
      if (state === 'denied') {
        status.textContent = 'Your account does not have access to Payments Management.';
        return;
      }
      if (!['ready', 'landing', 'mfa_required'].includes(state)) throw new Error('Unknown workspace status');
      workspace.hidden = false;
      status.hidden = true;
      if (state === 'mfa_required') {
        await showMfa(id);
        return;
      }
      void workflow.refresh();
      void paymentBackup.initialize();
      void masterReviewBackup.initialize();
      try {
        const result = await rpc('beneficiary_review_access');
        if (id !== generation) return;
        if (result?.state === 'mfa_required') await showMfa(id);
        if (result?.state === 'ready') {
          beneficiaryReview.open(result);
          if (state !== 'ready' && result.companies.some(item => item.role === 'accounting')) {
            $('#payment-notifications').hidden = false;
            notifications.start();
          }
        }
      } catch {
        if (id === generation) {
          status.hidden = false;
          status.textContent = 'Could not load beneficiary review access. Reload to try again.';
        }
      }
    } catch (error) {
      if (id !== generation) return;
      status.textContent = error.status === 401
        ? 'Your session expired. Sign in again from Workspace Home.'
        : 'Could not verify access. Reload this page to try again.';
    }
  }

  const beneficiaryStatus = {
    draft: 'Draft', pending_treasury: 'Pending Treasury Verification',
    pending_finance: 'Pending Finance Approval', returned: 'Returned', approved: 'Approved'
  };

  function clearRegistryResults() {
    $('#beneficiary-rows').replaceChildren();
    $('#beneficiary-table').hidden = true;
    $('#beneficiary-prev').hidden = true;
    $('#beneficiary-next').hidden = true;
  }

  function showRegistryRows(records) {
    const rows = $('#beneficiary-rows');
    rows.replaceChildren();
    for (const record of records.slice(0, 25)) {
      const row = rows.insertRow();
      const expiry = (record.document_expiry ?? '—') + (record.expired ? ' (Expired)' : '');
      const values = [record.reference, record.name, record.beneficiary_type === 'company' ? 'Company' : 'Individual', expiry,
        (record.payment_hold ? 'Payment Hold' : beneficiaryStatus[record.status]) || record.status];
      for (const value of values) row.insertCell().textContent = value;
      if (record.contact) {
        const contact = document.createElement('div');
        contact.className = 'muted';
        contact.textContent = Object.values(record.contact).filter(Boolean).join(' · ');
        row.cells[1].append(contact);
      }
      const actions = row.insertCell();
      if (record.status !== 'draft') {
        const history = document.createElement('button');
        history.type = 'button';
        history.textContent = 'History';
        history.onclick = () => beneficiaryReview.history(record);
        actions.append(history);
      }
      if (data.administrator && record.status === 'approved') {
        const accounts = document.createElement('button');
        accounts.type = 'button';
        accounts.textContent = 'Bank Accounts';
        accounts.onclick = () => bankAccounts.openRegistry(registrySearch.elements.company.value, record);
        actions.append(accounts);
      }
      if (!record.editable) continue;
      const edit = document.createElement('button');
      edit.type = 'button';
      edit.textContent = 'Edit';
      edit.onclick = () => openRegistration(record);
      actions.append(edit);

      const queue = document.createElement('button');
      queue.type = 'button';
      queue.textContent = 'Queue for Treasury Review';
      queue.disabled = record.expired === true;
      queue.onclick = async () => {
        const id = generation;
        const company = registrySearch.elements.company.value;
        queue.disabled = true;
        edit.disabled = true;
        try {
          await rpc('queue_beneficiary', { p_id: record.id, p_version: record.version });
          if (id === generation && company === registrySearch.elements.company.value) {
            await loadRegistry(registryPage, 'Registration queued for Treasury review.');
          }
        } catch (error) {
          if (id === generation && company === registrySearch.elements.company.value) feedback('#beneficiary-feedback', error.message, true);
        } finally {
          queue.disabled = false;
          edit.disabled = false;
        }
      };
      actions.append(queue);
    }
    $('#beneficiary-table').hidden = !records.length;
    $('#beneficiary-prev').hidden = registryPage === 0;
    $('#beneficiary-next').hidden = records.length <= 25;
  }

  async function loadRegistry(targetPage = 0, message = '') {
    const id = ++registryRequest;
    const { company, query } = registrySearch.elements;
    $('#new-beneficiary').disabled = !company.value;
    clearRegistryResults();
    feedback('#beneficiary-feedback', company.value ? 'Loading beneficiaries…' : 'Select a company to view its beneficiaries.');
    if (!company.value) return;
    try {
      const records = await rpc('beneficiaries', {
        p_company_id: company.value, p_query: query.value, p_page: targetPage, p_for_draft: false
      });
      if (id !== registryRequest) return;
      registryPage = targetPage;
      showRegistryRows(records);
      feedback('#beneficiary-feedback', message || (records.length ? '' : 'No beneficiaries found.'));
    } catch (error) {
      if (id === registryRequest) feedback('#beneficiary-feedback', error.message, true);
    }
  }

  const registrationBanks = $('#registration-banks');
  function addRegistrationBank() {
    const group = $('#registration-bank').content.firstElementChild.cloneNode(true);
    const {country,iban,account,bic,holder,bank} = group.elements;
    bankAccounts.fillCountries(country);

    function requirements() {
      const domestic = country.value.trim().toUpperCase() === 'SA';
      const started = [bank,holder,iban,account,bic].some(field => field.value.trim());
      bank.required = holder.required = started;
      iban.required = started && (domestic || !account.value.trim());
      bic.required = started && !domestic;
    }
    group.addEventListener('input',requirements);
    group.querySelector('button').onclick = () => group.remove();
    requirements();
    registrationBanks.append(group);
  }
  $('#registration-add-bank').onclick = addRegistrationBank;
  $('#draft-add-beneficiary').onclick = () => openRegistration(null,true);
  beneficiaryDialog.addEventListener('close',() => {
    registrationBanks.replaceChildren();
    beneficiaryForm.reset();
  });

  function openRegistration(record,fromDraft = false) {
    const companyId = (fromDraft ? draftForm : registrySearch).elements.company.value;
    const company = data?.companies.find(item => item.id === companyId);
    if (!company) return;
    registration = { id: record?.id ?? crypto.randomUUID(), version: record?.version ?? null, company: company.id, fromDraft };
    beneficiaryForm.reset();
    registrationBanks.replaceChildren();
    for (const key of ['phone','alternate','email']) beneficiaryForm.elements[key].value = record?.contact?.[key] ?? '';
    $('#registration-add-bank').hidden = !!record;
    if (!record) addRegistrationBank();
    beneficiaryForm.elements.namedItem('name').value = record?.name ?? '';
    beneficiaryForm.elements.type.value = record?.beneficiary_type ?? '';
    beneficiaryForm.elements.expiry.value = record?.document_expiry ?? '';
    $('#beneficiary-company').textContent = company.code + ' · ' + company.name;
    $('#beneficiary-title').textContent = record ? 'Edit Beneficiary Registration' : 'New Beneficiary';
    feedback('#beneficiary-form-feedback', record?.review_note ? 'Review note: ' + record.review_note : '');
    beneficiaryDialog.showModal();
  }

  registry.addEventListener('toggle', () => { if (registry.open) void loadRegistry(); });
  registrySearch.onsubmit = event => { event.preventDefault(); void loadRegistry(); };
  registrySearch.elements.company.onchange = () => {
    registrySearch.elements.query.value = '';
    void loadRegistry();
  };
  $('#beneficiary-prev').onclick = () => loadRegistry(registryPage - 1);
  $('#beneficiary-next').onclick = () => loadRegistry(registryPage + 1);
  $('#new-beneficiary').onclick = () => openRegistration();
  $('#close-beneficiary').onclick = () => beneficiaryDialog.close();
  beneficiaryDialog.addEventListener('cancel', event => { if (savingRegistration) event.preventDefault(); });

  beneficiaryForm.onsubmit = async event => {
    event.preventDefault();
    if (!registration || savingRegistration) return;
    const id = generation;
    const button = event.submitter;
    const close = $('#close-beneficiary');
    const fields = beneficiaryForm.elements;
    savingRegistration = true;
    button.disabled = true;
    close.disabled = true;
    feedback('#beneficiary-form-feedback', '');
    try {
      const accounts = Array.from(registrationBanks.children,group => {
        const {bank,holder,country,currency,bic,account,iban} = group.elements;
        const internationalNumber = iban.value.trim();
        return {bank:bank.value,holder:holder.value,country:country.value,currency:currency.value,bic:bic.value,
          kind:internationalNumber ? 'iban' : 'account',number:internationalNumber || account.value,
          account_number:internationalNumber ? account.value : null};
      }).filter(item => item.bank.trim() || item.number.trim() || item.holder.trim() || item.bic.trim());
      const queue = button.value === 'queue';
      const savedName = fields.namedItem('name').value.trim();
      const reference = await rpc('register_payee', {
        p_contact:{phone:fields.phone.value,alternate:fields.alternate.value,email:fields.email.value},
        p_accounts:accounts,p_queue:queue,
        p_id: registration.id, p_version: registration.version, p_company_id: registration.company,
        p_name: fields.namedItem('name').value, p_type: fields.type.value, p_document_expiry: fields.expiry.value || null
      });
      if (id !== generation) return;
      beneficiaryDialog.close();
      const message = reference + (queue ? ' sent to Treasury for review.' : ' saved in the Beneficiary Register.');
      if (registration.fromDraft) {
        if (queue) {
          draftForm.elements.beneficiary_query.value = '';
          draftForm.elements.payment_method.value = '';
          await refreshBeneficiaryPicker([registration.id,reference + ' · ' + savedName]);
          if (id !== generation || !draftDialog.open) return;
          await refreshPaymentOptions();
        }
        feedback('#draft-beneficiary-feedback',message + (queue ? ' Save as Decide Later until approval.' : ''));
      } else {
        registrySearch.elements.query.value = '';
        await loadRegistry(0,message);
      }
    } catch (error) {
      if (id === generation) feedback('#beneficiary-form-feedback', error.message, true);
    } finally {
      savingRegistration = false;
      button.disabled = false;
      close.disabled = false;
    }
  };

  async function refreshBeneficiaryPicker(selected = null) {
    clearTimeout(pickerTimer);
    const id = ++pickerRequest;
    const { company, beneficiary, beneficiary_query } = draftForm.elements;
    const matches = $('#draft-beneficiary-matches');
    matches.replaceChildren();
    matches.hidden = true;
    const options = selected ? [selected] : [];
    fillSelect(beneficiary, options, 'No beneficiary selected', selected?.[0]);
    beneficiary.disabled = !company.value;
    beneficiary_query.disabled = !company.value;
    $('#draft-add-beneficiary').disabled = !company.value;
    feedback('#draft-beneficiary-feedback', company.value ? 'Loading eligible registrations…' : '');
    if (!company.value) return;
    try {
      const records = await rpc('beneficiaries', {
        p_company_id: company.value, p_query: beneficiary_query.value, p_page: 0, p_for_draft: true
      });
      if (id !== pickerRequest || !draftDialog.open) return;
      const current = beneficiary.value;
      const rows = records.slice(0, 25).map(row => [row.id, row.reference + ' · ' + row.name
        + (row.status === 'approved' ? '' : ' · ' + (beneficiaryStatus[row.status] ?? row.status))]);
      if (beneficiary_query.value.trim()) {
        for (const [key, label] of rows) {
          const item = document.createElement('li');
          const button = document.createElement('button');
          button.type = 'button';
          button.textContent = label;
          button.onclick = () => {
            if (id !== pickerRequest || !draftDialog.open) return;
            beneficiary.value = key;
            beneficiary_query.value = '';
            matches.replaceChildren();
            matches.hidden = true;
            feedback('#draft-beneficiary-feedback','Selected ' + label);
            void refreshPaymentOptions();
          };
          item.append(button);
          matches.append(item);
        }
        matches.hidden = !rows.length;
      }
      if (selected && !rows.some(([key]) => key === selected[0])) rows.unshift(selected);
      fillSelect(beneficiary, rows, 'No beneficiary selected', current);
      feedback('#draft-beneficiary-feedback', records.length > 25 ? 'Showing the first 25 results. Refine your search.'
        : records.length ? (beneficiary_query.value.trim() ? 'Select a matching beneficiary.' : '')
          : 'No matching beneficiaries with current documents.');
    } catch (error) {
      if (id === pickerRequest) feedback('#draft-beneficiary-feedback', error.message, true);
    }
  }

  newDraft.onclick = () => openDraft();
  draftForm.elements.department.onchange = () => {
    feedback('#draft-form-feedback', '');
    fillDraftProjects();
  };
  draftForm.elements.company.onchange = () => {
    feedback('#draft-form-feedback', '');
    fillDraftDepartments();
    thirdParty.changeCompany();
    draftForm.elements.beneficiary_query.value = '';
    void refreshBeneficiaryPicker();
    void refreshPaymentOptions();
  };
  draftForm.elements.beneficiary.onchange = () => refreshPaymentOptions();
  draftForm.elements.currency.onchange = () => refreshPaymentOptions();
  draftForm.elements.payment_method.onchange = () => refreshPaymentOptions();
  draftForm.elements.bank_account.onchange = () => feedback('#draft-payment-feedback', '');
  draftForm.elements.beneficiary_query.oninput = () => {
    clearTimeout(pickerTimer);
    ++pickerRequest;
    $('#draft-beneficiary-matches').replaceChildren();
    $('#draft-beneficiary-matches').hidden = true;
    const select = draftForm.elements.beneficiary;
    pickerTimer = setTimeout(() => {
      if (draftDialog.open) void refreshBeneficiaryPicker(select.value ? [select.value, select.selectedOptions[0].textContent] : null);
    }, 250);
  };
  draftForm.elements.beneficiary_query.onkeydown = event => {
    if (event.key !== 'Enter') return;
    event.preventDefault();
    const select = draftForm.elements.beneficiary;
    void refreshBeneficiaryPicker(select.value ? [select.value,select.selectedOptions[0].textContent] : null);
  };
  $('#close-draft').onclick = () => draftDialog.close();
  draftDialog.addEventListener('cancel', event => { if (savingDraft) event.preventDefault(); });
  draftForm.onsubmit = async event => {
    event.preventDefault();
    if (savingDraft || !draft) return;
    const id = generation;
    const { purpose, amount, currency, due, beneficiary, payment_method: method, bank_account: bank } = draftForm.elements;
    const budgetMapping = draftBudgetMapping();
    if (!budgetMapping) {
      feedback('#draft-form-feedback', 'A unique payment budget is required for the selected department and project. Contact your administrator.', true);
      return;
    }
    if (method.value && (!paymentEligible || (method.value === 'bank_transfer' && !bank.value))) {
      feedback('#draft-form-feedback', 'Complete the payment details or select Decide Later.', true);
      return;
    }
    const button = event.submitter;
    const close = $('#close-draft');
    savingDraft = true;
    button.disabled = true;
    close.disabled = true;
    feedback('#draft-form-feedback', '');
    try {
      await rpc('save_payment_with_third_party', {
        p_id: draft.id, p_version: draft.version, p_cost_center_id: budgetMapping.id, p_purpose: purpose.value,
        p_amount: amount.value, p_currency: currency.value, p_due_date: due.value,
        p_beneficiary_id: beneficiary.value || null, p_payment_method: method.value || null,
        p_bank_account_id: method.value === 'bank_transfer' ? bank.value : null,
        p_project: draftForm.elements.project.value || null,
        p_original: draftForm.elements.third_party.checked ? draftForm.elements.original_beneficiary.value : null,
        p_reason: draftForm.elements.third_party.checked ? draftForm.elements.third_party_reason.value : null
      });
      if (id !== generation) return;
      draftDialog.close();
      feedback('#draft-feedback', 'Draft saved.');
      try {
        if (await loadWorkspace(0) === 'ready' && id === generation) feedback('#draft-feedback', 'Draft saved.');
      } catch {
        if (id === generation) feedback('#draft-feedback', 'Draft saved. Reload to see the updated list.', true);
      }
    } catch (error) {
      if (id === generation) feedback('#draft-form-feedback', error.message, true);
    } finally {
      savingDraft = false;
      button.disabled = false;
      close.disabled = false;
    }
  };

  async function changePage(offset) {
    const id = generation;
    const buttons = [$('#draft-prev'), $('#draft-next')];
    if (buttons.some(button => button.disabled)) return;
    buttons.forEach(button => { button.disabled = true; });
    try {
      await loadWorkspace(page + offset);
    } catch (error) {
      if (id === generation) feedback('#draft-feedback', error.message, true);
    } finally {
      buttons.forEach(button => { button.disabled = false; });
    }
  }

  $('#draft-prev').onclick = () => changePage(-1);
  $('#draft-next').onclick = () => changePage(1);
  function expireSession() {
    ++generation;
    clearWorkspace();
    workspace.hidden = true;
    sessionStorage.removeItem(sessionKey);
    signOut.hidden = true;
    status.hidden = false;
    status.textContent = 'Your PRAS session has expired. Sign in again from Workspace Home.';
  }

  signOut.onclick = () => {
    const token = storedSession()?.token;
    if (token) void request('/rest/v1/rpc/budget_v2_pras_close_session',{},token).catch(() => {});
    ++generation;
    clearWorkspace();
    workspace.hidden = true;
    sessionStorage.removeItem(sessionKey);
    location.replace('./');
  };
  window.addEventListener('pagehide', () => {
    ++generation;
    clearWorkspace();
    workspace.hidden = true;
  });
  window.addEventListener('pageshow', event => {
    if (event.persisted) void initialize();
  });
  void initialize();
})();
