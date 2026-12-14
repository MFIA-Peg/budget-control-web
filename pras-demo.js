(() => {
  'use strict';
  const copy = {
  "en": {
    "title": "Payments Workflow Demo",
    "note": "Illustrated example · no live data",
    "close": "Close",
    "previous": "Previous",
    "next": "Next",
    "pause": "Pause",
    "resume": "Resume",
    "replay": "Replay",
    "of": " / ",
    "steps": [
      [
        "Beneficiary",
        "Beneficiary Register",
        "Registered",
        "Add the beneficiary",
        "Enter the beneficiary and bank details. Attach official proof of account ownership and save the beneficiary directly.",
        [
          [
            "Beneficiary",
            "Demo Services"
          ],
          [
            "Bank details",
            "Account, IBAN and SWIFT"
          ],
          [
            "Attachment",
            "Account ownership proof"
          ]
        ]
      ],
      [
        "Create request",
        "Request Creators",
        "Draft",
        "Create a payment request",
        "Choose the department, project and beneficiary. Enter the amount, currency and due date, and add supporting documents.",
        [
          [
            "Department",
            "Operations"
          ],
          [
            "Payment",
            "SAR 12,500"
          ],
          [
            "Attachment",
            "Supplier invoice"
          ]
        ]
      ],
      [
        "Manager review",
        "Department or Project Manager",
        "In review",
        "Review the payment request",
        "Submit the request to the assigned manager. The manager checks the purpose and documents and approves or returns it for a correction.",
        [
          [
            "Request",
            "Demo payment request"
          ],
          [
            "Review",
            "Purpose and supporting documents"
          ],
          [
            "Actions",
            "Approve or return"
          ]
        ]
      ],
      [
        "Finance",
        "Finance",
        "Initial approval",
        "Approve and select funding",
        "Finance reviews the request and selects the funding account and planned payment date. The workflow uses the configured approval rules.",
        [
          [
            "Funding source",
            "Company bank account"
          ],
          [
            "Payment date",
            "Planned by Finance"
          ],
          [
            "Next step",
            "Treasury allocation"
          ]
        ]
      ],
      [
        "Final approvals",
        "Treasury and Final Approvers",
        "As configured",
        "Allocate funds and complete any final approvals",
        "Treasury allocates the funding. Where the request requires executive approval, the final approvers complete their steps before bank execution.",
        [
          [
            "Treasury",
            "Funding allocation"
          ],
          [
            "Executive approval",
            "When required"
          ],
          [
            "Next step",
            "Bank processing"
          ]
        ]
      ],
      [
        "Bank execution",
        "Bank Transactions",
        "Proof of payment",
        "Record the transaction and attach proof",
        "Record the bank operation and its reference. Complete any bank authorization shown for the request, then confirm the payment and attach proof.",
        [
          [
            "Reference",
            "DEMO-BANK-01"
          ],
          [
            "Attachment",
            "Bank payment receipt"
          ],
          [
            "Result",
            "Payment proof available to Accounting"
          ]
        ]
      ],
      [
        "Cash and reports",
        "Cash Treasury · Accounting",
        "Follow-up",
        "Follow cash batches and payment reports",
        "Cash payments use Cash Batches for submission and review. Accounting follows the cash batch or the bank payment proof. Reports let users follow payments by available filters.",
        [
          [
            "Cash",
            "Cash Batches"
          ],
          [
            "Accounting",
            "Review evidence"
          ],
          [
            "Reports",
            "Filter and track payments"
          ]
        ]
      ]
    ]
  },
  "ar": {
    "title": "جولة في بوابة الدفعات",
    "note": "مثال توضيحي · بيانات تجريبية",
    "close": "إغلاق",
    "previous": "السابق",
    "next": "التالي",
    "pause": "إيقاف مؤقت",
    "resume": "متابعة",
    "replay": "إعادة الجولة",
    "of": " / ",
    "steps": [
      [
        "المستفيد",
        "سجل المستفيدين",
        "مسجّل",
        "أضف المستفيد",
        "أدخل معلومات المستفيد وحسابه البنكي، وأرفق مستند إثبات الحساب الرسمي. احفظ المستفيد ليصبح متاحًا للاختيار.",
        [
          [
            "المستفيد",
            "شركة الخدمات التجريبية"
          ],
          [
            "معلومات البنك",
            "رقم الحساب والآيبان والسويفت"
          ],
          [
            "المرفق",
            "إثبات ملكية الحساب"
          ]
        ]
      ],
      [
        "إنشاء الطلب",
        "المنشئون",
        "مسودة",
        "أنشئ طلب دفعة",
        "اختر القسم والمشروع والمستفيد، وأدخل المبلغ والعملة وتاريخ الاستحقاق، وأرفق مستندات الطلب.",
        [
          [
            "القسم",
            "العمليات"
          ],
          [
            "المبلغ",
            "١٢٬٥٠٠ ريال سعودي"
          ],
          [
            "المرفق",
            "فاتورة المورد"
          ]
        ]
      ],
      [
        "مراجعة المدير",
        "مدير القسم أو المشروع",
        "قيد المراجعة",
        "راجع طلب الدفعة",
        "أرسل الطلب إلى المدير المعيّن. يراجع المدير الغرض والمستندات، ثم يعتمد الطلب أو يعيده للتصحيح.",
        [
          [
            "الطلب",
            "طلب دفعة تجريبي"
          ],
          [
            "المراجعة",
            "الغرض والمستندات"
          ],
          [
            "الخيارات",
            "اعتماد أو إرجاع"
          ]
        ]
      ],
      [
        "المالية",
        "الإدارة المالية",
        "اعتماد أولي",
        "اعتمد وحدّد مصدر الصرف",
        "تراجع المالية الطلب وتحدد حساب الصرف والتاريخ المخطط له. تُطبّق إعدادات الاعتماد المرتبطة بالطلب.",
        [
          [
            "مصدر الصرف",
            "حساب الشركة البنكي"
          ],
          [
            "تاريخ الدفع",
            "تحدّده المالية"
          ],
          [
            "الخطوة التالية",
            "تخصيص السيولة"
          ]
        ]
      ],
      [
        "الاعتماد النهائي",
        "الخزينة والمعمّدون النهائيون",
        "حسب الإعدادات",
        "خصّص السيولة وأكمل الاعتمادات المطلوبة",
        "تخصص الخزينة السيولة. إذا تطلّب الطلب اعتمادًا تنفيذيًا، يكمل المعمّدون خطواتهم قبل التنفيذ البنكي.",
        [
          [
            "الخزينة",
            "تخصيص السيولة"
          ],
          [
            "الاعتماد التنفيذي",
            "عند الحاجة"
          ],
          [
            "الخطوة التالية",
            "المعالجة البنكية"
          ]
        ]
      ],
      [
        "التنفيذ البنكي",
        "حركات البنوك",
        "إثبات الصرف",
        "سجّل العملية وأرفق الإثبات",
        "سجّل العملية البنكية ومرجعها. أكمل أي اعتماد بنكي يظهر للطلب، ثم أكّد الصرف وأرفق الإثبات.",
        [
          [
            "مرجع العملية",
            "DEMO-BANK-01"
          ],
          [
            "المرفق",
            "إيصال التحويل"
          ],
          [
            "النتيجة",
            "الإثبات متاح للمحاسبة"
          ]
        ]
      ],
      [
        "النقد والتقارير",
        "الخزينة النقدية والمحاسبة",
        "المتابعة",
        "تابع الدفعات النقدية والتقارير",
        "تُرفع الدفعات النقدية للمراجعة عبر دفعات الخزينة النقدية. تتابع المحاسبة الدفعة النقدية أو إثبات الصرف البنكي، وتتيح التقارير تصفية الدفعات ومتابعتها.",
        [
          [
            "النقد",
            "دفعات الخزينة النقدية"
          ],
          [
            "المحاسبة",
            "مراجعة الإثبات"
          ],
          [
            "التقارير",
            "تصفية الدفعات ومتابعتها"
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
  const duration = 9500;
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
    next.disabled = index === words.steps.length - 1;
    progress.style.width = Math.min(100, (index + elapsed / duration) / words.steps.length * 100) + '%';
  }

  function renderStep() {
    const [, area, state, title, text, example] = words.steps[index];
    select('-area').textContent = area;
    select('-state').textContent = state;
    select('-step').textContent = title;
    select('-text').textContent = text;
    select('-count').textContent = (index + 1) + words.of + words.steps.length;
    select('-example').replaceChildren(...example.map(([label, value]) => {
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
    renderControls();
  }

  function show(indexToShow) {
    index = indexToShow;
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
          if (index + 1 < words.steps.length) show(index + 1);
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
    stages.replaceChildren(...words.steps.map(([label], step) => {
      const item = document.createElement('li');
      const button = document.createElement('button');
      button.type = 'button';
      button.textContent = label;
      button.onclick = () => show(step);
      item.append(button);
      return item;
    }));
    show(0);
    dialog.showModal();
    setPlaying(true);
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
  play.onclick = () => {
    if (finished) show(0);
    setPlaying(!playing);
  };
})();
