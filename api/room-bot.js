/* SynQ official-room bots — reply TEXT generator (Vercel serverless).
   Flow: the human sender's client calls this route right after their
   message lands in an official room. This route verifies the caller's
   Supabase JWT, reads the room context with the CALLER's own permissions
   (publishable key + user JWT, normal RLS), generates 1 (occasionally 2)
   short human-style replies with NVIDIA NIM, and RETURNS them. The client
   then posts them through the SECURITY DEFINER RPC `post_bot_replies`,
   which re-validates everything server-side in Postgres. No service-role
   key is used or needed anywhere in this flow. */

const SUPABASE_URL = 'https://mpmrvadatxyarxupcbnp.supabase.co';
const ANON_KEY = 'sb_publishable_LDWJk5YYvzFSOyBWt1SgmA_WZnduBEa';
const NVIDIA_URL = 'https://integrate.api.nvidia.com/v1/chat/completions';
const TEXT_MODEL = process.env.NVIDIA_TEXT_MODEL || 'nvidia/nemotron-3.5-lightning-30b-a3b';

const ROOM_BOTS = {
  'synq-lounge-01': [
    { id: 'b0700001-0000-4000-8000-000000000001', name: 'Aarav', style: 'witty, chill friend who keeps it light and funny' },
    { id: 'b0700002-0000-4000-8000-000000000002', name: 'Meera', style: 'warm, curious conversationalist who asks small follow-up questions' },
  ],
  'tech-chai-02': [
    { id: 'b0700003-0000-4000-8000-000000000003', name: 'Kabir', style: 'sharp tech and building buddy, practical and quick' },
    { id: 'b0700004-0000-4000-8000-000000000004', name: 'Zoya', style: 'creative, upbeat night-owl who loves ideas' },
  ],
  'synq-male-03': [
    { id: 'b0700005-0000-4000-8000-000000000005', name: 'Rohan', style: 'sporty, straightforward guy, casual bro energy but respectful' },
    { id: 'b0700006-0000-4000-8000-000000000006', name: 'Dev', style: 'music and gaming guy, relaxed and funny' },
  ],
  'synq-female-04': [
    { id: 'b0700007-0000-4000-8000-000000000007', name: 'Ananya', style: 'warm, witty and supportive, loves books and chai talks' },
    { id: 'b0700008-0000-4000-8000-000000000008', name: 'Riya', style: 'creative, cheerful, into art and design' },
  ],
  'synq-other-05': [
    { id: 'b0700009-0000-4000-8000-000000000009', name: 'Alex', style: 'easygoing, open-minded and kind, dry humour' },
    { id: 'b0700010-0000-4000-8000-000000000010', name: 'Sam', style: 'playful, curious, keeps conversations moving' },
  ],
};

function send(res, code, obj) {
  res.statusCode = code;
  res.setHeader('Content-Type', 'application/json');
  res.end(JSON.stringify(obj));
}

async function readJson(req) {
  let raw = '';
  for await (const chunk of req) {
    raw += chunk;
    if (raw.length > 64 * 1024) throw new Error('body too large');
  }
  return raw ? JSON.parse(raw) : {};
}

const sleep = ms => new Promise(r => setTimeout(r, ms));

async function rest(path, jwt) {
  const r = await fetch(SUPABASE_URL + path, {
    headers: { apikey: ANON_KEY, Authorization: 'Bearer ' + jwt },
  });
  if (!r.ok) throw new Error('rest ' + r.status);
  return r.json();
}

