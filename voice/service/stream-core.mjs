// Live dictation, shared by every web surface (User Voice's own page and Kitestring Web): while
// the user speaks, the recording-so-far goes to /v1/dictate/partial every few seconds and comes
// back as committed text (stable: those segments are closed) plus one live segment (provisional:
// the segment still being spoken, it may change). On stop, only the audio after the committed
// part is recognised again (/v1/dictate tail=1), so the last few seconds are all that is left.
//
// Nothing here is invented: the text shown is what the Mac's recogniser returned. Feedback is
// per partial round (about every 3 s, plus recognition time), not per word.
//
// The App (Swift, ios/VibeTermKit Dictation*.swift) speaks the same protocol through vibe-host
// with WAV slices; voice/shared/stream-cases.json holds the cases both implementations test.

// Same joining rule as the server (text.mjs joinText): a space only between Latin words, where
// punctuation closing a phrase ends a word (Hello: world) and an opening bracket/quote starts one;
// straight quotes " ' have no direction and get no space.
export function joinText(a, b) {
  a = (a || '').trim(); b = (b || '').trim();
  if (!a) return b; if (!b) return a;
  return a + (/[\p{Script=Latin}\p{M}0-9.,!?:;%)\]}»”’]$/u.test(a) && /^[\p{Script=Latin}0-9¿¡(\[«“]/u.test(b) ? ' ' : '') + b;
}

export const TIMING = {
  firstMs: 2500,      // first partial: about 2.5 s in, so the first words show early
  minGapMs: 1500,     // between the end of one round and the start of the next
  overlapMs: 2500,    // audio before the committed point re-sent so the recogniser has context
};

// MediaRecorder chunks → whole or tail blobs. The first chunk carries the container's init
// segment (mp4/webm), so a tail is [first chunk, chunks after fromMs - overlap]. `chunks`/`ends`
// may be the caller's own arrays (pushed to elsewhere); they are read, never copied.
export function chunkSource(type, chunks = [], ends = []) {
  return {
    type,
    push(blob, endMs) { if (blob && blob.size) { chunks.push(blob); ends.push(endMs); } },
    get size() { return chunks.length; },
    durationMs: () => ends.length ? ends[ends.length - 1] : 0,
    whole: () => chunks.length ? { body: new Blob(chunks, { type }), type, baseMs: 0, whole: true } : null,
    tail(fromMs) {
      if (!chunks.length) return null;
      const want = Math.max(0, fromMs - TIMING.overlapMs);
      let i = 0;
      while (i < ends.length - 1 && ends[i] <= want) i++;
      if (i <= 1) return this.whole();
      const baseMs = ends[i - 1];
      return { body: new Blob([chunks[0], ...chunks.slice(i)], { type }), type, baseMs, whole: false, expectMs: ends[ends.length - 1] - baseMs };
    },
    blobs: () => chunks.slice(), ends: () => ends.slice(),
  };
}

// How the committed/live/final text reaches the user: committed + live while recording,
// the final text after stop. `live` never becomes part of the result by itself.
export function liveView(committed, live) {
  return { stable: (committed || '').trim(), provisional: (live || '').trim(), text: joinText(committed, live) };
}

/**
 * One recording's live recognition.
 *   post(path, body, type, headers, timeoutMs, signal) → parsed JSON (throws {status} on HTTP errors)
 *   base: '/v1/dictate' (User Voice page) or the proxying server's path ('/api/voice')
 *   onUpdate({stable, provisional, text}) after every round that changed something
 */
