# SynQ 2.0

**Talk freely. Vanish softly.**

SynQ is a real-time messaging app with a real cloud backend. Accounts,
messages and Ghost Rooms live in Supabase (Postgres + Auth + Realtime +
Storage) and sync across devices. Nothing about the messaging is faked
or stored only in the browser — the 1.x localStorage build is gone.

Live: <https://synq-iamartya15s-projects.vercel.app>

## What works

- **Guest Mode** — enter instantly with a real anonymous account
  (Supabase anonymous sign-in). The session persists across refreshes,
  chats are stored in the cloud under that account, and the profile is
  clearly badged "Guest account".
- **Email accounts** — register, email verification, login, logout,
  forgot/reset password, persistent sessions. A guest can convert to a
  full email account in place (`updateUser`): same account, same chats
  and rooms, nothing migrates or is lost.
  ⚠️ Email *sending* is currently limited by Supabase's built-in mail
  service (a few emails/hour → HTTP 429). See **SMTP_SETUP.md** for the
  15-minute fix (custom SMTP via Resend) that removes the limit.
- **Real messaging** — 1-to-1 conversations backed by Postgres with
  row-level security, delivered in real time (no refresh), with unread
  counts, ✓ sent / ✓✓ read ticks driven by the peer's read position,
  persistent history, typing indicators, message delete (own messages),
  and image attachments.
- **Contacts** — search real SynQ accounts by name or @username.
- **Ghost Rooms** — temporary rooms joined by a shareable code. Public
  rooms are listed; private rooms are locked with a password that is
  checked and hashed **on the server** (pgcrypto bcrypt) — never stored
  or compared in the browser, and join errors are generic. Per-room
  ghost identity (emoji + name), real-time messages, image attachments,
  message delete.
- **SynQ AI** — a small assistant that runs **entirely on the device**
  (quick maths, time/date, feature help). It is labelled as on-device
  in the UI; it is not a cloud AI and nothing typed there leaves the
  browser.
- **Profiles & settings** — display name, unique username, about,
  avatar upload with crop (stored in the `avatars` bucket), theme
  (light/dark), device-local notification preference, session info.
- **PWA** — installable (manifest + icons), theme color, mobile
  bottom navigation with safe-area support, keyboard-aware chat layout.

Voice mode is **deferred** by design in 2.0 and shows an honest
"Currently Unavailable" page.

## Architecture

- **Frontend:** one self-contained `index.html` (no build step) using
  `@supabase/supabase-js` v2 from CDN. Deployed as a static site on
  Vercel, connected to this GitHub repo (push to `main` → deploy).
- **Backend:** Supabase project `synq` (Mumbai region) —
  Postgres tables `profiles`, `conversations`, `conversation_members`,
  `messages`, `ghost_rooms`, `ghost_members`, `ghost_messages`;
  RPCs `create_dm`, `create_ghost_room`, `join_ghost_room`,
  `leave_ghost_room`, `mark_conversation_read`; Realtime publication
  on the messaging/member tables; Storage buckets `avatars` and
  `chat-media` (public read, writes only into your own `<uid>/`
  folder). Full DDL with all policies: `supabase/schema.sql`
  (Parts 1–6, all applied to the live project).
- **Security model:** row-level security is the enforcement layer —
  you can only ever read conversations and rooms you belong to. The
  frontend embeds only the **publishable (anon) key**, which is safe
  because RLS is on. The `service_role` key exists nowhere in this
  repo or the client. All user content is rendered escaped.

## Configuration

The Supabase URL and publishable key are constants at the top of the
module script in `index.html` (public by design). `.env.example`
documents the same two values for reference. There are no other
secrets and no server to run.

## Known limitations

- Email sending rate limit until custom SMTP is configured
  (**SMTP_SETUP.md**).
- Supabase free-tier projects pause after roughly a week without
  traffic (data is safe; the project wakes on access). A paid plan
  removes this.
- Presence is heartbeat-based (`profiles.last_seen_at`, ~2-minute
  "online" window) — honest, not socket-exact.
- Image attachments are limited to images ≤ 5 MB; no file/document
  attachments yet.
- No push notifications yet (the settings toggle is a saved device
  preference, labelled as such in the UI).

## Docs

- `SYNQ_2.0_IMPLEMENTATION_REPORT.md` — what was built and verified,
  with evidence labels.
- `GO_LIVE_REPORT.md` — go-live status, owner steps, checklist.
- `SMTP_SETUP.md` — custom email setup (Resend + Supabase).
- `AUDIT_2.0.md` — the pre-build audit and backend decision record.
