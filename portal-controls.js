(() => {
  let controlId=0;
  function enhance(select) {
    if (select.dataset.portalDropdown || select.multiple || !HTMLElement.prototype.showPopover) return;
    select.dataset.portalDropdown='true';
    const wrapper=document.createElement('div');
    wrapper.className='portal-dropdown';
    const button=document.createElement('button');
    button.className='portal-dropdown__button';
    button.type='button';
    button.setAttribute('aria-haspopup','listbox');
    button.setAttribute('aria-expanded','false');
    const label=select.getAttribute('aria-label') || select.labels?.[0]?.firstChild?.textContent?.trim() || 'Select an option';
    const menu=document.createElement('div');
    menu.className='portal-dropdown__menu';
    menu.setAttribute('popover','auto');
    const search=document.createElement('input');
    search.className='portal-dropdown__search';
    search.type='search';
    search.autocomplete='off';
    search.placeholder='Search options';
    search.setAttribute('aria-label','Search '+label);
    const list=document.createElement('div');
    list.className='portal-dropdown__list';
    list.id='portal-dropdown-list-'+(++controlId);
    list.setAttribute('role','listbox');
    list.setAttribute('aria-label',label);
    button.setAttribute('aria-controls',list.id);
    menu.append(search,list);
    select.after(wrapper);
    wrapper.append(button,menu);
    select.classList.add('portal-dropdown-native');
    select.tabIndex=-1;
    // The native select is retained for form values, not for a second picker.
    // A click on its associated label otherwise invokes the native browser list.
    for(const fieldLabel of select.labels||[]){
      fieldLabel.addEventListener('click',event=>{
        if(event.target.closest('button,input,select,textarea,a,summary,[contenteditable]'))return;
        event.preventDefault();
        if(!button.disabled)button.focus({preventScroll:true});
      });
    }
    select.addEventListener('click',event=>event.preventDefault());
    function sync() {
      const value=select.selectedOptions[0]?.textContent?.trim() || 'Select';
      button.textContent=value;
      button.title=value;
      button.setAttribute('aria-label',label+': '+value);
      button.disabled=select.disabled;
    }
    function choose(option) {
      const changed=select.value!==option.value;
      select.value=option.value;
      sync();
      menu.hidePopover();
      button.focus();
      if (changed) {
        select.dispatchEvent(new Event('input',{bubbles:true}));
        select.dispatchEvent(new Event('change',{bubbles:true}));
      }
    }
    function renderOptions() {
      list.replaceChildren();
      const term=search.value.trim().toLowerCase();
      for (const option of select.options) {
        if (option.hidden || option.disabled || (select.required && !option.value) || !(option.text+' '+(option.dataset.searchAliases||'')).toLowerCase().includes(term)) continue;
        const item=document.createElement('button');
        item.type='button';item.className='portal-dropdown__option';item.textContent=option.text;
        item.setAttribute('role','option');item.setAttribute('aria-selected',String(option.selected));
        item.onclick=()=>choose(option);
        list.append(item);
      }
      const typed=search.value.trim().replace(/\s+/gu,' ');
      const canonical=value=>String(value).trim().replace(/\s+/gu,' ').toLowerCase();
      if(select.dataset.createMasterLabel&&typed&&![...select.options].some(option=>option.value&&canonical(option.text)===canonical(typed))){
        const add=document.createElement('button');add.type='button';add.className='portal-dropdown__option';
        add.setAttribute('role','option');add.textContent='Add “'+typed+'” to '+select.dataset.createMasterLabel;
        add.onclick=()=>{
          menu.hidePopover();button.focus();
          select.dispatchEvent(new CustomEvent('portal-create-master',{detail:{name:typed,trigger:button}}));
        };
        list.append(add);
      }
      if (!list.children.length) {
        const empty=document.createElement('p');
        empty.textContent='No matching options';
        list.append(empty);
      }
    }
    // Opt-in remote choices; all ordinary dropdowns retain their existing local behavior.
    let remoteVersion=0,remoteTimer;
    async function renderRemote(before=null){
      const source=select.portalRemoteSource;
      if(typeof source!=='function'){renderOptions();return;}
      const ticket=++remoteVersion,term=search.value.trim();list.replaceChildren();
      const loading=document.createElement('p');loading.textContent='Loading options…';list.append(loading);
      try{
        const result=await source(term,before);
        if(ticket!==remoteVersion||!menu.matches(':popover-open')||term!==search.value.trim())return;
        if(!Array.isArray(result?.options))throw Error('Invalid item search result');
        const prior=select.selectedOptions[0];const value=select.value;
        select.replaceChildren(new Option('Select an option',''),...result.options.map(x=>new Option(x.label,x.value)));
        if(value&&prior&&!Array.from(select.options).some(x=>x.value===value))select.append(new Option(prior.text,value));
        select.value=value;
        renderOptions();
        if(result.next){const more=document.createElement('button');more.type='button';more.className='portal-dropdown__option';more.textContent='Next page of matching options';more.onclick=()=>renderRemote(result.next);list.append(more);}
        else if(before){const first=document.createElement('button');first.type='button';first.className='portal-dropdown__option';first.textContent='First page';first.onclick=()=>renderRemote();list.append(first);}
      }catch(error){if(ticket===remoteVersion&&menu.matches(':popover-open')){list.replaceChildren();const note=document.createElement('p');note.textContent=error.message;list.append(note);}}
    }
    function open() {
      search.value='';
      search.hidden=false;
      if(typeof select.portalRemoteSource!=='function')renderOptions();
      const box=button.getBoundingClientRect();
      const width=Math.min(window.innerWidth-16,Math.max(box.width,225));
      const height=Math.min(280,Math.max(115,Math.max(window.innerHeight-box.bottom,box.top)-12));
      menu.style.width=width+'px';
      menu.style.maxHeight=height+'px';
      menu.style.left=Math.max(8,Math.min(box.left,window.innerWidth-width-8))+'px';
      menu.style.top=window.innerHeight-box.bottom>=height||box.top<height
        ? Math.min(box.bottom+4,window.innerHeight-height-6)+'px'
        : Math.max(6,box.top-height-4)+'px';
      menu.showPopover();
      if(typeof select.portalRemoteSource==='function')renderRemote();
      if (!search.hidden) search.focus();
      else (list.querySelector('[aria-selected="true"]') || list.querySelector('button'))?.focus();
    }
    button.onclick=()=>menu.matches(':popover-open') ? menu.hidePopover() : open();
    button.addEventListener('keydown',event=>{
      if (event.key==='ArrowDown' && !menu.matches(':popover-open')){event.preventDefault();open();}
    });
    menu.addEventListener('toggle',()=>{const open=menu.matches(':popover-open');button.setAttribute('aria-expanded',String(open));if(!open){++remoteVersion;clearTimeout(remoteTimer);}});
    menu.addEventListener('keydown',event=>{
      if (event.key==='Escape') {
        event.preventDefault();event.stopPropagation();menu.hidePopover();button.focus();return;
      }
      if (!['ArrowDown','ArrowUp','Home','End'].includes(event.key)) return;
      if (event.target===search&&['Home','End'].includes(event.key)) return;
      const options=[...list.querySelectorAll('button')];
      if (!options.length) return;
      event.preventDefault();
      const index=options.indexOf(document.activeElement);
      if (event.key==='Home') options[0].focus();
      else if (event.key==='End') options.at(-1).focus();
      else options[Math.max(0,Math.min(options.length-1,index+(event.key==='ArrowDown'?1:-1)))].focus();
    });
    search.oninput=()=>{if(typeof select.portalRemoteSource==='function'){clearTimeout(remoteTimer);++remoteVersion;list.replaceChildren();remoteTimer=setTimeout(()=>renderRemote(),300);}else renderOptions();};
    search.addEventListener('keydown',event=>{
      if(event.key!=='Enter')return;
      event.preventDefault();
      list.querySelector('button')?.click();
    });
    select.addEventListener('change',sync);
    select.addEventListener('invalid',event=>{event.preventDefault();button.focus();open();});
    select.addEventListener('focus',()=>button.focus());
    new MutationObserver(sync).observe(select,{childList:true,subtree:true,attributes:true,attributeFilter:['disabled','selected','hidden']});
    sync();
  }
  window.enhancePortalDropdowns=(root)=>root.querySelectorAll('select:not([multiple]):not([hidden])').forEach(enhance);
})();
