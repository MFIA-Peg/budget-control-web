import {existsSync,readFileSync} from 'node:fs';

function loadFindings(path){
 if(!existsSync(path))return [];
 const result=JSON.parse(readFileSync(path,'utf8'));
 if(!Array.isArray(result))throw Error('Invalid Gitleaks report');
 return result;
}

const [all,remaining]=process.argv.slice(2).map(loadFindings);
if(!all||!remaining||remaining.length>all.length)throw Error('Unexpected report counts');
console.log('Unfiltered Gitleaks findings: '+all.length);
console.log('Public Supabase publishable matches: '+(all.length-remaining.length));
console.log('Remaining Gitleaks findings: '+remaining.length);
for(const item of remaining.slice(0,40)){
 const rule=String(item.RuleID??'unknown').replace(/[^a-zA-Z0-9_-]/g,'');
 const file=/^[a-zA-Z0-9_./ -]{1,160}$/.test(item.File)&&item.File.split('/').every(part=>part.length<65)
  ?item.File:'[path omitted]';
 const revision=/^[a-f0-9]{40}$/.test(item.Commit)?item.Commit.slice(0,12):'[commit omitted]';
 const line=Number.isInteger(item.StartLine)?item.StartLine:0;
 console.log(rule+' '+revision+' '+file+':'+line);
}
if(remaining.length)process.exitCode=13;
