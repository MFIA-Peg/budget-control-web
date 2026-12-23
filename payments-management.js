(() => {
  'use strict';

  const api = 'https://intacxurcibujhozrxoq.supabase.co';
  const key = 'sb_publishable_UQW6bMoj2TKdphp7bU9ldw_QzULlU4D';
  const sessionKey = 'budget-v2-session';
  const $ = selector => document.querySelector(selector);
  const status = $('#access-status');
  const signOut = $('#sign-out');
  const workspace = $('#payments-workspace');
  const operations = $('#pras-operations');
  const draftDialog = $('#draft-dialog');
  const draftForm = $('#draft-form');
  const newDraft = $('#new-draft');
  const nativeFiling = window.createPrasNativeFiling({form:draftForm,rpc,fillSelect,feedback});
  const projectBudgetAlerts=window.installPrasProjectBudgetAlerts?.({rpc,panel:$('#pras-manager-payments')});
  const registry = $('#beneficiary-registry');
  const registrySearch = $('#beneficiary-search');
  const beneficiaryDialog = $('#beneficiary-dialog');
  const beneficiaryForm = $('#beneficiary-form');

  let generation = 0;
  let refreshRequest;
  let workspaceRequest = 0;
  let page = 0;
  let data;
  let draft;
  let creatorView = 'drafts';
  let archivedDrafts = false;
  let draftQuery='';
  const createMethod = $('#pras-create-method');
  const cashForm = $('#pras-cash-create-form');
  const registryDialog = $('#payment-beneficiary-register');
  const overview = $('#pras-role-overview');
  const pageParams = new URLSearchParams(location.search);
  const sharedRegistryMode=pageParams.get('view')==='shared-beneficiary-register';
  const frameMode = pageParams.get('embed');
  const adminFrame = window.parent!==window && ['system-administration','shared-assignments'].includes(frameMode);
  const adminUrl = './?view=system-administration&register=pras-settings';

  let overviewRun = 0;
  let cashPrepared = false;
  let savingDraft = false;
  let registryPage = 0;
  let registryCompanies = [];
  let payeeDetails;
  let payeeDetailVersion = 0;
  let registryRequest = 0;
  let pickerRequest = 0;
  let paymentRequest = 0;
  let paymentEligible = false;
  let pickerTimer;
  let registration;
  let savingRegistration = false;
  const sessionGuard = window.createPrasSessionGuard({touch:() => rpc('touch_session'), expire:expireSession});
  const sessionAudit = window.createPrasSessionAudit({rpc,feedback});
  const bankAccounts = window.createPrasBankAccounts({ rpc, feedback });
  const documents = window.createPrasPaymentDocuments({rpc,feedback});
  const paymentBackup = window.createPrasPaymentBackup({rpc, feedback, documents});
  const masterReviewBackup = window.createPrasMasterReviewBackup({root:$('#master-review-backup-mount'), rpc});
  const paymentRequests = window.createPrasPaymentRequests({ rpc, feedback, fillSelect, loadWorkspace, documents });
  const execution = window.createPrasPaymentExecution({ rpc, feedback, documents,
    refreshTreasury: assignment => treasury.open(assignment, 0, 0, '', false) });
  const workflow = window.createPrasCashBatches({rpc,feedback,fillSelect,
    documents,readProof:execution.readProof,loadWorkspace,editCash:openCashDraft,
    registerCashBeneficiary:null});
  const handoff = window.createPrasPaymentHandoff({rpc,feedback,documents,refreshExecution:execution.open,proofButton:execution.proofButton,readProof:execution.readProof});
  const payrollProcessing=window.installPrasNativePayrollProcessing?.({rpc,overview,readProof:execution.readProof});
  const payrollReviewRegion=$('#pras-native-payroll-review-panel');
  const payrollReview=payrollReviewRegion && window.PrasNativePayrollReview?.createManagerPanel({container:payrollReviewRegion,rpc});
  $('#pras-manager-payments')?.addEventListener('pras-queue-scope',event=>{
    if (!payrollReview) return;
    payrollReviewRegion.hidden=event.detail!=='department';
    if (payrollReviewRegion.hidden) payrollReview.reset(); else void payrollReview.open();
  });
  const masterData = window.createPrasMasterData({rpc,feedback,refreshWorkspace:refreshMasterWorkspace,refreshTreasury:()=>loadBankSections()});
  const functionalAccess = window.createPrasFunctionalAccess({rpc,feedback});
  const cashFunding=window.createPrasCashFunding?.({rpc,mode:adminFrame?'setup':'operational'});
  const interbank=window.createPrasInterbank?.({rpc,root:$('#pras-interbank')});
  const bankCollections=window.createPrasBankCollections?.({rpc,root:$('#pras-incoming-bank-collections')});
  window.addEventListener('pras-open-cash-funding-batch',e=>{
    void cashFunding?.open().then(async()=>{
      if(await cashFunding.focusBatch(String(e.detail?.id||''))) location.hash='accounts/cash-funding';
    });
  });
  const centralOpening = window.createPrasCentralOpening?.({rpc});
const balanceAdjustments=window.createPrasBalanceAdjustments?.({rpc,refreshBalances:()=>centralOpening?.open()});
  const finalBank = window.createPrasFinalBank?.({rpc,feedback});
  const receipts = window.createPrasTreasuryReceipts({ rpc, feedback,
    refreshAccounts: assignment => treasury.open(assignment, 0, 0, '', false) });
  const treasuryLimits = window.createPrasTreasuryLimits({ rpc, feedback, fillSelect });
  const statement = window.createPrasTreasuryStatement({ rpc, feedback });
  const overdraft = window.createPrasOverdraft({ rpc, feedback, refreshAccounts: assignment => treasury.open(assignment) });
  const treasury = window.createPrasTreasury({ rpc, feedback, fillSelect, execution, receipts, statement, overdraft, documents, refreshHandoff: assignment => handoff.open(assignment) });
  const nativeOrganization = window.createPrasNativeOrganizationAdmin({rpc,feedback,fillSelect,refreshWorkspace:refreshMasterWorkspace});
  const filingAdmin = window.createPrasNativeFilingAdmin({rpc,feedback,fillSelect});
  const notifications = window.createPrasPaymentNotifications({ rpc, feedback });
  const reports = window.createPrasPaymentReports({ rpc, feedback, execution });
  const transfers = window.createPrasTreasuryTransfers({ rpc, feedback, fillSelect,
    refreshTreasury: assignment => treasury.open(assignment) });
  const approverLimit = window.createPrasApproverLimits({rpc,feedback,fillSelect});
  const fxPolicy = window.createPrasFxPaymentPolicy({rpc,feedback,fillSelect});
  const fiscal = window.createPrasFiscalPeriods({rpc,feedback,fillSelect});
  const holds = window.createPrasBeneficiaryPaymentHolds({rpc,feedback,loadWorkspace});
  const reviewerWork = window.createPrasReviewerWork({rpc});
  const fxRates = window.createPrasFxRates({rpc,feedback});
  const beneficiaryReview = window.createPrasBeneficiaryReview({ rpc, feedback, fillSelect, bankAccounts, paymentRequests, treasury, reports, transfers, holds, reviewerWork, fxRates, handoff });

  function storedSession() {
    try {
      return JSON.parse(sessionStorage.getItem(sessionKey));
    } catch {
      return null;
    }
  }

  function storeTokens(tokens) {
    if (!tokens.access_token || !tokens.refresh_token || !(tokens.expires_in > 0)) {
      throw new Error('Invalid session response. Sign in again from Workspace Home.');
    }
    const session = {
      token: tokens.access_token,
      refresh: tokens.refresh_token,
      expires: Date.now() + tokens.expires_in * 1000
    };
    sessionStorage.setItem(sessionKey, JSON.stringify(session));
    window.dispatchEvent(new Event('workspace-session-change'));
    return session.token;
  }

  async function request(path, payload, token, method = 'POST') {
    const headers = { apikey: key };
    if (token) headers.Authorization = 'Bearer ' + token;
    if (payload !== undefined) headers['Content-Type'] = 'application/json';
    const response = await fetch(api + path, {
      method, cache: 'no-store', keepalive:path.endsWith('/budget_v2_pras_close_session'), headers,
      signal: AbortSignal.timeout(20000),
      body: payload === undefined ? undefined : JSON.stringify(payload)
    });
    const result = await response.json().catch(() => null);
    if (!response.ok) {
      const error = new Error(result?.message || result?.msg || 'Request failed. Try again.');
      error.status = response.status;
      error.detail = result?.details;
      throw error;
    }
    return result;
  }

  async function accessToken() {
    const session = storedSession();
    if (!session?.token) throw new Error('Sign in from Workspace Home to continue.');
    if (session.expires > Date.now() + 30000) return session.token;
    if (!session.refresh) throw new Error('Your session expired. Sign in again from Workspace Home.');
    if (!refreshRequest) {
      refreshRequest = (async () => {
        const tokens = await request('/auth/v1/token?grant_type=refresh_token', { refresh_token: session.refresh });
        if (storedSession()?.token !== session.token) throw new Error('Session changed. Reopen the workspace.');
        return storeTokens(tokens);
      })().finally(() => { refreshRequest = undefined; });
    }
    return refreshRequest;
  }

  async function rpc(name, payload = {}) {
    return request('/rest/v1/rpc/budget_v2_pras_' + name, payload, await accessToken());
  }

  function feedback(selector, message, error = false) {
    const element = $(selector);
    element.textContent = message;
    element.dataset.error = String(error);
  }

  function fillSelect(select, rows, placeholder, current = '') {
    select.replaceChildren(new Option(placeholder, ''), ...rows.map(([value, label]) => new Option(label, value)));
    if (rows.some(([value]) => value === current)) select.value = current;
  }

  function companyOptions() {
    return data.companies.map(company => [company.id, company.code + ' · ' + company.name]);
  }

  function canOpenBankDraft() {
    return data?.nativeOrigins?.some(origin=>origin.can_add) === true;
  }

  function canOpenCashDraft() {
    return data?.nativeOrigins?.some(origin=>origin.can_add) === true;
  }

  overview.addEventListener('pras-overview-scope',async event => {
    const run = ++overviewRun;
    const {scope,company,language} = event.detail;
    const arabic = language==='ar';
    const status = '#pras-role-overview-status';
    const rows = $('#pras-role-overview-list');
    rows.replaceChildren();
    $('#pras-role-overview-heading').textContent = arabic ? 'عرض المرحلة' : 'Stage Overview';
    const operational = /^(project|department|initial|handoff|cash|final|accounting)\//.test(scope);
    if (!operational || !company) {
      feedback(status,arabic ? 'تحتاج هذه الصفحة إلى صلاحية الدور أو اختيار الشركة.' : 'Select a company or use an account assigned to this stage.');
      return;
    }
    feedback(status,arabic ? 'جارٍ تحميل الحركات…' : 'Loading payments…');
    try {
      const payments = await rpc('finance_stage_overview',{p_company:company,p_stage:scope});
      if (run!==overviewRun) return;
      rows.replaceChildren(...payments.map(payment=>{
        const row = document.createElement('li');
        row.textContent = [payment.reference,payment.title,payment.currency+' '+payment.amount,payment.date].filter(Boolean).join(' · ');
        return row;
      }));
      feedback(status,payments.length
        ? arabic ? 'للاطلاع. صاحب الدور المعيّن ينفّذ الإجراء.' : 'View only. The assigned role performs the action.'
        : arabic ? 'لا توجد حركات في هذه المرحلة.' : 'No payments in this stage.');
    } catch (error) {
      if (run===overviewRun) feedback(status,error.message,true);
    }
  });

  function showPaymentMethod(method, editing) {
    createMethod.value = method;
    createMethod.disabled = editing;
    draftForm.hidden = method !== 'bank_transfer';
    $('#close-unselected-payment').hidden = !!method;
    cashForm.hidden = method !== 'cash';
  }

  async function openCashDraft(record) {
    showPaymentMethod('cash',!!record);
    $('#draft-title').textContent = record ? 'Edit Payment Request' : 'New Payment Request';
    if (!draftDialog.open) draftDialog.showModal();
    if (cashPrepared && !record) return;
    cashPrepared = await workflow.prepareCash(record) === true;
  }

  createMethod.onchange = () => {
    if (createMethod.value === 'cash') void openCashDraft();
    else if (createMethod.value==='bank_transfer' && !draft) openDraft();
    else if (createMethod.value==='bank_transfer') showPaymentMethod('bank_transfer',false);
    else showPaymentMethod('',false);
  };

  function openDraft(record) {
    if (record ? record.native!==true || !record.editable : !canOpenBankDraft()) return;
    draft = {id:record?.id ?? crypto.randomUUID(),version:record?.version ?? null};
    draftForm.reset();
    $('#draft-title').textContent = record ? 'Edit Bank Draft' : 'New Bank Draft';
    feedback('#draft-form-feedback', '');
    window.prasCurrencyPicker(draftForm.elements.currency, record?.currency ?? 'SAR');
    draftForm.elements.purpose.value = record?.purpose ?? '';
    draftForm.elements.amount.value = record?.amount ?? '';
    draftForm.elements.due.value = record?.due_date ?? '';
    draftForm.elements.payment_method.value = 'bank_transfer';
    showPaymentMethod('bank_transfer',!!record);
    if (!draftDialog.open) draftDialog.showModal();
    void nativeFiling.open(data.nativeOrigins,record);
    const selected = record?.beneficiary_id
      ? [record.beneficiary_id, record.beneficiary_name || 'Previously selected beneficiary'] : null;
    void refreshBeneficiaryPicker(selected);
    void refreshPaymentOptions(record?.bank_account_id,record?.payment_warning);
  }

  async function refreshPaymentOptions(currentBank = '', previousWarning = '') {
    const id = ++paymentRequest;
    const {company,origin_department:origin,beneficiary,currency,payment_method:method,bank_account:bank}=draftForm.elements;
    const isTransfer = method.value === 'bank_transfer';
    const show = $('#draft-bank-field');
    show.hidden = !isTransfer;
    bank.required = false; // Native bank drafts may be incomplete; this is not submission.
    bank.disabled = true;
    paymentEligible = false;
    fillSelect(bank, [], 'Select an approved account');

    if (nativeFiling.payrollMode()) { show.hidden=true; return; }
    if (!method.value) {
      feedback('#draft-payment-feedback', '');
      return;
    }
    if (!company.value || !origin.value || !beneficiary.value) {
      feedback('#draft-payment-feedback', 'A beneficiary and approved account will be required before submission.');
      return;
    }
    if (isTransfer && !currency.value) {
      feedback('#draft-payment-feedback', 'Choose the payment currency.');
      return;
    }
    feedback('#draft-payment-feedback', 'Checking payment options…');
    try {
      const result=await rpc('native_draft_payment_options',{
        p_company:company.value,p_origin:origin.value,p_action:draft?.version?'edit':'add',
        p_beneficiary_id:beneficiary.value,p_currency:currency.value
      });
      if (id !== paymentRequest || !draftDialog.open) return;
      paymentEligible = result.eligible === true;
      if (!paymentEligible) {
        feedback('#draft-payment-feedback', 'The beneficiary must be approved and its documents current.', true);
        return;
      }
      if (!isTransfer) {
        feedback('#draft-payment-feedback', '');
        return;
      }
      const options = result.accounts.map(account => [account.id, (account.bank_name||'Registered account') + ' · Ending ' + account.last_four + (account.registration_proof_pending?' · Bank proof pending':'')]);
      fillSelect(bank, options, 'Select a registered account', currentBank);
      bank.disabled = !options.length;
      if (!options.length) {
        const currencies = result.account_currencies ?? [];
        const message = currencies.length
          ? 'No approved account in ' + currency.value + '. Approved account currencies: ' + currencies.join(', ') + '. Choose the correct payment currency or use an approved account in ' + currency.value + '.'
          : 'This beneficiary has no approved bank account. Check the accounts in the beneficiary record.';
        feedback('#draft-payment-feedback', message, true);
      } else if (currentBank && !bank.value) {
        feedback('#draft-payment-feedback', previousWarning || 'The previous account is unavailable. Select an approved account.', true);
      } else {
        feedback('#draft-payment-feedback', '');
      }
    } catch (error) {
      if (id === paymentRequest) feedback('#draft-payment-feedback', error.message, true);
    }
  }

  async function completePaymentBeneficiary(record,button) {
    button.disabled=true;
    const card=document.createElement('dialog');
    try{
      const state=await rpc('registration_proof_status',{p_company:record.company_id,p_id:record.id});
      if(!state.required){await loadWorkspace(page);return;}
      const form=document.createElement('form');form.className='pras-form';
      const title=document.createElement('h2');title.textContent='Complete beneficiary registration';form.append(title);
      const text=document.createElement('p');text.textContent=record.beneficiary_name+' · Account ending '+(state.last_four||'—');form.append(text);
      const bankLabel=document.createElement('label');bankLabel.textContent='Bank name as shown on certificate ';
      const bank=document.createElement('input');bank.required=false;bank.maxLength=150;bank.value=state.bank_name||'';bank.readOnly=!!state.bank_name;bankLabel.append(bank);form.append(bankLabel);
      const proofLabel=document.createElement('label');proofLabel.textContent='Bank ownership certificate ';
      const proof=document.createElement('input');proof.type='file';proof.required=true;proof.accept='.pdf,.png,.jpg,.jpeg';proofLabel.append(proof);form.append(proofLabel);
      const info=document.createElement('p');info.className='pras-feedback';info.setAttribute('role','status');form.append(info);
      const save=document.createElement('button');save.type='submit';save.textContent='Save certificate';
      const cancel=document.createElement('button');cancel.type='button';cancel.textContent='Close';cancel.onclick=()=>card.close();
      form.append(save,' ',cancel);card.append(form);document.body.append(card);
      card.addEventListener('close',()=>{card.remove();button.disabled=false;},{once:true});
      form.onsubmit=async event=>{
        event.preventDefault();save.disabled=true;cancel.disabled=true;
        try{const {p_name,p_mime,p_base64}=await documents.encodeFile(proof.files[0]);
          await rpc('attach_registration_proof',{p_company:record.company_id,p_id:record.id,p_version:record.version,p_name,p_mime,p_base64,p_bank_name:bank.value});
          card.close();await loadWorkspace(page);feedback('#draft-feedback','Certificate saved. The approved payment is now available to the bank officer.');
        }catch(e){info.textContent=e.message;save.disabled=false;cancel.disabled=false;}
      };
      card.showModal();
    }catch(e){feedback('#draft-feedback',e.message,true);button.disabled=false;}
  }

  function renderDrafts() {
    const rows = $('#draft-rows');
    rows.replaceChildren();
    const archive = archivedDrafts;
    const showingNative = !archive;
    const records = showingNative ? data.nativeDrafts : data.drafts;
    const archivedDepartmentLabels = showingNative ? new Map() :
      new Map((data.cost_centers??[]).map(item => [item.id,item.department]));
    $('#draft-view-controls').hidden = false;
    $('#draft-view').value = archive ? 'archive' : 'native';
    $('#draft-search').hidden=archive;
    for (const record of records.slice(0, 25)) {
      const row = rows.insertRow();
      const payroll=record.native && record.request_kind==='payroll';
      const method = payroll ? 'Payroll (SAR)' : record.payment_method === 'cash' ? 'Cash' : record.payment_method === 'bank_transfer'
        ? ['Bank Transfer',record.payment_bank_name,record.payment_bank_last_four && 'Ending ' + record.payment_bank_last_four].filter(Boolean).join(' · ') : 'Undecided';
      const values = [
        record.request_reference || record.id.slice(0, 8).toUpperCase(), record.purpose, record.company_code ?? '—', payroll
          ? String(record.payroll_allocations?.length??0)+' payroll departments'
          : record.department ?? archivedDepartmentLabels.get(record.cost_center_id) ?? '—',
        record.beneficiary_name ?? '—', method, record.due_date, record.currency + ' ' + record.amount,
        paymentRequests.statusLabel(record.request_status, record.executive_approval_required)
      ];
      for (const value of values) row.insertCell().textContent = value;
      row.cells[7].className = 'amount';
      if (record.native) {
        const originName=data.nativeOrigins.find(item=>item.company_id===record.company_id &&
          item.department_id===record.origin_department_id)?.department_name;
        if (originName) {
          const context=document.createElement('div');
          context.className='muted';
          context.textContent='Origin: '+originName;
          row.cells[2].append(context);
        }
      }
      if (record.project_name) {
        const project = document.createElement('div');
        project.className = 'muted';
        project.textContent = record.project_name;
        row.cells[1].append(project);
      }
      if (record.fx_total_sar) row.cells[7].append(' · Approved SAR ' + record.fx_total_sar);
      if (record.payment_warning) {
        const warning = document.createElement('div');
        warning.className = 'pras-feedback';
        warning.dataset.error = 'true';
        warning.textContent = record.payment_warning;
        row.cells[5].append(warning);
      }
      if (record.covered_liquidity_sar != null) {
        const liquidity = document.createElement('div');
        liquidity.className = 'muted';
        liquidity.textContent = 'Liquidity reserved: SAR ' + record.covered_liquidity_sar + ' of ' + (record.fx_total_sar ?? record.amount);
        if (record.request_status === 'approved' && Number(record.covered_liquidity_sar) < Number(record.fx_total_sar ?? record.amount)) {
          liquidity.textContent += ' · Awaiting full liquidity';
        }
        row.cells[8].append(liquidity);
      }
      if (record.executed_on) {
        const paid = document.createElement('div');
        paid.textContent = record.executed_on + ' · ' + record.execution_reference + (record.currency !== 'SAR' && record.paid_sar ? ' · Paid SAR ' + record.paid_sar : '');
        row.cells[8].append(paid);
      }
      if (record.request_note) {
        const note = document.createElement('div');
        note.className = 'muted';
        note.textContent = record.request_note;
        row.cells[8].append(note);
      }
      const cell = row.insertCell();
      if(record.native && record.registration_proof_pending===true && ['pending_manager','pending_finance','pending_treasury','approved'].includes(record.request_status)){
        const complete=document.createElement('button');complete.type='button';complete.textContent='Complete Bank Certificate';complete.onclick=()=>void completePaymentBeneficiary(record,complete);cell.append(complete);
      }
      if (record.native && record.editable) {
        const button = document.createElement('button');
        button.type = 'button';
        button.textContent = 'Edit';
        button.setAttribute('aria-label', 'Edit payment draft ' + values[0]);
        button.onclick = () => openDraft(record);
        cell.append(button);
      }
      if (!archive && !record.native && record.can_delete) {
        const remove = document.createElement('button');
        remove.type = 'button';
        remove.textContent = 'Delete';
        remove.className = 'pras-delete-control';
        remove.setAttribute('aria-label','Delete unsubmitted payment draft '+values[0]);
        remove.onclick = async () => {
          if (!confirm('Delete this unsubmitted payment draft?')) return;
          remove.disabled = true;
          try {
            await rpc('delete_unused_draft',{p_id:record.id,p_version:record.version});
            await loadWorkspace(page);
            feedback('#draft-feedback','Draft deleted.');
          } catch (error) {
            feedback('#draft-feedback',error.message,true);
            remove.disabled = false;
          }
        };
        cell.append(remove);
      }
      if (record.native && record.request_kind!=='payroll' && record.can_submit===true) paymentRequests.renderAction(cell, record);
      if (record.request_kind==='payroll') {
        const payrollAction=window.PrasNativePayrollReview?.ownerButton({
          record,rpc,onDone:result=>{void loadWorkspace().then(()=>feedback('#draft-feedback','Payroll '+result.reference+' sent for department review.'))
            .catch(error=>feedback('#draft-feedback',error.message,true));},
          onError:error=>feedback('#draft-feedback',error.message,true)
        });
        if (payrollAction) cell.append(payrollAction);
      }
      if (record.native && !record.can_submit && record.request_status==='draft') {
        const draftOnly = document.createElement('span');
        draftOnly.className='muted';
        draftOnly.textContent=payroll?'Payroll draft only':'Draft only';
        cell.append(draftOnly);
      }
      if (record.can_view_documents) cell.append(documents.button(record.id,values[0]));
      if (record.can_view_proof) {
        cell.append(execution.proofButton(record.id, '#draft-feedback'));
      }
    }
    $('#draft-table-wrap').hidden = !records.length;
    $('#draft-prev').hidden = page === 0;
    $('#draft-next').hidden = records.length <= 25;
    newDraft.disabled = !canOpenBankDraft() && !canOpenCashDraft();
    newDraft.hidden = false;
    const message = showingNative && data.nativeError ? data.nativeError
      : archive ? 'Historical payment requests are read-only.'
      : !records.length ? (draftQuery?'No matching payment requests.':'No payment drafts yet.')
      : '';
    feedback('#draft-feedback', message, showingNative && !!data.nativeError);
  }

  async function operatingAccess(discovery) {
    const [legacy,native]=await Promise.allSettled([rpc('beneficiary_review_access'),discovery ? discovery.then(value=>value.native_operating) : rpc('native_operating_access')]);
    if (legacy.status==='rejected' && native.status==='rejected') throw native.reason;
    const old=legacy.status==='fulfilled'?legacy.value:null;
    const moved=native.status==='fulfilled'?native.value:null;
    if (old?.state==='mfa_required' || moved?.state==='mfa_required') return {state:'mfa_required'};
    const directory=new Map();
    for (const item of old?.state==='ready'?old.companies??[]:[]) {
      directory.set(item.id+'/'+(item.role??''),{...item,nativeOnly:false});
    }
    for (const item of moved?.state==='ready'?moved.companies??[]:[]) {
      if (!item.id || !['finance','treasury','accounting'].includes(item.role) || !Array.isArray(item.permissions)) continue;
      const allowed={finance:['finance/approve'],treasury:['bank/upload','bank/proof'],accounting:['accounting/post']}[item.role];
      const permissions=item.permissions.filter(permission=>allowed.includes(permission));
      if (!permissions.length) continue;
      const key=item.id+'/'+item.role;
      const current=directory.get(key);
      directory.set(key,{...item,permissions,nativeOnly:!current});
    }
    return {state:directory.size||old?.state==='ready'?'ready':'landing',
      admin:old?.state==='ready'&&old.admin===true,companies:[...directory.values()]};
  }

  async function reloadFinanceBudgetAccess(id) {
    if(adminFrame||id!==generation)return;
    try {
      const companies=await rpc('native_budget_companies');
      if(id===generation)paymentRequests.setFinanceBudgetCompanies(Array.isArray(companies)?companies:[]);
    } catch {
      if(id===generation)paymentRequests.setFinanceBudgetCompanies([]);
    }
  }

  async function refreshMasterWorkspace() {
    const id = generation;
    const selected = $('#review-company').value;
    if (await loadWorkspace(page) !== 'ready' || id !== generation || adminFrame) return;
    void reloadFinanceBudgetAccess(id);
    const result=await operatingAccess();
    if (id === generation && result.state === 'ready') beneficiaryReview.open(result,selected);
  }

  const requiredSetupLabels = Object.freeze({
    departments: 'Departments', banks: 'Approved treasury funding',
    roles: 'Functional roles', policy: 'Approval policy'
  });
  const setupInstructions = Object.freeze({
    companies: 'System Administrator: open System Administration → Companies to set up a company.',
    departments: 'System Administrator: open PRAS Settings → Company Departments & Projects and enable the departments for this company.',
    banks: 'Sign in as Bank Officer for bank accounts or Treasury Reviewer for cash boxes: open Banks & Cash Boxes → Opening Balances → Submit Opening Balance. Finance Manager approves on the same screen.',
    roles: 'System Administrator: open PRAS Settings → Functional Roles and review which PRAS roles are available.',
    policy: 'System Administrator: open PRAS Settings → Approval Settings and save the payment approval policy.',
    assigned: 'System Administrator: open Users → Assignments → PRAS to assign the required roles and permissions.'
  });
  const missingSetup = company => Object.keys(requiredSetupLabels).filter(key => !company[key]);
  const isSetupReady = company => missingSetup(company).length === 0 && !!company.assigned;

  function showFirstEntry(companies) {
    const select = $('#first-entry-company');
    const requested = new URLSearchParams(location.search).get('first_entry_company');
    const company = companies.find(c=>c.id===requested) ||
      companies.find(c=>!isSetupReady(c));
    if (!company && companies.length) {
      $('#pras-first-entry').hidden = true;
      $('#pras-stages').hidden = false;
      delete $('#pras-stages').dataset.setup;
      return false;
    }
    select.replaceChildren(...companies.map(c=>new Option(c.name,c.id)));
    select.value = company?.id || '';
    select.onchange = () => {
      const url = new URL(location.href);
      url.searchParams.set('first_entry_company',select.value);
      url.hash = '';
      location.assign(url);
    };
    $('#first-entry-refresh').onclick = () => {
      const url = new URL(location.href);
      if (company) url.searchParams.set('first_entry_company',company.id);
      location.assign(url);
    };
    const gaps = company ? missingSetup(company) : ['companies'];
    const pending = !company || !isSetupReady(company);
    const needsAssignments = !!company && !company.assigned;
    const panel = $('#pras-first-entry');
    panel.hidden = !pending;
    $('#first-entry-stage').textContent = 'Complete each missing item using the indicated role, then select Recheck setup. A project or approved budget is not required to assign users.';
    const items = needsAssignments ? [...gaps,'assigned'] : gaps;
    $('#first-entry-checklist').replaceChildren(...items.map(key=>{
      const li=document.createElement('li');
      const title=document.createElement('strong');
      title.textContent=(requiredSetupLabels[key] || (key==='assigned'?'User assignments':'Company'))+': ';
      li.append(title,setupInstructions[key]);
      return li;
    }));
    const next=$('#first-entry-next');
    next.hidden = !pending || !needsAssignments;
    next.onclick = () => {
      if (!needsAssignments) return;
      sessionStorage.setItem('pras-first-entry-company',company.id);
      (adminFrame ? window.parent.location : location).assign('./?view=system-administration&register=users');
    };
    if (pending) {
      $('#pras-stages').dataset.setup = gaps.join(' ');
      $('#pras-stages').hidden = !gaps.length;
    }
    return pending;
  }

  function draftPageRequest(targetPage){
    return archivedDrafts ? rpc('creator_workspace',{p_page:targetPage,p_view:creatorView}) : draftQuery ?
      rpc('native_bank_workspace_search',{p_page:targetPage,p_view:creatorView,p_query:draftQuery}) :
      rpc('native_bank_workspace',{p_page:targetPage,p_view:creatorView});
  }
  function assignDraftPage(result,response){
    if(archivedDrafts){result.drafts=response?.drafts??[];result.cost_centers=response?.cost_centers??[];}
    else {
      if(!Array.isArray(response)||response.length>26)throw Error('Invalid request page.');
      result.nativeDrafts=response.map(row=>({...row,native:true,request_status:row.request_status??'draft',
        company_code:row.company_code??result.nativeOrigins.find(origin=>origin.company_id===row.company_id)?.company_code,
        payment_method:row.bank_account_id?'bank_transfer':null,can_view_documents:row.can_view_documents??true}));
    }
    result.nativeError='';
  }
  async function loadDraftPage(targetPage=0,refreshReturned=false){
    if(!data||adminFrame)return loadWorkspace(targetPage);
    const id=generation,requestId=++workspaceRequest;
    const response=await draftPageRequest(targetPage);
    if(id!==generation||requestId!==workspaceRequest)return false;
    assignDraftPage(data,response);page=targetPage;renderDrafts();
    if(refreshReturned&&creatorView==='returned')void handoff.loadCreator();
    return 'ready';
  }
  async function loadWorkspace(targetPage = 0) {
    const id = generation;
    const requestId = ++workspaceRequest;
    const initialDraftData = !adminFrame ? Promise.allSettled([
        rpc('native_filing_origins'),
        draftPageRequest(targetPage)
    ]) : null;
    const result=await rpc('native_bootstrap');
    if (id !== generation || requestId !== workspaceRequest) return false;
    if (result?.state==='ready' && result.administrator && !adminFrame) {
      location.replace(adminUrl);
      return 'redirected';
    }
    if (adminFrame && result?.administrator!==true) return 'denied';
    if (result?.state !== 'ready') {
      if (operations.hidden) return result?.state;
      await initialize();
      return false;
    }
    if (result.administrator && frameMode==='system-administration' && !new URLSearchParams(location.search).has('pane')) {
      const companies = await rpc('onboarding_status');
      if (id !== generation || requestId !== workspaceRequest) return false;
      showFirstEntry(companies);
      // Administration is available even while operational setup is incomplete.
      delete $('#pras-stages').dataset.setup;
      $('#pras-stages').hidden=false;
    }
    if (!adminFrame) {
      const native = await initialDraftData;
      if (id !== generation || requestId !== workspaceRequest) return false;
      result.nativeOrigins=native[0].status==='fulfilled' && Array.isArray(native[0].value) ? native[0].value : [];
      result.drafts=archivedDrafts && native[1].status==='fulfilled' ? native[1].value?.drafts??[] : [];
      result.cost_centers=archivedDrafts && native[1].status==='fulfilled' ? native[1].value?.cost_centers??[] : [];
      result.nativeDrafts=!archivedDrafts && native[1].status==='fulfilled' && Array.isArray(native[1].value)
        ? native[1].value.map(row=>({...row,native:true,request_status:row.request_status??'draft',
          company_code:row.company_code??result.nativeOrigins.find(origin=>origin.company_id===row.company_id)?.company_code,
          payment_method:row.bank_account_id?'bank_transfer':null,can_view_documents:row.can_view_documents??true})) : [];
      result.nativeError=native.some(item=>item.status==='rejected')
        ? 'The bank draft workspace is unavailable. Refresh or contact your administrator.' : '';
    }
    data = result;
    if (!adminFrame) window.PrasCanonicalCounterparties?.configure(rpc);
    page = targetPage;
    if (!adminFrame) renderDrafts();
    for (const id of ['#pras-user-setup','#payment-approval-policy','#pras-treasury-settings']) $(id).hidden = !data.administrator;
    $('#pras-master-data').hidden = !data.administrator && $('#pras-master-data').dataset.treasuryReady!=='yes';
    functionalAccess.configure(data.administrator);
    nativeOrganization.configure(data);
    filingAdmin.configure(data);
    if (data.administrator) fiscal.reset();
    sessionAudit.configure(data.administrator);
    fxPolicy.configure(data);
    approverLimit.configure(data);
    if (data.administrator) {
      treasuryLimits.setCompanies(companyOptions());
      paymentRequests.updateBudgetSelectors(data);
    }
    operations.hidden = false;
    $('#pras-requester-panel').hidden = adminFrame;
    if (adminFrame) return 'ready';
    void finalBank?.refresh();
    if (creatorView === 'returned') void handoff.loadCreator();
    $('#payment-notifications').hidden = false;
    notifications.start();
    return 'ready';
  }

  const bankRetry=$('#pras-retry-bank-workspace');
  let activeBankScope='';
  window.addEventListener('pras-operating-scope',event=>{
    const next=event.detail?.scope||'';
    if(next===activeBankScope)return;
    activeBankScope=next;
    cashFunding?.activate(next==='accounts/cash-funding');
    interbank?.activate(next==='accounts/interbank');
    bankCollections?.activate(next==='accounts/incoming-collections');
    balanceAdjustments?.activate?.(next==='accounts/adjustment');
  });
  let bankLoadRun=0;
  const bankLoadingText='Loading Banks & Cash Boxes…';
  const bankFailedText='Bank and cash sections could not finish loading. Retry Banks & Cash Boxes without signing out.';
  async function loadBankSections(){
    if(adminFrame)return;
    const id=generation,run=++bankLoadRun;
    const valid=()=>generation===id&&bankLoadRun===run;
    bankRetry.hidden=true;
    const canShow=()=>valid()&&(status.hidden||[bankLoadingText,bankFailedText].includes(status.textContent));
    if(canShow()){status.hidden=false;status.textContent=bankLoadingText;}
    const retry=async fn=>{
      for(let attempt=0;attempt<2;attempt++){
        if(!valid())return false;
        try{if(await fn())return true;}catch{}
        if(attempt===0)await new Promise(resolve=>setTimeout(resolve,350));
      }
      return false;
    };
    const loadFunding=()=>cashFunding?retry(async()=>{
      const companies=await cashFunding.open({defer:activeBankScope!=='accounts/cash-funding'});
      if(!valid()||!Array.isArray(companies))return false;
      fiscal.configure({companies:companies.filter(c=>c.can_finance)});
      const banks=companies.filter(c=>c.can_bank||c.can_finance||c.can_treasury||c.can_accounting||c.can_final);
      if(banks.length)void interbank?.open({companies:banks},{defer:activeBankScope!=='accounts/interbank'});else interbank?.reset();
      bankCollections?.open(companies,{defer:activeBankScope!=='accounts/incoming-collections'});
      return true;
    }):Promise.resolve(true);
    const [[definitions,opened],[adjusted,funded]]=await Promise.all([
      (async()=>[await retry(()=>masterData.configureTreasury()),centralOpening?await retry(()=>centralOpening.open()):true])(),
      (async()=>[balanceAdjustments?await retry(()=>balanceAdjustments.open('',{defer:activeBankScope!=='accounts/adjustment'})):true,await loadFunding()])()
    ]);
    if(!valid())return;
    const ok=definitions&&opened&&adjusted&&funded;
    bankRetry.hidden=ok;
    if(canShow()){
      status.textContent=ok?'':bankFailedText;status.hidden=ok;
    }
  }
  bankRetry.onclick=()=>void loadBankSections();

  function clearWorkspace() {
    window.PrasCanonicalCounterparties?.reset();
    ++bankLoadRun;bankRetry.hidden=true;activeBankScope='';
    cashFunding?.reset();
    interbank?.reset();
    bankCollections?.reset();
    centralOpening?.reset();
    balanceAdjustments?.reset();
    finalBank?.reset();
    $('#pras-first-entry').hidden = true;
    delete $('#pras-stages').dataset.setup;
    $('#pras-stages').hidden = false;
    sessionGuard.reset();
    masterData.reset();
    functionalAccess.configure(false);
    $('#pras-master-data').hidden = true;
    $('#pras-user-setup').hidden = true;
    documents.reset();
    sessionAudit.reset();
    paymentBackup.reset();
    masterReviewBackup.reset();
    treasuryLimits.reset();
    fiscal.reset();
    fxPolicy.reset();
    approverLimit.reset();
    workflow.reset();
    creatorView = 'drafts';draftQuery='';$('#draft-search').reset();$('#draft-search').hidden=true;
    nativeOrganization.reset();
    filingAdmin.reset();
    projectBudgetAlerts?.reset();
    payrollProcessing?.reset();
    payrollReview?.reset();
    if (payrollReviewRegion) payrollReviewRegion.hidden=true;
    notifications.reset();
    $('#payment-notifications').hidden = true;
    beneficiaryReview.reset();
    operations.hidden = true;
    $('#pras-requester-panel').hidden = true;
    handoff.clearCreator();
    ++registryRequest;
    ++pickerRequest;
    ++paymentRequest;
    paymentEligible = false;
    clearTimeout(pickerTimer);
    if (registryDialog.open) registryDialog.close();
    registry.hidden = true;
    $('#browse-payment-beneficiaries').disabled = true;
    delete $('#pras-role-visibility').dataset.financeOverview;
    ++overviewRun;
    delete registry.dataset.bankAccess;
    registryCompanies = [];
    if ($('#payee-bank-details').open) $('#payee-bank-details').close();
    clearPayeeDetails();
    registrySearch.reset();
    registrySearch.elements.company.replaceChildren();
    beneficiaryForm.reset();
    if (beneficiaryDialog.open) beneficiaryDialog.close();
    registration = undefined;
    $('#beneficiary-company').textContent = '';
    clearRegistryResults();
    feedback('#beneficiary-feedback', '');
    feedback('#beneficiary-form-feedback', '');
    feedback('#draft-beneficiary-feedback', '');
    feedback('#draft-payment-feedback', '');
    draft = undefined;
    data = undefined;
    nativeFiling.close();
    archivedDrafts=false;
    if (draftDialog.open) draftDialog.close();
    draftForm.reset();
    for (const select of draftForm.querySelectorAll('select:not([name=request_kind])')) {
      select.replaceChildren();
    }
    $('#draft-rows').replaceChildren();
    feedback('#draft-form-feedback', '');
    feedback('#draft-feedback', '');
  }

  async function initialize() {
    const id = ++generation;
    clearWorkspace();
    workspace.hidden = true;
    status.hidden = false;
    status.textContent = 'Checking workspace access…';
    signOut.hidden = !storedSession()?.token;
    if (signOut.hidden) {
      status.textContent = 'Sign in from Workspace Home to continue.';
      return;
    }
    try {
      if(sharedRegistryMode){
        $('#pras-heading').textContent='Shared Data · Other Beneficiaries';
        document.title='Shared Data · Other Beneficiaries';
        $('#pras-demo-open').hidden=true;
        $('#pras-back').hidden=true;
        await initializeRegistry(id);
        if(id!==generation)return;
        if(registry.hidden){status.textContent='Your account does not have beneficiary registration access.';return;}
        const selected=pageParams.get('company');
        if(registryCompanies.some(company=>company.id===selected))registrySearch.elements.company.value=selected;
        status.hidden=true;
        registryDialog.showModal();
        void loadRegistry();
        return;
      }
      if(!adminFrame){
        const access=await request('/rest/v1/rpc/budget_v2_access',{},await accessToken());
        if(id!==generation)return;
        if(access?.system_admin===true){location.replace(adminUrl);return;}
      }
      const sessionState = await sessionGuard.start();
      if (id !== generation) return;
      if (sessionState === 'expired') { expireSession(); return; }
      if (sessionState === 'denied') {
        status.textContent = 'Your account does not have access to Payments Management.';
        return;
      }
      if (sessionState === 'mfa_required') { location.replace('./'); return; }
      const state = await loadWorkspace();
      if (id !== generation) return;
      if (state === 'denied') {
        status.textContent = 'Your account does not have access to Payments Management.';
        return;
      }
      if (state==='redirected') return;
      if (adminFrame && state==='ready') {
        workspace.hidden=false;
        status.hidden=true;
        return;
      }
      if (state==='setup_required') {
        workspace.hidden=false;
        status.hidden=true;
        return;
      }
      if (!['ready', 'landing', 'mfa_required'].includes(state)) throw new Error('Unknown workspace status');
      workspace.hidden = false;
      status.hidden = true;
      if (state === 'mfa_required') { location.replace('./'); return; }
      // Discover operational roles before starting secondary bank/report work.
      // Large background fan-outs previously competed with the user's first view.
      const discovery=rpc('navigation_discovery').then(result=>{
        if(typeof result?.finance_overview!=='boolean'||!Array.isArray(result.roles)||!result.native_operating?.state)
          throw Error('Invalid navigation response. Reload the workspace.');
        return result;
      }).catch(async error=>{
        // Rollback/older migration only. Do not retry a denied authorization.
        if(error.status!==404)throw error;
        const [finance_overview,operational,native,native_operating]=await Promise.all([
          rpc('role_navigation_access'),rpc('operational_tabs'),rpc('native_cash_tabs'),rpc('native_operating_access')
        ]);
        return {finance_overview,roles:[...new Set([...operational,...native])],native_operating};
      });
      const roleNavigation=discovery.then(result=>result.finance_overview).then(access => {
        if (id===generation) $('#pras-role-visibility').dataset.financeOverview = access ? 'yes' : 'no';
      }).catch(error => {
        if (id===generation) feedback('#access-status',error.message,true);
      });
      const primary=Promise.allSettled([roleNavigation,workflow.refresh(discovery.then(result=>result.roles))]);
      const secondary=async()=>{
        await primary;
        if(id!==generation)return;
        const bankFirst=location.hash.startsWith('#accounts/');
        if(bankFirst)await loadBankSections();
        if(id!==generation)return;
        await reloadFinanceBudgetAccess(id);
        if(id!==generation)return;
        await Promise.allSettled([paymentBackup.initialize(),masterReviewBackup.initialize()]);
        if(id!==generation)return;
        if(!bankFirst)await loadBankSections();
      };
      try {
        const result=await operatingAccess(discovery);
        if (id !== generation) return;
        if (result?.state === 'mfa_required') { location.replace('./'); return; }
        if (result?.state === 'ready') {
          beneficiaryReview.open(result);
          if (state !== 'ready' && result.companies.some(item => item.role === 'accounting')) {
            $('#payment-notifications').hidden = false;
            notifications.start();
          }
        }
        void secondary();
      } catch {
        if (id === generation) {
          status.hidden = false;
          status.textContent = 'Could not load beneficiary review access. Reload to try again.';
          void secondary();
        }
      }
    } catch (error) {
      if (id !== generation) return;
      status.textContent = error.status === 401
        ? 'Your session expired. Sign in again from Workspace Home.'
        : 'Could not verify access. Reload this page to try again.';
    }
  }

  const beneficiaryStatus = {
    draft: 'Account Proof Required', pending_treasury: 'Account Proof Required',
    pending_finance: 'Account Proof Required', returned: 'Account Proof Required', approved: 'Registered'
  };

  function clearRegistryResults() {
    $('#beneficiary-rows').replaceChildren();
    $('#beneficiary-table').hidden = true;
    $('#beneficiary-prev').hidden = true;
    $('#beneficiary-next').hidden = true;
  }

  function showRegistryRows(records) {
    const rows = $('#beneficiary-rows');
    rows.replaceChildren();
    for (const record of records.slice(0, 25)) {
      const row = rows.insertRow();
      const expiry = (record.document_expiry ?? '—') + (record.expired ? ' (Expired)' : '');
      const kinds={local_individual:'Local individual',local_company:'Local company',international:'International beneficiary',government:'Government agency',approved_biller:'Approved biller'};
      const special=['government','approved_biller'].includes(record.registration_kind);
      const values = [record.reference, record.name, kinds[record.registration_kind] || (record.beneficiary_type === 'company' ? 'Company' : 'Individual'), expiry,
        (special?'Registered · Biller':record.accounts?.some(a=>a.registration_proof_pending)?'Registered · Bank proof pending':record.payment_hold ? 'Payment Hold' : beneficiaryStatus[record.status]) || record.status];
      for (const value of values) row.insertCell().textContent = value;
      if (record.contact) {
        const contact = document.createElement('div');
        contact.className = 'muted';
        contact.textContent = Object.values(record.contact).filter(Boolean).join(' · ');
        row.cells[1].append(contact);
      }
      const actions = row.insertCell();
      if (record.bank_access && record.status !== 'draft') {
        const history = document.createElement('button');
        history.type = 'button';
        history.textContent = 'History';
        history.onclick = () => beneficiaryReview.history(record);
        actions.append(history);
      }
      if (record.bank_access && !special) {
        const details = document.createElement('button');
        details.type = 'button';
        details.textContent = 'Bank Details';
        details.onclick = () => openPayeeDetails(record);
        actions.append(details);
      }
      if (record.editable) {
        const edit = document.createElement('button');
        edit.type = 'button';
        edit.textContent = 'Edit';
        edit.onclick = () => openRegistration(record);
        actions.append(edit);
      }
      if (record.deletable) {
        const remove = document.createElement('button');
        remove.type = 'button';
        remove.className = 'pras-delete-control';
        remove.textContent = 'Delete';
        remove.onclick = () => removePayee(record, remove);
        actions.append(remove);
      }
    }
    $('#beneficiary-table').hidden = !records.length;
    $('#beneficiary-prev').hidden = registryPage === 0;
    $('#beneficiary-next').hidden = records.length <= 25;
  }

  async function loadRegistry(targetPage = 0, message = '') {
    const id = ++registryRequest;
    const { company, query } = registrySearch.elements;
    $('#new-beneficiary').disabled = !registryCompanies.some(c=>c.id===company.value&&c.can_add===true);
    clearRegistryResults();
    feedback('#beneficiary-feedback', company.value ? 'Loading beneficiaries…' : 'Select a company to view its beneficiaries.');
    if (!company.value) return;
    try {
      const records = await rpc('shared_payee_registry', {
        p_company: company.value, p_query: query.value, p_page: targetPage
      });
      if (id !== registryRequest) return;
      registryPage = targetPage;
      showRegistryRows(records);
      feedback('#beneficiary-feedback', message || (records.length ? '' : 'No beneficiaries found.'));
    } catch (error) {
      if (id === registryRequest) feedback('#beneficiary-feedback', error.message, true);
    }
  }

  async function initializeRegistry(id) {
    try {
      const companies = await rpc('shared_payee_companies');
      if (id !== generation || !companies.length) return;
      registryCompanies = companies;
      const company = registrySearch.elements.company;
      fillSelect(company, companies.map(item => [item.id, item.code + ' · ' + item.name]), 'Select company',
        companies.length === 1 ? companies[0].id : '');
      $('#new-beneficiary').disabled = !registryCompanies.some(c=>c.id===company.value&&c.can_add===true);
      registry.dataset.bankAccess = companies.some(item => item.bank_access) ? 'yes' : 'no';
      registry.hidden = false;
      $('#browse-payment-beneficiaries').disabled = false;
    } catch {
      if (id === generation && !data) {
        status.hidden = false;
        status.textContent = 'Could not load beneficiary access. Reload to try again.';
      }
    }
  }

  async function removePayee(record, button) {
    if (!window.confirm('Delete ' + record.reference + ' · ' + record.name + '?')) return;
    const id = generation;
    const company = registrySearch.elements.company.value;
    button.disabled = true;
    try {
      await rpc('remove_verified_payee', {p_id:record.id,p_company:company,p_version:record.version});
      if (id === generation && registrySearch.elements.company.value === company) await loadRegistry(0,'Beneficiary removed.');
    } catch (error) {
      if (id === generation && registrySearch.elements.company.value === company) feedback('#beneficiary-feedback',error.message,true);
      button.disabled = false;
    }
  }

  const payeeDetailDialog = $('#payee-bank-details');
  const payeeBankRecords = $('#payee-bank-records');

  function clearPayeeDetails() {
    ++payeeDetailVersion;
    payeeDetails = undefined;
    payeeBankRecords.replaceChildren();
    $('#payee-bank-title').textContent = 'Beneficiary Bank Details';
    feedback('#payee-bank-status','');
  }

  function openPayeeDetails(record) {
    clearPayeeDetails();
    payeeDetails = {p_id:record.id,p_company:registrySearch.elements.company.value};
    $('#payee-bank-title').textContent = record.reference + ' · ' + record.name;
    payeeDetailDialog.showModal();
    void loadPayeeDetails();
  }

  payeeDetailDialog.addEventListener('close', clearPayeeDetails);
  async function loadPayeeDetails() {
    if (!payeeDetails) return;
    const id = payeeDetailVersion;
    const query = payeeDetails;
    feedback('#payee-bank-status','Loading bank details…');
    try {
      const accounts = await rpc('verified_payee_details',query);
      if (id !== payeeDetailVersion) return;
      feedback('#payee-bank-status',accounts.length ? '' : 'No active bank accounts.');
      for (const account of accounts) {
        const panel = document.createElement('section');
        const heading = document.createElement('h3');
        heading.textContent = account.bank + ' · ' + account.currency;
        const fields = document.createElement('dl');
        for (const [name, value] of [['Account Holder',account.holder],['Bank Country',account.country],
          ['SWIFT / BIC',account.bic],[account.kind === 'iban' ? 'IBAN' : 'Account Number',account.identifier],
          ['Account Number',account.account_number]]) {
          if (!value) continue;
          const term = document.createElement('dt');
          term.textContent = name;
          const detail = document.createElement('dd');
          detail.textContent = value;
          fields.append(term,detail);
        }
        panel.append(heading,fields);
        if (account.filename) {
          const download = document.createElement('button');
          download.type = 'button';
          download.textContent = 'Download Account Proof';
          download.onclick = () => downloadPayeeProof(account.id, query.p_company, download);
          panel.append(download);
        }
        payeeBankRecords.append(panel);
      }
    } catch (error) {
      if (id === payeeDetailVersion) feedback('#payee-bank-status',error.message,true);
    }
  }

  async function downloadPayeeProof(account, company, button) {
    const id = payeeDetailVersion;
    button.disabled = true;
    try {
      const result = await rpc('verified_payee_proof',{p_bank:account,p_company:company});
      if (id !== payeeDetailVersion) return;
      const bytes = Uint8Array.from(atob(result.base64),character => character.charCodeAt(0));
      const url = URL.createObjectURL(new Blob([bytes],{type:result.mime}));
      const link = document.createElement('a');
      link.href = url;
      link.download = result.filename;
      link.click();
      window.setTimeout(() => URL.revokeObjectURL(url),1000);
    } catch (error) {
      if (id === payeeDetailVersion) feedback('#payee-bank-status',error.message,true);
    } finally {
      button.disabled = false;
    }
  }

  const registrationBanks = $('#registration-banks');
  function describePayeeBank(bank) {
    return (bank.bank||'Bank name not entered') + ' · ' + bank.currency + ' · Ending ' + bank.last_four + (bank.registration_proof_pending?' · Bank proof pending':'');
  }

  function addRegistrationBank() {
    if (registrationBanks.children.length >= 5) return;
    const group = $('#registration-bank').content.firstElementChild.cloneNode(true);
    const {country,currency,iban,account,bic,replaces} = group.elements;
    const mainAccount = registration.needsBank && registrationBanks.children.length === 0;
    group.querySelector('legend').textContent = mainAccount ? 'Primary Bank Account' : 'Alternative or Replacement Bank Account';
    bankAccounts.fillCountries(country);
    window.prasCurrencyPicker(currency,'SAR');
    if (registration.accounts.length) {
      group.querySelector('.registration-replacement').hidden = false;
      fillSelect(replaces,registration.accounts.map(bank => [bank.id,describePayeeBank(bank)]),'Add as alternative');
    }

    function requirements() {
      const type=beneficiaryForm.elements.type.value;
      const local=type==='local_individual'||type==='local_company';
      if(local)country.value='SA';country.disabled=local;
      const domestic = country.value.trim().toUpperCase() === 'SA';
      iban.required = domestic || !account.value.trim();
      account.required = local || !domestic && !iban.value.trim();
      bic.required = !domestic && !iban.value.trim();
      group.elements.bank.required=type!=='local_individual';
    }
    group.addEventListener('input',requirements);
    group.addEventListener('change',requirements);
    const remove = group.querySelector('button');
    remove.hidden = mainAccount;
    remove.onclick = () => group.remove();
    requirements();
    registrationBanks.append(group);
  }
  function applyBeneficiaryPolicy(){
    const fields=beneficiaryForm.elements,type=fields.type.value,local=['local_individual','local_company'].includes(type),international=type==='international',special=['government','approved_biller'].includes(type);
    for(const label of beneficiaryForm.querySelectorAll('[data-beneficiary-policy]')){
      const visible=label.dataset.beneficiaryPolicy==='local'?local:label.dataset.beneficiaryPolicy===type;label.hidden=!visible;
      const field=label.querySelector('input,select');field.disabled=!visible;field.required=visible&&['entity_type','bank_address','beneficiary_address','service_type','biller_number'].includes(field.name)||visible&&type==='local_company'&&field.name==='commercial_registration';
    }
    const nameLabel=fields.namedItem('name').parentElement;
    nameLabel.firstChild.textContent=(type==='government'?'Government Biller Name':type==='approved_biller'?'Approved Biller Name':'Beneficiary Name')+' ';
    fields.phone.required=fields.email.required=international;
    fields.phone.closest('label').hidden=fields.email.closest('label').hidden=special;
    fields.alternate.closest('label').hidden=true;
    fields.expiry.closest('label').hidden=special;
    $('#registration-add-bank').hidden=special||!type;
    registrationBanks.hidden=special||!type;
    if(special){registrationBanks.replaceChildren();registration.needsBank=false;}
    else if(type){registration.needsBank=!registration.accounts.length;if(registration.needsBank&&!registrationBanks.children.length)addRegistrationBank();}
    for(const group of registrationBanks.children)group.dispatchEvent(new Event('change'));
    $('#registration-policy-note').textContent=special?'No bank account is entered for a biller.':type?'The account can be registered and payment requests approved without the bank certificate. The payment creator must complete it before bank upload.':'Choose the registration type.';
  }
  beneficiaryForm.elements.type.onchange=applyBeneficiaryPolicy;
  $('#registration-add-bank').onclick = () => addRegistrationBank();
  $('#draft-add-beneficiary').hidden=true;
  $('#draft-add-beneficiary').disabled=true;
  beneficiaryDialog.addEventListener('close',() => {
    registrationBanks.replaceChildren();
    $('#registration-existing-banks').replaceChildren();
    beneficiaryForm.reset();
    beneficiaryForm.elements.type.disabled=false;
  });

  function openRegistration(record,fromDraft = false,cashCompany = null,afterSave = null) {
    const companyId = cashCompany ?? (fromDraft ? draftForm : registrySearch).elements.company.value;
    const company = (fromDraft ? data?.companies : registryCompanies)?.find(item => item.id === companyId);
    if (!sharedRegistryMode||!company||!(record?company.can_edit:company.can_add)) return;
    registration = {id:record?.id ?? crypto.randomUUID(),version:record?.version ?? null,company:company.id,
      fromDraft,afterSave,accounts:record?.accounts ?? [],needsBank:!(record?.accounts?.length)};
    beneficiaryForm.reset();
    registrationBanks.replaceChildren();
    for (const key of ['phone','alternate','email']) beneficiaryForm.elements[key].value = record?.contact?.[key] ?? '';
    const existing = $('#registration-existing-banks');
    existing.replaceChildren(...registration.accounts.map(account => {
      const entry = document.createElement('li');
      entry.textContent = describePayeeBank(account);
      return entry;
    }));
    existing.hidden = !registration.accounts.length;
    beneficiaryForm.elements.namedItem('name').value = record?.name ?? '';
    beneficiaryForm.elements.type.value = record?.registration_kind ?? (record ? record.beneficiary_type==='individual'?'local_individual':'local_company' : '');
    beneficiaryForm.elements.type.disabled=!!record?.registration_kind;
    for(const key of ['entity_type','commercial_registration','national_address','tax_status','tax_number','bank_address','beneficiary_address','service_type','biller_number'])beneficiaryForm.elements[key].value=record?.registration_policy?.[key]||'';
    applyBeneficiaryPolicy();
    beneficiaryForm.elements.expiry.min = new Intl.DateTimeFormat('sv-SE',{timeZone:'Asia/Riyadh',year:'numeric',month:'2-digit',day:'2-digit'}).format(new Date());
    beneficiaryForm.elements.expiry.value = record?.document_expiry ?? '';
    $('#beneficiary-company').textContent = company.code + ' · ' + company.name;
    $('#beneficiary-title').textContent = record ? 'Edit Beneficiary' : 'New Beneficiary';
    $('#save-beneficiary').textContent = registration.needsBank ? 'Save Beneficiary' : 'Save Changes';
    feedback('#beneficiary-form-feedback','');
    beneficiaryDialog.showModal();
  }

  $('#browse-payment-beneficiaries').onclick = () => {
    if(sharedRegistryMode&&!registry.hidden)beneficiaryDialog.close();
  };
  $('#close-beneficiary-register').onclick = () => {
    if(sharedRegistryMode){location.assign('./?view=shared-data&register=beneficiaries');return;}
    registryDialog.close();
  };
  registryDialog.addEventListener('cancel',event=>{
    if(sharedRegistryMode){event.preventDefault();location.assign('./?view=shared-data&register=beneficiaries');}
  });
  registrySearch.onsubmit = event => { event.preventDefault(); void loadRegistry(); };
  registrySearch.elements.company.onchange = () => {
    registrySearch.elements.query.value = '';
    void loadRegistry();
  };
  $('#beneficiary-prev').onclick = () => loadRegistry(registryPage - 1);
  $('#beneficiary-next').onclick = () => loadRegistry(registryPage + 1);
  $('#new-beneficiary').onclick = () => {if(sharedRegistryMode&&registryCompanies.some(c=>c.id===registrySearch.elements.company.value&&c.can_add===true))openRegistration();};
  $('#close-beneficiary').onclick = () => beneficiaryDialog.close();
  beneficiaryDialog.addEventListener('cancel', event => { if (savingRegistration) event.preventDefault(); });

  beneficiaryForm.onsubmit = async event => {
    event.preventDefault();
    if (!sharedRegistryMode || !registration || savingRegistration) return;
    const id = generation;
    const button = event.submitter;
    const close = $('#close-beneficiary');
    const fields = beneficiaryForm.elements;
    savingRegistration = true;
    button.disabled = true;
    close.disabled = true;
    feedback('#beneficiary-form-feedback', '');
    try {
      const accounts = [];
      for (const group of registrationBanks.children) {
        const {bank,holder,country,currency,bic,account,iban,proof,replaces} = group.elements;
        const file = proof.files[0] ? await documents.encodeFile(proof.files[0]) : {};
        const internationalNumber = iban.value.trim();
        accounts.push({bank:bank.value,holder:holder.value,country:country.value,currency:currency.value,bic:bic.value,
          kind:internationalNumber ? 'iban' : 'account',number:internationalNumber || account.value,
          account_number:internationalNumber ? account.value : null,replaces_id:replaces.value || null,
          proof_name:file.p_name||null,proof_mime:file.p_mime||null,proof_base64:file.p_base64||null});
      }
      if (id !== generation) return;
      const savedName = fields.namedItem('name').value.trim();
      const details={kind:fields.type.value,name:savedName,phone:fields.phone.value,email:fields.email.value,document_expiry:fields.expiry.value||null};
      for(const key of ['entity_type','commercial_registration','national_address','tax_status','tax_number','bank_address','beneficiary_address','service_type','biller_number'])if(!fields[key].disabled)details[key]=fields[key].value;
      details.currency=accounts[0]?.currency||registration.accounts[0]?.currency||'';
      const docs={};
      for(const [k,f] of [['commercial','commercial_document'],['address','address_document'],['vat','vat_document']]){
        if(!fields[f].disabled&&fields[f].files[0]){const file=await documents.encodeFile(fields[f].files[0]);docs[k]={filename:file.p_name,mime:file.p_mime,content_base64:file.p_base64};}
      }
      const reference=await rpc('save_classified_payee',{p_id:registration.id,p_version:registration.version,p_company:registration.company,p_details:details,p_accounts:accounts,p_documents:docs});
      if (id !== generation) return;
      beneficiaryDialog.close();
      const message = reference + (registration.needsBank ? ' registered.' : ' updated.');
      if (registration.fromDraft && ['government','approved_biller'].includes(details.kind)) {
        feedback('#draft-beneficiary-feedback',reference+' registered. This biller has no beneficiary bank account.');
      } else if (registration.fromDraft) {
        draftForm.elements.beneficiary_query.value = '';
        await refreshBeneficiaryPicker([registration.id,reference + ' · ' + savedName]);
        if (id !== generation || !draftDialog.open) return;
        await refreshPaymentOptions();
        feedback('#draft-beneficiary-feedback',message);
      } else if (registration.afterSave) {
        registration.afterSave(savedName);
        feedback('#pras-cash-create-status',message);
      } else {
        registrySearch.elements.query.value = '';
        await loadRegistry(0,message);
      }
    } catch (error) {
      if (id === generation) {
        feedback('#beneficiary-form-feedback',error.message,true);
        if (['name','type','expiry','phone','alternate','email'].includes(error.detail)) {
          fields.namedItem(error.detail)?.focus();
        }
      }
    } finally {
      savingRegistration = false;
      button.disabled = false;
      close.disabled = false;
    }
  };

  async function refreshBeneficiaryPicker(selected = null) {
    clearTimeout(pickerTimer);
    const id = ++pickerRequest;
    const {company,origin_department:origin,beneficiary,beneficiary_query}=draftForm.elements;
    const matches = $('#draft-beneficiary-matches');
    matches.replaceChildren();
    matches.hidden = true;
    const options = selected ? [selected] : [];
    fillSelect(beneficiary, options, 'No beneficiary selected', selected?.[0]);
    const canSearch=!!(company.value&&origin.value)&&!nativeFiling.payrollMode();
    beneficiary.disabled=!canSearch;
    beneficiary_query.disabled=!canSearch;
    $('#draft-add-beneficiary').disabled=true;
    feedback('#draft-beneficiary-feedback',canSearch?'Loading eligible registrations…':'');
    if (!canSearch) return;
    try {
      const vendorMode=draftForm.elements.beneficiary_source.value==='vendor';
      const response=await rpc(vendorMode?'canonical_vendor_payees':'native_draft_beneficiaries',{
        p_company:company.value,p_origin:origin.value,p_action:draft?.version?'edit':'add',
        p_query:beneficiary_query.value,p_page:0
      });
      if (id !== pickerRequest || !draftDialog.open) return;
      const records=vendorMode?response.map(row=>({...row,id:row.beneficiary_id,status:'approved'})):response;
      const current = beneficiary.value;
      const rows = records.slice(0, 25).map(row => [row.id, row.reference + ' · ' + row.name
        + (row.status === 'approved' ? '' : ' · ' + (beneficiaryStatus[row.status] ?? row.status))]);
      if (beneficiary_query.value.trim()) {
        for (const [key, label] of rows) {
          const item = document.createElement('li');
          const button = document.createElement('button');
          button.type = 'button';
          button.textContent = label;
          button.onclick = () => {
            if (id !== pickerRequest || !draftDialog.open) return;
            beneficiary.value = key;
            beneficiary_query.value = '';
            matches.replaceChildren();
            matches.hidden = true;
            feedback('#draft-beneficiary-feedback','Selected ' + label);
            void refreshPaymentOptions();
          };
          item.append(button);
          matches.append(item);
        }
        matches.hidden = !rows.length;
      }
      if (selected && !rows.some(([key]) => key === selected[0])) rows.unshift(selected);
      fillSelect(beneficiary, rows, 'No beneficiary selected', current);
      feedback('#draft-beneficiary-feedback', records.length > 25 ? 'Showing the first 25 results. Refine your search.'
        : records.length ? (beneficiary_query.value.trim() ? 'Select a matching beneficiary.' : '')
          : 'No matching beneficiaries with current documents.');
    } catch (error) {
      if (id === pickerRequest) feedback('#draft-beneficiary-feedback', error.message, true);
    }
  }

  $('#pras-requester-panel').addEventListener('pras-queue-scope',event => {
    if (creatorView===event.detail) return;
    creatorView = event.detail;
    $('#draft-rows').replaceChildren();
    $('#draft-table-wrap').hidden = true;
    feedback('#draft-feedback','Loading payments…');
    void loadDraftPage(0,true).catch(error => feedback('#draft-feedback',error.message,true));
  });
  $('#draft-view').onchange = () => {
    archivedDrafts=$('#draft-view').value==='archive';
    draftQuery='';$('#draft-search').reset();
    void loadDraftPage(0).catch(error=>feedback('#draft-feedback',error.message,true));
  };
  $('#draft-search').onsubmit=e=>{e.preventDefault();if(archivedDrafts)return;draftQuery=$('#draft-search').elements.query.value.trim();
    $('#draft-rows').replaceChildren();$('#draft-table-wrap').hidden=true;feedback('#draft-feedback','Searching payments…');
    void loadDraftPage(0).catch(error=>feedback('#draft-feedback',error.message,true));};
  newDraft.onclick = () => {
    $('#draft-title').textContent = 'New Payment Request';
    for (const option of createMethod.options) {
      if (option.value==='bank_transfer') option.disabled=!canOpenBankDraft();
      if (option.value==='cash') option.disabled=!canOpenCashDraft();
    }
    showPaymentMethod('',false);
    draftDialog.showModal();
    createMethod.focus();
  };
  $('#close-unselected-payment').onclick = () => draftDialog.close();
  draftDialog.addEventListener('close',() => {
    if (draftDialog.open) return;
    draft = undefined;
    nativeFiling.close();
    cashPrepared = false;
    ++pickerRequest;
    ++paymentRequest;
  });
  draftForm.elements.department.onchange = () => {
    feedback('#draft-form-feedback', '');
    nativeFiling.projectChanged();
  };
  draftForm.elements.origin_department.onchange = () => {
    void nativeFiling.refresh();
    draftForm.elements.beneficiary_query.value='';
    void refreshBeneficiaryPicker();
    void refreshPaymentOptions();
  };
  draftForm.elements.project.onchange = () => nativeFiling.updateSave();
  draftForm.elements.amount.oninput = nativeFiling.amountChanged;
  draftForm.elements.request_kind.onchange = () => {
    void nativeFiling.kindChanged();
    draftForm.elements.beneficiary_query.value='';
    void refreshBeneficiaryPicker();
    void refreshPaymentOptions();
  };
  draftForm.elements.company.onchange = () => {
    feedback('#draft-form-feedback', '');
    void nativeFiling.companyChanged();
    draftForm.elements.beneficiary_query.value = '';
    void refreshBeneficiaryPicker();
    void refreshPaymentOptions();
  };
  draftForm.elements.beneficiary.onchange = () => refreshPaymentOptions();
  draftForm.elements.currency.onchange = () => refreshPaymentOptions();
  draftForm.elements.payment_method.onchange = () => refreshPaymentOptions();
  draftForm.elements.bank_account.onchange = () => feedback('#draft-payment-feedback', '');
  draftForm.elements.beneficiary_source.onchange = () => {
    draftForm.elements.beneficiary_query.value='';
    void refreshBeneficiaryPicker().then(()=>refreshPaymentOptions());
  };
  draftForm.elements.beneficiary_query.oninput = () => {
    clearTimeout(pickerTimer);
    ++pickerRequest;
    $('#draft-beneficiary-matches').replaceChildren();
    $('#draft-beneficiary-matches').hidden = true;
    const select = draftForm.elements.beneficiary;
    pickerTimer = setTimeout(() => {
      if (draftDialog.open) void refreshBeneficiaryPicker(select.value ? [select.value, select.selectedOptions[0].textContent] : null);
    }, 250);
  };
  draftForm.elements.beneficiary_query.onkeydown = event => {
    if (event.key !== 'Enter') return;
    event.preventDefault();
    const select = draftForm.elements.beneficiary;
    void refreshBeneficiaryPicker(select.value ? [select.value,select.selectedOptions[0].textContent] : null);
  };
  $('#close-draft').onclick = () => draftDialog.close();
  draftDialog.addEventListener('cancel', event => { if (savingDraft) event.preventDefault(); });
  draftForm.onsubmit = async event => {
    event.preventDefault();
    if (savingDraft || !draft) return;
    const id = generation;
    const {purpose,amount,currency,due,beneficiary,bank_account:bank}=draftForm.elements;
    const isPayroll=nativeFiling.payrollMode();
    let scope;
    try { scope=nativeFiling.payload(); }
    catch(error) { feedback('#draft-form-feedback',error.message,true); return; }
    if (!isPayroll && bank.value && (!paymentEligible || !beneficiary.value)) {
      feedback('#draft-form-feedback','Select a beneficiary and its approved account.',true);
      return;
    }
    const basePayload={...scope,p_id:draft.id,p_version:draft.version,p_amount:amount.value,p_due_date:due.value};
    const payload=isPayroll?basePayload:{...basePayload,p_purpose:purpose.value,p_currency:currency.value,
      p_beneficiary:beneficiary.value||null,p_bank_account:bank.value||null};
    const button = event.submitter;
    const close = $('#close-draft');
    savingDraft = true;
    button.disabled = true;
    close.disabled = true;
    feedback('#draft-form-feedback', '');
    try {
      if (isPayroll) {
        await rpc('save_native_payroll_draft',payload);
      } else {
        const files = [...draftForm.elements.attachments.files];
        if (files.length > 3) throw new Error('Attach up to three supporting documents at a time.');
        const attachments = await Promise.all(files.map(documents.encodeFile));
        await rpc('save_native_bank_draft',{...payload,p_documents:attachments});
      }
      if (id !== generation) return;
      draftDialog.close();
      archivedDrafts=false;
      creatorView='drafts';draftQuery='';$('#draft-search').reset();
      feedback('#draft-feedback', 'Draft saved.');
      try {
        if (await loadWorkspace(0) === 'ready' && id === generation) feedback('#draft-feedback', 'Draft saved.');
      } catch {
        if (id === generation) feedback('#draft-feedback', 'Draft saved. Reload to see the updated list.', true);
      }
    } catch (error) {
      if (id === generation) feedback('#draft-form-feedback', error.message, true);
    } finally {
      savingDraft = false;
      nativeFiling.updateSave();
      close.disabled = false;
    }
  };

  async function changePage(offset) {
    const id = generation;
    const buttons = [$('#draft-prev'), $('#draft-next')];
    if (buttons.some(button => button.disabled)) return;
    buttons.forEach(button => { button.disabled = true; });
    try {
      await loadDraftPage(page + offset);
    } catch (error) {
      if (id === generation) feedback('#draft-feedback', error.message, true);
    } finally {
      buttons.forEach(button => { button.disabled = false; });
    }
  }

  $('#draft-prev').onclick = () => changePage(-1);
  $('#draft-next').onclick = () => changePage(1);
  function expireSession() {
    ++generation;
    clearWorkspace();
    workspace.hidden = true;
    sessionStorage.removeItem(sessionKey);
    window.dispatchEvent(new Event('workspace-session-change'));
    signOut.hidden = true;
    status.hidden = false;
    status.textContent = 'Your PRAS session has expired. Sign in again from Workspace Home.';
  }

  signOut.onclick = () => {
    const token = storedSession()?.token;
    if (token) void request('/rest/v1/rpc/budget_v2_pras_close_session',{},token).catch(() => {});
    ++generation;
    clearWorkspace();
    workspace.hidden = true;
    sessionStorage.removeItem(sessionKey);
    window.dispatchEvent(new Event('workspace-session-change'));
    location.replace('./');
  };
  window.addEventListener('pagehide', () => {
    ++generation;
    clearWorkspace();
    workspace.hidden = true;
  });
  window.addEventListener('pageshow', event => {
    if (event.persisted) void initialize();
  });
  void initialize();
})();
