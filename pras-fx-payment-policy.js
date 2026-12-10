window.createPrasFxPaymentPolicy = ({rpc,feedback,fillSelect,confirmReviewIdentity}) => {
  const $ = selector => document.querySelector(selector);
  const panel = $('#fx-payment-policy');
  const form = $('#fx-payment-policy-form');
  const {company,rate,fee,code} = form.elements;
  const button = form.querySelector('[type=submit]');
  const status = '#fx-policy-feedback';
  let current;
  let query = 0;
  let saving = false;

  function controls() {
    for (const control of [rate,fee,code,button]) control.disabled = !current || saving;
  }

  async function load(message = '') {
    const id = ++query;
    current = undefined;
    rate.value = fee.value = code.value = '';
    controls();
    feedback(status,'');
    if (!company.value || !panel.open) return;
    try {
      const result = await rpc('fx_payment_policy',{p_company:company.value});
      if (id !== query) return;
      if (!result) throw new Error('Select an available company.');
      current = result;
      rate.value = result.rate;
      fee.value = result.fee;
      feedback(status,message);
    } catch (error) {
      if (id === query) feedback(status,error.message,true);
    } finally {
      if (id === query) controls();
    }
  }

  function reset() {
    ++query;
    panel.open = false;
    panel.hidden = true;
    current = undefined;
    form.reset();
    company.replaceChildren();
    controls();
    feedback(status,'');
  }

  function configure(data) {
    if (!data.administrator) { reset(); return; }
    const prior = company.value;
    panel.hidden = false;
    fillSelect(company,data.companies.map(item => [item.id,item.code + ' · ' + item.name]),'Select company',
      prior || (data.companies.length===1 ? data.companies[0].id : ''));
    if (prior !== company.value) void load();
  }

  form.onsubmit = async event => {
    event.preventDefault();
    if (!current || saving) return;
    const id = query;
    const payload = {p_company:company.value,p_version:current.version,p_rate:rate.value,p_fee:fee.value};
    saving = true;
    controls();
    try {
      await confirmReviewIdentity(code.value);
      if (id !== query) return;
      await rpc('set_fx_payment_policy',payload);
      if (id === query) await load('FX tolerances saved for future submissions.');
    } catch (error) {
      if (id === query) feedback(status,error.message,true);
    } finally {
      code.value = '';
      saving = false;
      controls();
    }
  };
  company.onchange = () => load();
  $('#fx-policy-reload').onclick = () => load();
  panel.addEventListener('toggle',() => { if (panel.open && !panel.hidden) void load(); });
  return {configure,reset};
};
