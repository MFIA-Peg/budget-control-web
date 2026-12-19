window.createPrasTreasuryReceipts = ({ rpc, feedback, refreshAccounts }) => {
  const $ = selector => document.querySelector(selector);
  const panel = $('#treasury-receipts');
  const form = $('#receipt-form');
  const dialog = $('#receipt-dialog');
  const close = $('#receipt-close');
  const previous = $('#receipt-prev');
  const next = $('#receipt-next');
  const list = $('#receipt-list');
  const listFeedback = '#receipt-list-feedback';
  const formFeedback = '#receipt-form-feedback';
  const labels = {pending_finance:'Pending Finance Approval',approved:'Approved',returned:'Returned'};
  const amount = new Intl.NumberFormat('en-SA',{minimumFractionDigits:2,maximumFractionDigits:2});
  const fields = form.elements;
  let company, task;
  let page = 0, query = 0, dialogVersion = 0;
  let saving = false;

  function action(label, handler) {
    const button = document.createElement('button');
    button.type = 'button';
    button.textContent = label;
    button.onclick = handler;
    return button;
  }

  function render(item) {
    const row = document.createElement('li');
    row.textContent = [item.record_number,item.receipt_reference,item.received_on,item.account_label,item.payer,
      'SAR ' + amount.format(item.amount_sar),labels[item.status],item.decision_note].filter(Boolean).join(' · ') + ' ';
    if (item.can_decide) row.append(action('Approve',() => show('approve',item)),action('Return',() => show('return',item)));
    return row;
  }

  async function load(targetPage = 0, message = '') {
    if (!company || !panel.open) return;
    const id = ++query;
    list.replaceChildren();
    previous.hidden = true;
    next.hidden = true;
    feedback(listFeedback,'Loading treasury receipts…');
    try {
      const result = await rpc('treasury_receipts',{p_company:company.id,p_page:targetPage});
      if (id !== query) return;
      page = targetPage;
      list.replaceChildren(...result.slice(0,25).map(render));
      previous.hidden = targetPage === 0;
      next.hidden = result.length <= 25;
      feedback(listFeedback,message || (result.length ? '' : 'No treasury receipts for this company.'));
    } catch (error) {
      if (id === query) feedback(listFeedback,error.message,true);
    }
  }

  const canonicalClient=fields.namedItem('canonical_client');
  const clientSearch=fields.namedItem('canonical_client_search');
  const payerField=fields.namedItem('payer');
  let clientSearchToken=0;
  async function searchClients() {
    if (task?.kind!=='record') return;
    const v=dialogVersion, token=++clientSearchToken;
    const selected=canonicalClient.value, label=canonicalClient.selectedOptions[0]?.textContent;
    const records=await rpc('canonical_receipt_clients',{p_company:task.assignment.id,p_query:clientSearch.value,p_page:0}).catch(()=>[]);
    if(v!==dialogVersion||token!==clientSearchToken)return;
    canonicalClient.replaceChildren(new Option('Enter payer manually',''),...records.map(row=>new Option(row.name,row.id)));
    if(selected&&!records.some(row=>row.id===selected)) canonicalClient.append(new Option(label,selected));
    canonicalClient.value=selected;
  }
  clientSearch.oninput=()=>void searchClients();
  canonicalClient.onchange=()=>{
    payerField.disabled=!!canonicalClient.value;
    payerField.required=!canonicalClient.value;
  };
  function dismiss() {
    ++dialogVersion;
    task = undefined;
    form.reset();
    canonicalClient.replaceChildren(new Option('Enter payer manually',''));
    feedback(formFeedback,'');
    if (dialog.open) dialog.close();
  }

  function show(kind,item) {
    if (!company || saving) return;
    dismiss();
    const entry = kind === 'record';
    task = {kind,item,assignment:company,id:entry ? crypto.randomUUID() : item.id};
    $('#receipt-entry').hidden = !entry;
    $('#receipt-note').hidden = entry;
    for (const name of ['date','amount','reference','payer']) {
      fields.namedItem(name).required = entry;
      fields.namedItem(name).disabled = !entry;
    }
    const note = fields.namedItem('note');
    note.disabled = entry;
    note.required = kind === 'return';
    const title = entry ? 'Record Treasury Receipt' : kind === 'approve' ? 'Approve Treasury Receipt' : 'Return Treasury Receipt';
    $('#receipt-title').textContent = title;
    $('#receipt-submit').textContent = entry ? 'Send to Finance' : title;
    $('#receipt-record').textContent = entry ? item.label : [item.receipt_reference,item.account_label,item.payer,'SAR ' + amount.format(item.amount_sar)].join(' · ');
    dialog.showModal();
    if(entry)void searchClients();
  }

  function selectCompany(assignment) {
    const selected = ['treasury','finance'].includes(assignment?.role) ? assignment : undefined;
    if (selected?.id === company?.id && selected?.role === company?.role) return;
    ++query;
    dismiss();
    company = selected;
    page = 0;
    list.replaceChildren();
    previous.hidden = true;
    next.hidden = true;
    feedback(listFeedback,'');
    if (!company) panel.open = false;
    if (company && panel.open) void load();
  }

  form.onsubmit = async event => {
    event.preventDefault();
    if (!task || saving) return;
    const {kind,item,assignment,id} = task;
    const current = dialogVersion;
    const value = field => fields.namedItem(field).value;
    const params = {p_company:assignment.id,p_id:id};
    const entry = kind === 'record';
    const client=entry?canonicalClient.value:'';
    if (entry) Object.assign(params,{p_account:item.id,p_on:value('date'),p_amount:value('amount'),
      p_reference:value('reference'),...(client?{p_customer:client}:{p_payer:value('payer')})});
    else Object.assign(params,{p_decision:kind,p_note:value('note')});
    saving = true;
    close.disabled = true;
    const submit = event.submitter;
    submit.disabled = true;
    feedback(formFeedback,'');
    try {
      if (current !== dialogVersion) return;
      await rpc(entry ? (client?'submit_canonical_client_receipt':'submit_treasury_receipt') : 'decide_treasury_receipt',params);
      if (current !== dialogVersion) return;
      dismiss();
      const message = entry ? 'Receipt sent to Finance.' : kind === 'approve' ? 'Receipt approved and account balance updated.' : 'Receipt returned to Treasury.';
      panel.open = true;
      if (kind === 'approve') void refreshAccounts(assignment);
      await load(0,message);
    } catch (error) {
      if (current === dialogVersion) feedback(formFeedback,error.message,true);
    } finally {
      submit.disabled = false;
      close.disabled = false;
      saving = false;
    }
  };

  panel.addEventListener('toggle',() => { if (panel.open && company && !saving) void load(); });
  dialog.addEventListener('cancel',event => { event.preventDefault(); if (!saving) dismiss(); });
  close.onclick = dismiss;
  previous.onclick = () => load(page-1);
  next.onclick = () => load(page+1);
  $('#receipt-refresh').onclick = () => load();
  return {selectCompany,record:account => { if (company?.role === 'treasury') show('record',account); }};
};
