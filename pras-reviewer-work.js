window.createPrasReviewerWork = ({rpc}) => {
  const panel = document.querySelector('#reviewer-work');
  const summary = document.querySelector('#reviewer-work-summary');
  const labels = {payments:'Payments for review',execution:'Payments for execution',transfers:'Treasury transfers',incoming_transfers:'Incoming transfers',cash_receipts:'Receipts',fx_rates:'FX quotes',
    overdrafts:'Overdraft facilities',opening_balances:'Opening balances',beneficiaries:'Beneficiaries',bank_accounts:'Bank accounts'};
  let selected, version = 0, timer;

  async function refresh() {
    const id = ++version;
    try {
      const counts = await rpc('reviewer_work',{p_company:selected.id});
      if (id !== version) return;
      const pending = Object.entries(labels).filter(([key]) => counts[key]>0);
      summary.textContent = pending.length ? pending.map(([key,label]) => label + ' (' + counts[key] + ')').join(' · ') : 'No pending work for your role.';
    } catch {
      if (id === version) summary.textContent = 'Pending work could not be counted. Refresh to try again.';
    }
  }

  function selectCompany(assignment) {
    ++version;
    clearInterval(timer);
    selected = assignment?.role ? assignment : undefined;
    panel.hidden = !selected;
    summary.textContent = '';
    if (!selected) return;
    void refresh();
    timer = setInterval(() => { if (!document.hidden) void refresh(); },60000);
  }

  return {selectCompany};
};
