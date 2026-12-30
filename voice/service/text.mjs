// Whisper's subtitle-credit hallucinations (the stock lines of its training subtitles: 字幕由…提供、
// 请不吝点赞订阅转发打赏、谢谢观看、Thank you for watching、Amara.org). They come as a clause anywhere
// in a decode, not only at its start (build 58: a live round gave "…打开Voice Polish,文字幕提供了解采用
// 简体中文字幕。"). A clause is a credit when, with the credit's own words taken out, next to nothing
// is left of it (请把字幕文件提供给翻译公司 and 点赞订阅转发的数据下周给我 keep their business words and
// stay); a closing line (谢谢观看, Thank you for watching) only when it ends the decode or is all of
// it, where silence makes Whisper say it (感谢各位聆听，下面请老谷补充 stays). Independent review.
const CLAUSE_END = /[。！？!?,，;；\n]/u;
const CREDIT_WORDS = /字幕|提供|志愿者|志願者|志愿|志願|社区|社區|amara|org|中文|简体|簡體|繁体|繁體|英文|制作|製作|翻译|翻譯|了解|采用|採用|本|的|由|点赞|點贊|订阅|訂閱|转发|轉發|打赏|打賞|支持|明镜|明鏡|与|與|点点|點點|栏目|欄目|请|請|不吝|谢谢|謝謝|感谢|感謝|观看|觀看|收看|收听|收聽|聆听|聆聽|大家|各位|您|你|优优|優優|独播|獨播|剧场|劇場|yoyo|television|series|exclusive|subtitles?|subt[ií]tulos|realizados|por|la|comunidad|de|by|thank|thanks|you|so|very|much|all|for|watching|listening/giu;
const CREDIT_MARK = /字幕|不吝|明镜|明鏡|独播剧场|獨播劇場|yoyo|amara|subt[ií]tulos|subtitles/iu;
// The 明镜 support line (明镜需要您的支持，欢迎订阅明镜与点点栏目) keeps two ordinary words; they only count as
// credit words next to that mark.
const MINGJING_WORDS = /需要|欢迎|歡迎/gu;
const LIKE_MARKS = [/点赞|點贊/u, /订阅|訂閱/u, /转发|轉發/u, /打赏|打賞/u];
const CLOSING = /^(?:(?:谢谢|謝謝|感谢|感謝)(?:大家|各位|您|你)?(?:的)?(?:观看|觀看|收看|聆听|聆聽|收听|收聽)|thank you (?:so much |very much |all )?for (?:watching|listening)|thanks for (?:watching|listening))$/iu;
// Production (build 59, 30 days of raw decodes): the credit can be glued to the end of real speech
// without a separator (…律师清单中文字幕志愿者<name>, …就这么差了呢感谢观看). Only at the very end of a
// decode, where the clause rule cannot see it; a Latin closing needs a word boundary before it.
// The name can come after a space, a colon or a line break (字幕志愿者 李宗盛, 2026-11-06: a whole 2 s
// dictation, the space kept it from both rules).
const TRAILING_CREDIT = /(?:中文|英文|简体|簡體|繁体|繁體)?字幕(?:志愿者|志願者|組|组)[\s:：·]*[㐀-鿿]{0,4}[\s。.!！]*$/u;
const TRAILING_CLOSING = /(?:(?:谢谢|謝謝|感谢|感謝)(?:大家|各位|您|你)?(?:的)?(?:观看|觀看|收看|聆听|聆聽|收听|收聽)|(?<![\p{L}\p{N}])(?:thank you (?:so much |very much |all )?for (?:watching|listening)|thanks for (?:watching|listening)))[\s。.!！]*$/iu;
const content = (c) => c.replace(/[^\p{L}\p{N}]+/gu, ' ').trim().toLowerCase();
const leftover = (core) => (/明镜|明鏡/u.test(core) ? core.replace(MINGJING_WORDS, ' ') : core).replace(CREDIT_WORDS, ' ').replace(/[^\p{L}\p{N}]+/gu, ' ').trim();
const isCredit = (c) => {
  const core = content(c);
  if (!core) return false;
  const marks = LIKE_MARKS.filter((m) => m.test(core)).length;
  // What is not a credit word must be next to nothing: at most one Han character or one Latin word.
  const rest = leftover(core);
  const bare = (rest.match(/[㐀-鿿]/gu) || []).length <= 1 && (rest.match(/[\p{Script=Latin}\p{N}]+/gu) || []).length <= 1;
  // Nothing but 点赞/订阅/转发/打赏 words (订阅，订阅，转发: a first decode of a mixed clip, build 58) is a credit too.
  if (!rest && marks >= 2) return true;
  if (!CREDIT_MARK.test(core) && !(marks >= 3 || (marks >= 1 && /不吝|明镜|明鏡/u.test(core)))) return false;
  return bare;
};
const isClosing = (c) => CLOSING.test(content(c));
export function stripStockPhrases(text) {
  let t = String(text || '');
  if (!/字幕|不吝|点赞|點贊|订阅|訂閱|转发|轉發|打赏|打賞|观看|觀看|收看|聆听|聆聽|收听|收聽|明镜|明鏡|独播|獨播|yoyo|watching|listening|subtitles|subt[ií]tulos|amara/iu.test(t)) return t;
  // A credit or closing glued to the end of the decode: cut it off the last clause first (a closing
  // that is the whole last clause is handled below, with the same outcome).
  const credit = t.match(TRAILING_CREDIT);
  if (credit) { if (!content(t.slice(0, credit.index))) return ''; t = t.slice(0, credit.index).replace(/[\s,，;；]+$/u, ''); }
  const closing = t.match(TRAILING_CLOSING);
  if (closing && content(t.slice(0, closing.index))) t = t.slice(0, closing.index).replace(/[\s,，;；]+$/u, '');
  // A whole decode of nothing but 点赞/订阅/转发/打赏 words (订阅，订阅，转发) is a credit, clause by clause or not.
  if (!leftover(content(t)) && LIKE_MARKS.filter((m) => m.test(t)).length >= 2) return '';
  // A clause ends at Chinese or Latin punctuation, a line end, or a period not inside a number or
  // an abbreviation (3.5 and e.g. stay whole; "watching.Send" is a boundary).
  const ends = (s, i) => CLAUSE_END.test(s[i]) || (s[i] === '.' && !(i + 1 < s.length && /[0-9\p{Ll}]/u.test(s[i + 1])));
  const clauses = [];
  for (let i = 0, from = 0; i <= t.length; i++) {
    if (i === t.length || ends(t, i)) { if (i > from || (i < t.length && i === from)) clauses.push(t.slice(from, i + 1)); from = i + 1; }
  }
  const spoken = clauses.filter((c) => content(c));
  const drop = clauses.map((c) => isCredit(c) || (isClosing(c) && (spoken.length === 1 || c === spoken[spoken.length - 1])));
  if (!drop.some(Boolean)) return t;
  let out = '';
  for (let i = 0; i < clauses.length; i++) {
    if (!drop[i]) { out += clauses[i]; continue; }
    // A clause dropped from the end leaves the separator before it hanging; one dropped from the
    // middle leaves its leading space so the sentences around it stay apart.
    if (drop.slice(i + 1).every(Boolean)) out = out.replace(/[\s,，;；]+$/u, '');
    else out += clauses[i].match(/^\s*/u)[0];
  }
  return out.replace(/(\s)\s+/gu, '$1').trim();
}

