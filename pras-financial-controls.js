window.createPrasFiscalPeriods = ({rpc,feedback,fillSelect,confirmReviewIdentity}) => {
  const $ = id => document.querySelector(id);
  const panel = $('#fiscal-periods');
  const form = $('#fiscal-period-form');
  const list = $('#fiscal-period-list');
  const status = '#fiscal-period-feedback';
  const fields = form.elements;
  const button = form.querySelector('[type=submit]');
  let generation = 0;
  let saving = false;

  function params() {
    return {p_company:fields.company.value,p_year:fields.year.valueAsNumber};
  }

  async function load(message = '') {
    const current = ++generation;
    list.replaceChildren();
    feedback(status,'');
    const filter = params();
    if (!panel.open || !filter.p_company || !fields.year.checkValidity()) return;
    try {
      const items = await rpc('fiscal_closures',filter);
      if (current !== generation) return;
      for (const item of items) {
        const row = document.createElement('li');
        const period = fields.month.options[item.fiscal_month].textContent;
        row.textContent = [period,item.closed ? 'Closed' : 'Open',item.reason].filter(Boolean).join(' · ');
        list.append(row);
      }
      feedback(status,message || (items.length ? '' : 'No closed periods recorded for this fiscal year.'));
    } catch (error) {
      if (current === generation) feedback(status,error.message,true);
    }
  }

  function reset() {
    ++generation;
    panel.hidden = true;
    panel.open = false;
    form.reset();
    fields.company.replaceChildren();
    list.replaceChildren();
    feedback(status,'');
  }

  function configure(data) {
    if (!data.administrator) { reset(); return; }
    const previous = fields.company.value;
    panel.hidden = false;
    fillSelect(fields.company,data.companies.map(item => [item.id,item.code + ' · ' + item.name]),
      'Select company',previous || (data.companies.length===1 ? data.companies[0].id : ''));
    if (!fields.year.value) fields.year.value = new Intl.DateTimeFormat('en',{timeZone:'Asia/Riyadh',year:'numeric'}).format(new Date());
    if (previous!==fields.company.value) void load();
  }

  form.onsubmit = async event => {
    event.preventDefault();
    if (saving || panel.hidden) return;
    const id = generation;
    const values = {...params(),p_month:Number(fields.month.value),p_closed:fields.action.value==='close',p_reason:fields.reason.value};
    saving = true;
    button.disabled = true;
    try {
      await confirmReviewIdentity(fields.code.value);
      if (id !== generation) return;
      await rpc('set_fiscal_closure',values);
      if (id === generation) {
        fields.reason.value = '';
        await load('Fiscal period status saved.');
      }
    } catch (error) {
      if (id === generation) feedback(status,error.message,true);
    } finally {
      fields.code.value = '';
      saving = false;
      button.disabled = false;
    }
  };
  fields.company.onchange = fields.year.onchange = () => load();
  $('#fiscal-period-refresh').onclick = () => load();
  panel.addEventListener('toggle',() => { if (panel.open && !panel.hidden) void load(); });
  return {configure,reset};
};

window.createPrasBeneficiaryPaymentHolds = ({rpc,feedback,confirmReviewIdentity,loadWorkspace}) => {
  const $ = id => document.querySelector(id);
  const panel = $('#beneficiary-payment-holds');
  const search = $('#beneficiary-hold-search');
  const list = $('#beneficiary-hold-list');
  const previous = $('#beneficiary-hold-prev');
  const next = $('#beneficiary-hold-next');
  const dialog = $('#beneficiary-hold-dialog');
  const form = $('#beneficiary-hold-form');
  const close = $('#beneficiary-hold-close');
  const actionStatus = '#beneficiary-hold-action-feedback';
  const status = '#beneficiary-hold-feedback';
  let company, target, page = 0, query = 0, version = 0, term = '';
  let saving = false;

  function dismiss() {
    ++version;
    target = undefined;
    form.reset();
    feedback(actionStatus,'');
    if (dialog.open) dialog.close();
  }

  function row(item) {
    const entry = document.createElement('li');
    entry.textContent = [item.reference,item.name,item.payment_hold ? 'Payment Hold' : 'Payments Enabled',item.last_reason].filter(Boolean).join(' · ') + ' ';
    const button = document.createElement('button');
    button.type = 'button';
    button.textContent = item.payment_hold ? 'Release Hold' : 'Place on Hold';
    button.onclick = () => {
      if (saving) return;
      dismiss();
      target = item;
      $('#beneficiary-hold-title').textContent = button.textContent;
      $('#beneficiary-hold-target').textContent = item.name + ' · ' + item.reference;
      dialog.showModal();
    };
    entry.append(button);
    return entry;
  }

  function clear() {
    list.replaceChildren();
    previous.hidden = true;
    next.hidden = true;
    feedback(status,'');
  }

  async function load(targetPage = 0, message = '') {
    if (!company || !panel.open) return;
    const id = ++query;
    clear();
    try {
      const items = await rpc('beneficiary_payment_controls',{p_company:company,p_query:term,p_page:targetPage});
      if (id !== query) return;
      page = targetPage;
      list.replaceChildren(...items.slice(0,25).map(row));
      previous.hidden = page === 0;
      next.hidden = items.length <= 25;
      feedback(status,message || (items.length ? '' : 'No approved beneficiaries found.'));
    } catch (error) {
      if (id === query) feedback(status,error.message,true);
    }
  }

  function selectCompany(assignment) {
    const selected = assignment?.role==='finance' ? assignment.id : undefined;
    if (selected === company) return;
    company = selected;
    ++query;
    dismiss();
    search.reset();
    term = '';
    clear();
    panel.hidden = !company;
    if (!company) panel.open = false;
    else if (panel.open) void load();
  }

  form.onsubmit = async event => {
    event.preventDefault();
    if (!company || !target || saving) return;
    const id = version;
    const params = {p_company:company,p_id:target.id,p_version:target.version,p_hold:!target.payment_hold,p_reason:form.elements.reason.value};
    const submit = event.submitter;
    saving = true;
    close.disabled = true;
    submit.disabled = true;
    try {
      await confirmReviewIdentity(form.elements.code.value);
      if (id !== version) return;
      await rpc('set_beneficiary_hold',params);
      if (id !== version) return;
      dismiss();
      await load(0,params.p_hold ? 'Beneficiary placed on payment hold.' : 'Beneficiary payment hold released.');
      void loadWorkspace();
    } catch (error) {
      if (id === version) feedback(actionStatus,error.message,true);
    } finally {
      form.elements.code.value = '';
      close.disabled = false;
      submit.disabled = false;
      saving = false;
    }
  };

  search.onsubmit = event => { event.preventDefault(); term = search.elements.term.value; return load(); };
  previous.onclick = () => load(page-1);
  next.onclick = () => load(page+1);
  close.onclick = dismiss;
  dialog.addEventListener('cancel',event => { event.preventDefault(); if (!saving) dismiss(); });
  panel.addEventListener('toggle',() => { if (panel.open && company) void load(); });
  return {selectCompany};
};
