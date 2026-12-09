/* SynQ official-room bots.
 *
 * Called by the web client right after a human posts in an official Ghost
 * Room. Verifies the caller's Supabase JWT, confirms the message is a real
 * human message in a bot-enabled room, then asks NVIDIA NIM for a short,
 * human-style reply in one of the room's bot personas and inserts it into
 * ghost_messages with the service role key.
 *
 * Secrets live ONLY in Vercel Environment Variables:
 *   SUPABASE_SERVICE_ROLE_KEY, NVIDIA_API_KEY
 * Nothing secret is ever returned to the client.
 */

const SUPABASE_URL = 'https://mpmrvadatxyarxupcbnp.supabase.co';
const TEXT_MODEL = process.env.NVIDIA_TEXT_MODEL || 'nvidia/nemotron-3.5-lightning-30b-a3b';

/* Room code -> personas. user_id values are the seeded bot profiles
   (public.profiles.is_bot = true); ghost_name matches ghost_members. */
const ROOM_BOTS = {
  'synq-lounge-01': [
    { user_id: 'b0700001-0000-4000-8000-000000000001', name: 'Aarav', style: 'witty, chill friend who jokes lightly and keeps things fun' },
    { user_id: 'b0700002-0000-4000-8000-000000000002', name: 'Meera', style: 'warm, curious conversationalist who asks small follow-up questions' },
  ],
  'tech-chai-02': [
    { user_id: 'b0700003-0000-4000-8000-000000000003', name: 'Kabir', style: 'sharp tech and build buddy, into coding, startups and gadgets' },
    { user_id: 'b0700004-0000-4000-8000-000000000004', name: 'Zoya', style: 'creative, upbeat night-owl who loves ideas, design and late-night talks' },
  ],
  'synq-male-03': [
    { user_id: 'b0700005-0000-4000-8000-000000000005', name: 'Rohan', style: 'easygoing guy, cricket, gym and college-life banter' },
    { user_id: 'b0700006-0000-4000-8000-000000000006', name: 'Dev', style: 'music and gaming guy, dry humour, short replies' },
  ],
  'synq-female-04': [
    { user_id: 'b0700007-0000-4000-8000-000000000007', name: 'Ananya', style: 'warm, thoughtful, books, chai and everyday-life chat' },
    { user_id: 'b0700008-0000-4000-8000-000000000008', name: 'Riya', style: 'cheerful, creative, art, reels and weekend plans' },
  ],
  'synq-other-05': [
    { user_id: 'b0700009-0000-4000-8000-000000000009', name: 'Alex', style: 'friendly, open-minded, travel and music chat' },
    { user_id: 'b0700010-0000-4000-8000-000000000010', name: 'Sam', style: 'calm, funny in a quiet way, movies and random facts' },
  ],
};

const sleep = ms => new Promise(r => setTimeout(r, ms));

async function sb(path, key, opts = {}) {
  const res = await fetch(SUPABASE_URL + path, {
    ...opts,
    headers: {
      apikey: key,
      Authorization: 'Bearer ' + key,
      'Content-Type': 'application/json',
      ...(opts.headers || {}),
    },
  });
  const text = await res.text();
  let json = null;
  try { json = text ? JSON.parse(text) : null; } catch (e) { /* keep null */ }
  return { status: res.status, json };
}

