const PORTALS = {
  budget: 'Project Budgeting',
  pricing: 'Supplier Pricing',
  pras: 'Payments Management'
};
const PERMISSIONS = {
  add: 'Add', edit: 'Edit', delete: 'Delete', initial_approval: 'Initial approval',
  final_approval: 'Final approval', view: 'View', print: 'Print', excel_export: 'Export to Excel'
};

function element(parent, tag, text) {
  const node = document.createElement(tag);
  if (text) node.textContent = text;
  parent.append(node);
  return node;
}

function checkbox(parent, name, checked) {
  const label = element(parent, 'label');
  const input = element(label, 'input');
  input.type = 'checkbox';
  input.checked = checked;
  label.append(' ' + name);
  return input;
}

// The checkbox is a sibling of the disclosure, so its click cannot toggle the arrow.
function branch(parent, title, selected) {
  const row = element(parent, 'div');
  row.style.marginInlineStart = '1rem';
  const input = checkbox(row, title, selected);
  const details = element(row, 'details');
  element(details, 'summary', 'Details · ' + title);
  details.open = selected;
  return {input, children: details};
}

export function serializeTree(departments) {
  return departments.filter(({input})=>input.checked).map(department=>({
    id: department.id,
    portals: department.portals.filter(({input})=>input.checked).map(portal=>({
      id: portal.id,
      roles: portal.roles.filter(({input})=>input.checked).map(role=>({
        id: role.id,
        permissions: role.permissions.filter(({input})=>input.checked).map(permission=>permission.id)
      }))
    }))
  }));
}

export async function openCentralAssignments({user, departments, rpc}) {
  const dialog = element(document.body, 'dialog');
  const form = element(dialog, 'form');
  const heading = element(form, 'h2', user.username || user.display_name || user.email);
  heading.id = 'central-assignment-heading';
  dialog.setAttribute('aria-labelledby', heading.id);
  const status = element(form, 'p', 'Loading assignments…');
  status.setAttribute('role','status');
  const content = element(form, 'div');
  const save = element(form, 'button', 'Save assignments');
  const close = element(form, 'button', 'Close');
  save.disabled = true;
  close.type = 'button';
  close.onclick = ()=>dialog.close();
  dialog.addEventListener('close',()=>dialog.remove(),{once:true});
  dialog.addEventListener('cancel',event=>{if(close.disabled)event.preventDefault();});
  dialog.showModal();
  let data;
  try {
    data = await rpc('workspace_acl_read',{p_user:user.user_id});
  } catch (error) {
    status.textContent = error.message;
    return;
  }
  if (!dialog.open) return;
  const fields = departments.map(department=>{
    const id = String(department.department_id);
    const saved = data.tree.find(item=>item.id===id);
    const scope = branch(content,department.department_name,!!saved);
    const portals = Object.entries(PORTALS).map(([portalId,label])=>{
      const savedPortal = saved?.portals.find(item=>item.id===portalId);
      const portal = branch(scope.children,label,!!savedPortal);
      const roles = data.roles.filter(role=>role.portal===portalId).map(entry=>{
        const savedRole = savedPortal?.roles.find(item=>item.id===entry.role);
        const role = branch(portal.children,entry.label,!!savedRole);
        const permissions = entry.permissions.map(id=>({
          id,input:checkbox(role.children,PERMISSIONS[id]||id,savedRole?.permissions.includes(id)??false)
        }));
        return {id:entry.role,...role,permissions};
      });
      return {id:portalId,...portal,roles};
    });
    return {id,...scope,portals};
  });
  function sync() {
    for(const department of fields)for(const portal of department.portals){
      portal.input.disabled = !department.input.checked;
      for(const role of portal.roles){
        role.input.disabled = portal.input.disabled || !portal.input.checked;
        for(const permission of role.permissions)permission.input.disabled = role.input.disabled || !role.input.checked;
      }
    }
  }
  sync();
  save.disabled = false;
  status.textContent = '';
  content.addEventListener('change',sync);
  form.onsubmit = async event=>{
    event.preventDefault();
    if(save.disabled)return;
    save.disabled = close.disabled = true;
    content.inert = true;
    status.textContent = 'Saving assignments…';
    try {
      data.revision = await rpc('workspace_acl_save',{
        p_user:user.user_id,p_revision:data.revision,p_tree:serializeTree(fields)
      });
      dialog.close();
    } catch (error) {
      status.textContent = error.message;
    } finally {
      content.inert = false;
      save.disabled = close.disabled = false;
    }
  };
}
