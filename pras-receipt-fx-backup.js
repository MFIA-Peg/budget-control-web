window.createPrasReceiptFxBackup = ({rpc, feedback, confirmReviewIdentity}) => {
  const panel = document.createElement('section');
  panel.className = 'panel pras-panel';
  panel.hidden = true;
  panel.setAttribute('aria-labelledby','receipt-fx-backup-title');
  panel.innerHTML = `
    <div class="pras-toolbar"><h2 id="receipt-fx-backup-title">Act on Behalf: Receipts and FX</h2>
      <button type="button" data-refresh>Refresh</button></div>
    <p class="muted">Review an existing Treasury receipt or FX quote for the Finance role. The submitter cannot review the same record.</p>
    <div class="pras-form-row">
      <label>Company <select name="company"></select></label>
      <label>Queue <select name="kind"><option value="receipt">Treasury Receipts</option><option value="fx">FX Quotes</option></select></label>
    </div>
    <p class="pras-feedback" id="receipt-fx-backup-feedback" role="status"></p>
    <div class="table-wrap" data-table tabindex="0" role="region" aria-label="Outstanding Finance reviews" hidden>
      <table><thead><tr><th>Reference</th><th>Details</th><th>Date</th><th>Amount / Rate</th><th>Submitted By</th><th>Action</th></tr></thead><tbody></tbody></table>
    </div>
    <div class="pras-actions"><button type="button" data-prev hidden>Previous</button><button type="button" data-next hidden>Next</button></div>
    <details data-history-panel hidden><summary>Recent Receipt and FX Backup Reviews</summary><ul></ul></details>`;
  const dialog = document.createElement('dialog');
  dialog.setAttribute('aria-labelledby','receipt-fx-backup-dialog-title');
  dialog.innerHTML = `
    <h2 id="receipt-fx-backup-dialog-title">Act on Behalf: Finance Review</h2>
    <p data-description class="muted"></p>
    <form class="pras-form">
      <label>Decision <select name="decision" required><option value="approve">Approve</option><option value="return">Return to Treasury</option></select></label>
      <label>Reason for Acting on Behalf <textarea name="reason" maxlength="1000" required></textarea></label>
      <label>Review Note <textarea name="note" maxlength="500"></textarea></label>
      <label>Authenticator Code <input name="code" inputmode="numeric" autocomplete="one-time-code" pattern="[0-9]{6}" maxlength="6" required></label>
      <p class="pras-feedback" id="receipt-fx-backup-form-feedback" role="status"></p>
      <div class="pras-actions"><button type="button" data-close>Close</button><button type="submit">Confirm</button></div>
    </form>`;
  const anchor = document.querySelector('#beneficiary-review');
  const host = anchor?.parentElement || document.querySelector('#payments-workspace');
  if (anchor) anchor.before(panel);
  else host.append(panel);
  host.append(dialog);
  const $ = selector => panel.querySelector(selector);
  const company = $('select[name=company]'), kind = $('select[name=kind]'), rows = $('tbody'), history = $('ul');
  const form = dialog.querySelector('form'), submit = form.querySelector('button[type=submit]'), close = form.querySelector('[data-close]');
  const message = (text,error=false) => feedback('#receipt-fx-backup-feedback',text,error);
  const formMessage = (text,error=false) => feedback('#receipt-fx-backup-form-feedback',text,error);
  const formatAmount = (entry,type) => type==='receipt' ? entry.amount + ' SAR' : entry.amount + ' SAR / ' + entry.currency;
  const describes = (entry,type) => type==='receipt'
    ? [entry.intercompany ? 'Intercompany receipt' : 'Treasury receipt', entry.payer, entry.account].filter(Boolean).join(' · ')
    : 'Market Quote · ' + entry.currency;
  let generation = 0, request = 0, page = 0, selected, busy = false;
  function reset() {
    generation++;
    request++;
    page=0;
    selected=undefined;
    company.replaceChildren();
    kind.value='receipt';
    rows.replaceChildren();
    history.replaceChildren();
    $('[data-history-panel]').hidden=true;
    panel.hidden=true;
    if (dialog.open) dialog.close();
    form.reset();
    message('');
  }
  async function refresh(target=page,preserveMessage=false) {
    const id=generation, next=++request, co=company.value, type=kind.value;
    if (!co || panel.hidden) return;
    rows.replaceChildren();
    $('[data-table]').hidden=true;
    $('[data-prev]').hidden=$('[data-next]').hidden=true;
    history.replaceChildren();
    $('[data-history-panel]').hidden=true;
    if (!preserveMessage) message('Loading…');
    const valid=()=>id===generation&&next===request&&co===company.value&&type===kind.value;
    const lookup=rpc('receipt_fx_backup_history',{p_company:co,p_kind:type}).then(result=>{
      if (!valid()) return;
      for (const entry of result) {
        const row=document.createElement('li');
        row.textContent=[new Date(entry.occurred_at).toLocaleString('en-SA',{timeZone:'Asia/Riyadh'})+' (Riyadh)',
          entry.reference,entry.actor+' on behalf of Finance',entry.decision==='approve'?'Approved':'Returned',entry.reason].join(' · ');
        history.append(row);
      }
      $('[data-history-panel]').hidden=!result.length;
    }).catch(()=>{});
    try {
      const result=await rpc('receipt_fx_backup_queue',{p_company:co,p_kind:type,p_page:target});
      if (!valid()) return;
      if (!result.length && target>0) return refresh(target-1,preserveMessage);
      page=target;
      for (const entry of result.slice(0,25)) {
        const row=document.createElement('tr');
        const cols=[entry.reference,describes(entry,type),entry.date,formatAmount(entry,type),entry.submitted_by||'Unavailable'];
        for (const value of cols) row.insertCell().textContent=value;
        const button=document.createElement('button');
        button.type='button';
        button.textContent='Act on Behalf';
        button.onclick=()=>open(entry,co,type);
        row.insertCell().append(button);
        rows.append(row);
      }
      $('[data-table]').hidden=!rows.children.length;
      $('[data-prev]').hidden=!page;
      $('[data-next]').hidden=result.length<26;
      if (!preserveMessage) message(result.length ? '' : 'No eligible Finance reviews in this company.');
    } catch(error) {
      if (valid()) message(error.message,true);
    }
    await lookup;
  }
  function open(entry,co,type) {
    if (busy) return;
    selected={entry,co,type};
    form.reset();
    form.elements.decision.options[0].disabled=!entry.can_approve;
    form.elements.decision.value=entry.can_approve?'approve':'return';
    dialog.querySelector('[data-description]').textContent=[entry.reference,describes(entry,type),entry.date,formatAmount(entry,type)].join(' · ');
    formMessage('');
    form.elements.note.required=form.elements.decision.value==='return';
    dialog.showModal();
  }
  form.elements.decision.onchange=()=>{ form.elements.note.required=form.elements.decision.value==='return'; };
  form.addEventListener('submit',async event=>{
    event.preventDefault();
    if (!selected||busy) return;
    const {entry,co,type}=selected, id=generation;
    const decision=form.elements.decision.value, reason=form.elements.reason.value.trim(), note=form.elements.note.value.trim();
    if (!reason || (decision==='return' && !note)) {
      formMessage('Enter a backup reason and a review note when returning the review.',true);
      return;
    }
    busy=true;
    submit.disabled=close.disabled=true;
    formMessage('Verifying your identity…');
    try {
      await confirmReviewIdentity(form.elements.code.value);
      if (id!==generation||co!==company.value||type!==kind.value) return;
      await rpc('receipt_fx_backup_act',{p_company:co,p_kind:type,p_id:entry.id,p_revision:entry.revision_token,
        p_decision:decision,p_reason:reason,p_note:note||null});
      if (id!==generation||co!==company.value||type!==kind.value) return;
      dialog.close();
      message('Finance decision recorded under your name.');
      await refresh(page,true);
    } catch(error) {
      if (id===generation&&dialog.open) formMessage(error.message,true);
    } finally {
      form.elements.code.value='';
      busy=false;
      submit.disabled=close.disabled=false;
    }
  });
  dialog.addEventListener('cancel',event=>{if(busy)event.preventDefault();});
  close.onclick=()=>dialog.close();
  company.onchange=kind.onchange=()=>{if(dialog.open)dialog.close();void refresh(0);};
  $('[data-refresh]').onclick=()=>{void refresh();};
  $('[data-prev]').onclick=()=>{if(page)void refresh(page-1);};
  $('[data-next]').onclick=()=>{void refresh(page+1);};
  async function initialize() {
    const id=generation;
    try {
      const options=await rpc('payment_backup_companies');
      if (id!==generation||!options.length) return;
      company.replaceChildren(...options.map(x=>new Option(x.label,x.id)));
      panel.hidden=false;
      void refresh(0);
    } catch {
      // An unavailable optional panel must not interfere with normal workflows.
    }
  }
  return {initialize,reset};
};
