(() => {
 'use strict';
 const guide = (en, ar, ...steps) => ({en, ar, steps});
 const pages = {
  home: guide('Workspace', 'مساحة العمل',
   ['Sign in, then open the workspace you need. Modules appear according to your permissions.','سجّل الدخول، ثم افتح مساحة العمل التي تحتاجها. تظهر الوحدات بحسب صلاحياتك.'],
   ['Use Workspace Home to return to the module list.','اضغط «Workspace Home» للعودة إلى قائمة الوحدات.']),
  budgetDashboard: guide('Dashboard · Budget walkthrough','لوحة المعلومات · خطوات تشغيل الموازنة',
   ['1. To create a new project, sign in as Budget Initiator, open Project & CPR Requests, choose Request a project, enter Project name, an authorized Customer, and dates if available. If the customer is missing, use Request a customer: enter Customer name, Phone, Approved email and Relationship start date (when available), then Submit customer for department review. For an existing customer, enter its exact name; approved department linking reuses its record.','١. لإنشاء مشروع، ادخل بحساب منشئ الموازنة وافتح «Project & CPR Requests» ثم «Request a project». أدخل اسم المشروع والعميل المصرّح به والتواريخ إن توفرت. إذا لم يظهر العميل، افتح «Request a customer». أدخل «Customer name» والهاتف والبريد المعتمد وتاريخ بدء التعامل عند توفرها، ثم اضغط «Submit customer for department review». إذا كان موجودًا، أدخل اسمه الدقيق؛ يُربط بالقسم بعد الاعتماد دون تكراره.'],
   ['2. Click Submit for department review. Department Manager reviews, then Finance approves. After approval, return to Project & CPR Requests and choose Request a Client Purchase Request.','٢. اضغط «Submit for department review». يراجع مدير القسم ثم يعتمد المدير المالي. بعد الاعتماد، ارجع إلى «Project & CPR Requests» واختر «Request a Client Purchase Request».'],
   ['3. Select the approved Project, enter Client Purchase Order Number, ERP Code, Billing type (Milestones or Monthly rental), Contract value when available, and Start/End date. Submit for department review. After Finance approval, the request becomes available to the authorized workspaces.','٣. اختر المشروع المعتمد، وأدخل رقم أمر شراء العميل «Client Purchase Order Number»، وكود النظام «ERP Code»، وطريقة الفوترة «Billing type» (مراحل أو إيجار شهري)، وقيمة العقد إن توفرت وتاريخ البداية والنهاية. أرسل للمراجعة؛ بعد اعتماد المالية يصبح الطلب متاحًا للبوابات المصرّح لها.'],
   ['4. Open New Budget → Budget Register → Add New Budget. Follow Request Details, estimated cost categories and Planned Billing & Collections. Save the draft before submitting it.','٤. افتح «New Budget» ثم «Budget Register» ثم «Add New Budget». أكمل بيانات الطلب وفئات التكاليف التقديرية والفوترة والتحصيل المخططين. احفظ المسودة قبل إرسالها.'],
   ['Filter by Customer, Project and Client Purchase Order, then set the date range. Clear filters shows all requests available to you.','صفِّ حسب العميل والمشروع وأمر شراء العميل، ثم حدّد الفترة. يعرض «Clear filters» كل الطلبات المتاحة لك.'],
   ['Read billing and collections separately. Cumulative charts start at the first displayed date; open Chart values to see monthly figures.','اقرأ الفوترة والتحصيل بشكل منفصل. تبدأ الرسوم التراكمية من أول تاريخ معروض؛ افتح «Chart values» لعرض الأرقام الشهرية.']),
  budgetReports: guide('Budget Reports','تقارير الموازنة',
   ['Choose Request, Department, Customer, Project or Company. Check the date filters, then use Show details or Print / PDF.','اختر التقرير حسب الطلب أو القسم أو العميل أو المشروع أو الشركة. راجع الفترة، ثم استخدم «Show details» أو «Print / PDF».'],
   ['Variance equals actual minus estimate. No percentage is shown without an estimate. Shared billing and collections without a complete department allocation appear under Unallocated.','الانحراف هو الفعلي ناقص التقديري. لا تظهر نسبة دون تقدير. تظهر الفوترة والتحصيلات المشتركة غير الموزعة بالكامل تحت «Unallocated».']),
  budgetRegister: guide('Budget Register','سجل الموازنات',
   ['Open the budget by client PO or temporary estimate reference. Check Budget status before choosing an available action.','افتح الموازنة برقم أمر شراء العميل أو المرجع المؤقت. راجع «Budget status» قبل اختيار الإجراء المتاح.']),
  budgetPlan: guide('Request Details · Budget','بيانات الطلب · الموازنة',
   ['For a first budget, open Project & CPR Requests and make sure the project and client purchase request have completed department and Finance approval. Select the approved shared CPR in Request Details.','إذا كانت أول موازنة، تأكد من اكتمال اعتماد المشروع وطلب شراء العميل من «Project & CPR Requests». اختر طلب شراء العميل المشترك المعتمد في «Request Details».'],
   ['In the materials section, search the item by code or description. Historical Item Costs are a reference: compare the same unit, currency and date before entering your estimated unit cost and quantity.','في قسم المواد ابحث بالكود أو وصف الصنف. التكلفة التاريخية مرجع فقط؛ طابق وحدة الشراء والعملة والتاريخ قبل إدخال التكلفة التقديرية والكمية.'],
   ['Select the order from Shared Data. If it has not arrived, use Preliminary and keep the temporary reference until the order is received.','اختر أمر الشراء من البيانات المشتركة. إذا لم يصدر بعد، اختر «Preliminary» واستخدم المرجع المؤقت حتى استلامه.'],
   ['Enter project dates, advance and retention rates, and any billing and collection allocation across departments. Then enter the estimated costs.','أدخل تواريخ المشروع ونسبتي الدفعة المقدمة والاحتجاز، ووزّع الفوترة والتحصيل بين الأقسام عند الحاجة، ثم أدخل التكاليف التقديرية.'],
   ['Review totals, use Save to Supabase, then return to Budget Register and choose Submit for review. The draft is not approved until the Finance Manager completes final approval.','راجع المجاميع، واحفظ من «Save to Supabase»، ثم ارجع إلى «Budget Register» واختر «Submit for review». لا تُعد المسودة معتمدة حتى يكمل المدير المالي الاعتماد النهائي.']),
  budgetActual: guide('Request Details · Actuals','بيانات الطلب · الفعلي',
   ['Use Open saved request to select the budget for the same client PO. Then choose a cost category or Billing & Collections.','اختر موازنة أمر الشراء نفسه من «Open saved request»، ثم افتح فئة تكلفة أو «Billing & Collections».']),
  budgetPlanBilling: guide('Planned Billing & Collections','الفوترة والتحصيل المخططان',
   ['Enter planned invoices and expected collection dates. Use the invoice schedule generator when needed.','أدخل الفواتير المخططة وتواريخ التحصيل المتوقعة. استخدم مولّد جدول الفواتير عند الحاجة.'],
   ['After changing planned amounts or rates in Request Details, use Apply budget rates to recalculate advance deductions, retention and net collectible amounts.','بعد تعديل مبالغ الفواتير أو النسب في «Request Details»، استخدم «Apply budget rates» لإعادة احتساب خصم الدفعة المقدمة والاحتجاز وصافي التحصيل.']),
  budgetActualBilling: guide('Actual Billing & Collections','الفوترة والتحصيل الفعليان',
   ['Record each issued invoice and its collections separately, using the invoice reference to link each receipt.','سجّل كل فاتورة صادرة وتحصيلاتها بشكل منفصل، واربط كل تحصيل بمرجع الفاتورة.'],
   ['Record the advance invoice and its receipt before applying that advance to a regular invoice. Record retention collections separately when received.','سجّل فاتورة الدفعة المقدمة وتحصيلها قبل تسوية أي جزء منها على فاتورة عادية. سجّل تحصيل الاحتجاز منفصلًا عند استلامه.']),
  budgetPlanOverhead: guide('Administrative & General Costs · Budget','التكاليف الإدارية والعامة · الموازنة',
   ['Review the direct-cost base and enter estimated rates for applicable overhead categories. Do not repeat those costs in the direct-cost lines.','راجع أساس التكاليف المباشرة وأدخل النسب التقديرية للفئات العامة المنطبقة. لا تكرر تلك التكاليف في البنود المباشرة.']),
  budgetActualOverhead: guide('Administrative & General Costs · Actuals','التكاليف الإدارية والعامة · الفعلي',
   ['Enter the rates for the actual view. They apply to the actual direct-cost base and are calculated allocations, not supplier payments.','أدخل نسب العرض الفعلي. تُطبّق على أساس التكاليف المباشرة الفعلية وتُحسب كتوزيعات، وليست مدفوعات للموردين.']),
  budgetExcel: guide('Excel Import','استيراد Excel',
   ['Download the category workbook. Fill only the relevant sheets and match the Budget Reference to the open request. Set Entry Type to Budget or Actual as needed.','نزّل قالب الفئات واملأ الأوراق المطلوبة فقط. طابق «Budget Reference» مع الطلب المفتوح وحدّد «Budget» أو «Actual» لكل سطر.'],
   ['Check the preview and fix any duplicates or errors. Import the rows into the open request, then use Save to Supabase if you have editing access.','راجع المعاينة وعالج الأخطاء والتكرار. استورد الصفوف إلى الطلب المفتوح، ثم استخدم «Save to Supabase» إذا كانت لديك صلاحية التعديل.']),
  budgetSignIn: guide('Budget Access','الدخول إلى الموازنات',
   ['Open Workspace Home and sign in with an account that has Project Budgeting access.','افتح «Workspace Home» وسجّل الدخول بحساب لديه صلاحية الدخول إلى «Project Budgeting».']),
  shared: guide('Shared Data','البيانات المشتركة',
   ['Finance Manager: open Shared Data from Workspace Home. The shared registers are read-only and limited to your authorized scope. System Administration remains separate.','المدير المالي: افتح «Shared Data» من صفحة البوابات. السجلات المشتركة للقراءة ضمن نطاق صلاحياتك، وإدارة النظام منفصلة.'],
   ['Beneficiaries: choose All beneficiaries, Suppliers or Other beneficiaries. Search by name or reference. A linked supplier has one entry; historical facility records do not activate a beneficiary for payment.','من «Beneficiaries» اختر جميع المستفيدين أو الموردين أو المستفيدين الآخرين. ابحث بالاسم أو المرجع. يظهر المورد المرتبط مرة واحدة، والسجل التاريخي لا يفعّل المستفيد للدفع.'],
   ['Registration status and Bank status are separate. A bank account must be documented and verified before bank payment; the existing payment approval workflow still applies.','حالة التسجيل «Registration status» منفصلة عن حالة البنك «Bank status». يجب توثيق الحساب البنكي والتحقق منه قبل الدفع البنكي، مع استمرار مسار اعتماد المدفوعات.'],
   ['For a new vendor, use Vendor Registry in Supplier Pricing: Procurement Officer submits, the Procurement Department Manager reviews, and Finance approves. Existing authorized PRAS creators and bank officers use the Shared Beneficiary Register for other beneficiaries.','لإضافة مورد، استخدم «Vendor Registry» في بوابة التسعير: يرفع مسؤول المشتريات الطلب، ويراجعه مدير قسم المشتريات، ثم يعتمد المدير المالي. يعرّف المنشئ أو مسؤول البنوك المصرّح له المستفيدين الآخرين من «Shared Beneficiary Register».'],
   ['Customers are defined through the Budget Initiator approval workflow, not System Administration. The Budget Initiator submits customer, project and Client Purchase Request records from Project & CPR Requests for Department Manager review and Finance approval.','يرفع منشئ الموازنة تعريف العميل والمشروع وطلب شراء العميل من «Project & CPR Requests» لمراجعة مدير القسم واعتماد المدير المالي.'],
   ['Historical Item Costs: match item code, description, purchase unit, currency and date before using a past cost as a budget or pricing reference.','من «Historical Item Costs» طابق كود الصنف ووصفه ووحدة الشراء والعملة والتاريخ قبل استخدام التكلفة التاريخية كمرجع للتسعير أو الموازنة.']),
  comparisons: guide('Comparisons · Supplier Pricing walkthrough','المقارنات · خطوات تشغيل التسعير',
   ['1. Procurement Officer: open Vendor Registry and select the company. Enter the name in Supplier name search and click Search historical suppliers. Choose a matching Historical supplier when found; only use New registration for a truly new supplier.','١. مسؤول المشتريات: افتح «Vendor Registry» وحدد الشركة. اكتب الاسم في «Supplier name search» واضغط «Search historical suppliers». اختر المورد المطابق من «Historical supplier» إن وجد، واستخدم «New registration» فقط للمورد غير الموجود.'],
   ['2. Complete Vendor name, Phone, Email, Currency, Business / Commercial Registration number and Legal registration country code. Choose Tax registration status (Registered, Not registered, or Not applicable). If Registered, enter the Tax Registration / VAT number. Use official information, not placeholders.','٢. أكمل الاسم القانوني والهاتف والبريد والعملة ورقم السجل «Business / Commercial Registration number» ودولة التسجيل القانوني «Legal registration country code». اختر الحالة الضريبية «Tax registration status»: مسجل أو غير مسجل أو غير منطبق. إذا كان مسجلاً، أدخل رقم «Tax Registration / VAT number». لا تستخدم بيانات وهمية.'],
   ['A supplier cannot be selected for pricing until mandatory vendor fields are completed and the registration has been approved. If the supplier is not listed or details are incomplete, click Supplier not listed? Request registration beside the supplier picker. Complete the same record in Vendor Registry and send it for review; wait for approval before using it. Your unsaved comparison stays open.','لا يمكن اختيار المورد للتسعير قبل اكتمال بياناته المطلوبة واعتماد تسجيله. إذا لم يظهر المورد أو كانت بياناته ناقصة، اضغط «Supplier not listed? Request registration» بجانب اختيار المورد. أكمل السجل نفسه في «Vendor Registry» وأرسله للمراجعة، وانتظر الاعتماد قبل استخدامه. تبقى المقارنة غير المحفوظة مفتوحة.'],
   ['3. Enter Bank name, Account holder, Bank country code, Account ID format and IBAN or account number. Enter SWIFT / BIC, Secondary account number or Intermediary bank details when applicable. Attach Bank proof (PDF, JPEG or PNG, up to 4 MB).','٣. أدخل اسم البنك وصاحب الحساب ورمز الدولة ونوع رقم الحساب والآيبان أو رقم الحساب؛ وأضف السويفت والحساب الثانوي والبنك الوسيط عند الحاجة. ارفق إثبات البنك بصيغة PDF أو JPEG أو PNG، حتى ٤ ميغابايت.'],
   ['Attach Commercial Registration certificate, Zakat certificate, National Address (or documented equivalent/not-applicable reason for a foreign vendor), VAT registration certificate if Registered, and Bank proof. Use PDF, JPEG or PNG, up to 2 MiB per non-bank document. Bank proof permits up to 4 MB. Reviewers use Open followed by the document name to inspect it. If the request is returned, attach the current required documents again, plus fresh bank proof for an initial registration.','أرفق «Commercial Registration certificate» (السجل التجاري)، و«Zakat certificate» (شهادة الزكاة)، و«National Address» (العنوان الوطني) أو البديل الموثق أو سبب عدم الانطباق للأجنبي، و«VAT registration certificate» عند التسجيل الضريبي، و«Bank proof» (شهادة البنك). استخدم PDF أو JPEG أو PNG بحد ٢ ميبيبايت لكل مستند غير بنكي، و٤ ميغابايت لإثبات البنك. يفتح المراجع المستند بالزر «Open» متبوعًا باسمه. عند الإرجاع، أعد إرفاق المستندات المطلوبة الحالية، وإثبات البنك الجديد عند إرجاع التسجيل الأولي.'],
   ['4. Select Send to Procurement review. Procurement Department Manager reviews the request and chooses Complete Procurement review or Return request. Finance opens the bank proof, verifies it, and selects Finalize Vendor approval or Return request.','٤. اضغط «Send to Procurement review». مدير المشتريات يراجع ويختار «Complete Procurement review» أو «Return request». يفتح المدير المالي إثبات الحساب ويراجعه، ثم يختار «Finalize Vendor approval» أو الإرجاع.'],
   ['5. Open Add New Comparison. Under Comparison Details choose Client Purchase Request Pricing, choose Customer first, then its Project, then use Search by PO Number or ERP Code and select the approved Client Purchase Order. Select Pricing Date and Department. Procurement Officers can create comparisons for any eligible department within their assigned company; the selected client order must belong to that department. Click Continue to Supplier Offers. If the customer PO has not arrived, choose Preliminary Pricing.','٥. افتح «Add New Comparison». في «Comparison Details» اختر «Client Purchase Request Pricing» واختر العميل أولاً ثم مشروعه ثم ابحث من «Search by PO Number or ERP Code» واختر أمر شراء العميل المعتمد. حدّد تاريخ التسعير والقسم. يستطيع مسؤول المشتريات إنشاء مقارنة لأي قسم مؤهل ضمن شركته، على أن يرتبط أمر شراء العميل بالقسم المختار. اضغط «Continue to Supplier Offers». إذا لم يصل طلب العميل، اختر «Preliminary Pricing».'],
   ['6. In Supplier Offers choose Add Selected Item from the item catalog or Add Item Manually. Enter item details, quantity and unit, then Add Supplier and enter the supplier offers. Check payment and delivery terms and discounts under Terms & Discounts. Historical Item Costs are a reference only.','٦. في «Supplier Offers» اختر «Add Selected Item» من قائمة المواد أو «Add Item Manually». أدخل بيانات الصنف والكمية والوحدة ثم «Add Supplier» وعروض الموردين. راجع شروط الدفع والتسليم والخصومات في «Terms & Discounts». التكلفة التاريخية مرجع فقط.'],
   ['7. Save & Close saves a draft. Send for Review starts the assigned approval route; optional technical review comes before Procurement review, then Finance Approval and Vendor Purchase Order Issuance.','٧. يحفظ «Save & Close» المسودة. يبدأ «Send for Review» مسار الاعتماد المعيّن؛ المراجعة الفنية عند الحاجة ثم المشتريات فالاعتماد المالي وإصدار أمر المورد.'],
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
  preliminaryList: guide('Preliminary Pricing Reviews','مراجعات التسعير المبدئي',
   ['Filter the list by status and open a comparison report to read the pricing. Actions depend on your assignment and the current status.','صفِّ القائمة حسب الحالة وافتح تقرير المقارنة للاطلاع على الأسعار. تظهر الإجراءات حسب إسناد المقارنة وحالتها.']),
  preliminaryRead: guide('Preliminary Pricing Report','تقرير التسعير المبدئي',
   ['Review the quoted items and status. If no decision controls appear, use this screen to read the report and track progress.','راجع البنود المسعّرة والحالة. إذا لم تظهر أزرار القرار، استخدم الشاشة للاطلاع على التقرير ومتابعة المرحلة.']),
  preliminaryReopen: guide('Reopen Preliminary Pricing','إعادة فتح التسعير المبدئي',
   ['Use Reopen when the preliminary pricing is needed again. Then choose whether to link it or keep it as a historical reference.','اختر «Reopen» إذا احتجت إلى التسعير مجددًا، ثم قرّر ربطه أو إبقاءه مرجعًا تاريخيًا.']),
  preliminaryReview: guide('Preliminary Review','مراجعة التسعير المبدئي',
   ['Review the quoted items, record your decision and explain any return. Approval at this stage does not authorize a purchase.','راجع البنود المسعّرة وسجّل قرارك وسبب الإرجاع إن وجد. الاعتماد المبدئي لا يجيز الشراء.']),
  preliminary: guide('Preliminary Pricing','التسعير المبدئي',
   ['After preliminary approval, choose a client request, a budget reference, or archive without linking. Only a client request can start the normal purchase-approval route.','بعد الاعتماد المبدئي، اختر الربط بطلب عميل أو مرجع موازنة أو الأرشفة دون ربط. يبدأ مسار اعتماد الشراء المعتاد فقط بالربط بطلب عميل.']),
  project: guide('Project Manager Review','مراجعة مدير المشروع',
   ['Open an assigned comparison and review each item’s specifications, including alternatives. Supplier names are hidden during this stage.','افتح مقارنة مسندة إليك وراجع مواصفات كل صنف والبدائل. أسماء الموردين مخفية في هذه المرحلة.'],
   ['Confirm, cancel, or return the item for repricing. When confirming, you may revise its quantity. Purchasing selects the supplier.','أكّد البند أو ألغِه أو أرجعه لإعادة التسعير. يمكنك تعديل الكمية عند التأكيد. اختيار المورد من اختصاص المشتريات.']),
  purchasing: guide('Purchasing Manager Review','مراجعة مدير المشتريات',
   ['For a vendor registration, open Vendor Registry, check the request and supporting information, then select Complete Procurement review or Return request with a reason.','لتسجيل مورد، افتح «Vendor Registry» وراجع بيانات الطلب ومستنداته، ثم اختر «Complete Procurement review» أو «Return request» مع ذكر السبب.'],
   ['Review the technical decision, offers and commercial terms. Choose a supplier or return each item that needs changes.','راجع القرار الفني والعروض والشروط التجارية. اختر المورد أو أرجع البند الذي يحتاج تعديلًا.'],
   ['Send the commercial decision to Finance for final approval. This step does not issue an order.','أرسل القرار التجاري للمدير المالي للاعتماد النهائي. هذه الخطوة لا تصدر أمر شراء.']),
  finance: guide('Finance Approval','الاعتماد المالي',
   ['New vendors: in Vendor Registry, open the masked bank proof, verify the account ownership against the vendor details, then select Finalize Vendor approval or Return request with a reason.','للمورد الجديد: من «Vendor Registry» افتح إثبات البنك، وطابق ملكية الحساب مع بيانات المورد، ثم اختر «Finalize Vendor approval» أو «Return request» مع السبب.'],
   ['Review each item, earlier decisions and the selected supplier. Enter a reason for any item you return.','راجع كل بند والقرارات السابقة والمورد المختار. أدخل سببًا لأي بند ترجعه.'],
   ['Send approved items to an eligible Vendor PO Issuer. Returned items go back to the creator.','أرسل البنود المعتمدة إلى مسؤول إصدار مؤهّل. ترجع البنود المرتجعة إلى المنشئ.']),
  issue: guide('Vendor Purchase Order Issuance','إصدار أوامر شراء الموردين',
   ['The Vendor PO is a purchasing commitment. Issuing or approving it does not post an Actual Cost. Record actual expenses through the authorized Project Budgeting Actuals workflow when the cost is incurred and supported.','أمر شراء المورد التزام شراء. لا يسجّل إصداره أو اعتماده تكلفة فعلية. سجّل التكلفة بعد تحققها وتوثيقها ضمن مسار الفعلي في الموازنات.'],
   ['Open the assigned comparison and supplier group. Verify that the items and supplier match the financial approval.','افتح المقارنة ومجموعة المورد المسندة إليك، وتحقق من مطابقة البنود والمورد للاعتماد المالي.'],
   ['Record the actual Vendor PO reference once issued in your purchasing process. Recording it here does not send it to the supplier.','سجّل مرجع أمر شراء المورد بعد إصداره فعليًا في نظام الشراء. تسجيله هنا لا يرسله للمورد.']),
  workflowAccess: guide('Workflow Access','صلاحيات سير العمل',
   ['Only stages assigned to your account are actionable. Return to Workspace Home to open one of your available workspaces.','يمكنك تنفيذ الإجراءات في المراحل المسندة إلى حسابك فقط. ارجع إلى «Workspace Home» لفتح وحدة متاحة لك.']),
  movements: guide('Completed Workflow Movements','إجراءات سير العمل المكتملة',
   ['Review the recorded completed movements. This report is an activity record, not a list of pending approvals.','راجع إجراءات سير العمل المنجزة. هذا سجل إجراءات، وليس قائمة اعتمادات معلّقة.']),
  revision: guide('Returned Revision Report','تقرير النسخة المرتجعة',
   ['Open the numbered revision to view its returned lines. A draft revision can be edited from Re-review / Reissue in the comparison list.','افتح النسخة المرقّمة للاطلاع على البنود المرتجعة. لتعديل المسودة استخدم «Re-review / Reissue» من قائمة المقارنات.'],
   ['Saving a draft does not send it. Reissue explicitly to send only the included lines for review.','حفظ المسودة لا يرسلها. اختر إعادة الإصدار صراحة لإرسال البنود المشمولة فقط للمراجعة.']),
  admin: guide('User Administration','إدارة المستخدمين',
   ['Select the user’s workspaces, roles and permitted departments, then save. Grant only the access required.','حدّد مساحات العمل والأدوار والأقسام المسموحة للمستخدم، ثم احفظ. امنح الصلاحيات اللازمة فقط.'],
   ['Use the temporary password or reset only for the intended account. The user changes it at the next sign-in.','استخدم كلمة المرور المؤقتة أو إعادة التعيين للحساب المقصود فقط. يغيّرها المستخدم عند دخوله التالي.'])
 };
 const budgetCostNames={
  materials:['Materials Used','المواد المستخدمة'],labor:['Direct Labor','العمالة المباشرة'],
  equipment:['Rented Machinery & Equipment','الآلات والمعدات المستأجرة'],services:['Logistics & Other Services','الخدمات اللوجستية والأخرى'],
  contract:['Subcontractors','مقاولو الباطن'],assets:['Project Assets','أصول المشروع'],
  supplies:['Tools, Safety & Consumables','الأدوات والسلامة والمستهلكات']
 };
 const budgetRegisterSteps={
  add:['Use Add New Budget to begin. Save to Supabase creates a draft; it does not send the draft for review.','ابدأ من «Add New Budget». يحفظ «Save to Supabase» المسودة ولا يرسلها للمراجعة.'],
  submit:['When a saved draft is ready, use Submit for review.','بعد اكتمال المسودة المحفوظة، اضغط «Submit for review».'],
  review:['Open a submitted budget, review the costs and billing schedule, then choose Complete review or Return to draft.','افتح الموازنة المرسلة، وراجع التكاليف وجدول الفوترة، ثم اختر «Complete review» أو «Return to draft».'],
  approve:['After review, use Approve & lock to lock the plan, or Return to draft if it needs correction. Actuals remain separate.','بعد المراجعة، اختر «Approve & lock» لقفل المخطط، أو «Return to draft» للتصحيح. تبقى البيانات الفعلية منفصلة.'],
  return:['Use Return to draft if the budget needs correction before continuing.','إذا احتاجت الموازنة إلى تصحيح قبل المتابعة، اختر «Return to draft».'],
  reopen:['Use Open budget revision to revise an approved plan through the workflow.','لتعديل المخطط المعتمد ضمن مسار العمل، اختر «Open budget revision».']
 };
 function guideData(key){
  const [view,section,flags]=key.split(':');
  if(view==='budgetRegister'){
   const base=pages.budgetRegister;
   const permissions=(section||'').split(',');
   return {...base,steps:base.steps.concat(permissions.filter(k=>!(k==='return'&&(permissions.includes('review')||permissions.includes('approve')))).map(k=>budgetRegisterSteps[k]).filter(Boolean))};
  }
  if(view==='budgetCost'&&budgetCostNames[section]){
   const [en,ar]=budgetCostNames[section], actual=flags?.startsWith('actual');
   const locked=flags?.endsWith('-locked');
   return guide(en+(actual?' · Actuals':' · Budget'),ar+(actual?' · الفعلي':' · الموازنة'),
    actual?['Use posted amounts and the department that incurred the cost.','استخدم المبالغ الفعلية المسجلة والقسم الذي تحمل التكلفة.']:['Use estimated amounts and the department that will incur the cost.','استخدم المبالغ التقديرية والقسم الذي سيتحمل التكلفة.'],
    ...(locked?[]:[['For this cost category and entry type, use summary (Monthly or Weekly) or Detailed, not both. Save to Supabase when done.','لهذه الفئة ونوع الإدخال، اختر الملخص الشهري أو الأسبوعي أو الإدخال التفصيلي، ولا تخلط بينهما. احفظ عبر «Save to Supabase» بعد الانتهاء.']]),
    ...(locked?[['This view is read-only. Check Budget Register for actions available to you.','هذا العرض للقراءة فقط. راجع «Budget Register» لمعرفة الإجراءات المتاحة لك.']]:[]));
  }
  if(key.endsWith('-locked')){
   const base=pages[key.slice(0,-7)];
   if(base)return {...base,steps:[['This view is read-only. Check Budget Register for actions available to you.','هذا العرض للقراءة فقط. راجع «Budget Register» لمعرفة الإجراءات المتاحة لك.'],...(['budgetActual','budgetExcel'].includes(key.slice(0,-7))?base.steps.slice(0,1):[])]};
  }
  return pages[key]||pages.home;
 }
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
   const data=guideData(key);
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
    return 'home';
   }
   if(kind==='projectBudget')return view||'budgetSignIn';
   if(kind==='preliminary')return view||'preliminaryList';
   if(kind==='pricing')return ({'sent-comparisons':'sent',intake:'entry',offers:'entry',approval:'entry',
    report:'report','completed-comparisons':'archive','po-materials':'materials',history:'approvedHistory',
    'po-issuance':'issue','review-queue':'purchasing','final-queue':'finance','system-administration':'admin'})[view]||'comparisons';
   if(kind==='history')return ({'reports-panel':'historyReports','manage-panel':'historyGroups'})[view]||'historyImport';
   if(kind==='workflow')return ({creator:'revision',project:'project',purchasing:'purchasing',finance:'finance',issue:'issue',completed:'movements',restricted:'workflowAccess','issuer-permissions':'admin'})[view]||'comparisons';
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
   const guideHost=tender.querySelector('#entry-workspace-guide');
   if(guideHost)guideHost.append(formBox.details);
   else tender.querySelector('.portal-dialog__content')?.prepend(formBox.details);
   new MutationObserver(()=>{if(tender.open){formBox.details.open=false;formBox.render();}})
    .observe(tender,{attributes:true,attributeFilter:['open']});
  }
 };
 if(document.readyState==='loading')document.addEventListener('DOMContentLoaded',start,{once:true});else start();
})();
