(function(root){'use strict';
const months=['Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'];
const capital='capital_asset_additions', finance='custom_quantity_2082f98dc01e17e46774bb69cb298bc3';
const fmt='#,##0;[Red](#,##0);0', navy='FF13365A', pale='FFC0D9F2';
const col=i=>String.fromCharCode(67+i), month=(y,i)=>y+'-'+String(i+1).padStart(2,'0')+'-01';
const token=(v)=>String(v??'').trim();
function lines(workspace,rows=[]){
 const list=(workspace.categories||[]).filter(c=>c.key!=='revenue'&&(c.enabled!==false||rows.some(r=>r.kind==='cost'&&r.category===c.key)));
 const known=new Set(list.map(c=>c.key));
 for(const r of rows)if(r.kind==='cost'&&!known.has(r.category)){known.add(r.category);list.push({key:r.category,label:r.category,enabled:false});}
 const rank=k=>{const n=root.ProjectBudgetBenchmarks?.order(k)??-1;return n<0?999:n};
 list.sort((a,b)=>rank(a.key)-rank(b.key));
 return [{kind:'revenue',key:'revenue',label:'Revenue'},...list.map(c=>({...c,kind:'cost'})),{kind:'capital',key:capital,label:'New Asset Additions (CAPEX)'}];
}
function style(row,bg=navy,color='FFFFFFFF'){row.eachCell({includeEmpty:true},c=>{c.fill={type:'pattern',pattern:'solid',fgColor:{argb:bg}};c.font={bold:true,color:{argb:color}};c.alignment={horizontal:'center',vertical:'middle',wrapText:true};});}
function sheet(b,name,scope,w,rows,approved){
 const sh=b.addWorksheet(name,{views:[{state:'frozen',xSplit:2,ySplit:4}]});
 sh.columns=[{width:39},{width:15},...months.map(()=>({width:16})),{width:18},{width:12,hidden:true},{width:16,hidden:true}];
 sh.mergeCells('A1:O1');sh.getCell('A1').value=(approved?'APPROVED ANNUAL TARGETS':'ANNUAL TARGETS TEMPLATE')+' · '+scope.year;style(sh.getRow(1));
 sh.mergeCells('A2:O2');sh.getCell('A2').value=scope.companyName+' / '+scope.departmentName+' · SAR';
 sh.mergeCells('A3:O3');sh.getCell('A3').value=approved?'Approved monthly amounts only. Blank = not approved / not entered. Totals reflect available values.':'Enter monthly amounts in SAR. Blank = not entered; 0 = confirmed zero. Financing is calculated in the portal.';
 sh.getCell('A3').alignment={wrapText:true};sh.getRow(3).height=28;
 sh.addRow(['Budget item','Benchmark %',...months,'Year total','Kind','Category Key']);style(sh.getRow(4));
 const ix=new Map(rows.map(r=>[r.kind+'|'+r.category+'|'+String(r.month).slice(0,10),r]));
 const all=lines(w,rows),groups={direct:[],overhead:[],legacy:[]};
 const getGroup=l=>root.ProjectBudgetBenchmarks?.group(l.key)||'legacy';
 function group(title){const r=sh.addRow([title,...Array(14).fill('')]);style(r);}
 function item(l){
  const entries=months.map((_,i)=>ix.get(l.kind+'|'+l.key+'|'+month(scope.year,i)));
  const sum=entries.reduce((n,e)=>n+Number(e?.amount||0),0),present=entries.some(e=>e!=null);
  const r=sh.addRow([l.label,null,...entries.map(e=>e==null?null:Number(e.amount)),null,l.kind,l.key]);
  r.eachCell({includeEmpty:true},c=>{c.alignment={horizontal:'center',vertical:'middle',wrapText:true};});
  if(l.kind==='revenue')r.getCell(2).value=1;
  else if(l.key===finance){const rates=[...new Set(entries.filter(e=>e?.financeRate!=null).map(e=>Number(e.financeRate)))];if(approved&&rates.length===1)r.getCell(2).value=rates[0]/100;r.getCell(2).note='Annual financing rate, not a revenue share. Financing uses the actual funded balance.';}
  else if(l.kind==='cost'){
   if(approved){let rev=0,cost=0;entries.forEach((e,i)=>{const base=ix.get('revenue|revenue|'+month(scope.year,i));if(e&&base){rev+=Number(base.amount);cost+=Number(e.amount);}});if(rev>0)r.getCell(2).value=cost/rev;}
   else if(l.benchmark!=null)r.getCell(2).value=Number(l.benchmark)/100;
  }
  r.getCell(2).numFmt=l.key===finance?'0.000000%':'0.00%';
  for(let i=3;i<=15;i++)r.getCell(i).numFmt=fmt;
  const total=r.getCell(15);total.value={formula:'IF(COUNT(C'+r.number+':N'+r.number+')=0,"",SUM(C'+r.number+':N'+r.number+'))',result:present?sum:''};
  if(l.key===finance&&!approved)r.getCell(1).note='Leave financing amounts blank for Excel import. Calculate financing inside Annual Targets.';
  return {row:r.number,entries};
 }
 const rev=item(all[0]);
 function total(title,items,profit=false){
  const r=sh.addRow([title,...Array(14).fill(null)]);style(r,profit?pale:navy,profit?navy:'FFFFFFFF');
  const vals=Array.from({length:12},(_,i)=>{
   const present=items.some(x=>x.entries[i]!=null),cost=items.reduce((n,x)=>n+Number(x.entries[i]?.amount||0),0),base=rev.entries[i];const refs=items.map(x=>col(i)+x.row).join(',');
   const value=profit?(base&&present?Number(base.amount)-cost:null):(present?cost:null);
   const sumF=refs?'SUM('+refs+')':'0',countF=refs?'COUNT('+refs+')':'0';
   const expr=profit?'IF(OR(COUNT('+col(i)+rev.row+')=0,'+countF+'=0),"",'+col(i)+rev.row+'-'+sumF+')':'IF('+countF+'=0,"",'+sumF+')';
   r.getCell(i+3).value={formula:expr,result:value===null?'':value};r.getCell(i+3).numFmt=fmt;
   return value;
  });
  r.getCell(15).value={formula:'IF(COUNT(C'+r.number+':N'+r.number+')=0,"",SUM(C'+r.number+':N'+r.number+'))',result:vals.some(v=>v!==null)?vals.reduce((n,v)=>n+(v||0),0):''};r.getCell(15).numFmt=fmt;
 }
 const costs=all.filter(l=>l.kind==='cost');
 for(const l of costs)groups[getGroup(l)].push(l);
 group('Direct operating costs');const d=groups.direct.map(item);total('Total direct costs',d);total('Gross profit',d,true);
 group('Overhead costs');const o=groups.overhead.map(item);total('Total overhead costs',o);
 let legacy=[];if(groups.legacy.length){group('Other / historical costs');legacy=groups.legacy.map(item);}
 total('Total costs',[...d,...o,...legacy]);total('Accounting profit / (loss)',[...d,...o,...legacy],true);
 group('Capital investments · not a P&L expense');item(all.at(-1));
 sh.getRow(4).height=28;sh.pageSetup={orientation:'landscape',fitToPage:true,fitToWidth:1,fitToHeight:1,printArea:'A1:O'+sh.rowCount};return sh;
}
function build(X,{company,companyName,department,departmentName,year,workspace,rows=[],approved=false}){
 const b=new X.Workbook();const scope={company,companyName,department,departmentName,year};
 const filtered=approved?rows.filter(r=>r.status==='approved'&&String(r.departmentId)===String(department)&&String(r.month).startsWith(String(year)+'-')):[];
 if(approved&&!filtered.length)throw Error('No approved annual targets to download for this department.');
 sheet(b,'Annual Targets',scope,workspace,filtered,approved);
 const c=b.addWorksheet('Scope');c.addRows([['Field','Value'],['Company ID',String(company)],['Department ID',String(department)],['Fiscal year',String(year)],['Workbook mode',approved?'Approved':'Annual Targets Template'],['Company',companyName],['Department',departmentName],['Approved monthly amounts',approved?filtered.length:'']]);c.columns=[{width:30},{width:45}];style(c.getRow(1));
 const h=b.addWorksheet('Instructions');h.addRows([['Annual Targets'],[approved?'This is an approved-only export, not a draft or an import template. Unapproved and missing amounts remain blank.':'Fill the monthly input cells in Annual Targets. Keep the scope and cost-item rows unchanged. Upload the workbook in the department Excel import section to validate and create new drafts. Existing saved amounts are never replaced.'],['Benchmark percentages are reference/derived values; enter actual monthly amounts. The finance line must be calculated inside the portal, not imported as a revenue percentage.'],['New Asset Additions (CAPEX) are not a profit expense; depreciation is a non-cash expense. Totals and profit may be partial when values are blank.']]);h.getColumn(1).width=115;h.eachRow(r=>{r.getCell(1).alignment={wrapText:true};r.height=34;});
 if(approved){const f=b.addWorksheet('Financing');f.addRow(['Month','Funded balance SAR','Annual financing rate','Finance expense SAR']);style(f.getRow(1));for(const r of filtered.filter(r=>r.category===finance)){f.addRow([String(r.month).slice(0,10),r.fundingBasis==null?null:Number(r.fundingBasis),r.financeRate==null?null:Number(r.financeRate)/100,Number(r.amount)]);}f.columns=[{width:16},{width:24},{width:24},{width:24}];f.getColumn(2).numFmt=fmt;f.getColumn(3).numFmt='0.000000%';f.getColumn(4).numFmt=fmt;}
 return b;
}
function parse(book,scope,workspace){
 const c=book.getWorksheet('Scope'),sh=book.getWorksheet('Annual Targets');
 if(!c||!sh||token(c.getCell('B5').value)!=='Annual Targets Template'||token(c.getCell('B2').value)!==String(scope.company)||token(c.getCell('B3').value)!==String(scope.department)||token(c.getCell('B4').value)!==String(scope.year))throw Error('Use the current Annual Targets template for this company, department and year; approved exports cannot be imported.');
 if(sh.rowCount>100||sh.columnCount>17)throw Error('Invalid annual template dimensions.');
 for(let i=0;i<12;i++)if(sh.getCell(4,i+3).value!==months[i])throw Error('Annual month columns have changed.');
 const allow=new Map(lines(workspace).map(l=>[l.kind+'|'+l.key,l])),seen=new Set(),out=[];
 for(let r=5;r<=sh.rowCount;r++){
  const row=sh.getRow(r),kind=token(row.getCell(16).value),key=token(row.getCell(17).value);
  if(!kind&&!key)continue;
  const l=allow.get(kind+'|'+key);if(!l||l.enabled===false||seen.has(kind+'|'+key)||token(row.getCell(1).value)!==l.label)throw Error('Invalid or duplicate cost item at row '+r);seen.add(kind+'|'+key);
  for(let i=0;i<12;i++){const v=row.getCell(i+3).value;if(v==null||v==='')continue;if(key===finance)throw Error('Calculate financing in the portal; leave the finance expense row blank in the import template.');
   if((typeof v!=='number'&&typeof v!=='string')||!/^\d+(\.\d{1,2})?$/.test(token(v))||Number(v)>9999999999999999)throw Error('Invalid amount at '+l.label+' · '+months[i]);
   const id='Annual-'+r+'-'+(i+1);
   out.push({lineId:id,kind:kind==='revenue'?'goal_revenue':kind==='capital'?'goal_capital':'goal_cost',month:month(scope.year,i),category:key,amount:token(v),sourceRef:id,centerPath:'',projectId:null,orderId:null});
  }
 }
 if(!out.length)throw Error('Enter one or more monthly amounts.');return out;
}
async function download(b,name){const bytes=await b.xlsx.writeBuffer(),u=URL.createObjectURL(new Blob([bytes],{type:'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'})),a=document.createElement('a');a.href=u;a.download=name;a.click();setTimeout(()=>URL.revokeObjectURL(u),1000);}
root.ProjectBudgetAnnualExcel={build,parse,download};if(typeof module!=='undefined')module.exports=root.ProjectBudgetAnnualExcel;
})(typeof window!=='undefined'?window:globalThis);
