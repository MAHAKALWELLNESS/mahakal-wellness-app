// ============================================================================
// SUPABASE EDGE FUNCTION: read-payment-screenshot   (v4)
//
// What it does: a payment screenshot is sent here - by the public Order Form, by the public Hall Booking page, or by any staff screen where an
// ONLINE payment is entered. The function reads everything it can from it (using Claude): status, UTR, amount, date, time, WHO PAID (name, UPI id,
// mobile, bank), who received it, the app, the mode, the other transaction id and the remark. It keeps the screenshot in the PRIVATE storage bucket
// `payment-proofs` and sends the details back.
//
// v4 (this version). Everything the older screens use is unchanged (same request, same answer fields):
//   * more is read: payer_name, payer_upi_id, payer_mobile, payer_account, payee_account, pay_mode, txn_id, remark
//   * a LOGGED-IN staff member is recognised by the session token the staff screens send (the function checks it itself, because "Verify JWT" is OFF).
//     Staff need no customer mobile, have their own limit per person (STAFF_DAILY_LIMIT in 24 hours) and no longer use up the public limits.
//   * when the caller sends  kind  (a short word such as "hall_booking" = the place where the screenshot is used) the screenshot is ALSO written to the
//     table payment_proofs (payment_proofs.sql) and its id comes back as  proof_id , so the screen can attach it to the entry it saves.
//     The picture is kept even when Claude could not read it (the details are then typed by hand) - the answer then has ok:false AND a proof_id.
//     Public callers (not logged in) may only use kind "hall_public".
//   * callers that send no kind (the Order Form) behave exactly as before: nothing is written to payment_proofs.
//
// Deploy: Supabase Dashboard -> Edge Functions -> Deploy a new function
//   * name it exactly:  read-payment-screenshot
//   * paste this code
//   * turn OFF "Verify JWT"  (customers are not logged in - without this the form gets 401)
//   * Deploy
//
// Needs: payment_proof_setup.sql and payment_proofs.sql already run (the bucket, the usage log and the screenshot table), and the
// same secrets your other functions use: ANTHROPIC_API_KEY (and ANTHROPIC_WORKSPACE_ID only if
// you needed it for extract-purchase-bill). SUPABASE_URL / SUPABASE_SERVICE_ROLE_KEY are
// provided automatically.
//
// Cost protection (because anyone can open the order form): at most 500 PUBLIC screenshot reads in total and
// 50 per mobile number in any 24 hours (a rolling window; every attempt counts, even a wrong screenshot), and STAFF_DAILY_LIMIT per logged-in staff
// member. After that the form simply asks for the details to be typed - the order / booking still works. Change the three numbers below if you want.
//
// If Claude cannot be reached:
//   * "thinking" is switched OFF. On claude-sonnet-5 it is ON by default and its tokens are taken out of max_tokens,
//     so a short answer could be used up before the JSON even starts. (If the API ever refuses "disabled", it is asked once more without.)
//   * short, temporary trouble (429 busy / limit, 500, 502, 503, 504, 529 overloaded, no answer at all) is retried up to 2 more times
//     after a short wait. The form gives up after 45 seconds, so everything here stays inside about 40.
//   * if it still fails, the REASON comes back in `detail` (a fixed sentence such as "Anthropic credit or spend limit reached, HTTP 400").
//     The staff screens show it; the public Order Form ignores it and shows only its own friendly sentence. Anthropic's own text and the key are never sent.
//
// Problems? Dashboard -> Edge Functions -> read-payment-screenshot -> Logs (every step prints a line, and a failed call
// prints "Anthropic error -" followed by what Anthropic said).
// ============================================================================

import { createClient } from "npm:@supabase/supabase-js@2";

const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
const SERVICE_ROLE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const ANTHROPIC_API_KEY = Deno.env.get("ANTHROPIC_API_KEY")!;
const ANTHROPIC_WORKSPACE_ID = Deno.env.get("ANTHROPIC_WORKSPACE_ID"); // optional

