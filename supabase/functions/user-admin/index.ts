import "jsr:@supabase/functions-js/edge-runtime.d.ts";

const url = Deno.env.get("SUPABASE_URL")!;
const anonKey = Deno.env.get("SUPABASE_ANON_KEY") ?? Deno.env.get("SUPABASE_PUBLISHABLE_KEY")!;
const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;

const requestUpstream = (endpoint: string, options: RequestInit) =>
  fetch(endpoint, { ...options, signal: AbortSignal.timeout(8000) });

const allowedOrigins = new Set([
  "https://mfia-peg.github.io",
  ...(Deno.env.get("USER_ADMIN_ALLOWED_ORIGINS") ?? "").split(",").map(origin => origin.trim()).filter(Boolean),
]);
const maxRequestBytes = 16 * 1024;

async function readPayload(request: Request): Promise<Record<string, unknown> | null> {
  if (!request.body) return null;
  const reader = request.body.getReader();
  const bytes = new Uint8Array(maxRequestBytes);
  let length = 0;
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      if (value.byteLength > maxRequestBytes - length) {
        await reader.cancel().catch(() => undefined);
        return null;
      }
      bytes.set(value, length);
      length += value.byteLength;
    }
    const parsed = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(bytes.subarray(0, length)));
    return parsed && typeof parsed === "object" && !Array.isArray(parsed) ? parsed : null;
  } catch {
    return null;
  } finally {
    reader.releaseLock();
  }
}
const message = async (response: Response) => {
  try { const body = await response.json(); return body?.msg ?? body?.message ?? "Request failed"; }
  catch { return "Request failed"; }
};

