window.createPrasPaymentDocuments = ({rpc,feedback}) => {
  const $ = selector => document.querySelector(selector);
  const dialog = $('#supporting-documents-dialog');
  const form = $('#supporting-documents-form');
  const list = $('#supporting-documents-list');
  const close = $('#supporting-documents-close');
  const status = '#supporting-documents-feedback';
  const types = {pdf:'application/pdf',png:'image/png',jpg:'image/jpeg',jpeg:'image/jpeg'};
  let draft, generation = 0, saving = false;

  function control(label, action) {
    const button = document.createElement('button');
    button.type = 'button';
    button.textContent = label;
    button.onclick = action;
    return button;
  }

  function reset() {
    ++generation;
    draft = undefined;
    form.hidden = true;
    form.reset();
    list.replaceChildren();
    feedback(status,'');
    if (dialog.open) dialog.close();
  }

  async function download(item,button) {
    if (!draft) return;
    const id = generation;
    button.disabled = true;
    try {
      const result = await rpc('read_payment_document',{p_draft:draft,p_id:item.id});
      if (id !== generation || !dialog.open) return;
      if (!Object.values(types).includes(result.mime)) throw new Error('Unsupported supporting document type.');
      const bytes = Uint8Array.from(atob(result.content),letter => letter.charCodeAt(0));
      const url = URL.createObjectURL(new Blob([bytes],{type:result.mime}));
      const anchor = document.createElement('a');
      anchor.href = url;
      anchor.download = result.name;
      anchor.click();
      setTimeout(() => URL.revokeObjectURL(url),30000);
    } catch (error) {
      if (id===generation) feedback(status,error.message,true);
    } finally {
      button.disabled = false;
    }
  }

  async function load(message = '') {
    const id = generation;
    feedback(status,'Loading supporting documents…');
    try {
      const result = await rpc('payment_documents',{p_draft:draft});
      if (id !== generation) return;
      list.replaceChildren();
      form.hidden = !result.editable || result.items.length>=5;
      for (const item of result.items) {
        const row = document.createElement('li');
        row.textContent = item.name + ' · ' + Math.ceil(item.size/1024) + ' KB ';
        row.append(control('Download', event => download(item,event.currentTarget)));
        if (result.editable) row.append(control('Remove',() => mutate('remove_payment_document',{p_id:item.id},'Document removed.')));
        list.append(row);
      }
      feedback(status,message || (result.items.length ? '' : 'No supporting documents attached.'));
    } catch (error) {
      if (id===generation) feedback(status,error.message,true);
    }
  }

  async function mutate(action,params,message) {
    if (!draft || saving) return;
    const id = generation;
    const selected = draft;
    const submit = form.querySelector('[type=submit]');
    saving = true;
    close.disabled = true;
    submit.disabled = true;
    try {
      const fields = typeof params === 'function' ? await params() : params;
      if (id !== generation) return;
      await rpc(action,{p_draft:selected,...fields});
      if (id !== generation) return;
      form.reset();
      await load(message);
    } catch (error) {
      if (id===generation) feedback(status,error.message,true);
    } finally {
      saving = false;
      close.disabled = false;
      submit.disabled = false;
    }
  }

  async function encodeFile(file) {
    if (!file || file.size<16 || file.size>2097152) throw new Error('Choose a PDF, PNG or JPEG file up to 2 MB.');
    const mime = types[file.name.split('.').at(-1).toLowerCase()];
    if (!mime) throw new Error('Choose a PDF, PNG or JPEG file.');
    const bytes = new Uint8Array(await file.arrayBuffer());
    let data = '';
    for (let offset=0; offset<bytes.length; offset+=32768) {
      data += String.fromCharCode(...bytes.subarray(offset,offset+32768));
    }
    return {p_id:crypto.randomUUID(),p_name:file.name,p_mime:mime,p_base64:btoa(data)};
  }

  form.onsubmit = event => {
    event.preventDefault();
    const file = form.elements.namedItem('attachment').files[0];
    return mutate('add_payment_document',() => encodeFile(file),'Document attached.');
  };
  close.onclick = reset;
  dialog.addEventListener('cancel',event => { event.preventDefault(); if (!saving) reset(); });
  return {
    reset, encodeFile,
    button:(id,reference) => control('Documents',() => {
      if (saving) return;
      reset();
      draft = id;
      $('#supporting-documents-reference').textContent = reference || '';
      dialog.showModal();
      return load();
    })
  };
};