const BUCKET = "payment-proofs";
const MAX_BASE64_CHARS = 3_000_000;   // about 2.2 MB of image (the form shrinks screenshots to ~300 KB first)
const DAILY_LIMIT_ALL = 500;
const DAILY_LIMIT_PER_MOBILE = 50;
const STAFF_DAILY_LIMIT = 300;      // per logged-in staff member, in any 24 hours

const ANTHROPIC_URL = "https://api.anthropic.com/v1/messages";
const MAX_TRIES = 3;                                    // the first try + 2 more for short, temporary trouble
const RETRY_STATUSES = [429, 500, 502, 503, 504, 529];  // busy / limit / overloaded: worth asking again
const TOTAL_BUDGET_MS = 40_000;                         // the form stops waiting after 45 s
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

// One short, fixed sentence for STAFF about why Claude could not be used. It is never Anthropic's own text (and never the key).
function whyFailed(status: number, apiMessage: string, netError: string): string {
  if (!status) return netError === "timeout" ? "Anthropic did not answer in time" : "Anthropic could not be reached";
  const m = apiMessage.toLowerCase();
  if (status === 400 && /credit balance|usage limit|spend limit|spending limit|regain access/.test(m)) return "Anthropic credit or spend limit reached, HTTP 400 - check Plans & Billing and Limits in the Anthropic Console";
  if (status === 429) return "Anthropic rate limit or spend limit reached, HTTP 429 - check Limits in the Anthropic Console, or try again in a minute";
  if (status === 401) return "the Anthropic API key is wrong or was removed, HTTP 401 - check the ANTHROPIC_API_KEY secret";
  if (status === 403) return "the Anthropic key is not allowed to do this, HTTP 403 - check the key and ANTHROPIC_WORKSPACE_ID";
  if (status === 404) return "Anthropic does not know the model name, HTTP 404";
  if (status === 413) return "the image is too large for Anthropic, HTTP 413";
  if (status === 529) return "Anthropic is overloaded right now, HTTP 529 - try again in a minute";
  if (status >= 500) return "Anthropic is having a problem, HTTP " + status + " - try again in a minute";
  return "Anthropic refused the request, HTTP " + status;
}

function extractJsonBlock(text: string): string {
  const stripped = text.replace(/```json/gi, "").replace(/```/g, "").trim();
  const start = stripped.indexOf("{");
  const end = stripped.lastIndexOf("}");
  if (start === -1 || end === -1 || end < start) return stripped;
  return stripped.slice(start, end + 1);
}

// Look at the first bytes so only real images are ever stored (never trust the label the browser sent).
function detectImage(b: Uint8Array): { mime: string; ext: string } | null {
  if (b.length > 12 && b[0] === 0xff && b[1] === 0xd8 && b[2] === 0xff) return { mime: "image/jpeg", ext: "jpg" };
  if (b.length > 12 && b[0] === 0x89 && b[1] === 0x50 && b[2] === 0x4e && b[3] === 0x47) return { mime: "image/png", ext: "png" };
  if (b.length > 12 && b[0] === 0x52 && b[1] === 0x49 && b[2] === 0x46 && b[3] === 0x46 && b[8] === 0x57 && b[9] === 0x45 && b[10] === 0x42 && b[11] === 0x50) return { mime: "image/webp", ext: "webp" };
  return null;
}

