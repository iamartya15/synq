# SynQ — "Continue with Google" setup (owner steps)

The app code is already done: the entry card and the guest upgrade option in
Settings → Account both call Supabase's Google OAuth flow. What is missing is
**your** Google credentials inside Supabase — only the project owner can do
this part. It takes about 10 minutes and costs nothing.

Until this is done, tapping "Continue with Google" shows a friendly
"Google sign-in is not switched on yet" message. Guest and email sign-in keep
working normally.

---

## Step 1 — Create the OAuth client in Google Cloud Console

1. Go to <https://console.cloud.google.com/> and sign in with the Google
   account you want to own the app.
2. Top bar → project picker → **New Project** → name it `SynQ` → **Create**.
   Select the new project.
3. Left menu → **APIs & Services → OAuth consent screen**.
   - User type: **External** → Create.
   - App name: `SynQ`, user support email: your email, developer contact:
     your email. Save and continue through the remaining steps (Scopes and
     Test users can be left as-is for now; while the consent screen is in
     "Testing" mode only listed test users can sign in — add yourself as a
     test user, and publish the app later when you open it to everyone).
4. Left menu → **APIs & Services → Credentials** → **Create Credentials →
   OAuth client ID**.
   - Application type: **Web application**
   - Name: `SynQ Web`
   - **Authorized redirect URI** (this exact value, nothing else):
     ```
     https://mpmrvadatxyarxupcbnp.supabase.co/auth/v1/callback
     ```
   - Create. Google shows a **Client ID** and a **Client Secret** — keep
     this tab open; you will paste both into Supabase next. (Never put the
     secret in the website code or in GitHub — it only goes into Supabase.)

## Step 2 — Turn Google on in Supabase

1. Go to the Supabase dashboard → project **synq** →
   **Authentication → Providers → Google**.
2. Toggle **Enable Sign in with Google** on.
3. Paste the **Client ID** and **Client Secret** from Step 1.
4. Save.

That is all that is strictly required for the entry-card button.

## Step 3 — Redirect URLs (already configured — just verify)

Supabase → **Authentication → URL Configuration** should already have:

- **Site URL:** `https://synq-iamartya15s-projects.vercel.app`
- **Redirect URLs:** `https://synq-iamartya15s-projects.vercel.app/**`

These were set when SynQ 2.0 was built. The app sends users back to the
site root after Google sign-in, which the wildcard entry covers. If you
later add a custom domain, add `https://your-domain/**` here too.

## Step 4 — (Only for the guest "upgrade with Google" button) Manual linking

The Settings → Account "Continue with Google" button for guest users uses
Supabase **identity linking**, which is a separate switch:

1. Supabase → **Authentication → Settings** (Auth settings page).
2. Enable **Allow manual linking**.
3. Save.

If this is off, the button shows a clear message explaining it is not
switched on yet — nothing breaks, and guests can still upgrade with email
and password instead.

## How it behaves once enabled

- New Google users get a profile automatically (schema Part 8): display
  name and avatar come from their Google account, a unique `@username` is
  generated from their email prefix, and the account is a full registered
  account (`is_guest = false`) — never a guest.
- Returning Google users sign straight into the same account.
- A guest who links Google from Settings keeps the **same** user id, so
  all chats, rooms and history carry over untouched.

## Troubleshooting

| Symptom | Fix |
|---|---|
| `redirect_uri_mismatch` from Google | The redirect URI in Google Cloud Console must be exactly `https://mpmrvadatxyarxupcbnp.supabase.co/auth/v1/callback` — no trailing slash, no extra path. |
| "Google sign-in is not switched on yet" in the app | Step 2 was not completed, or the provider toggle is off. |
| Google says the app is "not verified" / blocks sign-in | The consent screen is in Testing mode and the user is not a listed test user. Add them under OAuth consent screen → Test users, or publish the consent screen. |
| Guest upgrade button says manual linking is off | Do Step 4. |

---

## Google Drive backup (added 9 Dec 2026) — DONE

Settings → Chat Backup uses Google Identity Services with ONLY the
narrow `https://www.googleapis.com/auth/drive.file` scope (files SynQ
itself creates). The main "Continue with Google" login was NOT given
any Drive scope, so it stays warning-free. The two console checks the
feature needs were completed on 9 Dec 2026:

1. **Google Drive API: ENABLED** (APIs & Services → Library → Google
   Drive API) for the "SynQ" Cloud project.
2. **Authorized JavaScript origin added** to the "SynQ Web" OAuth
   client: `https://synq-iamartya15s-projects.vercel.app`
   (the Supabase redirect URI is unchanged).

Only the public Client ID is used in the app code — never the client
secret. If the site's domain ever changes, add the new origin to the
same OAuth client or Drive backup will refuse to start.