export function normalizeChinese(text) {
  const cjk = '[\\u3400-\\u9fff\\uff00-\\uffef\\u3000-\\u303f]';
  const map = { ',': '，', '?': '？', '!': '！', ':': '：', ';': '；', '.': '。' };
  let t = text.trim();
  t = t.replace(new RegExp(`(${cjk})\\s*([,?!:;.])(?!\\d)`, 'g'), (_, a, p) => a + map[p]);
  t = t.replace(new RegExp(`([,?!:;])\\s*(?=${cjk})`, 'g'), (p) => map[p.trim()]);
  return t;
}


export function joinText(a, b) {
  a = (a || '').trim(); b = (b || '').trim();
  if (!a) return b;
  if (!b) return a;
  const sep = LATIN_END.test(a) && LATIN_START.test(b) ? ' ' : '';
  return a + sep + b;
}
// A Latin word, or punctuation that ends a phrase (Hello: world, (see above) then, «sí» y), needs
// a space before a following Latin word or opening bracket/quote/¿¡. Straight quotes " ' have no
// direction (He said " + hello"), so they get no space either way. Same as VibeTermKit
// DictationText.join and stream-core joinText (cases in voice/shared/guard-cases.json).
const LATIN_END = /[\p{Script=Latin}\p{M}0-9.,!?:;%)\]}»”’]$/u;
const LATIN_START = /^[\p{Script=Latin}0-9¿¡(\[«“]/u;

// The tail is decoded with a few seconds of already-committed audio in front
// (context for the decoder); drop the part of `b` that repeats the end of `a`,
// matching on letters/digits only so punctuation differences do not matter.
export function stitchText(a, b) { return joinText(a, stitchRest(a, b)); }

// The part of `b` that is new relative to `a` (see stitchText). Text-only
// fallback used when no timestamps are available; strict mode returns null on
// any uncertainty so the caller can re-recognise the whole recording instead.
export function stitchRest(a, b, { strict = false } = {}) {
  a = (a || '').trim(); b = (b || '').trim();
  if (!a) return b;
  if (!b) return strict ? null : b;
  const A = strip(a), B = strip(b);
  const head = B.out.slice(0, 60);
  // Only trim through an actually matched suffix. Never extrapolate an
  // unmatched character count into new speech. Ambiguous/no match keeps text.
  for (let len = Math.min(40, A.out.length); len >= 4; len--) {
    const suffix = A.out.slice(-len);
    const at = head.indexOf(suffix);
    if (at < 0 || at > 30) continue;
    if (head.indexOf(suffix, at + 1) >= 0) return strict ? null : b;
    if (!wordAnchor(a, A, b, B, at, len)) continue;
    if (at > 0 && !latinRedecode(b.slice(0, B.idx[at]), a.slice(0, A.idx[A.out.length - len]))) return strict ? null : b;
    return cutAfter(a, b, B, at + len);
  }
  return strict ? null : b;
}

const strip = (str) => { const idx = []; let out = ''; for (let i = 0; i < str.length; i++) { if (/[\p{L}\p{N}]/u.test(str[i])) { out += str[i].toLowerCase(); idx.push(i); } } return { out, idx }; };

// Latin speech (English, Spanish) is matched by whole words: "send the file" is no anchor inside
// "resend the files", and a cut never splits a word. Chinese has no word gaps and is unaffected.
const WORD_CHAR = /[\p{Script=Latin}\p{M}'’]/u;
const midWord = (s, i) => i > 0 && i < s.length && WORD_CHAR.test(s[i - 1]) && WORD_CHAR.test(s[i]);
// The anchor (the last `len` letters/digits of `a`, at `at` in `b`) covers whole words of `b`; it may
// start inside a word of `a` only at the very start of `b`, where the decoder's window cut that word.
// Inside it the words must split the same way: "now here" is not "nowhere".
const wordAnchor = (a, A, b, B, at, len) => {
  const from = A.out.length - len;
  if ((at > 0 && midWord(a, A.idx[from])) || midWord(b, B.idx[at]) || midWord(b, B.idx[at + len - 1] + 1)) return false;
  for (let i = 1; i < len; i++) if (wordGap(a, A, from + i) !== wordGap(b, B, at + i)) return false;
  return true;
};
// Is there a word gap between Latin letters i-1 and i of `S` (strip(s))? null between other characters.
const wordGap = (s, S, i) => {
  const x = S.idx[i - 1], y = S.idx[i];
  if (!/\p{Script=Latin}/u.test(s[x]) || !/\p{Script=Latin}/u.test(s[y])) return null;
  return /[^\p{M}'’]/u.test(s.slice(x + 1, y));
};
const firstWord = (s) => (s.match(/^[\p{Script=Latin}\p{M}'’]+/u) || [''])[0].toLowerCase();
const latinWords = (s) => (String(s).toLowerCase().replace(/’/g, "'").match(/[\p{Script=Latin}\p{M}']+/gu) || []).filter((w) => /\p{Script=Latin}/u.test(w));
// Words that turn the meaning around (negation, a correction). The Chinese ones are in RISKY.
const TURN_WORDS = new Set(['not', 'no', 'never', 'nothing', 'none', 'nobody', 'nor', 'cannot', 'instead', 'actually', 'rather',
  'nunca', 'jamás', 'jamas', 'tampoco', 'ni', 'nada', 'nadie', 'ningún', 'ninguno', 'ninguna', 'perdón']);
const TURN_PHRASES = ['i mean', 'mejor dicho', 'en vez de', 'en lugar de', 'o sea', 'quiero decir'];
function turns(s) {
  const words = latinWords(s), line = ` ${words.join(' ')} `, out = new Map();
  const add = (t) => out.set(t, (out.get(t) || 0) + 1);
  for (const w of words) if (TURN_WORDS.has(w) || /n't$/.test(w)) add(w);
  for (const p of TURN_PHRASES) if (line.includes(` ${p} `)) add(p);
  return out;
}
// Does `x` have a negation or correction that `y` lacks (we should NOT send / we should send)?
const newTurn = (x, y) => { const ty = turns(y); return [...turns(x)].some(([t, n]) => (ty.get(t) || 0) < n); };
// Latin text in front of an anchor (`lead`) is a re-decode of the committed text before the
// anchor only if every word of it is there (the first may be the tail of a cut-off word) and
// it adds no negation or correction; anything else is new speech and is kept.
function latinRedecode(lead, committed) {
  if (/\p{Script=Han}/u.test(lead)) return true;
  const words = latinWords(lead);
  if (!words.length) return true;
  const prior = latinWords(committed).slice(-(words.length + 2));
  if (newTurn(lead, prior.join(' '))) return false;
  return words.every((w, i) => prior.includes(w) || (i === 0 && prior.some((p) => p.endsWith(w))));
}
function cutAfter(a, b, B, end) {
  let rest = end > 0 ? b.slice(B.idx[end - 1] + 1) : b;
  if (/[，。、；：！？,.;:!?]$/.test(a)) rest = rest.replace(/^[\s，。、；：！？,.;:!?]+/, '');
  return rest;
}

// Remove the start of `b` that re-decodes the end of `a`, looking only at the
// first `window` letters/digits of `b` (the text that can fall in the
// overlap). Returns null when there is no unique exact anchor there.
// Characters whose change alters meaning (amounts, negation).
const RISKY = /[0-9零一二两三四五六七八九十百千万亿点不没别]/;

export function trimOverlap(a, b, window, { aligned = false } = {}) {
  a = (a || '').trim(); b = (b || '').trim();
  if (!a || !b || window < 3) return null;
  const A = strip(a), B = strip(b);
  const head = B.out.slice(0, window);
  if (aligned) { const r = alignedTrim(a, b, A, B, window); if (r != null) return r; }
  for (let len = Math.min(window, A.out.length, 30); len >= 3; len--) {
    const suffix = A.out.slice(-len);
    const at = head.indexOf(suffix);
    if (at < 0) continue;
    if (head.indexOf(suffix, at + 1) >= 0) return null;
    if (!wordAnchor(a, A, b, B, at, len)) continue;
    // Text in front of the anchor must itself look like a re-decode of the
    // committed text just before it; otherwise the "anchor" is probably the
    // speaker repeating himself in new speech (and the overlap was skipped).
    // (A slice that starts mid-word makes the decoder hear a few wrong characters before the
    // sentence end it then gets right, 还没有收到确认 → 你还要确认; that lead looks like new speech
    // here. Build 58 starts the slice at a pause inside the overlap instead: mixed.mjs pauseIn.)
    if (at > 1) {
      const before = A.out.slice(Math.max(0, A.out.length - len - at - 2), A.out.length - len);
      let hit = 0;
      for (const ch of B.out.slice(0, at)) if (before.includes(ch)) hit++;
      if (hit < at * 0.5) return null;
      // A number or negation that the committed text does not have is new meaning: keep it.
      if ([...B.out.slice(0, at)].some((ch) => RISKY.test(ch) && !before.includes(ch))) return null;
    }
    // Latin is judged by words (we should NOT send the file / we should send the file).
    if (at > 0 && !latinRedecode(b.slice(0, B.idx[at]), a.slice(0, A.idx[A.out.length - len]))) return null;
    return cutAfter(a, b, B, at + len);
  }
  return fuzzyTrim(a, b, A, B, window);
}

// Build 58: the slice now starts at a pause, so the new text's first letters sit at some point of
// the committed text and the overlap re-decode runs from there to the committed text's end. When the
// first `k` letters (5–12) are found in the committed text, the span from there to its end is the
// overlap; the new text's head of that length (give or take three letters) is cut when it is at
// least 60 % the same (自己负责安全 → 几负的安全 in the middle of the span, which no exact anchor and
// no tail-aligned fuzzy match caught). Numbers, negations and Latin words are judged as fuzzyTrim does.
function alignedTrim(a, b, A, B, window) {
  const lev = (x, y) => {
    const d = Array.from({ length: y.length + 1 }, (_, j) => j);
    for (let i = 1; i <= x.length; i++) { let p = d[0]; d[0] = i; for (let j = 1; j <= y.length; j++) { const t = d[j]; d[j] = Math.min(d[j] + 1, d[j - 1] + 1, p + (x[i - 1] === y[j - 1] ? 0 : 1)); p = t; } }
    return d[y.length];
  };
  for (let k = Math.min(12, B.out.length - 1, window); k >= 5; k--) {
    const prefix = B.out.slice(0, k);
    const p = A.out.lastIndexOf(prefix);
    if (p < 0) continue;
    const span = A.out.slice(p), n = span.length;
    if (n > window + 4 || n < k) return null;
    let best = null;
    for (const extra of [0, -1, 1, -2, 2, -3, 3]) {
      const m = n + extra;
      if (m < k || m > B.out.length) continue;
      const head = B.out.slice(0, m);
      if ([...head].some((ch) => RISKY.test(ch) && !span.includes(ch)) || [...span].some((ch) => RISKY.test(ch) && !head.includes(ch))) continue;
      if (midWord(b, B.idx[m - 1] + 1)) continue;
      const cut = b.slice(0, B.idx[m - 1] + 1), was = a.slice(A.idx[p]);
      if (newTurn(cut, was) || newTurn(was, cut)) continue;
      if (!/\p{Script=Han}/u.test(cut + was)) {
        const cw = latinWords(cut), ww = latinWords(was);
        if (cw.length && (cw.at(-1) !== ww.at(-1) || cw.some((w) => !ww.includes(w)))) continue;
      }
      const sim = 1 - lev(span, head) / Math.max(n, m);
      if (sim >= 0.6 && (!best || sim > best.sim)) best = { m, sim };
    }
    return best ? cutAfter(a, b, B, best.m) : null;
  }
  return null;
}

// The overlap was re-decoded slightly differently (建一个节点 → 建个节点), so no
// exact anchor exists. Align B's head with A's tail approximately, only inside
// the time-bounded window, and cut where the two agree well enough.
function fuzzyTrim(a, b, A, B, window) {
  const lev = (x, y) => {
    const d = Array.from({ length: y.length + 1 }, (_, j) => j);
    for (let i = 1; i <= x.length; i++) { let p = d[0]; d[0] = i; for (let j = 1; j <= y.length; j++) { const t = d[j]; d[j] = Math.min(d[j] + 1, d[j - 1] + 1, p + (x[i - 1] === y[j - 1] ? 0 : 1)); p = t; } }
    return d[y.length];
  };
  let best = null;
  // Short overlaps are too easy to confuse with the speaker repeating a word:
  // a few duplicated characters are better than dropped speech (polish removes them).
  for (let k = Math.min(window, B.out.length - 1); k >= 6; k--) {
    const head = B.out.slice(0, k);
    // The re-decoded overlap may be a little shorter or longer than A's tail.
    for (const extra of [0, -1, 1, -2, 2]) {
      const n = k + extra;
      if (n < 6 || n > A.out.length) continue;
      const tail = A.out.slice(-n);
      // A differing number or negation is a correction by the speaker, not a re-decode.
      if ([...head].some((ch) => RISKY.test(ch) && !tail.includes(ch)) || [...tail].some((ch) => RISKY.test(ch) && !head.includes(ch))) continue;
      // Latin: never cut inside a word; a tail starting inside a word of `a` must be that word's
      // cut-off end as `b` starts with it ("(sh)ould send"), not a look-alike ("(plea)se send" / resend).
      if (midWord(b, B.idx[k - 1] + 1)) continue;
      const from = A.idx[A.out.length - n];
      if (midWord(a, from) && firstWord(a.slice(from)) !== firstWord(b)) continue;
      const cut = b.slice(0, B.idx[k - 1] + 1), was = a.slice(A.idx[A.out.length - n]);
      if (newTurn(cut, was) || newTurn(was, cut)) continue;
      // Latin: only a re-decode in the same words is cut; a changed word (abcd → abcdef, now here →
      // nowhere, file → files) may be a correction, so the speech is kept.
      if (!/\p{Script=Han}/u.test(cut + was)) {
        const cw = latinWords(cut), ww = latinWords(was);
        if (cw.length && (cw.at(-1) !== ww.at(-1) || cw.some((w) => !ww.includes(w)))) continue;
      }
      const sim = 1 - lev(tail, head) / Math.max(n, k);
      if (sim >= 0.75 && (!best || sim > best.sim + 0.05 || (Math.abs(sim - best.sim) <= 0.05 && k > best.k))) best = { k, sim };
    }
  }
  return best ? cutAfter(a, b, B, best.k) : null;
}

// Timestamp-based stitching of a re-decoded tail onto committed text.
// `segs` are [{start, end, text}] in absolute ms; `committedMs` is where the
// committed text ends in the recording. Segments that end before the boundary
// are the overlap and are dropped whole; only the first segment straddling the
// boundary is trimmed, with its anchor searched only in the text that can
// belong to the overlap. Without a safe anchor that segment is kept whole: a
// few duplicated characters are better than dropped speech.
// Returns null when the segments carry no usable timestamps.
// `time` (eval/seam-replay.mjs; production keeps 'off'): what to do with Whisper's per-token times
// (`sg.words`, proxy.mjs timedSegments) on the straddling segment when the text rule finds no anchor:
//   'fallback' cut the letters the times put before the boundary; 'only' cut them always, no text
//   rule; 'align' cut the head within ±timeSpan letters of that count that sounds like the committed
//   tail (pinyin, ≥ timeSim) and changes no number, negation or Latin last word; 'lcs' no times: the
//   head inside the window that sounds like the committed tail (≥ 0.6). On 28 real recordings ≥ 30 s,
//   replayed twice (tests/evidence/voice-long-seams-2026-11-08.txt), 'align' cut seam insertions by
//   about half but lost 6–9 % more reference units in both runs (more than the runs differ), so it
//   did not pass the gate and stays off.
export function stitchSegments(committed, segs, committedMs, { cps = null, maxChars = 30, slackMs = 200, latinWindow = true, aligned = true, time = 'off', timeSpan = 3, timeSim = 0.5 } = {}) {
  segs = (segs || []).filter((sg) => sg && String(sg.text || '').trim());
  if (!segs.length) return { segments: [], trimmed: false, reason: null };
  if (segs.some((sg) => !Number.isFinite(sg.start) || !Number.isFinite(sg.end))) return null;
  const kept = segs.filter((sg) => sg.end >= committedMs - slackMs).map((sg) => ({ ...sg }));
  let reason = null, trimmed = false;
  const first = kept[0];
  if (first && committed && String(committed).trim() && first.start < committedMs) {
    const overlapMs = Math.min(committedMs, first.end) - first.start;
    const chars = strip(first.text).out.length;
    // Letters that can fall in the overlap: 8 a second for Chinese; Latin words are many more letters
    // a second (Voice Polish: 11 letters in about a second), so when the committed text ends in
    // Latin the window is wider, and the share of the segment's letters gets a little more room
    // (build 58: the anchor fell just outside the window on replayed live rounds; on 15 replayed
    // long recordings, mostly English and Spanish, this took the live text's error rate 0.226 → 0.196
    // and seam repeats 1044 → 945 with the words lost unchanged. A sentence that begins by repeating
    // the committed one's last words can now be trimmed; `latinWindow: false` keeps the old window).
    const latinTail = latinWindow && /\p{Script=Latin}/u.test(String(committed).slice(-12));
    const perSecond = cps ?? (latinTail ? 14 : 8);
    const share = first.end > first.start ? Math.ceil(chars * overlapMs / (first.end - first.start) * (latinTail ? 1.6 : 1)) + (latinWindow ? 6 : 3) : maxChars;
    const window = Math.min(maxChars, Math.ceil(overlapMs / 1000 * perSecond), share);
    // Under ~3 characters of possible overlap there is nothing safe to trim.
    const k = time !== 'off' ? timedCut(first, committedMs) : null;
    if (k != null && time === 'only') {
      if (k > 0) { first.text = cutLetters(committed, first.text, k); trimmed = true; }
    } else if (window >= 3) {
      let rest = trimOverlap(committed, first.text, window, { aligned });
      if (rest == null && time === 'lcs') { const m = soundAlign(committed, first.text, 4, window, null, 0.6); if (m) { rest = cutLetters(committed, first.text, m); reason = 'aligned'; } }
      else if (rest == null && k != null && k > 0 && time === 'fallback') { rest = cutLetters(committed, first.text, k); reason = 'timed'; }
      else if (rest == null && k != null && k > 0 && time === 'align') {
        const m = soundAlign(committed, first.text, Math.max(2, k - timeSpan), k + timeSpan, k, timeSim);
        const cut = m ? cutLetters(committed, first.text, m) : null;
        if (cut != null && sameMeaning(committed, first.text.slice(0, first.text.length - cut.length))) { rest = cut; reason = 'timed'; }
      }
      if (rest == null) reason = 'no-anchor';
      else { first.text = rest; trimmed = true; }
    }
  }
  return { segments: kept.filter((sg) => sg.text.trim()), trimmed, reason };
}

// How many letters/digits at the start of `sg` were spoken before `committedMs`, from Whisper's
// per-token times (`sg.words`: [{start, end, n}], n = the raw token's letters). A token counts when
// its middle is before the boundary; the raw tokens are not the cleaned text, so the count is scaled
// to the cleaned text's letters. null without token times.
function timedCut(sg, committedMs) {
  const W = Array.isArray(sg.words) ? sg.words : null;
  if (!W || !W.length) return null;
  const total = W.reduce((n, w) => n + w.n, 0), before = W.filter((w) => (w.start + w.end) / 2 <= committedMs).reduce((n, w) => n + w.n, 0);
  if (!total) return null;
  return Math.round(before / total * strip(sg.text).out.length);
}
// The length k (lo..hi) of `b`'s head that best matches a tail of `a` (its length within ±2), where
// Han characters with the same toneless pinyin count as the same (自己负责 / 几负); ties go to the k
// nearest `near` (or the longer). null below `min` similarity.
const pinyinOf = (ch) => (/\p{Script=Han}/u.test(ch) ? pinyin(ch, { toneType: 'none', v: true }) : ch);
function soundAlign(a, b, lo, hi, near = null, min = 0.6) {
  const A = strip(a).out, B = strip(b).out;
  const PA = [...A.slice(-(hi + 2))].map(pinyinOf), PB = [...B.slice(0, hi)].map(pinyinOf);
  const lev = (x, y) => {
    const d = Array.from({ length: y.length + 1 }, (_, j) => j);
    for (let i = 1; i <= x.length; i++) { let p = d[0]; d[0] = i; for (let j = 1; j <= y.length; j++) { const t = d[j]; d[j] = Math.min(d[j] + 1, d[j - 1] + 1, p + (x[i - 1] === y[j - 1] ? 0 : 1)); p = t; } }
    return d[y.length];
  };
  let best = null;
  for (let k = lo; k <= Math.min(hi, PB.length); k++) {
    for (let n = Math.max(1, k - 2); n <= Math.min(PA.length, k + 2); n++) {
      const sim = 1 - lev(PA.slice(-n), PB.slice(0, k)) / Math.max(n, k);
      const dist = near == null ? -k : Math.abs(k - near);
      if (!best || sim > best.sim + 1e-9 || (Math.abs(sim - best.sim) <= 1e-9 && dist < best.dist)) best = { k, sim, dist };
    }
  }
  return best && best.sim >= min ? best.k : null;
}
// The cut head `cut` against the committed text's end: no number, negation or correction that is in
// one and not the other, and in Latin the last cut word is the committed text's last word or a
// near spelling of it (the times are estimates; a changed word may be the speaker's correction).
function sameMeaning(committed, cut) {
  const was = String(committed).slice(-Math.max(8, cut.length + 6));
  const C = strip(cut).out, W = strip(was).out;
  if ([...C].some((ch) => RISKY.test(ch) && !W.includes(ch))) return false;
  if (newTurn(cut, was)) return false;
  const cw = latinWords(cut), ww = latinWords(committed);
  if (cw.length && !(ww.length && (cw.at(-1) === ww.at(-1) || (Math.min(cw.at(-1).length, ww.at(-1).length) >= 4 && latinNear(cw.at(-1), ww.at(-1)))))) return false;
  return true;
}
const latinNear = (x, y) => {
  const d = Array.from({ length: y.length + 1 }, (_, j) => j);
  for (let i = 1; i <= x.length; i++) { let p = d[0]; d[0] = i; for (let j = 1; j <= y.length; j++) { const t = d[j]; d[j] = Math.min(d[j] + 1, d[j - 1] + 1, p + (x[i - 1] === y[j - 1] ? 0 : 1)); p = t; } }
  return d[y.length] <= Math.floor(Math.max(x.length, y.length) / 3);
};
// `b` without its first `k` letters/digits; in Latin text the cut moves to the nearer word edge.
function cutLetters(a, b, k) {
  const B = strip(b);
  if (k >= B.out.length) return '';
  let end = k;
  if (midWord(b, B.idx[end - 1] + 1)) {
    let lo = end, hi = end;
    while (lo > 0 && midWord(b, B.idx[lo - 1] + 1)) lo--;
    while (hi < B.out.length && midWord(b, B.idx[hi - 1] + 1)) hi++;
    end = end - lo <= hi - end ? lo : hi;
  }
  return end > 0 ? cutAfter(a, b, B, end) : b;
}

// Did the rewrite drop content? Exactly the production rule: a gross length
// ratio below 0.5, or (for 150+ character sources) a substantial sentence whose
// character pairs mostly vanished. An explicit spoken numeric self-correction
// ("二十个我是说十八个" -> "18个") is accepted. Number/negation `risks` are
// diagnostic only (logged as counts), never a reason to discard the polish.
const SPOKEN_NOISE = /嗯|呃|啊|哦|那个|然后|所谓的?|反正|就是说|就是|另外一个事情|还有一个事情?|还有就是|再回到|回到刚才|刚才说的|我再说一遍|前面说过了?|我刚才前面说过了?|我跟你说一下|的话/g;
// Sentences end at 。！？!? and line ends, at ， when 20+ characters of the line follow, and at a
// "." before a space or the end (not 3.5, not e.g./etc./Sr./Dra.); a Spanish ¿ or ¡ opens one.
// Same as VibeTermKit DictationText.sentences.
const SENTENCE = /[。！？!?\n]|，(?=.{20,})|(?<!(?:^|[^\p{L}])(?:e\.g|i\.e|etc|vs|mr|mrs|ms|dr|dra|sr|sra|srta|ud|uds|p\.ej|aprox|approx))\.(?=\s|$)|(?=[¿¡])/iu;
const LATIN_FILLER = new Set(['um', 'uh', 'uhm', 'erm', 'hmm', 'eh', 'ehm', 'mm', 'mmm']);
const wordPairs = (str) => {
  const w = latinWords(str).filter((x) => !LATIN_FILLER.has(x)), r = [];
  for (let i = 0; i + 1 < w.length; i++) r.push(w[i] + ' ' + w[i + 1]);
  return r;
};
// `exempt` (build 67): text the mixed-language recovery put into holes of the first decode
// (proxy.mjs fillHoles). It is the least certain part of a transcript (a Chinese stretch can come
// back as an English translation, which the polish then rightly drops), so a sentence is judged
// without it: one made only of it is never lost, and the Latin word-pair rule is not applied to a
// sentence that had some of it (what is left is judged by its character pairs).
export function condenseCheck(src, out, { exempt = [] } = {}) {
  src = String(src ?? ''); out = String(out ?? '');
  const core = (str) => (str || '').replace(/[^\p{L}\p{N}]/gu, '');
  const pairsOf = (c) => { const r = []; for (let i = 0; i + 1 < c.length; i++) r.push(c.slice(i, i + 2)); return r; };
  const pairs = (str) => pairsOf(core(str));
  const ratio = core(out).length / Math.max(1, core(src).length);
  const have = new Set(pairs(out)), haveWords = new Set(wordPairs(out));
  const fills = (Array.isArray(exempt) ? exempt : []).map((e) => core(String(e ?? '').replace(SPOKEN_NOISE, '')).toLowerCase()).filter((e) => e.length >= 2);
  let lost = [];
  for (const sent of String(src).split(SENTENCE)) {
    // Fillers and navigation talk ("然后呃另外一个事情就是…") are dropped on purpose
    // by the long-form pass; judge a sentence only by what is left.
    // Unique pairs: a stammered repeat (在里面所谓这个在里面) counts once.
    const quiet = sent.replace(SPOKEN_NOISE, '');
    let c = core(quiet), filled = false;
    for (const e of fills) {
      const low = c.toLowerCase();
      if (!c || low.length !== c.length) break; // a case fold that changes lengths: positions would not line up
      if (e.includes(low)) { c = ''; filled = true; break; }
      for (let at = low.indexOf(e), cut = 0; at >= 0; at = low.indexOf(e, at + e.length)) { c = c.slice(0, at - cut) + c.slice(at - cut + e.length); cut += e.length; filled = true; }
    }
    const p = [...new Set(pairsOf(c))];
    if (p.length < 14) continue;
    let gone = p.filter((x) => have.has(x)).length / p.length < 0.3;
    if (!gone && !filled && !/\p{Script=Han}/u.test(sent)) {
      // English/Spanish: letter pairs (th, er, de) are everywhere, so a deleted sentence may still
      // look kept; it is also judged by its word pairs (do not, not delete, the backup) when it has
      // four or more. A shorter one ("Encrypt backup volumes.") keeps the letter-pair rule only.
      const w = [...new Set(wordPairs(quiet))];
      if (w.length >= 4) gone = w.filter((x) => haveWords.has(x)).length / w.length < 0.3;
    }
    if (gone) lost.push(sent.trim().slice(0, 40));
  }
  if (core(src).length < 150) lost = [];
  const safeCorrection = quantityCorrection(src, out);
  if (safeCorrection) lost = [];
  const risks = safeCorrection ? [] : semanticRisks(src, out);
  return { ratio, lost, risks, shrunk: !!out && !safeCorrection && (ratio < 0.5 || lost.length > 0) };
}


const APP_KINDS = [
  [/mail|outlook|spark|airmail|superhuman|mimestream/i, '邮件'],
  [/wechat|xinwechat|whatsapp|telegram|slack|messages|mobilesms|lark|feishu|dingtalk|discord|signal|line/i, '聊天消息'],
  [/terminal|iterm|warp|ghostty|kitty|alacritty|vscode|visualstudio|cursor|zed|xcode|jetbrains|sublime|nova|vibeterm/i, '终端/代码编辑器'],
  [/claude|chatgpt|openai|codex|perplexity|gemini|deepseek|kimi|doubao|happy/i, 'AI 对话框'],
  [/notes|obsidian|notion|bear|craft|pages|word|docs|evernote|onenote|typora|ulysses/i, '笔记/文档'],
];
export function appKind(app, title = '') {
  const s = `${app || ''} ${title || ''}`;
  if (/mail\.google|gmail|outlook\.(live|office)/i.test(title || '')) return '邮件';
  for (const [re, kind] of APP_KINDS) if (re.test(s)) return kind;
  return '';
}


// Assistant openers. Build 56 (round 2 review): fullwidth punctuation after Sure, Chinese
// acknowledgements (收到，/没问题，/整理如下), and one-word sign-offs (Done:, Note:, Listo.) too;
// `I can` only as words (a dictated "I cancelled the order" is not an answer).
const ANSWER_START = /^(好的[，,。！!]|好的$|当然|以下是|以下为|下面是|这是整理|整理后|整理如下|润色后|润色如下|收到[，,。！!]|没问题[，,。！!]|我理解|Sure[,!. ，！。]|Here is|Here's|Certainly|I can\b|I'm sorry|抱歉，|对不起，我|(?:Okay|Ok|Of course|Got it|As requested|Noted|Done|Note|Listo|Hecho)\s*[,，.。!！:：])/i;
// Spanish assistant openers ("Claro, envía el archivo" for "envía el archivo"). Rejected only when
// the speaker did not open with the same words (a dictated "Vale, mándalo" stays).
const ANSWER_START_ES = /^[¡¿]?(Claro[,!. ]|Por supuesto|Desde luego|Aqu[íi] tienes|Aqu[íi] tiene|Aqu[íi] est[áa]|Aqu[íi] va|A continuaci[óo]n|Entendido|Vale[,!.]|De acuerdo[,!.]|Con (?:mucho )?gusto|Lo siento|Disculpa[,!.])/i;
const PROMPT_LEAK = /(整理原则|保真第一|<transcript>|<polished>|<glossary>|<candidates>|<uncertain>|<context>|<background>|<outline>|二次修改模式|再次整理模式|不是对话助理|长段模式)/;
// Output wrappers the reply format never asks for here (long mode's <text> is taken off before).
const FORMAT_LEAK = /<\/?text>|```/;
// Markup tags by name, and the tag names a text contains (what the speaker said may hold tags).
const TAG = /<\/?([A-Za-z][\w:-]*)(?:\s[^<>]*)?>/g;
const tagNames = (s) => new Set([...String(s || '').matchAll(TAG)].map((m) => m[1].toLowerCase()));
const REASONING = 'think|thinking|thinking_mode|reasoning|reflection|scratchpad';
// Markup the model let through around the text (production: "了</thinking_mode>\n\n<text>", build 63,
// and a whole polish inside <dLiteral>…</dLiteral>, Kite Voice 11-02). Takes off paired reasoning,
// a reasoning close tag without its opener together with everything before it, and one wrapper
// around the whole text, unless the speaker said that tag. Anything left is refused by
// validatePolish ('format').
export function stripModelMarkup(out, src = '') {
  const said = tagNames(src);
  let s = String(out || '').trim().replace(new RegExp(`<(${REASONING})\\b[^<>]*>[\\s\\S]*?</\\1>`, 'gi'), '');
  const close = s.match(new RegExp(`</(${REASONING})>`, 'i'));
  if (close && !said.has(close[1].toLowerCase())) s = s.slice(close.index + close[0].length);
  s = s.trim();
  const wrap = s.match(/^<([A-Za-z][\w:-]*)(?:\s[^<>]*)?>([\s\S]*)<\/\1>$/);
  if (wrap && !said.has(wrap[1].toLowerCase())) s = wrap[2].trim();
  // 2026-11-30: a sign-off after the text (…的人。Done / a last line "Done.") the speaker did not
  // say is cut, not a reason to refuse the polish (production: an 841-character dictation refused
  // twice for a trailing "done").
  const signoff = /(?:\n+|(?<=[。！？.!?])[ \t]*)(?:done|listo|hecho)[ \t]*[.!。]?$/i;
  const tail = s.match(signoff);
  if (tail && !signoff.test(String(src).trim()) && s.slice(0, tail.index).trim()) s = s.slice(0, tail.index).trim();
  return s;
}
// Words a model's remark is made of. A run of them standing alone (no letter, digit or Han right
// next to it) that the speaker did not say is commentary: "Done，", "（unchanged）", "Listo.".
const META_WORDS = new Set(['done', 'sure', 'okay', 'note', 'noted', 'polished', 'cleaned', 'corrected', 'unchanged', 'changes', 'edits', 'edited', 'needed', 'thanks', 'hope', 'helps', 'listo', 'hecho', 'cambios', 'revisado', 'corregido', 'texto', 'summary', 'translation', 'fixed', 'typo', 'version', 'below', 'requested', 'course', 'got', 'verified', 'certainly', 'transcript', 'original']);
// Chinese notes about the edit (以上是整理后的文本, 已去除口头语, 原文已经很清楚，无需修改).
const ZH_META = /(以上(?:是|为)|已(?:去除|删除|去掉|修正|整理|润色|优化)|无需修改|未作?修改|没有修改|不需要修改|整理如下|润色如下|整理后的|润色后的|原文已|此处原文)/;
// Fillers a speaker opens with; compared openers start after them (嗯好的… may become 好的…).
const LEAD_FILLER = /^(?:\s|[，,。.、]|嗯|呃|啊|哦|那个|然后|um|uh|uhm|eh|ehm|erm|o sea|pues|so|well)+/i;
function editDistance(a, b) {
  if (Math.abs(a.length - b.length) > 4) return Infinity;
  const dp = Array.from({ length: b.length + 1 }, (_, j) => j);
  for (let i = 1; i <= a.length; i++) {
    let prev = dp[0]; dp[0] = i;
    for (let j = 1; j <= b.length; j++) { const t = dp[j]; dp[j] = Math.min(dp[j] + 1, dp[j - 1] + 1, prev + (a[i - 1] === b[j - 1] ? 0 : 1)); prev = t; }
  }
  return dp[b.length];
}
export function validatePolish(src, out, known = []) {
  const core = (str) => (str || '').replace(/[^\p{L}\p{N}]/gu, '').length;
  if (!out || !out.trim()) return 'empty';
  // Curly apostrophes as straight ones (Here’s, let’s), on both sides.
  out = out.replace(/[’‘]/g, "'"); src = String(src || '').replace(/[’‘]/g, "'");
  if (FORMAT_LEAK.test(out) && !FORMAT_LEAK.test(src)) return 'format';
  // A tag the speaker did not say is the model's markup, not text (build 64).
  const said = tagNames(src);
  if ([...out.matchAll(TAG)].some((m) => !said.has(m[1].toLowerCase()))) return 'format';
  // English words the speaker never said and the dictionary does not know:
  // the model is talking to itself ("Two items, no list.").
  // `known` carries everything the model was shown (dictionary, background, candidates,
  // context): a name it corrected from there is not invented. A near spelling of a word
  // the speaker did say is a recognition fix (AsiaPack → AsiaPac, Cloud → Claude).
  // Build 54: words are whole Latin-script words compared without accents (manana → mañana,
  // telefono → teléfono are the speaker's words, not "ana" or "tel fono"), and each novel word
  // counts once. Production logs showed the old ASCII-only check refusing every long
  // code-switching dictation, its clean retry and every 再润色 the same way. Build 56: fullwidth
  // letters fold too (ＯＫ).
  const words = (s) => String(s).match(/\p{Script=Latin}[\p{Script=Latin}\p{M}']*/gu) || [];
  const fold = (w) => w.normalize('NFKC').normalize('NFD').replace(/\p{M}/gu, '').toLowerCase();
  const srcWords = new Set(words(src).map(fold).filter((w) => w.length >= 2));
  const knownWords = new Set(known.flatMap((k) => words(k).map(fold)));
  const nearSource = (w) => w.length >= 4 && [...srcWords].some((x) => x.length >= 3 && editDistance(w, x) <= Math.floor(Math.max(w.length, x.length) / 3));
  const isNovel = (w) => w.length >= 3 && !srcWords.has(w) && !knownWords.has(w) && !nearSource(w);
  const novelIn = (s) => [...new Set(words(s).map(fold).filter(isNovel))];
  const novel = novelIn(out);
  // The model talking to itself writes English phrases ("Two items, no list.", "Here is the
  // cleaned text:"); a foreign word or term it restores (埃及 → Edge, 破瑞快斯特 → pull request,
  // 波尔法沃尔 → por favor) sits inside the Chinese it belongs to. A run of 2+ novel words is
  // commentary unless it touches Chinese on either side (past digits; or through a list joined by
  // 、，/ to a run that does: Redis、Postgres), is at most 3 words — up to 6 when it is a
  // Title Case name (Google Cloud Platform Console) — and is not a sentence of its own: 2+ words
  // after a line start or a sentence end and before one ("No changes needed。", "hope this helps"),
  // or a capitalised run ending in .!? that does not follow Chinese (通知Pedro Castillo. stays).
  const HAN = /[㐀-鿿]/;
  // Which rules judge the Latin words: a Chinese dictation's (English nobody said is the model
  // talking) or an English / Spanish one's (below). 2026-11-20: a single Han character used to
  // decide it, and a 508-word English dictation with two stray Chinese characters in it (a
  // recognition slip) was refused as "novel english" every time, its retry and each 再润色 too,
  // because cleaning up spoken English needs words the speaker did not say (I've, results). Now
  // a dictation is Chinese when Chinese is a real part of it: 15% or more of its words, a Han
  // character counting as one.
  const hanCount = (src.match(/[㐀-鿿]/g) || []).length;
  const hanDoc = hanCount > 0 && hanCount >= 0.15 * (hanCount + words(src).length);
  const lastChar = (s) => s.replace(/[\s\p{P}\p{N}]+$/u, '').slice(-1);
  const firstChar = (s) => s.replace(/^[\s\p{P}\p{N}]+/u, '').slice(0, 1);
  const lone = (c) => !c || !/[\p{L}\p{N}]/u.test(c);
  const restored = new Set(), loose = new Set();
  let phrase = false, meta = false;
  for (const line of out.split('\n')) {
    const runs = [...line.matchAll(/\p{Script=Latin}[\p{Script=Latin}\p{M}']*(?:[\s,.;:!?'-]+\p{Script=Latin}[\p{Script=Latin}\p{M}']*)*/gu)]
      .map((m) => ({ run: m[0], i: m.index, end: m.index + m[0].length }));
    for (const r of runs) r.embedded = HAN.test(lastChar(line.slice(0, r.i))) || HAN.test(firstChar(line.slice(r.end)));
    for (let changed = true; changed;) {
      changed = false;
      runs.forEach((r, k) => {
        if (r.embedded) return;
        const linked = [[runs[k - 1], runs[k - 1] && line.slice(runs[k - 1].end, r.i)], [runs[k + 1], runs[k + 1] && line.slice(r.end, runs[k + 1].i)]];
        if (linked.some(([x, gap]) => x?.embedded && /^[\s、，,/&+]+$/.test(gap))) { r.embedded = true; changed = true; }
      });
    }
    for (const { run, i, end, embedded } of runs) {
      const before = line.slice(0, i), after = line.slice(end);
      if (lone(before.trimEnd().slice(-1)) && lone(after.trimStart().slice(0, 1)) && words(run).map(fold).some((w) => META_WORDS.has(w) && !srcWords.has(w))) meta = true;
      const n = novelIn(run);
      if (!n.length) continue;
      const count = words(run).length, lead = before.trimEnd();
      const sentence = count >= 2 && (((!lead || /[。！？.!?]$/.test(lead)) && /^\s*(?:[.!?。！？:：]|$)/.test(after))
        || (/^\p{Lu}/u.test(run) && /^[.!?]/.test(after) && !HAN.test(lead.slice(-1))));
      const title = words(run).every((w) => w.length <= 3 || /^\p{Lu}/u.test(w));
      if (n.length >= 2 && (!embedded || (count >= 4 && !(title && count <= 6)) || sentence)) phrase = true;
      for (const w of n) (embedded && !sentence ? restored : loose).add(w);
    }
  }
  for (const w of loose) restored.delete(w);
  // A line of nothing but Latin script with a word the speaker never said ("Done.", "Verified.") is
  // commentary too: a restored foreign word stands inside the Chinese it belongs to.
  const englishLine = out.split('\n').some((line) => /^\p{Script=Latin}[\p{Script=Latin}\p{M} ,.;:!?'-]*$/u.test(line.trim()) && novelIn(line).length > 0);
  // Novel words outside Chinese keep the old budget; restorations inside it get a wider one
  // that still refuses a dictation turned into English. Capitalised restorations are names and
  // do not count against it (a long dictation full of customers' names).
  const limit = 2 + Math.floor(core(src) / 150);
  const restoredLimit = 4 + Math.floor(core(src) / 40);
  const capitalised = new Set(words(out).filter((w) => /^\p{Lu}/u.test(w)).map(fold));
  const restoredCount = [...restored].filter((w) => !capitalised.has(w)).length;
  if (hanDoc && (phrase || meta || englishLine || loose.size > limit || restoredCount > restoredLimit)) return 'novel english: ' + novel.slice(0, 6).join(' ');
  if (ZH_META.test(out) && !ZH_META.test(src)) return 'meta note';
  if (PROMPT_LEAK.test(out) && !PROMPT_LEAK.test(src)) return 'prompt leak';
  // "好的，…" is fine when the user started that way (after his fillers: 嗯好的).
  const letters = (x) => x.replace(/[^\p{L}]/gu, '').toLowerCase();
  const o = out.trim(), opened = src.replace(LEAD_FILLER, '');
  if (ANSWER_START.test(o) && !ANSWER_START.test(opened) && !letters(opened).startsWith(letters(o).slice(0, 2))) return 'answered';
  const opener = o.match(ANSWER_START_ES);
  if (opener && !letters(opened).startsWith(letters(opener[0]))) return 'answered';
  // An English or Spanish dictation: a line mostly of new words is a translation or a remark
  // (Send the file tomorrow. for envía el archivo mañana); misheard names fixed stay a minority.
  if (!hanDoc) {
    const distinct = new Set(words(out).map(fold).filter((w) => w.length >= 3));
    const translated = out.split('\n').some((line) => { const n = novelIn(line), w = new Set(words(line).map(fold).filter((x) => x.length >= 3)); return n.length >= 2 && n.length >= w.size / 2; });
    if (translated || (novel.length >= 3 && novel.length > 0.4 * distinct.size) || meta) return 'novel latin: ' + novel.slice(0, 6).join(' ');
  }
  if (core(out) > core(src) * 1.35 + 12) return 'grew';
  return null;
}


export const escapeData = (s) => String(s ?? '').replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
export function hypDiffRatio(a, b) {
  const core = s => String(s || '').replace(/[^\p{L}\p{N}]/gu, '').toLowerCase();
  const x = core(a), y = core(b);
  if (!x || !y) return 1;
  const dp = Array.from({length:y.length+1}, (_,j)=>j);
  for (let i=1;i<=x.length;i++) {
    let prev=dp[0]; dp[0]=i;
    for(let j=1;j<=y.length;j++) { const t=dp[j]; dp[j]=Math.min(dp[j]+1,dp[j-1]+1,prev+(x[i-1]===y[j-1]?0:1)); prev=t; }
  }
  return dp[y.length]/Math.max(x.length,y.length);
}
function canonical(s) {
  const digits = '零一二三四五六七八九';
  return String(s).replace(/第[一二三四五六七八九十0-9]+个/g, '').replace(/还有[一1]个事/g, '还有事').replace(/^(\s*)\d+[.)、]\s*/gm, '$1').replace(/(客户|编号)([零一二两三四五六七八九十百千万]+)/g, '$1$2号').replace(/[零一二两三四五六七八九十百千万]+(?=个|柜|元|美金|点|月|号|日|立方|公斤|吨|件|箱|米|天|年|万|行)/g, token => {
    let total=0, section=0, n=0;
    for(const c of token) { const d = c === '两' ? 2 : digits.indexOf(c); if(d>=0) {n=n*10+d;continue;}
      const u={十:10,百:100,千:1000,万:10000}[c]; if(u===10000){total+=(section+n)*u;section=0;}else section+=(n||1)*u; n=0; }
    return String(total+section+n);
  }).replace(/[^\p{L}\p{N}]/gu,'');
}
function quantityCorrection(src,out) {
  const parts = String(src).split(/我是说|不对是|不对，是/);
  if(parts.length!==2 || src.length>60) return false;
  const left=canonical(parts[0]), right=canonical(parts[1]);
  const m=left.match(/^([^\d]{0,6})\d+(.+)$/);
  return !!m && right.replace(/^\d+/,'')===m[2] && /^\d/.test(right) && canonical(out)===m[1]+right;
}
function semanticRisks(src,out) {
  if(quantityCorrection(src,out)) return [];
  const risks=[];
  // Conservative signal: do not infer intent beyond explicit backtracking.
  const corrected=/不对|我是说|改成|改为|应该是|算了|哦不|重来/.test(src);
  if(!corrected) {
    const numbers=s=>canonical(s).match(/\d+/g)||[];
    const a=numbers(src), b=numbers(out);
    if(a.some(n=>!b.includes(n)) || b.some(n=>!a.includes(n))) risks.push('数字发生变化，请核对');
    const neg=s=>(String(s ?? '').match(/不要|不能|不是|没有|不得|不准|未|不|别|没/g)||[]).length;
    if(neg(src)>neg(out)) risks.push('否定表达可能遗漏，请核对');
  }
  return risks;
}

// Long-form output: <outline>…</outline><text>…</text>. Returns the text and the
// outline's 疑点 line (unresolved contradictions, shown to the user), or null
// when there is no <text> block at all. A <text> block that never closes is an answer cut off
// (the worker's output cap is 8192 tokens): `{ truncated: true }`, with no text to take by mistake.
export function parseLongOutput(out) {
  const s = String(out || '').replace(/<(think|thinking|reasoning)>[\s\S]*?<\/\1>/gi, '');
  const m = s.match(/<text>\s*([\s\S]*?)\s*(<\/text>|$)/);
  if (!m || !m[1].trim()) return null;
  if (!m[2]) return { truncated: true };
  const outline = (s.match(/<outline>([\s\S]*?)<\/outline>/) || [])[1] || '';
  const d = (outline.match(/疑点[:：]\s*(.+)/) || [])[1] || '';
  const doubts = /^(无|没有|none)[。.]?$/i.test(d.trim()) ? '' : d.trim().slice(0, 300);
  return { text: m[1].replace(/<\/?(text|outline)>/g, '').trim(), doubts };
}import { pinyin } from 'pinyin-pro';
