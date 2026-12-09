# SynQ — Custom Email (SMTP) Setup

Why this exists: Supabase's built-in email service is rate-limited to a
few emails per hour per project. On SynQ it returns
`429 over_email_send_rate_limit`, which currently blocks:

- Email registration's "check your email" success state,
- Guest → account conversion (it also sends a confirmation email),
- Password-reset emails under any real load.

The app already handles all of these states correctly (clear messages,
Resend buttons with cooldowns). The only missing piece is a real email
sender. **Custom SMTP removes the bottleneck.** Resend is the
recommended provider (simple dashboard, generous free tier at the time
of writing — check their current pricing page).

Time needed: ~15 minutes. You need: owner access to the Supabase
project and a domain you control (for the sender address; see step 2
for the no-domain test option).

---

## Step 1 — Create a Resend account and API key

1. Go to <https://resend.com> and sign up.
2. In the Resend dashboard open **API Keys → Create API Key**.
   - Name: `SynQ Supabase`
   - Permission: **Sending access**
3. Copy the key (starts with `re_`). You will paste it into Supabase in
   step 4. Treat it like a password — never put it in this repo or in
   the app code. It belongs only in the Supabase dashboard.

## Step 2 — Verify a sender domain (recommended)

1. Resend dashboard → **Domains → Add Domain** (e.g. `yourdomain.com`
   or a subdomain like `mail.yourdomain.com`).
2. Resend shows DNS records to add at your DNS provider:
   - an **SPF** TXT record,
   - **DKIM** TXT/CNAME records,
   - (optional but recommended) a **DMARC** TXT record.
3. Add them exactly as shown and wait for the domain status to become
   **Verified** in Resend (usually a few minutes).

No domain handy? For a quick test you can send from Resend's onboarding
address (`onboarding@resend.dev`), but it only delivers to the email
address of the Resend account owner. Real users need the verified
domain — do not skip this step for production.

Pick a sender address on the verified domain, e.g.
`noreply@yourdomain.com`. It does not need a real mailbox behind it.

## Step 3 — Note the Site URL / redirect URLs (already set)

In Supabase: **Authentication → URL Configuration**

- Site URL: `https://synq-iamartya15s-projects.vercel.app`
- Redirect URLs include `https://synq-iamartya15s-projects.vercel.app/**`

These were configured on 9 Dec 2026 and are what confirmation and
password-reset links return to. If the production domain ever changes,
update both places.

## Step 4 — Enter the SMTP settings in Supabase

Supabase Dashboard → project **synq** → **Authentication → Emails →
SMTP Settings** (in the current dashboard UI this lives under
Authentication → Settings → "SMTP Settings" / Emails section):

1. Turn on **Enable custom SMTP**.
2. Fill in:
   - **Sender email:** `noreply@yourdomain.com` (your verified domain)
   - **Sender name:** `SynQ`
   - **Host:** `smtp.resend.com`
   - **Port:** `465` (SSL) — `587` (STARTTLS) also works
   - **Username:** `resend`
   - **Password:** the Resend API key from step 1 (`re_…`)
3. Save.

## Step 5 — Raise the email rate limits

With your own SMTP, Supabase still applies its own per-hour caps until
you raise them: **Authentication → Rate Limits** — set the email send
limit to something sane for your sender plan (e.g. match Resend's
limits), and keep the other auth rate limits in place (they protect
login/registration from abuse).

## Step 6 — Verify end to end

1. Open the live SynQ site, switch to the **Email** tab and register a
   fresh test address you can read.
2. The confirmation email should arrive from your sender address
   within a minute. Open the link → it returns to the site → log in.
3. Also test: **Forgot password?** (reset email) and, as a guest,
   Settings → **Create account** (conversion email).
4. Re-run the QA harness (`node ~/workspace/synq-test-harness/synq_test.mjs`,
   with its local server/proxy up): the register check that was BLOCKED
   by the 429 should now PASS.

If mail does not arrive: check Resend's **Emails** log first (it shows
delivery/bounce per message), then re-check the DNS verification status
and that the Supabase password field holds the API key, not your Resend
login password.

---

## The alternative: do nothing (wait out the built-in limit)

Supabase's built-in sender refills its small quota over time, so a
single registration or reset usually succeeds if you wait (often an
hour or more between bursts). That is acceptable for occasional manual
QA only. It is **not** viable for real users: the second person to
register in the same window hits the 429. The app's behaviour in that
case is deliberate — it explains the limit in plain language and offers
a Resend button with a cooldown once an email is pending.

## What changes once SMTP is on

- Register → verification email → login: fully unblocked.
- Guest → account conversion: unblocked (same account, same data).
- Password reset: reliable.
- Nothing in the app code changes — the flows, messages and Resend
  buttons are already built and tested against the error states.
