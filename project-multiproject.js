(function(root){'use strict';
// One department workbook, exact original Rawabi worksheet model per slot.
const H=['Slot','Project ID','Order ID','Client PO Number','Allocated contract excl VAT SAR','VAT %','Cost Center Mode','Start Date','End Date','Delivery Date','Final Payment Date','PO Date','Advance?','Advance Treatment','Advance %','Advance Recovery %','Advance Invoice Date','Advance Payment Days','Retention %','Retention Basis','Retention Days','Payment Basis','Payment Days'];
const plain=x=>{const v=x.value;if(v==null)return '';if(v instanceof Date)return v.toISOString().slice(0,10);if(typeof v==='string'||typeof v==='number')return String(v).trim();throw Error('Project Index uses plain values, not formulas.');};
const norm=x=>String(x??'').trim().toLowerCase().replace(/\s+/g,' ');
const safeId=v=>/^\d+$/.test(v)&&BigInt(v)>0n&&String(BigInt(v))===v;
const iso=v=>/^\d{4}-\d{2}-\d{2}$/.test(v)&&Number.isFinite(Date.parse(v))&&new Date(v+'T00:00:00Z').toISOString().slice(0,10)===v;
function index(book,company,department,year){
 const scope=book.getWorksheet('Scope'),s=book.getWorksheet('Project Index');if(!scope||!s)throw Error('Download the detailed department workbook template.');
 if(plain(scope.getCell('B2'))!==String(company)||plain(scope.getCell('B3'))!==String(department)||plain(scope.getCell('B4'))!==String(year))throw Error('Workbook scope mismatch.');
 if(s.rowCount>11||s.columnCount!==H.length||H.some((h,i)=>plain(s.getRow(1).getCell(i+1))!==h))throw Error('Invalid Project Index headers or size.');
 const rows=[],seen=new Set(),slots=new Set();for(let i=2;i<=s.rowCount;i++){const v=H.map((_,j)=>plain(s.getRow(i).getCell(j+1)));if(v.slice(1).every(x=>!x))continue;
 const [slot,projectId,orderId,po,value,vat,centerMode,start,end,delivery,final,poDate,advance,treatment,advancePct,recovery,advanceDate,advanceDays,retention,retentionBasis,retentionDays,paymentBasis,paymentDays]=v;
 if(!/^P(0[1-9]|10)$/.test(slot)||slots.has(slot)||!safeId(projectId)||!safeId(orderId)||seen.has(orderId)||!po)throw Error('Invalid or duplicate project slot/PO at row '+i);
 if(!/^\d+(\.\d{1,2})?$/.test(value)||Number(value)<=0||!['main','subdivided'].includes(centerMode)||![start,end,delivery,final,poDate].every(iso)||start>end||end>final||delivery>final)throw Error('Complete project financial amount, cost-center mode and project/PO dates at row '+i);
 if(!['Yes','No'].includes(advance)||!['Recovered from later invoices','Part of contract billing allocation'].includes(treatment)||!['Invoice date','Customer delivery','Project closure'].includes(paymentBasis)||!['Invoice date','Customer delivery','Project closure'].includes(retentionBasis))throw Error('Complete explicit commercial terms at row '+i);
 for(const [a,n] of [[vat,'VAT'],[advancePct,'Advance'],[recovery,'Recovery'],[retention,'Retention']])if(!/^\d+(\.\d{1,2})?$/.test(a)||Number(a)>100)throw Error(n+' percentage is required and must be 0–100 at row '+i);
 for(const a of [advanceDays,retentionDays,paymentDays])if(!/^\d+$/.test(a)||Number(a)>3650)throw Error('Explicit payment days required at row '+i);
 if(advance==='Yes'&&(!iso(advanceDate)||Number(advancePct)<=0||treatment==='Recovered from later invoices'&&Number(recovery)<=0)||advance==='No'&&(Number(advancePct)!==0||Number(recovery)!==0||advanceDate))throw Error('Advance terms do not reconcile at row '+i);
 rows.push({slot,projectId,orderId,po,value,vat,centerMode,start,end,delivery,final,poDate,advance,treatment,advancePct,recovery,advanceDate,advanceDays,retention,retentionBasis,retentionDays,paymentBasis,paymentDays});seen.add(orderId);slots.add(slot);
 }if(!rows.length)throw Error('Enter at least one project in Project Index.');
 return rows;
}
function block(book,slot,B){
 const allowed=[...(B.recognizedNames||B.names),B.combinedAssetName,'Budget Summary','Unit Rates','S Curve','Instructions'];
 const worksheets=book.worksheets.filter(w=>w.name.startsWith(slot+' ')).map(w=>{const name=w.name.slice(slot.length+1);if(!allowed.includes(name)||w.rowCount>2001)throw Error('Invalid or oversized worksheet '+w.name);return{name,rowCount:w.rowCount,getRow:r=>w.getRow(r)};});
 return{worksheets};
}
function prepare(book,scope,official,{B=root.ProjectBudgetConstruction,C=root.ProjectBudgetCommercial,uuid=()=>root.crypto.randomUUID()}={}){
 const rows=index(book,scope.company,scope.department,scope.year),byId=new Map(official.map(x=>[String(x.orderId),x])),drafts=[];
 const active=new Set(rows.map(x=>x.slot));for(const w of book.worksheets){if(['Scope','Project Index'].includes(w.name))continue;if(!/^P(0[1-9]|10) /.test(w.name))throw Error('Unexpected worksheet '+w.name);const slot=w.name.slice(0,3);if(!active.has(slot)&&w.name.slice(4)!=='Budget Summary'&&w.rowCount>1){const nonempty=w.getRows(2,Math.max(0,w.rowCount-1))?.some(row=>row.values.some(v=>v!=null&&String(v).trim()));if(nonempty)throw Error('Filled worksheet for unlisted project '+slot);}}
 for(const x of rows){const o=byId.get(x.orderId);if(!o||String(o.projectId)!==x.projectId||String(o.companyId)!==String(scope.company)||String(o.departmentId)!==String(scope.department)||o.type!==B.TYPE||norm(o.po)!==norm(x.po)||o.existingBudget)throw Error('Project/order not authorized or already budgeted: '+x.slot);
 if(!Number.isFinite(Number(o.contractValue))||Number(o.contractValue)<=0||Number(x.value)>Number(o.contractValue))throw Error('Allocated contract value exceeds or lacks official contract: '+x.slot);
 for(const [k,u] of [['start',x.start],['end',x.end],['delivery',x.delivery],['final',x.final],['poDate',x.poDate]])if(o[k]&&String(o[k]).slice(0,10)!==u)throw Error('Project date differs from official order '+k+': '+x.slot);
 const parsed=B.parse(block(book,x.slot,B),{start:x.start,end:x.end,costCenters:x.centerMode==='subdivided',reference:o.po});
 if(parsed.errors.length)throw Error(x.slot+': '+parsed.errors.join('; '));if(norm(parsed.sourceRef)!==norm(o.po))throw Error(x.slot+': Budget Summary reference differs from canonical PO.');
 if(!parsed.costs.length||!parsed.revenue.length)throw Error(x.slot+': enter actual detailed estimated cost inputs and expected invoices.');
 const id=uuid(),base={...C.defaults({}),id,ref:'EST-'+id.replace(/-/g,'').slice(0,10).toUpperCase(),companyId:scope.company,departmentId:scope.department,department:o.department,
 customer:o.customer,project:o.project,type:B.TYPE,projectCategory:B.TYPE,independentReference:true,sourceCustomerId:o.customerId,sourceProjectId:o.projectId,sharedReferenceOrderId:o.orderId,sharedOrderId:o.orderId,
 orderStatus:'Purchase order received',po:o.po,poDate:x.poDate,projectStart:x.start,projectEnd:x.end,projectDelivery:x.delivery,projectFinalPayment:x.final,
 projectValueBeforeVat:x.value,projectVatRate:x.vat,advanceEnabled:x.advance,advanceTreatment:x.treatment,advancePct:x.advancePct,advanceRecoveryPct:x.recovery,advanceInvoiceDate:x.advanceDate,advancePaymentDays:x.advanceDays,retentionPct:x.retention,retentionBasis:x.retentionBasis,retentionDays:x.retentionDays,paymentBasis:x.paymentBasis,paymentDays:x.paymentDays,costCenterMode:x.centerMode,constructionBudgetVersion:1,data:{plan:{},actual:{}},rates:{plan:{},actual:{}}};
 const values=C.contract(base);base.projectVatAmount=values.tax/100;base.projectValueAfterVat=values.total/100;
 const applied=B.applyBudget(base,parsed,{replace:false,fileName:'Department project workbook',importId:id,commercial:C}),doc=applied.document,cost=parsed.costs.reduce((n,r)=>n+B.amount(r),0),revenue=doc.data.plan.billing.reduce((n,r)=>n+Math.round(Number(r.gross)*100),0);
 drafts.push({slot:x.slot,document:doc,summary:{project:o.project,po:o.po,orderId:o.orderId,costCents:cost,expectedInvoiceCents:revenue,purchaseCents:parsed.purchases.reduce((n,r)=>n+Math.round(r.qty*r.rate*100),0),costCount:parsed.costs.length,warnings:applied.warnings}});
 }
 return drafts;
}
function build(ExcelJS,scope,count=3){
 const B=root.ProjectBudgetConstruction;if(!B||count<1||count>10)throw Error('Choose 1–10 project slots.');
 const b=new ExcelJS.Workbook(),s=b.addWorksheet('Scope'),idx=b.addWorksheet('Project Index');s.addRows([['Field','Value'],['Company ID',String(scope.company)],['Department ID',String(scope.department)],['Fiscal year',String(scope.year)],['Instructions','One slot per existing Construction/Fabrication PO. Fill exact official PO/project identifiers and explicit commercial terms. Use Rawabi detailed sheets for each slot; no summary costs.']]);s.columns=[{width:25},{width:100}];idx.addRow(H);idx.columns.forEach(c=>c.width=24);idx.views=[{state:'frozen',ySplit:1}];
 for(let n=1;n<=count;n++){const slot='P'+String(n).padStart(2,'0');idx.addRow([slot]);const original=B.build(ExcelJS,'',true);for(const sh of original.worksheets){const dst=b.addWorksheet(slot+' '+sh.name);sh.eachRow((row,i)=>{dst.getRow(i).values=row.values;});for(let i=1;i<=sh.columnCount;i++)dst.getColumn(i).width=sh.getColumn(i).width||18;dst.views=sh.views;}}
 return b;
}
async function downloadWorkbook(book,name){const bytes=await book.xlsx.writeBuffer(),url=URL.createObjectURL(new Blob([bytes],{type:'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'})),a=document.createElement('a');a.href=url;a.download=name;a.click();setTimeout(()=>URL.revokeObjectURL(url),1000);}
const escape=x=>String(x??'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
function mount(host,{rpc,company,year,workspace,onSaved}){
 const departments=(workspace.departments||[]).filter(d=>d.canEdit||workspace.canFinance);if(!departments.length)return;
 host.innerHTML='<details><summary>Optional: detailed project workbook</summary><p>Construction &amp; Fabrication only, 1–10 projects per workbook. Enter exact existing confirmed POs, contract terms and original Rawabi detailed rows. Creates separately reviewable drafts only. Existing budgets are never edited. Annual goals and G&amp;A use the other optional workbook.</p><div class="grid"><label class="field">Department<select data-mp-dept>'+departments.map(d=>'<option value="'+escape(d.id)+'">'+escape(d.name)+'</option>').join('')+'</select></label><label class="field">Project slots<input data-mp-count type="number" min="1" max="10" value="3"></label></div><div class="actions"><button type="button" data-mp-template>Download detailed project workbook</button><label class="field">Workbook<input type="file" accept=".xlsx" data-mp-file></label><button type="button" data-mp-preview>Validate projects</button><button type="button" data-mp-commit disabled>Create project drafts</button></div><p data-mp-status role="status"></p><div data-mp-result></div></details>';
 const q=k=>host.querySelector('[data-mp-'+k+']'),status=q('status'),commit=q('commit');let proposal=null,busy=false;
 const clear=()=>{proposal=null;commit.disabled=true;q('result').replaceChildren();status.textContent='';};
 q('dept').onchange=clear;q('file').onchange=clear;
 q('template').onclick=async()=>{try{if(typeof root.ensureBudgetExcel==='function')await root.ensureBudgetExcel();if(!root.ExcelJS)throw Error('Excel library unavailable.');const n=Number(q('count').value);if(!Number.isInteger(n)||n<1||n>10)throw Error('Choose 1–10 project slots.');await downloadWorkbook(build(root.ExcelJS,{company,department:q('dept').value,year},n),'Detailed-projects-'+year+'.xlsx');}catch(e){status.textContent=e.message;}};
 q('preview').onclick=async()=>{if(busy)return;clear();busy=true;const department=q('dept').value,f=q('file').files[0];try{
 if(!f||f.size>5000000)throw Error('Select a scoped XLSX workbook up to 5 MB.');if(typeof root.ensureBudgetExcel==='function')await root.ensureBudgetExcel();if(!root.ExcelJS)throw Error('Excel library unavailable.');
 if(typeof root.xlsxArchive==='function')await root.xlsxArchive(f,true);
 const wb=new root.ExcelJS.Workbook();await wb.xlsx.load(await f.arrayBuffer());const scope={company,department,year},selected=index(wb,company,department,year);
 const official=await rpc('project_budget_department_project_headers',{p_company:company,p_department:department,p_orders:selected.map(r=>r.orderId)});
 const result=prepare(wb,scope,official),docs=result.map(x=>x.document),preview=await rpc('project_budget_department_project_batch',{p_company:company,p_department:department,p_docs:docs,p_confirm:null});
 if(!host.isConnected||q('dept').value!==department||q('file').files[0]!==f)return;
 if(!Array.isArray(preview?.drafts)||preview.drafts.length!==docs.length||!preview.drafts.every(r=>r.stage==='draft'))throw Error('Server did not confirm the complete project preview.');
 q('result').innerHTML=result.map(({summary:s,slot})=>'<h4>'+escape(slot+' · '+s.project+' · '+s.po)+'</h4><p>Cost excl. VAT: '+(s.costCents/100).toFixed(2)+' SAR · Purchases: '+(s.purchaseCents/100).toFixed(2)+' SAR · Forecast invoice value: '+(s.expectedInvoiceCents/100).toFixed(2)+' SAR · '+s.costCount+' detailed lines</p>'+s.warnings.map(w=>'<p class="muted">'+escape(w)+'</p>').join('')).join('');
 const ack=document.createElement('label'),check=document.createElement('input');check.type='checkbox';ack.append(check,' I reviewed the individual project estimates, official contract terms and warnings.');q('result').append(ack);
 proposal={department,docs,fingerprint:preview.fingerprint};check.onchange=()=>{commit.disabled=!check.checked;};status.textContent='All projects passed the existing save validation in a rolled-back preview. No budgets saved. Each proposed project is a new version 1 draft.';}catch(e){status.textContent=e.message;}finally{busy=false;}};
 commit.onclick=async()=>{if(!proposal||busy)return;busy=true;commit.disabled=true;const p=proposal;try{const result=await rpc('project_budget_department_project_batch',{p_company:company,p_department:p.department,p_docs:p.docs,p_confirm:p.fingerprint});if(!result.committed||result.drafts?.length!==p.docs.length)throw Error('The server did not confirm every project draft.');
 status.textContent=result.drafts.length+' separate project drafts saved. No approval occurred. Open each in Project Budgeting to review and submit. Drafts: '+result.drafts.map(d=>d.id+' (v'+d.version+')').join(', ');proposal=null;if(onSaved)await onSaved();}catch(e){status.textContent=e.message;commit.disabled=false;}finally{busy=false;}};
}
root.ProjectBudgetMultiProject={index,prepare,build,mount};if(typeof module!=='undefined')module.exports=root.ProjectBudgetMultiProject;
})(typeof window!=='undefined'?window:globalThis);
