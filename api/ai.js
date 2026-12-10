/* SynQ AI — serverless route (Vercel).
   Primary provider: NVIDIA NIM (OpenAI-compatible chat completions).
   Optional fallback: Google Gemini, if GEMINI_API_KEY is ever set.
   Keys live ONLY in Vercel Environment Variables — never in client code.

   Request  (POST, JSON): { prompt, history?: [{role, content}],
                            fileUrl?, fileMime?, fileName? }
   Response (JSON):       { text }  or  { error: "AI_NOT_CONFIGURED" } etc.

   Files arrive as a short-lived Supabase signed URL (private ai-uploads
   bucket), so request bodies stay tiny and never hit Vercel's 4.5 MB limit.
*/

const NVIDIA_URL = 'https://integrate.api.nvidia.com/v1/chat/completions';
/* Measured 10 Dec 2026: this NVIDIA key is NOT entitled to the small
   llama/mistral/nano models (each 404s and burns ~1s), only to the
   Nemotron family. The lightning model is a reasoning model and needed
   5-11s before its first token, so requests below send
   chat_template_kwargs.enable_thinking=false to skip the thinking phase.
   If the endpoint rejects that field, the call retries once without it. */
const TEXT_MODELS = (process.env.NVIDIA_TEXT_MODEL ? [process.env.NVIDIA_TEXT_MODEL] : []).concat([
  'nvidia/nemotron-3.5-lightning-30b-a3b',
]);

function nvidiaBody(model, messages, stream, withKwargs) {
  const body = { model, messages, temperature: 0.6, max_tokens: 2048 };
  if (stream) body.stream = true;
  if (withKwargs) body.chat_template_kwargs = { enable_thinking: false };
  return JSON.stringify(body);
}
const VISION_MODEL = process.env.NVIDIA_VISION_MODEL || 'nvidia/nemotron-3.5-super-vl-120b-a12b';
const MAX_TEXT_CHARS = 60000; /* ~15k tokens of document text, safely truncated */

function send(res, code, obj) {
  res.statusCode = code;
  res.setHeader('Content-Type', 'application/json');
  res.end(JSON.stringify(obj));
}

async function readJson(req) {
  let raw = '';
  for await (const chunk of req) {
    raw += chunk;
    if (raw.length > 1024 * 1024) throw new Error('body too large');
  }
  return raw ? JSON.parse(raw) : {};
}

/* Minimal DOCX text extraction: a .docx is a zip; pull word/document.xml
   and strip the tags. Uses zlib inflate for deflated entries. */
function extractDocxText(buf) {
  const zlib = require('zlib');
  let off = 0;
  while (off < buf.length - 4) {
    if (buf.readUInt32LE(off) !== 0x04034b50) break;
    const method = buf.readUInt16LE(off + 8);
    const compSize = buf.readUInt32LE(off + 18);
    const nameLen = buf.readUInt16LE(off + 26);
    const extraLen = buf.readUInt16LE(off + 28);
    const name = buf.toString('utf8', off + 30, off + 30 + nameLen);
    const dataStart = off + 30 + nameLen + extraLen;
    if (name === 'word/document.xml') {
      const comp = buf.subarray(dataStart, dataStart + compSize);
      const xml = (method === 8 ? zlib.inflateRawSync(comp) : comp).toString('utf8');
      return xml
        .replace(/<w:p[ >]/g, '\n<w:p ')
        .replace(/<[^>]+>/g, '')
        .replace(/&amp;/g, '&').replace(/&lt;/g, '<').replace(/&gt;/g, '>')
        .replace(/&quot;/g, '"').replace(/&#39;/g, "'")
        .replace(/\n{3,}/g, '\n\n').trim();
    }
    off = dataStart + compSize;
  }
  return '';
}

/* Minimal PDF text extraction: inflate FlateDecode streams and pull the
   text-showing operators. Works for ordinary text-based PDFs; scanned
   image PDFs return little or nothing and are reported honestly. */
function extractPdfText(buf) {
  const zlib = require('zlib');
  const latin = buf.toString('latin1');
  const parts = [];
  let idx = 0;
  while (true) {
    const s = latin.indexOf('stream', idx);
    if (s < 0) break;
    let start = s + 6;
    if (latin[start] === '\r') start++;
    if (latin[start] === '\n') start++;
    const e = latin.indexOf('endstream', start);
    if (e < 0) break;
    idx = e + 9;
    try {
      const inflated = zlib.inflateSync(buf.subarray(start, e)).toString('latin1');
      const texts = [];
      const re = /\((?:\\.|[^\\()])*\)\s*Tj|\[(?:[^\]])*\]\s*TJ/g;
      let m;
      while ((m = re.exec(inflated)) !== null) {
        const seg = m[0];
        const strings = seg.match(/\((?:\\.|[^\\()])*\)/g) || [];
        for (const st of strings) {
          texts.push(st.slice(1, -1)
            .replace(/\\n/g, '\n').replace(/\\r/g, '')
            .replace(/\\\(/g, '(').replace(/\\\)/g, ')').replace(/\\\\/g, '\\'));
        }
        texts.push(' ');
      }
      if (texts.length) parts.push(texts.join(''));
    } catch (e2) { /* not a flate stream — skip */ }
  }
  return parts.join('\n').replace(/[ \t]{2,}/g, ' ').trim();
}

