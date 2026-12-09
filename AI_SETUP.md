# SynQ AI — Setup (owner)

SynQ AI is powered by a small serverless route, `api/ai.js`, deployed with the
site on Vercel. It talks to **NVIDIA NIM** (free tier) and can optionally use
Google Gemini later. No API key ever appears in the app code or in GitHub —
keys live only in Vercel Environment Variables.

## The 1 step (only if AI shows "not configured")

1. Go to **vercel.com → project `synq` → Settings → Environment Variables**
   and add:
   - Name: `NVIDIA_API_KEY`
   - Value: your `nvapi-...` key from https://build.nvidia.com (profile →
     API Keys → Generate API Key)
   - Environments: Production (and Preview if you want it there too)
2. Redeploy: **Deployments → ⋯ on the latest deployment → Redeploy**
   (any new push to `main` also picks it up automatically).

That's it — SynQ AI starts answering immediately, no code change needed.

## How it works

- Text & document questions → `nvidia/nemotron-3.5-lightning-30b-a3b`
- Photos → `nvidia/nemotron-3.5-super-vl-120b-a12b`

(Updated 9 Dec 2026: the older Llama models reached end-of-life on NVIDIA NIM —
410 Gone — so the defaults were switched to models live on the account.
Override anytime with the NVIDIA_TEXT_MODEL / NVIDIA_VISION_MODEL env vars.)
  (override with env vars `NVIDIA_TEXT_MODEL` / `NVIDIA_VISION_MODEL`)
- Attachments up to **20 MB** are uploaded by the app to a private Supabase
  bucket (`ai-uploads`, only the owner can read their own files) and passed
  to `/api/ai` as a short-lived signed URL, so Vercel's 4.5 MB request-body
  limit is never hit. The route fetches the file server-side, extracts text
  from TXT/CSV/JSON/code/DOCX/PDF, or sends images to the vision model.
- Optional: set `GEMINI_API_KEY` instead (or as well) and the route will use
  Gemini `gemini-2.5-flash` when no NVIDIA key is present.

## If AI shows an error in the app

- "AI is not switched on yet" → `NVIDIA_API_KEY` missing (see the 1 step).
- "Could not fetch the attachment" → the signed URL expired; just resend.
- "The assistant could not answer" → provider hiccup or quota; try again.
