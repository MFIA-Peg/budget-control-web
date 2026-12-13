window.createPrasTreasuryLimits = ({ rpc, feedback, fillSelect, confirmReviewIdentity }) => {
  const $ = selector => document.querySelector(selector);
  const form = $('#treasury-limit-form');
  const save = $('#treasury-limit-save');
  const refresh = $('#treasury-limit-refresh');
  const status = '#treasury-limit-feedback';
  const {company,bank,cash,code} = form.elements;
  const accounts = $('#treasury-limit-accounts');
  const rows = $('#treasury-limit-account-rows');
  let query = 0;
  let current;
  let saving = false;

  function controls() {
    for (const control of [bank,cash,code,save]) control.disabled = !current || saving;
    refresh.disabled = !company.value || saving;
  }

  async function load(message = '') {
    const selected = company.value;
    const id = ++query;
    current = undefined;
    rows.replaceChildren();
    accounts.hidden = true;
    bank.value = '';
    cash.value = '';
    code.value = '';
    controls();
    feedback(status,selected ? 'Loading Treasury limits…' : '');
    if (!selected) return;
    try {
      const result = await rpc('treasury_limits',{p_company:selected});
      if (id !== query) return;
      current = result;
      bank.min = String(result.bank_used);
      cash.min = String(result.cash_used);
      bank.value = result.bank_limit ?? '';
      cash.value = result.cash_limit ?? '';
      const labels = {defined:'Defined · opening balance required',pending_finance:'Pending Finance approval',
        active:'Active',returned:'Returned'};
      for (const account of result.accounts ?? []) {
        const row = rows.insertRow();
        row.insertCell().textContent = account.label;
        row.insertCell().textContent = account.type === 'bank' ? 'Bank Account' : 'Cash Box';
        row.insertCell().textContent = labels[account.status] ?? account.status;
      }
      accounts.hidden = !rows.rows.length;
      feedback(status,[message,'Bank accounts in use: ' + result.bank_used,'Cash boxes in use: ' + result.cash_used,
        accounts.hidden ? 'No accounts found for this company.' : ''].filter(Boolean).join(' · '));
    } catch (error) {
      if (id === query) feedback(status,error.message,true);
    } finally {
      if (id === query) controls();
    }
  }

  function setCompanies(options) {
    const selected = company.value;
    fillSelect(company,options,'Select company',selected || (options.length === 1 ? options[0][0] : ''));
    if (company.value !== selected) void load();
    else controls();
  }

  function reset() {
    ++query;
    current = undefined;
    form.reset();
    rows.replaceChildren();
    accounts.hidden = true;
    company.replaceChildren();
    feedback(status,'');
    controls();
  }

  form.onsubmit = async event => {
    event.preventDefault();
    if (!current || saving) return;
    const id = query;
    const params = {p_company:company.value,p_version:current.version,
      p_bank:bank.value === '' ? null : bank.valueAsNumber,p_cash:cash.value === '' ? null : cash.valueAsNumber};
    saving = true;
    controls();
    feedback(status,'');
    try {
      await confirmReviewIdentity(code.value);
      if (id !== query) return;
      await rpc('set_treasury_limits',params);
      if (id === query) await load('Treasury limits saved.');
    } catch (error) {
      if (id === query) feedback(status,error.message,true);
    } finally {
      saving = false;
      code.value = '';
      controls();
    }
  };

  company.onchange = () => load();
  refresh.onclick = () => load();
  return {setCompanies,reset};
};
