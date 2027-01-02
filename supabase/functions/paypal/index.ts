// Monthly PayPal subscription: everything that talks to PayPal is in this one function.
//
// Members (with their log-in token):
//   { action: "create", country }          -> { url }    PayPal page to approve on
//   { action: "confirm", subscriptionId }  -> { state }  back from PayPal: checks, then starts the payment
//   { action: "cancel" }                   -> { state }  no more charges, paid until the period ends
// PayPal (webhook, recognised by its paypal-transmission-id header): renewals,
// failed payments, cancellations made on PayPal, and refunds.
//
// Approving on PayPal doesn't charge anyone yet (user_action CONTINUE). "confirm"
// activates it, so someone who already has a plan is never charged twice.
// What gets saved always comes from asking PayPal again, never from the browser
// or the webhook body, so repeated or out-of-order calls are harmless.
//
// Deploy with "Verify JWT" OFF: PayPal calls without a log-in. Members are
// checked below with their token, PayPal with its signature.
// Secrets: PAYPAL_CLIENT_ID, PAYPAL_SECRET, PAYPAL_API_BASE, PAYPAL_WEBHOOK_ID,
// SMTP_USERNAME, SMTP_PASSWORD.

import nodemailer from "npm:nodemailer@^7";
import { createClient } from "npm:@supabase/supabase-js@2";

const env = (name: string) => Deno.env.get(name) || "";
const API = env("PAYPAL_API_BASE");
const MODE = API.includes("sandbox") ? "sandbox" : "live";
const db = createClient(env("SUPABASE_URL"), env("SUPABASE_SERVICE_ROLE_KEY"));

// No paid plan here until the VAT question is settled: EU 27 and the UK.
const BLOCKED = "AT BE BG HR CY CZ DK EE FI FR DE GR HU IE IT LV LT LU MT NL PL PT RO SK SI ES SE GB".split(" ");
// Both the country the page reports and the one the connection shows must be allowed.
// If neither is known, nobody can pay: better than letting a blocked country through.
function checkCountry(...found: unknown[]) {
  const known = found.filter((c) => typeof c === "string" && /^[A-Z]{2}$/.test(c) && c !== "XX");
  if (!known.length) throw new Stop("REGION_UNKNOWN");
  if (known.some((c) => BLOCKED.includes(c as string))) throw new Stop("REGION_BLOCKED");
}
const SITES = /^https:\/\/(engkorkorean\.com|www\.engkorkorean\.com|([a-z0-9-]+\.)?engkor\.pages\.dev)$/;

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...CORS, "Content-Type": "application/json" } });

// Expected outcomes the page explains to the member. Sent as { error: code }.
class Stop extends Error {}

// ---- PayPal ----
async function paypal(path: string, body?: unknown, requestId?: string): Promise<any> {
  const login = await fetch(`${API}/v1/oauth2/token`, {
    method: "POST",
    headers: { Authorization: `Basic ${btoa(`${env("PAYPAL_CLIENT_ID")}:${env("PAYPAL_SECRET")}`)}` },
    body: new URLSearchParams({ grant_type: "client_credentials" }),
  });
  if (!login.ok) throw new Error(`PayPal login failed: ${login.status}`);
  const { access_token } = await login.json();
  const res = await fetch(API + path, {
    method: body ? "POST" : "GET",
    headers: {
      Authorization: `Bearer ${access_token}`,
      "Content-Type": "application/json",
      ...(requestId ? { "PayPal-Request-Id": requestId } : {}),
    },
    body: body ? JSON.stringify(body) : undefined,
  });
  const text = await res.text();
  if (!res.ok) throw new Error(`PayPal ${path}: ${res.status} ${res.headers.get("paypal-debug-id")} ${text.slice(0, 500)}`);
  return text ? JSON.parse(text) : null;
}
const subscriptionPath = (id: string) => `/v1/billing/subscriptions/${encodeURIComponent(id)}`;

async function cancelAtPayPal(id: string, reason: string) {
  try {
    await paypal(`${subscriptionPath(id)}/cancel`, { reason });
  } catch (err) {
    // Already canceled is fine. Anything else is a real failure.
    const { status } = await paypal(subscriptionPath(id));
    if (status !== "CANCELLED" && status !== "EXPIRED") throw err;
  }
}

