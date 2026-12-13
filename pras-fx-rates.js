window.createPrasFxRates = ({rpc,feedback,confirmReviewIdentity}) => {
  const $ = selector => document.querySelector(selector);
  const panel = $('#fx-rate-panel');
  const dialog = $('#fx-rate-dialog');
  const form = $('#fx-rate-form');
  const lookup = $('#fx-rate-lookup');
  const sourceLink = $('#fx-quote-source-link');
  const referenceOrigin = 'https://api.frankfurter.dev';
  const sourcePrefix = 'IMF via Frankfurter · ';
  const create = $('#fx-rate-new');
  const close = $('#fx-rate-close');
  const prev = $('#fx-rate-prev');
  const next = $('#fx-rate-next');
  const list = $('#fx-rate-list');
  const status = '#fx-rate-feedback';
  const notice = '#fx-rate-action-feedback';
  let company, task, page = 0, query = 0, version = 0, saving = false;
  let lookupRequest, importedSource;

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

  function stopLookup() {
    lookupRequest?.abort();
    lookupRequest = undefined;
    lookup.disabled = false;
  }

  function showSource(value) {
    const candidate = value?.startsWith(sourcePrefix) ? value.slice(sourcePrefix.length) : '';
    let url;
    try { url = new URL(candidate); } catch {}
    sourceLink.hidden = !(url?.origin === referenceOrigin && /^\/v2\/providers\/imf\/rate\/[a-z]{3}\/sar$/.test(url.pathname)
      && !url.username && !url.password && validDate(url.searchParams.get('date'))
      && [...url.searchParams.keys()].length===1);
    if (sourceLink.hidden) sourceLink.removeAttribute('href');
    else sourceLink.href = url.href;
  }

  function validDate(value) {
    if (typeof value !== 'string' || !/^\d{4}-\d{2}-\d{2}$/.test(value)) return false;
    const date = new Date(value);
    return Number.isFinite(date.valueOf()) && date.toISOString().slice(0,10) === value;
  }

  lookup.onclick = async () => {
    if (task?.action !== 'submit' || saving || lookupRequest) return;
    const field = name => form.elements.namedItem(name);
    const currency = field('currency').value.trim().toUpperCase();
    const requested = field('date').value;
    if (!/^[A-Z]{3}$/.test(currency) || currency === 'SAR') {
      feedback(notice,'Select a foreign currency such as USD or EUR.',true);
      return;
    }
    if (requested && !validDate(requested)) {
      feedback(notice,'Enter a valid quote date or leave it blank for the latest rate.',true);
      return;
    }
    const url = new URL('/v2/providers/imf/rate/' + currency.toLowerCase() + '/sar',referenceOrigin);
    if (requested) url.searchParams.set('date',requested);
    const controller = new AbortController();
    lookupRequest = controller;
    lookup.disabled = true;
    const timeout = setTimeout(() => controller.abort(),8000);
    feedback(notice,'Loading the IMF reference rate…');
    try {
      const response = await fetch(url,{signal:controller.signal,credentials:'omit',referrerPolicy:'no-referrer'});
      if (!response.ok) throw new Error('No IMF rate was returned. Open the SAMA bulletin or enter a bank quote.');
      const quote = await response.json();
      if (lookupRequest !== controller || !dialog.open) return;
      const parts = new Intl.DateTimeFormat('en',{timeZone:'Asia/Riyadh',year:'numeric',month:'2-digit',day:'2-digit'}).formatToParts(new Date());
      const datePart = name => parts.find(part => part.type===name).value;
      const today = [datePart('year'),datePart('month'),datePart('day')].join('-');
      if (quote?.base !== currency || quote?.quote !== 'SAR' || !validDate(quote.date) || quote.date>today
        || typeof quote.rate !== 'number' || !Number.isFinite(quote.rate) || quote.rate<0.00000001 || quote.rate>=100000000) {
        throw new Error('The reference response was invalid. Enter a verified quote.');
      }
      if (requested && requested !== quote.date) {
        throw new Error('No IMF rate was published for that date. Clear the date to load the latest rate.');
      }
      url.searchParams.set('date',quote.date);
      field('currency').value = currency;
      field('date').value = quote.date;
      field('rate').value = quote.rate.toFixed(8);
      field('source').value = importedSource = sourcePrefix + url.href;
      showSource(importedSource);
      feedback(notice,'Reference rate loaded for ' + quote.date + '. Review it before submitting to Finance.');
    } catch (error) {
      if (lookupRequest === controller) {
        feedback(notice,controller.signal.aborted ? 'The lookup timed out. Enter a verified quote or try again.' : error.message,true);
      }
    } finally {
      clearTimeout(timeout);
      if (lookupRequest === controller) stopLookup();
    }
  };

  form.addEventListener('input',event => {
    if (!['currency','date','rate','source'].includes(event.target.name)) return;
    if (lookupRequest) { stopLookup(); feedback(notice,''); }
    const source = form.elements.namedItem('source');
    if (event.target.name !== 'source' && importedSource && source.value === importedSource) {
      source.value = '';
      feedback(notice,'Enter the source for the edited quote or load a new reference rate.');
    }
    importedSource = undefined;
    showSource(source.value);
  });

  function dismiss() {
    ++version;
    stopLookup();
    showSource();
    importedSource = undefined;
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
    $('#fx-source-tools').hidden = !entry;
    showSource(entry ? '' : item.source_reference);
    $('#fx-rate-note').hidden = entry;
    if (entry) window.prasCurrencyPicker(form.elements.namedItem('currency'),'', {foreignOnly:true});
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
    stopLookup();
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
