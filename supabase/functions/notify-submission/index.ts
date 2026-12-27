// Emails the assigned mentor when a member asks for Korean mentor feedback.
//
// Called from the browser with { requestId } right after the database function
// request_mentor_feedback() succeeds, with the member's own login token. The
// mentor and the deadline are looked up here, and each request emails only once.
// The email has no diary text or question, and no member name or address.

import nodemailer from "npm:nodemailer@^7";
import { createClient } from "npm:@supabase/supabase-js@2";

const SMTP_USERNAME = Deno.env.get("SMTP_USERNAME");
const SMTP_PASSWORD = Deno.env.get("SMTP_PASSWORD");
const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
const SERVICE_ROLE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const SITE_URL = "https://engkorkorean.com/";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...corsHeaders, "Content-Type": "application/json" } });

const sendMail = (to: string, subject: string, text: string) =>
  nodemailer.createTransport({
    host: "smtp.gmail.com", port: 465, secure: true,
    auth: { user: SMTP_USERNAME, pass: SMTP_PASSWORD },
  }).sendMail({ from: `"EngKor" <${SMTP_USERNAME}>`, to, subject, text });

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { headers: corsHeaders });
  if (req.method !== "POST") return json({ error: "Method not allowed" }, 405);
  if (!SMTP_USERNAME || !SMTP_PASSWORD) return json({ error: "SMTP secrets are not set on this function" }, 500);

  try {
    const token = (req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, "");
    const admin = createClient(SUPABASE_URL, SERVICE_ROLE_KEY);
    const { data: userData } = await admin.auth.getUser(token);
    if (!userData?.user) return json({ error: "NOT_SIGNED_IN" }, 401);

    const { requestId } = await req.json();
    if (typeof requestId !== "string" || !/^[0-9a-f-]{36}$/.test(requestId)) return json({ error: "INVALID_REQUEST" }, 400);

    // Claim the notification first, so repeated calls can't send it twice.
    const { data: request, error } = await admin.from("feedback_requests")
      .update({ mentor_notified_at: new Date().toISOString() })
      .eq("id", requestId).eq("member_id", userData.user.id).eq("status", "waiting").is("mentor_notified_at", null)
      .select("id, mentor_id, entry_date, due_at").maybeSingle();
    if (error) throw error;
    if (!request) return json({ ok: true, skipped: "already sent or not open" });

    try {
      const { data: mentor, error: mentorError } = await admin.from("profiles")
        .select("name, email").eq("id", request.mentor_id).eq("role", "leader").maybeSingle();
      if (mentorError) throw mentorError;
      if (!mentor?.email) throw new Error("mentor email not found");
      const due = new Date(request.due_at).toLocaleString("en-US", { timeZone: "Asia/Seoul", dateStyle: "long", timeStyle: "short" });
      await sendMail(
        mentor.email,
        "[EngKor] New feedback request for you",
        `Hi ${mentor.name},\n\nA learner asked for your feedback on their ${request.entry_date} journal entry.\n\n` +
          `Please reply by: ${due} (KST)\n\nOpen your requests: ${SITE_URL}`,
      );
    } catch (err) {
      // Not sent: release it so the next call can try again.
      await admin.from("feedback_requests").update({ mentor_notified_at: null }).eq("id", request.id);
      throw err;
    }
    return json({ ok: true });
  } catch (err) {
    console.error("notify-submission failed:", String(err));
    return json({ error: "SEND_FAILED" }, 500);
  }
});
