(() => {
 'use strict';
 const HTML_TAGS=new Set('article section div h2 h3 h4 p small strong b em span br table caption colgroup col thead tbody tfoot tr th td ul ol li dl dt dd'.split(' '));
 const OMIT='[hidden],[aria-hidden="true"],[data-inactive],[data-print-omit],script,style,iframe,input,select,option,textarea,button,audio,video,svg,object,embed,template';
 const EMPHASIS=['num','price','pivot-best','pivot-item','pivot-quantity','pivot-metric','pivot-value','pivot-supplier','price-heading-line','pivot-review','report-summary','report-status','report-note','report-meta','historical-variance-badge','pricing-po-variance-alert','print-part'];
 const formatTime=new Intl.DateTimeFormat('en-GB',{dateStyle:'medium',timeStyle:'short',timeZone:'Asia/Riyadh'});
 function copy(node){
  if(node.nodeType===3)return document.createTextNode(node.data);
  if(node.nodeType!==1||node.namespaceURI!=='http://www.w3.org/1999/xhtml')return null;
  if(node.matches(OMIT)){
   if(node.matches('button[data-print-text]:not([hidden]):not([aria-hidden="true"])'))return document.createTextNode(node.textContent);
   return null;
  }
  if(node.tagName==='TABLE'&&node.classList.contains('report-pivot')){
   const parts=splitPivot(node);
   if(parts)return parts;
  }
  const original=node.localName;
  const type=HTML_TAGS.has(original)?original:original==='summary'?'h4':original==='details'?'section':null;
  const result=type?document.createElement(type):document.createDocumentFragment();
  if(type){
   for(const css of EMPHASIS)if(node.classList.contains(css))result.classList.add(css);
   for(const attr of ['colspan','rowspan','span'])if(/^[1-9][0-9]{0,2}$/.test(node.getAttribute(attr)||''))result.setAttribute(attr,node.getAttribute(attr));
   if(['row','col','rowgroup','colgroup'].includes(node.getAttribute('scope')))result.setAttribute('scope',node.getAttribute('scope'));
  }
  for(const child of node.childNodes){const item=copy(child);if(item)result.append(item);}
  return result;
 }
 function splitPivot(table){
  const headings=table.tHead?.rows;
  if(!headings||headings.length!==2||!table.tBodies.length)return null;
  const first=[...headings[0].cells],groups=first.filter(cell=>cell.scope==='colgroup');
  if(groups.length<3)return null;
  const startGroup=first.indexOf(groups[0]);
  const leading=first.slice(0,startGroup),trailing=first.slice(startGroup+groups.length);
  const leadingSpan=leading.reduce((n,cell)=>n+cell.colSpan,0);
  const metric=[...headings[1].cells];
  const total=groups.reduce((n,g)=>n+g.colSpan,0);
  const result=document.createDocumentFragment();
  for(let start=0,offset=0;start<groups.length;start+=2){
   const part=groups.slice(start,start+2);
   const span=part.reduce((n,g)=>n+g.colSpan,0);
   const split=document.createElement('table');
   const caption=split.createCaption();caption.textContent='Supplier offers '+(start+1)+'–'+(start+part.length)+' of '+groups.length;
   const header=split.createTHead(),top=header.insertRow(),metrics=header.insertRow();
   top.append(...[...leading,...part,...trailing].map(copy));
   metrics.append(...metric.slice(offset,offset+span).map(copy));
   const body=split.createTBody();
   for(const row of table.tBodies[0].rows){
    const cells=[...row.cells];
    body.insertRow().append(...[...cells.slice(0,leadingSpan),...cells.slice(leadingSpan+offset,leadingSpan+offset+span),...cells.slice(leadingSpan+total)].map(copy));
   }
   if(table.tFoot){
    const foot=split.createTFoot();
    for(const row of table.tFoot.rows){
     const cells=[...row.cells];
     foot.insertRow().append(...[...cells.slice(0,leadingSpan),...cells.slice(leadingSpan+offset,leadingSpan+offset+span),...cells.slice(leadingSpan+total)].map(copy));
    }
   }
   result.append(split);
   offset+=span;
  }
  return result;
 }
 const logoUrl=()=>{try{return new URL('./power-energy-logo.png?v=1',document.baseURI).href;}catch{return './power-energy-logo.png?v=1';}};
 function logo(doc,cls,alt=''){
  const image=doc.createElement('img');image.className=cls;image.src=logoUrl();image.alt=alt;
  image.width=1374;image.height=637;
  if(!alt)image.setAttribute('aria-hidden','true');
  return image;
 }
 const style='@page{size:A4 landscape;margin:12mm;@bottom-right{content:"Page " counter(page) " / " counter(pages);font:9pt Arial;color:#526377}}'+
  'html{background:white}body{margin:0;color:#182b3f;font:9pt/1.35 Arial,sans-serif}.print-header{border-bottom:2px solid #126566;padding:0 0 8pt;margin:0 0 12pt}'+
  '.print-header small{color:#385970;text-transform:uppercase;font-weight:bold;letter-spacing:.09em}h1{font-size:20pt;margin:4pt 0}h2,h3,h4,caption{break-after:avoid;color:#153d5b}h2,h3{margin:12pt 0 5pt;font-size:12pt}h4{margin:8pt 0 4pt;font-size:10pt}p{margin:4pt 0}'+
  'table{width:100%;table-layout:fixed;border-collapse:collapse;margin:0 0 10pt;font-size:8pt}thead{display:table-header-group}tfoot{display:table-footer-group}tr{break-inside:avoid}th,td{border:1px solid #cad7e2;padding:4pt 3pt;text-align:left;vertical-align:top;white-space:normal;overflow-wrap:anywhere}thead th{background:#e8f0f6;color:#163651;print-color-adjust:exact}caption{text-align:left;font-weight:bold;padding:3pt 0}'+
  '.num,.price{text-align:right;font-variant-numeric:tabular-nums}.pivot-item{width:15%}.pivot-quantity{width:7%;text-align:center!important}.pivot-metric,.pivot-value,.pivot-supplier{text-align:center}.price-heading-line{display:block}.pivot-review{width:11%}.pivot-best{font-weight:bold}.report-note{white-space:pre-wrap}.report-summary{display:flex;gap:18pt;margin:7pt 0}.report-summary strong{display:block}.historical-variance-badge,.pricing-po-variance-alert{color:#9c2b1b;font-weight:bold}'+
  '.print-brand-logo{display:block;width:122pt;height:auto;margin:0 0 3pt}'+
  '.print-brand-watermark{position:fixed;top:50%;left:50%;width:62%;height:auto;transform:translate(-50%,-50%);opacity:.07;filter:grayscale(1);z-index:1;pointer-events:none;print-color-adjust:exact;-webkit-print-color-adjust:exact}'+
  '.print-trigger{padding:6pt 12pt;float:right;font:inherit;background:#126566;color:#fff;border:0;border-radius:6px;cursor:pointer}@media print{.print-trigger{display:none}}';
 function render({title,sections,meta=[],now=new Date()}){
  const clean=sections.filter(section=>section?.source&&!section.source.matches('[hidden],[data-inactive]'));
  if(!clean.length)throw Error('Open a report before printing.');
  const doc=document.implementation.createHTMLDocument(title);
  doc.documentElement.lang='en';
  const charset=doc.createElement('meta');charset.setAttribute('charset','utf-8');doc.head.prepend(charset);
  const css=doc.createElement('style');css.textContent=style;doc.head.append(css);
  const header=doc.createElement('header');header.className='print-header';
  const action=doc.createElement('button');action.type='button';action.className='print-trigger';action.id='print-now';action.textContent='Print / Save PDF';header.append(action);
  header.append(logo(doc,'print-brand-logo','Power Energy'));
  const brand=doc.createElement('small');brand.textContent='Power Energy Gulf';header.append(brand);
  const heading=doc.createElement('h1');heading.textContent=title;header.append(heading);
  for(const line of [...meta,'Prepared '+formatTime.format(now)+' (AST)'].filter(Boolean)){
   const p=doc.createElement('p');p.textContent=line;header.append(p);
  }
  doc.body.append(logo(doc,'print-brand-watermark'),header);
  for(const {source,heading,omit} of clean){
   const clone=source.cloneNode(true);
   if(omit)for(const item of clone.querySelectorAll(omit))item.remove();
   const section=doc.createElement('section');
   if(heading){const h=doc.createElement('h2');h.textContent=heading;section.append(h);}
   const contents=copy(clone);if(contents)section.append(contents);
   doc.body.append(section);
  }
  return '<!doctype html>'+doc.documentElement.outerHTML;
 }
 function print(options){
  const html=render(options);
  let popup=null;
  try{popup=window.open('','_blank');}catch{}
  if(popup){
   popup.opener=null;
   popup.document.open();popup.document.write(html);popup.document.close();
   popup.document.getElementById('print-now')?.addEventListener('click',()=>popup.print());
   popup.focus();
   const images=[...popup.document.images];
   Promise.race([Promise.allSettled(images.map(image=>image.decode())),new Promise(resolve=>popup.setTimeout(resolve,1500))])
    .then(()=>{if(!popup.closed)popup.print();});
   return;
  }
  const old=document.getElementById('procurement-print-frame');if(old)old.remove();
  const frame=document.createElement('iframe');
  frame.id='procurement-print-frame';frame.title='Printable procurement report';
  frame.style.cssText='position:fixed;left:-10000px;top:0;width:1123px;height:794px;border:0';
  frame.addEventListener('load',()=>{
   const w=frame.contentWindow;
   w.addEventListener('afterprint',()=>frame.remove(),{once:true});w.focus();w.print();
  },{once:true});frame.srcdoc=html;document.body.append(frame);
 }
 globalThis.ProcurementReportPrint=Object.freeze({render,print});
})();
