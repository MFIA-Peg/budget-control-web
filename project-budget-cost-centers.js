/* Scoped shared analytical cost centers, retaining Budget-only legacy classifications. */
(function(root){
'use strict';
const legacyCenters=Object.freeze([
 Object.freeze({code:'maintenance',label:'Maintenance',group:'Maintenance'}),
 Object.freeze({code:'workshop',label:'Workshop & Fabrication',group:'Workshop & Fabrication'}),
 Object.freeze({code:'department_admin',label:'Department Administration',group:'Department Administration'}),
 Object.freeze({code:'installation',label:'Operations & Projects / Installation & Execution',group:'Operations & Projects'}),
 Object.freeze({code:'operations',label:'Operations & Projects / Operations & Rental',group:'Operations & Projects'})
]);
const key='costCenter',heading='Budget Cost Center',unassigned='unassigned',all='all';
const canon=v=>String(v??'').trim().toLowerCase().replace(/\s+/g,' ');
let centers=legacyCenters,shared=false;
function configure(list,doc){
 const scoped=(list||[]).filter(x=>x.id&&x.name).map(x=>Object.freeze({code:'shared:'+String(x.id).toLowerCase(),label:String(x.name),group:String(x.name)}));
 shared=scoped.length>0;
 if(!shared){centers=legacyCenters;return;}
 const used=new Set([...Object.values(doc?.data?.plan||{}),...Object.values(doc?.data?.actual||{}),doc?.constructionPurchases||[]].flat().filter(Boolean).map(x=>x.costCenter));
 centers=Object.freeze([...scoped,...legacyCenters.filter(x=>used.has(x.code))]);
}
const labels=()=>centers.map(c=>c.label), options=()=>centers.map(c=>({value:c.code,label:c.label}));
function parse(v,{required=false}={}){
 const value=canon(v);
 if(!value){if(required)throw Error('Select a Budget Cost Center.');return '';}
 const found=centers.find(c=>c.code===value||canon(c.label)===value);
 if(!found)throw Error('Invalid Budget Cost Center. Select a cost center assigned to this department.');
 return found.code;
}
function hasAssigned(o){
 return ['plan','actual'].some(l=>Object.entries(o?.data?.[l]||{}).some(([k,rows])=>k!=='billing'&&Array.isArray(rows)&&rows.some(r=>!!r?.costCenter)))||(o?.constructionPurchases||[]).some(r=>!!r?.costCenter);
}
function enabled(o){return o?.costCenterMode==='subdivided'||(o?.costCenterMode!=='main'&&hasAssigned(o));}
function setMode(o,mode){
 if(!['main','subdivided'].includes(mode))throw Error('Select a Budget Cost Structure.');
 if(mode==='main'&&hasAssigned(o))throw Error('This budget already has classified costs or asset purchases. Keep the subdivision to preserve them.');
 if(mode==='main'){for(const l of ['plan','actual'])for(const [k,rows] of Object.entries(o.data?.[l]||{}))if(k!=='billing')for(const r of rows)if(r.costCenter==='')delete r.costCenter;for(const r of o.constructionPurchases||[])if(r.costCenter==='')delete r.costCenter;}
 o.costCenterMode=mode;
}
function code(row){return parse(row?.[key])||unassigned;}
function label(id){return centers.find(c=>c.code===id)?.label||(id===all?'All cost centers':'Main Department Costs');}
function validate(row){if(Object.hasOwn(row,key)&&(!row[key]||parse(row[key])!==row[key]))throw Error('Select a valid Budget Cost Center.');}
function rowsFor(rows,selected){return selected===all?rows:rows.filter(r=>code(r)===selected);}
function summary(lines){
 const totals=new Map();
 for(const p of lines){const id=code(p.r),k=p.key,l=p.lane;if(!totals.has(id))totals.set(id,new Map());
  const cats=totals.get(id);if(!cats.has(k))cats.set(k,{plan:0,actual:0});cats.get(k)[l]+=p.cents;
 }
 return totals;
}
function writeValidation(ws,col,maxRows){for(let r=2;r<=maxRows+1;r++)ws.getCell(r,col).dataValidation={type:'list',allowBlank:false,formulae:['"'+labels().join(',')+'"'],showErrorMessage:true,errorTitle:'Budget Cost Center',error:'Choose a cost center from the list.'};}
function workbookGuide(info){info.addRow(['Budget cost centers','Select one center for each cost line. Revenue, billing and collections are entered only once for the main budget.']);for(const c of centers)info.addRow([c.group,c.label]);}
root.ProjectBudgetCostCenters=Object.freeze({get centers(){return centers},get shared(){return shared},get labels(){return labels()},get options(){return options()},configure,key,heading,unassigned,all,parse,hasAssigned,enabled,setMode,code,label,validate,rowsFor,summary,writeValidation,workbookGuide});
})(typeof window==='object'?window:globalThis);
