(() => {
  'use strict';

  const codes = typeof Intl.supportedValuesOf === 'function'
    ? Intl.supportedValuesOf('currency')
    : 'AED AUD BHD CAD CHF CNY EGP EUR GBP INR JOD JPY KWD OMR QAR SAR SGD TRY USD ZAR'.split(' ');
  const english = typeof Intl.DisplayNames === 'function' ? new Intl.DisplayNames('en',{type:'currency'}) : null;
  const arabic = typeof Intl.DisplayNames === 'function' ? new Intl.DisplayNames('ar',{type:'currency'}) : null;
  const normalize = value => value.normalize('NFD').replace(/\p{M}/gu,'').toLowerCase().trim();
  let sequence = 0;

  window.prasCurrencyPicker = (select, initial, {foreignOnly = false} = {}) => {
    const picker = select.closest('[data-pras-currency]');
    const search = picker.querySelector('input[type=search]');
    const status = picker.querySelector('[data-currency-status]');
    if (!select.id) select.id = 'pras-currency-copy-' + (++sequence);
    search.setAttribute('aria-controls', select.id);
    search.value = '';
    const saved = /^[A-Z]{3}$/.test(initial) ? initial : '';
    const values = [...new Set(['SAR', ...codes, saved].filter(Boolean))].filter(code => !foreignOnly || code !== 'SAR');
    const naming = document.documentElement.lang === 'ar' ? arabic : english;
    const currencies = values.map(code => {
      const name = naming?.of(code) ?? code;
      return {code, label:name === code ? code : code + ' · ' + name,
        searchable:normalize([code, english?.of(code), arabic?.of(code)].filter(Boolean).join(' '))};
    });
    let matches = currencies;

    function show(selected) {
      const terms = normalize(search.value).split(/\s+/).filter(Boolean);
      matches = currencies.filter(item => terms.every(term => item.searchable.includes(term)));
      const previousChoice = matches.some(item => item.code === selected)
        ? null : currencies.find(item => item.code === selected);
      select.replaceChildren(new Option('Select currency',''),
        ...(previousChoice ? [previousChoice, ...matches] : matches).map(item => new Option(item.label,item.code)));
      select.value = values.includes(selected) ? selected : '';
      status.hidden = matches.length > 0;
      status.textContent = status.hidden ? '' : 'No matching currencies.';
    }

    search.oninput = () => show(select.value);
    search.onkeydown = event => {
      if (event.key !== 'Enter' && event.key !== 'ArrowDown') return;
      event.preventDefault();
      if (event.key === 'Enter' && matches.length === 1) {
        const changed = select.value !== matches[0].code;
        select.value = matches[0].code;
        if (changed) {
          select.dispatchEvent(new Event('input',{bubbles:true}));
          select.dispatchEvent(new Event('change',{bubbles:true}));
        }
      }
      select.focus();
    };
    show(saved);
  };
})();
