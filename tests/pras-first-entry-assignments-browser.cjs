const assert = require('node:assert/strict');
const {readFileSync} = require('node:fs');
const path = require('node:path');
const {chromium} = require('playwright');
const file = name => path.join(__dirname,'..',name);
(async()=>{
  const pkg=process.env.CHROMIUM_EXECUTABLE ? null : (await import(require.resolve('@sparticuz/chromium'))).default;
  const browser=await chromium.launch({headless:true,executablePath:process.env.CHROMIUM_EXECUTABLE||await pkg.executablePath(),args:pkg?.args||[]});
  try {
    const page=await browser.newPage();
    const dest='http://pras.test/';
    await page.route('**/*',async route=>{
      const url=new URL(route.request().url());
      if (url.origin!==new URL(dest).origin) return route.abort();
      if (url.pathname==='/payments-management.html') return route.fulfill({
        contentType:'text/html',
        body:readFileSync(file('payments-management.html'),'utf8')
          .replace(/<script\b[^>]*>[\s\S]*?<\/script>/gi,'').replace(/<link\b[^>]*>/gi,'')
      });
      return route.fulfill({contentType:'text/html',body:'<title>Fixture central User Management</title>'});
    });
    await page.goto(dest+'payments-management.html');
    const source=readFileSync(file('payments-management.js'),'utf8');
    const section=source.slice(source.indexOf('  const requiredSetupLabels'),source.indexOf('  async function loadWorkspace'));
    assert.ok(section.includes('function showFirstEntry'));
    await page.addScriptTag({content:`(()=>{ const $=s=>document.querySelector(s); ${section}
      window.setupFixture = (company) => {
        $('#payments-workspace').hidden=false;
        return { pending:showFirstEntry(company ? [company] : []), ready:company ? isSetupReady(company) : false };
      };
    })();`});
    const noBudget={id:'peg',name:'Power Energy',departments:true,banks:true,budgets:false,roles:true,policy:true};
    assert.deepEqual(await page.evaluate(c=>setupFixture(c),{...noBudget,assigned:false}),{pending:true,ready:false});
    const link=page.getByRole('button',{name:'Open System Administration → Users'});
    assert.equal(await link.isVisible(),true);
    assert.match(await page.locator('#first-entry-stage').textContent(),/company, department, PRAS, role and permissions/);
    assert.doesNotMatch(await page.locator('#first-entry-checklist').textContent(),/budget/i);
    assert.deepEqual(await page.evaluate(c=>setupFixture(c),{...noBudget,assigned:true}),{pending:false,ready:true});
    assert.equal(await page.locator('#pras-first-entry').isVisible(),false);
    assert.deepEqual(await page.evaluate(c=>setupFixture(c),{...noBudget,policy:false,assigned:false}),{pending:true,ready:false});
    assert.match(await page.locator('#first-entry-checklist').textContent(),/Approval policy/);
    assert.equal(await link.isVisible(),true);
    await link.click();
    await page.waitForURL('**/?view=shared-data&register=users');
    assert.equal(await page.evaluate(()=>sessionStorage.getItem('pras-first-entry-company')),'peg');
    console.log('PASS Chromium onboarding: no budget required, roles assigned manually, real Users destination preserved');
  } finally {await browser.close();}
})().catch(e=>{console.error(e);process.exitCode=1;});
