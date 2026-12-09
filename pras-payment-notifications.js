window.createPrasPaymentNotifications = ({ rpc, feedback }) => {
  const $ = selector => document.querySelector(selector);
  const panel = $('#payment-notifications');
  const list = $('#payment-notification-items');
  const count = $('#payment-notification-count');
  const refresh = $('#payment-notification-refresh');
  const newer = $('#payment-notification-prev');
  const older = $('#payment-notification-next');
  const status = '#payment-notification-feedback';
  const pageSize = 20;
  const dateTime = new Intl.DateTimeFormat('en-GB', { timeZone:'Asia/Riyadh', dateStyle:'medium', timeStyle:'short' });
  let timer;
  let version = 0;
  let request = 0;
  let page = [null];
  let next;
  let loading = false;

  function showCount(unread) {
    count.textContent = unread > 0 ? '(' + (unread >= 100 ? '99+' : unread) + ' unread)' : '';
  }

  function render(item) {
    const row = document.createElement('li');
    row.textContent = [item.reference,item.title,dateTime.format(new Date(item.recorded_at)),item.unread ? 'Unread' : 'Read'].join(' · ');
    if (item.unread) {
      const button = document.createElement('button');
      button.type = 'button';
      button.textContent = 'Mark as Read';
      button.onclick = async () => {
        const current = version;
        button.disabled = true;
        try {
          await rpc('read_payment_notification',{p_event:item.id});
          if (current === version && panel.open) await load(page);
        } catch (error) {
          if (current === version && panel.open) feedback(status,error.message,true);
        } finally {
          button.disabled = false;
        }
      };
      row.append(' ',button);
    }
    return row;
  }

  async function load(target, countOnly = false) {
    const id = ++request;
    if (!countOnly) {
      loading = true;
      refresh.disabled = true;
      newer.disabled = true;
      older.disabled = true;
      feedback(status,'Loading payment notifications…');
    }
    try {
      const data = await rpc('payment_notifications',{p_before:target.at(-1),p_count_only:countOnly});
      if (id !== request) return;
      showCount(data.unread);
      if (countOnly) return;
      page = target;
      const items = data.items.slice(0,pageSize);
      next = data.items.length > pageSize ? items.at(-1).id : null;
      list.replaceChildren(...items.map(render));
      newer.hidden = page.length === 1;
      older.hidden = next === null;
      feedback(status,items.length ? '' : 'No payment notifications.');
    } catch (error) {
      if (id === request && !countOnly) feedback(status,error.message,true);
    } finally {
      if (id === request && !countOnly) {
        loading = false;
        refresh.disabled = false;
        newer.disabled = false;
        older.disabled = false;
      }
    }
  }

  function start() {
    if (timer !== undefined) return;
    void load([null],!panel.open);
    timer = setInterval(() => {
      if (!document.hidden && !panel.open && !loading) void load([null],true);
    },60000);
  }

  function reset() {
    ++version;
    ++request;
    clearInterval(timer);
    timer = undefined;
    loading = false;
    panel.open = false;
    list.replaceChildren();
    showCount(0);
    page = [null];
    next = null;
    newer.hidden = true;
    older.hidden = true;
    refresh.disabled = false;
    feedback(status,'');
  }

  panel.addEventListener('toggle',() => { if (timer !== undefined && panel.open) void load([null]); });
  refresh.onclick = () => load([null]);
  newer.onclick = () => load(page.slice(0,-1));
  older.onclick = () => load([...page,next]);
  return {start,reset};
};
