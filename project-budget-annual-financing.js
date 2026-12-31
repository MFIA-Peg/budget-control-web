/* Annual financing forecast. Use dated monthly cash, not a percentage of sales.
   Principal draws/repayments are cash movements, interest alone is a cost. */
(function(root){'use strict';
const DEN=1200000000n,MAX=BigInt(Number.MAX_SAFE_INTEGER);
const toCents=(v,name)=>{
 if(v==null||v==='')throw Error(name+' is required.');
 const n=Number(v);if(!Number.isFinite(n)||n<0||!Number.isSafeInteger(Math.round(n*100))||Math.abs(n*100-Math.round(n*100))>.00001)throw Error('Invalid '+name+'.');
 return BigInt(Math.round(n*100));
};
const amount=n=>Number(n)/100;
const max=(a,b)=>a>b?a:b,min=(a,b)=>a<b?a:b;
const round=(a,b)=>(a+b/2n)/b;
const ceil=(a,b)=>(a+b-1n)/b;
const monthLag=(n,name)=>{n=Number(n);if(!Number.isInteger(n)||n<0||n>12)throw Error('Enter '+name+' between 0 and 12 months.');return n;};
function normalize(input){
 if(input.revenue?.length!==12||input.cashCosts?.length!==12)throw Error('Enter 12 monthly revenue and cash cost values.');
 const year=Number(input.year);if(!Number.isInteger(year)||year<2000||year>2199)throw Error('Invalid forecast year.');
 return {year,revenue:input.revenue.map((v,i)=>toCents(v,'revenue for month '+(i+1))),cashCosts:input.cashCosts.map((v,i)=>toCents(v,'cash costs for month '+(i+1))),opening:toCents(input.openingCash,'opening cash'),collection:monthLag(input.collectionLag,'collection lag'),payment:monthLag(input.paymentLag,'payment lag')};
}
function simulate(n,rateInt){
 const r=BigInt(rateInt),periodCount=12+maxLag(n)+3;
 const interest=b=>round(b*r,DEN);
 const receipts=Array(periodCount).fill(0n),payments=Array(periodCount).fill(0n);
 for(let i=0;i<12;i++){receipts[i+n.collection]+=n.revenue[i];payments[i+n.payment]+=n.cashCosts[i];}
 let cumulative=n.opening,minCum=n.opening,recovery=null,deficitSeen=false,cash=n.opening,debt=0n,peak=0n,draws=0n,totalInterest=0n,annualInterest=0n,repayTarget=0n,paidTotal=0n,rows=[];
 for(let i=0;i<periodCount;i++){
  const net=receipts[i]-payments[i];cumulative+=net;minCum=min(minCum,cumulative);if(cumulative<0n)deficitSeen=true;if(deficitSeen&&recovery===null&&cumulative>=0n)recovery=i;
  const available=cash+net;let draw=0n;
  // A draw covers operational cash shortage AND interest on the funded balance.
  if(available<interest(debt)){
   const deficiency=debt*r-available*DEN;
   draw=max(0n,ceil(deficiency,DEN-r));
   while(draw>0n&&available+draw-1n>=interest(debt+draw-1n))draw--;
   while(available+draw<interest(debt+draw))draw++;
  }
  const fundingBasis=debt+draw,fee=interest(fundingBasis);
  cash=available+draw-fee;debt=fundingBasis;peak=max(peak,debt);draws+=draw;totalInterest+=fee;if(i<12)annualInterest+=fee;
  if(recovery===i)repayTarget=debt;
  let scheduled=0n,paid=0n;
  if(recovery!==null&&i>=recovery&&i<recovery+3){
   const installment=round(repayTarget,3n);scheduled=i===recovery+2?repayTarget-2n*installment:installment;
   paid=min(scheduled,min(debt,max(0n,cash)));cash-=paid;debt-=paid;paidTotal+=paid;
  }
  const date=new Date(Date.UTC(n.year,i,1)).toISOString().slice(0,7);
  rows.push({date,receipts:amount(receipts[i]),payments:amount(payments[i]),net:amount(net),cumulativeBeforeFinancing:amount(cumulative),draw:amount(draw),fundingBasis:amount(fundingBasis),interest:amount(fee),scheduledRepayment:amount(scheduled),repayment:amount(paid),repaymentShortfall:amount(scheduled-paid),closingPrincipal:amount(debt),closingCash:amount(cash)});
  if(i>=11+maxLag(n)&&debt===0n&&(recovery===null||i>=recovery+2))break;
  if(peak>MAX||cash>MAX||debt>MAX||totalInterest>MAX)throw Error('Forecast exceeds supported currency range.');
 }
 return {rows,rate:rateInt/1000000,peakGap:amount(max(0n,-minCum)),peakFunding:amount(peak),totalDrawn:amount(draws),annualInterest:amount(annualInterest),totalInterest:amount(totalInterest),recoveryMonth:recovery===null?null:rows[recovery].date,repaymentMonths:3,repayTarget:amount(repayTarget),totalRepaid:amount(paidTotal),outstanding:amount(debt),repaymentShortfall:rows.reduce((s,r)=>s+r.repaymentShortfall,0),fundingShare:n.revenue.reduce((s,v)=>s+v,0n)>0n?Number(peak)*100/Number(n.revenue.reduce((s,v)=>s+v,0n)):null};
}
const maxLag=n=>Math.max(n.collection,n.payment);
function forecast(input){
 const n=normalize(input);
 if(input.targetInterest!==null&&input.targetInterest!==undefined&&input.targetInterest!==''){
  const target=toCents(input.targetInterest,'annual financing cost target');
  if(target===0n)return simulate(n,0);
  if(simulate(n,0).peakGap===0)throw Error('No cash funding gap supports the requested financing expense.');
  let lo=0,hi=1000000000;
  // Find the minimum six-decimal annual percentage matching the annual target.
  while(lo<hi){const mid=Math.floor((lo+hi)/2);let cost;
   try{cost=simulate(n,mid).annualInterest;}catch{cost=Infinity;}
   if(cost>=amount(target))hi=mid;else lo=mid+1;}
  let best=simulate(n,lo);if(lo>0){const prior=simulate(n,lo-1);if(Math.abs(prior.annualInterest-amount(target))<=Math.abs(best.annualInterest-amount(target)))best=prior;}
  if(Math.abs(best.annualInterest-amount(target))>Math.max(1,amount(target)*.00001))throw Error('Annual interest target cannot be matched within the allowed annual rate.');
  return {...best,targetInterest:amount(target)};
 }
 const rate=Number(input.annualRate);if(input.annualRate==null||input.annualRate===''||!Number.isFinite(rate)||rate<0||rate>1000)throw Error('Enter a valid annual financing rate or target financing expense.');
 return simulate(n,Math.round(rate*1000000));
}
function sourceRef(x){const n=normalize(x);const target=x.targetInterest==null||x.targetInterest===''?'':Number(x.targetInterest).toFixed(2);return ['AnnualFinance:v1',amount(n.opening).toFixed(2),n.collection,n.payment,target,3].join('|');}
function parseSourceRef(s){const p=String(s||'').split('|');if(p[0]!=='AnnualFinance:v1'||p.length!==6||p[5]!=='3')return null;const opening=Number(p[1]),collection=Number(p[2]),payment=Number(p[3]),target=p[4]===''?'':Number(p[4]);if(!Number.isFinite(opening)||opening<0||!Number.isInteger(collection)||collection<0||collection>12||!Number.isInteger(payment)||payment<0||payment>12||(target!==''&&(!Number.isFinite(target)||target<0)))return null;return {openingCash:opening,collectionLag:collection,paymentLag:payment,targetInterest:target};}
const api=Object.freeze({forecast,sourceRef,parseSourceRef});root.ProjectBudgetAnnualFinancing=api;if(typeof module!=='undefined')module.exports=api;
})(typeof window==='undefined'?globalThis:window);
