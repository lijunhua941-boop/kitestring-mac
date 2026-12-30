// What a polish did to the protected tokens of a transcript (numbers, paths, flags, code names,
// URLs, backticked spans), judged change by change instead of as a bag of tokens (2026-11-11).
//
// The clients' guard (VibeTermKit DictationText.guardPolish, the Mac helper; stream-core.mjs on the
// web) refuses a polish that loses any protected token. In three weeks of real polishes, its wrong
// refusals (14 of 56; the rest were real losses: an amount dropped, 100 → 130) were recognition
// fixes: 后面有8个 → 后面有bug, OPS5.5 → Opus5.5, a misheard domain name corrected, 这个事情分2 点 →
// 两点, 00 3 → 003, a number inside Cyrillic noise dropped with it. So the service, which knows the dictionary, the second engine's hearing and the
// context, aligns the transcript with the polish, finds what stands where each lost token stood,
// and says which losses it can account for (`explained`); the helper refuses only the rest.
//
// A loss is accounted for when what replaced it is
//   numeral  the same value written another way (2 → 两, 八个 → 8个, 00 3 → 003, 3,5 → 3.5)
//   spelled  a near spelling with the same digits (OPS5.5 → Opus5.5), close enough for a long
//            word, or near a dictionary / vocabulary / context term (Fibo5.2 → Fable 5.2)
//   heard    what the second engine heard in the same audio (it has the replacement, not the token)
//   sound    a short Latin word that sounds like the number and the measure word it ate
//            (8个 bā gè → bug: the same consonant skeleton, see soundsLike)
//   repeat   a code name said again, merged into the near spelling the output keeps
//   stray    a number inside noise in another script (7 буквы in a Chinese dictation), dropped
// A number that became a different number (10 → 100) is never accounted for unless the second
// engine heard the new one. Paths, URLs, flags and backticked spans are never accounted for.
import { pinyin } from 'pinyin-pro';

// Same tokens as DictationText.swift / stream-core.mjs, with one fix: a flag starts a word
// (A-A-Universal holds no flag "-A-Universal"; git commit --amend does).
export const TOKEN = /`[^`\n]+`|https?:\/\/\S+|(?:~|\.{1,2})?\/[A-Za-z0-9_.\-~\/]+|(?<![A-Za-z0-9_-])--?[A-Za-z][A-Za-z0-9_-]*|(?<![A-Za-z0-9_])[A-Za-z_][A-Za-z0-9_]*(?:[._][A-Za-z0-9_]+)+(?![A-Za-z0-9_])|(?<![A-Za-z0-9_])[a-z]+[A-Z][A-Za-z0-9_]*(?![A-Za-z0-9_])|[0-9]+(?:[.,:][0-9]+)*(?:[   ]?%)?/g;
const clean = (t) => (t.endsWith('%') ? t.replace(/[   ]/g, '') : t);
export function tokenSpans(text) {
  return [...String(text ?? '').matchAll(TOKEN)].map((m) => ({ token: clean(m[0]), start: m.index, end: m.index + m[0].length }));
}
const tally = (text) => tokenSpans(text).reduce((m, s) => m.set(s.token, (m.get(s.token) || 0) + 1), new Map());
const kindOf = (t) => (/^`|^https?:|^[~.]*\/|^-/.test(t) ? 'code' : /^[0-9]/.test(t) ? 'number' : 'name');

