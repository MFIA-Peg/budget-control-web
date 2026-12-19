window.createPrasTreasuryStatement = ({ rpc, feedback }) => {
  const $ = selector => document.querySelector(selector);
  const dialog = $('#treasury-statement-dialog');
  const form = $('#treasury-statement-filter');
  const totals = $('#treasury-statement-totals');
  const rows = $('#treasury-statement-rows');
  const table = $('#treasury-statement-table');
  const previous = $('#treasury-statement-prev');
  const next = $('#treasury-statement-next');
  const status = '#treasury-statement-feedback';
  const numeric = new Intl.NumberFormat('en-SA',{minimumFractionDigits:2,maximumFractionDigits:2});
  const fields = [
    ['Opening Balance','opening_sar'],['Receipts','receipts_sar'],['Payments','payments_sar'],['Transfers In','transfers_in_sar'],['Transfers Out','transfers_out_sar'],['Balance Adjustments','adjustments_sar'],['Closing Balance','closing_sar'],
    ['Current Balance','current_balance_sar'],['Reserved Now','reserved_sar'],['Minimum Balance','minimum_sar'],['Overdraft Limit','overdraft_limit_sar'],['Overdraft Used','overdraft_used_sar'],['Available Now','available_sar']
  ];
  const observed = $('#treasury-observed-balance');
  const reconciliation = $('#treasury-reconciliation');
  const difference = $('#treasury-reconciliation-result');
  let closing;
  let filter;
  let account;
  let page = 0;
  let query = 0;

  function clearResults() {
    table.hidden = true;
    reconciliation.hidden = true;
    closing = undefined;
    previous.hidden = true;
    next.hidden = true;
    totals.replaceChildren();
    rows.replaceChildren();
  }

  function renderTotal(result,[label,key]) {
    const group = document.createElement('div');
    const title = document.createElement('dt');
    const value = document.createElement('dd');
    title.textContent = label;
    value.textContent = 'SAR ' + numeric.format(result[key]);
    group.append(title,value);
    return group;
  }

  function renderMovement(item) {
    const row = document.createElement('tr');
    const label = {receipt:'Receipt',payment:'Payment',payroll:'Payroll',transfer_in:'Transfer In',transfer_out:'Transfer Out',adjustment:'Balance Adjustment'}[item.kind];
    for (const text of [item.movement_on,item.reference,label,numeric.format(item.amount_sar),numeric.format(item.balance_sar)]) {
      const cell = document.createElement('td');
      cell.textContent = text;
      row.append(cell);
    }
    return row;
  }

  async function load(targetPage) {
    if (!account || !filter || !dialog.open) return;
    const id = ++query;
    clearResults();
    feedback(status,'Loading account statement…');
    try {
      const data = await rpc('treasury_statement',{...filter,p_company:account.company,p_account:account.id,p_page:targetPage});
      if (id !== query || !dialog.open) return;
      page = targetPage;
      closing = Number(data.closing_sar);
      reconciliation.hidden = !Number.isFinite(closing);
      reconcile();
      totals.replaceChildren(...fields.map(field => renderTotal(data,field)));
      rows.replaceChildren(...data.items.slice(0,25).map(renderMovement));
      table.hidden = data.items.length === 0;
      previous.hidden = targetPage === 0;
      next.hidden = data.items.length <= 25;
      feedback(status,data.items.length ? 'Page ' + (targetPage+1) : 'No posted movements for the selected dates.');
    } catch (error) {
      if (id === query && dialog.open) feedback(status,error.message,true);
    }
  }

  function apply() {
    const from = form.elements.from.value || null;
    const to = form.elements.to.value || null;
    form.elements.to.setCustomValidity(from && to && from>to ? 'Choose an end date on or after the start date.' : '');
    if (!form.reportValidity()) return;
    observed.value = '';
    filter = {p_from:from,p_to:to};
    return load(0);
  }

  function reset() {
    ++query;
    filter = undefined;
    account = undefined;
    form.reset();
    form.elements.to.setCustomValidity('');
    clearResults();
    feedback(status,'');
    if (dialog.open) dialog.close();
  }

  function open(assignment,record) {
    reset();
    account = {company:assignment.id,id:record.id};
    $('#treasury-reconciliation-label').textContent = record.account_type === 'cash' ? 'Counted Cash Balance (SAR)' : 'Bank Statement Closing Balance (SAR)';
    $('#treasury-statement-title').textContent = 'Treasury Account Statement · ' + record.label;
    dialog.showModal();
    return apply();
  }

  function reconcile() {
    if (observed.value === '' || !observed.validity.valid || !Number.isFinite(closing)) {
      difference.textContent = 'Compare the observed amount with the ledger closing balance for the selected dates.';
      return;
    }
    const actual = Math.round(observed.valueAsNumber * 100);
    const expected = Math.round(closing * 100);
    difference.textContent = actual === expected ? 'Balances match.'
      : (actual > expected ? 'Surplus SAR ' : 'Shortfall SAR ') + numeric.format(Math.abs(actual-expected)/100);
  }

  observed.oninput = reconcile;
  form.oninput = () => form.elements.to.setCustomValidity('');
  form.onsubmit = event => { event.preventDefault(); return apply(); };
  previous.onclick = () => load(page-1);
  next.onclick = () => load(page+1);
  $('#treasury-statement-close').onclick = reset;
  dialog.addEventListener('close',() => { if (!dialog.open) reset(); });
  return {open,reset};
};
