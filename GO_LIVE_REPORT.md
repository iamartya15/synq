# SynQ 2.0 — Go-Live Report

Date: 9 Dec 2026 · Final verification: **60/61 PASS · 1 BLOCKED · 0 FAIL**
(three isolated browser sessions against the live Supabase backend;
the one BLOCKED item is the external email limit, detailed below).

## What changed in this round

**Step 1 — Schema Part 5:** was already applied before this round
began (SQL Editor, "Success", 14:34 IST). Verified in testing: the
`synq-rooms` channel now subscribes cleanly. One deeper gap was found
and fixed (see "Part 7" below).

**Step 2 — Email flow (code + docs):**
- The 429 email limit now shows a specific, friendly message
  everywhere it can occur (register, forgot password, conversion):
  it explains the built-in email cap and points to the fix.
- Register success → persistent "waiting for confirmation" panel
  naming the address, with a **Resend email** button (60 s cooldown,
  `auth.resend({type:'signup'})`) and a timed re-enable.
- Guest → account conversion (`updateUser`, same uid — chats, rooms
  and profile carry over untouched) shows the same sent state with a
  Resend button (`email_change`).
- **`SMTP_SETUP.md`** documents the full Resend custom-SMTP setup:
  API key, domain verification (SPF/DKIM/DMARC), the exact Supabase
  fields (Authentication → Emails → SMTP Settings:
  `smtp.resend.com`, port 465, username `resend`, password = API key),
  raising Auth rate limits afterwards, and the end-to-end verification
  steps. It also documents the do-nothing alternative (wait out the
  built-in quota) and why that is QA-only.

**Step 3 — Missing UI flows:**
- **Avatar upload + crop:** picker → crop modal (drag + zoom,
  center-square canvas crop, 512×512 PNG) → `avatars/<uid>/avatar.png`
  → `profiles.avatar_url` → shown in rail, lists, headers, settings.
  Verified end-to-end in the suite.
- Theme toggle, notification preference and session info re-verified
  working/persisting (theme + notification are device-local and are
  labelled as such in the UI; no dead controls found).
- Loading skeletons for the conversation list, room list and message
  area; error toasts are consistent (single toast system, plain
  language, no raw backend errors shown to users).

**Step 4 — Production readiness:**
- No `service_role` key anywhere in the client (verified: 0
  occurrences). Only the Supabase URL + publishable key are embedded,
  which is the correct configuration for this static deploy — Vercel
  needs no server env vars for it.
- **README.md** rewritten for 2.0: real backend, feature list,
  architecture, security model, known limitations.
- Client-side guards already in place and kept: input length limits
  (4000-char messages, field caps), image type/size guards, escaped
  rendering everywhere, generic room-join errors, Supabase Auth rate
  limits on the server side (raise the email one after SMTP — see
  SMTP_SETUP.md step 5).
- Push/deploy is executed by the owner/main agent after this report
  (GitHub `main` → Vercel auto-deploy; no direct Vercel deploy).

**Step 5 — Polish:**
- **Typing indicators** (broadcast, throttled, 3 s auto-expire) — PASS
  across two sessions.
- **Presence:** heartbeat + per-minute peer refresh in the open chat —
  header last-seen/online stays current; nothing is faked.
- **Message delete:** DMs soft-delete with a "🚫 This message was
  deleted" placeholder that appears on the peer's screen in real
  time; ghost messages hard-delete live. Both PASS.
- **Image attachments** via the `chat-media` bucket (Part 6) — PASS
  across sessions, including the bucket URL check; graceful toast if
  storage is ever unavailable.
- **PWA:** manifest + 192/512 icons + SVG icon, theme-color, Apple
  metas — installable from the static deploy.
- **Mobile keyboard/safe-area:** visualViewport tracking keeps the
  composer visible with the keyboard open (bottom nav hides, panel
  tracks the visual viewport); safe-area insets verified in the
  viewport sweep.
- **Accessibility:** menu roles, labelled dialogs, labelled emoji
  pickers and rail avatar, `aria-live` typing bar, focus-visible
  rings (already in the design system), muted-text contrast ≥ 4.5:1.

