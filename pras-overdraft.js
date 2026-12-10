window.createPrasOverdraft = ({rpc,feedback,confirmReviewIdentity,refreshAccounts}) => {
  const $ = selector => document.querySelector(selector);
  const panel = $('#overdraft-facilities');
  const list = $('#overdraft-list');
  const dialog = $('#overdraft-dialog');
  const form = $('#overdraft-form');
  const close = $('#overdraft-close');
  const previous = $('#overdraft-prev');
  const next = $('#overdraft-next');
  const status = '#overdraft-feedback';
  const notice = '#overdraft-action-feedback';
  const labels = {pending_finance:'Pending Finance Approval',approved:'Active',scheduled:'Scheduled',
    returned:'Returned',expired:'Expired',terminated:'Ended'};
  let company, task, page = 0, query = 0, dialogVersion = 0, saving = false;

  function describe(item) {
    return [item.label,item.limit_sar && 'SAR ' + item.limit_sar,item.effective_on,item.expires_on,item.facility_reference].filter(Boolean).join(' · ');
  }

  function button(text,action) {
    const control = document.createElement('button');
    control.type = 'button';
    control.textContent = text;
    control.onclick = action;
    return control;
  }

  function render(item) {
    const row = document.createElement('li');
    row.textContent = [describe(item),labels[item.status],item.note].filter(Boolean).join(' · ') + ' ';
    if (item.actionable) row.append(button('Approve',() => show('approve',item)),button('Return',() => show('return',item)));
    if (item.can_terminate) row.append(button('End Facility',() => show('terminate',item)));
    return row;
  }

  function clear() {
    list.replaceChildren();
    previous.hidden = true;
    next.hidden = true;
  }

  async function load(target = 0, message = '') {
    if (!company || !panel.open) return;
    const id = ++query;
    clear();
    feedback(status,'Loading overdraft facilities…');
    try {
      const items = await rpc('overdraft_facilities',{p_company:company.id,p_page:target});
      if (id !== query) return;
      page = target;
      list.replaceChildren(...items.slice(0,25).map(render));
      previous.hidden = page === 0;
      next.hidden = items.length <= 25;
      feedback(status,message || (items.length ? '' : 'No overdraft facilities for this company.'));
    } catch (error) {
      if (id === query) feedback(status,error.message,true);
    }
  }

  function dismiss() {
    ++dialogVersion;
    task = undefined;
    form.reset();
    feedback(notice,'');
    if (dialog.open) dialog.close();
  }

  function show(action,item) {
    if (!company || saving) return;
    dismiss();
    const entry = action === 'submit';
    task = {action,item,assignment:company,id:entry ? crypto.randomUUID() : item.id};
    $('#overdraft-title').textContent = {submit:'Request Overdraft Facility',approve:'Approve Overdraft Facility',
      return:'Return Overdraft Request',terminate:'End Overdraft Facility'}[action];
    $('#overdraft-description').textContent = describe(item);
    $('#overdraft-fields').hidden = !entry;
    $('#overdraft-note').hidden = entry;
    for (const name of ['limit','start','end','reference']) {
      form.elements.namedItem(name).disabled = !entry;
      form.elements.namedItem(name).required = entry;
    }
    const note = form.elements.namedItem('note');
    note.disabled = entry;
    note.required = action === 'return' || action === 'terminate';
    dialog.showModal();
  }

  function selectCompany(assignment) {
    const nextCompany = ['treasury','finance'].includes(assignment?.role) ? assignment : undefined;
    if (nextCompany?.id === company?.id && nextCompany?.role === company?.role) return;
    ++query;
    dismiss();
    company = nextCompany;
    clear();
    feedback(status,'');
    if (!company) panel.open = false;
    else if (panel.open) void load();
  }

  form.onsubmit = async event => {
    event.preventDefault();
    if (!task || saving) return;
    const {id,action,item,assignment} = task;
    const version = dialogVersion;
    const value = name => form.elements.namedItem(name).value;
    const entry = action === 'submit';
    const params = {p_company:assignment.id,p_id:id};
    if (entry) Object.assign(params,{p_account:item.id,p_limit:value('limit'),p_start:value('start'),p_end:value('end'),p_reference:value('reference')});
    else Object.assign(params,{p_action:action,p_note:value('note') || null});
    const submit = event.submitter;
    saving = true;
    close.disabled = true;
    submit.disabled = true;
    try {
      await confirmReviewIdentity(value('code'));
      if (version !== dialogVersion) return;
      await rpc(entry ? 'submit_overdraft' : 'decide_overdraft',params);
      if (version !== dialogVersion) return;
      dismiss();
      panel.open = true;
      if (action==='approve' || action==='terminate') void refreshAccounts(assignment);
      const message = {submit:'Facility sent to Finance.',approve:'Overdraft facility approved.',
        return:'Facility returned to Treasury.',terminate:'Overdraft facility ended.'}[action];
      await load(0,message);
    } catch (error) {
      if (version === dialogVersion) feedback(notice,error.message,true);
    } finally {
      form.elements.namedItem('code').value = '';
      close.disabled = false;
      submit.disabled = false;
      saving = false;
    }
  };
  panel.addEventListener('toggle',() => { if (panel.open && company && !saving) void load(); });
  $('#overdraft-refresh').onclick = () => load();
  previous.onclick = () => load(page-1);
  next.onclick = () => load(page+1);
  close.onclick = dismiss;
  dialog.addEventListener('cancel',event => { event.preventDefault(); if (!saving) dismiss(); });
  return {selectCompany,requestFacility:account => { if (company?.role==='treasury' && account.account_type==='bank') show('submit',account); }};
};