// Whatever the AI says, only well-formed values are passed on.
const PAY_MODES: Record<string, string> = { "upi": "UPI", "neft": "NEFT", "imps": "IMPS", "rtgs": "RTGS", "card": "Card", "net banking": "Net banking", "netbanking": "Net banking", "cash deposit": "Cash deposit" };
// deno-lint-ignore no-explicit-any
function cleanRead(raw: any) {
  const str = (v: unknown, max = 120) => (typeof v === "string" && v.trim() ? v.trim().slice(0, max) : null);
  let utr = typeof raw?.utr === "string" || typeof raw?.utr === "number" ? String(raw.utr).replace(/\s+/g, "").toUpperCase() : null;
  if (utr && !/^[A-Z0-9]{8,30}$/.test(utr)) utr = null;
  let amount: number | null = Number(String(raw?.amount ?? "").replace(/[₹,\s]/g, ""));
  if (!isFinite(amount) || amount <= 0 || amount > 10000000) amount = null;
  let date = typeof raw?.date === "string" ? raw.date.trim() : null;
  if (date && (!/^\d{4}-\d{2}-\d{2}$/.test(date) || isNaN(Date.parse(date + "T00:00:00Z")))) date = null;
  let time = typeof raw?.time === "string" ? raw.time.trim() : null;
  if (time && !/^([01]\d|2[0-3]):[0-5]\d$/.test(time)) time = null;
  const status = ["success", "failed", "pending", "unknown"].includes(raw?.status) ? raw.status : "unknown";
  // a mobile number only when all ten digits are shown (a masked "98XXXXXX10" has fewer digits and is dropped)
  const mobile10 = (v: unknown) => { const d = String(v ?? "").replace(/\D/g, ""); return d.length >= 10 ? d.slice(-10) : null; };
  const upi = (v: unknown) => { const s = str(v, 80); return s && /^[^\s@]+@[^\s@]+$/.test(s) ? s : null; };
  const mode = typeof raw?.pay_mode === "string" ? (PAY_MODES[raw.pay_mode.trim().toLowerCase()] ?? null) : null;
  return {
    is_payment_screenshot: raw?.is_payment_screenshot !== false,
    status, utr, amount, date, time,
    payer_name: str(raw?.payer_name), payer_upi_id: upi(raw?.payer_upi_id), payer_mobile: mobile10(raw?.payer_mobile), payer_account: str(raw?.payer_account, 80), payer_app: str(raw?.payer_app, 40),
    payee_name: str(raw?.payee_name), payee_upi_id: str(raw?.payee_upi_id), payee_account: str(raw?.payee_account, 80),
    pay_mode: mode, txn_id: str(raw?.txn_id, 60), remark: str(raw?.remark, 200), notes: str(raw?.notes, 200),
  };
}

