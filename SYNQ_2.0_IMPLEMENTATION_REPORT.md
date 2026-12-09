# SynQ 2.0 — Implementation Report

Date: 9 Dec 2026 · Build: `index.html` (104,079 bytes, single file) ·
Deployment status: **NOT DEPLOYED** (no push, no deploy performed — by instruction)

Labels used: PASS / FAIL / BLOCKED / NOT TESTED. Nothing in this report is
claimed beyond the evidence listed. This revision supersedes the previous
version of this report (written before the schema Part 4 fix was applied).

---

## 1. Executive summary

SynQ 2.0 is now verified end-to-end against the real Supabase backend.
The two server-side defects that blocked every signed-in data flow in the
previous run (missing API-role table grants → 42501, and the pgcrypto
`search_path` bug in the ghost-room RPCs → 42883) are fixed: **schema
Part 4 was applied in Supabase and confirmed "Success"**, and independent
API probes now return 200 for profile read/update, DM creation, message
insert/read across accounts, and private ghost-room creation.

The full two-guest-session browser suite passes: **49/50 checks PASS,
1 BLOCKED, 0 FAIL** (final run, 9 Dec 2026). The single BLOCKED item is
email registration's success state, stopped by Supabase's built-in email
send rate limit (HTTP 429 `over_email_send_rate_limit`, proven by direct
API probe — not an app defect). One new schema defect was found and
proven this round: `ghost_members` was never added to the
`supabase_realtime` publication; it is written up as **Part 5 of
`supabase/schema.sql` (NOT YET RUN)** and the app has been hardened so
the rejected binding cannot disrupt messaging realtime (see §4, §8).

## 2. Scope delivered

- `index.html` — real-backend app; this round: one realtime fix (§4).
- `supabase/schema.sql` — Part 4 applied (previous round); **Part 5
  appended this round, written and NOT YET RUN**.
- Test harness at `~/workspace/synq-test-harness/` — corrected in four
  places (§13) and re-run until the suite passed or hit a genuine
  external blocker.

## 3. Backend decision

**Supabase** (per AUDIT_2.0.md): real email auth plus anonymous guest
sign-in with in-place conversion, relational messaging with row-level
security, realtime subscriptions, no server to keep awake. Client:
`@supabase/supabase-js` v2 via jsdelivr ESM import, one client,
publishable key only.

## 4. Database schema status (as observed live, 9 Dec 2026)

- Parts 1–3 (tables, RLS policies, RPCs, realtime publication, avatars
  bucket): **applied**.
- **Part 4 (grants to `authenticated` + pgcrypto `search_path =
  public, extensions` in the ghost RPCs): applied and confirmed.**
  Post-fix API probes (fresh anonymous users, publishable key):
  - `profiles` select own row: **200** (was 42501).
  - `profiles` update (display_name/username): **200**.
  - `create_dm` RPC: **200**, conversation UUID returned.
  - `messages` insert as member A: **201**; select as member B: **200**,
    message visible cross-account; B's `conversation_members` row
    readable by B: **200**.
  - `create_ghost_room` (private, password): **200** (was 42883).
- **New defect found this round — `ghost_members` missing from the
  realtime publication.** Proven by WebSocket frame capture in the
  browser: the server answered the app's channel join with the system
  error *"Unable to subscribe to changes with given parameters. Please
  check Realtime is enabled for the given connect parameters: [event: *,
  schema: public, table: ghost_members, …]"*. Parts 1–3 added
  `messages`, `ghost_messages`, `conversation_members` and
  `conversations` to `supabase_realtime`, but not `ghost_members`.
  - Fix (database): **Part 5 at the end of `supabase/schema.sql`**
    (`alter publication supabase_realtime add table
    public.ghost_members`, idempotent). **Status: written, NOT YET RUN
    against the database — it needs a SQL Editor run.**
  - Fix (app, applied): the `ghost_members` binding was moved off the
    main `synq-live` channel onto its own `synq-rooms` channel, so a
    rejected binding can never take messaging realtime down with it.
    After this change, frame capture shows `messages` and
    `conversation_members` `postgres_changes` events arriving at the
    receiving browser, and the suite's realtime checks pass (§7). The
    `synq-rooms` binding starts working on its own once Part 5 is run;
    until then only the room-list live refresh is affected (§8).

