// send-push — Supabase Edge Function (Deno)
// Sends an FCM push notification to all registered devices of one user.
//
// HOW IT WORKS
//   1. Caller POSTs JSON { user_id, title, body, data? } with header
//      `x-push-secret: <PUSH_SEND_SECRET>` (a secret YOU set — see README
//      in v7/REPORT.md, section "تفعيل إشعارات Push").
//   2. The function reads the user's device tokens through the
//      service-role-only RPC push_tokens_for_user (migration 014).
//   3. It exchanges the FCM service-account JSON (env FCM_SERVICE_ACCOUNT)
//      for a Google OAuth2 access token and posts to the FCM HTTP v1 API.
//   4. Tokens FCM reports as unregistered/invalid are pruned through
//      push_prune_token so the table stays clean.
//
// NO credential is stored in this file. Everything sensitive comes from
// Edge Function secrets (Supabase dashboard → Edge Functions → Secrets):
//   SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY  (auto-injected by Supabase)
//   FCM_SERVICE_ACCOUNT   — the FULL JSON of a Firebase service account
//                           (Firebase console → Project settings →
//                           Service accounts → Generate new private key)
//   PUSH_SEND_SECRET      — any long random string you invent; callers
//                           must present it, so random internet callers
//                           cannot spam your users.
//
// Typical caller: a Database Webhook on public.notifications INSERT, or
// an admin tool. Body example:
//   { "user_id": "…uuid…", "title": "السائق وصل", "body": "السائق عند نقطة الركوب" }

import { createClient } from "https://esm.sh/@supabase/supabase-js@2.49.0";

const FCM_SCOPE = "https://www.googleapis.com/auth/firebase.messaging";

function b64url(data: string | ArrayBuffer): string {
  const bytes = typeof data === "string" ? new TextEncoder().encode(data) : new Uint8Array(data);
  let bin = "";
  bytes.forEach((b) => (bin += String.fromCharCode(b)));
  return btoa(bin).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

async function googleAccessToken(sa: any): Promise<string> {
  const now = Math.floor(Date.now() / 1000);
  const header = b64url(JSON.stringify({ alg: "RS256", typ: "JWT" }));
  const claims = b64url(JSON.stringify({
    iss: sa.client_email, scope: FCM_SCOPE,
    aud: "https://oauth2.googleapis.com/token", iat: now, exp: now + 3600,
  }));
  const key = await crypto.subtle.importKey(
    "pkcs8",
    (() => {
      const pem = sa.private_key.replace(/-----BEGIN PRIVATE KEY-----/, "")
        .replace(/-----END PRIVATE KEY-----/, "").replace(/\s/g, "");
      const raw = atob(pem);
      const buf = new Uint8Array(raw.length);
      for (let i = 0; i < raw.length; i++) buf[i] = raw.charCodeAt(i);
      return buf.buffer;
    })(),
    { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" }, false, ["sign"],
  );
  const sig = await crypto.subtle.sign("RSASSA-PKCS1-v1_5", key,
    new TextEncoder().encode(`${header}.${claims}`));
  const jwt = `${header}.${claims}.${b64url(sig)}`;
  const res = await fetch("https://oauth2.googleapis.com/token", {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({
      grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer", assertion: jwt,
    }),
  });
  const json = await res.json();
  if (!json.access_token) throw new Error("google_token_failed: " + JSON.stringify(json));
  return json.access_token;
}

Deno.serve(async (req: Request) => {
  if (req.method !== "POST") return new Response("method_not_allowed", { status: 405 });
  const secret = Deno.env.get("PUSH_SEND_SECRET") || "";
  if (!secret || req.headers.get("x-push-secret") !== secret) {
    return new Response("unauthorized", { status: 401 });
  }
  let payload: any;
  try { payload = await req.json(); } catch { return new Response("bad_json", { status: 400 }); }
  const { user_id, title, body, data } = payload || {};
  if (!user_id || !title) return new Response("bad_request", { status: 400 });

  const saRaw = Deno.env.get("FCM_SERVICE_ACCOUNT") || "";
  if (!saRaw) return new Response("fcm_not_configured", { status: 503 });
  const sa = JSON.parse(saRaw);

  const supabase = createClient(
    Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
  const { data: tokens, error } = await supabase.rpc("push_tokens_for_user", { p_user: user_id });
  if (error) return new Response("tokens_error: " + error.message, { status: 500 });
  if (!tokens?.length) return Response.json({ sent: 0, reason: "no_tokens" });

  const accessToken = await googleAccessToken(sa);
  let sent = 0, pruned = 0;
  for (const t of tokens) {
    const res = await fetch(
      `https://fcm.googleapis.com/v1/projects/${sa.project_id}/messages:send`, {
        method: "POST",
        headers: { Authorization: `Bearer ${accessToken}`, "Content-Type": "application/json" },
        body: JSON.stringify({
          message: {
            token: t.token,
            notification: { title, body: body || "" },
            data: data || {},
            webpush: { notification: { icon: "./icons/icon-192.png" } },
          },
        }),
      });
    if (res.ok) { sent++; continue; }
    const err = await res.json().catch(() => ({}));
    const code = err?.error?.details?.[0]?.errorCode || err?.error?.status || "";
    if (code === "UNREGISTERED" || code === "INVALID_ARGUMENT") {
      await supabase.rpc("push_prune_token", { p_token: t.token });
      pruned++;
    }
  }
  return Response.json({ sent, pruned, total: tokens.length });
});
