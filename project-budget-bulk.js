(function(root){'use strict';
const esc=v=>String(v??'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const headers=['Line ID','Kind','Month','Category Key','Amount SAR','Source Reference','Cost Center Path','Project ID','Order ID'];
const kinds=['goal_revenue','goal_cost','department_overhead','sales_revenue','sales_cost','project_prepare_revenue','project_prepare_cost'];
const plain=(cell)=>{const v=cell.value;if(v==null)return '';if(typeof v==='string'||typeof v==='number')return String(v).trim();throw Error('Use plain text or numeric values, not formulas, dates, or links.');};
function parse(book,company,department,year){
 const control=book.getWorksheet('Scope'),sheet=book.getWorksheet('Department Budget');if(!control||!sheet)throw Error('Download the current department template.');
 if(plain(control.getCell('B2'))!==String(company)||plain(control.getCell('B3'))!==String(department)||plain(control.getCell('B4'))!==String(year))throw Error('Workbook company, department or year is different from the selected scope.');
 if(sheet.rowCount>1441||sheet.columnCount>9)throw Error('Workbook exceeds permitted dimensions.');
 for(let c=1;c<=headers.length;c++)if(plain(sheet.getRow(1).getCell(c))!==headers[c-1])throw Error('Invalid workbook headers.');
 const rows=[];for(let r=2;r<=sheet.rowCount;r++){const row=sheet.getRow(r),v=headers.map((_,i)=>plain(row.getCell(i+1)));if(v.every(x=>!x))continue;
 const [lineId,kind,month,category,amount,sourceRef,centerPath,projectId,orderId]=v;
 if(!/^[A-Za-z0-9_-]{1,80}$/.test(lineId)||!kinds.includes(kind)||!new RegExp('^'+year+'-(0[1-9]|1[0-2])-01$').test(month)||!category||!sourceRef||!/^\d+(\.\d{1,2})?$/.test(amount)||Number(amount)>9999999999999999)throw Error('Invalid line '+r+'. Check kind, month, category and amount.');
 if(kind.startsWith('project_prepare_')?(!/^\d+$/.test(projectId)||!/^\d+$/.test(orderId)):(projectId||orderId))throw Error('Project/order IDs are required only for project preparation at line '+r+'.');
 rows.push({lineId,kind,month,category,amount,sourceRef,centerPath,projectId:projectId||null,orderId:orderId||null});
 }
 if(!rows.length)throw Error('Enter one or more budget rows.');return rows;
}
async function downloadBook(b,name){const bytes=await b.xlsx.writeBuffer(),url=URL.createObjectURL(new Blob([bytes],{type:'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'})),a=document.createElement('a');a.href=url;a.download=name;a.click();setTimeout(()=>URL.revokeObjectURL(url),1000);}
async function template({company,department,year,workspace}){
 const b=new root.ExcelJS.Workbook(),c=b.addWorksheet('Scope'),w=b.addWorksheet('Department Budget'),h=b.addWorksheet('Instructions');
 c.addRows([['Field','Value'],['Company ID',String(company)],['Department ID',String(department)],['Fiscal year',String(year)]]);
 w.addRow(headers);w.views=[{state:'frozen',ySplit:1}];w.columns.forEach((x,i)=>x.width=[18,28,18,25,18,36,32,20,20][i]);w.getRow(1).font={bold:true,color:{argb:'FFFFFFFF'}};w.getRow(1).fill={type:'pattern',pattern:'solid',fgColor:{argb:'FF153B61'}};
 for(let r=2;r<=1441;r++){w.getCell(r,2).dataValidation={type:'list',allowBlank:true,formulae:['"'+kinds.join(',')+'"']};w.getCell(r,3).numFmt='@';w.getCell(r,8).numFmt='@';w.getCell(r,9).numFmt='@';}
 h.addRows([['Instructions'],['Use month YYYY-MM-01 as text. Keep Scope unchanged.'],['Each line must have a unique Line ID and unique reference within kind/month/category/center.'],['Use leaf cost center paths only, e.g. Regional/Workshop. Do not enter a parent total as well.'],['goal_revenue / goal_cost are independent annual goals; do not add to secured work.'],['department_overhead / sales_revenue / sales_cost create separate draft schedules.'],['project_prepare_revenue / project_prepare_cost are preparation only: enter exact existing project and order IDs. No secured project budget is created. Use normal project budget/Rawabi editor to confirm detailed costs and submit.'],['Revenue categories use revenue. Cost categories must be enabled.'],['Allowed category keys'],['Key','Name'],['revenue','Revenue']]);
 for(const a of workspace.categories||[])if(a.enabled!==false)h.addRow([a.key??a.category_key,a.label]);
 h.columns=[{width:100},{width:50}];c.columns=[{width:25},{width:45}];
 await downloadBook(b,'Department-budget-'+department+'-'+year+'.xlsx');
}
function mount(host,{rpc,company,year,workspace,onSaved}){
 const departments=(workspace.departments||[]).filter(d=>d.canEdit||workspace.canFinance);if(!departments.length)return;
 host.innerHTML='<details><summary>Optional: department Excel import</summary><p class="muted">Annual goals, G&amp;A and direct-sales schedules are saved as drafts. Project preparation is reconciled only; create the separate project budget using the normal editor. Leaf cost centers are retained in the import record, not additional totals.</p><label class="field">Department<select data-bulk-dept>'+departments.map(d=>'<option value="'+esc(d.id)+'">'+esc(d.name)+'</option>').join('')+'</select></label><div class="actions"><button data-bulk-template type="button">Download department template</button><label class="field">Workbook<input data-bulk-file type="file" accept=".xlsx"></label><button data-bulk-preview type="button">Validate and preview</button><button data-bulk-save type="button" disabled>Confirm drafts</button><button data-bulk-reconcile type="button" disabled>Download project preparation</button></div><p data-bulk-status role="status"></p><div data-bulk-result></div></details>';
 const q=x=>host.querySelector('[data-bulk-'+x+']'),status=q('status'),save=q('save'),res=q('result');let prepared=null,reconciliation=null,busy=false;
 const clear=()=>{prepared=null;reconciliation=null;q('reconcile').disabled=true;save.disabled=true;res.replaceChildren();status.textContent='';};
 q('dept').onchange=clear;q('file').onchange=clear;
 q('template').onclick=async()=>{try{await template({company,department:q('dept').value,year,workspace});}catch(e){status.textContent=e.message;}};
 q('reconcile').onclick=async()=>{if(!reconciliation?.length)return;try{const b=new root.ExcelJS.Workbook(),info=b.addWorksheet('Instructions');info.addRows([['Project preparation only — not a secured budget'],['Create or revise the separate project budget using the normal editor. These monthly reconciliation rows do not replace detailed Rawabi cost inputs or approvals.']]);info.getColumn(1).width=110;const groups=new Map();for(const r of reconciliation){const key=r.projectId+'/'+r.orderId;if(!groups.has(key))groups.set(key,[]);groups.get(key).push(r);}let i=0;for(const [key,rows] of groups){const sh=b.addWorksheet('Project '+(++i));sh.addRows([['Existing Project / Order',key],headers]);for(const r of rows)sh.addRow([r.lineId,r.kind,r.month,r.category,Number(r.amount),r.sourceRef,r.centerPath,String(r.projectId),String(r.orderId)]);sh.columns.forEach(x=>x.width=25);}await downloadBook(b,'Project-preparation-'+year+'.xlsx');}catch(e){status.textContent=e.message;}};
 function display(r){reconciliation=r.projectPreparations||[];q('reconcile').disabled=!reconciliation.length;const sections=[['Annual goals',r.goalRows],['G&A / direct sales',r.planRows],['Project preparation only',r.projectPreparations]];
 res.innerHTML=sections.map(([name,rows])=>'<h4>'+name+' ('+(rows||[]).length+')</h4><div class="table"><table><thead><tr><th>Month</th><th>Kind</th><th>Category</th><th>Amount SAR</th><th>Project / Order</th></tr></thead><tbody>'+(rows||[]).map(x=>'<tr><td>'+esc(x.month)+'</td><td>'+esc(x.kind)+'</td><td>'+esc(x.category)+'</td><td>'+esc(x.amount)+'</td><td>'+esc([x.projectId,x.orderId].filter(Boolean).join(' / '))+'</td></tr>').join('')+'</tbody></table></div>').join('');}
 q('preview').onclick=async()=>{if(busy)return;clear();busy=true;try{const f=q('file').files[0],department=q('dept').value;if(!f||f.size>2000000)throw Error('Choose an XLSX workbook no larger than 2 MB.');const book=new root.ExcelJS.Workbook();await book.xlsx.load(await f.arrayBuffer());const rows=parse(book,company,department,year);const r=await rpc('project_budget_department_bulk',{p_company:company,p_department:department,p_year:Number(year),p_rows:rows,p_confirm:null});if(!host.isConnected||q('dept').value!==department||q('file').files[0]!==f)return;
 display(r);status.textContent=r.alreadyImported?'Already imported; no duplicates created.':'Validated '+r.sourceCount+' source rows. Review totals before confirming. Project rows are preparation only.';if(!r.alreadyImported){prepared={department,rows,fingerprint:r.fingerprint};save.disabled=false;}
 }catch(e){status.textContent=e.message;}finally{busy=false;}};
 save.onclick=async()=>{if(busy||!prepared)return;busy=true;save.disabled=true;const p=prepared;try{const r=await rpc('project_budget_department_bulk',{p_company:company,p_department:p.department,p_year:Number(year),p_rows:p.rows,p_confirm:p.fingerprint});status.textContent='Draft import saved; project preparation recorded only.';display(r);prepared=null;if(onSaved)await onSaved();}catch(e){status.textContent=e.message;save.disabled=false;}finally{busy=false;}};
}
root.ProjectBudgetBulk={mount,parse,template};
if(typeof module!=='undefined')module.exports={parse,template};
})(typeof window!=='undefined'?window:globalThis);
