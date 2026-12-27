// Emails a member when their mentor's feedback arrives.
//
// Called from the browser with { requestId } right after the database function
// send_mentor_feedback() succeeds, with the mentor's own login token. The member
// and the address are looked up here, and each reply emails only once. The
// feedback itself is not in the email: the member reads it after logging in.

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

    // Only the mentor who wrote this reply can trigger its email.
    const { data: feedback, error } = await admin.from("mentor_feedback")
      .update({ member_notified_at: new Date().toISOString() })
      .eq("request_id", requestId).eq("mentor_id", userData.user.id).is("member_notified_at", null)
      .select("request_id, mentor_name").maybeSingle();
    if (error) throw error;
    if (!feedback) return json({ ok: true, skipped: "already sent or not yours" });

    try {
      const { data: request, error: requestError } = await admin.from("feedback_requests")
        .select("member_id, entry_date").eq("id", requestId).single();
      if (requestError) throw requestError;
      const { data: member, error: memberError } = await admin.from("profiles")
        .select("name, nickname, email, deletion_requested_at").eq("id", request.member_id).maybeSingle();
      if (memberError) throw memberError;
      if (!member?.email || member.deletion_requested_at) return json({ ok: true, skipped: "member not available" });
      await sendMail(
        member.email,
        "Your Korean mentor feedback is here",
        `Hi ${member.nickname || member.name || "there"},\n\n` +
          `${feedback.mentor_name} just sent feedback on your ${request.entry_date} journal entry.\n\nLog in to read it: ${SITE_URL}`,
      );
    } catch (err) {
      // Not sent: release it so the next call can try again.
      await admin.from("mentor_feedback").update({ member_notified_at: null }).eq("request_id", requestId);
      throw err;
    }
    return json({ ok: true });
  } catch (err) {
    console.error("notify-feedback failed:", String(err));
    return json({ error: "SEND_FAILED" }, 500);
  }
});
