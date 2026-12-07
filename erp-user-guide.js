(() => {
 'use strict';
 const guide = (en, ar, ...steps) => ({en, ar, steps});
 const pages = {
  home: guide('Workspace', 'مساحة العمل',
   ['Sign in, then open the workspace you need. Modules appear according to your permissions.','سجّل الدخول، ثم افتح مساحة العمل التي تحتاجها. تظهر الوحدات بحسب صلاحياتك.'],
   ['Use Workspace Home to return to the module list.','اضغط «Workspace Home» للعودة إلى قائمة الوحدات.']),
  budget: guide('Budget Control', 'الرقابة على الموازنة',
   ['Select the client request, project or department first. Use the relevant tab for budget, costs, billing or collections.','اختر طلب العميل أو المشروع أو القسم أولًا، ثم افتح تبويب الموازنة أو التكاليف أو الفوترة أو التحصيل.'],
   ['Keep planned and actual entries separate. Check the dates and applied filters before reading the totals.','افصل المخطط عن الفعلي. تأكد من التواريخ والفلاتر قبل قراءة المجاميع.']),
  budgetReport: guide('Budget and financial reports','تقارير الموازنة والمالية',
   ['Set the filters and date range. Check whether the report is showing planned or actual amounts.','حدّد الفلاتر والفترة، وتأكد هل التقرير يعرض مبالغ مخططة أم فعلية.'],
   ['Review the source request or project before comparing totals. Export or print from the report when available.','راجع الطلب أو المشروع قبل مقارنة المجاميع. استخدم التصدير أو الطباعة من التقرير عند توفرهما.']),
  shared: guide('Shared Data','البيانات المشتركة',
   ['Open the relevant register and look up the record before adding a new one. Inactive records may already exist.','افتح السجل المطلوب وابحث عن السجل قبل إضافة واحد جديد؛ قد يكون موجودًا وغير نشط.'],
   ['Verify item codes and names together. Changes to shared records can appear in more than one workspace.','طابق كود الصنف واسمه معًا. قد تنعكس تغييرات البيانات المشتركة على أكثر من مساحة عمل.']),
  comparisons: guide('Comparisons','المقارنات',
   ['Use Comparison Status to filter the list. Expand Item Approval Status to see where each item stands.','صفِّ القائمة من «Comparison Status»، وافتح «Item Approval Status» لتعرف مرحلة كل صنف.'],
   ['Use Add New Comparison to enter offers, View Report to read them, or Send for Review when the draft is ready.','استخدم «Add New Comparison» لإدخال العروض، أو «View Report» للاطلاع عليها، أو «Send for Review» إذا كانت المسودة جاهزة.'],
   ['Re-review / Reissue opens only the returned items in a numbered revision. Approved lines stay unchanged.','يفتح «Re-review / Reissue» الأصناف المرتجعة فقط ضمن نسخة مرقّمة، وتبقى البنود المعتمدة دون تغيير.']),
  sent: guide('Sent Comparisons','المقارنات المرسلة',
   ['Check the current status, recipient and movement history. Use the report to see item details.','تحقّق من الحالة الحالية والمستلم وسجل الإجراءات، وافتح التقرير لرؤية تفاصيل البنود.'],
   ['Withdraw a comparison only if the action is available and you intend to take it back from review.','اسحب المقارنة فقط إذا كان خيار السحب متاحًا وكنت تقصد إرجاعها من المراجعة.']),
  entry: guide('Comparison Entry','إدخال المقارنة',
   ['Select the client request and department, or choose Preliminary Pricing if there is no request yet.','اختر طلب العميل والقسم، أو اختر «Preliminary Pricing» إن لم يوجد طلب مرتبط بعد.'],
   ['Enter items, quantities, suppliers and prices. Leave a quote blank when the supplier did not quote it; do not enter zero.','أدخل الأصناف والكميات والموردين والأسعار. اترك السعر فارغًا إذا لم يقدّم المورد عرضًا، ولا تضع صفرًا بدلًا منه.'],
   ['Preview Report opens separately without saving or sending. Save & Close keeps a draft; sending is a separate action.','يفتح «Preview Report» التقرير منفصلًا دون حفظ أو إرسال. «Save & Close» يحفظ مسودة، والإرسال إجراء مستقل.']),
  revisionEntry: guide('Edit Returned Items','تعديل البنود المرتجعة',
   ['Edit only the returned lines in this numbered revision. Update the item, supplier, quantity or price as needed.','عدّل البنود المرتجعة فقط في هذه النسخة المرقّمة. غيّر الصنف أو المورد أو الكمية أو السعر حسب الحاجة.'],
   ['Preview Report opens without saving. Save Revision & Close keeps a draft. Reissue for Review sends only the included returned lines.','يفتح «Preview Report» التقرير دون حفظ. يحفظ «Save Revision & Close» مسودة. يرسل «Reissue for Review» البنود المرتجعة المشمولة فقط.']),
  report: guide('Comparison Report','تقرير المقارنة',
   ['Review the lowest original offers, recorded notes and supplier terms. Alternatives are shown separately.','راجع أدنى العروض الأصلية والملاحظات وشروط الموردين. تظهر البدائل بصورة منفصلة.'],
   ['Check the label of the historical reference before reading the percentage. Use Print Comparison Report or Export XLSX for a copy.','تأكد من اسم المرجع التاريخي قبل قراءة النسبة. استخدم «Print Comparison Report» أو «Export XLSX» للحصول على نسخة.']),
  status: guide('Open Comparison Status','حالة المقارنات المفتوحة',
   ['Search by comparison number or filter by stage. One comparison may have items in several stages at the same time.','ابحث برقم المقارنة أو صفِّ حسب المرحلة. قد تتوزع بنود مقارنة واحدة على عدة مراحل في الوقت نفسه.'],
   ['This report shows progress, not an approval action. Use Refresh for the latest status.','هذا تقرير متابعة وليس إجراء اعتماد. اضغط «Refresh» لعرض آخر حالة.']),
  archive: guide('Completed Comparisons','المقارنات المكتملة',
   ['Filter closed comparisons by outcome and open their reports to see the recorded decision.','صفِّ المقارنات المغلقة حسب النتيجة، وافتح التقرير لمعرفة القرار المسجّل.'],
   ['Finance approval and recorded Vendor PO issuance are separate milestones.','الاعتماد المالي وتسجيل إصدار أمر المورد مرحلتان منفصلتان.']),
  materials: guide('Materials by Client Purchase Request','المواد حسب طلب شراء العميل',
   ['Select a Client Purchase Request. Materials In Pricing shows quoted work in progress; Approved Materials shows awarded items.','اختر طلب شراء العميل. يعرض «Materials In Pricing» البنود قيد التسعير و«Approved Materials» البنود المعتمدة.'],
   ['Issued Vendor Purchase Orders are listed separately. A returned item does not hide other issued items.','تعرض مراجع أوامر المورد الصادرة في جزء منفصل. إرجاع بند لا يخفي البنود الأخرى الصادرة.']),
  approvedHistory: guide('Approved Item and Supplier History','سجل الأصناف والموردين المعتمد',
   ['Review prior approved comparisons and supplier participation or wins. This register does not show commercial values.','راجع المقارنات المعتمدة السابقة ومشاركات الموردين وفوزهم. لا يعرض هذا السجل القيم المالية.'],
   ['For actual historical purchase prices, use Historical Purchases and Price Analysis.','للاطلاع على أسعار الشراء التاريخية، افتح «Historical Purchases and Price Analysis».']),
  historyReports: guide('Historical Purchases','المشتريات التاريخية',
   ['Apply the department, date, group or search filters, then choose Items, Suppliers, Groups or Purchase Details.','طبّق فلاتر القسم والتاريخ والمجموعة أو البحث، ثم اختر الأصناف أو الموردين أو المجموعات أو تفاصيل الشراء.'],
   ['Compare item averages only within the same purchase unit and currency. Print and export use the applied filters.','قارن متوسطات الأصناف ضمن نفس وحدة الشراء والعملة. تستخدم الطباعة والتصدير الفلاتر المطبّقة.']),
  historyImport: guide('Historical Purchase Import','استيراد المشتريات التاريخية',
   ['Select your workbook and sheet, then verify the mapped columns, dates, units and currency.','اختر ملف Excel والورقة، ثم راجع ربط الأعمدة والتواريخ والوحدات والعملة.'],
   ['Preview the rows and confirm department mappings before importing.','اعرض معاينة الصفوف وأكّد ربط الأقسام قبل الاستيراد.']),
  historyGroups: guide('Items and Groups','الأصناف والمجموعات',
   ['Choose a main group before assigning a sub-group. Search for existing records before creating a group.','اختر المجموعة الرئيسية قبل تعيين مجموعة فرعية، وابحث عن السجلات الموجودة قبل إنشاء مجموعة.']),
  preliminary: guide('Preliminary Pricing','التسعير المبدئي',
   ['Open the report to review initial prices. If you are the assigned reviewer, record the review decision.','افتح التقرير لمراجعة الأسعار الأولية. سجّل قرار المراجعة إذا كانت المقارنة مسندة إليك.'],
   ['After preliminary approval, choose a client request, a budget reference, or archive without linking. Only a client request can start the normal purchase-approval route.','بعد الاعتماد المبدئي، اختر الربط بطلب عميل أو مرجع موازنة أو الأرشفة دون ربط. يبدأ مسار اعتماد الشراء المعتاد فقط بالربط بطلب عميل.']),
  project: guide('Project Manager Review','مراجعة مدير المشروع',
   ['Open an assigned comparison and review each item’s specifications, including alternatives. Supplier identities may be hidden.','افتح مقارنة مسندة إليك وراجع مواصفات كل صنف والبدائل. قد تكون أسماء الموردين مخفية.'],
   ['Record each decision and explain returned items. Send to the next eligible stage only when the review is ready.','سجّل قرار كل بند وسبب الإرجاع، ثم أرسل للمرحلة التالية المتاحة بعد اكتمال المراجعة.']),
  purchasing: guide('Purchasing Manager Review','مراجعة مدير المشتريات',
   ['Review the technical decision, offers and commercial terms. Choose a supplier or return each item that needs changes.','راجع القرار الفني والعروض والشروط التجارية. اختر المورد أو أرجع البند الذي يحتاج تعديلًا.'],
   ['Send the commercial decision to Finance for final approval. This step does not issue an order.','أرسل القرار التجاري للمدير المالي للاعتماد النهائي. هذه الخطوة لا تصدر أمر شراء.']),
  finance: guide('Finance Approval','الاعتماد المالي',
   ['Review each item, earlier decisions and the selected supplier. Enter a reason for any item you return.','راجع كل بند والقرارات السابقة والمورد المختار. أدخل سببًا لأي بند ترجعه.'],
   ['Send approved items to an eligible Vendor PO Issuer. Returned items go back to the creator.','أرسل البنود المعتمدة إلى مسؤول إصدار مؤهّل. ترجع البنود المرتجعة إلى المنشئ.']),
  issue: guide('Vendor Purchase Order Issuance','إصدار أوامر شراء الموردين',
   ['Open the assigned comparison and supplier group. Verify that the items and supplier match the financial approval.','افتح المقارنة ومجموعة المورد المسندة إليك، وتحقق من مطابقة البنود والمورد للاعتماد المالي.'],
   ['Record the actual Vendor PO reference once issued in your purchasing process. Recording it here does not send it to the supplier.','سجّل مرجع أمر شراء المورد بعد إصداره فعليًا في نظام الشراء. تسجيله هنا لا يرسله للمورد.']),
  movements: guide('Completed Workflow Movements','إجراءات سير العمل المكتملة',
   ['Review the recorded completed movements. This report is an activity record, not a list of pending approvals.','راجع إجراءات سير العمل المنجزة. هذا سجل إجراءات، وليس قائمة اعتمادات معلّقة.']),
  revision: guide('Returned Revision Report','تقرير النسخة المرتجعة',
   ['Open the numbered revision to view its returned lines. A draft revision can be edited from Re-review / Reissue in the comparison list.','افتح النسخة المرقّمة للاطلاع على البنود المرتجعة. لتعديل المسودة استخدم «Re-review / Reissue» من قائمة المقارنات.'],
   ['Saving a draft does not send it. Reissue explicitly to send only the included lines for review.','حفظ المسودة لا يرسلها. اختر إعادة الإصدار صراحة لإرسال البنود المشمولة فقط للمراجعة.']),
  admin: guide('User Administration','إدارة المستخدمين',
   ['Select the user’s workspaces, roles and permitted departments, then save. Grant only the access required.','حدّد مساحات العمل والأدوار والأقسام المسموحة للمستخدم، ثم احفظ. امنح الصلاحيات اللازمة فقط.'],
   ['Use the temporary password or reset only for the intended account. The user changes it at the next sign-in.','استخدم كلمة المرور المؤقتة أو إعادة التعيين للحساب المقصود فقط. يغيّرها المستخدم عند دخوله التالي.'])
 };
 const buildBox=pageKey=>{
  const details=document.createElement('details');
  details.className='erp-user-guide';
  const title=document.createElement('summary');
  title.append(document.createTextNode('User Guide'),document.createTextNode(' / '));
  const ar=document.createElement('span');ar.lang='ar';ar.dir='rtl';ar.textContent='إرشادات الاستخدام';title.append(ar);
  const content=document.createElement('div');content.className='erp-user-guide__body';
  details.append(title,content);
  let previous;
  const render=()=>{
   const key=pageKey();if(previous===key)return;
   previous=key;
   const data=pages[key]||pages.home;
   content.replaceChildren(...[0,1].map(i=>{
    const section=document.createElement('section');section.lang=i?'ar':'en';section.dir=i?'rtl':'ltr';
    const heading=document.createElement('h2');heading.textContent=i?data.ar:data.en;
    const list=document.createElement('ol');
    for(const step of data.steps){const line=document.createElement('li');line.textContent=step[i];list.append(line);}
    section.append(heading,list);return section;
   }));
  };
  return {details,render};
 };
 const start=()=>{
  const main=document.querySelector('main');
  if(!main)return;
  const kind=document.documentElement.dataset.erpGuide;
  const pageKey=()=>{
   const view=main.dataset.guideView||main.dataset.view||'';
   if(kind==='home'){
    if(!view||view==='module-hub')return 'home';
    if(view==='shared-data')return 'shared';
    if(['dashboard','order-analysis','closed-orders','cash','project-actuals','project-plans'].includes(view))return 'budgetReport';
    return 'budget';
   }
   if(kind==='pricing')return ({'sent-comparisons':'sent',intake:'entry',offers:'entry',approval:'entry',
    report:'report','completed-comparisons':'archive','po-materials':'materials',history:'approvedHistory',
    'po-issuance':'issue','review-queue':'purchasing','final-queue':'finance','system-administration':'admin'})[view]||'comparisons';
   if(kind==='history')return ({'reports-panel':'historyReports','manage-panel':'historyGroups'})[view]||'historyImport';
   if(kind==='workflow')return ({creator:'revision',project:'project',purchasing:'purchasing',finance:'finance',issue:'issue',completed:'movements'})[view]||'comparisons';
   return kind;
  };
  const pageBox=buildBox(pageKey);
  const nav=main.querySelector(':scope > #pricing-workflow-navigation, :scope > #nav, :scope > nav.nav');
  if(nav)nav.after(pageBox.details);else main.prepend(pageBox.details);
  new MutationObserver(pageBox.render).observe(main,{attributes:true,attributeFilter:['data-guide-view','data-view']});
  pageBox.render();
  const tender=document.getElementById('tender-dialog');
  if(tender){
   const formBox=buildBox(()=>tender.classList.contains('revision-mode')?'revisionEntry':'entry');
   tender.querySelector('.portal-dialog__content')?.prepend(formBox.details);
   new MutationObserver(()=>{if(tender.open){formBox.details.open=false;formBox.render();}})
    .observe(tender,{attributes:true,attributeFilter:['open']});
  }
 };
 if(document.readyState==='loading')document.addEventListener('DOMContentLoaded',start,{once:true});else start();
})();
