import "jsr:@supabase/functions-js/edge-runtime.d.ts";

const url = Deno.env.get("SUPABASE_URL")!;
const anonKey = Deno.env.get("SUPABASE_ANON_KEY") ?? Deno.env.get("SUPABASE_PUBLISHABLE_KEY")!;
const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Content-Type": "application/json",
};
const reply = (status: number, body: Record<string, unknown>) =>
  new Response(JSON.stringify(body), { status, headers: cors });
const message = async (response: Response) => {
  try { const body = await response.json(); return body?.msg ?? body?.message ?? "Request failed"; }
  catch { return "Request failed"; }
};

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return reply(405, { error: "POST required" });

  const authorization = req.headers.get("Authorization") ?? "";
  if (!authorization.startsWith("Bearer ")) return reply(401, { error: "Sign in required" });

  try {
    const callerResponse = await fetch(url + "/auth/v1/user", {
      headers: { apikey: anonKey, Authorization: authorization },
    });
    if (!callerResponse.ok) return reply(401, { error: "Sign in again before managing users" });
    const caller = await callerResponse.json();

    const managerResponse = await fetch(url + "/rest/v1/rpc/budget_v2_can_manage_users", {
      method: "POST",
      headers: { apikey: anonKey, Authorization: authorization, "Content-Type": "application/json" },
      body: "{}",
    });
    if (!managerResponse.ok || await managerResponse.json() !== true) {
      return reply(403, { error: "Finance manager or system administrator permission required" });
    }

    const payload = await req.json();
    const action = payload?.action;
    const adminHeaders = { apikey: serviceKey, Authorization: "Bearer " + serviceKey, "Content-Type": "application/json" };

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
      const membersResponse = await fetch(url + "/rest/v1/rpc/budget_v2_members", {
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
      const savedEmail = target.email?.toLowerCase();
      if (email === savedEmail) return reply(200, { success: true, user_id: userId, email });
      if (currentEmail !== savedEmail) {
        return reply(409, { error: "This user's email changed. Reload the list and try again." });
      }

      const updated = await fetch(url + "/auth/v1/admin/users/" + encodeURIComponent(userId), {
        method: "PUT",
        headers: adminHeaders,
        body: JSON.stringify({ email, email_confirm: true }),
      });
      if (!updated.ok) return reply(updated.status < 500 ? 400 : 502, { error: await message(updated) });
      return reply(200, { success: true, user_id: userId, email });
    }

    const password = typeof payload?.password === "string" ? payload.password : "";
    if (password.length < 8 || password.length > 128) {
      return reply(400, { error: "Password must contain between 8 and 128 characters" });
    }

    if (action === "create") {
      const username = typeof payload?.username === "string" ? payload.username.trim() : "";
      const email = typeof payload?.email === "string" ? payload.email.trim().toLowerCase() : "";
      if (!/^[\p{L}\p{N}._-]{3,60}$/u.test(username)) return reply(400, { error: "Username must be 3–60 letters, numbers, dots, underscores, or hyphens" });
      if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) return reply(400, { error: "Enter a valid email address" });

      const created = await fetch(url + "/auth/v1/admin/users", {
        method: "POST", headers: adminHeaders,
        body: JSON.stringify({ email, password, email_confirm: true, user_metadata: { username, display_name: username } }),
      });
      if (!created.ok) return reply(400, { error: await message(created) });
      const account = await created.json();

      const provisioned = await fetch(url + "/rest/v1/rpc/budget_v2_provision_auth_member", {
        method: "POST", headers: adminHeaders,
        body: JSON.stringify({ p_user_id: account.id, p_username: username }),
      });
      if (!provisioned.ok) {
        await fetch(url + "/auth/v1/admin/users/" + encodeURIComponent(account.id), { method: "DELETE", headers: adminHeaders });
        return reply(400, { error: await message(provisioned) });
      }
      return reply(200, { success: true, user_id: account.id, email, username, created_by: caller.id });
    }

    if (action === "reset_password") {
      const userId = typeof payload?.user_id === "string" ? payload.user_id : "";
      if (!/^[0-9a-f]{8}-[0-9a-f-]{27}$/i.test(userId)) return reply(400, { error: "Select a valid user" });
      const updated = await fetch(url + "/auth/v1/admin/users/" + encodeURIComponent(userId), {
        method: "PUT", headers: adminHeaders, body: JSON.stringify({ password }),
      });
      if (!updated.ok) return reply(400, { error: await message(updated) });
      return reply(200, { success: true, user_id: userId });
    }

    return reply(400, { error: "Unsupported user administration action" });
  } catch (_error) {
    return reply(500, { error: "User administration failed. Please check the input and try again." });
  }
});