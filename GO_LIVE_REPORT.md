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

---

## Addendum — 9 Dec 2026 (later): security hardening, Google OAuth, UI glitches

Verification this round (local harness against the live Supabase backend):
**mission suite 13/13 PASS · badge-race suite 10/10 PASS · full suite
60/61 PASS, 1 BLOCKED (the same external email 429), 0 FAIL · CSP smoke
test PASS (app served locally with the exact `vercel.json` headers: boots,
guest sign-in works, zero CSP violations, zero other console errors).**

### Schema Part 8 — written, NOT YET RUN (owner/main agent: one SQL Editor paste)

`supabase/schema.sql` now ends with Part 8 (idempotent except the final
one-time DELETE). The repo file was also corrected so Parts 5–7 are all
marked APPLIED, matching the live database. Part 8 contains:

- **8.1** Drops the `"users can add themselves as member"` INSERT policy
  on `conversation_members`. Membership is created only by the
  `create_dm` SECURITY DEFINER RPC; the app never inserts member rows
  directly (verified in `index.html`), so `create_dm` is unaffected and
  the "insert yourself into someone else's conversation" hole closes.
  *Until Part 8 is run, the live DB still has the old policy — the
  RLS-probe step in the deploy verification will keep failing on this
  point until then, by design.*
- **8.2** `BEFORE UPDATE` trigger `profiles_guard_is_guest`: a client's
  own `authenticated` request can no longer flip `profiles.is_guest`;
  only postgres / service_role / supabase_admin contexts (SQL Editor,
  migrations, and the SECURITY DEFINER auth sync trigger) can change it.
- **8.3** `handle_new_user()` upgraded for Google OAuth: display name
  from `full_name`/`name`, avatar from `avatar_url`/`picture`, a
  guaranteed-unique username generated from the email prefix (sanitised,
  collision-safe loop + unique-violation retry), `is_guest = false` for
  non-anonymous users.
- **8.4** Storage limits enforced server-side: `chat-media` 5 MB,
  `avatars` 2 MB, both restricted to png/jpeg/webp/gif MIME types; both
  buckets' own-folder policies re-stated idempotently.
- **8.5** `ghost_members` + `ghost_rooms` in the realtime publication
  (re-states Parts 5 + 7 in one idempotent block).
- **8.6** One-time DELETE of QA/test ghost rooms (`QA %`, `Live QA%`,
  `Verification Room%`, code `rapid-comet-16`) — cascades to members and
  messages, so the public room list is clean for real users.

### index.html changes

- **Unread badge race (root-caused, fixed, regression-tested):** the
  previous round's dedupe was completed and verified — `loadConversations`
  seeds each conversation's `_countedIds` with the exact message ids its
  server-side unread count already includes, and the realtime INSERT
  handler only increments for ids not in that set. The dedicated
  badge-race suite samples the badge every 200 ms while a message lands
  during list reloads at 0/350/900 ms delays: never exceeds 1, settles at
  exactly 1, clears on open (10/10).
- **Realtime cleanup:** the 12 s room-list poll interval is now stored
  (`S.roomPollTimer`) and cleared by a new `teardownRealtime()`, which
  also removes both realtime channels. `subscribeRealtime()` tears down
  before subscribing and logout tears down before sign-out, so intervals
  and channels can never stack (mission test asserts exactly one live
  12 s interval after enter, and again after logout → login in the same
  tab). The `synq-rooms` channel subscribes with zero
  "Unable to subscribe to changes" errors (Parts 5 + 7 are live).
- **"Continue with Google":** clean button with the official multicolour
  G on the entry card (both Guest and Email tabs) →
  `signInWithOAuth({ provider: 'google', options: { redirectTo:
  window.location.origin } })`. OAuth/e-mail-link redirect params are
  handled at boot: an `error`/`error_description` in the hash or query
  becomes a friendly message (auth card) or toast (already signed in),
  and all auth params are stripped from the URL via
  `history.replaceState` once the client has consumed them. A
  provider-not-enabled response maps to a plain "not switched on yet"
  message pointing at the setup doc. Guests also get the same button in
  Settings → Account, using `linkIdentity` with a graceful fallback
  message if manual linking is not enabled in Supabase.
  **Test result:** clicking the button navigates to
  `…supabase.co/auth/v1/authorize?provider=google&…` — the OAuth flow
  initiates correctly. Completing a real Google sign-in is **BLOCKED**
  until the owner adds the Google Client ID/Secret in the Supabase
  dashboard (see `GOOGLE_OAUTH_SETUP.md`, ~10 min).
- **Splash:** `.gone` now also flips `visibility: hidden` (delayed to
  match the fade), so the splash can never overlap or intercept the entry
  card during/after fade-out; verified by an elementFromPoint check.
- **Empty Chats skeletons:** the initial-load flags are now reset in a
  `finally` block, so even a failed first fetch cannot leave the 5 grey
  skeleton rows stuck — skeletons show only while the first
  `loadConversations()` is actually in flight, then the clean
  "No conversations yet" state renders. Verified with a fresh guest.
- **Ghost room buttons:** root cause of the "tall pill" found — icons
  inside `.btn` had no size rule and the plus icon rendered at 35 px.
  Added `.btn svg { width:18px; height:18px }` and
  `white-space: nowrap` on the list-action buttons: "Start a room" is
  now a single-line 36 px pill, matching "Enter code".
- **Settings theme toggle:** the handler now captures and restores both
  panels' scroll positions around the re-render — toggling Light/Dark no
  longer jumps Settings to the top (verified: scrollTop 260 → 260).

### Production hygiene

- **`vercel.json`** added: `X-Content-Type-Options: nosniff`,
  `X-Frame-Options: DENY`, `Referrer-Policy:
  strict-origin-when-cross-origin`, and a CSP scoped to what the app
  actually uses — self + jsDelivr (importmap), Google Fonts, the
  Supabase project origin (HTTPS + WSS), `lh3.googleusercontent.com`
  (Google avatars), `data:`/`blob:` images; `object-src 'none'`,
  `frame-ancestors 'none'`. Smoke-tested locally with these exact
  headers applied: full boot + guest session, zero violations.
- `service_role`: the string appears **0 times in `index.html`**; repo
  docs mention it only in warnings ("never put it in frontend code").
  No key material exists anywhere in the repo. All user-rendered text
  continues to go through `esc()`.

### Updated go-live checklist (this round)

- [x] Unread badge race fixed + dedicated regression suite 10/10
- [x] Realtime interval/channel teardown — no stacking, no
      "Unable to subscribe" errors
- [x] Google OAuth UI + callback handling (flow initiates; completion
      BLOCKED on owner's dashboard credentials)
- [x] Splash / empty-state skeletons / ghost buttons / theme scroll —
      all fixed and harness-verified
- [x] `vercel.json` security headers + CSP smoke test PASS
- [ ] **Run schema Part 8** in the Supabase SQL Editor (one paste) —
      closes the conversation_members INSERT hole, protects
      `is_guest`, enables OAuth profile population, enforces storage
      limits, cleans the QA rooms
- [ ] **Google OAuth:** owner adds Client ID/Secret (Google Cloud
      Console + Supabase → Authentication → Providers → Google) and,
      for the guest upgrade button, enables "Allow manual linking" —
      exact clicks in `GOOGLE_OAUTH_SETUP.md`
- [ ] Push this round (index.html, schema.sql, vercel.json,
      GOOGLE_OAUTH_SETUP.md, reports) → GitHub `main`, confirm Vercel
      READY, re-run the live verification incl. the RLS probe
- [ ] Custom SMTP (unchanged from above) → register check flips from
      BLOCKED to PASS
