/* Standalone, bounded ERP export parser and import screen. No external libraries. */
(function(global){
'use strict';
const MAX_FILE=128*1024*1024, MAX_SHEET=1536*1024*1024, MAX_SST=192*1024*1024, MAX_ROWS=500000, MAX_TAG=4*1024*1024;
const fail=(m)=>{throw Error(m)};
const norm=(v)=>String(v??'').trim().replace(/\s+/g,' ').toLowerCase();
const clean=(v)=>['','none','null','n/a'].includes(norm(v))?'':String(v).trim();
const xml=(s)=>String(s??'').replace(/&(#x[0-9a-f]+|#\d+|amp|lt|gt|quot|apos);/gi,(m,k)=>{let v=k.toLowerCase();if(v[0]==='#'){let n=v[1]==='x'?parseInt(v.slice(2),16):parseInt(v.slice(1),10);return n<=0x10ffff&&n>0?String.fromCodePoint(n):fail('Invalid XML character');}return {amp:'&',lt:'<',gt:'>',quot:'"',apos:"'"}[v]||m;});
const attr=(tag,k)=>{const m=tag.match(new RegExp('(?:^|\\s)'+k.replace(/[.*+?^$\{\}()|[\]\\]/g,'\\$&')+'\\s*=\\s*(["\'])(.*?)\\1','s'));return m?xml(m[2]):'';};
const exactDate=(v)=>{
 if(v instanceof Date){return v.toISOString().slice(0,10)}
 let s=String(v??'').trim(),m=s.match(/^(\d{4})-(\d\d)-(\d\d)$/),d;
 if(m)d=s;else{m=s.match(/^(\d\d)-(\d\d)-(\d{4})$/);if(m)d=m[3]+'-'+m[2]+'-'+m[1];}
 if(!d)fail('Expected DD-MM-YYYY or YYYY-MM-DD date');
 const t=new Date(d+'T00:00:00Z');if(!Number.isFinite(t.valueOf())||t.toISOString().slice(0,10)!==d)fail('Invalid calendar date');
 return d;
};
const monthEnd=(y,m)=>new Date(Date.UTC(y,m,0)).toISOString().slice(0,10);
const iso=(y,m)=>String(y).padStart(4,'0')+'-'+String(m).padStart(2,'0')+'-01';
function dateCell(v,type,date1904){
 let s=String(v??'').trim();
 if(type==='n'&&/^\d+(?:\.0+)?$/.test(s)){let n=Number(s);if(n<1||n>110000)fail('Invalid Excel date serial');let base=date1904?Date.UTC(1904,0,1):Date.UTC(1899,11,30);if(!date1904&&n<60)base+=86400000;if(!date1904&&n===60)fail('Invalid Excel leap-day serial');return new Date(base+n*86400000).toISOString().slice(0,10);}
 return exactDate(s);
}
function decimal(raw){
 let s=String(raw??'').trim();if(!s)s='0';
 let m=s.match(/^([+-]?)(\d+)(?:\.(\d*))?(?:[eE]([+-]?\d+))?$/);if(!m)fail('Invalid main currency amount');
 let exp=Number(m[4]||0);if(!Number.isInteger(exp)||Math.abs(exp)>50)fail('Amount exponent outside permitted range');
 let digits=m[2]+(m[3]||''),point=m[2].length+exp;
 if(point<0){digits='0'.repeat(-point)+digits;point=0;}if(point>digits.length)digits=digits+'0'.repeat(point-digits.length);
 let whole=(digits.slice(0,point)||'0').replace(/^0+(?=\d)/,''),frac=digits.slice(point).replace(/0+$/,'');
 if(whole.length>20||frac.length>8)fail('Main currency amount must fit 20 integer and 8 fractional digits; no rounding allowed');
 let z=(m[1]==='-'&&!(whole==='0'&&!frac)?'-':'')+whole+(frac?'.'+frac:'');
 return z;
}
const scale=x=>{let s=decimal(x),neg=s[0]==='-';if(neg)s=s.slice(1);let [a,b='']=s.split('.');let n=BigInt(a)*100000000n+BigInt(b.padEnd(8,'0')||'0');return neg?-n:n;};
const asDecimal=n=>{let s=(n<0n?-n:n).toString().padStart(9,'0'),frac=s.slice(-8).replace(/0+$/,'');return (n<0n?'-':'')+s.slice(0,-8)+(frac?'.'+frac:'');};
async function zip(file){
 if(!file||!/\.xlsx$/i.test(file.name||'')||file.size<22||file.size>MAX_FILE)fail('Choose a macro-free .xlsx ERP export up to 128 MB');
 const tailStart=Math.max(0,file.size-65557),tail=await file.slice(tailStart).arrayBuffer(),v=new DataView(tail);
 let end=-1;for(let i=v.byteLength-22;i>=0;i--)if(v.getUint32(i,true)===0x06054b50&&i+22+v.getUint16(i+20,true)===v.byteLength){end=i;break}
 if(end<0||v.getUint16(end+4,true)||v.getUint16(end+6,true)||v.getUint16(end+8,true)!==v.getUint16(end+10,true))fail('Unsupported/invalid ZIP directory');
 let cnt=v.getUint16(end+10,true),size=v.getUint32(end+12,true),off=v.getUint32(end+16,true);
 if(!cnt||cnt>2000||size>8*1024*1024||off+size>tailStart+end)fail('Invalid workbook directory');
 const b=await file.slice(off,off+size).arrayBuffer(),d=new DataView(b),a=new Uint8Array(b),map=new Map(),dec=new TextDecoder('utf-8',{fatal:true});let i=0;
 for(let n=0;n<cnt;n++){
  if(i+46>d.byteLength||d.getUint32(i,true)!==0x02014b50)fail('Invalid workbook directory entry');
  const flag=d.getUint16(i+8,true),method=d.getUint16(i+10,true),compressed=d.getUint32(i+20,true),expanded=d.getUint32(i+24,true),nl=d.getUint16(i+28,true),el=d.getUint16(i+30,true),cl=d.getUint16(i+32,true),offset=d.getUint32(i+42,true);
  if(i+46+nl+el+cl>d.byteLength||offset+30>off||flag&1||![0,8].includes(method)||[compressed,expanded,offset].includes(0xffffffff))fail('Unsupported workbook entry');
  const name=dec.decode(a.slice(i+46,i+46+nl));
  if(map.has(name)||name.includes('..')||name.startsWith('/')||name.includes('\\')||/vbaProject/i.test(name))fail('Unsafe or duplicate workbook entry');
  map.set(name,{flag,method,compressed,expanded,offset});i+=46+nl+el+cl;
 }
 async function stream(name,limit){
  let e=map.get(name);if(!e)fail('Workbook missing '+name);if(e.expanded>limit)fail('Expanded '+name+' exceeds safe import limit');
  const head=await file.slice(e.offset,e.offset+30).arrayBuffer(),h=new DataView(head);
  if(h.getUint32(0,true)!==0x04034b50||h.getUint16(8,true)!==e.method||h.getUint16(6,true)&1)fail('Invalid local ZIP entry');
  let st=e.offset+30+h.getUint16(26,true)+h.getUint16(28,true);if(st+e.compressed>off)fail('ZIP payload outside workbook');
  let r=file.slice(st,st+e.compressed).stream();if(e.method===8){if(!global.DecompressionStream)fail('Use current Chrome or Edge');r=r.pipeThrough(new DecompressionStream('deflate-raw'));}
  const reader=r.getReader();let count=0;const decoder=new TextDecoder('utf-8',{fatal:true});
  return (async function*(){try{while(true){let {done,value}=await reader.read();if(done)break;count+=value.byteLength;if(count>e.expanded||count>limit)fail('Unexpected expanded ZIP size');yield decoder.decode(value,{stream:true});}if(count!==e.expanded)fail('Workbook stream is truncated');let rest=decoder.decode();if(rest)yield rest;}finally{await reader.cancel().catch(()=>{});reader.releaseLock();}})();
 }
 async function small(name,limit=2*1024*1024){let s='';for await(let part of await stream(name,limit))s+=part;return s;}
 return {map,stream,small};
}
async function* tags(stream,tag,closing){
 let buf='',opened=false,finished=false;
 const openRe=new RegExp('<'+tag+'(?:\\s|>)'),close='</'+tag+'>';
 for await(let part of stream){
  buf+=part;
  if(/<!DOCTYPE|<!ENTITY/i.test(buf))fail('XML entity declarations are not supported');
  while(true){
   let m=openRe.exec(buf);
   if(!m){if(buf.includes(closing))finished=true;buf=buf.slice(-Math.max(80,closing.length));break;}
   if(finished)fail('Unexpected workbook element after close');
   let st=m.index,gt=buf.indexOf('>',st);if(gt<0){buf=buf.slice(st);break;}
   if(buf[gt-1]==='/'){if(tag==='si')yield buf.slice(st,gt+1);buf=buf.slice(gt+1);continue;}
   let end=buf.indexOf(close,gt+1);if(end<0){buf=buf.slice(st);if(buf.length>MAX_TAG)fail('A workbook element exceeds safe size');break;}
   if(end-st>MAX_TAG)fail('A workbook element exceeds safe size');opened=true;yield buf.slice(st,end+close.length);buf=buf.slice(end+close.length);
  }
 }
 if(buf.includes(closing))finished=true;
 if(!finished)fail('Workbook XML is truncated or malformed');
}
const textParts=s=>[...s.matchAll(/<t(?:\s[^>]*)?>([\s\S]*?)<\/t>/g)].map(m=>xml(m[1])).join('');
async function workbook(file){
 const z=await zip(file),w=await z.small('xl/workbook.xml'),rels=await z.small('xl/_rels/workbook.xml.rels');
 if(/<!DOCTYPE|<!ENTITY/i.test(w+rels))fail('Unsupported workbook XML declarations');
 let sheets=[...w.matchAll(/<sheet\s[^>]*\/?\s*>/g)];
 if(sheets.length!==1)fail('ERP upload must contain exactly one ledger worksheet');
 let relId=attr(sheets[0][0],'r:id'),link=[...rels.matchAll(/<Relationship\s[^>]*\/?\s*>/g)].map(x=>x[0]).find(x=>attr(x,'Id')===relId);
 let target=link&&attr(link,'Target');if(!target||!attr(link,'Type').endsWith('/worksheet')||target.includes('..')||target.includes('\\'))fail('Invalid workbook worksheet');
 let path=target.startsWith('/xl/')?target.slice(1):'xl/'+target.replace(/^\/+/,''),shared=[];
 if(z.map.has('xl/sharedStrings.xml')){
  for await(let t of tags(await z.stream('xl/sharedStrings.xml',MAX_SST),'si','</sst>')){
   if(shared.length>=1500000)fail('Too many shared strings');shared.push(textParts(t));
  }
 }
 const date1904=/<workbookPr\b[^>]*date1904=["'](?:1|true)["']/i.test(w);
 return {z,path,shared,date1904};
}
function cellMap(row,shared,needed){
 let out=new Map(),rx=/<c(?=\s|>)([^>]*?)(?:\/>|>([\s\S]*?)<\/c>)/g;
 for(const m of row.matchAll(rx)){
  let ref=attr(m[1],'r'),col=ref.match(/^([A-Z]+)\d+$/)?.[1];if(!col)fail('Invalid cell reference');
  if(needed&&!needed.has(col))continue;
  if(out.has(col))fail('Duplicate workbook cell');let type=attr(m[1],'t')||'n',body=m[2]||'',vm=body.match(/<v(?:\s[^>]*)?>([\s\S]*?)<\/v>/);
  if(/<f(?:\s|>|\/)/.test(body))fail('Formulas in required ERP columns are not accepted');
  if(type==='e')fail('Excel error in required ERP column');let val=vm?xml(vm[1]):'';
  if(type==='s'){if(!/^\d+$/.test(val)||Number(val)>=shared.length)fail('Invalid shared string index');val=shared[Number(val)];type='s';}
  else if(type==='inlineStr')val=textParts(body);
  out.set(col,{value:val,type});
 }
 return out;
}
const FIELDS={
 source_company:'Company Code',source_company_name:'Company Name',main_account_code:'Main Account',main_account_name:'Main Account Name',account_code:'Account',account_name:'Account Name',account_category:'Account Category Name',
 expense_flag:'is Expense',department_code:'Department Code',department_name:'Department Name',project_code:'Project Code',project_name:'Project Name',doc_code:'Document Code',trans_no:'Trans No',status:'Status',
 trans_date:'Trans Date',fiscal_month:'Month',fiscal_year:'Financial Year',dr_sar:'Main Currency Dr Amount',cr_sar:'Main Currency CR Amount',posted_flag:'is Posted'
};
const headerNames=new Map(Object.entries(FIELDS).map(([k,h])=>[norm(h),k]));
async function* sourceRows(file,w){
 let fields=null,needed=null,last=-1,n=0;
 for await(let row of tags(await w.z.stream(w.path,MAX_SHEET),'row','</worksheet>')){
  let tag=row.slice(0,row.indexOf('>')+1),rn=Number(attr(tag,'r'));
  if(!Number.isSafeInteger(rn)||rn<=last)fail('Row numbers are missing or out of sequence');last=rn;
  if(!fields){
   const cells=cellMap(row,w.shared);fields=new Map();
   for(const [c,x]of cells){let k=headerNames.get(norm(x.value));if(!k)continue;if(fields.has(k))fail('Duplicate required ERP column');fields.set(k,c);}
   for(let k of Object.keys(FIELDS))if(!fields.has(k))fail('Missing ERP column: '+FIELDS[k]);needed=new Set(fields.values());continue;
  }
  let cells=cellMap(row,w.shared,needed);function val(k){return cells.get(fields.get(k))?.value??''}let all=[...fields.keys()].every(k=>String(val(k)).trim()==='');if(all)continue;
  let o={row_no:rn};try{
   for(let k of Object.keys(FIELDS))o[k]=String(val(k)??'').trim();
   for(let k of ['department_code','department_name','project_code','project_name','main_account_code','main_account_name','doc_code','trans_no'])o[k]=clean(o[k]);
   if(!clean(o.source_company)||!clean(o.source_company_name)||!clean(o.account_code)||!clean(o.account_name))fail('Missing company or account identity');
   const status=norm(o.status),postedFlag=norm(o.posted_flag);if(!['posted','unposted'].includes(status)||postedFlag!==(status==='posted'?'checked':'unchecked'))fail('Inconsistent Posted status');o.status=status==='posted'?'Posted':'UnPosted';o.posted_flag=status==='posted'?'Checked':'Unchecked';
   o.fiscal_year=Number(o.fiscal_year);o.fiscal_month=Number(o.fiscal_month);
   if(!Number.isInteger(o.fiscal_year)||o.fiscal_year<1900||o.fiscal_year>2200||!Number.isInteger(o.fiscal_month)||o.fiscal_month<1||o.fiscal_month>12)fail('Invalid fiscal period');
   o.trans_date=dateCell(val('trans_date'),cells.get(fields.get('trans_date'))?.type,w.date1904);
   if(o.trans_date.slice(0,7)!==iso(o.fiscal_year,o.fiscal_month).slice(0,7))fail('Date does not match fiscal year/month');
   if(!String(val('dr_sar')).trim()&&!String(val('cr_sar')).trim())fail('Both main currency amounts are missing');o.dr_sar=decimal(val('dr_sar'));o.cr_sar=decimal(val('cr_sar'));
   if(++n>MAX_ROWS)fail('ERP export exceeds 500,000 rows');yield o;
  }catch(e){fail('ERP row '+rn+': '+e.message)}
 }
 if(!fields)fail('Missing ERP worksheet header');
}
async function sha(file){if(!global.crypto?.subtle)fail('Secure browser context required');const b=await crypto.subtle.digest('SHA-256',await file.arrayBuffer());return Array.from(new Uint8Array(b),x=>x.toString(16).padStart(2,'0')).join('');}
async function parse(file,options={}){
 let from=exactDate(options.from),to=exactDate(options.to);if(from.slice(-2)!=='01'||from>to)fail('Choose export dates starting on day 1 and ending at the export cutoff');
 let periods=new Map(),[y,m]=from.split('-').map(Number);
 while(iso(y,m)<=to){
  let first=iso(y,m),last=monthEnd(y,m),p={year:y,month:m,from:first,to:last<to?last:to,expected_rows:0,expected_posted:0,dr:0n,cr:0n};periods.set(first.slice(0,7),p);
  if(periods.size>24)fail('At most 24 months in one import');if(++m>12){y++;m=1;}
 }
 let w=await workbook(file),company='',name='',rows=0,posted=0;
 for await(let r of sourceRows(file,w)){
  if(!company){company=r.source_company;name=r.source_company_name;}
  else if(company!==r.source_company||norm(name)!==norm(r.source_company_name))fail('Mixed ERP companies: export one company per file');
  let p=periods.get(r.trans_date.slice(0,7));if(!p||r.trans_date<p.from||r.trans_date>p.to)fail('ERP row '+r.row_no+' is outside the confirmed export dates');
  ++p.expected_rows;++rows;if(r.status==='Posted'){++p.expected_posted;++posted;p.dr+=scale(r.dr_sar);p.cr+=scale(r.cr_sar);}
  if(rows%2000===0){options.progress?.({phase:'scan',rows});await new Promise(r=>setTimeout(r,0));}
 }
 if(!company){company=clean(options.source_company);name=clean(options.source_name);if(!company||!name)fail('An empty export requires an explicitly selected approved ERP company identity');}
 let list=Array.from(periods.values(),p=>({year:p.year,month:p.month,from:p.from,to:p.to,expected_rows:p.expected_rows,expected_posted:p.expected_posted,expected_dr:asDecimal(p.dr),expected_cr:asDecimal(p.cr)}));
 return {source_company:company,source_name:name,sha256:await sha(file),as_of:options.as_of?exactDate(options.as_of):new Intl.DateTimeFormat('en-CA',{year:'numeric',month:'2-digit',day:'2-digit',timeZone:'Asia/Riyadh'}).format(new Date()),periods:list,rows,posted,from,to,iterateRows:()=>sourceRows(file,w)};
}
async function upload(parsed,{rpc,company,progress}){
 let start=await rpc('project_budget_erp_begin',{p_company:company,p_source_company:parsed.source_company,p_source_name:parsed.source_name,p_sha256:parsed.sha256,p_as_of:parsed.as_of,p_periods:parsed.periods}),batch=start.batch,idx=0,accepted=0,chunk=[],chunkBytes=0,encoder=new TextEncoder();
 if(!batch)fail('ERP staging did not return batch ID');
 async function flush(){
  if(!chunk.length)return;idx++;let payload={p_batch:batch,p_chunk_no:idx,p_rows:chunk};
  for(let attempt=0;attempt<2;attempt++){try{let r=await rpc('project_budget_erp_chunk',payload);if(!r||r.accepted!==chunk.length)fail('ERP chunk not accepted');break;}catch(e){if(attempt===1)throw e;}}
  accepted+=chunk.length;chunk=[];chunkBytes=0;progress?.({phase:'upload',accepted,total:parsed.rows,batch});
 }
 try{
  for await(let r of parsed.iterateRows()){let bytes=encoder.encode(JSON.stringify(r)).byteLength+60;if(chunk.length&&(chunk.length===1000||chunkBytes+bytes>1400000))await flush();chunk.push(r);chunkBytes+=bytes;}
  await flush();if(accepted!==parsed.rows)fail('Parsed row count changed');
  let preview=await rpc('project_budget_erp_preview',{p_batch:batch});return {batch,preview};
 }catch(e){e.batch=batch;throw e;}
}
function mount(host,{rpc,company}){
 if(!host||!rpc||!company)fail('ERP screen requires a company and authenticated RPC');
 host.replaceChildren();function el(tag,text){let x=document.createElement(tag);if(text!==undefined)x.textContent=text;return x;}
 const title=el('h3','ERP Actual Costs');host.append(title);
 host.append(el('p','Upload the original monthly or multi-month .xlsx export. Select the exact source date range (from day 1). Only Posted entries and approved cost mappings are counted. No manual changes to Excel.'));
 const form=el('div'),from=el('input'),to=el('input'),f=el('input'),check=el('input'),scan=el('button','Validate & stage'),activate=el('button','Activate reconciled import'),cancel=el('button','Cancel pending import'),status=el('div'),detail=el('div');from.type=to.type='date';f.type='file';f.accept='.xlsx';check.type='checkbox';activate.disabled=cancel.disabled=true;
 function wrap(label,input){const a=el('label',label+' ');a.append(input);form.append(a);}
 wrap('Export from',from);wrap('Export through',to);wrap('ERP export',f);wrap('I confirm this is the complete company export for the selected range',check);form.append(scan,activate,cancel);host.append(form,status,detail);const financeHost=el('section');host.append(financeHost);
 let batch=null,preview=null,cat=null;const state=(s)=>status.textContent=s;const busy=(on)=>{scan.disabled=on;activate.disabled=on||!preview?.ready;cancel.disabled=on||!batch;};
 function render(p){
  detail.replaceChildren();let table=el('table'),head=el('tr');for(let v of ['Period','Rows / Posted','Mapped cost (SAR)','Direct sales revenue (SAR)','Project recognized revenue (SAR)','Mapping exceptions','Ignored','Reconciled'])head.append(el('th',v));table.append(head);
  for(let v of p.periods||[]){let a=el('tr');for(let q of [v.fiscal_year+'-'+String(v.fiscal_month).padStart(2,'0'),v.received_rows+' / '+v.posted_rows,Number(v.mapped_cost_amount??v.mapped_amount).toLocaleString('en-SA',{minimumFractionDigits:2,maximumFractionDigits:2}),v.sales_revenue_amount==null?'—':Number(v.sales_revenue_amount).toLocaleString('en-SA',{minimumFractionDigits:2,maximumFractionDigits:2}),v.project_revenue_amount==null?'—':Number(v.project_revenue_amount).toLocaleString('en-SA',{minimumFractionDigits:2,maximumFractionDigits:2}),v.exception_rows+' ('+Number(v.exception_amount).toLocaleString('en-SA',{maximumFractionDigits:2})+')',v.ignored_rows,v.reconciled?'Yes':'No'])a.append(el('td',String(q)));table.append(a);}detail.append(table);
  if((p.periods||[]).some(x=>x.exception_rows>0))detail.append(el('p','Mapped totals exclude unresolved exceptions; Finance may review the source identities and re-export this period. Reports must label the incomplete classification.'));
 }

 const money=v=>Number(v).toLocaleString('en-SA',{minimumFractionDigits:2,maximumFractionDigits:2});
 function renderFinance(){
  financeHost.replaceChildren();if(!cat?.finance)return;
  financeHost.append(el('h4','Finance: approved ERP account and dimension mappings'),
   el('p','Upload the private approved mapping JSON once. Review the identities and confirms before saving. Updates invalidate staged imports and require a fresh original export. Controller accounts cannot see or change mappings.'));
  const input=el('input');input.type='file';input.accept='.json,application/json';const inspect=el('button','Review mapping file'),save=el('button','Save approved mappings'),confirmed=el('input'),label=el('label','I have approved all mapping identities and target categories '),mappingPreview=el('div');confirmed.type='checkbox';label.append(confirmed);save.disabled=true;
  financeHost.append(input,inspect,label,save,mappingPreview);
  let entries=null;
  inspect.onclick=async()=>{try{
   entries=null;save.disabled=true;confirmed.checked=false;mappingPreview.replaceChildren();
   const file=input.files?.[0];if(!file||file.size>1000000)fail('Choose an approved mapping JSON under 1 MB');
   const obj=JSON.parse(await file.text()),data=Array.isArray(obj)?obj:obj.mapping;
   if(!Array.isArray(data)||!data.length||data.length>1500)fail('Expected 1–1500 approved mapping entries');
   for(const x of data)if(!['company','department','project','account','main_account'].includes(x?.kind)||typeof x.code!=='string'||typeof x.name!=='string'||!x.target||typeof x.target!=='object'||Array.isArray(x.target))fail('Invalid mapping record; expected kind, code, name and target');
   const keys=new Set();for(const x of data){const k=x.kind+':'+x.code.trim();if(keys.has(k))fail('Duplicate mapping identity '+k);keys.add(k);}
   entries=data;const counts={};for(const x of data)counts[x.kind]=(counts[x.kind]||0)+1;mappingPreview.append(el('p',data.length+' proposed mappings — '+Object.entries(counts).map(([k,v])=>k+': '+v).join(' / ')));
   const tab=el('table'),h=el('tr');for(const v of ['Kind','ERP code','ERP name','Target'])h.append(el('th',v));tab.append(h);
   for(const x of data.slice(0,12)){const tr=el('tr');for(const v of [x.kind,x.code,x.name,JSON.stringify(x.target)])tr.append(el('td',v));tab.append(tr);}mappingPreview.append(tab,el('p','Showing first '+Math.min(12,data.length)+' of '+data.length+' mappings. The full source JSON is the approval document.'));
  }catch(e){mappingPreview.textContent=e.message||String(e);}};
  confirmed.onchange=()=>save.disabled=!entries||!confirmed.checked;
  save.onclick=async()=>{try{save.disabled=true;if(!entries||!confirmed.checked)fail('Approve the reviewed mapping identities');let r=await rpc('project_budget_erp_map_save',{p_company:company,p_mapping:entries});state('Finance saved '+r.saved+' mappings. If a batch is pending, cancel it and re-upload.');await catalog();}catch(e){mappingPreview.textContent=e.message||String(e);save.disabled=false;}};
  financeHost.append(el('h4','Finance: unresolved source identities'));
  const select=el('select'),read=el('button','Show exceptions'),next=el('button','Next page'),panel=el('div'),edit=el('div');next.disabled=true;
  const opt=(value,label)=>{const o=el('option',label);o.value=String(value);return o};
  if(cat.pending)select.append(opt(cat.pending.batch,'Pending import'));
  const batchPeriods=new Map();for(const m of cat.months||[])if(m.active&&m.batch){const dates=batchPeriods.get(m.batch)||[];dates.push(m.year+'-'+String(m.month).padStart(2,'0'));batchPeriods.set(m.batch,dates);}for(const [id,dates]of batchPeriods)select.append(opt(id,'Active: '+dates.join(', ')));
  financeHost.append(select,read,next,panel,edit);
  let last=null;
  async function listIssues(after){
   panel.replaceChildren();edit.replaceChildren();next.disabled=true;
   if(!select.value)fail('Select pending or active import');
   const r=await rpc('project_budget_erp_exception_groups',{p_company:company,p_batch:select.value,p_limit:50,p_after:after||null});last=r.next_after;
   const t=el('table'),hr=el('tr');for(const a of ['Example row','Account','Department','Project','Issue','Affected lines','Net SAR','Mapping'])hr.append(el('th',a));t.append(hr);
   for(const a of r.rows||[]){let tr=el('tr');for(const v of [a.row_no,a.account_code+' '+a.account_name,a.department_code+' '+a.department_name,a.project_code+' '+a.project_name,a.issue,a.line_count,money(a.amount_sar)])tr.append(el('td',String(v)));let b=el('button','Review mapping'),td=el('td');td.append(b);tr.append(td);t.append(tr);b.onclick=()=>editIssue(a);}
   if(!r.rows?.length)panel.append(el('p','No outstanding exceptions on this page.'));else panel.append(t);
   next.disabled=last==null;
  }
  read.onclick=()=>listIssues(0).catch(e=>panel.textContent=e.message||String(e));
  next.onclick=()=>listIssues(last).catch(e=>panel.textContent=e.message||String(e));
  function editIssue(a){
   edit.replaceChildren();const k=el('select');for(let v of ['account','main_account','department','project'])k.append(opt(v,v));
   k.value=/^department/.test(a.issue)?'department':/^project/.test(a.issue)?'project':a.issue==='unsafe_parent_inheritance'?'main_account':'account';
   const identity=el('p'),target=el('div'),okay=el('input'),approve=el('button','Approve this mapping'),remarks=el('input');okay.type='checkbox';remarks.placeholder='Reason if excluding an expense-flagged row';const l=el('label','I have confirmed the source identity and classification ');l.append(okay);
   edit.append(el('h5','Finance mapping review'),k,identity,target,l,approve);
   let maker=null;
   function fields(){
    target.replaceChildren();okay.checked=false;let kind=k.value,code=a[kind+'_code']||'',name=a[kind+'_name']||'';identity.textContent=kind+': '+code+' '+name;if(!code||!name){target.append(el('p','Missing source identity: correct the source ERP export, do not invent a mapping.'));maker=null;return;}
    if(kind==='account'||kind==='main_account'){
     let disp=el('select'),cost=el('select'),role=el('select'),override=el('input');for(const v of ['cost','review','ignore'])disp.append(opt(v,v));for(const v of (global.ProjectBudgetBenchmarks?.items||[]).filter(x=>x.group!=='legacy'))cost.append(opt(v.key,v.label));for(const v of ['finance','zakat','other_expense'])cost.append(opt(v,({'finance':'Legacy financing costs','zakat':'Zakat (separate)','other_expense':'Legacy non-operating costs'})[v]));for(const v of ['direct','overhead','non_operating'])role.append(opt(v,v));role.value=code.startsWith('6')?'overhead':code.startsWith('8')?'non_operating':'direct';override.type='checkbox';let overLabel=el('label','Finance-approved override of conflicting cost flag (leaf only) ');overLabel.append(override);
     target.append(el('label','Disposition '),disp,el('label','Cost category '),cost,el('label','Cost responsibility '),role);
     if(kind==='account')target.append(overLabel,remarks);
     else target.append(el('p','Confirm this parent is homogeneous. Existing leaf exceptions always override this inheritance.'));
     maker=()=>({kind,code,name,target:{disposition:disp.value,cost_key:disp.value==='cost'?cost.value:null,cost_role:disp.value==='cost'?role.value:null,inherit:kind==='main_account',override_expense_flag:kind==='account'&&disp.value==='ignore'&&override.checked,reason:remarks.value||null}});
    }else if(kind==='department'){
     let d=el('select');d.append(opt('company','Company overhead (confirmed)'),opt('company_override','Company overhead — ignore project code (confirmed exception)'));for(const v of cat.departments||[])d.append(opt(v.id,v.name));
     target.append(d);maker=()=>({kind,code,name,target:{scope:d.value.startsWith('company')?'company':'department',department_id:d.value.startsWith('company')?null:Number(d.value),override_project:d.value==='company_override'}});
    }else{
     let p=el('select');p.append(opt('company','Pseudo-project: company overhead'),opt('source_dept','Pseudo-project: source department overhead'),opt('source_scope','Pseudo-project: source company / department scope'));
     for(const d of cat.departments||[])p.append(opt('d:'+d.id,'Pseudo-project: '+d.name+' department'));
     for(const v of cat.projects||[])p.append(opt('p:'+v.id+':'+v.department_id,v.name+' / '+v.department_name));
     target.append(p);maker=()=>{let a=p.value.split(':');return {kind,code,name,target:a[0]==='company'?{scope:'company',department_id:null,project_id:null}:a[0]==='source_dept'?{scope:'department',department_id:null,project_id:null,use_source_department:true}:a[0]==='source_scope'?{scope:'source',department_id:null,project_id:null}:a[0]==='d'?{scope:'department',department_id:Number(a[1]),project_id:null}:{scope:'project',department_id:Number(a[2]),project_id:Number(a[1])}}};
    }
   }
   k.onchange=fields;fields();
   approve.onclick=async()=>{try{if(!okay.checked||!maker)fail('Approve the source mapping identity');let r=await rpc('project_budget_erp_map_save',{p_company:company,p_mapping:[maker()]});state('Mapping saved (version '+r.version+'). Re-upload original period to reclassify.');await catalog();}catch(e){state(e.message||String(e));}};
  }
  if((cat.months||[]).some(m=>m.active&&!m.closed)){
   const closeSelect=el('select'),close=el('button','Close complete month'),confirm=el('input'),cl=el('label','Approve closure ');confirm.type='checkbox';cl.append(confirm);
   for(const m of cat.months)if(m.active&&!m.closed)closeSelect.append(opt(m.year+':'+m.month,m.year+'-'+String(m.month).padStart(2,'0')));
   financeHost.append(el('h4','Finance period closure'),closeSelect,cl,close);close.onclick=async()=>{try{if(!confirm.checked)fail('Confirm period closure');let[y,m]=closeSelect.value.split(':').map(Number);await rpc('project_budget_erp_close_month',{p_company:company,p_year:y,p_month:m});state('Period closed. Corrections require Finance.');await catalog();}catch(e){state(e.message||String(e));}};
  }
 }
 async function catalog(){
  cat=await rpc('project_budget_erp_catalog',{p_company:company});
  if(cat.pending?.mine||cat.finance&&cat.pending){batch=cat.pending.batch;preview=await rpc('project_budget_erp_preview',{p_batch:batch});render(preview);state('Existing pending import. Activate if reconciled or cancel before re-upload.');}
  renderFinance();busy(false);
 }
 scan.onclick=async()=>{
  try{busy(true);if(!check.checked)fail('Confirm complete export coverage');if(!f.files?.[0])fail('Select the ERP file');if(batch)fail('Cancel or activate the existing pending import first');
   let alias=cat?.company_aliases?.length===1?cat.company_aliases[0]:null;
   let p=await parse(f.files[0],{from:from.value,to:to.value,source_company:alias?.code,source_name:alias?.name,progress:x=>state('Reading '+x.rows+' source rows…')});
   let r=await upload(p,{rpc,company,progress:x=>state('Staged '+x.accepted+' / '+x.total+' source rows…')});batch=r.batch;preview=r.preview;render(preview);state(preview.ready?'Reconciled. Activate to replace only these periods.':'Reconciliation incomplete; prior active data remains unchanged.');if(cat?.finance){cat=await rpc('project_budget_erp_catalog',{p_company:company});renderFinance();}
  }catch(e){if(e.batch)batch=e.batch;state(e.message||String(e));}finally{busy(false);}
 };
 activate.onclick=async()=>{try{busy(true);if(!check.checked&&!preview?.ready)fail('Validate import');let r=await rpc('project_budget_erp_activate',{p_batch:batch,p_expected_preview:{token:preview.token}});render(r);batch=null;preview=null;state('Import activated. Prior period snapshots replaced atomically.');await catalog();}catch(e){state(e.message||String(e));}finally{busy(false);}};
 cancel.onclick=async()=>{try{busy(true);await rpc('project_budget_erp_cancel',{p_batch:batch});batch=null;preview=null;detail.replaceChildren();state('Pending import cancelled. Active data unchanged.');await catalog();}catch(e){state(e.message||String(e));}finally{busy(false);}};
 catalog().catch(e=>{state(e.message||String(e));busy(false);});
}
global.ProjectBudgetERP={parse,upload,mount,decimal,scale,asDecimal};
if(typeof module!=='undefined')module.exports=global.ProjectBudgetERP;
})(typeof globalThis==='undefined'?window:globalThis);
