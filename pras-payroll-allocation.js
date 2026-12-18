/* An opt-in PRAS payroll allocation editor. It never handles employee-level data. */
(function(root) {
  'use strict';
  const maxMinor = 99999999999999n; // numeric(14,2)
  const messages = {
    en: {heading:'Payroll by department', dept:'Cost-bearing department', amount:'Payroll amount (SAR)',
      select:'Select department', add:'Add department', remove:'Remove', sum:'Allocated total',
      total:'Enter a valid positive payroll total in SAR.', missing:'Add at least one department.',
      scope:'Select an authorized department for each row.', duplicate:'Select each department only once.',
      invalid:'Enter a positive SAR amount with no more than two decimal places on each row.',
      mismatch:'Allocated amounts must equal the payroll request total.'},
    ar: {heading:'توزيع الرواتب حسب القسم', dept:'القسم المتحمّل للتكلفة', amount:'مبلغ الرواتب (ريال)',
      select:'اختر القسم', add:'إضافة قسم', remove:'حذف', sum:'إجمالي التوزيع',
      total:'أدخل إجمالي رواتب صحيحًا أكبر من صفر بالريال.', missing:'أضف قسمًا واحدًا على الأقل.',
      scope:'اختر قسمًا مصرحًا به لكل سطر.', duplicate:'اختر كل قسم مرة واحدة فقط.',
      invalid:'أدخل مبلغًا موجبًا بالريال بمنزلتين عشريتين على الأكثر لكل سطر.',
      mismatch:'يجب أن يساوي مجموع التوزيع إجمالي طلب الرواتب.'}
  };
  function minorUnits(value) {
    if (typeof value !== 'string') return null;
    const normalized = value.trim().replace(/[٠-٩]/g, n=>String(n.charCodeAt(0)-0x660))
      .replace(/[۰-۹]/g, n=>String(n.charCodeAt(0)-0x6f0)).replace(/٫/g,'.');
    if (!/^\d{1,12}(?:\.\d{1,2})?$/.test(normalized)) return null;
    const [whole,dec=''] = normalized.split('.');
    const answer = BigInt(whole)*100n + BigInt(dec.padEnd(2,'0'));
    return answer > 0n && answer <= maxMinor ? answer : null;
  }
  function decimal(minor) {
    return `${minor/100n}.${(minor%100n).toString().padStart(2,'0')}`;
  }
  function validate(total, rows, allowedIds) {
    const required = minorUnits(total);
    if (required === null) return {error:'total'};
    if (!Array.isArray(rows) || !rows.length) return {error:'missing'};
    const allowed = new Set(allowedIds);
    const seen = new Set();
    const values = [];
    let sum = 0n;
    for (const row of rows) {
      const id = row?.department_id;
      if (typeof id !== 'string' || !id || !allowed.has(id)) return {error:'scope'};
      if (seen.has(id)) return {error:'duplicate'};
      seen.add(id);
      const amount = minorUnits(row?.amount_sar);
      if (amount === null) return {error:'invalid'};
      sum += amount;
      values.push({department_id:id,amount_sar:decimal(amount)});
    }
    if (sum !== required) return {error:'mismatch',sum:decimal(sum)};
    return {allocations:values,sum:decimal(sum)};
  }

  function create({container,getTotal,onChange=()=>{},language='en'}) {
    const copy = messages[language] || messages.en;
    const doc = container.ownerDocument;
    const editor = doc.createElement('fieldset');
    const heading = doc.createElement('legend');
    const list = doc.createElement('div');
    const add = doc.createElement('button');
    const output = doc.createElement('output');
    const error = doc.createElement('p');
    heading.textContent = copy.heading;
    add.type = 'button';
    add.textContent = copy.add;
    error.setAttribute('role','status');
    editor.append(heading,list,add,output,error);
    container.append(editor);
    let payroll = false;
    let allowed = new Map();
    let rows = [];
    let exposingError = false;

    function read() {
      if (!payroll) return {allocations:[]};
      return validate(getTotal(),rows,allowed.keys());
    }
    function update() {
      let sum = 0n;
      for (const row of rows) sum += minorUnits(row.amount_sar) ?? 0n;
      output.textContent = copy.sum + ': ' + decimal(sum);
      const result = read();
      error.textContent = exposingError && result.error ? copy[result.error] : '';
      onChange(result);
    }
    function render() {
      editor.hidden = !payroll;
      editor.disabled = !payroll;
      list.replaceChildren();
      const picked = new Set(rows.map(row=>row.department_id));
      for (const [index,row] of rows.entries()) {
        const line = doc.createElement('div');
        const deptLabel = doc.createElement('label');
        const dept = doc.createElement('select');
        const amountLabel = doc.createElement('label');
        const amount = doc.createElement('input');
        const remove = doc.createElement('button');
        deptLabel.append(copy.dept + ' ',dept);
        amountLabel.append(copy.amount + ' ',amount);
        const empty = doc.createElement('option');
        empty.value = '';
        empty.textContent = copy.select;
        dept.append(empty);
        for (const [id,name] of allowed) {
          const option = doc.createElement('option');
          option.value = id;
          option.textContent = name;
          option.disabled = id !== row.department_id && picked.has(id);
          dept.append(option);
        }
        dept.value=row.department_id;
        dept.onchange=()=>{row.department_id=dept.value;render();list.children[index]?.querySelector('select')?.focus();};
        amount.type='text';
        amount.inputMode='decimal';
        amount.autocomplete='off';
        amount.value=row.amount_sar;
        amount.oninput=()=>{row.amount_sar=amount.value;update();};
        remove.type='button';
        remove.textContent=copy.remove;
        remove.onclick=()=>{rows.splice(index,1);render();};
        line.append(deptLabel,amountLabel,remove);
        list.append(line);
      }
      add.disabled = rows.length >= allowed.size;
      update();
    }
    add.onclick=()=>{
      if (!payroll || rows.length>=allowed.size) return;
      rows.push({department_id:'',amount_sar:''});render();
      list.lastElementChild?.querySelector('select')?.focus();
    };
    render();
    return {
      // New scope or request type clears allocation rows if explicitly disabling payroll.
      setPayroll(enabled) {
        payroll=enabled===true;
        if (!payroll) {rows=[];exposingError=false;}
        render();
      },
      setDepartments(departments) {
        allowed=new Map();
        for (const item of departments) {
          if (typeof item?.department_id==='string' && item.department_id && !allowed.has(item.department_id))
            allowed.set(item.department_id,String(item.name??item.department_id));
        }
        for (const row of rows) if (!allowed.has(row.department_id)) row.department_id='';
        render();
      },
      setAllocations(allocations) {
        rows=payroll ? allocations.map(row=>({
          department_id:allowed.has(row.department_id) ? row.department_id : '',
          amount_sar:typeof row.amount_sar==='string' ? row.amount_sar : ''
        })) : [];
        render();
      },
      read({showErrors=false}={}) {exposingError=showErrors;update();return read();},
      serialize() {
        exposingError=true;
        update();
        const result=read();
        if (result.error) throw new Error(copy[result.error]);
        return result.allocations;
      },
      refresh:update
    };
  }
  const api={create,validate};
  if (typeof module==='object' && module.exports) module.exports=api;
  else root.PrasPayrollAllocation=api;
})(typeof window==='undefined' ? globalThis : window);
