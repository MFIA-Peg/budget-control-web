/* The original select remains the form value; the popup queries only scoped pages. */
let prasProjectPickerCount=0;
window.createPrasPagedProjectPicker = ({select,rpc,kind,language,source,onChoose})=>{
  const make=(tag,cls)=>{const e=document.createElement(tag);if(cls)e.className=cls;return e;};
  const wrapper=make('div','portal-dropdown');
  const button=make('button','portal-dropdown__button');button.type='button';
  button.setAttribute('aria-haspopup','listbox');button.setAttribute('aria-expanded','false');
  const menu=make('div','portal-dropdown__menu');
  const popup=typeof menu.showPopover==='function';if(popup)menu.setAttribute('popover','auto');else menu.hidden=true;
  const search=make('input','portal-dropdown__search');search.type='search';search.autocomplete='off';search.maxLength=150;
  const list=make('div','portal-dropdown__list');list.setAttribute('role','listbox');
  const label=()=>select.labels?.[0]?.querySelector('span')?.textContent?.trim()||'Project';
  list.id='pras-project-options-'+kind+'-'+(++prasProjectPickerCount);button.setAttribute('aria-controls',list.id);
  menu.append(search,list);wrapper.append(button,menu);select.after(wrapper);
  select.classList.add('portal-dropdown-native');select.tabIndex=-1;
  let scope=null,version=0,timer,placeholder='',scopeKey='';
  const words=()=>language()==='ar'?{search:'ابحث عن المشروع',more:'الصفحة التالية',first:'الصفحة الأولى',none:'لا توجد مشاريع مطابقة',loading:'جارٍ التحميل…'}
    :{search:'Search projects',more:'Next page of matching projects',first:'First page',none:'No matching projects',loading:'Loading projects…'};
  const opened=()=>popup?menu.matches(':popover-open'):!menu.hidden;
  function close(){
    ++version;clearTimeout(timer);
    if(opened()){if(popup)menu.hidePopover();else menu.hidden=true;}
    button.setAttribute('aria-expanded','false');list.replaceChildren();
  }
  function update(){
    button.disabled=select.disabled;button.textContent=select.selectedOptions[0]?.textContent||placeholder;
    button.setAttribute('aria-label',label()+': '+button.textContent);
    search.placeholder=words().search;search.setAttribute('aria-label',words().search);
  }
  function restore(row){
    select.replaceChildren(new Option(placeholder,''),...(row?.id?[new Option(row.name,row.id)]:[]));
    select.value=String(row?.id??'');update();
  }
  function choose(row){
    const changed=select.value!==String(row.id);
    restore(row);close();button.focus();onChoose?.(row);
    if(changed||onChoose)select.dispatchEvent(new Event('change',{bubbles:true}));
  }
  function option(row){
    const e=make('button','portal-dropdown__option');e.type='button';e.textContent=row.name;
    e.setAttribute('role','option');e.setAttribute('aria-selected',String(select.value===String(row.id)));e.onclick=()=>choose(row);return e;
  }
  function note(text){const node=make('p');node.textContent=text;list.append(node);}
  async function fetchPage(cursor=null){
    if(!scope||!opened())return;
    const ticket=++version,expected=scopeKey,term=search.value.trim();
    list.replaceChildren();note(words().loading);
    try{
      const result=source ? await source(scope,term,cursor) : await rpc('native_project_choices_page',{p_company:scope.company,p_department:scope.department,
        p_kind:kind,p_search:term,p_after_name:cursor?.name??null,p_after_id:cursor?.id??null,p_limit:50});
      if(ticket!==version||expected!==scopeKey||!opened()||term!==search.value.trim())return;
      if(!Array.isArray(result?.rows))throw Error('Invalid project choice result');
      list.replaceChildren();
      if(!select.required&&!term&&!cursor)list.append(option({id:'',name:placeholder}));
      for(const row of result.rows)list.append(option(row));
      if(!result.rows.length)note(words().none);
      const navigation=(text,action)=>{const b=make('button','portal-dropdown__option');b.type='button';b.textContent=text;b.onclick=action;list.append(b);};
      if(result.next)navigation(words().more,()=>void fetchPage(result.next));
      if(cursor)navigation(words().first,()=>void fetchPage());
    }catch(error){if(ticket===version&&expected===scopeKey&&opened()){list.replaceChildren();note(error.message);}}
  }
  function open(){
    if(!scope||select.disabled)return;
    search.value='';const box=button.getBoundingClientRect();
    menu.style.width=Math.min(window.innerWidth-16,Math.max(box.width,250))+'px';
    if(popup){
      menu.style.maxHeight='260px';menu.style.left=Math.max(8,Math.min(box.left,window.innerWidth-258))+'px';
      menu.style.top=Math.max(8,Math.min(box.bottom+3,window.innerHeight-268))+'px';menu.showPopover();
    }else{
      menu.style.position='absolute';menu.style.zIndex='100';menu.style.maxHeight='260px';menu.style.overflow='auto';
      menu.style.background='#fff';menu.style.border='1px solid #bac9da';menu.hidden=false;
    }
    button.setAttribute('aria-expanded','true');void fetchPage();search.focus();
  }
  button.onclick=()=>opened()?close():open();
  button.onkeydown=e=>{if(e.key==='ArrowDown'&&!opened()){e.preventDefault();open();}};
  if(popup)menu.addEventListener('toggle',()=>{if(!opened()){++version;clearTimeout(timer);button.setAttribute('aria-expanded','false');}});
  else document.addEventListener('pointerdown',e=>{if(opened()&&!wrapper.contains(e.target))close();});
  search.oninput=()=>{++version;clearTimeout(timer);list.replaceChildren();timer=setTimeout(()=>void fetchPage(),250);};
  menu.addEventListener('keydown',e=>{
    if(e.key==='Escape'){e.preventDefault();close();button.focus();return;}
    if(!['ArrowDown','ArrowUp','Enter'].includes(e.key)||e.key==='Enter'&&e.target!==search)return;
    e.preventDefault();const options=[...list.querySelectorAll('button[role=option]')];if(!options.length)return;
    if(e.key==='Enter'){options[0].click();return;}
    const i=options.indexOf(document.activeElement);options[Math.max(0,Math.min(options.length-1,i+(e.key==='ArrowDown'?1:-1)))].focus();
  });
  select.addEventListener('invalid',e=>{e.preventDefault();button.focus();open();});
  select.addEventListener('change',update);
  new MutationObserver(update).observe(select,{attributes:true,attributeFilter:['disabled']});
  // No stale option can remain after its company/department or workflow scope changes.
  function configure(next,emptyLabel,disabled=false,force=false){
    placeholder=emptyLabel;const key=next?(next.key??next.company+'/'+next.department):'';
    if(force||key!==scopeKey){close();select.replaceChildren(new Option(placeholder,''));}
    else if(select.options[0])select.options[0].textContent=placeholder;
    scopeKey=key;scope=next;select.disabled=disabled||!scope;update();
  }
  return {configure,close,restore};
};
