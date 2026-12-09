# SynQ — Custom Email (SMTP) Setup

**Status: DONE — live since 9 Dec 2026.** SynQ sends its auth emails
(sign-up confirmation, password reset, guest→account conversion)
through **Gmail SMTP** using the project owner's Gmail account.
No custom domain is required. This replaced Supabase's built-in email
service, which is limited to ~2 emails/hour and returned
`429 over_email_send_rate_limit` on registration.

Verified end-to-end on 9 Dec 2026: sign-up with no 429 → confirmation
email arrived from `SynQ <owner Gmail>` with subject
"Confirm your email for SynQ" → link verified the account → login
worked → Settings showed "Registered account". The password-reset
email also arrived, subject "Reset your SynQ password". Note:
Supabase enforces a 60-second minimum interval between emails to the
same user even with custom SMTP — a repeat request inside that window
returns a rate-limit error, and the app now words that case as
"wait a minute" rather than blaming the old built-in service.

---

## What is configured (Supabase project `synq`)

Supabase Dashboard → **Authentication → Emails → SMTP Settings**:

- **Enable custom SMTP:** ON
- **Sender email:** the owner's Gmail address
- **Sender name:** `SynQ`
- **Host:** `smtp.gmail.com`
- **Port:** `587`
- **Username:** the owner's Gmail address
- **Password:** a Google **App Password** named `SynQ SMTP`
  (Google Account → Security → App passwords; requires 2-Step
  Verification, which is on). The app password exists ONLY in the
  Supabase dashboard field and in the Google account's app-password
  list. It is never stored in this repo or in the app code.

**Authentication → Rate Limits:** "Rate limit for sending emails" is
set to **100 emails/hour** (it became editable once custom SMTP was
enabled; the built-in service had forced 2/hour).

**Authentication → Emails → Templates** (editable only with custom
SMTP on; bodies are the Supabase defaults, subjects customised):

- Confirm sign up → subject: **Confirm your email for SynQ**
- Reset password → subject: **Reset your SynQ password**

**URL Configuration** (unchanged): Site URL
`https://synq-iamartya15s-projects.vercel.app`, redirect URLs include
`https://synq-iamartya15s-projects.vercel.app/**` — confirmation and
reset links return to the live site.

## Limits of this setup

- Gmail's own sending cap is ~500 emails/day for a normal account.
  Fine for SynQ's current scale; the Supabase cap is 100/hour.
- Mail comes from the owner's Gmail address (shown as "SynQ" in the
  From name). For a branded sender like `noreply@synq…` you need a
  custom domain — see the Resend path below.

## If it breaks

1. Check the Google account's app-password list still contains
   `SynQ SMTP` (revoking it or changing the Google password can kill
   SMTP access). Recreate it and paste the new value into the
   Supabase SMTP password field.
2. Confirm custom SMTP is still ON and the rate limit is still 100/h.
3. Test with a fresh sign-up; the confirmation mail should arrive
   within a minute.

## Scaling up later: Resend + custom domain (optional)

When SynQ outgrows Gmail's cap or wants a branded sender:

1. Create a Resend account, add and verify your domain
   (SPF + DKIM + DMARC DNS records Resend shows you).
2. Create a Sending-access API key.
3. In Supabase SMTP Settings switch to: Host `smtp.resend.com`,
   Port `465`, Username `resend`, Password = the API key,
   Sender email on your verified domain, Sender name `SynQ`.
4. Match the Supabase email rate limit to the Resend plan and
   re-run the verification below.

## Verify end to end (any time)

1. Register a fresh test address on the live site (Email tab).
2. Confirmation email arrives from `SynQ` → open the link → log in →
   Settings → Account shows **Registered account**.
3. Test **Forgot password** the same way.
