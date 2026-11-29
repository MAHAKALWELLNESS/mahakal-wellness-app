// Supabase Edge Function: push-outbox
// Delivers the PERSONAL notifications (payment reminder, birthday wish, account / details approved,
// or a personal message from the staff) to the phone(s) of the ONE customer they are meant for.
//
// How it runs: the database rings this function every time a new personal notification is saved
// (trigger "customer_notifications_ring" in customer_notifications.sql). The function does not trust the
// caller for anything: it only works through the queue the database prepared (push_outbox_claim /
// push_outbox_finish), so the message text and the receivers always come from the database.
// That is why it is deployed with "Verify JWT" OFF (the database cannot hold a staff login).
//
// Deploy: Supabase Dashboard -> Edge Functions -> create a function named "push-outbox" -> paste this file
// -> turn "Verify JWT" OFF -> Deploy.
// Secrets needed (the same two that send-push already uses): VAPID_PUBLIC_KEY, VAPID_PRIVATE_KEY.

import { createClient } from "npm:@supabase/supabase-js@2";
import webpush from "npm:web-push@3";

// ---------------------------------------------------------------- core (no Deno / network calls in here)
type Sub = { endpoint: string; p256dh: string; auth: string };
type Item = { id: number; mobile: string; kind: string; title: string; body: string; attempts: number; subs: Sub[] };
type Result = { id: number; state: "sent" | "nodevice" | "retry" | "failed" };
type Deps = {
  claim: (limit: number) => Promise<Item[]>;
  finish: (results: Result[], dead: string[]) => Promise<void>;
  send: (sub: Sub, payload: string) => Promise<void>; // throws an error with .statusCode when the phone company refuses
  sleep: (ms: number) => Promise<void>;
};

async function processOutbox(d: Deps, maxRounds = 4) {
  const total = { processed: 0, sent: 0, nodevice: 0, retry: 0, failed: 0, removedDevices: 0 };
  for (let round = 0; round < maxRounds; round++) {
    const items = (await d.claim(50)) || [];
    if (items.length === 0) break;
    const results: Result[] = [];
    const dead: string[] = [];
    await Promise.all(items.map(async (it) => {
      const subs = it.subs || [];
      if (subs.length === 0) { results.push({ id: it.id, state: "nodevice" }); return; }
      // "tag" makes a repeated delivery of the same message replace itself instead of showing twice;
      // "url" is where the tap on the phone notification leads (the customer's own notification list).
      const payload = JSON.stringify({ title: it.title, body: it.body, tag: "mw-n-" + it.id, url: "account.html#notifs", kind: it.kind });
      let ok = 0, gone = 0, other = 0;
      await Promise.all(subs.map(async (s) => {
        try { await d.send(s, payload); ok++; }
        catch (e) {
          const code = e && (e as { statusCode?: number }).statusCode;
          if (code === 404 || code === 410) { gone++; dead.push(s.endpoint); } else other++;
        }
      }));
      // sent when at least one phone took it; try again later when only temporary errors happened; nodevice when every phone is gone
      results.push({ id: it.id, state: ok > 0 ? "sent" : (other > 0 ? "retry" : "nodevice") });
    }));
    await d.finish(results, dead);
    total.removedDevices += dead.length;
    for (const r of results) {
      total.processed++;
      if (r.state === "sent") total.sent++;
      else if (r.state === "nodevice") total.nodevice++;
      else if (r.state === "retry") total.retry++;
      else total.failed++;
    }
    if (results.some((r) => r.state === "retry")) await d.sleep(3000 * (round + 1));
    else if (items.length < 50) break;
  }
  return total;
}
// ---------------------------------------------------------------- end of core

const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
const SERVICE_ROLE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const VAPID_PUBLIC_KEY = Deno.env.get("VAPID_PUBLIC_KEY")!;
const VAPID_PRIVATE_KEY = Deno.env.get("VAPID_PRIVATE_KEY")!;

webpush.setVapidDetails("https://www.awplmahakalwellness.com", VAPID_PUBLIC_KEY, VAPID_PRIVATE_KEY);
const supabase = createClient(SUPABASE_URL, SERVICE_ROLE_KEY, { auth: { persistSession: false } });

Deno.serve(async (req) => {
  const corsHeaders = {
    "Access-Control-Allow-Origin": "*",
    "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  };
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  try {
    const result = await processOutbox({
      claim: async (limit) => {
        const { data, error } = await supabase.rpc("push_outbox_claim", { p_limit: limit });
        if (error) throw error;
        return (data || []) as Item[];
      },
      finish: async (results, dead) => {
        const { error } = await supabase.rpc("push_outbox_finish", { p_results: results, p_dead: dead });
        if (error) throw error;
      },
      send: async (sub, payload) => {
        await webpush.sendNotification(
          { endpoint: sub.endpoint, keys: { p256dh: sub.p256dh, auth: sub.auth } },
          payload,
          { TTL: 86400, urgency: "high", timeout: 15000 },
        );
      },
      sleep: (ms) => new Promise((r) => setTimeout(r, ms)),
    });
    return new Response(JSON.stringify({ ok: true, ...result }), { headers: { ...corsHeaders, "Content-Type": "application/json" } });
  } catch (err) {
    return new Response(JSON.stringify({ ok: false, error: String(err) }), { status: 500, headers: { ...corsHeaders, "Content-Type": "application/json" } });
  }
});