// ---- alignment ----
// Units: a Han character, a Latin run, a digit run; everything else separates. Lower-cased.
const UNIT = /\p{Script=Han}|[\p{Script=Latin}\p{M}']+|[0-9]+/gu;
function units(text) {
  return [...String(text ?? '').matchAll(UNIT)].map((m) => ({ u: m[0].toLowerCase(), start: m.index, end: m.index + m[0].length }));
}
// Longest common subsequence of two unit lists; returns pairs [i, j] in order. Long texts are
// aligned in a band around the diagonal (polishes keep the order of what was said).
function lcs(a, b) {
  const n = a.length, m = b.length;
  if (!n || !m) return [];
  const band = n * m > 4e6 ? Math.max(200, Math.abs(n - m) + 200) : Infinity;
  const W = m + 1, dp = new Uint16Array((n + 1) * W);
  for (let i = n - 1; i >= 0; i--) {
    const center = Math.round(i * m / n);
    const lo = Number.isFinite(band) ? Math.max(0, center - band) : 0, hi = Number.isFinite(band) ? Math.min(m - 1, center + band) : m - 1;
    for (let j = hi; j >= lo; j--) {
      dp[i * W + j] = a[i].u === b[j].u ? dp[(i + 1) * W + j + 1] + 1 : Math.max(dp[(i + 1) * W + j], dp[i * W + j + 1]);
    }
  }
  const pairs = [];
  let i = 0, j = 0;
  while (i < n && j < m) {
    if (a[i].u === b[j].u) { pairs.push([i, j]); i++; j++; }
    else if (dp[(i + 1) * W + j] >= dp[i * W + j + 1]) i++;
    else j++;
  }
  return pairs;
}

// The two texts' units and the pairs of the ones that match, in order (noise.mjs uses it to put
// the second engine's words where Whisper heard a foreign sentence).
export function alignUnits(a, b) {
  const A = units(a), B = units(b);
  return { A, B, pairs: lcs(A, B) };
}

// ---- numbers ----
const CN_DIGIT = { 零: 0, 〇: 0, 一: 1, 二: 2, 两: 2, 三: 3, 四: 4, 五: 5, 六: 6, 七: 7, 八: 8, 九: 9 };
const CN_UNIT = { 十: 10, 百: 100, 千: 1000, 万: 10000, 亿: 1e8 };
function cnValue(s) {
  // 一千五百 → 1500, 十二 → 12, 三点五 → 3.5, 二零二六 → 2026 (digit by digit when no units).
  const [int, frac] = s.split('点');
  let v;
  if (![...int].some((c) => c in CN_UNIT)) v = Number([...int].map((c) => CN_DIGIT[c]).join('')) || 0;
  else {
    let total = 0, section = 0, n = 0;
    for (const c of int) {
      if (c in CN_DIGIT) { n = CN_DIGIT[c]; continue; }
      const u = CN_UNIT[c];
      if (u >= 10000) { total = (total + section + n) * u; section = 0; } else section += (n || 1) * u;
      n = 0;
    }
    v = total + section + n;
  }
  return frac ? Number(`${v}.${[...frac].map((c) => CN_DIGIT[c]).join('')}`) : v;
}
// The values of a stretch of text: digit runs (3,5 and 3.5 alike) and Chinese numerals.
export function numbers(text) {
  const out = [];
  for (const m of String(text ?? '').matchAll(/[0-9]+(?:[.,:][0-9]+)*|[零〇一二两三四五六七八九十百千万亿]+(?:点[零〇一二三四五六七八九]+)?/g)) {
    const t = m[0];
    if (/^[0-9]/.test(t)) out.push(Number(t.replace(/,(?=[0-9]{3}\b)/g, '').replace(',', '.').replace(/:/g, '')));
    else out.push(cnValue(t));
  }
  return out.filter((v) => Number.isFinite(v));
}
const digitString = (t) => String(t).replace(/[^0-9]/g, '');

// ---- sound ----
// A consonant skeleton: the first two consonant sounds, coarse classes (b/p, d/t, g/k/c/q, f/v...).
const CLASS = { b: 'B', p: 'B', d: 'D', t: 'D', g: 'G', k: 'G', c: 'G', q: 'G', f: 'F', v: 'F', s: 'S', z: 'S', x: 'S', j: 'J', r: 'L', l: 'L', m: 'M', n: 'N', h: '', w: '', y: '' };
function skeleton(latin) {
  const s = latin.toLowerCase().replace(/ph/g, 'f').replace(/ck/g, 'k').replace(/sh|ch|zh/g, (x) => x[0]);
  const out = [];
  for (const ch of s) { const c = CLASS[ch]; if (c && out[out.length - 1] !== c) out.push(c); }
  return out.join('');
}
const DIGIT_PINYIN = ['ling', 'yi', 'er', 'san', 'si', 'wu', 'liu', 'qi', 'ba', 'jiu'];
// 8个 → "ba ge" → BG; bug → BG. Only a one- or two-digit number with the Han character after it.
function soundsLike(tokenText, nextHan, word) {
  if (!/^[0-9]{1,2}$/.test(tokenText) || !nextHan || !/^[A-Za-z]{2,7}$/.test(word)) return false;
  const said = [...tokenText].map((d) => DIGIT_PINYIN[d]).join('') + pinyin(nextHan, { toneType: 'none' });
  const a = skeleton(said), b = skeleton(word);
  return a.length >= 2 && a === b;
}

function editDistance(a, b) {
  const A = [...a], B = [...b];
  let prev = Array.from({ length: B.length + 1 }, (_, j) => j);
  for (let i = 1; i <= A.length; i++) {
    const cur = [i];
    for (let j = 1; j <= B.length; j++) cur[j] = Math.min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (A[i - 1] === B[j - 1] ? 0 : 1));
    prev = cur;
  }
  return prev[B.length];
}
const letters = (s) => String(s).toLowerCase().replace(/[^a-z]/g, '');

