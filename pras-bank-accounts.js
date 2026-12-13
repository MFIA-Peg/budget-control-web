window.createPrasBankAccounts = ({ rpc, feedback, confirmReviewIdentity }) => {
  const $ = selector => document.querySelector(selector);
  const dialog = $('#bank-dialog');
  const form = $('#bank-form');
  const review = $('#bank-decision');
  const close = $('#bank-close');
  const states = {
    pending_treasury: 'Pending Treasury Verification', pending_finance: 'Pending Finance Approval',
    pending_executive: 'Pending Executive Approval', approved: 'Approved', returned: 'Returned', superseded: 'Superseded'
  };
  let company;
  let payee;
  let item;
  let submissionId;
  let replacement;
  let queueVersion = 0;
  let viewVersion = 0;
  let queuePage = 0;
  let registerPage = 0;
  let busy = false;

  function button(label, action) {
    const control = document.createElement('button');
    control.type = 'button';
    control.textContent = label;
    control.onclick = action;
    return control;
  }

  function description(record) {
    return [record.bank_name, record.country, record.currency,
      (record.account_kind === 'iban' ? 'IBAN' : 'Account') + ' ending ' + record.last_four,
      states[record.status], record.replaces_id ? 'Replacement' : '', record.blocked ? 'Beneficiary or documents unavailable' : '']
      .filter(Boolean).join(' · ');
  }

  function entry(text) {
    const row = document.createElement('li');
    row.textContent = text;
    return row;
  }

  function scrub() {
    ++viewVersion;
    payee = undefined;
    item = undefined;
    form.reset();
    review.reset();
    form.hidden = true;
    review.hidden = true;
    $('#bank-register').hidden = true;
    $('#bank-register-list').replaceChildren();
    $('#bank-number').textContent = '';
    $('#bank-number').hidden = true;
    $('#bank-details').textContent = '';
    $('#bank-subtitle').textContent = '';
    $('#bank-form-label').textContent = '';
    feedback('#bank-feedback', '');
  }

  function dismiss() {
    if (dialog.open) dialog.close();
    scrub();
  }

  async function loadRegister(page = 0, message = '') {
    const id = viewVersion;
    const { companyId, record } = payee;
    feedback('#bank-feedback', 'Loading bank accounts…');
    form.hidden = true;
    try {
      const rows = await rpc('bank_records', { p_company_id: companyId, p_beneficiary_id: record.id, p_page: page });
      if (id !== viewVersion) return;
      registerPage = page;
      const entries = rows.slice(0, 25).map(account => {
        const row = entry(description(account) + (account.review_note ? ' · ' + account.review_note : '') + ' ');
        if (account.status === 'approved' && !account.blocked) row.append(button('Replace', () => showForm(account)));
        return row;
      });
      $('#bank-register-list').replaceChildren(...entries);
      $('#bank-register-prev').hidden = page === 0;
      $('#bank-register-next').hidden = rows.length <= 25;
      $('#new-bank').disabled = record.expired === true;
      feedback('#bank-feedback', message || (rows.length ? '' : 'No bank accounts registered.'));
    } catch (error) {
      if (id === viewVersion) feedback('#bank-feedback', error.message, true);
    }
  }

  function fillCountries(control, selected = 'SA') {
    const codes = 'AD AE AF AG AI AL AM AO AQ AR AS AT AU AW AX AZ BA BB BD BE BF BG BH BI BJ BL BM BN BO BQ BR BS BT BV BW BY BZ CA CC CD CF CG CH CI CK CL CM CN CO CR CU CV CW CX CY CZ DE DJ DK DM DO DZ EC EE EG EH ER ES ET FI FJ FK FM FO FR GA GB GD GE GF GG GH GI GL GM GN GP GQ GR GS GT GU GW GY HK HM HN HR HT HU ID IE IL IM IN IO IQ IR IS IT JE JM JO JP KE KG KH KI KM KN KP KR KW KY KZ LA LB LC LI LK LR LS LT LU LV LY MA MC MD ME MF MG MH MK ML MM MN MO MP MQ MR MS MT MU MV MW MX MY MZ NA NC NE NF NG NI NL NO NP NR NU NZ OM PA PE PF PG PH PK PL PM PN PR PS PT PW PY QA RE RO RS RU RW SA SB SC SD SE SG SH SI SJ SK SL SM SN SO SR SS ST SV SX SY SZ TC TD TF TG TH TJ TK TL TM TN TO TR TT TV TW TZ UA UG UM US UY UZ VA VC VE VG VI VN VU WF WS YE YT ZA ZM ZW'.split(' ');
    const regionNames = new Intl.DisplayNames(['en'],{type:'region'});
    const label = code => regionNames.of(code) + ' (' + code + ')';
    // Preserve a saved code from an older account even if it is no longer listed.
    if (/^[A-Z]{2}$/.test(selected) && !codes.includes(selected)) codes.push(selected);
    codes.sort((a,b)=>label(a).localeCompare(label(b),'en'));
    control.replaceChildren(...codes.map(code=>new Option(label(code),code,code===selected,code===selected)));
    control.value = codes.includes(selected) ? selected : 'SA';
  }

  function showForm(previous) {
    replacement = previous?.id || null;
    submissionId = crypto.randomUUID();
    form.reset();
    fillCountries(form.elements.namedItem('country'),previous?.country);
    window.prasCurrencyPicker(form.elements.namedItem('currency'),previous?.currency ?? 'SAR');
    for (const field of ['holder','bank','bic','kind','intermediary','intermediary_bic']) {
      const source = {holder:'holder_name',bank:'bank_name',kind:'account_kind',intermediary:'intermediary_name'}[field] || field;
      form.elements.namedItem(field).value = previous?.[source] ?? (field === 'kind' ? 'iban' : '');
    }
    form.hidden = false;
    $('#bank-form-label').textContent = previous ? 'Replacing the account ending ' + previous.last_four : 'New bank account';
    feedback('#bank-feedback', '');
    form.elements.namedItem('holder').focus();
  }

  function openRegistry(companyId, record) {
    scrub();
    payee = { companyId, record };
    $('#bank-title').textContent = 'Beneficiary Bank Accounts';
    $('#bank-subtitle').textContent = record.reference + ' · ' + record.name;
    $('#bank-register').hidden = false;
    dialog.showModal();
    void loadRegister();
  }

  function showReview(record) {
    scrub();
    item = { ...record, role: company.role };
    $('#bank-title').textContent = 'Review Bank Account';
    $('#bank-subtitle').textContent = record.reference + ' · ' + record.beneficiary_name;
    $('#bank-details').textContent = [
      description(record), record.contact_phone, record.alternate_phone, record.contact_email, 'Account holder: ' + record.holder_name, record.bic ? 'SWIFT/BIC: ' + record.bic : '',
      record.intermediary_bic ? 'Intermediary: ' + record.intermediary_name + ' (' + record.intermediary_bic + ')' : '',
      record.review_note ? 'Prior review: ' + record.review_note : ''
    ].filter(Boolean).join(' · ');
    $('#bank-reveal').hidden = item.role !== 'treasury' || record.blocked;
    $('#bank-advance').disabled = record.blocked || item.role === 'treasury';
    $('#bank-advance').textContent = {treasury:'Verify Account',finance:'Approve and Send to Executive',executive:'Activate Account'}[item.role];
    review.hidden = false;
    dialog.showModal();
  }

  async function openQueue(assignment, page = 0, message = '') {
    const id = ++queueVersion;
    company = assignment;
    $('#bank-queue-list').replaceChildren();
    $('#bank-queue-prev').hidden = true;
    $('#bank-queue-next').hidden = true;
    $('#bank-queue').hidden = !assignment?.role;
    if (!assignment?.role) return;
    feedback('#bank-queue-feedback', 'Loading bank account queue…');
    try {
      const rows = await rpc('bank_records', { p_company_id: assignment.id, p_beneficiary_id: null, p_page: page });
      if (id !== queueVersion) return;
      queuePage = page;
      const entries = rows.slice(0, 25).map(record => {
        const row = entry(record.reference + ' · ' + record.beneficiary_name + ' · ' + description(record) + ' ');
        if (record.actionable) row.append(button('Review', () => showReview(record)));
        return row;
      });
      $('#bank-queue-list').replaceChildren(...entries);
      $('#bank-queue-prev').hidden = page === 0;
      $('#bank-queue-next').hidden = rows.length <= 25;
      feedback('#bank-queue-feedback', message || (rows.length ? '' : 'No bank accounts awaiting your review.'));
    } catch (error) {
      if (id === queueVersion) feedback('#bank-queue-feedback', error.message, true);
    }
  }

  async function run(control, operation) {
    if (busy) return;
    const id = viewVersion;
    busy = true;
    control.disabled = true;
    close.disabled = true;
    feedback('#bank-feedback', '');
    try {
      await operation(() => id === viewVersion);
    } catch (error) {
      if (id === viewVersion) feedback('#bank-feedback', error.message, true);
    } finally {
      busy = false;
      control.disabled = false;
      close.disabled = false;
    }
  }

  form.onsubmit = event => {
    event.preventDefault();
    if (!payee) return;
    return run(event.submitter, async current => {
      const fields = ['bank','holder','country','currency','bic','intermediary','intermediary_bic','kind','number'];
      const values = Object.fromEntries(fields.map(key => [key, form.elements.namedItem(key).value]));
      await rpc('bank_submit', { p_id: submissionId, p_beneficiary_id: payee.record.id, p_replaces_id: replacement, p_data: values });
      if (!current()) return;
      form.reset();
      await loadRegister(0, 'Account submitted for Treasury review.');
    });
  };

  function code() {
    const value = review.elements.namedItem('code').value;
    if (!/^[0-9]{6}$/.test(value)) throw new Error('Enter the six-digit code from your authenticator app.');
    return value;
  }

  $('#bank-reveal').onclick = event => run(event.currentTarget, async current => {
    await confirmReviewIdentity(code());
    if (!current()) return;
    const number = await rpc('bank_reveal', { p_id: item.id, p_version: item.version });
    if (!current()) return;
    $('#bank-number').textContent = number;
    $('#bank-number').hidden = false;
    $('#bank-advance').disabled = false;
    review.elements.namedItem('code').value = '';
  });

  review.onsubmit = event => {
    event.preventDefault();
    if (!item) return;
    const decision = event.submitter.value;
    return run(event.submitter, async current => {
      const record = item;
      if (decision === 'advance' && (record.role !== 'treasury' || review.elements.namedItem('code').value)) {
        await confirmReviewIdentity(code());
      }
      if (!current()) return;
      await rpc('bank_decide', { p_id: record.id, p_version: record.version, p_decision: decision,
        p_note: review.elements.namedItem('note').value });
      if (!current()) return;
      dismiss();
      await openQueue(company, 0, decision === 'return' ? 'Account returned.' : 'Bank review decision saved.');
    });
  };

  close.onclick = dismiss;
  dialog.addEventListener('cancel', event => { event.preventDefault(); if (!busy) dismiss(); });
  $('#new-bank').onclick = () => showForm();
  $('#bank-register-prev').onclick = () => loadRegister(registerPage - 1);
  $('#bank-register-next').onclick = () => loadRegister(registerPage + 1);
  $('#bank-queue-prev').onclick = () => openQueue(company, queuePage - 1);
  $('#bank-queue-next').onclick = () => openQueue(company, queuePage + 1);

  function reset() {
    dismiss();
    void openQueue(null);
    feedback('#bank-queue-feedback', '');
  }

  return { openRegistry, openQueue, reset, fillCountries };
};
