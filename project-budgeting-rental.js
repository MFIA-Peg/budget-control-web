/* Rental assumptions and cashflow are isolated from the shared invoice ledger. */
(() => {
  'use strict';
  const TYPE='Build & Operate / Monthly Rental';
  const phases=['Setup','Operations'];
  const modes=['Fixed monthly','Production quantity','Fixed + production'];
  const starts=['Operate from start','Set up then operate'];
  const date=(v)=>typeof v==='string'&&/^\d{4}-\d{2}-\d{2}$/.test(v)&&v>='1900-01-01'&&v<='2199-12-31'&&Number.isFinite(Date.parse(v))&&new Date(v).toISOString().slice(0,10)===v;
  const amount=(v,max=1e9)=>v!==''&&v!=null&&Number.isFinite(Number(v))&&Number(v)>=0&&Number(v)<=max;
  const cents=x=>Math.round((Number(x)+Number.EPSILON)*100);
  const norm=x=>String(x??'').trim().toLowerCase().replace(/\s+/g,' ');
  const plus=(d,n)=>{const at=new Date(d+'T00:00:00Z');at.setUTCDate(at.getUTCDate()+n);return at.toISOString().slice(0,10);};
  const month=(d,n)=>{const at=new Date(d.slice(0,7)+'-01T00:00:00Z');at.setUTCMonth(at.getUTCMonth()+n);return at.toISOString().slice(0,10);};
  function periods(p) {
    if(!date(p?.plannedStart)||!date(p?.end)||p.end<p.plannedStart)return [];
    const out=[];
    for(let i=0;i<120;i++){
      const m=month(p.plannedStart,i);if(m>p.end)break;
      const e=plus(month(m,1),-1);
      out.push({month:m.slice(0,7),from:m<p.plannedStart?p.plannedStart:m,to:e>p.end?p.end:e});
    }
    if(out.at(-1)?.to!==p.end)throw Error('A rental forecast may contain up to 120 calendar months.');
    return out;
  }
  function validate(o) {
    const p=o.rentalPlan,a=o.rentalActual;
    if(p==null&&a==null)return;
    if(o.type!==TYPE||!p||!starts.includes(p.startMode)||!modes.includes(p.revenueMode))throw Error('Rental: choose the start path and billing method.');
    if(!date(p.plannedStart)||!date(p.end)||p.end<p.plannedStart||p.end>(o.projectEnd||p.end)||p.plannedStart<(o.projectStart||p.plannedStart))throw Error('Rental: enter commissioning and operating end dates within the project dates.');
    if(p.startMode===starts[1]&&(!date(p.setupStart)||p.setupStart>=p.plannedStart||p.setupStart<(o.projectStart||p.setupStart)))throw Error('Rental: setup must start before planned commissioning and within the project dates.');
    if(!amount(p.days,3650)||!Number.isInteger(Number(p.days)))throw Error('Rental: enter whole collection days from 0 to 3,650.');
    if(p.revenueMode!==modes[1]&&(!amount(p.fixed)||cents(p.fixed)<1))throw Error('Rental: enter a positive monthly fee.');
    if(p.revenueMode!==modes[0]&&(!amount(p.rate)||Number(p.rate)<.00000001))throw Error('Rental: enter a positive tariff per cubic metre.');
    if(!amount(p.forecast||0))throw Error('Rental: enter a valid planned quantity.');
    periods(p);
    if(a==null)return;
    if(a.commissioned&&(!date(a.commissioned)||a.commissioned<(o.projectStart||p.setupStart||p.plannedStart)||a.commissioned>p.end))throw Error('Rental: actual commissioning must be within the project dates and not after the operating end date.');
    const used=new Set();
    for(const [m,v] of Object.entries(a.output||{})){
      if(!periods({...p,plannedStart:a.commissioned||p.plannedStart}).some(q=>q.month===m)||!amount(v)||(!a.commissioned||m<a.commissioned.slice(0,7)))throw Error('Rental: actual accepted production requires commissioning and a valid operating month.');
    }
    if((a.payments||[]).length>300)throw Error('Rental: at most 300 actual payment lines are supported.');
    for(const row of a.payments||[]){
      if(!norm(row.ref)||row.ref.length>120||used.has(norm(row.ref))||!date(row.date)||row.date<(o.projectStart||p.setupStart||p.plannedStart)||!amount(row.amount)||cents(row.amount)<1||!phases.includes(row.phase)||p.startMode===starts[0]&&row.phase==='Setup')throw Error('Rental: each payment needs a unique posting reference, date, phase and positive amount.');
      used.add(norm(row.ref));
    }
  }
  function invoiceRows(o,prefix) {
    validate(o);
    const p=o.rentalPlan, days=Number(p.days);
    const fixed=p.revenueMode===modes[1]?0:Number(p.fixed), variable=p.revenueMode===modes[0]?0:Number(p.rate);
    const lifecycle=globalThis.ProjectBudgetLifecycle?.enabled(o), cap=lifecycle&&variable>0?Number(o.projectLifecycle.contractQuantity):null;
    if(lifecycle&&variable>0&&!(cap>0))throw Error('Enter a positive contracted production quantity.');
    let remaining=cap;
    return periods(p).map(({month,from,to})=>{
      const quantity=variable>0?(remaining===null?Number(p.forecast||0):Math.min(remaining,Number(p.forecast||0))):0;
      if(remaining!==null)remaining-=quantity;
      const gross=cents(fixed+variable*quantity);
      let phaseId;if(lifecycle&&gross>0){const matching=globalThis.ProjectBudgetLifecycle.phaseRows(o).filter(x=>x.kind==='Operating'&&x.start<=from&&x.end>=to);if(matching.length!==1)throw Error('Each rental billing month must belong to one operating phase. Split the phase or enter its invoice manually.');phaseId=matching[0].code;}
      if(!Number.isSafeInteger(gross)||gross>1e11)throw Error('Rental: monthly billed amount is above the supported limit.');
      return {mode:'Detailed',kind:'Invoice',invoice:prefix+'-RENT-'+month,date:to,basis:'After invoice',creditDays:days,terms:days+' days after invoice',gross:gross/100,rentalForecast:true,...(phaseId?{phaseId}:{}),...(lifecycle?{forecastQuantity:quantity}: {})};
    }).filter(r=>r.gross>0);
  }
  function cashSeries({plannedCosts,actualPayments,expected,receipts,from,to}){
    const map=new Map();
    const book=(list,key)=>{
      for(const {date:d,cents:v} of list){
        if(!date(d)||to&&d>to||!Number.isSafeInteger(v)||v<=0)continue;
        const m=d.slice(0,7);
        const r=map.get(m)||{m,plannedCosts:0,actualPayments:0,expected:0,receipts:0};
        r[key]+=v;map.set(m,r);
      }
    };
    book(plannedCosts,'plannedCosts');book(actualPayments,'actualPayments');book(expected,'expected');book(receipts,'receipts');
    let plan=0,actual=0,gap=0,recovery=null,invested=false;
    const all=[...map.values()].sort((a,b)=>a.m.localeCompare(b.m));
    const actualThrough=actualPayments.concat(receipts).map(x=>x.date).filter(d=>date(d)&&(!to||d<=to)).sort().at(-1)?.slice(0,7);
    const rows=all.map(r=>{
      plan+=r.expected-r.plannedCosts;actual+=r.receipts-r.actualPayments;
      if(r.plannedCosts>0)invested=true;
      if(invested&&plan>=0&&!recovery)recovery=r.m;
      if(plan<0)recovery=null;
      gap=Math.max(gap,-plan);
      return {...r,plan,actual:actualThrough&&r.m<=actualThrough?actual:null};
    }).filter(r=>!from||r.m>=from.slice(0,7));
    return {rows,gap:plannedCosts.length?gap:null,recovery};
  }
  globalThis.ProjectBudgetRental=Object.freeze({TYPE,phases,modes,starts,date,amount,cents,periods,validate,invoiceRows,cashSeries});
})();
