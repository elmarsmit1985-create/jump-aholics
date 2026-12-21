// Emails a Help & support message from the app to the support inbox via Resend.
// Called by the database (trigger on public.support_requests) with the shared secret header.
import { createClient } from "npm:@supabase/supabase-js@2.45.4";

const sb = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
  auth: { persistSession: false },
});
const json = (b: unknown, status = 200) =>
  new Response(JSON.stringify(b), { status, headers: { "Content-Type": "application/json" } });
const esc = (s: unknown) =>
  String(s ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]!));

Deno.serve(async (req) => {
  try {
    const { data: cfg } = await sb.rpc("push_config");
    const settings = (cfg ?? {}) as Record<string, string>;
    if (!settings.notify_secret || req.headers.get("x-notify-secret") !== settings.notify_secret) {
      return json({ error: "unauthorised" }, 401);
    }
    const body = await req.json().catch(() => ({}));
    const key = Deno.env.get("RESEND_API_KEY");
    if (body.check) return json({ ok: true, resend_key: !!key, to: settings.support_email ?? null });
    if (!body.support_id) return json({ error: "support_id required" }, 400);
    if (!key) return json({ error: "RESEND_API_KEY not set" }, 500);

    const { data: r, error } = await sb.from("support_requests").select("*").eq("id", body.support_id).single();
    if (error || !r) return json({ error: "request not found" }, 404);
    const to = settings.support_email || "info.ecsafrica@gmail.com";
    const when = new Date(r.created_at).toLocaleString("en-ZA", { timeZone: "Africa/Johannesburg" });
    const row = (k: string, v: unknown) => v ? `<tr><td style="padding:4px 12px 4px 0;color:#666">${k}</td><td style="padding:4px 0"><b>${esc(v)}</b></td></tr>` : "";
    const html = `<div style="font-family:Arial,sans-serif;font-size:15px;color:#12132a">
      <h2 style="margin:0 0 4px;color:#d10a99">${esc(r.ref)} · ${esc(r.topic)}</h2>
      <p style="margin:0 0 16px;color:#666">Sent from the Jump-Aholics app on ${esc(when)}</p>
      <div style="white-space:pre-wrap;background:#f6f2f7;border-left:4px solid #f50ab4;padding:12px 16px;margin:0 0 16px">${esc(r.message)}</div>
      <table style="border-collapse:collapse;font-size:14px">${row("Name", r.name)}${row("Role", r.role)}${row("Studio", r.studio)}${row("Email", r.email)}${row("Phone", r.phone)}${row("Device", r.device)}</table>
      <p style="margin:16px 0 0;font-size:14px;color:#666">${r.user_id ? "Reply from the Support tab in the app: your reply appears in their notifications." : "Sent from the sign-in screen (not signed in)" + (r.email ? ": reply to this email to answer them." : ".")}</p></div>`;

    // follow-ups on an existing ticket: the person replied in the app, or rated the help they got
    const ev = body.event as string | undefined;
    let subject = `[${r.ref}] ${r.topic} · ${r.name}${r.studio ? " · " + r.studio : ""}`;
    let mailHtml = html;
    if (ev === "reply" || ev === "rating") {
      const solved = ev === "rating" ? body.solved === true : null;
      const head = ev === "reply" ? `${esc(r.name)} replied` : solved ? `👍 Rated as solved by ${esc(r.name)}` : `👎 Not solved, says ${esc(r.name)}: ticket reopened`;
      subject = ev === "reply" ? `[${r.ref}] Reply from ${r.name}` : `[${r.ref}] ${solved ? "Solved 👍" : "Not solved 👎 (reopened)"} · ${r.name}`;
      mailHtml = `<div style="font-family:Arial,sans-serif;font-size:15px;color:#12132a">
      <h2 style="margin:0 0 4px;color:#d10a99">${esc(r.ref)} · ${head}</h2>
      ${body.text ? `<div style="white-space:pre-wrap;background:#f6f2f7;border-left:4px solid #f50ab4;padding:12px 16px;margin:12px 0 16px">${esc(body.text)}</div>` : ""}
      <p style="margin:0 0 6px;color:#666">Original message (${esc(r.topic)}):</p>
      <div style="white-space:pre-wrap;color:#444;border-left:3px solid #ccc;padding:4px 12px">${esc(r.message)}</div>
      <p style="margin:16px 0 0;font-size:14px;color:#666">Answer from the Support tickets screen in the app.</p></div>`;
    }

    const res = await fetch("https://api.resend.com/emails", {
      method: "POST",
      headers: { Authorization: `Bearer ${key}`, "Content-Type": "application/json" },
      body: JSON.stringify({
        from: "Jump-Aholics app <onboarding@resend.dev>",
        to: [to],
        reply_to: r.email || undefined,
        subject,
        html: mailHtml,
      }),
    });
    const out = await res.json().catch(() => ({}));
    if (!res.ok) {
      if (!ev) await sb.from("support_requests").update({ email_error: JSON.stringify(out).slice(0, 500) }).eq("id", r.id);
      return json({ error: "send failed", detail: out }, 502);
    }
    if (!ev) await sb.from("support_requests").update({ emailed_at: new Date().toISOString(), email_error: null }).eq("id", r.id);
    return json({ ok: true, id: (out as { id?: string }).id });
  } catch (e) {
    console.error(e);
    return json({ error: String((e as Error).message ?? e) }, 500);
  }
});
