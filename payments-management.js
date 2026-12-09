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
  const companyForm = $('#company-form');
  const centerForm = $('#center-form');
  const newDraft = $('#new-draft');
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
      method, cache: 'no-store', headers,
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

  async function showMfa(id) {
    clearEnrollment();
    $('#mfa-instructions').textContent = 'Use an authenticator app to open payment drafts and company settings.';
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

  function fillDraftCenters(current = '') {
    const company = draftForm.elements.company.value;
    const rows = data.cost_centers.filter(center => center.company_id === company && center.available);
    fillSelect(draftForm.elements.center, rows.map(center => [center.id, center.code + ' · ' + center.name]), 'Select cost center', current);
    draftForm.elements.center.disabled = !rows.length;
    draftForm.querySelector('[type=submit]').disabled = !rows.length;
  }

  function openDraft(record) {
    if (!data?.cost_centers.some(center => center.available) && !record) return;
    draft = { id: record?.id ?? crypto.randomUUID(), version: record?.version ?? null };
    draftForm.reset();
    $('#draft-title').textContent = record ? 'Edit Payment Draft' : 'New Payment Draft';
    const initialCompany = record?.company_id ?? (data.companies.length === 1 ? data.companies[0].id : '');
    fillSelect(draftForm.elements.company, companyOptions(), 'Select company', initialCompany);
    fillDraftCenters(record?.cost_center_id);
    const currency = record?.currency ?? 'SAR';
    const currencies = [...new Set([...currencyList, currency])].sort();
    fillSelect(draftForm.elements.currency, currencies.map(code => [code, code]), 'Select currency', currency);
    draftForm.elements.purpose.value = record?.purpose ?? '';
    draftForm.elements.amount.value = record?.amount ?? '';
    draftForm.elements.due.value = record?.due_date ?? '';
    feedback('#draft-form-feedback', '');
    draftDialog.showModal();
  }

  function renderDrafts() {
    const rows = $('#draft-rows');
    rows.replaceChildren();
    for (const record of data.drafts.slice(0, 25)) {
      const row = rows.insertRow();
      const values = [
        record.id.slice(0, 8).toUpperCase(), record.purpose, record.company_code, record.cost_center_code,
        record.due_date, record.currency + ' ' + record.amount
      ];
      for (const value of values) row.insertCell().textContent = value;
      row.cells[5].className = 'amount';
      const cell = row.insertCell();
      if (record.editable) {
        const button = document.createElement('button');
        button.type = 'button';
        button.textContent = 'Edit';
        button.setAttribute('aria-label', 'Edit payment draft ' + values[0]);
        button.onclick = () => openDraft(record);
        cell.append(button);
      }
    }
    $('#draft-table-wrap').hidden = !data.drafts.length;
    $('#draft-prev').hidden = page === 0;
    $('#draft-next').hidden = data.drafts.length <= 25;
    newDraft.disabled = !data.cost_centers.some(center => center.available);
    const message = newDraft.disabled
      ? 'Add a cost center in Company Settings to create the first draft.'
      : !data.drafts.length ? 'No payment drafts yet.' : '';
    feedback('#draft-feedback', message);
  }

  function renderSettings() {
    const { company, department } = centerForm.elements;
    fillSelect(company, companyOptions(), 'Select company', company.value || (data.companies.length === 1 ? data.companies[0].id : ''));
    fillSelect(department, data.departments.map(item => [item.id, item.name]), 'Select shared department', department.value);
    centerForm.querySelector('[type=submit]').disabled = !data.departments.length;
    $('#company-summary').textContent = data.companies.map(item => item.code + ' · ' + item.name).join(' / ');
    const list = $('#center-list');
    list.replaceChildren();
    const codes = new Map(data.companies.map(item => [item.id, item.code]));
    for (const center of data.cost_centers) {
      const item = document.createElement('li');
      item.textContent = [codes.get(center.company_id), center.code + ' · ' + center.name, center.department + (center.available ? '' : ' (Unavailable)')].join(' / ');
      list.append(item);
    }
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
    renderSettings();
    operations.hidden = false;
    return 'ready';
  }

  function clearWorkspace() {
    operations.hidden = true;
    mfaPanel.hidden = true;
    clearEnrollment();
    draft = undefined;
    data = undefined;
    if (draftDialog.open) draftDialog.close();
    draftForm.reset();
    companyForm.reset();
    centerForm.reset();
    for (const select of [...draftForm.querySelectorAll('select'), ...centerForm.querySelectorAll('select')]) {
      select.replaceChildren();
    }
    $('#draft-rows').replaceChildren();
    $('#center-list').replaceChildren();
    $('#company-summary').textContent = '';
    feedback('#draft-form-feedback', '');
    feedback('#company-feedback', '');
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
      const state = await loadWorkspace();
      if (id !== generation) return;
      if (state === 'denied') {
        status.textContent = 'Your account does not have access to Payments Management.';
        return;
      }
      if (!['ready', 'landing', 'mfa_required'].includes(state)) throw new Error('Unknown workspace status');
      workspace.hidden = false;
      status.hidden = true;
      if (state === 'mfa_required') await showMfa(id);
    } catch (error) {
      if (id !== generation) return;
      status.textContent = error.status === 401
        ? 'Your session expired. Sign in again from Workspace Home.'
        : 'Could not verify access. Reload this page to try again.';
    }
  }

  async function saveSetup(event, name, payload, savedMessage) {
    event.preventDefault();
    const form = event.currentTarget;
    const button = event.submitter;
    if (button.disabled) return;
    const id = generation;
    button.disabled = true;
    feedback('#company-feedback', '');
    try {
      await rpc(name, payload);
      if (id !== generation) return;
      form.reset();
      feedback('#company-feedback', savedMessage);
      await loadWorkspace(page);
    } catch (error) {
      if (id === generation) feedback('#company-feedback', error.message, true);
    } finally {
      button.disabled = form === centerForm && !data?.departments.length;
    }
  }

  companyForm.onsubmit = event => saveSetup(event, 'create_company', {
    p_code: companyForm.elements.code.value, p_name: companyForm.elements.namedItem('name').value
  }, 'Company added.');
  centerForm.onsubmit = event => saveSetup(event, 'create_cost_center', {
    p_company_id: centerForm.elements.company.value,
    p_department_id: centerForm.elements.department.value,
    p_code: centerForm.elements.code.value, p_name: centerForm.elements.namedItem('name').value
  }, 'Cost center added.');

  newDraft.onclick = () => openDraft();
  draftForm.elements.company.onchange = () => fillDraftCenters();
  $('#close-draft').onclick = () => draftDialog.close();
  draftDialog.addEventListener('cancel', event => { if (savingDraft) event.preventDefault(); });
  draftForm.onsubmit = async event => {
    event.preventDefault();
    if (savingDraft || !draft) return;
    const id = generation;
    const { center, purpose, amount, currency, due } = draftForm.elements;
    const button = event.submitter;
    const close = $('#close-draft');
    savingDraft = true;
    button.disabled = true;
    close.disabled = true;
    feedback('#draft-form-feedback', '');
    try {
      await rpc('save_draft', {
        p_id: draft.id, p_version: draft.version, p_cost_center_id: center.value, p_purpose: purpose.value,
        p_amount: amount.value, p_currency: currency.value, p_due_date: due.value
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
  signOut.onclick = () => {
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