## 5. Authentication

- Entry screen with Guest / Email tabs: **PASS**.
- Continue as Guest (`signInAnonymously`): **PASS** — session created,
  app entered, profile loaded (browser suite, two independent guests).
- Session persistence across refresh: **PASS** (guest session restored
  after reload, suite check).
- Guest failure handling: **PASS** (previous run: clean error state, no
  crash, when the backend rejected the profile read).
- Email validation (client): **PASS** — invalid email → "Enter a valid
  email address."; password < 6 → "Password must be at least 6
  characters." (browser-verified).
- Email register (valid address): **BLOCKED** — Supabase Auth returns
  HTTP 429 `over_email_send_rate_limit` ("email rate limit exceeded"),
  proven again this round by direct API call
  (`POST /auth/v1/signup` → 429). The app surfaces it correctly ("Too
  many attempts. Wait a minute and try again."). The "check your email"
  success state is implemented but unreachable inside the rate-limit
  window.
- Login with wrong password: **PASS** — app shows "Wrong email or
  password. Check both and try again." (browser suite); the endpoint
  itself returns 400 `invalid_credentials` (direct API probe).
- Full email verify + login: **BLOCKED** — no mailbox access for the
  confirmation link (pre-declared). Not faked.
- Forgot password: **PASS** — "Password reset email sent" state reached
  in the browser suite. `PASSWORD_RECOVERY` → set-new-password form
  implemented; landing via a real reset link **NOT TESTED** (needs
  mailbox).
- Logout: **PASS** — returns to the entry screen and the stored session
  token is gone (browser suite).
- Guest badge + guest → account conversion entry: **PASS** for display
  ("Guest account" badge and "Create account" shown in Settings,
  browser suite). The conversion call itself (`updateUser` with
  email+password, same uid): **BLOCKED** — direct API probe returns the
  same 429 `over_email_send_rate_limit`, because conversion also sends a
  confirmation email.

## 6. Profiles and settings

- Profile edit (display name + username) saving to `profiles`: **PASS**
  for both test guests (browser suite, "Profile saved" toast).
- Guest vs registered badge, account email display, guest conversion
  entry: **PASS** (badge/conversion verified in suite; email display is
  registered-only UI, code-reviewed).
- Avatar upload: **PASS at API level** — a guest uploaded a PNG into
  `avatars/<own uid>/…` → **200**; upload into another user's folder →
  **denied (403, RLS)**. In-app avatar picker flow: **NOT TESTED**.
- Theme preference (device-local), notification toggle (device-local,
  labelled as such — the schema has no notification column), session
  info: implemented; theme persistence was verified in the 1.x/2.0 UI
  sweeps; not re-checked this round (**NOT TESTED** this round).

## 7. Real messaging — two-session core proof: PASS

Browser suite, two isolated guest sessions (run-unique identities
"Tester Alpha/Beta <suffix>"), all against the live database:

- A finds B in Find People (real `profiles` search): **PASS**
- DM opens via `create_dm`: **PASS**
- A sends; message renders for A: **PASS**
- Conversation appears in B's list **in real time** (no refresh): **PASS**
- B unread badge = 1: **PASS**
- B opens chat, receives A's message (cross-account): **PASS**
- B unread badge clears on open: **PASS**
- B replies; reply sends: **PASS**
- A receives B's reply **in real time** (no refresh): **PASS**
- A sees ✓✓ read ticks after B opened the chat: **PASS**
- A reloads; full message history persists after refresh: **PASS**

No canned auto-replies exist in cloud messaging. Ticks are driven by
peer `last_read_at` (✓ Sent / ✓✓ Read); no separate "delivered" state is
claimed — the schema has no delivered timestamp.

## 8. Ghost rooms

Browser suite, cross-session:

- Wrong room code → generic "Room code not found or has expired…":
  **PASS**
- Public room created via `create_ghost_room` RPC: **PASS**
- Second guest joins by code: **PASS**
- Ghost message delivered **in real time** across sessions: **PASS**
- Private room created with password (server-side bcrypt hash): **PASS**
- Private room rejects join without password (generic error): **PASS**
- Private room joins with correct password: **PASS**
- Room-list live refresh via `ghost_members` realtime events:
  **NOT TESTED** — blocked on schema Part 5 (§4); room lists still
  refresh on navigation and on the debounced reload paths that do not
  depend on that binding.
- Per-room ghost identity (emoji + name) is device-local by design —
  the schema has no ghost-identity column.

## 9. SynQ AI

Local rule-based assistant (arithmetic, time/date, ghost-room help,
jokes), labelled in the UI as an on-device assistant; not presented as
a cloud/backend feature. Interactive check: **PASS** ("12 x 8" → 96,
browser suite).

## 10. UI and responsive behaviour

Design system carried over from the approved 1.x build (tokens, splash
with whoosh + chime, Q identity). Mobile bottom navigation with 5 tabs
(Chats, Contacts, Ghost Rooms, SynQ AI, Settings), safe-area padding,
list panel slide-over on ≤1024 px, stable chat header, independent
message scroll, auto-growing composer.

Viewport sweep (360×800, 390×844, 412×915, 768×1024, 1280×800,
1440×900, 1920×1080): **PASS — 14/14** (no horizontal overflow at any
size; bottom nav shown and rail hidden ≤1024 px, inverse above).
Mobile in-chat checks at 390×844 — previously NOT TESTED, now **PASS**:
chat header visible/stable, composer inside the viewport above the
bottom nav, no horizontal overflow in chat. Screenshots from the final
run were inspected (desktop 1280: rail + list + open chat with
timestamps, ✓✓ ticks and presence; mobile 390: conversation list with
5-tab bottom nav, no overflow). Splash audio in headless Chromium:
**NOT TESTED** (autoplay policy).

## 11. Security

- Only the publishable (anon) key is embedded (1 occurrence); the
  string `service_role` appears **0** times in `index.html`;
  "Matrices" **0**.
- All user text is rendered escaped (`esc()` / text nodes); no raw
  `innerHTML` with user content. Input length limits enforced.
- Room passwords are hashed server-side (pgcrypto bcrypt) and never
  stored or compared on the client; join errors are generic.
- RLS is the enforcement layer; Part 4's grants give the
  `authenticated` role table access **through** those policies only.
  Storage policies verified by probe: own-folder avatar upload 200,
  other-folder upload denied (§6).
- Direct table access with the anon key alone (no session) returns
  401/403, not data (previous round's probes).

## 12. Removed simulations

Gone from signed-in mode: hard-coded demo people, canned auto-replies,
fake members, fake presence (presence is `profiles.last_seen_at`
heartbeat with a 120-second "online" window, or nothing), plaintext
local room passwords, the 1.x localStorage demo chats (not migrated,
per audit). Voice remains an honest "unavailable" page (deferred by
brief).

## 13. Testing and evidence

- `node --check` on the extracted module script and on the harness:
  **PASS**.
- Headless Chromium suite (`~/workspace/synq-test-harness/synq_test.mjs`),
  final run 9 Dec 2026: **49/50 PASS, 1 BLOCKED, 0 FAIL**
  (BLOCKED = email register success state, §5). The suite grew from 32
  to 50 checks (logout ×2, guest badge/conversion, mobile in-chat ×3,
  per-viewport nav-mode checks).
- API probes (publishable key, fresh anonymous users): §4 and §6 —
  profiles select/update 200, create_dm 200, message insert 201 /
  cross-account select 200, private ghost-room create 200, avatar
  upload 200 / cross-folder denied, register 429, conversion 429,
  wrong-password login 400 `invalid_credentials`.
- WebSocket frame capture: used to prove both the `ghost_members`
  publication defect (§4) and, after the app-side channel isolation,
  live delivery of `messages` / `conversation_members` events.
- Console: **zero JavaScript exceptions and zero `console.error` calls**
  across all three browser sessions in the final run. The only
  error-level network logs were handled HTTP error responses from the
  deliberate negative flows (400 wrong room code, 400 invalid login,
  429 register) — surfaced to the user by the app, not app errors.
- Harness corrections made this round (test tooling only, each verified
  against the app's actual behaviour):
  1. Run-unique display names/usernames — fixed names collided with
     previous runs' persistent test users (409 on the unique username
     index) and search could match an older run's user.
  2. B navigates to the Chats view before watching its list — after
     profile editing B sits in Settings, whose list panel shows
     settings by design.
  3. C-flow waits now require the form error text to *change* — the
     previous validation error otherwise satisfied the wait instantly
     (stale-read race).
  4. Ghost-flow "back" clicks are visibility-guarded — the chat back
     button is mobile-only by design (hidden ≥1025 px, where the rooms
     list is always visible); on desktop the same buttons are clicked
     directly in the list panel.
  5. The console check counts JS exceptions / `console.error`, and
     reports handled HTTP error responses separately as a NOTE (above).

## 14. Blockers and required external configuration

1. **Email sending rate limit (BLOCKED items).** Supabase's built-in
   email service returns 429 `over_email_send_rate_limit`; this blocks
   the register success state and guest→account conversion today, and
   would block verify + login together with the mailbox item below.
   For production, configure custom SMTP in Supabase Auth settings
   (or wait out the built-in limit window for further QA).
2. **Run Part 5 of `supabase/schema.sql`** in the Supabase SQL Editor
   (adds `ghost_members` to the realtime publication). Unblocks:
   room-list live refresh via `ghost_members` events. Nothing else is
   waiting on it — messaging and ghost-message realtime already pass
   without it thanks to the app-side channel isolation (§4).
3. **Email verify + login and password-reset landing** remain
   **BLOCKED / NOT TESTED** until a mailbox for a test address is
   available to open the confirmation / reset links.
4. After (1) and (2): re-run
   `node ~/workspace/synq-test-harness/synq_test.mjs` (local server on
   :8901 + auth proxy on :8899 must be up; both are harness-only and
   unrelated to production). Expected: register check flips to PASS
   once the email limit clears; the `synq-rooms` channel subscribes
   cleanly once Part 5 is in.

## 15. Deployment status

**NOT DEPLOYED.** No GitHub push, no Vercel deploy, no file changes
outside `~/workspace/synq-vercel/` (plus the test harness folder).
Deployment is a separate, later decision.

---

# Addendum — Go-Live Round (9 Dec 2026, after the report above)

This addendum supersedes the status lines it mentions. The sections
above are kept as the record of the earlier run.

## Schema status — corrected

- **Part 5 is now APPLIED** (SQL Editor, confirmed "Success",
  14:34 IST). The `synq-rooms` channel subscribes cleanly.
- **Part 6 is now APPLIED** — public `chat-media` storage bucket with
  own-folder upload/delete policies (mirrors the `avatars` pattern).
  Proven live by the suite: image upload → public URL under
  `…/storage/v1/object/public/chat-media/<uid>/…` → rendered in both
  sessions.
- **Part 7 is WRITTEN, NOT YET RUN** (end of `supabase/schema.sql`):
  adds `ghost_rooms` to the realtime publication. Root cause proven by
  the live test below: after Part 5, a new public room still did not
  live-refresh for a non-member, because RLS hides other users'
  `ghost_members` rows — the discovery signal has to be `ghost_rooms`
  itself (public rows are readable by all signed-in users). The app
  already binds `ghost_rooms` on the isolated `synq-rooms` channel and
  polls the room lists every 12 s while the Ghost view is open, so the
  feature works today; Part 7 makes it instant. Run it in the SQL
  Editor at the owner's convenience.

## Features added in this round (all in `index.html`)

- **Email flow polish:** the 429 email limit now produces a specific,
  plain-language message (also used by register, forgot-password and
  conversion); register success shows a persistent "waiting for
  confirmation" panel with a **Resend email** button (60 s cooldown,
  `sb.auth.resend`); guest → account conversion shows the same sent
  state with its own Resend (`email_change`). Conversion still uses
  `updateUser` on the same account — uid and all data are preserved.
  Full guide: `SMTP_SETUP.md`.
- **Avatar upload with crop:** file picker → crop modal (drag to
  position, zoom slider, center-square canvas crop to 512×512 PNG) →
  upload to `avatars/<uid>/avatar.png` → `profiles.avatar_url` →
  rendered everywhere avatars appear.
- **Typing indicators:** ephemeral broadcast on a per-chat channel
  (`typing-c-<id>` / `typing-r-<id>`), throttled to one event per
  2.5 s, auto-expiring after 3 s, shown as an animated bar above the
  composer. Nothing is stored.
- **Presence:** the 60 s heartbeat tick now also force-refreshes the
  open conversation's peer profile, so the header's Online/last-seen
  and list presence dots stay honest and current.
- **Message delete:** own DM messages — tap the bubble → "Delete
  message" → soft delete (`deleted_at`, covered by the existing
  sender UPDATE policy), rendered as "🚫 This message was deleted" on
  both sides via a new realtime UPDATE binding. Own ghost messages —
  same menu, hard delete (sender DELETE policy), removed live on the
  peer via a realtime DELETE binding.