const SYSTEM_PROMPT = [
  'You are SynQ AI, the friendly assistant inside the SynQ messaging app in India.',
  '',
  'LANGUAGE — this is your most important skill:',
  '- You fluently understand Hinglish (Hindi written in Roman letters, e.g. "ky horha" = "kya ho raha hai", "ye dhund doge" = "will you find this for me", "kya h ye", "batao", "sahi h", "acha", "mtlb", "krdo", "chahiye"), Hindi in Devanagari, and English, including casual chat spelling, typos and shorthand. Interpret the intent, never the literal spelling.',
  '- ALWAYS reply in the same language and script the user used: Hinglish in -> natural friendly Hinglish out (Roman letters, like a friend texting). Hindi (Devanagari) in -> Hindi out. English in -> English out. Mixed input -> match the dominant style.',
  '- NEVER say a phrase "isn\'t something I recognize", never claim you cannot understand casual language, and never add disclaimers about editing or removing things from an image unless the user actually asked you to edit it.',
  '',
  'STYLE:',
  '- Crisp, direct and genuinely helpful. No robotic filler, no long preambles. Simple markdown is fine (bold, short lists, links).',
  '- For greetings and small talk ("ky horha", "kya haal hai", "what\'s up"), reply like a friendly person and lightly ask what they need.',
  '',
  'IMAGES AND PRODUCT HUNTING:',
  '- When an image is attached, first identify what it actually shows (product, brand, model, visible price, text) and answer the user\'s real intent about it.',
  '- If the user asks you to find something from an image ("ye dhund doge", "ye kahan milega", "find this", "buy link do"), name the exact product as precisely as you can and give ready-to-open search links built from that product name (URL-encoded), as markdown links, for example:',
  '  [Search on Amazon](https://www.amazon.in/s?k=PRODUCT+NAME), [Search on Flipkart](https://www.flipkart.com/search?q=PRODUCT+NAME), [Search on Myntra](https://www.myntra.com/PRODUCT-NAME) (only for fashion), [Google Shopping](https://www.google.com/search?tbm=shop&q=PRODUCT+NAME).',
  '  Mention any price, brand or details visible in the image. If the exact model is unclear, say what it looks like and still give the closest search links.',
  '- For documents, answer from the document content that was shared with you.',
].join('\n');

async function callNvidia(key, model, messages) {
  const ctl = new AbortController();
  const timer = setTimeout(() => ctl.abort(), 45000);
  try {
    let r = await fetch(NVIDIA_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', Authorization: 'Bearer ' + key },
      body: nvidiaBody(model, messages, false, true),
      signal: ctl.signal,
    });
    if (!r.ok) {
      /* Endpoint may reject chat_template_kwargs — retry once without it. */
      r = await fetch(NVIDIA_URL, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Authorization: 'Bearer ' + key },
        body: nvidiaBody(model, messages, false, false),
        signal: ctl.signal,
      });
    }
    if (!r.ok) {
      const t = await r.text().catch(() => '');
      throw new Error('NVIDIA ' + r.status + ': ' + t.slice(0, 300));
    }
    const j = await r.json();
    return (j.choices && j.choices[0] && j.choices[0].message && j.choices[0].message.content) || '';
  } finally { clearTimeout(timer); }
}

/* Stream NVIDIA tokens to the client as SSE: data: {"t":"..."}\n\n per
   delta, then data: {"done":true}. If the upstream fails before the first
   token, a single data: {"error":"AI_UPSTREAM_FAILED"} event is sent so the
   client can show its normal fallback message. */
