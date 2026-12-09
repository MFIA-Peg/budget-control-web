/* Inline, explicitly confirmed master data for the comparison creator. */
(() => {
  'use strict';
  const trim = value => String(value ?? '').trim();
  const definitions = {
    supplier: [['name','Supplier name','text',true,300], ['phone','Phone','tel',false,80], ['email','Email','email',false,254]],
    item: [['item_code','Item code','text',true,150], ['description','Item name','text',true,400], ['unit','Unit','text',false,50]]
  };
  const parentId = group => trim(group.parent_group_id ?? group.parent_id);
  let active = false;
  function element(tag, text, className) {
    const node = document.createElement(tag);
    if(text) node.textContent = text;
    if(className) node.className = className;
    return node;
  }
  function normalizeGroups(groups) {
    const array = Array.isArray(groups) ? groups : [...(groups?.mainGroups || []), ...(groups?.subGroups || [])];
    return array.filter(group => group && group.active !== false && trim(group.id) && trim(group.name));
  }
  function addOptions(control, groups, value = '') {
    const opts = [new Option('Select (optional)', ''), ...groups.map(group => new Option(group.name, String(group.id)))];
    control.replaceChildren(...opts);
    control.value = opts.some(option => option.value === trim(value)) ? trim(value) : '';
  }
  function open({kind, initial = {}, groups = [], onSave, trigger = document.activeElement, saveLabel = 'Save details', help} = {}) {
    if(!Object.hasOwn(definitions, kind) || typeof onSave !== 'function') return Promise.reject(new TypeError('A valid master record and save handler are required.'));
    if(active) return Promise.resolve(null);
    const dialog = element('dialog','', 'portal-dialog portal-dialog--record');
    const form = element('form'), header = element('header','', 'portal-dialog__head');
    const content = element('div','', 'portal-dialog__content');
    const fields = element('div','', 'portal-dialog__fields');
    const footer = element('div','', 'portal-dialog__foot');
    const title = element('h2', kind === 'supplier' ? 'Add Supplier to Shared Data' : 'Add Item to Shared Data');
    title.id = 'pricing-new-master-title';
    dialog.setAttribute('aria-labelledby', title.id);
    dialog.dataset.pricingNewMaster = kind;
    header.append(title);
    const controls = {};
    function field(name, label, type, required = false, maxLength = 0) {
      const wrapper = element('label',label);
      const input = element(type === 'select' ? 'select' : 'input');
      input.name = name;
      if(type !== 'select') {
        input.type = type;
        input.value = trim(initial[name]);
        if(maxLength) input.maxLength = maxLength;
        input.autocomplete = 'off';
        if(required) input.addEventListener('input', () => input.setCustomValidity(''));
      }
      input.required = required;
      controls[name] = input;
      wrapper.append(input);
      fields.append(wrapper);
      return input;
    }
    for(const definition of definitions[kind]) field(...definition);
    const list = normalizeGroups(groups);
    if(kind === 'item' && list.length) {
      const main = field('main_group_id','Main group','select');
      const sub = field('sub_group_id','Sub-group','select');
      addOptions(main, list.filter(group => !parentId(group)), initial.main_group_id);
      const refresh = value => {
        const choices = main.value ? list.filter(group => parentId(group) === main.value) : [];
        addOptions(sub, choices, value);
        sub.disabled = !choices.length;
      };
      refresh(initial.sub_group_id);
      main.addEventListener('change', () => refresh(''));
    }
    const feedback = element('p','', 'portal-dialog__feedback');
    feedback.setAttribute('role','alert');
    const intro = element('p', help ?? 'Enter the shared record details, then return to the comparison.');
    content.append(intro, fields, feedback);
    const cancel = element('button','Back to Comparison','secondary');
    const save = element('button',saveLabel,'portal-dialog__primary');
    cancel.type = 'button'; save.type = 'submit';
    footer.append(cancel,save);
    form.append(header,content,footer);
    dialog.append(form);
    document.body.append(dialog);
    return new Promise((resolve, reject) => {
      let busy = false, saved = null;
      active = true;
      const finish = () => {
        active = false;
        dialog.remove();
        if(trigger?.isConnected && typeof trigger.focus === 'function') trigger.focus();
        resolve(saved);
      };
      dialog.addEventListener('close',finish,{once:true});
      dialog.addEventListener('cancel',event => {if(busy) event.preventDefault();});
      cancel.addEventListener('click', () => {if(!busy) dialog.close();});
      form.addEventListener('submit', async event => {
        event.preventDefault();
        if(busy) return;
        for(const [name,label,,required] of definitions[kind]) {
          const input = controls[name];
          if(required && !trim(input.value)) {
            input.setCustomValidity(label + ' is required.');
            input.reportValidity();
            return;
          }
        }
        if(!form.reportValidity()) return;
        const data = {};
        for(const [key,input] of Object.entries(controls)) data[key] = trim(input.value);
        if(kind === 'item') {
          data.main_group_id = data.main_group_id || null;
          data.sub_group_id = data.sub_group_id || null;
        }
        feedback.textContent = '';
        busy = true;
        save.disabled = cancel.disabled = true;
        form.setAttribute('aria-busy','true');
        try {
          const result = await onSave(data);
          if(result === false) throw new Error('The record could not be saved. Review the details and try again.');
          saved = data;
          dialog.close();
        } catch(error) {
          feedback.textContent = error?.message || 'The record could not be saved. Try again.';
        } finally {
          busy = false;
          save.disabled = cancel.disabled = false;
          form.removeAttribute('aria-busy');
        }
      });
      try {
        dialog.showModal();
        controls[definitions[kind][0][0]].focus();
      } catch(error) {
        active = false;
        dialog.remove();
        reject(error);
      }
    });
  }
  globalThis.SupplierPricingNewMaster = Object.freeze({open});
})();
