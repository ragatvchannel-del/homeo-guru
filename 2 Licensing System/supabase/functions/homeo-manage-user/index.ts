// Supabase Edge Function: homeo-manage-user (Homeo Guru, schema "homeo")
// Creates logins (super_admin → reseller / admin / customer, reseller → admin, admin → customer),
// resets passwords and deletes logins for anyone below the caller,
// and (public) lets a doctor start a demo with a coupon code.
import { createClient } from "npm:@supabase/supabase-js@2";

const DOMAIN = "users.homoeo.app"; // must match config.js
const CAN_CREATE: Record<string, string[]> = { super_admin: ["reseller", "admin", "customer"], reseller: ["admin", "customer"], admin: ["customer"] };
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
    const body = await req.json();

    // ---------- Public: a doctor starts a demo with a coupon code (no login needed) ----------
    if (body.action === "redeem_coupon") {
      const svc = createClient(url, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { db: { schema: "homeo" } });
      const code = String(body.code ?? "").toUpperCase().replace(/[^A-Z0-9]/g, "");
      const mobile = String(body.mobile ?? "").replace(/\D/g, "").replace(/^(91|0)(?=\d{10}$)/, "");
      const password = String(body.password ?? "");
      const name = String(body.doctor_name ?? "").trim().slice(0, 80);
      const clinic = String(body.brand_name ?? "").trim().slice(0, 80);
      if (!/^\d{10}$/.test(mobile)) return reply(400, { error: "BAD_MOBILE" });
      if (password.length < 6) return reply(400, { error: "SHORT_PASSWORD" });
      if (!name || !clinic) return reply(400, { error: "MISSING_NAME" });
      // A referral link (body.ref) works like a demo coupon: the new doctor joins under the referrer's seller.
      const ref = String(body.ref ?? "").toUpperCase().replace(/[^A-Z0-9]/g, "");
      let owner = "";
      if (ref) {
        const { data: rinfo, error: rfErr } = await svc.rpc("referral_info", { p_code: ref });
        if (rfErr) return reply(400, { error: rfErr.message });
        if (rinfo.status !== "ok") return reply(400, { error: rinfo.status === "off" ? "REFERRAL_OFF" : "INVALID_REFERRAL" });
        const { data: rp } = await svc.from("profiles").select("parent_id").eq("ref_code", ref).maybeSingle();
        owner = rp?.parent_id ?? "";
        if (!owner) { const { data: sa } = await svc.from("profiles").select("id").eq("role", "super_admin").order("created_at").limit(1).maybeSingle(); owner = sa?.id ?? ""; }
      } else {
        const { data: cp } = await svc.from("coupons").select("owner_id, kind").eq("code", code).maybeSingle();
        if (!cp || cp.kind !== "demo") return reply(400, { error: "INVALID_COUPON" });
        const { data: info, error: iErr } = await svc.rpc("coupon_info", { p_code: code });
        if (iErr) return reply(400, { error: iErr.message });
        if (info.status !== "ok") return reply(400, { error: "COUPON_" + String(info.status).toUpperCase() });
        owner = cp.owner_id;
      }
      const { data: exists } = await svc.from("profiles").select("id").eq("username", mobile).maybeSingle();
      if (exists) return reply(409, { error: "MOBILE_EXISTS" });
      const { data: created, error: cErr } = await svc.auth.admin.createUser({ email: `${mobile}@${DOMAIN}`, password, email_confirm: true });
      if (cErr || !created.user) return reply(400, { error: cErr?.message ?? "CREATE_FAILED" });
      const uid = created.user.id;
      const { error: pErr } = await svc.from("profiles").insert({ id: uid, role: "customer", username: mobile, parent_id: owner,
        brand_name: clinic, doctor_name: name, phone: mobile, place: String(body.place ?? "").slice(0, 60) || null });
      if (pErr) { await svc.auth.admin.deleteUser(uid); return reply(400, { error: pErr.message }); }
      const { data: key, error: rErr } = ref
        ? await svc.rpc("referral_redeem", { p_code: ref, p_customer: uid, p_mobile: mobile })
        : await svc.rpc("coupon_redeem", { p_code: code, p_customer: uid, p_mobile: mobile });
      if (rErr) { await svc.from("profiles").delete().eq("id", uid); await svc.auth.admin.deleteUser(uid); return reply(400, { error: rErr.message }); }
      return reply(200, { ok: true, username: mobile, key });
    }

    // ---------- Public: new doctor self-signup with 7-day one-time trial coupon ----------
    if (body.action === "signup") {
      const svc = createClient(url, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { db: { schema: "homeo" } });
      const name = String(body.name ?? "").trim().slice(0, 80);
      const mobile = String(body.mobile ?? "").replace(/\D/g, "").replace(/^(91|0)(?=\d{10}$)/, "");
      const age = Number(body.age);
      const place = String(body.place ?? "").trim().slice(0, 60);
      const username = String(body.username ?? "").trim().toLowerCase();
      const password = String(body.password ?? "");
      const couponReq = String(body.coupon_code ?? "").trim().toUpperCase().replace(/[^A-Z0-9\-]/g, "");

      if (!name) return reply(400, { error: "MISSING_NAME" });
      if (!/^\d{10}$/.test(mobile)) return reply(400, { error: "BAD_MOBILE" });
      if (!Number.isInteger(age) || age < 10 || age > 120) return reply(400, { error: "BAD_AGE" });
      if (!place) return reply(400, { error: "MISSING_PLACE" });
      if (!/^[a-z0-9._-]{3,30}$/.test(username)) return reply(400, { error: "BAD_USERNAME" });
      if (password.length < 6) return reply(400, { error: "SHORT_PASSWORD" });

      const { data: uExists } = await svc.from("profiles").select("id").eq("username", username).maybeSingle();
      if (uExists) return reply(409, { error: "USERNAME_TAKEN" });
      const { data: mExists } = await svc.from("profiles").select("id").eq("phone", mobile).maybeSingle();
      if (mExists) return reply(409, { error: "MOBILE_EXISTS" });

      const { data: sa } = await svc.from("profiles").select("id").eq("role", "super_admin").order("created_at", { ascending: true }).limit(1).maybeSingle();
      if (!sa) return reply(500, { error: "NO_SUPER_ADMIN" });

      const { data: created, error: cErr } = await svc.auth.admin.createUser({ email: `${username}@${DOMAIN}`, password, email_confirm: true });
      if (cErr || !created.user) return reply(400, { error: cErr?.message ?? "CREATE_FAILED" });
      const uid = created.user.id;

      const { error: pErr } = await svc.from("profiles").insert({
        id: uid, role: "customer", username, parent_id: sa.id,
        brand_name: name, doctor_name: name, phone: mobile, age, place,
      });
      if (pErr) { await svc.auth.admin.deleteUser(uid); return reply(400, { error: pErr.message }); }

      const { data: key, error: kErr } = await svc.rpc("signup_issue_7day_coupon", {
        p_customer: uid, p_mobile: mobile, p_coupon_code: couponReq || null,
      });
      if (kErr) { await svc.from("profiles").delete().eq("id", uid); await svc.auth.admin.deleteUser(uid); return reply(400, { error: kErr.message }); }

      return reply(200, { ok: true, username, coupon_code: key });
    }

    const auth = req.headers.get("Authorization") ?? "";
    const userClient = createClient(url, Deno.env.get("SUPABASE_ANON_KEY")!, { global: { headers: { Authorization: auth } }, db: { schema: "homeo" } });
    const { data: { user } } = await userClient.auth.getUser();
    if (!user) return reply(401, { error: "NOT_SIGNED_IN" });

    const admin = createClient(url, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { db: { schema: "homeo" } });
    const { data: me } = await admin.from("profiles").select("*").eq("id", user.id).single();
    if (!me || !me.active) return reply(403, { error: "NOT_ALLOWED" });

    if (body.action === "create") {
      const allowed = CAN_CREATE[me.role] ?? [];
      const role = String(body.role ?? allowed[0] ?? "");
      if (!allowed.includes(role)) return reply(403, { error: "NOT_ALLOWED" });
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

    if (body.action === "delete") {
      const target = String(body.user_id ?? "");
      // Permission checks, key moves and the profile row are handled in SQL as the caller.
      const { error: dErr } = await userClient.rpc("delete_user", { p_user: target });
      if (dErr) return reply(403, { error: dErr.message });
      const { error } = await admin.auth.admin.deleteUser(target);
      if (error) return reply(400, { error: error.message });
      return reply(200, { ok: true });
    }

    return reply(400, { error: "BAD_ACTION" });
  } catch (e) {
    return reply(500, { error: String(e) });
  }
});
