(() => {
  'use strict';

  const api = 'https://intacxurcibujhozrxoq.supabase.co';
  const key = 'sb_publishable_UQW6bMoj2TKdphp7bU9ldw_QzULlU4D';
  const sessionKey = 'budget-v2-session';
  const status = document.querySelector('#access-status');
  const workspace = document.querySelector('#payments-workspace');
  const signOut = document.querySelector('#sign-out');
  let checkId = 0;

  function storedSession() {
    try {
      return JSON.parse(sessionStorage.getItem(sessionKey));
    } catch {
      return null;
    }
  }

  function post(path, data, token) {
    const headers = { apikey: key, 'Content-Type': 'application/json' };
    if (token) headers.Authorization = 'Bearer ' + token;
    return fetch(api + path, {
      method: 'POST',
      cache: 'no-store',
      headers,
      body: JSON.stringify(data)
    });
  }

  async function checkAccess() {
    const id = ++checkId;
    workspace.hidden = true;
    status.hidden = false;
    status.textContent = 'Checking workspace access…';
    let session = storedSession();
    signOut.hidden = !session?.token;

    if (!session?.token) {
      status.textContent = 'Sign in from Workspace Home to continue.';
      return;
    }

    try {
      if (!(session.expires > Date.now() + 30000)) {
        if (!session.refresh) {
          status.textContent = 'Your session expired. Sign in again from Workspace Home.';
          return;
        }
        const refreshed = await post('/auth/v1/token?grant_type=refresh_token', { refresh_token: session.refresh });
        if (id !== checkId || storedSession()?.token !== session.token) return;
        if (refreshed.status === 400 || refreshed.status === 401 || refreshed.status === 403) {
          status.textContent = 'Your session expired. Sign in again from Workspace Home.';
          return;
        }
        if (!refreshed.ok) throw new Error('Session refresh failed');
        const tokens = await refreshed.json();
        if (id !== checkId || storedSession()?.token !== session.token) return;
        session = { token: tokens.access_token, refresh: tokens.refresh_token, expires: Date.now() + tokens.expires_in * 1000 };
        sessionStorage.setItem(sessionKey, JSON.stringify(session));
      }

      const response = await post('/rest/v1/rpc/budget_v2_pras_access', {}, session.token);
      if (id !== checkId || storedSession()?.token !== session.token) return;
      if (response.status === 401) {
        status.textContent = 'Your session expired. Sign in again from Workspace Home.';
        return;
      }
      if (!response.ok && response.status !== 403) throw new Error('Access check failed');
      const allowed = response.ok && (await response.json()) === true;
      if (id !== checkId || storedSession()?.token !== session.token) return;
      if (!allowed) {
        status.textContent = 'Your account does not have access to Payments Management.';
        return;
      }
      workspace.hidden = false;
      status.hidden = true;
    } catch {
      if (id === checkId) status.textContent = 'Could not verify access. Reload this page to try again.';
    }
  }

  signOut.onclick = () => {
    ++checkId;
    workspace.hidden = true;
    sessionStorage.removeItem(sessionKey);
    location.replace('./');
  };
  window.addEventListener('pagehide', () => {
    ++checkId;
    workspace.hidden = true;
  });
  window.addEventListener('pageshow', event => {
    if (event.persisted) void checkAccess();
  });
  void checkAccess();
})();
