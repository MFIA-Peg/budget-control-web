import {execFileSync} from 'node:child_process';
import {readFileSync} from 'node:fs';

const findings=JSON.parse(readFileSync(process.argv[2],'utf8'));
const publicTypes=new Set(['supabase-publishable','supabase-anon','embedded-xlsx']);

function originalLine(item){
 if(!/^[a-f0-9]{40}$/.test(item.Commit)||!/^[a-zA-Z0-9_./ -]{1,220}$/.test(item.File)
    ||item.File.startsWith('/')||item.File.split('/').includes('..')
    ||item.StartLine!==item.EndLine||!Number.isInteger(item.StartLine)||item.StartLine<1)return null;
 try{
  const file=execFileSync('git',['--no-replace-objects','show',item.Commit+':'+item.File],{
   maxBuffer:4*1024*1024,stdio:['ignore','pipe','ignore'],encoding:'utf8',
  });
  const line=file.split('\n')[item.StartLine-1];
  return line===undefined?null:Buffer.from(line);
 }catch{return null}
}

function typeOf(value,source){
 if(/^sb_publishable_[a-zA-Z0-9_-]+$/.test(value))return 'supabase-publishable';
 if(/^sb_secret_[a-zA-Z0-9_-]+$/.test(value))return 'supabase-elevated';
 if(/^eyJ[a-zA-Z0-9_-]+\.[a-zA-Z0-9_-]+\.[a-zA-Z0-9_-]+$/.test(value)){
  try{
   const claims=JSON.parse(Buffer.from(value.split('.')[1],'base64url').toString('utf8'));
   if(claims.iss==='supabase'&&claims.role==='anon')return 'supabase-anon';
   if(claims.iss==='supabase'&&claims.role==='service_role')return 'supabase-elevated';
  }catch{return 'needs-review'}
 }
 if(/^UEsDB[A-Za-z0-9+/=]+$/.test(value)&&/\bEXCEL_TEMPLATE\b/.test(source)){
  const zip=Buffer.from(value,'base64');
  if(zip.includes(Buffer.from('[Content_Types].xml'))&&zip.includes(Buffer.from('xl/workbook.xml')))return 'embedded-xlsx';
 }
 return 'needs-review';
}

function classify(item){
 const source=originalLine(item);
 if(!source||item.Secret!=='...'||typeof item.Match!=='string'||item.Match.split('...').length!==2
    ||!Number.isInteger(item.StartColumn)||!Number.isInteger(item.EndColumn))return 'needs-review';
 const [prefix,suffix]=item.Match.split('...');
 const possible=new Set();
 for(const start of [item.StartColumn-1,item.StartColumn]){
  for(const end of [item.EndColumn-1,item.EndColumn,item.EndColumn+1]){
   if(start<0||end<=start||end>source.length)continue;
   const match=source.subarray(start,end).toString('utf8');
   if(!match.startsWith(prefix)||!match.endsWith(suffix)||match.length<=prefix.length+suffix.length)continue;
   const value=match.slice(prefix.length,match.length-suffix.length);
   if(value.startsWith(' ')||value.endsWith(' ')||/["'\x60;]$/.test(value))continue;
   possible.add(typeOf(value,source.toString('utf8')));
  }
 }
 if(possible.has('supabase-elevated'))return 'supabase-elevated';
 if(possible.size===1)return [...possible][0];
 return 'needs-review';
}

const summary=new Map();
let unresolved=0;
const locations=new Set();
for(const item of findings){
 const type=classify(item);
 summary.set(type,(summary.get(type)??0)+1);
 if(publicTypes.has(type))continue;
 unresolved++;
 const file=/^[a-zA-Z0-9_./ -]{1,160}$/.test(item.File)&&item.File.split('/').every(part=>part.length<65)
  ?item.File:'[path omitted]';
 const revision=/^[a-f0-9]{40}$/.test(item.Commit)?item.Commit.slice(0,12):'[commit omitted]';
 const line=Number.isInteger(item.StartLine)?item.StartLine:0;
 locations.add(type+' '+revision+' '+file+':'+line);
}
console.log('Redacted Gitleaks findings: '+findings.length);
for(const [type,count] of summary)console.log(type+': '+count);
for(const entry of [...locations].slice(0,40))console.log(entry);
if(unresolved)process.exitCode=13;
