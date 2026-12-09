window.createPrasFxRates = ({rpc,feedback,confirmReviewIdentity}) => {
  const $ = selector => document.querySelector(selector);
  const panel = $('#fx-rate-panel');
  const dialog = $('#fx-rate-dialog');
  const form = $('#fx-rate-form');
  const create = $('#fx-rate-new');
  const close = $('#fx-rate-close');
  const prev = $('#fx-rate-prev');
  const next = $('#fx-rate-next');
  const list = $('#fx-rate-list');
  const status = '#fx-rate-feedback';
  const notice = '#fx-rate-action-feedback';
  let company, task, page = 0, query = 0, version = 0, saving = false;

  function label(item) {
    return [item.currency,item.quote_date,'SAR ' + item.sar_per_unit,item.source_reference].join(' · ');
  }

  function button(text, handler) {
    const element = document.createElement('button');
    element.type = 'button';
    element.textContent = text;
    element.onclick = handler;
    return element;
  }

  function row(item) {
    const element = document.createElement('li');
    const states = {pending_finance:'Pending Finance Approval',returned:'Returned',approved:item.current_quote ? 'Approved' : 'Superseded'};
    element.textContent = [label(item),states[item.status],item.note].filter(Boolean).join(' · ') + ' ';
    if (item.actionable) element.append(button('Approve',() => open('approve',item)),button('Return',() => open('return',item)));
    return element;
  }

  function clear() {
    list.replaceChildren();
    prev.hidden = true;
    next.hidden = true;
  }

  async function load(target = 0, message = '') {
    if (!company || !panel.open) return;
    const id = ++query;
    clear();
    feedback(status,'Loading market quotes…');
    try {
      const items = await rpc('fx_rates',{p_company:company.id,p_page:target});
      if (id !== query) return;
      page = target;
      list.replaceChildren(...items.slice(0,25).map(row));
      prev.hidden = page === 0;
      next.hidden = items.length <= 25;
      feedback(status,message || (items.length ? '' : 'No foreign exchange quotes for this company.'));
    } catch (error) {
      if (id === query) feedback(status,error.message,true);
    }
  }

  function dismiss() {
    ++version;
    task = undefined;
    form.reset();
    feedback(notice,'');
    if (dialog.open) dialog.close();
  }

  function open(action,item) {
    if (!company || saving) return;
    dismiss();
    const entry = action === 'submit';
    task = {action,company,id:entry ? crypto.randomUUID() : item.id};
    $('#fx-rate-title').textContent = {submit:'Submit Market Quote',approve:'Approve Market Quote',return:'Return Market Quote'}[action];
    $('#fx-rate-target').textContent = entry ? '' : label(item);
    $('#fx-rate-entry').hidden = !entry;
    $('#fx-rate-note').hidden = entry;
    for (const field of ['currency','date','rate','source']) {
      form.elements.namedItem(field).disabled = !entry;
      form.elements.namedItem(field).required = entry;
    }
    form.elements.namedItem('note').disabled = entry;
    form.elements.namedItem('note').required = action === 'return';
    dialog.showModal();
  }

  function selectCompany(assignment) {
    const chosen = ['treasury','finance'].includes(assignment?.role) ? assignment : undefined;
    if (company?.id === chosen?.id && company?.role === chosen?.role) return;
    ++query;
    dismiss();
    company = chosen;
    clear();
    feedback(status,'');
    panel.hidden = !company;
    create.hidden = company?.role !== 'treasury';
    if (!company) panel.open = false;
    else if (panel.open) void load();
  }

  form.onsubmit = async event => {
    event.preventDefault();
    if (!task || saving) return;
    const id = version;
    const {action,company:assignment,id:quote} = task;
    const value = field => form.elements.namedItem(field).value;
    const submission = action === 'submit';
    const payload = {p_company:assignment.id,p_id:quote};
    if (submission) Object.assign(payload,{p_currency:value('currency'),p_date:value('date'),p_rate:value('rate'),p_source:value('source')});
    else Object.assign(payload,{p_approve:action==='approve',p_note:value('note') || null});
    saving = true;
    const submit = event.submitter;
    close.disabled = true;
    submit.disabled = true;
    try {
      await confirmReviewIdentity(value('code'));
      if (id !== version) return;
      await rpc(submission ? 'submit_fx_rate' : 'decide_fx_rate',payload);
      if (id !== version) return;
      dismiss();
      await load(0,submission ? 'Quote sent to Finance.' : action === 'approve' ? 'Quote approved.' : 'Quote returned to Treasury.');
    } catch (error) {
      if (id === version) feedback(notice,error.message,true);
    } finally {
      form.elements.namedItem('code').value = '';
      saving = false;
      close.disabled = false;
      submit.disabled = false;
    }
  };

  create.onclick = () => open('submit');
  close.onclick = dismiss;
  $('#fx-rate-refresh').onclick = () => load();
  prev.onclick = () => load(page-1);
  next.onclick = () => load(page+1);
  panel.addEventListener('toggle',() => { if (panel.open) void load(); });
  dialog.addEventListener('cancel',event => { event.preventDefault(); if (!saving) dismiss(); });
  return {selectCompany};
};