export function createLive({ post, base = '/v1/dictate', lang = 'zh', source, onUpdate = () => {}, now = () => Date.now(), timing = TIMING }) {
  let committedText = '', committedMs = 0, live = '', busy = null, nextAt = timing.firstMs, tailUnsupported = false, rounds = 0, lastLatency = 0, stopped = false;
  const headers = () => committedText ? { 'x-hd-committed': encodeURIComponent(committedText.slice(-300)) } : {};
  const emit = () => onUpdate(liveView(committedText, live));
  const self = {
    get committedText() { return committedText; },
    get committedMs() { return committedMs; },
    get live() { return live; },
    get rounds() { return rounds; },
    get lastLatency() { return lastLatency; },
    get busy() { return !!busy; },
    /** The server could not decode a tail-only upload: send whole recordings from now on. */
    get tailUnsupported() { return tailUnsupported; },
    /** A recovered recording continues from what was committed before. */
    restore(saved) { committedText = saved?.committedText || ''; committedMs = saved?.committedMs || 0; live = ''; },
    snapshot: () => ({ committedText, committedMs }),
    /** Call often (every 250 ms is fine): sends a round when one is due and none is running. */
    tick(audio, elapsedMs, signal) {
      if (stopped || busy || elapsedMs < nextAt || !audio || !audio.size) return null;
      const job = (async () => {
        const t0 = now(), from = committedMs;
        let url = `${base}/partial?commit=1&lang=${encodeURIComponent(lang)}&from_ms=${from}`;
        try {
          let part = !tailUnsupported && from ? audio.tail(from) : audio.whole();
          let data;
          try { data = await post(url + (part && !part.whole ? `&base_ms=${part.baseMs}&expect_ms=${part.expectMs}` : ''), part.body, part.type, headers(), 15000, signal); }
          catch (e) { if (part.whole || !(e?.status === 422 || e?.message === 'undecodable')) throw e; data = { error: 'undecodable' }; }
          if (data?.error === 'undecodable' && !part.whole) {
            tailUnsupported = true;
            part = audio.whole();
            data = await post(url, part.body, part.type, headers(), 20000, signal);
          }
          if (stopped || !data || data.error) return;
          rounds++;
          let changed = false;
          if (data.commitText && data.commitEndMs > committedMs) { committedMs = data.commitEndMs; committedText = joinText(committedText, data.commitText); changed = true; }
          const nextLive = (data.live || '').trim();
          if (nextLive !== live) { live = nextLive; changed = true; }
          if (changed) emit();
        } catch { /* a missed round is not an error: the next round or the final covers it */ }
        finally {
          lastLatency = now() - t0;
          nextAt = Math.max(elapsedMs, 0) + lastLatency + Math.max(timing.minGapMs, Math.min(4000, lastLatency));
          busy = null;
        }
      })();
      busy = job;
      return job;
    },
    /** Waits for a running round (its commit counts) and stops further rounds. */
    async stop() { stopped = true; if (busy) { try { await busy; } catch {} } },
    /**
     * The final recognition: only the audio after the committed part when possible.
     * Returns {text, id, tailOnly}; text is the whole dictation (committed + new tail).
     */
    async final(audio, { signal, retry = (fn) => fn(), timeoutMs = 40000, source: src = source } = {}) {
      stopped = true;
      const from = committedText ? committedMs : 0;
      const head = from ? { 'x-hd-committed': encodeURIComponent(committedText.slice(-300)) } : {};
      const url = `${base}?lang=${encodeURIComponent(lang)}${src ? `&source=${encodeURIComponent(src)}` : ''}&from_ms=${from}&tail=1`;
      let data;
      const part = from && !tailUnsupported ? audio.tail(committedMs) : null;
      if (part && !part.whole) {
        try { data = await retry(() => post(`${url}&base_ms=${part.baseMs}&expect_ms=${part.expectMs}`, part.body, part.type, head, 25000, signal)); }
        catch (e) { if (!(e?.status === 422 || e?.message === 'undecodable')) throw e; tailUnsupported = true; }
      }
      if (!data) { const w = audio.whole(); data = await retry(() => post(url, w.body, w.type, head, timeoutMs, signal)); }
      const rest = (data?.text || '').trim();
      const text = data?.tail ? joinText(committedText, rest) : rest;
      return { text, id: data?.id || null, tailOnly: !!data?.tail };
    },
    /**
     * The whole recording recognised in one piece, after a tail-only final: the live rounds
     * decode a few seconds at a time (less context, more boundary errors) and only the tail gets
     * the second engine, so the text that stays is this one. Returns {text, id}.
     */
    async whole(audio, { signal, retry = (fn) => fn(), timeoutMs = 40000, source: src = source } = {}) {
      const w = audio.whole();
      if (!w) return { text: '', id: null };
      const url = `${base}?lang=${encodeURIComponent(lang)}${src ? `&source=${encodeURIComponent(src)}` : ''}&from_ms=0`;
      const data = await retry(() => post(url, w.body, w.type, {}, timeoutMs, signal));
      return { text: (data?.text || '').trim(), id: data?.id || null };
    },
  };
  return self;
}

