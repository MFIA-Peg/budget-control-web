/* Keyboard-, mouse- and touch-readable notes tied to a single supplier price. */
(() => {
  'use strict';

  const states = new WeakMap();
  const styles = `
.supplier-price-note-trigger{display:inline-flex;align-items:center;justify-content:center;gap:.25em;vertical-align:baseline;border:0;background:transparent;color:inherit;font:inherit;line-height:inherit;padding:0 .12em;margin:0;cursor:pointer}
.supplier-price-note-price{display:inline-flex;align-items:baseline;white-space:nowrap}
.supplier-price-note-star .supplier-price-note-indicator{color:#9b5c0b;border:0;font-size:.92em}
.supplier-price-note-trigger:focus-visible{outline:2px solid #1859a0;outline-offset:2px;border-radius:2px}
.supplier-price-note-indicator{display:inline-grid;place-items:center;box-sizing:border-box;width:1.2em;height:1.2em;border:1px solid currentColor;border-radius:50%;color:#1859a0;font:bold .78em/1 system-ui,sans-serif}
.supplier-price-note-tooltip{position:fixed;z-index:2147483647;box-sizing:border-box;margin:0;padding:.55rem .72rem;max-width:min(26rem,calc(100vw - 20px));max-height:calc(100vh - 20px);overflow:auto;border-radius:.45rem;background:#172c43;color:white;box-shadow:0 4px 14px #0004;font:.84rem/1.4 system-ui,sans-serif;text-align:start;white-space:pre-wrap;overflow-wrap:anywhere}
.supplier-price-note-tooltip[hidden]{display:none!important}
@media print{.supplier-price-note-tooltip,.supplier-price-note-indicator{display:none!important}}
`;

  function widgetState(doc) {
    if (states.has(doc)) return states.get(doc);
    const style = doc.createElement('style');
    style.textContent = styles;
    doc.head.append(style);

    const tooltip = doc.createElement('div');
    tooltip.id = 'supplier-price-note-tooltip';
    tooltip.className = 'supplier-price-note-tooltip';
    tooltip.setAttribute('role', 'tooltip');
    tooltip.setAttribute('dir', 'auto');
    tooltip.hidden = true;
    doc.body.append(tooltip);

    const win = doc.defaultView;
    let active = null, pinned = false, dismissTimer;

    function position() {
      if (!active) return;
      if (!active.isConnected) { close(); return; }
      const anchor = active.getBoundingClientRect();
      const box = tooltip.getBoundingClientRect();
      const width = doc.documentElement.clientWidth, height = doc.documentElement.clientHeight;
      if (anchor.bottom < 0 || anchor.top > height || anchor.right < 0 || anchor.left > width) {
        close();
        return;
      }
      const left = Math.min(Math.max(10, anchor.left), Math.max(10, width - box.width - 10));
      const above = anchor.top - box.height - 7;
      const top = above >= 10 ? above : Math.min(anchor.bottom + 7, Math.max(10, height - box.height - 10));
      tooltip.style.left = left + 'px';
      tooltip.style.top = top + 'px';
    }

    function close() {
      win.clearTimeout(dismissTimer);
      if (active) {
        active.removeAttribute('aria-describedby');
        if (active.hasAttribute('aria-expanded')) active.setAttribute('aria-expanded','false');
      }
      active = null;
      pinned = false;
      tooltip.hidden = true;
      tooltip.textContent = '';
    }

    function show(button, note) {
      win.clearTimeout(dismissTimer);
      if (button === active) return;
      close();
      active = button;
      // A fixed element outside a modal cannot paint over its native top layer.
      const host = button.closest('dialog[open]') || doc.body;
      if (tooltip.parentNode !== host) host.append(tooltip);
      tooltip.textContent = note;
      tooltip.hidden = false;
      button.setAttribute('aria-describedby', tooltip.id);
      if (button.hasAttribute('aria-expanded')) button.setAttribute('aria-expanded','true');
      position();
    }

    function leave(button) {
      win.clearTimeout(dismissTimer);
      dismissTimer = win.setTimeout(() => {
        if (active === button && !pinned && doc.activeElement !== button) close();
      }, 120);
    }

    tooltip.addEventListener('pointerenter', () => win.clearTimeout(dismissTimer));
    tooltip.addEventListener('pointerleave', () => { if (active) leave(active); });
    doc.addEventListener('keydown', event => {
      if (event.key === 'Escape' && active) {
        close();
        // Close the note before the surrounding dialog consumes Escape.
        event.preventDefault();
        event.stopPropagation();
      }
    }, true);
    doc.addEventListener('pointerdown', event => {
      if (active && !active.contains(event.target) && !tooltip.contains(event.target)) close();
    }, true);
    doc.addEventListener('close', event => { if (active && event.target.contains(active)) close(); }, true);
    win.addEventListener('resize', position);
    win.addEventListener('scroll', position, true);

    const state = {
      bind(button, note, clickOnly = false) {
        if (!clickOnly) {
          button.addEventListener('pointerenter', event => {
            if (event.pointerType !== 'touch' && (!pinned || button === active)) show(button, note);
          });
          button.addEventListener('pointerleave', () => leave(button));
          button.addEventListener('focus', () => show(button, note));
          button.addEventListener('blur', () => { if (active === button) close(); });
        } else {
          button.setAttribute('aria-expanded','false');
          button.setAttribute('aria-controls',tooltip.id);
        }
        button.addEventListener('click', event => {
          event.stopPropagation();
          if (active === button && pinned) close();
          else { show(button, note); if (active === button) pinned = true; }
        });
      }
    };
    states.set(doc, state);
    return state;
  }

  function noteButton(text, options = {}, priceText) {
    const note = String(text ?? '').trim();
    if (!note) return null;
    const button = document.createElement('button');
    button.type = 'button';
    button.className = 'supplier-price-note-trigger'+(options.indicator==='★'?' supplier-price-note-star':'');
    const label = options.label || 'Supplier price note';
    button.setAttribute('aria-label', priceText == null ? label : `${priceText} · ${label}`);
    const indicator = document.createElement('span');
    indicator.className = 'supplier-price-note-indicator';
    indicator.setAttribute('aria-hidden', 'true');
    indicator.textContent = options.indicator || 'i';
    button.append(indicator);
    widgetState(document).bind(button, note, options.clickOnly === true);
    return button;
  }

  globalThis.SupplierPriceNote = Object.freeze({
    create: noteButton,
    price(value, note, options) {
      const priceText = String(value ?? '');
      const star = noteButton(note, {indicator:'★',clickOnly:true,...options}, priceText);
      if (!star) return document.createTextNode(priceText);
      const group = document.createElement('span');
      group.className = 'supplier-price-note-price';
      group.append(document.createTextNode(priceText),star);
      return group;
    }
  });
})();
