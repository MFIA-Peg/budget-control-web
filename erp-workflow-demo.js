(() => {
  'use strict';
  const feature = document.documentElement.dataset.erpGuide;
  const portal = feature === 'workflow' ? 'pricing' : feature;
  if (!['pricing','projectBudget'].includes(portal)) return;
  const host = document.querySelector('header');
  if (!host) return;
  const copy = {
    en: {
      demo:'▶ Demo', close:'Close', next:'Next', previous:'Previous', replay:'Restart',
      notice:'Fictional examples only. This walkthrough does not save, approve, post, or send anything.',
      pricing:['Supplier Pricing Demo',[
        ['Find or register a supplier','Use Vendor Registry to find the existing company-scoped historical supplier by name. Choose the matching record, not a duplicate. An incomplete supplier remains unavailable for comparisons.','Example supplier: North Workshop Supplies (fictional).'],
        ['Complete and verify the supplier file','Enter phone, email, legal registration country, business registration number, tax status (and VAT number if registered), and verified bank details with currency, account/IBAN and bank proof. Attach registration, Zakat and National Address evidence, and VAT certificate when registered. Foreign equivalents or an explicit reason apply to country-specific evidence.','Procurement Officer submits; Procurement Manager reviews; Finance Manager approves. Only approved, complete suppliers are selectable.'],
        ['Find the client order','Choose Customer → Project → Client Purchase Order. Search by PO number or ERP code to select the same order. If there is no order yet, use Preliminary Pricing rather than creating duplicate records.','Example: North Works → Pump Upgrade → PO 4082 / ERP PX-4082.'],
        ['Create and route the comparison','Use approved suppliers; compare items, alternatives, prices, payment, delivery and discounts. Send to Procurement, or use technical review first when needed. Technical reviewers see items and alternatives without supplier names.','Normal: Creator → Procurement Manager. Technical: Creator → relevant Department/Project Manager → Procurement Manager.'],
        ['Approve then issue the Vendor PO','Procurement forwards to Finance; after final approval the authorized PO issuer receives the locked comparison. If it cannot be issued, report non-execution and the reason rather than changing the approval.','A Vendor PO is a purchasing commitment, not an actual cost. Record actual costs separately in Project Budgeting.']
      ]],
      projectBudget:['Project Budgeting Demo',[
        ['Use the reviewed client records','Open New Budget and Add New Project. Select your assigned department. Search the customer and project, or save missing records directly from the popup. Choose the existing Budget Cost / Project Category. Select or register a client PO directly, or choose Trial Pricing for an automatic estimate reference.','Example: North Works → Pump Upgrade → CPR 4082 (fictional).'],
        ['Build the planned budget','The Initiator selects the authorized department and project/request context, prepares costs and billing/collections assumptions, and saves the draft.','Example: 40,000 SAR planned materials and 8,000 SAR planned installation.'],
        ['Review and approve in sequence','The responsible Department Manager reviews first, Procurement Manager reviews next and Finance Manager gives final approval. Use the existing return action if correction is needed.','Initiator → Department Manager → Procurement Manager → Finance Manager.'],
        ['Keep commitments and actuals separate','A Vendor Purchase Order commitment is not an actual cost. Only a user explicitly assigned actual-cost entry records supported costs; this does not edit the approved plan.','Compare the approved plan and actuals in reports, if permitted.']
      ]]
    },
    ar: {
      demo:'▶ جولة تجريبية', close:'إغلاق', next:'التالي', previous:'السابق', replay:'إعادة الجولة',
      notice:'الأمثلة وهمية. هذه الجولة لا تحفظ أو تعتمد أو تسجل أو ترسل أي شيء.',
      pricing:['جولة تسعير الموردين',[
        ['ابحث عن المورد أو سجّله','ابحث باسم المورد في سجل الموردين التاريخي للشركة واختر سجله الموجود بدل إنشاء سجل مكرر. المورد غير المكتمل لا يظهر للاختيار في المقارنة.','مثال وهمي: مورد الورشة الشمالية.'],
        ['أكمل ملف المورد وراجعه','أدخل الهاتف والبريد وبلد التسجيل القانوني ورقم تسجيل النشاط والحالة الضريبية (ورقم الضريبة للمسجل)، وبيانات البنك والعملة والحساب أو الآيبان وإثبات البنك. أرفق شهادة التسجيل والزكاة والعنوان الوطني وشهادة الضريبة عند التسجيل. للمورد الأجنبي بديل محلي أو سبب واضح لعدم انطباق المستند الخاص بالبلد.','يرسل موظف المشتريات، يراجع مدير المشتريات، ويعتمد المدير المالي. لا يُختار إلا المورد المكتمل والمعتمد.'],
        ['اختر أمر شراء العميل','اختر العميل ثم مشروعه ثم أمر شراء العميل. ابحث برقم الأمر أو برمز ERP لاختيار السجل نفسه. إذا لم يوجد أمر، استخدم التسعير الأولي بدل تكرار السجلات.','مثال: شركة الشمال ← تطوير المضخات ← PO 4082 / ERP PX-4082.'],
        ['أنشئ المقارنة وأرسلها','استخدم الموردين المعتمدين وقارن الأصناف والبدائل والأسعار وشروط الدفع والتسليم والخصومات. أرسلها للمشتريات مباشرة أو راجعها فنيًا أولًا عند الحاجة. المراجع الفني لا يرى أسماء الموردين.','العادي: المنشئ ثم مدير المشتريات. الفني: المنشئ ثم مدير القسم أو المشروع المعني ثم مدير المشتريات.'],
        ['اعتمد المقارنة وأصدر الأمر','يرسل مدير المشتريات المقارنة للمالية، وبعد الاعتماد يستلمها المخوّل بالإصدار مقفلة. عند تعذّر الإصدار سجّل عدم التنفيذ والسبب دون تغيير الاعتماد.','أمر شراء المورد التزام شراء، وليس تكلفة فعلية. تُسجّل التكاليف الفعلية في موازنات المشاريع.']
      ]],
      projectBudget:['جولة موازنات المشاريع',[
        ['استخدم سجلات العميل المُراجعة','افتح New Budget ثم Add New Project. اختر القسم المخوّل ثم ابحث عن العميل والمشروع أو احفظ السجلات الناقصة مباشرةً من النافذة. اختر نوع المشروع من فئات الموازنة المعتمدة. اختر أمر الشراء أو سجّله مباشرة، أو اختر التسعير التجريبي للحصول على مرجع تلقائي.','مثال وهمي: شركة الشمال ← تطوير المضخات ← CPR 4082.'],
        ['جهّز الموازنة المخططة','يختار المنشئ القسم المخوّل وسياق المشروع أو الطلب، ويعد التكاليف المخططة وافتراضات الفوترة والتحصيل، ويحفظ المسودة.','مثال: 40,000 ريال للمواد و8,000 ريال للتركيب.'],
        ['راجع واعتمد بالتسلسل','يراجع مدير القسم المعني أولًا، ثم مدير المشتريات، ويعتمد المدير المالي نهائيًا. استخدم الإرجاع عند الحاجة إلى تصحيح.','المنشئ، ثم مدير القسم، ثم مدير المشتريات، ثم المدير المالي.'],
        ['افصل الالتزامات عن التكاليف الفعلية','أمر شراء المورد التزام وليس تكلفة فعلية. يسجّل التكلفة الفعلية المستخدم المخوّل صراحةً، دون تعديل الخطة المعتمدة.','قارن الخطة المعتمدة بالفعلي في التقارير حسب الصلاحية.']
      ]]
    }
  };
  let lang = document.documentElement.lang === 'ar' ? 'ar' : 'en', index = 0;
  const make = (tag, text, parent) => {const n=document.createElement(tag);if(text)n.textContent=text;if(parent)parent.append(n);return n;};
  const control=(text,parent,action)=>{const b=make('button',text,parent);b.type='button';b.onclick=action;return b;};
  const openDemo=()=>{index=0;paint();dialog.showModal();};
  const opener=portal==='projectBudget'&&document.getElementById('budget-demo')||control(copy[lang].demo,host,openDemo);opener.onclick=openDemo;
  opener.className='erp-demo-opener';opener.setAttribute('aria-haspopup','dialog');
  const dialog=make('dialog','',document.body);dialog.className='erp-workflow-demo';dialog.setAttribute('aria-labelledby','erp-demo-title');
  const header=make('div','',dialog);header.className='erp-demo-header';
  const title=make('h2','',header);title.id='erp-demo-title';
  const actions=make('div','',header);actions.className='erp-demo-controls';
  const en=control('English',actions,()=>{lang='en';paint();});en.lang='en';
  const ar=control('العربية',actions,()=>{lang='ar';paint();});ar.lang='ar';
  const close=control('',actions,()=>dialog.close());close.autofocus=true;
  const notice=make('p','',dialog);notice.className='erp-demo-notice';
  const container=make('div','',dialog);container.className='erp-demo-grid';
  const stages=make('ol','',container);
  const scene=make('section','',container);scene.setAttribute('aria-live','polite');
  const step=make('h3','',scene),body=make('p','',scene),example=make('p','',scene);example.className='erp-demo-example';
  const footer=make('div','',dialog);footer.className='erp-demo-controls';
  const previous=control('',footer,()=>{if(index>0){index--;paint();}});
  const next=control('',footer,()=>{if(index<copy[lang][portal][1].length-1){index++;paint();}});
  const reset=control('',footer,()=>{index=0;paint();});
  const count=make('span','',footer);
  const buttons=copy.en[portal][1].map((_,i)=>control('',make('li','',stages),()=>{index=i;paint();}));
  function paint(){
    const words=copy[lang], [heading,steps]=words[portal], [headingStep,description,illustration]=steps[index];
    dialog.lang=opener.lang=lang;dialog.dir=lang==='ar'?'rtl':'ltr';
    opener.textContent=words.demo;title.textContent=heading;notice.textContent=words.notice;
    en.setAttribute('aria-pressed',String(lang==='en'));ar.setAttribute('aria-pressed',String(lang==='ar'));
    close.textContent=words.close;previous.textContent=words.previous;next.textContent=words.next;reset.textContent=words.replay;
    previous.disabled=index===0;next.disabled=index===steps.length-1;
    step.textContent=headingStep;body.textContent=description;example.textContent=illustration;
    count.textContent=(index+1)+' / '+steps.length;
    buttons.forEach((b,i)=>{b.textContent=steps[i][0];if(i===index)b.setAttribute('aria-current','step');else b.removeAttribute('aria-current');});
  }
})();