// ---- the explanation ----
const seps = (t) => String(t).replace(/\s+/g, '').replace(/[A-Za-z0-9]/g, '');
// Near in letters: one edit for a short word, a third of the letters for a longer one, more when
// the new spelling is a term the user's dictionary knows (Fibo → Fable).
function nearName(t, w, knownLetters, strict = false) {
  const a = letters(t), b = letters(w);
  if (!a || !b) return false;
  const dist = editDistance(a, b), len = Math.max(a.length, b.length);
  if (strict) return dist <= (len <= 6 ? 1 : 2);
  if (dist <= Math.max(1, Math.floor(len / 3))) return true;
  const isKnown = knownLetters.some((k) => k === b || (b.includes(k) && k.length >= b.length - 2));
  return isKnown && dist <= Math.max(2, Math.ceil(len * 0.6));
}
// Name-like candidates in a stretch of output: words with their digits, and the whole stretch
// without spaces (Fable 5.2 for Fibo5.2).
function candidates(stretch) {
  const words = stretch.match(/[A-Za-z_][A-Za-z0-9_.]*[A-Za-z0-9]|[A-Za-z]/g) || [];
  const glued = (stretch.match(/[A-Za-z0-9_.]+(?:\s+[A-Za-z0-9_.]+)*/g) || []).map((x) => x.replace(/\s+/g, ''));
  return [...new Set([...words, ...glued])];
}
// The digit groups of the source around a number token: the token and its neighbours separated
// by spaces only (00 3 is the group 003).
function group(src, span) {
  let a = span.start, b = span.end;
  for (;;) { const m = src.slice(0, a).match(/[0-9]+[ \u00A0]+$/); if (!m) break; a -= m[0].length; }
  for (;;) { const m = src.slice(b).match(/^[ \u00A0]+[0-9]+/); if (!m) break; b += m[0].length; }
  return src.slice(a, b);
}
// A number inside recognition noise: letters of a script the user does not dictate in (Cyrillic,
// Greek, Arabic, Hebrew, Thai, Devanagari) right next to it, in a mostly Chinese text.
const STRAY = /[\p{Script=Cyrillic}\p{Script=Greek}\p{Script=Arabic}\p{Script=Hebrew}\p{Script=Thai}\p{Script=Devanagari}]/gu;
function strayAround(src, span) {
  const han = (src.match(/\p{Script=Han}/gu) || []).length, rest = src.replace(/[^\p{L}]/gu, '').replace(STRAY, '').length;
  if (!rest || han / rest < 0.5) return false;
  const near = src.slice(Math.max(0, span.start - 12), span.end + 12);
  return (near.match(STRAY) || []).length >= 4;
}
const digitRuns = (s) => (String(s).match(/[0-9]+(?:[.,:][0-9]+)*/g) || []).map(digitString);

