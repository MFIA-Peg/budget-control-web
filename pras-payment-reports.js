window.createPrasPaymentReports = ({ rpc, feedback, execution }) => {
  const $ = selector => document.querySelector(selector);
  const panel = $('#payment-reports');
  const form = $('#payment-report-filter');
  const table = $('#payment-report-table');
  const rows = $('#payment-report-rows');
  const history = $('#payment-report-history');
  const events = $('#payment-report-events');
  const more = $('#payment-report-more');
  const prev = $('#payment-report-prev');
  const next = $('#payment-report-next');
  const summary = '#payment-report-feedback';
  const detail = '#payment-report-history-feedback';
  const pageSize = 25;
  const integerAmount = new Intl.NumberFormat('en-SA', {maximumFractionDigits:0});
  function amount(value){
    const match=String(value).match(/^(-?)(\d+)(?:\.(\d{1,2}))?$/);
    if(!match)return 'Unavailable';
    return match[1]+integerAmount.format(BigInt(match[2]))+'.'+(match[3]||'').padEnd(2,'0');
  }
  const dateTime = new Intl.DateTimeFormat('en-GB', { timeZone:'Asia/Riyadh', dateStyle:'medium', timeStyle:'short' });
  const statuses = {
    pending_finance:'Pending Finance', pending_treasury:'Pending Treasury Allocation',
    pending_executive:'Pending Executive Approval 1', pending_executive_second:'Pending Executive Approval 2',
    approved:'Approved for Payment', returned:'Returned for Correction', paid:'Paid'
  };
  const labels = {
    submitted:'Submitted', resubmitted:'Resubmitted', withdrawn:'Withdrawn',
    finance_approved:'Finance Approved', finance_returned:'Finance Returned for Correction',
    pending_treasury:'Finance Approved and Sent to Treasury', returned:'Rejected and Returned for Correction',
    treasury_allocated:'Treasury Allocated', executive_approved:'Executive Approved',
    executive_first_approved:'Executive 1 Approved', executive_second_approved:'Executive 2 Approved',
    funding_selected:'Finance Selected Funding', treasury_returned:'Treasury Returned for Correction',
    executive_first_returned:'Executive 1 Returned for Correction', executive_second_returned:'Executive 2 Returned for Correction',
    payment_scheduled:'Payment Scheduled', cash_payment_confirmed:'Cash Payment Confirmed',
    bank_submission_confirmed:'Treasury Confirmed Bank Upload', bank_authorization_confirmed:'Finance Confirmed Bank Authorization',
    payment_recorded:'Payment Recorded', payment_returned_for_reapproval:'Returned for Reapproval'
  };
  let company;
  let filters;
  let page = 0;
  let totals=null;
  let query = 0;
  let historyQuery = 0;
  let activeRecord;
  let before;

  function action(label, onClick) {
    const control = document.createElement('button');
    control.type = 'button';
    control.textContent = label;
    control.onclick = onClick;
    return control;
  }

  function renderRow(record) {
    const row = document.createElement('tr');
    const values = [record.reference,record.beneficiary,record.funding_account,record.department,record.project,record.amount_sar==null?'Unconverted · '+(record.currency||'')+' '+(record.original_amount||''):amount(record.amount_sar),
      statuses[record.status] || record.status,record.report_date,filters.p_view === 'paid' ? record.payment_reference : record.due_date];
    for (const [index,value] of values.entries()) {
      const cell = document.createElement('td');
      cell.textContent = value || '—';
      if (index === 5) cell.className = 'pras-review-amount';
      row.append(cell);
    }
    const actions = document.createElement('td');
    const buttons = document.createElement('div');
    buttons.className = 'pras-actions';
    buttons.append(action('Approval History', () => openHistory(record)));
    if (record.status === 'paid') buttons.append(execution.proofButton(record.id,summary));
    actions.append(buttons);
    row.append(actions);
    return row;
  }

  function clearRows() {
    rows.replaceChildren();
    table.hidden = true;
    prev.hidden = true;
    next.hidden = true;
  }

  function describeDates() {
    $('#payment-report-term-label').hidden = form.elements.dimension.value === 'all';
    form.elements.term.disabled = form.elements.dimension.value === 'all';
    const title = form.elements.view.value === 'paid' ? 'Paid' : 'Submitted';
    $('#payment-report-from-label').textContent = title + ' From';
    $('#payment-report-to-label').textContent = title + ' To';
  }

  async function fetchPage(target) {
    if (!company || !filters || !panel.open) return;
    const current = ++query;
    clearRows();
    feedback(summary,'Loading payment report…');
    try {
      const result=await rpc('payment_report_page',{...filters,p_company:company,p_page:target,p_include_totals:target===0});
      if (current !== query) return;
      if(!Array.isArray(result?.rows)||result.rows.length>pageSize+1)throw Error('Invalid payment report page.');
      if(target===0){
        if(!result.totals||!Number.isSafeInteger(result.totals.count)||!Number.isSafeInteger(result.totals.unconverted_count))throw Error('Invalid report totals.');
        totals=result.totals;
      }
      const records=result.rows;
      page = target;
      $('#payment-report-date').textContent = filters.p_view === 'paid' ? 'Paid On' : 'Submitted';
      $('#payment-report-reference').textContent = filters.p_view === 'paid' ? 'Payment Reference' : 'Due Date';
      rows.replaceChildren(...records.slice(0,pageSize).map(renderRow));
      table.hidden=records.length===0;
      prev.hidden=target===0;
      next.hidden=records.length<=pageSize;
      const description=totals?totals.count+' matching requests · Known SAR total '+amount(totals.amount_sar)+(totals.unconverted_count?' · '+totals.unconverted_count+' unconverted requests excluded from SAR total':'')+' · ':'';
      feedback(summary,records.length?description+'Page '+(target+1):description+'No payment requests match the filters.');
    } catch (error) {
      if (current !== query) return;
      prev.hidden = page === 0;
      feedback(summary,error.message,true);
    }
  }

  function applyFilters() {
    const from = form.elements.from.value || null;
    const to = form.elements.to.value || null;
    form.elements.to.setCustomValidity(from && to && from>to ? 'Choose an end date on or after the start date.' : '');
    if (!form.reportValidity()) return;
    totals=null;
    filters = {p_view:form.elements.view.value,p_from:from,p_to:to,p_dimension:form.elements.dimension.value,p_term:form.elements.term.value.trim() || null};
    return fetchPage(0);
  }

  function closeHistory() {
    ++historyQuery;
    activeRecord = undefined;
    before = null;
    events.replaceChildren();
    more.hidden = true;
    more.disabled = false;
    more.textContent = 'Load Older Events';
    feedback(detail,'');
    if (history.open) history.close();
  }

  function openHistory(record) {
    closeHistory();
    activeRecord = record;
    $('#payment-report-history-title').textContent = 'Approval History · ' + record.reference;
    history.showModal();
    return fetchHistory();
  }

  async function fetchHistory() {
    if (!company || !activeRecord || !history.open) return;
    const current = ++historyQuery;
    const isFirst = before === null;
    more.disabled = true;
    feedback(detail,'Loading approval history…');
    try {
      const result = await rpc('payment_report_history',{p_company:company,p_id:activeRecord.id,p_before:before});
      if (current !== historyQuery || !history.open) return;
      const entries = result.slice(0,pageSize);
      for (const item of entries) {
        const event = document.createElement('li');
        const label = labels[item.event] || item.event.replaceAll('_',' ');
        event.textContent = [dateTime.format(new Date(item.recorded_at)),label,item.note].filter(Boolean).join(' · ');
        events.append(event);
      }
      before = entries.at(-1)?.cursor ?? before;
      more.hidden = result.length <= pageSize;
      more.textContent = 'Load Older Events';
      feedback(detail,isFirst && entries.length === 0 ? 'No approval events are available.' : '');
    } catch (error) {
      if (current !== historyQuery || !history.open) return;
      more.hidden = false;
      more.textContent = isFirst ? 'Retry' : 'Load Older Events';
      feedback(detail,error.message,true);
    } finally {
      if (current === historyQuery) more.disabled = false;
    }
  }

  function selectCompany(assignment) {
    const selected = ['finance','treasury','accounting'].includes(assignment?.role) ? assignment.id : undefined;
    if (selected === company) return;
    company = selected;
    ++query;
    clearRows();
    closeHistory();
    form.reset();
    form.elements.to.setCustomValidity('');
    filters = undefined;
    totals=null;
    page = 0;
    describeDates();
    feedback(summary,'');
    panel.hidden = !company;
    if (!company) panel.open = false;
    if (company && panel.open) return applyFilters();
  }

  form.oninput = () => { form.elements.to.setCustomValidity(''); describeDates(); };
  form.onsubmit = event => { event.preventDefault(); return applyFilters(); };
  panel.addEventListener('toggle',() => {
    if (panel.open && company) void applyFilters();
    else { ++query; clearRows(); closeHistory(); }
  });
  prev.onclick = () => fetchPage(page-1);
  next.onclick = () => fetchPage(page+1);
  more.onclick = fetchHistory;
  history.addEventListener('close',() => { if (!history.open) closeHistory(); });
  return {selectCompany};
};
