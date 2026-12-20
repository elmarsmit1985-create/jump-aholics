// Sends a stored notification to every phone/browser the person has allowed notifications on.
// Called by the database (trigger on public.notifications) with a shared secret header.
import webpush from "npm:web-push@3.6.7";
import { createClient } from "npm:@supabase/supabase-js@2.45.4";

const sb = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
  auth: { persistSession: false },
});
const APP_URL = "https://elmarsmit1985-create.github.io/jump-aholics/live/";
const json = (b: unknown, status = 200) =>
  new Response(JSON.stringify(b), { status, headers: { "Content-Type": "application/json" } });

async function config(): Promise<Record<string, string>> {
  const { data, error } = await sb.rpc("push_config");
  if (error) throw error;
  let cfg = (data ?? {}) as Record<string, string>;
  if (!cfg.vapid_public || !cfg.vapid_private) {
    // first run: create the push key pair and keep it in the database
    const k = webpush.generateVAPIDKeys();
    const { error: e2 } = await sb.rpc("push_set_vapid", { p_public: k.publicKey, p_private: k.privateKey });
    if (e2) throw e2;
    const again = await sb.rpc("push_config");
    cfg = (again.data ?? {}) as Record<string, string>;
  }
  return cfg;
}

Deno.serve(async (req) => {
  try {
    const cfg = await config();
    if (!cfg.notify_secret || req.headers.get("x-notify-secret") !== cfg.notify_secret) {
      return json({ error: "unauthorised" }, 401);
    }
    const body = await req.json().catch(() => ({}));
    if (body.setup) return json({ ok: true, vapid_public: cfg.vapid_public });
    if (!body.notification_id) return json({ error: "notification_id required" }, 400);

    const { data: n, error } = await sb.from("notifications").select("*").eq("id", body.notification_id).single();
    if (error || !n) return json({ error: "notification not found" }, 404);
    const { data: subs } = await sb.from("push_subscriptions").select("*").eq("user_id", n.user_id);

    webpush.setVapidDetails("mailto:info@ecsafrica.co.za", cfg.vapid_public, cfg.vapid_private);
    // announcements with a Read button carry a signed token so the button works from the lock screen
    const ack = n.data && n.data.ann ? { ann: n.data.ann, uid: n.data.uid, tok: n.data.tok } : undefined;
    const payload = JSON.stringify({ title: n.title, body: n.body, url: APP_URL, tag: n.id, ack });
    let sent = 0, removed = 0;
    for (const s of subs ?? []) {
      try {
        await webpush.sendNotification({ endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } }, payload, { TTL: 86400, urgency: "high" });
        sent++;
      } catch (e) {
        const code = (e as { statusCode?: number }).statusCode;
        if (code === 404 || code === 410) {
          // the phone unsubscribed or the app was removed
          await sb.from("push_subscriptions").delete().eq("endpoint", s.endpoint);
          removed++;
        } else console.error("push failed", code, String(e));
      }
    }
    return json({ ok: true, sent, removed, devices: (subs ?? []).length });
  } catch (e) {
    console.error(e);
    return json({ error: String((e as Error).message ?? e) }, 500);
  }
});