const PROMPT =
  "You are reading a SCREENSHOT of a payment confirmation from an Indian payment app (PhonePe, Google Pay, Paytm, BHIM, a bank app, a net-banking page, a bank SMS, ...). " +
  "Extract the payment details exactly as shown. Copy digits exactly - NEVER guess, repair or complete a number that is cut off or unclear; use null instead.\n\n" +
  "Fields:\n" +
  "- is_payment_screenshot: false if this image is not a payment confirmation / receipt screen at all, otherwise true.\n" +
  "- status: \"success\" if it clearly says successful / paid / completed / received / credited; \"failed\" if failed / declined / reversed / cancelled; \"pending\" if pending / processing / in progress; otherwise \"unknown\".\n" +
  "- utr: the UPI reference number - a 12-digit number labelled \"UTR\", \"UTR No.\", \"UPI Ref No.\", \"UPI transaction ID\", \"Reference No.\" or \"RRN\". " +
  "It is NOT the PhonePe \"Transaction ID\" (starts with the letter T followed by many digits), NOT Google Pay's \"Google transaction ID\" (starts with CICAg...), and NOT any \"Order ID\". " +
  "For a NEFT / IMPS bank-transfer screenshot use the bank's reference / UTR number (letters and digits are allowed). If no such number is clearly visible, null.\n" +
  "- amount: the amount paid, in rupees, as a plain number (no rupee sign, no commas).\n" +
  "- date: the date the payment was made as YYYY-MM-DD (convert from forms like \"08 Oct 2026\"). If the year is not shown, null.\n" +
  "- time: the time the payment was made as HH:MM in 24-hour format (convert \"07:05 PM\" to \"19:05\"). null if not shown.\n" +
  "- payer_name: WHO PAID - the name of the sender, i.e. the person or account the money came FROM, if the screen shows it (for example the name after \"Received from\", or the \"From\" / \"Paid from\" / \"Debited from\" name). null if only a bank name or a masked number is shown.\n" +
  "- payer_upi_id: the sender's UPI ID if shown. payer_mobile: the sender's mobile number if it is shown in full (10 digits, no masking). payer_account: the sender's bank and the last digits of the account if shown, for example \"HDFC Bank 1234\".\n" +
  "- payee_name: WHO RECEIVED - the name the money was paid to (after \"Paid to\" / \"To\" / \"Banking name\"). payee_upi_id: the receiver's UPI ID if shown. payee_account: the receiver's bank / account digits if shown.\n" +
  "  Careful: in a screenshot taken by the person who SENT the money the receiver is named after \"Paid to\" / \"To\" and the sender is the account holder (often only a bank and last digits are shown); in a screenshot taken by the person who RECEIVED the money (\"Received from\", \"Money received\") the sender is the name shown. Never swap sender and receiver; if you cannot tell, use null.\n" +
  "- pay_mode: one of \"UPI\", \"NEFT\", \"IMPS\", \"RTGS\", \"Card\", \"Net banking\", \"Cash deposit\", or null if not clear.\n" +
  "- txn_id: any OTHER transaction / order / payment id shown that is not the UTR (for example the PhonePe \"Transaction ID\" T..., or the Google \"Google transaction ID\"). null if none.\n" +
  "- remark: the message / note the payer typed with the payment (\"Payment for ...\"), if any.\n" +
  "- payer_app: the app the screenshot is from.\n" +
  "- notes: one short sentence only if something looks odd (blurred, cropped, edited, not a payment).\n\n" +
  "Respond with ONLY this JSON object - the first character must be { and the last }, no explanation, no markdown:\n" +
  "{\"is_payment_screenshot\": boolean, \"status\": string, \"utr\": string or null, \"amount\": number or null, \"date\": string or null, \"time\": string or null, " +
  "\"payer_name\": string or null, \"payer_upi_id\": string or null, \"payer_mobile\": string or null, \"payer_account\": string or null, " +
  "\"payee_name\": string or null, \"payee_upi_id\": string or null, \"payee_account\": string or null, \"pay_mode\": string or null, \"txn_id\": string or null, " +
  "\"remark\": string or null, \"payer_app\": string or null, \"notes\": string or null}";

// Who is calling? A logged-in staff member sends the session token of the staff app; the public pages send only the public key (which is no user).
// The token is checked by Supabase itself (auth.getUser), never just read.
// deno-lint-ignore no-explicit-any
async function staffFrom(req: Request, supabase: any): Promise<{ id: string; name: string } | null> {
  try {
    const token = (req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, "").trim();
    const parts = token.split(".");
    if (parts.length !== 3) return null;
    const payload = JSON.parse(atob(parts[1].replace(/-/g, "+").replace(/_/g, "/")));
    if (payload?.role !== "authenticated" || !payload?.sub) return null;      // the public key is role "anon" - no need to ask Supabase
    const { data, error } = await supabase.auth.getUser(token);
    if (error || !data?.user?.id) return null;
    let name = "";
    try {
      const p = await supabase.from("staff_profiles").select("full_name").eq("id", data.user.id).maybeSingle();
      name = String(p?.data?.full_name || "").trim();
    } catch (_e) { /* the name is only a label */ }
    if (!name) name = String(data.user.email || "").split("@")[0] || "Staff";
    return { id: data.user.id, name: name.slice(0, 80) };
  } catch (_e) { return null; }
}