// `known`: dictionary, vocabulary and context terms (strings); `alt`: the second engine's text.
// Returns { lost: [{token, kind, replacement, why}], explained: [token…] } where `why` is null for
// a loss nothing accounts for. `explained` holds a token once all its lost copies are accounted for.
export function explainTokens(src, out, { known = [], alt = '' } = {}) {
  src = String(src ?? ''); out = String(out ?? '');
  const before = tally(src), after = tally(out);
  const lostCount = new Map([...before].filter(([t, n]) => (after.get(t) || 0) < n).map(([t, n]) => [t, n - (after.get(t) || 0)]));
  if (!lostCount.size) return { lost: [], explained: [] };
  const A = units(src), B = units(out), pairs = lcs(A, B);
  const toB = new Map(pairs), matchedA = pairs.map(([i]) => i);
  const altLow = String(alt || '').toLowerCase(), altRuns = digitRuns(altLow);
  const knownLetters = known.flatMap((k) => String(k || '').match(/[A-Za-z][A-Za-z0-9 .+#-]*[A-Za-z0-9]|[A-Za-z]/g) || []).map(letters).filter((k) => k.length >= 3);
  const outNames = tokenSpans(out).map((s) => s.token).filter((t) => kindOf(t) === 'name');
  const lost = [], taken = new Map();
  for (const span of tokenSpans(src)) {
    const left = lostCount.get(span.token) || 0;
    if (!left || (taken.get(span.token) || 0) >= left) continue;
    taken.set(span.token, (taken.get(span.token) || 0) + 1);
    const kind = kindOf(span.token);
    // What the polish has where the token was: the output between the matched units either side.
    const inside = A.map((x, i) => [x, i]).filter(([x]) => x.start < span.end && x.end > span.start).map(([, i]) => i);
    let replacement = '';
    if (inside.length) {
      const first = inside[0], last = inside[inside.length - 1];
      const prevA = [...matchedA].reverse().find((i) => i < first), nextA = matchedA.find((i) => i > last);
      const from = prevA == null ? 0 : B[toB.get(prevA)].end, to = nextA == null ? out.length : B[toB.get(nextA)].start;
      replacement = out.slice(from, Math.max(from, to)).trim();
    }
    let why = null;
    // Paths, URLs, flags and backticked spans must survive as they are; a stretch of more than
    // 24 characters is not a replacement but a rewrite, and says nothing about the token.
    if (kind === 'code' || replacement.length > 24) { lost.push({ token: span.token, kind, replacement, why }); continue; }
    if (kind === 'number' && !/[0-9]/.test(replacement) && strayAround(src, span)) why = 'stray';               // 7 буквы in Chinese
    else if (kind === 'number') {
      const want = digitString(span.token), g = digitString(group(src, span));
      const runs = digitRuns(replacement);
      if (runs.includes(want) || (g !== want && runs.includes(g))) why = 'numeral';               // 3,5 → 3.5; 00 3 → 003
      // The same digits in the same order, written as a list (985211 → 985、211; 2026-11-30).
      else if (runs.length > 1 && runs.join('') === want && /^[0-9]+(?:[、,，/和与及 ]+[0-9]+)+$/.test(replacement.match(/[0-9][0-9、,，/和与及 ]*[0-9]/)?.[0] || '')) why = 'numeral';
      else if (numbers(replacement).some((v) => v === Number(span.token.replace(',', '.').replace(/%$/, '')))
        && /[零〇一二两三四五六七八九十百千万]/.test(replacement)) why = 'numeral';                        // 2 → 两
      else {
        const nextHan = (src.slice(span.end).match(/^\s*(\p{Script=Han})/u) || [])[1] || '';
        const words = replacement.match(/[A-Za-z]+/g) || [];
        if (!runs.length && words.length === 1 && soundsLike(span.token, nextHan, words[0])) why = 'sound'; // 8个 → bug
        // Another number, or a word the second engine heard there (and not the number).
        else if (altLow && !altRuns.includes(want) && (runs.length ? runs.every((r) => altRuns.includes(r))
          : words.some((w) => w.length >= 2 && altLow.includes(w.toLowerCase())))) why = 'heard';
      }
    } else {
      const d = digitString(span.token), sp = seps(span.token);
      const fits = (w) => digitString(w) === d && seps(w) === sp;
      if (candidates(replacement).some((w) => fits(w) && nearName(span.token, w, knownLetters))) why = 'spelled';      // OPS5.5 → Opus5.5
      // A repeat merged into one spelling the output has (Opus5.5 OPS5.5和OPS5.5 → Opus5.5).
      else if (outNames.some((w) => fits(w) && nearName(span.token, w, knownLetters, true))) why = 'repeat';
      else if (altLow && !altLow.includes(span.token.toLowerCase()) && candidates(replacement).some((w) => fits(w) && letters(w).length >= 3 && altLow.includes(w.toLowerCase()))) why = 'heard';
    }
    lost.push({ token: span.token, kind, replacement, why });
  }
  const explained = [...lostCount.keys()].filter((t) => {
    const mine = lost.filter((l) => l.token === t);
    return mine.length >= lostCount.get(t) && mine.every((l) => l.why);
  });
  return { lost, explained };
}

// The protected tokens (numbers, paths, flags, code names) of each original that the polish
// changed and can account for, as the clients' guard sees them: a token explained against one
// original but not another is left out. Bounded: at most 20, each at most 80 characters.
export function explainedTokens(originals, out, opts) {
  const per = originals.map((o) => explainTokens(o, out, opts));
  const lost = new Set(per.flatMap((e) => e.lost.map((l) => l.token)));
  return [...lost].filter((t) => per.every((e) => !e.lost.some((l) => l.token === t) || e.explained.includes(t)))
    .filter((t) => t.length <= 80).slice(0, 20);
}
// The digits of the accounted-for number tokens (for the clause check).
export function accountedDigits(originals, out, opts) {
  return [...new Set(originals.flatMap((o) => explainTokens(o, out, opts).lost.filter((l) => l.why && l.kind === 'number').map((l) => l.token.replace(/%$/, ''))))];
}
