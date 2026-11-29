// Supabase Edge Function: send-push
// Sends the COMMON web push notification (the admin's "Send Push Notification") to every subscribed device.
// (Personal notifications for one customer go through the separate "push-outbox" function.)
// Deploy via Supabase Dashboard -> Edge Functions -> "send-push" -> paste this file's content -> Deploy
// (keep "Verify JWT" ON for this one).
// Two secrets must exist first (Edge Functions -> Manage secrets): VAPID_PUBLIC_KEY and VAPID_PRIVATE_KEY.
// The keys themselves are NOT written in this file on purpose.

import { createClient } from "npm:@supabase/supabase-js@2";
import webpush from "npm:web-push@3";

const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
const SERVICE_ROLE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const VAPID_PUBLIC_KEY = Deno.env.get("VAPID_PUBLIC_KEY")!;
const VAPID_PRIVATE_KEY = Deno.env.get("VAPID_PRIVATE_KEY")!;

// The "subject" must be a real https: or mailto: address (the old ".example" one is refused by Apple's push service).
webpush.setVapidDetails("https://www.awplmahakalwellness.com", VAPID_PUBLIC_KEY, VAPID_PRIVATE_KEY);

Deno.serve(async (req) => {
  const corsHeaders = {
    "Access-Control-Allow-Origin": "*",
    "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  };
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });

  try {
    const { title, body } = await req.json();
    if (!title || !body) {
      return new Response(JSON.stringify({ error: "title and body are required" }), { status: 400, headers: corsHeaders });
    }

    const supabase = createClient(SUPABASE_URL, SERVICE_ROLE_KEY);
    const { data: subs, error } = await supabase.from("push_subscriptions").select("*");
    if (error) throw error;

    await supabase.from("sent_notifications").insert({ title, body });

    const payload = JSON.stringify({ title, body });
    let sent = 0, failed = 0;

    await Promise.all((subs || []).map(async (sub) => {
      const pushSubscription = {
        endpoint: sub.endpoint,
        keys: { p256dh: sub.p256dh_key, auth: sub.auth_key },
      };
      try {
        // "high" urgency + one day to live: the phone shows it at once even when it is asleep, and a phone that is
        // switched off still gets it when it comes back within a day.
        await webpush.sendNotification(pushSubscription, payload, { TTL: 86400, urgency: "high", timeout: 15000 });
        sent++;
      } catch (err) {
        failed++;
        // Endpoint is gone (user uninstalled/revoked) - clean it up.
        if (err.statusCode === 404 || err.statusCode === 410) {
          await supabase.from("push_subscriptions").delete().eq("endpoint", sub.endpoint);
        }
      }
    }));

    return new Response(JSON.stringify({ sent, failed, total: (subs || []).length }), {
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  } catch (err) {
    return new Response(JSON.stringify({ error: String(err) }), { status: 500, headers: corsHeaders });
  }
});