// ---- database ----
function must<T>({ data, error }: { data: T; error: any }): T {
  if (error) throw new Error(error.message);
  return data;
}
async function setting(key: string): Promise<string | null> {
  const row = must(await db.from("app_settings").select("value").eq("key", key).maybeSingle());
  return row ? row.value : null;
}

// The PayPal plan for today's price. Made on first use and remembered, so a new
// price only needs a change in app_settings. Members keep the plan they joined with.
async function planId(): Promise<string> {
  const price = Number(await setting("price_usd"));
  if (!(price > 0)) throw new Error("price_usd is not set");
  const key = `paypal_plan:${MODE}:${price.toFixed(2)}`;
  const known = await setting(key);
  if (known) return known;
  const product = await paypal("/v1/catalogs/products", { name: "EngKor Paid", type: "SERVICE" }, `engkor-product-${MODE}`);
  const plan = await paypal("/v1/billing/plans", {
    product_id: product.id,
    name: `EngKor Paid, $${price.toFixed(2)} a month`,
    status: "ACTIVE",
    billing_cycles: [{
      frequency: { interval_unit: "MONTH", interval_count: 1 },
      tenure_type: "REGULAR",
      sequence: 1,
      total_cycles: 0, // until canceled
      pricing_scheme: { fixed_price: { value: price.toFixed(2), currency_code: "USD" } },
    }],
    payment_preferences: { auto_bill_outstanding: false, payment_failure_threshold: 3 },
  }, `engkor-${key}`);
  must(await db.from("app_settings").upsert(
    { key, value: plan.id, note: "PayPal 상품 ID. 자동으로 저장돼요. 지우거나 바꾸지 않아요" },
    { onConflict: "key", ignoreDuplicates: true },
  ));
  return (await setting(key)) || plan.id;
}

// ---- email to the team ----
async function tellTeam(subject: string, lines: string[]) {
  try {
    const user = env("SMTP_USERNAME");
    await nodemailer
      .createTransport({ host: "smtp.gmail.com", port: 465, secure: true, auth: { user, pass: env("SMTP_PASSWORD") } })
      .sendMail({ from: `"EngKor" <${user}>`, to: user, subject: `[EngKor]${MODE === "sandbox" ? "[TEST]" : ""} ${subject}`, text: lines.join("\n") });
  } catch (err) {
    console.error("team email failed", err);
  }
}

// Reads the subscription from PayPal and saves it. Returns its status in our
// database, or PROCESSING while the first payment is still on its way.
async function sync(id: string): Promise<string> {
  const sub = await paypal(subscriptionPath(id));
  const info = sub.billing_info || {}, paid = info.last_payment;
  const plans = must(await db.from("app_settings").select("value").like("key", "paypal_plan:%")) as any[];
  const ours = !sub.plan_overridden && plans.some((p) => p.value === sub.plan_id) && /^[0-9a-f-]{36}$/.test(sub.custom_id || "");
  const over = sub.status === "CANCELLED" || sub.status === "EXPIRED";
  if (!over && !["ACTIVE", "SUSPENDED"].includes(sub.status)) return "NOT_APPROVED";
  const failing = sub.status === "SUSPENDED" || info.failed_payments_count > 0;

  let result = "NO_MEMBER";
  if (ours) {
    result = must(await db.rpc("apply_paypal_subscription", {
      p_member: sub.custom_id,
      p_subscription: id,
      p_state: over ? "ended" : failing ? "payment_failed" : "active",
      p_price: paid ? Number(paid.amount.value) : 0,
      p_currency: paid ? paid.amount.currency_code : "USD",
      p_paid_at: paid ? paid.time : null,
      p_next_billing: info.next_billing_time || null,
    })) as string;
  }
  if (result === "NOT_PAID") {
    if (over) return "expired";
    if (!failing) return "PROCESSING";
    await cancelAtPayPal(id, "The first payment did not go through");
    return "FIRST_PAYMENT_FAILED";
  }
  // Nobody can use this one, so stop it. Returning the money stays a person's decision.
  if ((result === "NO_MEMBER" || result === "DUPLICATE" || result === "expired") && !over) {
    await cancelAtPayPal(id, "This subscription is not linked to an open EngKor plan");
    if (paid && result !== "expired") {
      await tellTeam("Refund needed: subscription stopped", [
        result === "DUPLICATE" ? "This member already had a plan, so a second one was canceled." : "This subscription has no EngKor member or an unknown plan, so it was canceled.",
        "Please check the payment in PayPal and refund it.",
        `PayPal subscription: ${id}`,
        `Amount: ${paid.amount.value} ${paid.amount.currency_code}`,
      ]);
    }
  }
  return result;
}

