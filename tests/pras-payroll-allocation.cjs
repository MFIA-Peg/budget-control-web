const assert = require('node:assert/strict');
const path = require('node:path');
const {validate} = require('../pras-payroll-allocation.js');
const departments = ['11','22','33'];
const alloc = (department_id,amount_sar)=>({department_id,amount_sar});
assert.deepEqual(validate('0.30',[alloc('11','0.10'),alloc('22','0.20')],departments),{
  allocations:[alloc('11','0.10'),alloc('22','0.20')],sum:'0.30'
});
assert.deepEqual(validate('١٠٫١٠',[{...alloc('11','۱۰٫۱'),project_id:'not-output',employee:'not-output'}],departments),{
  allocations:[alloc('11','10.10')],sum:'10.10'
});
assert.equal(validate('1',[alloc('11','0.5'),alloc('11','0.5')],departments).error,'duplicate');
assert.equal(validate('1',[alloc('99','1.00')],departments).error,'scope');
assert.equal(validate('1',[alloc(11,'1.00')],departments).error,'scope');
assert.equal(validate('1',[alloc('11','0.001')],departments).error,'invalid');
assert.equal(validate('1',[alloc('11','0')],departments).error,'invalid');
assert.equal(validate('1',[alloc('11','-1.00')],departments).error,'invalid');
assert.equal(validate('1',[alloc('11','1e0')],departments).error,'invalid');
assert.equal(validate('1',[alloc('11','1,00')],departments).error,'invalid');
assert.equal(validate('1',[],departments).error,'missing');
assert.equal(validate('0',[alloc('11','1')],departments).error,'total');
assert.equal(validate('1000000000000',[alloc('11','1')],departments).error,'total');
assert.equal(validate('999999999999.99',[alloc('11','999999999999.98'),alloc('22','0.01')],departments).sum,'999999999999.99');
assert.equal(validate('1',[alloc('11','0.99')],departments).error,'mismatch');
console.log('PASS exact-cent payroll distributions, validation and aggregate-only serialization');

if (process.env.TEST_BROWSER === '1') (async()=>{
  const {chromium}=require('playwright');
  const pkg=process.env.CHROMIUM_EXECUTABLE ? null : (await import(require.resolve('@sparticuz/chromium'))).default;
  const browser=await chromium.launch({headless:true,executablePath:process.env.CHROMIUM_EXECUTABLE || await pkg.executablePath(),args:pkg?.args||[]});
  try {
    const page=await browser.newPage();
    await page.setContent('<label>Total <input id="total" value="5.01"></label><div id="alloc"></div>');
    await page.addScriptTag({path:path.join(__dirname,'../pras-payroll-allocation.js')});
    await page.evaluate(()=>{
      window.editor=window.PrasPayrollAllocation.create({container:document.querySelector('#alloc'),getTotal:()=>document.querySelector('#total').value});
      window.editor.setDepartments([{department_id:'11',name:'Finance'},{department_id:'22',name:'Fabrication'}]);
    });
    assert.equal(await page.getByRole('group',{name:'Payroll by department'}).isVisible(),false);
    assert.deepEqual(await page.evaluate(()=>window.editor.read()),{allocations:[]});
    await page.evaluate(()=>window.editor.setPayroll(true));
    const add=page.getByRole('button',{name:'Add department'});
    await add.click();
    await add.click();
    const selectors=page.getByLabel('Cost-bearing department');
    await selectors.nth(0).selectOption('11');
    assert.equal(await selectors.nth(1).locator('[value="11"]').isDisabled(),true);
    await selectors.nth(1).selectOption('22');
    const amounts=page.getByLabel('Payroll amount (SAR)');
    await amounts.nth(0).fill('2.01');
    await amounts.nth(1).fill('2.99');
    assert.equal((await page.evaluate(()=>window.editor.read({showErrors:true}))).error,'mismatch');
    await page.getByText('Allocated amounts must equal the payroll request total.').waitFor();
    await amounts.nth(1).fill('3');
    assert.deepEqual(await page.evaluate(()=>window.editor.read()),{allocations:[alloc('11','2.01'),alloc('22','3.00')],sum:'5.01'});
    assert.deepEqual(await page.evaluate(()=>window.editor.serialize()),[alloc('11','2.01'),alloc('22','3.00')]);
    assert.equal(await page.locator('[name=project_id]').count(),0);
    await page.evaluate(()=>window.editor.setDepartments([{department_id:'22',name:'Fabrication'}]));
    assert.equal((await page.evaluate(()=>window.editor.read())).error,'scope');
    await page.evaluate(()=>window.editor.setPayroll(false));
    assert.deepEqual(await page.evaluate(()=>window.editor.read()),{allocations:[]});
    console.log('PASS Chromium standalone payroll editor, opt-in visibility, duplicate and out-of-scope blocking');
  } finally {await browser.close();}
})().catch(e=>{console.error(e);process.exitCode=1;});