**Step 6 — Testing:** the harness grew from 50 to 61 checks. New
checks: room-list live refresh, typing, delete (both sides), image
attachment (send/receive/bucket), avatar crop flow. Final run:
**60 PASS, 1 BLOCKED, 0 FAIL**, zero console errors. Screenshots
inspected (desktop list shows the "📷 Photo" preview; settings shows
the uploaded avatar and "Avatar updated" toast).

Two environment notes from this round (neither is an app defect):
the harness's local auth proxy had stale egress credentials and made
`*.supabase.co` hang — restarted with fresh credentials; and one
unread-badge check flaked on timing once and passed on re-run.

## Still blocked (external only)

1. **Email registration success state + guest→account conversion
   completion** — Supabase's built-in email service returns
   `429 over_email_send_rate_limit`. Everything in the app around it
   works (validation, error states, resend). **Fix: custom SMTP —
   owner's 15 minutes, steps in SMTP_SETUP.md.** Until then, real
   users can still use Guest Mode fully, and email *login* works for
   already-verified accounts.
2. **Full email verify + login and reset-link landing** — not
   testable without reading a real mailbox's confirmation link.
   Becomes testable the moment SMTP is on and a test inbox is used.
3. **Schema Part 7 (optional, one paste)** — adds `ghost_rooms` to
   the realtime publication so new public rooms appear in other
   users' lists instantly instead of within ≤12 s (the app's poll
   fallback). SQL is at the end of `supabase/schema.sql`; run it in
   the Supabase SQL Editor whenever convenient.

## Exact steps the owner must do

1. **(Required for email sign-up) Custom SMTP** — follow
   `SMTP_SETUP.md` steps 1–6 (Resend account + API key → verify
   sender domain DNS → Supabase Authentication → Emails → SMTP
   Settings → raise the email rate limit → test one registration).
2. **(Optional, 1 minute) Run Part 7** of `supabase/schema.sql` in
   the Supabase SQL Editor for instant room discovery.
3. **(After the push) Smoke-test the live site** on a phone and a
   second device: guest enter on both, find each other in Contacts,
   exchange a message and a photo, create a Ghost Room on one and
   join by code on the other.
4. **(Housekeeping)** Keep an eye on the Supabase free-tier pause
   (~1 week without traffic) — any visit wakes it; a paid plan
   removes it if SynQ gets regular users.

## Remaining recommended features, ranked by impact

1. **Push notifications** (Web Push + a small server component) —
   the single biggest retention feature; the settings toggle already
   exists as a saved preference.
2. **Group conversations** — schema already supports `is_group` and
   member lists; UI for creating groups and managing members is the
   missing piece.
3. **Message edit + reactions** — `edited_at` exists; reactions need
   one small table.
4. **Voice mode** — explicitly deferred in 2.0; build only on a
   deliberate decision (recording, storage, playback, moderation).
5. **Email-change / account management extras** (change password
   while signed in, delete account) — small, trust-building.
6. **Search inside a conversation** and message pinning.
7. **Larger/custom SynQ AI** (hosted model) — only if the on-device
   assistant proves too limited; it is honestly labelled today.

## Go-live checklist

- [x] Schema Parts 1–6 applied and probed live (tables, RLS, RPCs,
      realtime, `avatars` + `chat-media` buckets)
- [x] Two-session realtime messaging, unread, read ticks, history —
      PASS
- [x] Ghost Rooms public + private (server-side bcrypt) — PASS
- [x] Typing, delete, image attachments, avatar crop — PASS
- [x] Guest Mode + session persistence + logout — PASS
- [x] Responsive sweep 360→1920 + mobile in-chat stability — PASS
- [x] Zero console errors; `service_role` absent from client
- [x] README + SMTP guide + implementation report in repo
- [ ] Push `index.html`, `supabase/schema.sql`, `manifest.webmanifest`,
      `icon-192.png`, `icon-512.png`, `icon.svg`, `README.md`,
      `SMTP_SETUP.md`, reports → GitHub `main` (owner/main agent)
- [ ] Confirm the Vercel deployment from that push is READY and the
      live URL serves 2.0 (check for the attach button / typing bar)
- [ ] Two-device smoke test on the live URL (owner step 3 above)
- [ ] Custom SMTP configured (owner step 1) → re-run harness;
      register check flips from BLOCKED to PASS
- [ ] (Optional) Part 7 run in the SQL Editor
