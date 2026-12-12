import {spawn} from 'node:child_process';
import {createServer} from 'node:http';
import {readFile,writeFile,mkdtemp,rm} from 'node:fs/promises';
import {join,resolve,extname,sep} from 'node:path';
import {tmpdir} from 'node:os';
import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
const root=resolve(process.argv[2]??'before');
const iterations=Number(process.argv[3]??7);
if(process.argv.includes('--repair-phase4-baseline')){
  const target=join(root,'supplier-pricing.html');
  const original=await readFile(target,'utf8');
  const inline=[...original.matchAll(/<script\b([^>]*)>([\s\S]*?)<\/script>/gi)].filter(x=>!/src\s*=/.test(x[1]));
  assert.equal(inline.length,1);
  const hash=createHash('sha256').update(inline[0][2].replace(/\r\n?/g,'\n')).digest('base64');
  await writeFile(target,original.replace(/'sha256-[^']+'/, "'sha256-"+hash+"'"));
}
const expectLazy=process.argv.includes('--expect-lazy');
const chrome=process.env.BUDGET_CHROME??'C:/Program Files/Google/Chrome/Application/chrome.exe';
const mime={'.html':'text/html; charset=utf-8','.js':'text/javascript; charset=utf-8','.css':'text/css','.png':'image/png'};
const server=createServer(async(req,res)=>{
  const name=decodeURIComponent(new URL(req.url,'http://local').pathname);
  const file=resolve(root,'.'+name);
  if(!file.startsWith(root+sep)){res.writeHead(404).end();return;}
  try{
    const data=await readFile(file);
    res.writeHead(200,{'content-type':mime[extname(file)]??'application/octet-stream','cache-control':'no-store','content-length':data.length}).end(data);
  }catch{res.writeHead(404).end();}
});
await new Promise((ok,fail)=>{server.once('error',fail);server.listen(0,'127.0.0.1',ok);});
const origin='http://127.0.0.1:'+server.address().port;
const profile=await mkdtemp(join(tmpdir(),'budget-phase5-chrome-'));
let proc,args,ws;
try{
  args=['--headless=new','--disable-gpu','--disable-dev-shm-usage','--disable-background-networking','--disable-extensions','--no-first-run','--no-default-browser-check','--remote-debugging-port=0','--user-data-dir='+profile,'about:blank'];
  proc=spawn(chrome,args,{stdio:['ignore','ignore','pipe'],windowsHide:true});
  const browserAddress=await new Promise((ok,fail)=>{
    let diagnostics='';
    const deadline=setTimeout(()=>fail(new Error('DevTools startup timed out: '+diagnostics.slice(-1600))),35000);
    proc.on('error',error=>{clearTimeout(deadline);fail(error);});
    proc.on('exit',code=>{clearTimeout(deadline);fail(new Error('Chrome exited '+code));});
    proc.stderr.on('data',chunk=>{diagnostics+=chunk.toString();const address=diagnostics.match(/DevTools listening on (ws:\/\/\S+)/);if(address){clearTimeout(deadline);ok(address[1]);}});
  });
  const debug=new URL(browserAddress);debug.protocol='http:';debug.pathname='/json/list';
  const [tab]=await (await fetch(debug)).json();
  ws=new WebSocket(tab.webSocketDebuggerUrl);
  await new Promise((ok,fail)=>{ws.addEventListener('open',ok,{once:true});ws.addEventListener('error',fail,{once:true});});
  let id=0;const pending=new Map(),listeners=new Map();
  ws.addEventListener('message',event=>{
    const message=JSON.parse(event.data);
    if(message.id){const pair=pending.get(message.id);pending.delete(message.id);if(pair)message.error?pair[1](new Error(JSON.stringify(message.error))):pair[0](message.result);}
    else for(const handler of listeners.get(message.method)??[])handler(message.params);
  });
  const send=(method,params={})=>new Promise((ok,fail)=>{
    pending.set(++id,[ok,fail]);ws.send(JSON.stringify({id,method,params}));
  });
  function waitFor(method){
    return new Promise((ok,fail)=>{
      const handlers=listeners.get(method)??new Set();listeners.set(method,handlers);
      const timer=setTimeout(()=>{handlers.delete(handler);fail(new Error(method+' timeout'));},12000);
      function handler(p){clearTimeout(timer);handlers.delete(handler);ok(p);}
      handlers.add(handler);
    });
  }
  const evaluate=async expression=>{
    const result=await send('Runtime.evaluate',{expression,returnByValue:true,awaitPromise:true});
    if(result.exceptionDetails)throw new Error(JSON.stringify(result.exceptionDetails));
    return result.result.value;
  };
  await send('Page.enable');await send('Performance.enable');await send('Network.enable');
  await send('Network.setCacheDisabled',{cacheDisabled:true});
  await send('Network.setBlockedURLs',{urls:['https://*','http://*supabase*']});
  await send('Page.addScriptToEvaluateOnNewDocument',{source:
    "sessionStorage.setItem('budget-v2-session',JSON.stringify({token:'synthetic',expires:Date.now()+3600000}));"+
    "window.phase5Rpc=[];const nativeFetch=window.fetch.bind(window);window.fetch=(input,opts)=>{const url=String(input?.url??input);if(!url.startsWith('https://'))return nativeFetch(input,opts);const key=url.split('/').pop().replace(/^budget_v2_/,'');window.phase5Rpc.push(key);const value=key==='pricing_access'?{can_enter:true,can_read:true,can_add:true,can_edit:true,is_admin:false}:key==='pricing_historical_reports_v2'?{metrics:{rows:1,items:1,suppliers:1,groups:1},items:[],suppliers:[],groups:[]}:key==='pricing_historical_rows_v2'?[{id:1,item_code:'TEST-ITEM',description:'Synthetic material',purchase_date:'2026-01-01'}]:key==='user'?{email:'synthetic@example.test'}:[];return Promise.resolve(new Response(JSON.stringify(value),{headers:{'Content-Type':'application/json'}}));};"
  });
  const routes=['supplier-pricing.html','supplier-pricing-history.html?view=reports','index.html','project-budgeting.html','payments-management.html'];
  const samples=[];
  for(const route of routes){
    for(let run=0;run<=iterations;run++){
      const response=waitFor('Page.loadEventFired');
      await send('Page.navigate',{url:origin+'/'+route});
      await response;
      const measurements=await evaluate("(()=>{const n=performance.getEntriesByType('navigation')[0],rs=performance.getEntriesByType('resource'),scripts=rs.filter(x=>/\\.js(?:\\?|$)/.test(x.name));return {document:location.pathname,load:n.loadEventEnd,dom:n.domContentLoadedEventEnd,serverMs:n.responseStart-n.requestStart,htmlBytes:n.encodedBodySize,scriptBytes:scripts.reduce((t,x)=>t+x.encodedBodySize,0),requests:rs.length,imageBytes:rs.filter(x=>new URL(x.name).pathname.endsWith('.png')).reduce((t,x)=>t+x.encodedBodySize,0),rpcCalls:window.phase5Rpc||[],excelScripts:scripts.filter(x=>x.name.includes('/exceljs-')).length}})()");
      assert.equal(measurements.document,'/'+route.split('?')[0]);
      const {metrics}=await send('Performance.getMetrics');
      if(run)samples.push({route,run,...measurements,heapBytes:metrics.find(x=>x.name==='JSHeapUsedSize').value});
    }
  }
  const regression={};
  if(expectLazy){
    const response=waitFor('Page.loadEventFired');
    await send('Page.navigate',{url:origin+'/supplier-pricing-history.html?view=reports'});
    await response;
    const state=await evaluate(`(async()=>{
      const pause=()=>new Promise(resolve=>setTimeout(resolve,25));
      for(let i=0;i<80&&!phase5Rpc.includes('pricing_historical_reports_v2');i++)await pause();
      if(!phase5Rpc.includes('pricing_historical_reports_v2'))throw new Error('Summary endpoint not reached: '+JSON.stringify(phase5Rpc)+' / '+document.querySelector('#status')?.textContent);
      if(phase5Rpc.includes('pricing_historical_rows_v2')||window.ExcelJS)throw new Error('Eager history detail or Excel library');
      document.querySelector('[data-report=purchases]').click();
      for(let i=0;i<80&&!document.querySelector('#report-host').textContent.includes('TEST-ITEM');i++)await pause();
      if(!document.querySelector('#report-host').textContent.includes('TEST-ITEM'))throw new Error('Purchase detail missing after selecting tab');
      document.querySelector('[data-report=items]').click();document.querySelector('[data-report=purchases]').click();
      if(phase5Rpc.filter(x=>x==='pricing_historical_rows_v2').length!==1)throw new Error('Detail was fetched again');
      const [ExcelA,ExcelB]=await Promise.all([PricingExcelImport.loadLibrary(),PricingExcelImport.loadLibrary()]);
      if(ExcelA!==ExcelB)throw new Error('Excel loader duplicated');
      const source=new ExcelA.Workbook();
      source.addWorksheet('Items').getCell('A1').value='Phase 5 workbook fixture';
      const file=new File([await source.xlsx.writeBuffer()],'phase5.xlsx');
      const imported=await PricingExcelImport.read(file);
      if(imported.getWorksheet('Items').getCell('A1').value!=='Phase 5 workbook fixture')throw new Error('Worker import lost workbook data');
      return {summary:true,lazyDetails:true,detailRequestCount:1,excelLibraryLoads:performance.getEntriesByType('resource').filter(r=>r.name.includes('/exceljs-')).length,workerWorkbookRoundTrip:true};
    })()`);
    assert.equal(state.excelLibraryLoads,1);
    Object.assign(regression,state);
  }
  const lastPage=waitFor('Page.loadEventFired');
  await send('Page.navigate',{url:origin+'/supplier-pricing-history.html?view=reports'});
  await lastPage;
  regression.exportSamples=await evaluate(`(async()=>{
    const Excel=window.ExcelJS??await PricingExcelImport.loadLibrary();
    const emit=workbook=>typeof PricingExcelImport.writeWorkbook==='function'?PricingExcelImport.writeWorkbook(workbook):workbook.xlsx.writeBuffer();
    const samples=[];
    for(let attempt=0;attempt<3;attempt++){
      const workbook=new Excel.Workbook(),sheet=workbook.addWorksheet('Purchases');
      sheet.columns=[{width:20},{width:35},{width:20},{width:16},{width:10},{width:15},{width:12},{width:18}];
      for(let i=0;i<7569;i++)sheet.addRow(['ITM-'+i,'Industrial reference '+i,'Vendor '+(i%265),new Date('2025-04-17'),i,2.55*i,'SAR','Dept '+(i%12)]);
      sheet.getCell('A1').font={bold:true};
      const start=performance.now();let last=start,maxGap=0,ticks=0;
      const timer=setInterval(()=>{const now=performance.now();maxGap=Math.max(maxGap,now-last);last=now;ticks++;},16);
      const bytes=await emit(workbook);
      const elapsed=performance.now()-start;
      maxGap=Math.max(maxGap,performance.now()-last);clearInterval(timer);
      const verify=new Excel.Workbook();await verify.xlsx.load(bytes);
      const result=verify.getWorksheet('Purchases');
      if(result.rowCount!==7569||result.getCell('A7569').value!=='ITM-7568'||!result.getCell('A1').font.bold)throw new Error('Export workbook did not preserve rows or styles');
      samples.push({elapsed,bytes:bytes.byteLength,maxGap,ticks});
    }
    if(typeof PricingExcelImport.writeWorkbook==='function'){
      const order=[];
      const first=new Excel.Workbook(),second=new Excel.Workbook();
      const firstSheet=first.addWorksheet('First'),secondSheet=second.addWorksheet('Second');
      for(let i=0;i<1000;i++){firstSheet.addRow(['one',i]);secondSheet.addRow(['two',i]);}
      const small=new Excel.Workbook();
      small.addWorksheet('Small').addRow(['small']);
      const writeSmall=small.xlsx.writeBuffer.bind(small.xlsx);
      let usedDirect=false;
      small.xlsx.writeBuffer=()=>{usedDirect=true;return writeSmall();};
      await emit(small);
      if(!usedDirect)throw new Error('Small workbook should use the original path');
      await Promise.all([emit(first).then(()=>order.push(1)),emit(second).then(()=>order.push(2))]);
      if(order.join(',')!=='1,2')throw new Error('Export queue did not preserve order');
    }
    return samples;
  })()`);
  console.log('PHASE5_BROWSER='+JSON.stringify({root,host:'Chromium CDP; no-cache; local static server; external APIs stubbed',chrome:(await send('Browser.getVersion')).product,samples,regression}));
}finally{
  ws?.close();
  proc?.kill();
  server.close();
  try{await rm(profile,{recursive:true,force:true,maxRetries:2});}catch{}
}

