window.createPrasSessionGuard = ({touch,expire}) => {
  const activityEvents = ['pointerdown','keydown','wheel','touchstart'];
  const heartbeatDelay = 30000;
  let deadline = 0, lastTouch = 0, timer, pending, generation = 0;

  function reset() {
    ++generation;
    clearTimeout(timer);
    deadline = 0;
    lastTouch = 0;
    pending = undefined;
  }

  function checkDeadline() {
    if (!deadline || Date.now()<deadline) return false;
    reset();
    expire();
    return true;
  }

  function apply(state) {
    if (state?.state !== 'ready') return;
    const remaining = Number(state.remaining_ms);
    if (!Number.isFinite(remaining) || remaining<=0) { reset(); expire(); return; }
    lastTouch = Date.now();
    deadline = lastTouch+remaining;
    clearTimeout(timer);
    timer = setTimeout(checkDeadline,remaining);
  }

  async function start() {
    reset();
    const id = generation;
    const result = await touch();
    if (id === generation) apply(result);
    return result?.state;
  }

  function activity(event) {
    if (event.isTrusted===false || document.hidden || !deadline || checkDeadline() || pending || Date.now()-lastTouch<heartbeatDelay) return;
    const id = generation;
    const update = (async () => {
      try {
        const result = await touch();
        if (id !== generation) return;
        if (result?.state !== 'ready') { reset(); expire(); return; }
        apply(result);
      } catch (error) {
        if (id===generation && (error.status===401 || error.status===403)) { reset(); expire(); }
      } finally {
        if (id===generation) pending = undefined;
      }
    })();
    pending = update;
  }

  for (const type of activityEvents) window.addEventListener(type,activity,{capture:true,passive:true});
  document.addEventListener('visibilitychange',checkDeadline);
  window.addEventListener('focus',checkDeadline);
  return {start,reset};
};

window.createPrasSessionAudit = ({rpc,feedback}) => {
  const $ = selector => document.querySelector(selector);
  const panel = $('#pras-session-audit');
  const list = $('#pras-audit-list');
  const previous = $('#pras-audit-prev');
  const next = $('#pras-audit-next');
  const status = '#pras-audit-feedback';
  const clock = new Intl.DateTimeFormat('en-GB',{timeZone:'Asia/Riyadh',dateStyle:'medium',timeStyle:'short'});
  const labels = {active:'Active',signed_out:'Signed Out',auth_ended:'Authentication Ended',idle_expired:'Expired After Inactivity'};
  let page = 0, query = 0;

  function clear() {
    list.replaceChildren();
    previous.hidden = true;
    next.hidden = true;
  }

  function reset() {
    ++query;
    panel.hidden = true;
    panel.open = false;
    clear();
    feedback(status,'');
  }

  async function load(target = 0) {
    if (panel.hidden || !panel.open) return;
    const id = ++query;
    clear();
    feedback(status,'Loading PRAS sessions…');
    try {
      const rows = await rpc('session_audit',{p_page:target});
      if (id !== query || !panel.open) return;
      page = target;
      for (const item of rows.slice(0,25)) {
        const row = document.createElement('li');
        row.textContent = [item.display_name,'Opened ' + clock.format(new Date(item.opened_at)),
          'Last activity ' + clock.format(new Date(item.last_active_at)),labels[item.status]].join(' · ');
        list.append(row);
      }
      previous.hidden = target===0;
      next.hidden = rows.length<=25;
      feedback(status,rows.length ? '' : 'No PRAS sessions recorded within the retention period.');
    } catch (error) {
      if (id===query) feedback(status,error.message,true);
    }
  }

  function configure(isAdmin) {
    if (isAdmin) panel.hidden = false;
    else reset();
  }

  $('#pras-audit-refresh').onclick = () => load();
  previous.onclick = () => load(page-1);
  next.onclick = () => load(page+1);
  panel.addEventListener('toggle',() => { if (panel.open) void load(); });
  return {configure,reset};
};
