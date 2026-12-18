// Monthly workbook format from budget-control. Uses the workspace session only.
window.monthlyEntry=async function(rpc,refresh){
 const el=id=>document.getElementById('mp-'+id);
 const tools=document.getElementById('monthly-tools');
 const list=el('list'),center=el('center'),customer=el('customer'),file=el('file'),confirm=el('confirm');
 let directory,centers,pending,version=0;
 const message=t=>el('status').textContent=t;
 const manage=(action,project=null)=>rpc('budget_dashboard_manage_projects',{p_action:action,p_project:project});
 const upload=(rows,commit)=>rpc('budget_dashboard_import_monthly',{p_rows:rows,p_commit:commit});
 function reset(){version++;pending=null;confirm.disabled=true;file.value='';message('')}
 function select(){
  const p=directory.projects.find(x=>x.id===list.value);
  el('fields').hidden=!p&&!centers.length;
  el('fields').style.display=el('fields').hidden?'none':'grid';
  center.disabled=customer.disabled=!!p;
  center.replaceChildren(...(p?[new Option(p.center_label||'الربط الحالي ثابت','')]:
   [new Option('اختر مركز التكلفة',''),...centers.map(c=>new Option([c.company,c.department,c.center].join(' · '),c.id))]));
  customer.value=directory.customers.find(x=>x.id===p?.customer_id)?.name||'';
  el('code').value=p?.code||'';el('name').value=p?.name||'';
  el('type').value=p?.project_type||'service';
  el('start').value=p?.planned_start_date||'';el('end').value=p?.planned_end_date||'';
 }
 async function load(id){
  directory=await manage('list');
  list.replaceChildren(...(centers.length?[new Option('مشروع جديد','')]:[]),
    ...directory.projects.map(p=>new Option(p.code+' · '+p.name,p.id)));
  if(id)list.value=id;
  select();
 }
 tools.hidden=true;reset();
 try{
  centers=await rpc('budget_dashboard_project_entry',{p_project:null});
  await load();tools.hidden=false;el('new').hidden=!centers.length;
 }catch{return}
 list.onchange=()=>{reset();select()};
 el('new').onclick=()=>{list.value='';list.onchange()};
 el('form').onsubmit=async event=>{
  event.preventDefault();reset();el('save').disabled=true;
  const p=directory.projects.find(x=>x.id===list.value);
  const data={code:el('code').value,name:el('name').value,project_type:el('type').value,
   planned_start_date:el('start').value||null,planned_end_date:el('end').value||null};
  try{
   const result=p?await manage('save',{...p,...data}):await rpc('budget_dashboard_project_entry',
      {p_project:{...data,center_id:center.value,customer:customer.value}});
   await load(result.id);await refresh();message('تم حفظ المشروع');
  }catch{message('تعذّر الحفظ. تحقق من الصلاحية واسم العميل والكود والتواريخ.')}
  finally{el('save').disabled=false}
 };
 file.onchange=async()=>{
  const current=++version,source=file.files[0];pending=null;confirm.disabled=true;
  if(!source)return;
  message('جارٍ التحقق من الملف…');
  try{
   if(source.size>10485760)throw Error();
   const projects=await rpc('budget_dashboard_projects',{});
   const {rows,errors}=await parseWorkbook(source,projects);
   if(errors.length||!rows.length||rows.length>10000)throw Error();
   const preview=await upload(rows,false);
   if(current!==version)return;
   if(preview.errors.length)throw Error();
   pending=rows;confirm.disabled=false;
   message('المعاينة · '+rows.length+' سجل · '+[...new Set(rows.map(r=>r.project))].join('، '));
  }catch{if(current===version)message('رُفض الملف. تحقق من القالب ونطاق المشاريع والقيم.')}
 };
 confirm.onclick=async()=>{
  if(!pending)return;
  const rows=pending;reset();file.disabled=true;
  try{
   const result=await upload(rows,true);
   if(!result.saved)throw Error();
   await refresh();message('تم الاستيراد · '+result.changes);
  }catch{message('تعذّر الاستيراد. أعد التحقق من الملف والصلاحية.')}
  finally{file.disabled=false}
 };
const workbookColumns = {"الموازنة":[["project","كود المشروع"],["date","الشهر"],["category","بند التكلفة"],["amount","الموازنة المعتمدة"]],"الخطة الشهرية":[["project","كود المشروع"],["date","الشهر"],["billing","الفوترة المتوقعة"],["collection","التحصيل المتوقع"],["payment","المدفوعات المتوقعة"],["progress","الإنجاز المخطط"]],"التكاليف الفعلية":[["project","كود المشروع"],["date","تاريخ التكلفة"],["category","بند التكلفة"],["reference","مرجع التكلفة"],["amount","المبلغ"]],"الفوترة":[["project","كود المشروع"],["date","تاريخ الفاتورة"],["reference","رقم الفاتورة"],["amount","المبلغ"]],"التحصيلات":[["project","كود المشروع"],["date","تاريخ التحصيل"],["reference","مرجع التحصيل"],["amount","المبلغ"],["invoice_reference","رقم الفاتورة"]],"المدفوعات":[["project","كود المشروع"],["date","تاريخ الدفع"],["reference","مرجع الدفع"],["amount","المبلغ"]],"الإنجاز":[["project","كود المشروع"],["date","الشهر"],["progress","نسبة الإنجاز الفعلية"],["note","ملاحظة"]]};
const workbookKinds = ['budget', 'plan', 'cost', 'invoice', 'collection', 'payment', 'progress'];
const workbookSheets = Object.keys(workbookColumns);
async function parseWorkbook(file,projects) {
    const workbook = new ExcelJS.Workbook();
    await workbook.xlsx.load(await file.arrayBuffer());
    const cover = workbook.getWorksheet('مرجع الرفع');
    const names = workbook.worksheets.map(sheet => sheet.name).filter(name => name !== 'مرجع الرفع');
    const expected = [workbookSheets.slice(0, 2), workbookSheets.slice(2)].find(group =>
        group.length === names.length && group.every(name => names.includes(name)));
    if (!expected) throw new Error('أسماء الأوراق غير مطابقة للقالب المعتمد.');
    const rows = [];
    const errors = [];
    for (const name of expected) {
        const sheet = workbook.getWorksheet(name);
        const columns = workbookColumns[name];
        if (columns.some(([, title], i) => sheet.getRow(1).getCell(i + 1).text.trim() !== title)) {
            errors.push({sheet: name, row: 1, message: 'عناوين الأعمدة غير مطابقة.'});
            continue;
        }
        sheet.eachRow((row, index) => {
            if (index === 1) return;
            const record = {sheet: name, row: index, kind: workbookKinds[workbookSheets.indexOf(name)]};
            let error = '';
            for (const [i, [key]] of columns.entries()) {
                const value = row.getCell(i + 1).value;
                if (value == null || value === '') continue;
                if (value instanceof Date && key === 'date') {
                    record[key] = value.toISOString().slice(0, 10);
                } else if (typeof value === 'string' || typeof value === 'number') {
                    record[key] = String(value).trim();
                } else {
                    error = 'استخدم قيمة مباشرة في كل خلية.';
                }
                if (key === 'project' && typeof value !== 'string') error = 'اكتب كود المشروع كنص لحفظ الأصفار.';
            }
            if (!error && Object.keys(record).length === 3) return;
            if (['budget', 'plan', 'progress'].includes(record.kind) && /^\d{4}-\d{2}$/.test(record.date)) record.date += '-01';
            if (error) errors.push({sheet: name, row: index, message: error});
            else rows.push(record);
        });
    }
    if (cover) {
        const specs = [];
        cover.eachRow((row, index) => {
            if (index === 1) return;
            const [from, to, code, dept] = [1,2,3,4].map(i => row.getCell(i).text.trim());
            if (!(from || to || code || dept)) return;
            if (![from,to].every(month => /^\d{4}-(0[1-9]|1[0-2])$/.test(month)) || to < from) {
                errors.push({sheet:'مرجع الرفع',row:index,message:'أدخل نطاق أشهر صحيحًا بصيغة YYYY-MM.'});
                return;
            }
            specs.push({from,to,code,dept});
        });
        if (!specs.length && !errors.length) errors.push({sheet:'مرجع الرفع',row:2,message:'أدخل فترة الرفع.'});
        const lookup = new Map(projects.map(item => [item.project_code,item.department]));
        for (const row of rows) {
            const month = row.date?.slice(0,7);
            if (lookup.has(row.project) && specs.some(s => month >= s.from && month <= s.to &&
                (!s.code || s.code === row.project) && (!s.dept || s.dept === lookup.get(row.project)))) continue;
            errors.push({sheet:row.sheet,row:row.row,message:'المشروع أو الفترة أو القسم خارج مرجع الرفع.'});
        }
    }
    return {rows, errors};
}


};