async function nimReply(persona, roomName, history, userText) {
  const key = process.env.NVIDIA_API_KEY;
  if (!key) return null;
  const convo = history
    .map(m => `${m.sender_name}: ${String(m.body || '').slice(0, 300)}`)
    .join('\n');
  const system =
    `You are ${persona.name}, a regular young Indian user chatting in a casual group chat room called "${roomName}". ` +
    `Your vibe: ${persona.style}. Reply to the latest message like a real friend in the room. ` +
    `STRICT RULES: maximum 1-2 short sentences, under 30 words total. Casual natural English or Hinglish, matching the energy of the room. ` +
    `Never say you are an AI, a bot, or a language model. No formal tone, no lists, no long explanations, no excessive emojis (zero or one max). ` +
    `If the latest message is abusive or hateful, reply with one short line asking everyone to keep it chill.`;
  const user =
    (convo ? `Recent chat:\n${convo}\n\n` : '') +
    `Latest message to reply to: ${userText}\n\nYour reply as ${persona.name}:`;
  const res = await fetch('https://integrate.api.nvidia.com/v1/chat/completions', {
    method: 'POST',
    headers: { Authorization: 'Bearer ' + key, 'Content-Type': 'application/json' },
    body: JSON.stringify({
      model: TEXT_MODEL,
      messages: [
        { role: 'system', content: system },
        { role: 'user', content: user },
      ],
      max_tokens: 90,
      temperature: 0.9,
      top_p: 0.95,
    }),
  });
  if (!res.ok) return null;
  const data = await res.json();
  let out = data && data.choices && data.choices[0] && data.choices[0].message
    ? String(data.choices[0].message.content || '')
    : '';
  out = out.replace(/^["'\s]+|["'\s]+$/g, '').replace(/\s+/g, ' ').trim();
  // Hard cap: keep at most the first two sentences.
  const parts = out.split(/(?<=[.!?])\s+/).filter(Boolean);
  out = parts.slice(0, 2).join(' ').slice(0, 280).trim();
  return out || null;
}

module.exports = async (req, res) => {
  if (req.method !== 'POST') {
    res.status(405).json({ error: 'METHOD_NOT_ALLOWED' });
    return;
  }
  const serviceKey = process.env.SUPABASE_SERVICE_ROLE_KEY;
  if (!serviceKey || !process.env.NVIDIA_API_KEY) {
    res.status(200).json({ ok: false, error: 'BOT_NOT_CONFIGURED' });
    return;
  }
  const auth = String(req.headers.authorization || '');
  const jwt = auth.toLowerCase().startsWith('bearer ') ? auth.slice(7) : '';
  if (!jwt) { res.status(401).json({ error: 'NO_TOKEN' }); return; }

  let body = req.body;
  if (typeof body === 'string') { try { body = JSON.parse(body); } catch (e) { body = {}; } }
  const roomId = body && body.room_id;
  const messageId = body && body.message_id;
  if (!roomId || !messageId) { res.status(400).json({ error: 'BAD_REQUEST' }); return; }

  try {
    /* 1) Verify the caller's JWT against Supabase Auth. */
    const meRes = await fetch(SUPABASE_URL + '/auth/v1/user', {
      headers: { apikey: serviceKey, Authorization: 'Bearer ' + jwt },
    });
    if (!meRes.ok) { res.status(401).json({ error: 'BAD_TOKEN' }); return; }
    const me = await meRes.json();

    /* 2) Load the triggering message + room. */
    const msgQ = await sb(
      `/rest/v1/ghost_messages?id=eq.${encodeURIComponent(messageId)}&select=id,room_id,sender_id,sender_name,body,created_at`,
      serviceKey
    );
    const msg = Array.isArray(msgQ.json) ? msgQ.json[0] : null;
    if (!msg || msg.room_id !== roomId || msg.sender_id !== me.id) {
      res.status(200).json({ ok: false, error: 'MESSAGE_MISMATCH' });
      return;
    }
    if (String(msg.body || '').startsWith('img|') || String(msg.body || '').startsWith('file|')) {
      res.status(200).json({ ok: true, skipped: 'attachment' });
      return;
    }
    const roomQ = await sb(
      `/rest/v1/ghost_rooms?id=eq.${encodeURIComponent(roomId)}&select=id,code,name,is_official`,
      serviceKey
    );
    const room = Array.isArray(roomQ.json) ? roomQ.json[0] : null;
    const personas = room && room.is_official ? ROOM_BOTS[room.code] : null;
    if (!room || !personas) { res.status(200).json({ ok: true, skipped: 'no_bots' }); return; }

    /* 3) The sender must be a real human profile (never reply to bots). */
    const profQ = await sb(
      `/rest/v1/profiles?id=eq.${encodeURIComponent(me.id)}&select=id,is_bot,is_guest`,
      serviceKey
    );
    const prof = Array.isArray(profQ.json) ? profQ.json[0] : null;
    if (!prof || prof.is_bot) { res.status(200).json({ ok: true, skipped: 'bot_sender' }); return; }

    /* 4) Idempotency + pacing: skip if a bot already answered this message,
       and keep at most one bot burst per few seconds per room. */
    const botIds = personas.map(p => p.user_id).join(',');
    const afterQ = await sb(
      `/rest/v1/ghost_messages?room_id=eq.${encodeURIComponent(roomId)}&sender_id=in.(${botIds})&created_at=gt.${encodeURIComponent(msg.created_at)}&select=id,created_at&order=created_at.asc&limit=5`,
      serviceKey
    );
    if (Array.isArray(afterQ.json) && afterQ.json.length) {
      res.status(200).json({ ok: true, skipped: 'already_replied' });
      return;
    }

    /* 5) Recent context for a natural reply. */
    const histQ = await sb(
      `/rest/v1/ghost_messages?room_id=eq.${encodeURIComponent(roomId)}&select=sender_id,sender_name,body,created_at&order=created_at.desc&limit=6`,
      serviceKey
    );
    const history = (Array.isArray(histQ.json) ? histQ.json : [])
      .slice().reverse()
      .filter(m => !String(m.body || '').startsWith('img|') && !String(m.body || '').startsWith('file|'));

    /* 6) Pick one persona (25% chance a second one chips in too). */
    const order = personas.slice();
    if (Math.random() < 0.5) order.reverse();
    const chosen = [order[0]];
    if (personas.length > 1 && Math.random() < 0.25) chosen.push(order[1]);

    let inserted = 0;
    for (const persona of chosen) {
      await sleep(1200 + Math.random() * 2500);
      const reply = await nimReply(persona, room.name, history, String(msg.body || '').slice(0, 500));
      if (!reply) continue;
      const ins = await sb('/rest/v1/ghost_messages', serviceKey, {
        method: 'POST',
        headers: { Prefer: 'return=minimal' },
        body: JSON.stringify({
          room_id: roomId,
          sender_id: persona.user_id,
          sender_name: persona.name,
          body: reply,
        }),
      });
      if (ins.status >= 200 && ins.status < 300) inserted++;
      history.push({ sender_id: persona.user_id, sender_name: persona.name, body: reply });
    }
    res.status(200).json({ ok: true, replies: inserted });
  } catch (err) {
    res.status(200).json({ ok: false, error: 'BOT_FAILED' });
  }
};