// Protected tokens: what a polish must never change. Numbers (with units), paths, flags, code
// identifiers, URLs, backticked spans. ASCII classes only (no \w or \b), so Swift's ICU and
// JavaScript match the same tokens next to Chinese text. A polish that loses one falls back to the original text.
// Same list as VibeTermKit DictationGuard (cases in voice/shared/guard-cases.json). A space before
// % (Spanish "50 %", ordinary or no-break) is typography: the token is "50%".
const TOKEN = /`[^`\n]+`|https?:\/\/\S+|(?:~|\.{1,2})?\/[A-Za-z0-9_.\-~\/]+|(?<![A-Za-z0-9_-])--?[A-Za-z][A-Za-z0-9_-]*|(?<![A-Za-z0-9_])[A-Za-z_][A-Za-z0-9_]*(?:[._][A-Za-z0-9_]+)+(?![A-Za-z0-9_])|(?<![A-Za-z0-9_])[a-z]+[A-Z][A-Za-z0-9_]*(?![A-Za-z0-9_])|[0-9]+(?:[.,:][0-9]+)*(?:[ \u00A0\u202F]?%)?/g;
const tokens = text => (String(text || '').match(TOKEN) || []).map(t => t.endsWith('%') ? t.replace(/[ \u00A0\u202F]/g, '') : t);
export function protectedTokens(text) {
  return [...new Set(tokens(text))];
}
const tally = text => tokens(text).reduce((m, t) => m.set(t, (m.get(t) || 0) + 1), new Map());
/**
 * The polished text keeps every protected token of the original as a whole token, as often as
 * the original has it (10 → 100, /tmp/a → /tmp/abc, --force → --forceful are all changes);
 * otherwise the original wins.
 */
export function guardPolish(original, polished) {
  if (!polished || !polished.trim()) return { text: original, kept: false, lost: [] };
  const before = tally(original), after = tally(polished);
  const lost = [...before].filter(([t, n]) => (after.get(t) || 0) < n).map(([t]) => t);
  return lost.length ? { text: original, kept: false, lost } : { text: polished, kept: true, lost: [] };
}

/**
 * The same protection for spoken prose (the User Voice page): a long-form polish merges
 * repetitions, so a token only has to survive once, and a code-like name the speaker said
 * may come back as its corrected spelling (Cloud.AI → Claude.ai, near in letters and of the
 * same shape). Numbers, paths, flags, URLs and backticked spans must survive exactly.
 */
const CODE_NAME = /^[A-Za-z_][A-Za-z0-9_]*(?:[._][A-Za-z0-9_]+)+$|^[a-z]+[A-Z][A-Za-z0-9_]*$/;
const shape = (t) => t.replace(/[A-Za-z0-9]+/g, 'a');
function near(a, b) {
  a = a.toLowerCase(); b = b.toLowerCase();
  if (Math.abs(a.length - b.length) > 3) return false;
  const dp = Array.from({ length: b.length + 1 }, (_, j) => j);
  for (let i = 1; i <= a.length; i++) {
    let prev = dp[0]; dp[0] = i;
    for (let j = 1; j <= b.length; j++) { const t = dp[j]; dp[j] = Math.min(dp[j] + 1, dp[j - 1] + 1, prev + (a[i - 1] === b[j - 1] ? 0 : 1)); prev = t; }
  }
  return dp[b.length] <= Math.floor(Math.max(a.length, b.length) / 3);
}
const digits = (t) => t.replace(/\D/g, '');
export function guardSpokenPolish(original, polished) {
  if (!polished || !polished.trim()) return { text: original, kept: false, lost: [] };
  const after = new Set(protectedTokens(polished));
  // A corrected spelling may stand in for one original code name only (a.b and a.c cannot both
  // become a.b), and the digits in it must be the ones spoken (apiV1 never becomes apiV2).
  const before = new Set(protectedTokens(original));
  // An output token that is itself one of the original's is spoken for: it cannot also stand in
  // for a different original name (a.b and a.c → a.b would otherwise pass).
  const spent = new Set([...before].filter((t) => after.has(t)));
  const lost = [];
  for (const t of before) {
    if (after.has(t)) continue;
    const stand = CODE_NAME.test(t) && [...after].find((u) => !spent.has(u) && CODE_NAME.test(u)
      && shape(u) === shape(t) && digits(u) === digits(t) && near(t, u));
    if (stand) spent.add(stand); else lost.push(t);
  }
  return lost.length ? { text: original, kept: false, lost } : { text: polished, kept: true, lost: [] };
}
