// Poton's Number Quest: BCL payment webhook
// BCL calls this after a payment. It checks the order with the BCL API,
// saves the purchase, and emails the buyer an invite to create their password.
//
// Secrets to set (Supabase > Edge Functions > Secrets):
//   WEBHOOK_KEY    a long random text you make up; also put it in the BCL webhook URL (?key=...)
//   BCL_API_TOKEN  BCL > Platform Setup > Integrations > Developer > API tokens (API Read)
//   BCL_FORM_ID    (optional) the BCL form id, so only this product unlocks the game
//   SITE_URL       where the game lives, e.g. https://mrperol.github.io/poton-number-quest/
//   BCL_TEST_MODE  set to "true" only while testing with BCL Test Mode; delete it before launch
// SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY are provided by Supabase automatically.

import { createClient } from "npm:@supabase/supabase-js@2";

const admin = createClient(
  Deno.env.get("SUPABASE_URL")!,
  Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
);
const KEY = Deno.env.get("WEBHOOK_KEY") ?? "";
const TOKEN = Deno.env.get("BCL_API_TOKEN") ?? "";
const FORM_ID = Deno.env.get("BCL_FORM_ID") ?? "";
const SITE = Deno.env.get("SITE_URL") ?? "";
const TEST = Deno.env.get("BCL_TEST_MODE") === "true";

const reply = (text: string, status = 200) => new Response(text, { status });

Deno.serve(async (req) => {
  const url = new URL(req.url);
  if (req.method !== "POST" || !KEY || url.searchParams.get("key") !== KEY) {
    return reply("not found", 404);
  }

  let body: any;
  try { body = await req.json(); } catch { return reply("bad json", 400); }
  if (body?.event !== "payment-success") return reply("ignored");

  const order = body?.data?.main_data?.order_number;
  if (!order) return reply("no order number", 400);

  // BCL webhooks are not signed, so confirm the order directly with the BCL API.
  const res = await fetch(`https://api.bcl.my/v1/${TEST ? "transaction" : "transactions"}/${encodeURIComponent(order)}`, {
    headers: {
      Authorization: `Bearer ${TOKEN}`,
      Accept: "application/json",
      "User-Agent": "PotonNumberQuest/1.0",
    },
  });
  if (!res.ok) return reply(`bcl lookup failed ${res.status}`, 502);
  const json = await res.json();
  const d = TEST ? json?.data?.transaction : json?.data;
  const m = d?.main_data ?? d;
  if (!m?.is_paid) return reply("not paid");
  if (FORM_ID && String(d?.formable_id) !== FORM_ID) return reply("different product");

  const email = String(m.payer_email ?? "").trim().toLowerCase();
  if (!email) return reply("no email", 400);

  const { error: dbErr } = await admin.from("purchases").upsert(
    { order_number: String(m.order_number), email, amount: m.amount ?? null },
    { onConflict: "order_number" },
  );
  if (dbErr) return reply(`db error: ${dbErr.message}`, 500);

  // New buyer: send an invite email. Existing account: nothing to send, they just sign in.
  const { error: invErr } = await admin.auth.admin.inviteUserByEmail(email, { redirectTo: SITE });
  if (invErr && !/already|registered|exists/i.test(invErr.message)) {
    return reply(`invite error: ${invErr.message}`, 500);
  }
  return reply("ok");
});
