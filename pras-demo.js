(() => {
  'use strict';
  const copy = {
  "ar": {
    "title": "ديمو مسار عمل الدفعات",
    "note": "مثال وهمي فقط. هذه الجولة لا تحفظ طلبًا ولا تحوّل مبلغًا ولا تسجّل قيدًا محاسبيًا.",
    "close": "إغلاق",
    "previous": "السابق",
    "next": "التالي",
    "pause": "إيقاف مؤقت",
    "resume": "متابعة",
    "replay": "إعادة الجولة",
    "of": " / ",
    "labels": [
      "التعريفات المطلوبة",
      "الدفع البنكي",
      "العهد النقدية"
    ],
    "accept": "قبول وتمرير",
    "reject": "رفض وإرجاع للمنشئ",
    "complete": "اكتمال التجربة",
    "returned": "أُعيد الطلب إلى المنشئ للتصحيح وإعادة الإرسال.",
    "reason": "سبب الإرجاع",
    "reasonError": "أدخل سبب الرفض أولًا.",
    "nextRole": "ينتقل إلى",
    "lastAction": "إقفال المرحلة",
    "need": "ما يلزم للتنفيذ",
    "definitions": [
      [
        "الهيكل",
        "الشركة والأقسام والمشاريع",
        "الإعداد",
        "تعريف الهيكل ونطاق الطلب",
        "عرّف الشركة ثم الأقسام والمشاريع المرتبطة بها. اربط ميزانية الدفعات بالأقسام وحدّد من يراجع كل طلب.",
        [
          [
            "أساسي",
            "الشركة، القسم، المشروع عند انطباقه"
          ],
          [
            "التوجيه",
            "مدير المشروع عند ربط الطلب بمشروع، أو مدير القسم بحسب التعيين"
          ],
          [
            "الرقابة",
            "الميزانية المعتمدة والفترة المالية"
          ]
        ]
      ],
      [
        "الأدوار",
        "المستخدمون والصلاحيات",
        "الإعداد",
        "تعيين أصحاب المراحل",
        "يحدد مسؤول النظام مَن ينشئ ويراجع ويعتمد، ونطاق كل مستخدم داخل الشركة.",
        [
          [
            "الدفع البنكي",
            "منشئ، مدير مشروع أو قسم، مدير مالي، مسؤول البنوك، معمّد نهائي في البنك، محاسبة"
          ],
          [
            "العهد النقدية",
            "منشئ، مدير مشروع أو قسم، خزينة، محاسبة، مدير مالي"
          ],
          [
            "الضوابط",
            "نطاق الشركة والقسم والمشروع وحدود الاعتماد"
          ]
        ]
      ],
      [
        "المستفيد والتمويل",
        "المستفيدون والبنوك والخزينة",
        "الإعداد",
        "تجهيز بيانات المستفيد وحساب الصرف",
        "اختر مستفيدًا معتمدًا من المستفيدين المشتركين. إذا لم يكن موجودًا، استخدم إجراء التسجيل المصرّح به. سجل المورد في التسعير وحده لا يتحقق من حسابه البنكي ولا يسمح بالدفع في براس.",
        [
          [
            "مستفيد مشترك",
            "مورّد أو مستفيد آخر؛ الدفع البنكي يحتاج إثبات حساب متحققًا منه."
          ],
          [
            "التمويل البنكي",
            "حساب الشركة، العملة، والرصيد المتاح"
          ],
          [
            "العهدة",
            "الصندوق أو صاحب العهدة، الرصيد، والحدود المعتمدة"
          ]
        ]
      ]
    ],
    "bank": [
      [
        "المنشئ",
        "المنشئ",
        "طلب جديد",
        "رفع طلب دفع بنكي",
        "اختر الشركة والقسم والمشروع عند الحاجة. اختر المستفيد المشترك المعتمد، أرفق المستندات، وأرسل للمدير المعيّن.",
        [
          [
            "بيانات الطلب",
            "القسم، المشروع إن انطبق، المستفيد، المبلغ، العملة، تاريخ الاستحقاق"
          ],
          [
            "المرفقات",
            "فاتورة أو سند طلب ومبرر الدفع"
          ],
          [
            "مثال وهمي",
            "DEMO-BANK-001 · 1,250 ريال · مورد الورشة الشمالية"
          ]
        ]
      ],
      [
        "مدير المشروع أو القسم",
        "مدير المشروع أو مدير القسم",
        "مراجعة إدارية",
        "إقرار مبرر الدفع",
        "يراجع ارتباط الدفعة بالمشروع أو القسم، ويطابق المبلغ والفاتورة والغرض.",
        [
          [
            "يحتاج",
            "طلب المنشئ والمستندات وبيانات المشروع أو القسم"
          ],
          [
            "القرار",
            "قبول للمدير المالي أو إرجاع للمنشئ بسبب مكتوب"
          ]
        ]
      ],
      [
        "المدير المالي",
        "المدير المالي",
        "مراجعة مالية",
        "مراجعة التمويل والميزانية",
        "يراجع الميزانية والسيولة ويحدد بنك الصرف وتاريخ الدفع المتوقع.",
        [
          [
            "يحتاج",
            "طلب المدير، المبلغ والعملة، الرصيد والميزانية"
          ],
          [
            "يسجل",
            "حساب بنك الشركة وتاريخ الصرف المقترح"
          ]
        ]
      ],
      [
        "مسؤول البنوك",
        "مسؤول البنوك",
        "تجهيز بنكي",
        "تجهيز العملية في البنك",
        "يجهّز مسؤول البنوك العملية على منصة البنك الخارجية ويسجّل مرجعها ليتحقق المدير المالي منها.",
        [
          [
            "يحتاج",
            "حساب الصرف، الآيبان، اسم المستفيد، المبلغ والعملة"
          ],
          [
            "يسجل",
            "نوع العملية، اسم المستفيد الظاهر في البنك، مرجع العملية عند توفره"
          ]
        ]
      ],
      [
        "اعتماد المدير المالي",
        "المدير المالي",
        "اعتماد بنكي",
        "اعتماد العملية المجهّزة",
        "يطابق المدير المالي تفاصيل منصة البنك مع طلب براس المعتمد. هذه المطابقة لا تستبدل الاعتماد البنكي النهائي الخارجي عند وجوبه.",
        [
          [
            "يحتاج",
            "البنك، المرجع، اسم المستفيد، الحساب، المبلغ، ومستندات الطلب"
          ],
          [
            "بعد القبول",
            "التنفيذ لدى مسؤول البنوك والمعمّد النهائي في البنك"
          ]
        ]
      ],
      [
        "التعميد والتنفيذ",
        "مسؤول البنوك + المعمّد النهائي في البنك",
        "تنفيذ بنكي",
        "التعميد النهائي وإرفاق الإثبات",
        "يعتمد المعتمد النهائي على منصة البنك الخارجية، وليس في براس. يرفق مسؤول البنوك إثبات التنفيذ ويحيله للمحاسبة.",
        [
          [
            "يحتاج",
            "قرار المدير المالي، مرجع العملية، حالة التعميد"
          ],
          [
            "يسجل",
            "الإيصال البنكي، مرجع الدفع، تاريخ التنفيذ والمبلغ الفعلي"
          ]
        ]
      ],
      [
        "المحاسبة",
        "المحاسبة",
        "مطابقة وإقفال",
        "مطابقة الصرف وتسجيله",
        "تطابق المحاسبة الطلب وإثبات الصرف، وتثبت مرجع القيد بعد التسجيل. إذا صُرفت الدفعة، يُعاد ملفها للتصحيح ويُحفظ مرجع التحويل.",
        [
          [
            "يحتاج",
            "الطلب المعتمد، الإيصال، بيانات الخصم، القسم والمشروع"
          ],
          [
            "يسجل",
            "رقم القيد وتاريخه، أو سبب إرجاع المستند للتصحيح"
          ]
        ]
      ]
    ],
    "cash": [
      [
        "المنشئ",
        "المنشئ",
        "طلب عهدة",
        "رفع طلب عهدة نقدية",
        "أنشئ الطلب النقدي للشركة والقسم المخوّلين، وأرفق ما يبرره. المشروع اختياري عند انطباقه.",
        [
          [
            "يحتاج",
            "القسم، المشروع إن انطبق، صاحب العهدة أو المستفيد"
          ],
          [
            "لكل حركة",
            "التاريخ، الوصف، المبلغ، العملة أو قيمة الريال، والمرفقات"
          ],
          [
            "مثال وهمي",
            "DEMO-CASH-001 · 280 ريال · مستلزمات الورشة"
          ]
        ]
      ],
      [
        "مدير المشروع أو القسم",
        "مدير المشروع أو مدير القسم",
        "مراجعة إدارية",
        "مراجعة سبب العهدة",
        "يراجع الغرض والتبعية والمبالغ والمستندات قبل إرسال الطلب للخزينة.",
        [
          [
            "يحتاج",
            "طلب المنشئ، تفاصيل الحركات، الإثباتات"
          ],
          [
            "القرار",
            "قبول وتمرير للخزينة أو إرجاع للمنشئ"
          ]
        ]
      ],
      [
        "الخزينة",
        "الخزينة",
        "مراجعة العهدة",
        "فحص الصندوق والعهدة",
        "تتحقق الخزينة من الصندوق أو أمين العهدة. تُرفق السندات والإيصالات بتسوية العهدة ليدققها المحاسب.",
        [
          [
            "يحتاج",
            "رقم أو اسم العهدة، رصيد الصندوق، الحركات والمرفقات"
          ],
          [
            "يسجل",
            "الصندوق أو العهدة المطابقة وملاحظات التحقق"
          ]
        ]
      ],
      [
        "المحاسبة",
        "المحاسبة",
        "تدقيق قبل الاعتماد",
        "تدقيق المعالجة المحاسبية",
        "تدقق المحاسبة المستندات، وتصنيف الحركات وربطها بالقسم أو المشروع، ثم ترفعها للمدير المالي.",
        [
          [
            "يحتاج",
            "حركات العهدة، المستندات، ومراجعة الخزينة"
          ],
          [
            "يسجل",
            "نتيجة التدقيق والملاحظات أو سبب الإرجاع"
          ]
        ]
      ],
      [
        "اعتماد المدير المالي",
        "المدير المالي",
        "اعتماد العهدة",
        "اعتماد الحركات والميزانية",
        "يراجع المدير المالي إجمالي الحركات ونتيجة التدقيق والميزانية ثم يعتمد الطلب أو يعيده.",
        [
          [
            "يحتاج",
            "إجمالي الدفعة، نتيجة تدقيق المحاسبة، وحدود الاعتماد"
          ],
          [
            "بعد القبول",
            "المحاسبة للتسجيل النهائي"
          ]
        ]
      ],
      [
        "المحاسبة",
        "المحاسبة",
        "تسجيل نهائي",
        "تسجيل العهدة وإقفالها",
        "تسجّل المحاسبة التسوية المعتمدة في النظام المحاسبي الخارجي وتوثّق مرجع القيد.",
        [
          [
            "يحتاج",
            "الاعتماد المالي، الحركات والمرفقات"
          ],
          [
            "يسجل",
            "مرجع القيد وتاريخه وحالة التسجيل"
          ]
        ]
      ]
    ]
  },
  "en": {
    "title": "Payments Workflow Demo",
    "note": "Fictional example only. This demo never saves a request, transfers funds, or records an accounting entry.",
    "close": "Close",
    "previous": "Previous",
    "next": "Next",
    "pause": "Pause",
    "resume": "Resume",
    "replay": "Replay",
    "of": " / ",
    "labels": [
      "Required setup",
      "Bank Payments",
      "Cash Advances"
    ],
    "accept": "Accept and forward",
    "reject": "Reject and return to creator",
    "complete": "Demo completed",
    "returned": "Returned to the creator for correction and resubmission.",
    "reason": "Return reason",
    "reasonError": "Enter a reason before returning the request.",
    "nextRole": "Next owner",
    "lastAction": "Close stage",
    "need": "What you need",
    "definitions": [
      [
        "Organization",
        "Companies, Departments and Projects",
        "Setup",
        "Define the organization",
        "Set up the company, departments and projects, their budgets and request routing.",
        [
          [
            "Required",
            "Company, department and applicable project"
          ],
          [
            "Routing",
            "Assigned project or department manager"
          ],
          [
            "Controls",
            "Approved budget and open financial period"
          ]
        ]
      ],
      [
        "Roles",
        "Users and Permissions",
        "Setup",
        "Assign the roles",
        "Define the scope and permissions of each person for the two workflows.",
        [
          [
            "Bank",
            "Creator, manager, Finance, Bank Officer, bank final approver, Accounting"
          ],
          [
            "Cash",
            "Creator, manager, Treasury, Accounting, Finance"
          ],
          [
            "Controls",
            "Company and department scope, approval limits"
          ]
        ]
      ],
      [
        "Beneficiary and funding",
        "Beneficiaries, Banks and Treasury",
        "Setup",
        "Set up beneficiaries and funding",
        "Choose an existing approved recipient from Shared Beneficiaries. If missing, use the authorized registration process. A Supplier Pricing record alone does not verify a bank account or authorize PRAS payment.",
        [
          [
            "Shared Beneficiary",
            "Supplier or other recipient; bank payments need verified account evidence."
          ],
          [
            "Bank funding",
            "Company bank account, currency and available balance"
          ],
          [
            "Cash funding",
            "Cash box or custodian and approved limits"
          ]
        ]
      ]
    ],
    "bank": [
      [
        "Creator",
        "Creator",
        "New request",
        "Create a bank payment",
        "Select the company and department (and a project if relevant). Choose the approved Shared Beneficiary, attach supporting documents, and send to the assigned manager.",
        [
          [
            "Details",
            "Department, applicable project, beneficiary, amount, currency and due date"
          ],
          [
            "Attachments",
            "Invoice or other payment evidence"
          ],
          [
            "Fictional example",
            "DEMO-BANK-001 · 1,250 SAR · North Workshop Supplies"
          ]
        ]
      ],
      [
        "Project or Department Manager",
        "Project or Department Manager",
        "Review",
        "Review the basis for payment",
        "Check the scope, purpose, amount, and supporting evidence.",
        [
          [
            "Review",
            "Request and supporting documents"
          ],
          [
            "Decision",
            "Forward to Finance or return to the creator"
          ]
        ]
      ],
      [
        "Finance Manager",
        "Finance Manager",
        "Financial review",
        "Review budget and funding",
        "Check budget and liquidity. Choose the paying account and planned payment date.",
        [
          [
            "Review",
            "Amount, currency, budget and available funding"
          ],
          [
            "Record",
            "Company bank account and planned date"
          ]
        ]
      ],
      [
        "Bank Officer",
        "Bank Officer",
        "Bank preparation",
        "Prepare the bank transaction",
        "The Bank Officer prepares the transaction on the external bank platform and records the bank reference for Finance verification.",
        [
          [
            "Review",
            "Bank, beneficiary account, amount and currency"
          ],
          [
            "Record",
            "Operation type, bank-displayed beneficiary and transaction reference"
          ]
        ]
      ],
      [
        "Finance Authorization",
        "Finance Manager",
        "Bank approval",
        "Authorize the prepared bank transaction",
        "Finance matches the bank-platform details with the approved PRAS request. This does not replace external final bank approval when required.",
        [
          [
            "Review",
            "Bank reference, beneficiary, destination account, amount and supporting records"
          ],
          [
            "After approval",
            "Pass to the Bank Officer and final bank approver"
          ]
        ]
      ],
      [
        "Bank Execution",
        "Bank Officer + final bank approver",
        "Execution",
        "Finalize the bank approval and attach proof",
        "The final approver acts in the external bank, not in PRAS. The Bank Officer retrieves execution proof and routes it to Accounting.",
        [
          [
            "Review",
            "Finance approval, bank reference and final bank status"
          ],
          [
            "Record",
            "Bank receipt, transaction reference, execution date and actual amount"
          ]
        ]
      ],
      [
        "Accounting",
        "Accounting",
        "Reconciliation",
        "Match proof and record the posting",
        "Match the executed transaction to its request and record the accounting reference. After execution, return the file for correction and retain the transfer reference.",
        [
          [
            "Review",
            "Approved request, bank receipt, department and project"
          ],
          [
            "Record",
            "Posting reference and date, or correction reason"
          ]
        ]
      ]
    ],
    "cash": [
      [
        "Creator",
        "Creator",
        "New advance",
        "Create a cash advance request",
        "Create the cash request for the authorized company/department and attach the required basis. Use a project only when applicable.",
        [
          [
            "Details",
            "Department, applicable project, custodian or recipient"
          ],
          [
            "Per movement",
            "Date, purpose, amount and documents"
          ],
          [
            "Fictional example",
            "DEMO-CASH-001 · 280 SAR · workshop supplies"
          ]
        ]
      ],
      [
        "Project or Department Manager",
        "Project or Department Manager",
        "Review",
        "Review the advance request",
        "Check the scope, purpose, amounts and documents before forwarding to Treasury.",
        [
          [
            "Review",
            "Request, movements and evidence"
          ],
          [
            "Decision",
            "Forward to Treasury or return to the creator"
          ]
        ]
      ],
      [
        "Treasury",
        "Treasury",
        "Treasury review",
        "Check the cash box and advance",
        "Treasury checks the cash box or custodian. The settlement is supported by the vouchers and receipts for Accounting review.",
        [
          [
            "Review",
            "Cash box or advance reference, balance and supporting records"
          ],
          [
            "Record",
            "Funding source and Treasury notes"
          ]
        ]
      ],
      [
        "Accounting",
        "Accounting",
        "Audit before approval",
        "Audit the accounting details",
        "Review the evidence and classify the movements before sending to Finance.",
        [
          [
            "Review",
            "Movement evidence and Treasury notes"
          ],
          [
            "Record",
            "Audit result or return reason"
          ]
        ]
      ],
      [
        "Finance Authorization",
        "Finance Manager",
        "Approval",
        "Approve the advance and the budget",
        "Review the totals, Accounting audit and budget before deciding.",
        [
          [
            "Review",
            "Total, audit result and approval limit"
          ],
          [
            "After approval",
            "Accounting for final posting"
          ]
        ]
      ],
      [
        "Accounting",
        "Accounting",
        "Final posting",
        "Record and close the advance",
        "Accounting records the approved settlement in the external accounting system and records the posting reference.",
        [
          [
            "Review",
            "Finance approval, movements and evidence"
          ],
          [
            "Record",
            "Posting reference and date, or correction reason"
          ]
        ]
      ]
    ]
  }
};
  const select = id => document.getElementById('pras-demo' + id);
  const dialog = select('');
  const open = select('-open');
  const stages = select('-stages');
  const play = select('-play');
  const previous = select('-prev');
  const next = select('-next');
  const progress = select('-progress');
  const duration = 13000;
  const routes = ['definitions','bank','cash'];
  let route, steps;
  let words, index = 0, elapsed = 0, lastTime = 0, timer, playing = false, finished = false;

  function language() {
    return document.getElementById('pras-heading').lang === 'ar';
  }

  function updateOpener() {
    const arabic = language();
    open.textContent = arabic ? '▶ جولة تجريبية' : '▶ Demo';
    open.lang = arabic ? 'ar' : 'en';
  }

  function renderControls() {
    play.textContent = finished ? words.replay : playing ? words.pause : words.resume;
    previous.disabled = index === 0;
    next.disabled = index === steps.length - 1;
    progress.style.width = Math.min(100, (index + elapsed / duration) / steps.length * 100) + '%';
  }

  function renderStep() {
    const [, area, state, title, text, example] = steps[index];
    select('-area').textContent = area;
    select('-state').textContent = state;
    select('-step').textContent = title;
    select('-text').textContent = text;
    select('-count').textContent = (index + 1) + words.of + steps.length;
    const nextOwner = steps[index + 1]?.[1];
    const action = route === 'definitions' ? []
      : [[nextOwner ? words.nextRole : words.lastAction, nextOwner ?? words.complete]];
    select('-example').setAttribute('aria-label',words.need);
    select('-example').replaceChildren(...[...example,...action].map(([label, value]) => {
      const row = document.createElement('div');
      const term = document.createElement('dt');
      const detail = document.createElement('dd');
      term.textContent = label;
      detail.textContent = value;
      row.append(term, detail);
      return row;
    }));
    for (const [step, item] of Array.from(stages.children).entries()) {
      const button = item.firstElementChild;
      if (step === index) button.setAttribute('aria-current','step');
      else button.removeAttribute('aria-current');
    }
    select('-decision').hidden = route === 'definitions';
    select('-accept').textContent = nextOwner ? words.accept : words.lastAction;
    select('-reject').textContent = words.reject;
    select('-reason-label').textContent = words.reason;
    renderControls();
  }

  function show(indexToShow) {
    index = indexToShow;
    select('-result').textContent = '';
    select('-reason').value = '';
    elapsed = 0;
    lastTime = performance.now();
    finished = false;
    renderStep();
  }

  function setPlaying(enabled) {
    clearInterval(timer);
    playing = enabled;
    if (enabled) {
      lastTime = performance.now();
      timer = setInterval(() => {
        const now = performance.now();
        if (!document.hidden) elapsed = Math.min(duration, elapsed + now - lastTime);
        lastTime = now;
        if (elapsed >= duration) {
          if (index + 1 < steps.length) show(index + 1);
          else if (route !== 'cash') chooseRoute(routes[routes.indexOf(route) + 1]);
          else {
            finished = true;
            setPlaying(false);
          }
        } else renderControls();
      }, 100);
    }
    renderControls();
  }

  function start() {
    const arabic = language();
    words = arabic ? copy.ar : copy.en;
    dialog.lang = arabic ? 'ar' : 'en';
    dialog.dir = arabic ? 'rtl' : 'ltr';
    select('-title').textContent = words.title;
    select('-note').textContent = words.note;
    select('-close').textContent = words.close;
    previous.textContent = words.previous;
    next.textContent = words.next;
    dialog.showModal();
    const choices = select('-routes');
    choices.replaceChildren(...routes.map((key, i) => {
      const button = document.createElement('button');
      button.type = 'button';
      button.textContent = words.labels[i];
      button.onclick = () => chooseRoute(key);
      return button;
    }));
    chooseRoute('definitions');
    setPlaying(true);
  }

  function chooseRoute(key) {
    route = key;
    steps = words[route];
    for (const [position, button] of Array.from(select('-routes').children).entries()) {
      button.setAttribute('aria-pressed', String(routes[position] === route));
    }
    stages.replaceChildren(...steps.map(([label], step) => {
      const item = document.createElement('li');
      const button = document.createElement('button');
      button.type = 'button';
      button.textContent = label;
      button.onclick = () => show(step);
      item.append(button);
      return item;
    }));
    show(0);
  }

  updateOpener();
  new MutationObserver(updateOpener).observe(document.getElementById('pras-heading'), {
    attributes:true, attributeFilter:['lang']
  });
  document.addEventListener('visibilitychange', () => { lastTime = performance.now(); });
  open.onclick = start;
  select('-close').onclick = () => dialog.close();
  dialog.addEventListener('close', () => setPlaying(false));
  previous.onclick = () => show(index - 1);
  next.onclick = () => show(index + 1);
  select('-accept').onclick = () => {
    if (index < steps.length - 1) show(index + 1);
    else {
      finished = true;
      elapsed = duration;
      setPlaying(false);
      select('-result').textContent = words.complete;
    }
  };
  select('-reject').onclick = () => {
    setPlaying(false);
    const field = select('-reason');
    const reason = field.value.trim();
    if (!reason) {
      select('-result').textContent = words.reasonError;
      field.focus();
      return;
    }
    show(0);
    select('-result').textContent = words.returned + ' ' + words.reason + ' — ' + reason;
  };
  play.onclick = () => {
    if (finished) show(0);
    setPlaying(!playing);
  };
})();
