# SynQ 2.0 — Phase 1 Baseline Audit + Phase 2 Backend Decision

**Date:** 9 Dec 2026 · **Scope:** `~/workspace/synq-vercel/` — the source of GitHub `iamartya15/synq` (auto-deploys to Vercel, live at https://synq-iamartya15s-projects.vercel.app)
**Phase:** Audit + backend/schema design ONLY. `index.html` was **not** modified in this phase. Nothing was pushed or deployed.
**Method:** Full code read of the actual current files (not REPORT.md), plus the app run locally (`python3 -m http.server`) and driven in headless Chromium (CDP, real clicks/typing) on 9 Dec 2026. Where this audit disagrees with REPORT.md, the disagreement is called out explicitly.

**Labels used (per brief, only these):** PASS · FAIL · BLOCKED · NOT TESTED

---

## 1. Repository inventory (verified)

| Item | State |
|---|---|
| Files in repo folder | `index.html` (82,447 bytes, 1,297 lines), `REPORT.md` (21,918 bytes, 162 lines). Nothing else. |
| `package.json` / build system | **None.** No framework, no bundler, no npm scripts, no lint/test config. |
| Git checkout | **None locally** — this folder is not a git repository; code reaches GitHub via connector push (per project history). |
| Environment files | **None.** No `.env`, no `.env.example` (one is added by this phase), no secrets anywhere in the code (verified by grep: no keys, tokens or credentials). |
| Deployment config | No `vercel.json`. Vercel project is GitHub-linked; push to `main` auto-deploys (per project history, not re-verified in this phase). |
| External dependencies at runtime | Exactly one: Google Fonts (Plus Jakarta Sans). Everything else is inline. |
| Backend / API / database | **None.** Zero `fetch(`, WebSocket or XHR calls in the code (verified by grep). |

## 2. Current architecture (as actually built)

- **One self-contained `index.html`**: inline `<style>` (≈410 lines, CSS custom-property token system) + one inline `<script>` (≈850 lines, `"use strict"`).
- **Shell:** CSS-grid app frame — icon rail (78 px, 60 px ≤640 px) + list panel (372 px / 330 px compact) + main panel. ≤1024 px the main panel becomes a slide-over with a back button.
- **Views (6):** `chats`, `find`, `ai`, `voice`, `ghost`, `settings` — rail navigation, rendered by template-string functions (`renderRail`, `renderSidebar`, `renderMain`) into three mount points.
- **Events:** one delegated `click` handler, one `input` handler, one `keydown` handler on `document` (verified — no per-element listener build-up).
- **State:** a single object `S`, persisted to `localStorage` key **`synq_data_v2`**, writes debounced by 120 ms (`save()`), plus `saveNow()` at init. `normalize()` backfills `ts`/`status` on older saved data.
- **Rendering safety:** all user-entered text passes through `esc()` before `innerHTML` insertion (40 call sites, spot-verified in message list, headers, modals).
- **Splash:** user-approved whoosh splash (dark Q badge, 3 teal arcs, no text), WebAudio whoosh + two-tone chime, triple hide fallback (3 s / load+3 s / 6 s) + tap-to-skip.
- **Identity:** `S.me` (display name + about, defaults name `"You"`) and `S.ghost` (emoji, name, gender, about) — both purely local labels. There is **no user id, no account, no session** of any kind.

## 3. Real vs simulated vs broken — the honest split

### Genuinely real (works, on this device only)
- Direct-chat send/receive **UI flow**, drafts per chat, unread counters, chat search, conversation clear, contact modal.
- Ghost Rooms: create (public / private + password), generated join codes, join-by-code with exact error toast, leave, copy code — all functional **against local data only**.
- Ghost identity + profile edit, theme (light/dark), settings tabs — functional and persisted.
- SynQ AI: a **local rule-based responder** (arithmetic parser, time/date, jokes, canned help). It is honest in-app ("I live right here in your browser") but it is **not** an AI model and has no network access.

### Simulated (presented in UI, not real communication)
- **The 8 contacts are hard-coded demo data** (`PEOPLE` array: Aarav, Sana, Rohan, Priya, Kabir, Ananya, Vikram, Meera) with hard-coded `online` flags — presence is fake and never changes.
- **Chat replies are fake:** `sendChat()` schedules a `setTimeout` that picks a random line from a 10-item `REPLIES` array, marks all my messages `✓✓ read`, and increments unread if I'm elsewhere. No person receives anything.
- **Ghost room "members" are fake:** seeded room shows a message from "Nova"; `sendRoom()` has a 50% random chance of a canned reply from a random name in `GHOST_PEERS`. Member counts are derived from message senders, not real members.
- **Delivery ticks** (✓ sent / ✓✓ read) are cosmetic state flips tied to the simulated reply timer, not delivery events.
- **Seeded history:** two pre-written conversations and the Cosmic Lounge room ship as seed data on first run.

### Broken / missing
- **Private-room password is stored in plaintext** in localStorage and compared in plaintext (`pw !== r.password`). Acceptable only as a local toy; must never be carried into the backend design as-is (see schema: hashed + RPC check).
- **No `pagehide`/`beforeunload` flush:** persistence relies on a 120 ms debounce. A change followed by tab close/reload inside that window is lost. Independently reproduced in this audit: dark theme toggled, page reloaded immediately → theme came back `light`. With a ≥900 ms wait it persisted correctly (`dark`). Real but minor data-loss window — **FAIL** (reliability), fix is one `saveNow()` on `pagehide` in the implementation phase.
- **Brief's mobile bottom navigation does not exist.** Mobile keeps a slim 60 px left icon rail (verified at 390 px: rail rect `0,0 60×844`, `bottomNavExists: false`). Phase 4 of the 2.0 brief requires a fixed 5-tab bottom bar — **FAIL** against the 2.0 brief (it is a gap, not a crash).
- No attachments (0 file/upload code), no in-conversation message search, no avatar upload (gradient initials only), no notifications, no logout/session concept, no registration/login at all.

## 4. Feature-by-feature status (baseline, this build)

| # | Feature | Status | Evidence / note |
|---|---|---|---|
| 1 | App loads, splash auto-dismisses | PASS | CDP run: splash element removed from DOM after ~3 s, app interactive; `--dump-dom` render clean |
| 2 | Console errors on load & core flows | PASS | CDP runs: 0 JS exceptions, 0 app console errors. One network error only: Google Fonts via sandbox proxy (`ERR_TUNNEL_CONNECTION_FAILED`) — environment artifact, not an app error |
| 3 | JS syntax | PASS | Extracted script passes `node --check` |
| 4 | Navigation between all 6 views | PASS | CDP: rail exposes chats, find, ai, voice, ghost, settings; each opened |
| 5 | Open conversation, header identity stable | PASS | CDP: header name "Aarav Mehta" rendered; header is outside the scrolling `.msgs` container in code |
| 6 | Send message (direct chat) | PASS | CDP: message appeared, row count 3→4 |
| 7 | Receive message | FAIL | Only a random canned local reply (verified: row count 4→5 after the timer). No real sender exists — simulated by design in this build |
| 8 | Message timestamps + date separators | PASS | Real `ts` on every message, `dayLabel()` separators, verified in code + render |
| 9 | Sent/read ticks | FAIL | Cosmetic only — flips to "read" when the fake reply timer fires; not a delivery signal |
| 10 | Unread counts | PASS | Local logic verified in code; badge clears on open, increments when reply lands while chat is closed |
| 11 | Draft preservation | PASS | Per-chat drafts in state; composer focus/caret restored across re-renders (code-verified; consistent with REPORT.md) |
| 12 | Conversation search | PASS | Debounced filter over local chats (code + prior phase evidence) |
| 13 | In-conversation message search | FAIL | Does not exist (0 code) |
| 14 | Find People / user search | PASS (local) | CDP: 8 people listed, tap Rohan Verma opened a new chat with correct header. Directory is hard-coded demo data, not real users |
| 15 | SynQ AI answers | PASS (local rules) | CDP: "12 x 8" → answer containing "96". Rule-based, not a model — labelled honestly in-app |
| 16 | Voice page | PASS | CDP: "Currently Unavailable" page + Return to Home present. Feature itself deferred per brief |
| 17 | Ghost room create/join (local) | PASS | CDP: landing "Rooms that vanish", demo room `cosmic-ghost-42` visible; wrong code → exact toast "Room code not found or has expired" |
| 18 | Private room password | FAIL | Works locally but password stored/compared in **plaintext** — security fail for any real deployment |
| 19 | Ghost identity edit | PASS | Emoji/name ≤32/gender/about ≤120, persisted, reflected in room UI (code + prior phase evidence) |
| 20 | Profile edit (name/about) | PASS | Settings → Profile, persisted to localStorage |
| 21 | Theme toggle + persistence | PASS | CDP run 3: dark applied, present in localStorage, still dark after reload |
| 22 | Persistence across reload (data) | PASS | CDP: chats/rooms/AI counts intact after reload |
| 23 | Persistence — rapid close/reload race | FAIL | 120 ms debounce with no `pagehide` flush; reproduced theme loss on immediate reload |
| 24 | Responsive: no horizontal overflow | PASS | CDP emulation sweep 320/375/430/640/768/1024/1280/1440/1920 px: `scrollWidth == innerWidth` at every width |
| 25 | Mobile bottom navigation (2.0 brief) | FAIL | Not implemented; mobile uses a 60 px side rail instead |
| 26 | Chat header/composer stability on mobile keyboard | NOT TESTED | Headless emulation cannot reproduce a real soft keyboard; code uses `100dvh` + safe-area padding, but physical-device check is still owed |
| 27 | Registration / login / logout | BLOCKED | No backend exists. Not faked in UI (no dead login buttons — there are none at all) |
| 28 | Session persistence / protected routes | BLOCKED | No auth system; every route is public by construction |
| 29 | Cross-device sync / two-account messaging | BLOCKED | No backend; impossible in this architecture |
| 30 | Real-time delivery / presence | BLOCKED | Presence flags are static seed data; no transport exists |
| 31 | Attachments / image preview | FAIL | Not implemented anywhere (0 code) — absent rather than broken |
| 32 | Avatar upload | FAIL | Not implemented; gradient-initial avatars only |
| 33 | Notifications | FAIL | No service worker / push; unread badges are the only surface |
| 34 | XSS handling | PASS | All user text rendered via `esc()`; no raw user `innerHTML` path found |
| 35 | Secrets in frontend | PASS | None present (no keys/tokens in code) |
| 36 | Accessibility basics | PASS | Semantic landmarks, `aria-label`s on icon buttons, `:focus-visible` rings, dialog focus capture/restore, `prefers-reduced-motion` block — code-verified; full screen-reader pass NOT TESTED |

### REPORT.md cross-check (per instruction not to trust it blindly)
REPORT.md's architecture description and its "no backend / simulated replies" disclosures **match the code** — its honesty notes are accurate. Its "55/55 functional checks" suite was **not** re-run in full here; this audit independently re-verified ~20 of the same interactions (send, reply timer, AI arithmetic, find→chat, ghost landing + wrong-code toast, voice page, settings, theme, persistence, 9-width overflow sweep) and **all matched**. Two corrections to REPORT.md: (1) it does not mention the 120 ms debounce data-loss race reproduced above; (2) it describes the folder as containing only `index.html` — REPORT.md itself also lives in the repo.

---

## 5. Backend decision

### Comparison against the brief's 7 criteria (for THIS codebase: one static HTML file on Vercel, no server, no build step)

| Criterion | Supabase | Firebase | Custom Node/Express |
|---|---|---|---|
| 1. Codebase compatibility | **High** — drop-in JS client via CDN, REST/Realtime from a static page; no build step needed | High — also CDN-friendly modular SDK | **Low** — needs a separate hosted service, its own deploy pipeline, CORS wiring to the static site |
| 2. Real-time messaging | **High** — Realtime (Postgres changes + Broadcast + Presence) over websockets, RLS-aware | High — Firestore listeners are excellent; presence needs a RTDB side-channel | Medium — Socket.IO works but we build ordering, reconnection, fan-out ourselves |
| 3. Auth & sessions | **High** — built-in email/password, email verification, password reset, JWT sessions with refresh, **anonymous sign-in** (guest mode) and in-place conversion via `updateUser` | High — email/password + anonymous auth also exist; conversion via `linkWithCredential` | Low — we would hand-roll hashing, tokens, reset emails, rate limiting (the brief forbids fake/insecure auth; hand-rolling is the riskiest path) |
| 4. DB structure & scalability | **High** — Postgres: conversations/members/messages are naturally relational; joins, indexes, unread queries are straightforward | Medium — NoSQL: member-based access and unread counts need denormalization and careful modeling | High (Postgres again) but we operate it |
| 5. Security & access control | **High** — Row Level Security enforced in the database, testable policies, no trusted client | Medium-High — Security Rules are powerful but a separate language, harder to audit for relational membership rules | Medium — every authorization check is hand-written middleware; one missed check = data leak |
| 6. Deployment complexity & cost | **High (best)** — fully managed, **nothing for us to keep awake** (directly answers the user's standing complaint about sleeping servers). Free tier: 500 MB DB, 1 GB storage, 50k MAU, 5 GB egress. Caveat: free projects **pause after ~1 week of inactivity** and wake on access/dashboard — no data loss, but a cold first load; Pro ($25/mo) removes pausing | High — managed; Spark free tier has tight read/write quotas, Blaze is pay-as-you-go with less predictable cost | **Low** — a server must run 24×7; free hosts sleep (the user's original problem), paid VPS ≈ $5–10/mo + our maintenance |
| 7. Maintainability | **High** — one vendor for auth+DB+realtime+storage; SQL schema is portable and inspectable | Medium — vendor lock-in is deeper (proprietary query/rule model) | Medium — full control but full burden: updates, uptime, backups, security patches |

### Decision — 3 lines
1. **Selected: Supabase** (Postgres + Auth + Realtime + RLS) — it is the only option that gives real email auth, anonymous guest sign-in with in-place conversion, relational messaging data and database-enforced authorization to a build-step-free static frontend, with zero servers for us to operate.
2. Firebase was a credible second (its anonymous auth + listeners are strong) but loses on relational data modeling, membership-based access rules and cost predictability for this app.
3. Custom Node/Express is rejected for this release: it reintroduces a server that can sleep/cost money and forces hand-rolled auth — the two exact failure modes the brief and the user rule out.

---

## 6. Data model & security design (implemented in `supabase/schema.sql`)

**Tables**
- `profiles` — one row per `auth.users` id (guests included): `display_name`, `username` (unique, nullable until claimed), `avatar_url`, `about`, `is_guest`, `last_seen_at`, timestamps.
- `conversations` — `id`, `is_group`, `title` (groups), `created_by`, `last_message_at`.
- `conversation_members` — (`conversation_id`, `user_id`) PK, `role`, `joined_at`, `last_read_at` (drives unread counts + read state).
- `messages` — `id`, `conversation_id`, `sender_id`, `body`, `created_at`, `edited_at`, `deleted_at` (soft delete). **Sent** = row exists; **delivered** = row fetched by a peer client (client-acknowledged, best-effort); **read** = peer's `last_read_at >= message.created_at`. Ticks must only claim what this model supports.
- `ghost_rooms` — `id`, `code` (unique), `name`, `emoji`, `is_private`, `password_hash` (pgcrypto `crypt()`, **never plaintext**), `host_id`, `expires_at`, `created_at`.
- `ghost_members` — (`room_id`, `user_id`) PK, `ghost_name`, `ghost_emoji`, `joined_at`.
- `ghost_messages` — `id`, `room_id`, `sender_id`, `sender_name` snapshot, `body`, `created_at`.
- **Presence:** no table — Supabase Realtime Presence channel per conversation/app, with `profiles.last_seen_at` updated (throttled) for "last seen". Presence is reported as *supported by Realtime Presence*, not by polling.

**Authorization (RLS everywhere, no public data)**
- Every table has RLS **enabled**; there are no permissive public policies.
- Membership checks go through a `security definer` helper `is_conversation_member(conv)` / `is_ghost_member(room)` to avoid recursive policies.
- `messages`: select/insert only if member; insert forces `sender_id = auth.uid()`; update/delete only own rows (soft delete).
- `profiles`: directory search can read public fields of all profiles (needed for Find People); update restricted to own row; insert only by the auth trigger.
- `ghost_rooms`: public rooms are listable; **private rooms are not listable by non-members** — joining goes through the `join_ghost_room(code, password)` RPC, which verifies the hash server-side and returns only success/failure, so neither the hash nor the room list leaks.
- Direct conversations are created via `create_dm(other_user)` RPC, which returns the existing DM if one already exists (no duplicates).

**Realtime**
- `messages`, `ghost_messages`, `conversation_members`, `conversations` added to the `supabase_realtime` publication (in schema.sql). Postgres-change events respect RLS, so clients only receive rows they may read.

**Auth trigger**
- `on_auth_user_created` → inserts the `profiles` row (display name from user metadata, else "Guest"/"SynQ User"), so anonymous and registered users share one code path.

## 7. Guest strategy (Guest Mode → account conversion)

1. **First launch, no session:** client calls `supabase.auth.signInAnonymously()`. Supabase creates a real `auth.users` row flagged `is_anonymous`; the trigger creates its profile with `is_guest = true` and a generated display name. The uid is stable across refreshes (session persisted by the client), so guest data is real, server-side and RLS-protected — but the UI must keep labelling it "Guest" and must never claim it survives device loss (an anonymous account lives only in that browser's stored session).
2. **What guests can do:** everything a registered user can do in this design (DMs, ghost rooms) — with two product guards: the profile shows guest status + a "Create account" action, and rate limits apply at the provider level.
3. **Conversion (the safe migration):** `supabase.auth.updateUser({ email, password })` on the **same** anonymous user. The uid does not change, so **all data — profile, memberships, messages, ghost identity — carries over automatically with zero data migration**; email verification then proceeds as normal, and `is_guest` flips to `false` (trigger/RPC on email confirmation, or client update after verification).
4. **The other path is NOT a merge:** if a guest instead signs in to a *pre-existing* account, that is a different uid — guest data does not move automatically. The app must warn before switching ("guest chats stay with the guest account") and the default behaviour is: stay on the guest account and convert it. A manual merge RPC is possible future work and is **not** promised in 2.0.
5. **Legacy local data (`synq_data_v2`):** the demo conversations are with hard-coded fake people and must **not** be imported as if real. One-time migration in the implementation phase is limited to: prefill profile name/about and ghost identity from local state. Local chat/room history stays on-device and is labelled as the old offline data.

## 8. Required external configuration (for the implementation phase)

- A Supabase project (being created separately) → run `supabase/schema.sql` in the SQL editor.
- Auth settings: enable **Anonymous sign-ins**; enable email confirmations; set Site URL + redirect URLs to the Vercel domain and `http://localhost` for dev.
- Put the project URL + anon key into the frontend config (`.env.example` added this phase lists `SUPABASE_URL`, `SUPABASE_ANON_KEY` — placeholders only; the anon key is safe to expose **only because RLS is on**; the service-role key must never reach the frontend or the repo).
- Free-tier note: project may pause after ~1 week without traffic (wakes on access) — if that ever bothers real users, Pro removes it.

## 9. Blockers & next steps

- **BLOCKED (by design, this phase):** all Phase 3–7 implementation waits on the Supabase project credentials (URL + anon key) from the separately-running setup. Schema and audit are ready to consume them.
- No other blocker: schema is provider-standard SQL; the frontend needs no build step to adopt the Supabase JS client (CDN) in the implementation phase.
- Recommended order next phase: (1) apply schema + verify policies with two test users, (2) wire auth (guest + email), (3) wire messaging + realtime, (4) mobile bottom navigation + `pagehide` save fix, (5) full Phase-8 test matrix with PASS/FAIL/BLOCKED labels only.
