// Supabase Edge Function: homeo-manage-user (Homeo Guru, schema "homeo")
// Creates logins one level down (super_admin → reseller → admin → customer)
// and resets passwords for anyone below the caller.
import { createClient } from "npm:@supabase/supabase-js@2";

const DOMAIN = "users.homoeo.app"; // must match config.js
const CHILD: Record<string, string> = { super_admin: "reseller", reseller: "admin", admin: "customer" };
const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const reply = (status: number, body: unknown) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json" } });

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  try {
    const url = Deno.env.get("SUPABASE_URL")!;
    const auth = req.headers.get("Authorization") ?? "";
    const userClient = createClient(url, Deno.env.get("SUPABASE_ANON_KEY")!, { global: { headers: { Authorization: auth } } });
    const { data: { user } } = await userClient.auth.getUser();
    if (!user) return reply(401, { error: "NOT_SIGNED_IN" });

    const admin = createClient(url, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { db: { schema: "homeo" } });
    const { data: me } = await admin.from("profiles").select("*").eq("id", user.id).single();
    if (!me || !me.active) return reply(403, { error: "NOT_ALLOWED" });

    const body = await req.json();

    if (body.action === "create") {
      const role = CHILD[me.role];
      if (!role) return reply(403, { error: "NOT_ALLOWED" });
      const username = String(body.username ?? "").trim().toLowerCase();
      const password = String(body.password ?? "");
      if (!/^[a-z0-9._-]{3,30}$/.test(username)) return reply(400, { error: "BAD_USERNAME" });
      if (password.length < 6) return reply(400, { error: "SHORT_PASSWORD" });
      const { data: exists } = await admin.from("profiles").select("id").eq("username", username).maybeSingle();
      if (exists) return reply(409, { error: "USERNAME_TAKEN" });

      const { data: created, error } = await admin.auth.admin.createUser({
        email: `${username}@${DOMAIN}`, password, email_confirm: true,
      });
      if (error || !created.user) return reply(400, { error: error?.message ?? "CREATE_FAILED" });

      const row = {
        id: created.user.id, role, username, parent_id: me.id,
        full_name: body.full_name ?? null, phone: body.phone ?? null,
        brand_name: role === "customer" ? (body.brand_name ?? null) : null,
        doctor_name: role === "customer" ? (body.doctor_name ?? null) : null,
        place: body.place ?? null,
      };
      const { error: pErr } = await admin.from("profiles").insert(row);
      if (pErr) { await admin.auth.admin.deleteUser(created.user.id); return reply(400, { error: pErr.message }); }
      return reply(200, { ok: true, id: created.user.id, username, role });
    }

    if (body.action === "reset_password") {
      const target = String(body.user_id ?? "");
      const password = String(body.password ?? "");
      if (password.length < 6) return reply(400, { error: "SHORT_PASSWORD" });
      const { data: below } = await admin.rpc("is_ancestor", { a: me.id, b: target });
      if (!(me.role === "super_admin" || below === true)) return reply(403, { error: "NOT_ALLOWED" });
      const { error } = await admin.auth.admin.updateUserById(target, { password });
      if (error) return reply(400, { error: error.message });
      return reply(200, { ok: true });
    }

    return reply(400, { error: "BAD_ACTION" });
  } catch (e) {
    return reply(500, { error: String(e) });
  }
});