// ---- members ----
const liveSubscription = async (member: string) =>
  must(await db.from("subscriptions").select("provider_subscription_id,status,current_period_end")
    .eq("member_id", member).eq("provider", "paypal").neq("status", "expired").maybeSingle());

// Stops here when the member already has a plan, after checking with PayPal.
async function refuseSecondPlan(member: string) {
  const live = await liveSubscription(member);
  if (!live) return;
  const status = await sync(live.provider_subscription_id);
  if (status === "cancel_scheduled") throw new Stop("PERIOD_NOT_OVER");
  if (status !== "expired") throw new Stop("ALREADY_SUBSCRIBED");
}

async function create(member: any, body: any, req: Request) {
  const site = req.headers.get("Origin") || "";
  if ((await setting("payments_open")) !== "on") throw new Stop("PAYMENTS_CLOSED");
  checkCountry(body.country, req.headers.get("cf-ipcountry"));
  if (!SITES.test(site)) throw new Stop("BAD_SITE");
  await refuseSecondPlan(member.id);
  const sub = await paypal("/v1/billing/subscriptions", {
    plan_id: await planId(),
    custom_id: member.id,
    application_context: {
      brand_name: "EngKor",
      locale: "en-US",
      shipping_preference: "NO_SHIPPING",
      user_action: "CONTINUE",
      payment_method: { payer_selected: "PAYPAL", payee_preferred: "IMMEDIATE_PAYMENT_REQUIRED" },
      return_url: `${site}/?paypal=done`,
      cancel_url: `${site}/?paypal=cancel`,
    },
  });
  return { url: sub.links.find((l: any) => l.rel === "approve").href };
}

async function confirm(member: any, body: any) {
  const id = String(body.subscriptionId || "");
  if (!/^I-[A-Z0-9]{6,30}$/.test(id)) throw new Stop("NOT_FOUND");
  const sub = await paypal(subscriptionPath(id));
  if (sub.custom_id !== member.id) throw new Stop("NOT_FOUND");
  if (sub.status === "APPROVED") {
    await refuseSecondPlan(member.id);
    try {
      await paypal(`${subscriptionPath(id)}/activate`, { reason: "Approved by the member" });
    } catch (err) {
      // The same page opened twice: the other one may have activated it already.
      if ((await paypal(subscriptionPath(id))).status === "APPROVED") throw err;
    }
  }
  return { state: await sync(id) };
}

async function cancel(member: any) {
  const live = await liveSubscription(member.id);
  if (!live) return { state: "expired" };
  await cancelAtPayPal(live.provider_subscription_id, "Canceled by the member on EngKor");
  return { state: await sync(live.provider_subscription_id) };
}

async function forMember(req: Request) {
  const token = (req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, "");
  const { data } = await db.auth.getUser(token);
  if (!data.user) return json({ error: "NOT_AUTHENTICATED" }, 401);
  const member = must(await db.from("profiles").select("id,role,deletion_requested_at").eq("id", data.user.id).maybeSingle());
  const body = await req.json().catch(() => ({}));
  try {
    if (!member || member.role === "leader") throw new Stop("MEMBERS_ONLY");
    if (body.action === "cancel") return json(await cancel(member));
    if (member.deletion_requested_at) throw new Stop("ACCOUNT_DELETION_PENDING");
    if (body.action === "create") return json(await create(member, body, req));
    if (body.action === "confirm") return json(await confirm(member, body));
    return json({ error: "UNKNOWN_ACTION" }, 400);
  } catch (err) {
    if (err instanceof Stop) return json({ error: err.message });
    throw err;
  }
}