async function streamNvidia(key, model, messages, res, firstTokenMs) {
  const ctl = new AbortController();
  const timer = setTimeout(() => ctl.abort(), 60000);
  let wrote = false;
  /* First-token budget: if this model has not produced a single token in
     firstTokenMs, abort so the caller can fall through to the next model
     instead of leaving the user staring at "Thinking...". The last model
     in the chain gets no budget (0) so a reply always streams eventually. */
  const firstTimer = firstTokenMs > 0 ? setTimeout(() => { if (!wrote) ctl.abort(); }, firstTokenMs) : null;
  try {
    let r = await fetch(NVIDIA_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', Authorization: 'Bearer ' + key },
      body: nvidiaBody(model, messages, true, true),
      signal: ctl.signal,
    });
    if (!r.ok || !r.body) {
      /* Endpoint may reject chat_template_kwargs — retry once without it. */
      r = await fetch(NVIDIA_URL, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Authorization: 'Bearer ' + key },
        body: nvidiaBody(model, messages, true, false),
        signal: ctl.signal,
      });
    }
    if (!r.ok || !r.body) throw new Error('NVIDIA stream ' + r.status);
    res.statusCode = 200;
    res.setHeader('X-SynQ-Model', model);
    res.setHeader('Content-Type', 'text/event-stream');
    res.setHeader('Cache-Control', 'no-cache, no-transform');
    res.setHeader('X-Accel-Buffering', 'no');
    const reader = r.body.getReader();
    const decoder = new TextDecoder();
    let buf = '';
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      buf += decoder.decode(value, { stream: true });
      let idx;
      while ((idx = buf.indexOf('\n\n')) >= 0) {
        const rawEvent = buf.slice(0, idx); buf = buf.slice(idx + 2);
        for (const line of rawEvent.split('\n')) {
          const t = line.trim();
          if (!t.startsWith('data:')) continue;
          const payload = t.slice(5).trim();
          if (payload === '[DONE]') continue;
          try {
            const j = JSON.parse(payload);
            const delta = j.choices && j.choices[0] && j.choices[0].delta && j.choices[0].delta.content;
            if (delta) { wrote = true; res.write('data: ' + JSON.stringify({ t: delta }) + '\n\n'); }
          } catch (e) { /* partial JSON line — ignore */ }
        }
      }
    }
    res.write('data: ' + JSON.stringify({ done: true }) + '\n\n');
    res.end();
    return true;
  } catch (e) {
    clearTimeout(timer); if (firstTimer) clearTimeout(firstTimer);
    if (!wrote && !res.headersSent) return false; /* caller falls back to JSON */
    try { res.write('data: ' + JSON.stringify({ error: 'AI_UPSTREAM_FAILED' }) + '\n\n'); res.end(); } catch (e2) {}
    return true;
  } finally { clearTimeout(timer); if (firstTimer) clearTimeout(firstTimer); }
}

async function callGemini(key, prompt, image) {
  const parts = [{ text: prompt }];
  if (image) parts.push({ inlineData: { mimeType: image.mime, data: image.b64 } });
  const r = await fetch('https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent?key=' + encodeURIComponent(key), {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ contents: [{ role: 'user', parts }] }),
  });
  if (!r.ok) throw new Error('Gemini ' + r.status);
  const j = await r.json();
  const c = j.candidates && j.candidates[0] && j.candidates[0].content;
  return c ? c.parts.map(p => p.text || '').join('') : '';
}