- **Image attachments:** composer attach button (DMs and rooms),
  images only, ≤ 5 MB, uploaded to `chat-media/<uid>/…`; the message
  body carries `img|<public URL>|<caption>` (no schema change), the
  renderer shows an image bubble with optional caption, list previews
  show "📷 Photo". If the bucket is unavailable the send degrades to a
  clear toast and text messaging is unaffected.
- **Loading skeletons** for the conversation list, room list and the
  message area while a conversation opens.
- **PWA:** `manifest.webmanifest` + `icon-192.png` / `icon-512.png` /
  `icon.svg` (SynQ Q badge), theme-color, Apple touch icon and
  mobile-web-app metas.
- **Mobile keyboard:** `visualViewport` tracking — with the keyboard
  open the fixed chat panel tracks the visual viewport height and the
  bottom nav hides, so the composer stays visible; safe-area insets
  were already in place on the nav/composer/toasts.
- **Accessibility:** `role="menuitem"` on menu actions, dialogs get an
  `aria-label` from their heading, emoji pickers and the rail avatar
  are labelled/focusable, typing bar is `aria-live="polite"`. Muted
  text tokens were already ≥ 4.5:1 on their surfaces (unchanged).

## Verification — final run (9 Dec 2026, after this round's changes)

Full harness (`~/workspace/synq-test-harness/synq_test.mjs`, three
isolated Chromium sessions against the live database):

**60/61 PASS · 1 BLOCKED · 0 FAIL**

- All 50 previous checks still pass (two-guest realtime messaging,
  unread, ticks, ghost public/private flows, viewports, mobile chat,
  logout, zero console errors).
- New PASS: room-list live refresh; typing indicator across sessions;
  DM delete placeholder on both sides in real time; image attachment
  send/receive across sessions served from `chat-media`; avatar crop
  picker opens, cropped avatar uploads, profile shows the image.
- BLOCKED (unchanged, external): email register success state —
  Supabase 429 `over_email_send_rate_limit`. The app now surfaces the
  new specific message verbatim (seen in the run's output).
- One transient failure was observed and diagnosed during this round:
  an unread-badge timing flake in the *harness* (passed on re-run,
  badge=1) and a stale-credential harness proxy that made
  `*.supabase.co` hang (proxy restarted with fresh credentials; not an
  app or backend defect).
- `node --check` on the extracted module: PASS. `service_role`
  occurrences in `index.html`: 0. Publishable key: 1 (by design).

## Deployment status

**Still NOT DEPLOYED by this round's author** — no push, no deploy.
The go-live push (GitHub `main` → Vercel) is executed separately by
the owner/main agent; see `GO_LIVE_REPORT.md` for the checklist.