const flag = "workspace_first_login_pending";
const generationKey = "workspace_first_login_generation";
const pendingMetadata = () => ({ [flag]: true, [generationKey]: crypto.randomUUID() });
const firstLoginRPC = "/rest/v1/rpc/budget_v2_complete_first_login";
const temporaryAlphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789!@#$%&*?";
const temporaryPasswordLength = 8;
const temporaryPassword = () => {
  // Reject biased byte values and strings missing any of the four character classes.
  const limit = Math.floor(256 / temporaryAlphabet.length) * temporaryAlphabet.length;
  const bytes = new Uint8Array(32);
  let candidate = "";
  for (;;) {
    for (const byte of crypto.getRandomValues(bytes)) {
      if (byte >= limit) continue;
      candidate += temporaryAlphabet[byte % temporaryAlphabet.length];
      if (candidate.length !== temporaryPasswordLength) continue;
      if (/[A-Z]/.test(candidate) && /[a-z]/.test(candidate) &&
          /[0-9]/.test(candidate) && /[!@#$%&*?]/.test(candidate)) return candidate;
      candidate = "";
    }
  }
};
const validPassword = (value: unknown): value is string =>
  typeof value === "string" && value.length >= 12 && new TextEncoder().encode(value).length <= 72;
const validUserId = (value: string) => /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i.test(value);

Deno.serve(async (req: Request) => {
  const origin = req.headers.get("Origin");
  const headers = new Headers({
    "Access-Control-Allow-Headers": "authorization, apikey, content-type",
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    "Content-Type": "application/json",
    "Cache-Control": "no-store",
    "Vary": "Origin",
  });
  const reply = (status: number, body: Record<string, unknown>) =>
    new Response(JSON.stringify(body), { status, headers });
  if (origin) {
    if (!allowedOrigins.has(origin)) return reply(403, { error: "Origin not allowed" });
    headers.set("Access-Control-Allow-Origin", origin);
  }
  if (req.method === "OPTIONS") return new Response(null, { status: 204, headers });
  if (req.method !== "POST") return reply(405, { error: "POST required" });

  const authorization = req.headers.get("Authorization") ?? "";
  if (!authorization.startsWith("Bearer ")) return reply(401, { error: "Sign in required" });
  if (!url || !anonKey || !serviceKey) return reply(503, { error: "User administration is unavailable." });
  const declaredLength = Number(req.headers.get("Content-Length"));
  if (declaredLength > maxRequestBytes) return reply(413, { error: "Request is too large." });

  try {
    const callerResponse = await requestUpstream(url + "/auth/v1/user", {
      headers: { apikey: anonKey, Authorization: authorization },
    });
    if (!callerResponse.ok) return reply(401, { error: "Sign in again before managing users" });
    const caller = await callerResponse.json();

    const payload = await readPayload(req);
    if (!payload) return reply(400, { error: "Send a valid JSON object no larger than 16 KB." });
    const action = payload.action;
    const adminHeaders = { apikey: serviceKey, Authorization: "Bearer " + serviceKey, "Content-Type": "application/json" };
    if (action === "complete_first_login") {
      const generation = caller.app_metadata?.[generationKey];
      if (caller.app_metadata?.[flag] !== true || typeof generation !== "string" || !validUserId(generation))
        return reply(409, { error: "This account does not require first sign-in setup. Sign in again." });
      const current = payload?.current_password;
      const next = payload?.new_password;
      if (typeof current !== "string" || !current || new TextEncoder().encode(current).length > 72 ||
          !validPassword(next) || current === next)
        return reply(400, { error: "Choose a different password with at least 12 characters and at most 72 UTF-8 bytes." });

      // The caller bearer was validated by Auth's /user before reading these claims.
      const preserveSession = payload?.continue_session === true;
      if (preserveSession) {
        let verifiedTotp = false;
        try {
          const encoded = authorization.slice(7).split(".")[1].replace(/-/g, "+").replace(/_/g, "/");
          const claims = JSON.parse(atob(encoded));
          verifiedTotp = claims.aal === "aal2" && typeof claims.session_id === "string" &&
            Array.isArray(claims.amr) && claims.amr.some((entry: { method?: string }) =>
              entry?.method === "totp" || entry?.method === "mfa/totp");
        } catch { /* No valid assurance claim. */ }
        if (!verifiedTotp) return reply(403, { error: "Verify your sign-in before setting the new password." });
      }

      // Supabase's current_password field is enforced only for projects that enable
      // its associated Auth setting. Always verify the current password explicitly.
      const signedIn = await requestUpstream(url + "/auth/v1/token?grant_type=password", {
        method: "POST", headers: { apikey: anonKey, "Content-Type": "application/json" },
        body: JSON.stringify({ email: caller.email, password: current }),
      });
      if (!signedIn.ok) return reply(signedIn.status === 429 ? 429 : 400, {
        error: signedIn.status === 429 ? "Too many attempts. Wait and try again." : "Could not verify your current password. Sign in again.",
      });
      const verified = await signedIn.json();
      if (!verified.access_token) return reply(502, { error: "Could not verify your account." });
      const authHeaders = { apikey: anonKey, Authorization: "Bearer " + verified.access_token, "Content-Type": "application/json" };
      let revoked = false, changedPassword = false;
      const retry = () => reply(409, {
        error: "Your password changed, but setup could not finish. Sign in with your new password and try again.",
        password_changed: true,
      });
      try {
        if (verified.user?.id !== caller.id || verified.user?.app_metadata?.[flag] !== true ||
            verified.user?.app_metadata?.[generationKey] !== generation)
          return reply(409, { error: "Your account setup changed. Sign in again." });
        const updated = await requestUpstream(url + "/auth/v1/user", {
          method: "PUT", headers: { apikey: anonKey, Authorization: authorization, "Content-Type": "application/json" },
          body: JSON.stringify({ password: next, current_password: current }),
        });
        if (!updated.ok) return reply(updated.status >= 500 ? 502 : 400, { error: await message(updated) });
        changedPassword = true;
        // Revoke sessions obtained with the temporary password before removing the database gate.
        // Retain only the current AAL2 session when continuing the verified sign-in.
        const logout = await requestUpstream(url + "/auth/v1/logout?scope=" + (preserveSession ? "others" : "global"), {
          method: "POST",
          headers: preserveSession ? { apikey: anonKey, Authorization: authorization } : authHeaders,
        });
        if (!logout.ok) return retry();
        revoked = true;
        const completed = await requestUpstream(url + firstLoginRPC, {
          method: "POST", headers: adminHeaders,
          body: JSON.stringify({ p_user_id: caller.id, p_generation: generation }),
        });
        if (!completed.ok || await completed.json() !== true) return retry();
      } catch {
        return changedPassword ? retry() : reply(502, { error: "Could not set your password. Try again." });
      } finally {
        if (!revoked) await requestUpstream(url + "/auth/v1/logout?scope=local", { method: "POST", headers: authHeaders }).catch(() => undefined);
      }
      return reply(200, { success: true, session_preserved: preserveSession });
    }

    const managerResponse = await requestUpstream(url + "/rest/v1/rpc/budget_v2_can_manage_users", {
      method: "POST",
      headers: { apikey: anonKey, Authorization: authorization, "Content-Type": "application/json" },
      body: "{}",
    });
    if (!managerResponse.ok || await managerResponse.json() !== true) {
      return reply(403, { error: "System Administrator permission required" });
    }

    if (action === "change_email") {
      const userId = typeof payload?.user_id === "string" ? payload.user_id : "";
      const currentEmail = typeof payload?.current_email === "string" ? payload.current_email.trim().toLowerCase() : "";
      const email = typeof payload?.email === "string" ? payload.email.trim().toLowerCase() : "";
      if (!/^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i.test(userId)) {
        return reply(400, { error: "Select a valid user" });
      }
      if (email.length > 254 || !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) {
        return reply(400, { error: "Enter a valid email address" });
      }
      const membersResponse = await requestUpstream(url + "/rest/v1/rpc/budget_v2_members", {
        method: "POST",
        headers: { apikey: anonKey, Authorization: authorization, "Content-Type": "application/json" },
        body: "{}",
      });
      if (!membersResponse.ok) return reply(502, { error: "Could not verify user administration access. Try again." });
      const members: Array<{user_id: string; email: string; active: boolean; system_admin: boolean}> =
        await membersResponse.json();
      if (!members.some(member => member.user_id === caller.id && member.active && member.system_admin)) {
        return reply(403, { error: "System Administrator permission required" });
      }
      const target = members.find(member => member.user_id === userId);
      if (!target) return reply(404, { error: "This user is no longer in the user list" });
      if (target.system_admin && caller.id !== userId) return reply(403, { error: "Only the System Administrator can change their own login email." });
      const savedEmail = target.email?.toLowerCase();
      if (email === savedEmail) return reply(200, { success: true, user_id: userId, email });
      if (currentEmail !== savedEmail) {
        return reply(409, { error: "This user's email changed. Reload the list and try again." });
      }

      const updated = await requestUpstream(url + "/auth/v1/admin/users/" + encodeURIComponent(userId), {
        method: "PUT",
        headers: adminHeaders,
        body: JSON.stringify({ email, email_confirm: true }),
      });
      if (!updated.ok) return reply(updated.status < 500 ? 400 : 502, { error: await message(updated) });
      return reply(200, { success: true, user_id: userId, email });
    }

    if (action === "create") return reply(409, { error: "Reload User Administration before adding an account." });
    if (action === "create_with_temporary_password" || action === "create_profile_only") {
      const profileOnly = action === "create_profile_only";
      if (profileOnly && Object.keys(payload).some(key => !["action", "username", "email", "address", "company_id", "shared_department_id"].includes(key)))
        return reply(400, { error: "Enter employee profile details only." });
      const address = typeof payload.address === "string" ? payload.address.trim() : "";
      if (profileOnly && ((payload.address != null && typeof payload.address !== "string") || address.length > 500 || address.includes("\0")))
        return reply(400, { error: "Enter an address of at most 500 characters." });
      const companyId = typeof payload.company_id === "string" ? payload.company_id.trim() : "";
      const departmentId = typeof payload.shared_department_id === "string" ? payload.shared_department_id.trim() : "";
      const withOrganization = profileOnly && ("company_id" in payload || "shared_department_id" in payload);
      if (withOrganization && (!validUserId(companyId) || !/^[1-9][0-9]{0,17}$/.test(departmentId)))
        return reply(400, { error: "Select a company and department." });
      const password = temporaryPassword();
      const username = typeof payload?.username === "string" ? payload.username.trim() : "";
      const email = typeof payload?.email === "string" ? payload.email.trim().toLowerCase() : "";
      if (profileOnly ? (username.length < 3 || username.length > 60 || /[\p{Cc}]/u.test(username)) : !/^[\p{L}\p{N}._-]{3,60}$/u.test(username)) return reply(400, { error: profileOnly ? "Enter a name of 3–60 characters." : "Username must be 3–60 letters, numbers, dots, underscores, or hyphens" });
      if (email.length > 254 || !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) return reply(400, { error: "Enter a valid email address" });

      const created = await requestUpstream(url + "/auth/v1/admin/users", {
        method: "POST", headers: adminHeaders,
        body: JSON.stringify({ email, password, email_confirm: true, app_metadata: pendingMetadata(), user_metadata: { username, display_name: username } }),
      });
      if (!created.ok) return reply(400, { error: await message(created) });
      const account = await created.json();

      const reconciliationRequired = (step: string, status?: number) => {
        console.error("user-admin provisioning requires reconciliation", { userId: account.id, step, status });
        return reply(502, {
          error: "Account setup could not be confirmed. Contact a System Administrator before retrying.",
          reference: account.id,
        });
      };

      let provisioned: Response;
      try {
        provisioned = await requestUpstream(url + "/rest/v1/rpc/" + (withOrganization ? "budget_v2_provision_auth_profile_with_org" : profileOnly ? "budget_v2_provision_auth_profile" : "budget_v2_provision_auth_member"), {
          method: "POST", headers: adminHeaders,
          body: JSON.stringify({ p_user_id: account.id, p_username: username, ...(profileOnly ? { p_address: address || null } : {}), ...(withOrganization ? { p_company_id: companyId, p_shared_department_id: departmentId } : {}) }),
        });
      } catch {
        return reconciliationRequired("provision");
      }
      if (!provisioned.ok) {
        const error = await provisioned.json().catch(() => null);
        // Only a confirmed database rejection is safe to roll back.
        if (provisioned.status >= 500 || typeof error?.code !== "string" || !/^(22|23|28|42|P0)[A-Z0-9]{3}$/.test(error.code)) {
          return reconciliationRequired("provision", provisioned.status);
        }
        try {
          const cleanup = await requestUpstream(url + "/auth/v1/admin/users/" + encodeURIComponent(account.id), {
            method: "DELETE",
            headers: adminHeaders,
          });
          if (!cleanup.ok && cleanup.status !== 404) {
            return reconciliationRequired("rollback", cleanup.status);
          }
        } catch {
          return reconciliationRequired("rollback");
        }
        return reply(400, { error: error.message || "Membership could not be created." });
      }
      return reply(200, { success: true, user_id: account.id, email, username, temporary_password: password });
    }

    if (action === "reset_password")
      return reply(409, { error: "Reload User Administration before resetting a password." });

    if (action === "reset_with_temporary_password") {
      const userId = typeof payload?.user_id === "string" ? payload.user_id : "";
      if (!validUserId(userId)) return reply(400, { error: "Select a valid user" });
      const membersResponse = await requestUpstream(url + "/rest/v1/rpc/budget_v2_members", {
        method: "POST",
        headers: { apikey: anonKey, Authorization: authorization, "Content-Type": "application/json" },
        body: "{}",
      });
      if (!membersResponse.ok) return reply(502, { error: "Could not verify administrator and target accounts. Try again." });
      const members: Array<{user_id: string; active: boolean; system_admin: boolean}> = await membersResponse.json();
      if (!members.some(member => member.user_id === caller.id && member.active && member.system_admin))
        return reply(403, { error: "System Administrator permission required" });
      if (caller.id === userId) return reply(409, { error: "Use the account recovery process for your own password." });
      if (!members.some(member => member.user_id === userId && member.active && !member.system_admin))
        return reply(404, { error: "Select an active account from User Administration." });

      const password = temporaryPassword();
      const updated = await requestUpstream(url + "/auth/v1/admin/users/" + encodeURIComponent(userId), {
        method: "PUT",
        headers: adminHeaders,
        body: JSON.stringify({
          password,
          app_metadata: { ...pendingMetadata(), workspace_admin_reset_revoke: true },
        }),
      });
      if (!updated.ok) return reply(updated.status < 500 ? 400 : 502, { error: await message(updated) });
      return reply(200, { success: true, user_id: userId, temporary_password: password });
    }

    return reply(400, { error: "Unsupported user administration action" });
  } catch (error) {
    if (error instanceof DOMException && error.name === "TimeoutError") {
      return reply(504, { error: "User administration timed out. Try again later." });
    }
    return reply(500, { error: "User administration failed. Please check the input and try again." });
  }
});
