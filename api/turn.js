/* SynQ TURN credentials endpoint.
   Returns short-lived TURN credentials when a provider key is configured in
   Vercel Environment Variables, otherwise returns the public fallback config
   (Google STUN + Metered Open Relay shared TURN). No secrets live in code:
     - METERED_APP_NAME + METERED_TURN_API_KEY  -> Metered.ca TURN (free tier)
     - CF_TURN_TOKEN_ID + CF_TURN_TOKEN        -> Cloudflare Calls TURN
   The client caches the answer and never blocks the handshake on this call. */

const FALLBACK = [
  { urls: 'stun:stun.l.google.com:19302' },
  { urls: 'stun:stun1.l.google.com:19302' },
  { urls: 'turn:openrelay.metered.ca:80', username: 'openrelayproject', credential: 'openrelayproject' },
  { urls: 'turn:openrelay.metered.ca:443', username: 'openrelayproject', credential: 'openrelayproject' },
  { urls: 'turn:openrelay.metered.ca:443?transport=tcp', username: 'openrelayproject', credential: 'openrelayproject' }
];

module.exports = async (req, res) => {
  res.setHeader('Cache-Control', 's-maxage=300, stale-while-revalidate=60');
  try {
    /* Cloudflare Calls TURN: POST generates ephemeral credentials. */
    const cfId = process.env.CF_TURN_TOKEN_ID;
    const cfToken = process.env.CF_TURN_TOKEN;
    if (cfId && cfToken) {
      const r = await fetch(`https://rtc.live.cloudflare.com/v1/turn/keys/${cfId}/credentials/generate`, {
        method: 'POST',
        headers: { Authorization: `Bearer ${cfToken}`, 'Content-Type': 'application/json' },
        body: JSON.stringify({ ttl: 3600 })
      });
      if (r.ok) {
        const j = await r.json();
        if (j && j.iceServers) {
          const cf = Array.isArray(j.iceServers) ? j.iceServers : [j.iceServers];
          return res.status(200).json({ iceServers: [...FALLBACK.slice(0, 2), ...cf], source: 'cloudflare' });
        }
      }
    }
    /* Metered.ca TURN (free tier): GET returns ready-to-use iceServers. */
    const mApp = process.env.METERED_APP_NAME;
    const mKey = process.env.METERED_TURN_API_KEY;
    if (mApp && mKey) {
      const r = await fetch(`https://${mApp}.metered.live/api/v1/turn/credentials?apiKey=${encodeURIComponent(mKey)}`);
      if (r.ok) {
        const arr = await r.json();
        if (Array.isArray(arr) && arr.length) {
          return res.status(200).json({ iceServers: arr, source: 'metered' });
        }
      }
    }
  } catch (e) { /* fall through to the public fallback */ }
  return res.status(200).json({ iceServers: FALLBACK, source: 'openrelay-fallback' });
};