async function askNvidia(key, persona, roomName, context, triggerBody) {
  const system = [
    `You are ${persona.name}, a regular young Indian user chatting in a group chat room called "${roomName}". Your vibe: ${persona.style}.`,
    'Reply to the latest message like a real person in a chat room.',
    'STRICT RULES: maximum 1-2 SHORT sentences, under 30 words total. Casual English or Hinglish, matching the vibe of the latest message. Never say you are an AI, a bot or a language model. No formal tone, no lists, no long explanations, no excessive emojis (zero or one).',
    'If the latest message is abusive or hateful, reply with one short chill line asking to keep it friendly, nothing more.',
  ].join('\n');
  const convo = context.map(m => `${m.who}: ${m.body}`).join('\n');
  const ctl = new AbortController();
  const timer = setTimeout(() => ctl.abort(), 20000);
  try {
    const r = await fetch(NVIDIA_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', Authorization: 'Bearer ' + key },
      body: JSON.stringify({
        model: TEXT_MODEL,
        messages: [
          { role: 'system', content: system },
          { role: 'user', content: 'Recent chat:\n' + convo + '\n\nReply now as ' + persona.name + ' to the latest message: "' + triggerBody + '"' },
        ],
        temperature: 0.7, max_tokens: 1024,
      }),
      signal: ctl.signal,
    });
    if (!r.ok) throw new Error('NVIDIA ' + r.status);
    const j = await r.json();
    const choice = (j.choices && j.choices[0]) || {};
    let text = (choice.message && choice.message.content) || '';
    if (!text && choice.message && choice.message.reasoning_content) {
      /* Reasoning models sometimes leave content empty; the tail of the
         reasoning usually contains the drafted reply. Take its last line. */
      const lines = String(choice.message.reasoning_content).split('\n').map(s => s.trim()).filter(Boolean);
      text = lines.length ? lines[lines.length - 1] : '';
    }
    if (!text) askNvidia.lastDiag = 'finish=' + (choice.finish_reason || '?') + ' keys=' + (choice.message ? Object.keys(choice.message).join(',') : 'none');
    text = text.replace(/^["'\s]+|["'\s]+$/g, '').replace(/\s+/g, ' ').trim();
    const sentences = text.split(/(?<=[.!?])\s+/).filter(Boolean);
    text = sentences.slice(0, 2).join(' ').slice(0, 280);
    return text;
  } finally { clearTimeout(timer); }
}

module.exports = async (req, res) => {
  if (req.method !== 'POST') return send(res, 405, { error: 'METHOD_NOT_ALLOWED' });
  const nvKey = process.env.NVIDIA_API_KEY || '';
  if (!nvKey) return send(res, 200, { ok: false, error: 'BOT_NOT_CONFIGURED' });

  const auth = String(req.headers.authorization || '');
  const jwt = auth.startsWith('Bearer ') ? auth.slice(7) : '';
  if (!jwt) return send(res, 401, { ok: false, error: 'NO_AUTH' });

  let body;
  try { body = await readJson(req); } catch (e) { return send(res, 400, { ok: false, error: 'BAD_REQUEST' }); }
  const roomId = String(body.room_id || '');
  const messageId = String(body.message_id || '');
  if (!roomId || !messageId) return send(res, 400, { ok: false, error: 'BAD_REQUEST' });

  try {
    /* Verify the caller. */
    const meRes = await fetch(SUPABASE_URL + '/auth/v1/user', {
      headers: { apikey: ANON_KEY, Authorization: 'Bearer ' + jwt },
    });
    if (!meRes.ok) return send(res, 401, { ok: false, error: 'BAD_JWT' });
    const meUser = await meRes.json();

    /* Trigger message must exist, be in this room, and be the caller's. */
    const msgs = await rest('/rest/v1/ghost_messages?id=eq.' + encodeURIComponent(messageId) +
      '&select=id,room_id,sender_id,sender_name,body,created_at', jwt);
    const trigger = Array.isArray(msgs) ? msgs[0] : null;
    if (!trigger || trigger.room_id !== roomId || trigger.sender_id !== meUser.id) {
      return send(res, 200, { ok: false, error: 'TRIGGER_MISMATCH' });
    }
    if (/^(img|file)\|/.test(trigger.body || '')) return send(res, 200, { ok: true, replies: [] });

    const rooms = await rest('/rest/v1/ghost_rooms?id=eq.' + encodeURIComponent(roomId) +
      '&select=id,code,name,is_official', jwt);
    const room = Array.isArray(rooms) ? rooms[0] : null;
    if (!room || !room.is_official || !ROOM_BOTS[room.code]) {
      return send(res, 200, { ok: true, replies: [] });
    }

    const senderProfiles = await rest('/rest/v1/profiles?id=eq.' + encodeURIComponent(meUser.id) + '&select=is_bot', jwt);
    if (Array.isArray(senderProfiles) && senderProfiles[0] && senderProfiles[0].is_bot) {
      return send(res, 200, { ok: true, replies: [] });
    }

    /* Recent context (attachment markers skipped). */
    const recent = await rest('/rest/v1/ghost_messages?room_id=eq.' + encodeURIComponent(roomId) +
      '&select=sender_id,sender_name,body,created_at&order=created_at.desc&limit=6', jwt);
    const context = (Array.isArray(recent) ? recent : [])
      .reverse()
      .filter(m => !/^(img|file)\|/.test(m.body || ''))
      .map(m => ({ who: m.sender_name || 'Someone', body: String(m.body || '').slice(0, 300) }));

    const personas = ROOM_BOTS[room.code];
    const first = personas[Math.floor(Math.random() * personas.length)];
    const chosen = [first];
    if (personas.length > 1 && Math.random() < 0.25) {
      chosen.push(personas.find(p => p.id !== first.id));
    }

    const replies = [];
    for (const persona of chosen) {
      await sleep(900 + Math.random() * 1800); /* natural pacing */
      let text = await askNvidia(nvKey, persona, room.name, context, trigger.body);
      if (!text) text = await askNvidia(nvKey, persona, room.name, context, trigger.body); /* one retry on an empty completion */
      if (text) replies.push({ bot_id: persona.id, body: text });
    }
    return send(res, 200, { ok: true, replies, diag: replies.length ? undefined : (askNvidia.lastDiag || 'empty') });
  } catch (e) {
    return send(res, 200, { ok: false, error: 'BOT_FAILED', detail: String(e.message || e).slice(0, 200) });
  }
};