// ---- PayPal webhook ----
async function recordPayment(sale: any) {
  const id = sale.billing_agreement_id;
  const sub = await paypal(subscriptionPath(id));
  const member = /^[0-9a-f-]{36}$/.test(sub.custom_id || "") ? sub.custom_id : null;
  if (!member) return;
  const { data: account } = await db.auth.admin.getUserById(member);
  const profile = must(await db.from("profiles").select("name").eq("id", member).maybeSingle());
  const added = must(await db.from("subscription_payments").upsert({
    member_id: member,
    email: account?.user?.email ?? null,
    name: profile?.name ?? null,
    provider: "paypal",
    provider_subscription_id: id,
    provider_payment_id: sale.id,
    amount: Number(sale.amount.total),
    currency: sale.amount.currency,
    paid_at: sale.create_time,
  }, { onConflict: "provider,provider_payment_id", ignoreDuplicates: true }).select("id")) as any[];
  if (added.length) {
    await tellTeam(`New payment: ${sale.amount.total} ${sale.amount.currency}`, [
      `Name: ${profile?.name ?? "(unknown)"}`, `Email: ${account?.user?.email ?? "(unknown)"}`, `PayPal payment: ${sale.id}`, `PayPal subscription: ${id}`,
    ]);
  }
}

async function recordRefund(type: string, refund: any) {
  const payment = refund.sale_id || refund.id;
  const known = must(await db.from("subscription_payments").select("amount").eq("provider", "paypal").eq("provider_payment_id", payment).maybeSingle());
  const back = Math.abs(Number(refund.amount?.total));
  if (!known || (type === "PAYMENT.SALE.REFUNDED" && back < Number(known.amount))) {
    await tellTeam("Refund to check by hand", [
      known ? "Only part of the payment was refunded, so the plan stays open." : "This refund doesn't match any saved subscription payment.",
      `PayPal payment: ${payment}`, `Amount: ${back}`,
    ]);
    return;
  }
  const ended = must(await db.rpc("refund_paypal_payment", { p_payment: payment, p_refunded_at: refund.create_time || new Date().toISOString() }));
  if (ended) await cancelAtPayPal(ended as string, "The payment was refunded");
  await tellTeam("Payment refunded", [ended ? "The paid plan ended right away and won't renew." : "It was an earlier payment, so the current plan stays open.", `PayPal payment: ${payment}`]);
}

async function forPayPal(req: Request) {
  const event = await req.json();
  const h = (name: string) => req.headers.get(`paypal-${name}`);
  const check = await paypal("/v1/notifications/verify-webhook-signature", {
    auth_algo: h("auth-algo"), cert_url: h("cert-url"), transmission_id: h("transmission-id"),
    transmission_sig: h("transmission-sig"), transmission_time: h("transmission-time"),
    webhook_id: env("PAYPAL_WEBHOOK_ID"), webhook_event: event,
  });
  if (check.verification_status !== "SUCCESS") return json({ error: "BAD_SIGNATURE" }, 400);

  const key = { provider: "paypal", event_id: event.id };
  must(await db.from("payment_events").upsert({ ...key, event_type: event.event_type }, { onConflict: "provider,event_id", ignoreDuplicates: true }));
  const seen = must(await db.from("payment_events").select("processed_at").match(key).single()) as any;
  if (seen.processed_at) return json({ ok: true });

  const type = String(event.event_type), r = event.resource || {};
  if (type === "PAYMENT.SALE.COMPLETED" && r.billing_agreement_id) {
    await recordPayment(r);
    // PayPal can announce the payment a moment before the subscription shows it. An error here makes PayPal send it again.
    if ((await sync(r.billing_agreement_id)) === "PROCESSING") throw new Error("payment not visible on the subscription yet");
  } else if (type === "PAYMENT.SALE.REFUNDED" || type === "PAYMENT.SALE.REVERSED") {
    await recordRefund(type, r);
  } else if (/^BILLING\.SUBSCRIPTION\.(ACTIVATED|UPDATED|CANCELLED|SUSPENDED|EXPIRED|PAYMENT\.FAILED)$/.test(type)) {
    await sync(r.id);
  }
  must(await db.from("payment_events").update({ processed_at: new Date().toISOString() }).match(key));
  return json({ ok: true });
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { headers: CORS });
  if (req.method !== "POST") return json({ error: "METHOD_NOT_ALLOWED" }, 405);
  if (!API || !env("PAYPAL_CLIENT_ID") || !env("PAYPAL_SECRET")) return json({ error: "PayPal secrets are not set" }, 500);
  try {
    return req.headers.has("paypal-transmission-id") ? await forPayPal(req) : await forMember(req);
  } catch (err) {
    console.error(err);
    return json({ error: "SERVER_ERROR" }, 500); // PayPal tries again later
  }
});