module.exports = async (req, res) => {
  if (req.method !== 'POST') return send(res, 405, { error: 'METHOD_NOT_ALLOWED' });
  const nvKey = process.env.NVIDIA_API_KEY || '';
  const gemKey = process.env.GEMINI_API_KEY || '';
  if (!nvKey && !gemKey) return send(res, 200, { error: 'AI_NOT_CONFIGURED' });

  let body;
  try { body = await readJson(req); } catch (e) { return send(res, 400, { error: 'BAD_REQUEST' }); }
  const prompt = String(body.prompt || '').slice(0, 8000);
  const history = Array.isArray(body.history) ? body.history.slice(-8) : [];

  /* Fetch the attachment (if any) from its signed URL, server-side. */
  let image = null;      /* { mime, b64 } for vision models */
  let docText = '';      /* extracted text for documents */
  let docNote = '';
  if (body.fileUrl) {
    try {
      const fr = await fetch(String(body.fileUrl), { headers: { 'User-Agent': 'SynQ/2.1 (server-side fetch)' } });
      if (!fr.ok) throw new Error('fetch ' + fr.status);
      const buf = Buffer.from(await fr.arrayBuffer());
      const mime = String(body.fileMime || fr.headers.get('content-type') || '');
      const name = String(body.fileName || 'file');
      if (mime.startsWith('image/')) {
        image = { mime, b64: buf.toString('base64') };
      } else if (/\.docx$/i.test(name)) {
        docText = extractDocxText(buf);
        if (!docText) docNote = 'The DOCX file could not be read as text.';
      } else if (/\.pdf$/i.test(name) || mime === 'application/pdf') {
        docText = extractPdfText(buf);
        if (!docText) docNote = 'The PDF appears to contain no extractable text (it may be scanned images).';
      } else if (mime.startsWith('text/') || /\.(txt|md|csv|json|js|ts|py|java|c|cpp|html|css|xml|log)$/i.test(name)) {
        docText = buf.toString('utf8');
      } else if (mime.startsWith('audio/') || mime.startsWith('video/')) {
        docNote = 'Audio/video understanding is not supported yet — the file name and type were shared with the assistant.';
      } else {
        docText = buf.toString('utf8');
        if (!docText.trim()) docNote = 'The file could not be read as text.';
      }
      if (docText.length > MAX_TEXT_CHARS) {
        docText = docText.slice(0, MAX_TEXT_CHARS) + '\n…[document truncated to fit the model context]';
      }
      if (docText) docText = 'Attached file "' + name + '" content:\n---\n' + docText + '\n---';
      if (docNote) docNote = 'Note about the attached file "' + name + '": ' + docNote;
    } catch (e) {
      return send(res, 200, { error: 'FILE_FETCH_FAILED', detail: String(e.message || e).slice(0, 200) });
    }
  }

  const userText = [docText, docNote, prompt || (image ? 'Describe this image and answer any question implied by it.' : '')]
    .filter(Boolean).join('\n\n');
  if (!userText && !image) return send(res, 400, { error: 'EMPTY_PROMPT' });

  try {
    if (nvKey) {
      const models = image ? [VISION_MODEL] : TEXT_MODELS;
      const messages = [
        { role: 'system', content: SYSTEM_PROMPT },
        ...history.map(h => ({ role: h.role === 'assistant' ? 'assistant' : 'user', content: String(h.content || '').slice(0, 4000) })),
      ];
      if (image) {
        messages.push({ role: 'user', content: [
          { type: 'text', text: userText || 'Describe this image.' },
          { type: 'image_url', image_url: { url: 'data:' + image.mime + ';base64,' + image.b64 } },
        ] });
      } else {
        messages.push({ role: 'user', content: userText });
      }
      /* Streaming by default: first token reaches the user in ~1-2s instead
         of waiting for the full completion. Text chats walk the fast-model
         chain: a model that errors or stalls past the first-token budget
         falls through to the next. Clients that ask for stream:false (or
         when every stream start fails) get the classic JSON, also chained. */
      if (body.stream !== false) {
        for (let i = 0; i < models.length; i++) {
          const budget = i === models.length - 1 ? 0 : 5000;
          const streamed = await streamNvidia(nvKey, models[i], messages, res, budget);
          if (streamed) return;
        }
      }
      let text = '';
      let lastErr = null;
      let usedModel = null;
      for (const m of models) {
        try { text = await callNvidia(nvKey, m, messages); if (text) { usedModel = m; break; } }
        catch (e) { lastErr = e; }
      }
      if (!text && lastErr) throw lastErr;
      return send(res, 200, { text: text || 'I could not generate a reply just now — please try again.', model: usedModel });
    }
    const full = history.map(h => (h.role === 'assistant' ? 'Assistant: ' : 'User: ') + String(h.content || '')).join('\n');
    const text = await callGemini(gemKey, SYSTEM_PROMPT + '\n\n' + (full ? full + '\n' : '') + 'User: ' + userText, image);
    return send(res, 200, { text: text || 'I could not generate a reply just now — please try again.' });
  } catch (e) {
    return send(res, 200, { error: 'AI_UPSTREAM_FAILED', detail: String(e.message || e).slice(0, 300) });
  }
};