Deno.serve(async (req) => {
  const cors = {
    "Access-Control-Allow-Origin": "*",
    "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  };
  // Expected problems come back as HTTP 200 with ok:false, so the form can show a friendly message and let the
  // customer type the details instead.
  const reply = (body: Record<string, unknown>, status = 200) =>
    new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json" } });
  const soft = (error: string, detail?: string, extra?: Record<string, unknown>) =>
    reply({ ok: false, error, manual: true, ...(detail ? { detail } : {}), ...(extra || {}) });

  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });

  try {
    console.log("read-payment-screenshot: request received");
    const body = await req.json().catch(() => null);
    const image_base64 = String(body?.image_base64 || "").replace(/^data:[^,]+,/, "");
    const mobile = String(body?.mobile || "").replace(/\D/g, "").slice(-10);
    const kindRaw = String(body?.kind || "").trim();
    const kind = /^[a-z_]{2,40}$/.test(kindRaw) ? kindRaw : "";
    if (!image_base64) return soft("No image was received.");
    if (image_base64.length > MAX_BASE64_CHARS) return soft("That image is too large - please upload a normal phone screenshot.");

    const supabase = createClient(SUPABASE_URL, SERVICE_ROLE_KEY);
    const staff = await staffFrom(req, supabase);
    console.log("read-payment-screenshot: caller is", staff ? "staff" : "public", kind ? "(kind " + kind + ")" : "");
    if (!staff && mobile.length !== 10) return soft("Please enter your mobile number first.");   // staff need no customer mobile

    let bytes: Uint8Array;
    try { bytes = Uint8Array.from(atob(image_base64), (c) => c.charCodeAt(0)); } catch (_e) { return soft("That image could not be read."); }
    const kindOfImage = detectImage(bytes);
    if (!kindOfImage) return soft("Please upload a JPG, PNG or WEBP screenshot.");
    console.log("read-payment-screenshot: image ok,", kindOfImage.mime, bytes.length, "bytes");

    // the screenshot is also written to payment_proofs only when the caller says where it is used; the public may only use "hall_public"
    const wantRow = !!kind && (!!staff || kind === "hall_public");

    // daily caps (checked BEFORE the paid AI call)
    const since = new Date(Date.now() - 24 * 3600 * 1000).toISOString();
    if (staff) {
      const mineRes = await supabase.from("payment_proof_reads").select("id", { count: "exact", head: true }).gte("created_at", since).eq("staff_id", staff.id);
      if (mineRes.error) {
        console.log("read-payment-screenshot: usage log not available -", mineRes.error.message);
        return soft("Auto-read is not set up yet.");
      }
      if ((mineRes.count ?? 0) >= STAFF_DAILY_LIMIT) {
        console.log("read-payment-screenshot: staff daily limit reached");
        return soft("Auto-read has reached its limit for today.");
      }
    } else {
      const [allRes, mineRes] = await Promise.all([
        supabase.from("payment_proof_reads").select("id", { count: "exact", head: true }).gte("created_at", since).is("staff_id", null),
        supabase.from("payment_proof_reads").select("id", { count: "exact", head: true }).gte("created_at", since).is("staff_id", null).eq("mobile", mobile),
      ]);
      if (allRes.error || mineRes.error) {
        console.log("read-payment-screenshot: usage log not available -", allRes.error?.message || mineRes.error?.message);
        return soft("Auto-read is not set up yet.");   // fail closed: without the log there would be no daily limit
      }
      if ((allRes.count ?? 0) >= DAILY_LIMIT_ALL || (mineRes.count ?? 0) >= DAILY_LIMIT_PER_MOBILE) {
        console.log("read-payment-screenshot: daily limit reached");
        return soft("Auto-read has reached its limit for today.");
      }
    }
    const { data: logRow } = await supabase.from("payment_proof_reads").insert({ mobile: staff ? (mobile || "staff") : mobile, ok: null, note: "started", staff_id: staff ? staff.id : null }).select("id").single();
    const finishLog = async (ok: boolean, note: string) => { if (logRow?.id) await supabase.from("payment_proof_reads").update({ ok, note }).eq("id", logRow.id); };

    const anthropicHeaders: Record<string, string> = {
      "x-api-key": ANTHROPIC_API_KEY,
      "anthropic-version": "2023-06-01",
      "content-type": "application/json",
    };
    if (ANTHROPIC_WORKSPACE_ID) anthropicHeaders["anthropic-workspace-id"] = ANTHROPIC_WORKSPACE_ID;

    const requestMessages = [{ role: "user", content: [
      { type: "image", source: { type: "base64", media_type: kindOfImage.mime, data: image_base64 } },
      { type: "text", text: PROMPT },
    ] }];
    console.log("read-payment-screenshot: calling Anthropic API…");
    const startedAt = Date.now();
    let thinkingOff = true;
    let aiResp: Response | null = null;
    // deno-lint-ignore no-explicit-any
    let aiData: any = {};
    let netError = "";
    for (let attempt = 1; ; attempt++) {
      aiResp = null; aiData = {}; netError = "";
      try {
        aiResp = await fetch(ANTHROPIC_URL, {
          method: "POST",
          headers: anthropicHeaders,
          body: JSON.stringify({
            model: "claude-sonnet-5",
            max_tokens: thinkingOff ? 900 : 4000,       // without "thinking: disabled" the model may think first, so leave room
            ...(thinkingOff ? { thinking: { type: "disabled" } } : {}),
            messages: requestMessages,
          }),
          signal: AbortSignal.timeout(Math.max(5000, TOTAL_BUDGET_MS - (Date.now() - startedAt))),
        });
        aiData = await aiResp.json().catch(() => ({}));
      } catch (e) {
        netError = (e as Error)?.name === "TimeoutError" ? "timeout" : "network";
        console.log("read-payment-screenshot: could not reach Anthropic (" + netError + ") -", String(e));
      }
      console.log("read-payment-screenshot: Anthropic status", aiResp ? aiResp.status : netError, "(try " + attempt + ")");
      if (aiResp && aiResp.ok) break;
      if (aiResp) console.log("read-payment-screenshot: Anthropic error -", JSON.stringify(aiData));
      const apiMessage = String(aiData?.error?.message || "");
      // (1) the API refuses "thinking: disabled" for this model -> ask once more without it
      if (aiResp && aiResp.status === 400 && thinkingOff && /thinking/i.test(apiMessage) && attempt < MAX_TRIES) {
        console.log("read-payment-screenshot: the API did not accept thinking:disabled - asking again without it");
        thinkingOff = false;
        continue;
      }
      // (2) short, temporary trouble -> wait a little and ask again (not when the limit will take longer than that to clear)
      const temporary = !aiResp || RETRY_STATUSES.includes(aiResp.status);
      if (!temporary || attempt >= MAX_TRIES) break;
      let wait = 1500 * attempt;
      const retryAfter = Number(aiResp?.headers?.get?.("retry-after"));
      if (retryAfter > 0) { if (retryAfter > 6) break; wait = Math.max(wait, retryAfter * 1000); }
      if (Date.now() - startedAt + wait > TOTAL_BUDGET_MS - 8000) break;
      console.log("read-payment-screenshot: trying again in", wait, "ms");
      await sleep(wait);
    }

    // what came out of Claude: a clean reading, or the reason there is none
    let read: ReturnType<typeof cleanRead> | null = null;
    let failure: { error: string; detail?: string } | null = null;
    if (!aiResp || !aiResp.ok) {
      const aiStatus = aiResp ? aiResp.status : 0;
      const apiType = String(aiData?.error?.type || "").replace(/[^a-z_]/g, "").slice(0, 40);
      await finishLog(false, "anthropic " + (aiStatus || netError) + (apiType ? " " + apiType : ""));
      failure = { error: "The screenshot could not be read right now.", detail: whyFailed(aiStatus, String(aiData?.error?.message || ""), netError) };
    } else {
      console.log("read-payment-screenshot: Anthropic ok, stop_reason", aiData?.stop_reason, "usage", JSON.stringify(aiData?.usage || {}));
      const rawText = (aiData?.content || []).map((c: { text?: string }) => c.text || "").join("");
      let parsed;
      try { parsed = JSON.parse(extractJsonBlock(rawText)); } catch (_e) {
        console.log("read-payment-screenshot: reply was not JSON, stop_reason", aiData?.stop_reason, "- first 200 chars -", rawText.slice(0, 200));
        await finishLog(false, "unparseable " + String(aiData?.stop_reason || ""));
        failure = {
          error: "The screenshot could not be read clearly.",
          detail: aiData?.stop_reason === "max_tokens" ? "the AI's answer was cut short" : aiData?.stop_reason === "refusal" ? "the AI declined to read this image" : undefined,
        };
      }
      if (!failure) {
        read = cleanRead(parsed);
        await finishLog(true, "read utr=" + (read.utr ? "yes" : "no") + " amount=" + (read.amount ? "yes" : "no"));
      }
    }

    // keep the screenshot (private bucket). If this fails the reading is still returned.
    // A failed reading keeps the picture only when the caller wants it recorded (the details are then typed by hand).
    let path: string | null = null;
    if (read || wantRow) {
      const now = new Date();
      const p = "reads/" + now.getUTCFullYear() + "-" + String(now.getUTCMonth() + 1).padStart(2, "0") + "/" + crypto.randomUUID() + "." + kindOfImage.ext;
      const up = await supabase.storage.from(BUCKET).upload(p, bytes, { contentType: kindOfImage.mime, upsert: false });
      if (up.error) console.log("read-payment-screenshot: could not store the screenshot -", up.error.message);
      else path = p;
    }

    // the screenshot table (only when the caller said where it is used)
    let proofId: string | null = null;
    if (wantRow && (read || path)) {
      let paidAt: string | null = null;
      if (read?.date) { const d = new Date(read.date + "T" + (read.time || "12:00") + ":00+05:30"); if (!isNaN(d.getTime())) paidAt = d.toISOString(); }
      const ins = await supabase.from("payment_proofs").insert({
        source: staff ? "staff" : "public", created_by: staff ? staff.id : null, created_by_name: staff ? staff.name : null, kind,
        mobile: mobile.length === 10 ? mobile : null, proof_path: path, read_ok: !!read,
        is_payment_screenshot: read ? read.is_payment_screenshot : null, status: read ? read.status : null,
        utr: read?.utr ?? null, amount: read?.amount ?? null, pay_date: read?.date ?? null, pay_time: read?.time ?? null, paid_at: paidAt,
        payer_name: read?.payer_name ?? null, payer_upi_id: read?.payer_upi_id ?? null, payer_mobile: read?.payer_mobile ?? null, payer_account: read?.payer_account ?? null, payer_app: read?.payer_app ?? null,
        payee_name: read?.payee_name ?? null, payee_upi_id: read?.payee_upi_id ?? null, payee_account: read?.payee_account ?? null,
        pay_mode: read?.pay_mode ?? null, txn_id: read?.txn_id ?? null, remark: read?.remark ?? null, notes: read?.notes ?? null,
        read_raw: read,
      }).select("id").single();
      if (ins.error) console.log("read-payment-screenshot: could not write the screenshot table -", ins.error.message);
      else proofId = ins.data?.id ?? null;
    }

    if (failure || !read) return soft(failure?.error || "The screenshot could not be read.", failure?.detail, wantRow ? { proof_id: proofId, proof_path: path } : undefined);
    console.log("read-payment-screenshot: done, stored =", !!path, "proof_id =", proofId);
    return reply({ ok: true, proof_path: path, stored: !!path, ...(wantRow ? { proof_id: proofId } : {}), read });
  } catch (err) {
    console.log("read-payment-screenshot: unhandled error -", String(err));
    return reply({ ok: false, error: "Something went wrong while reading the screenshot.", manual: true }, 500);
  }
});
