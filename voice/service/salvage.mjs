// A long polish is never thrown away for one sentence (2026-11-30, User: "长语音润色成功的概率要和短语音
// 一模一样").
//
// Until now one clause the checks could not confirm (fidelity.mjs: an unresolved gap) or one
// protected token the polish changed (a number, path, flag or code name; the helper's guard) sent
// the WHOLE text back as the raw transcript. A long dictation has many more places where that can
// happen, so it failed far more often: production log 2026-10-02..11-30, polishes of 700+ characters
// were kept back as "shrunk" 43 times out of 84 (51%), 400-699 17%, 200-399 9%, under 100 5%; and
// on 11-30 a 581-character dictation was refused six times by the helper because 985211 came back
// as 985、211 and a false start (70年，…70年代) lost its first 70.
//
// Here the fault is repaired where it is: the transcript and the polish are aligned unit by unit
// (guard.mjs alignUnits: a Han character, a Latin word, a digit run), and only the stretch of the
// polish that stands where the faulty part of the transcript stood is replaced by that stretch of
// the transcript, word for word. Everything else stays polished. The result keeps every protected
// token of the transcript (checked with the clients' own rule, stream-core.mjs guardPolish), so the
// helper, the iPhone and the web take it.
import { alignUnits } from './guard.mjs';
import { protectedTokens } from './stream-core.mjs';

// Same tokens and counting as the clients (stream-core.mjs / DictationText.swift).
const TOKEN = /`[^`\n]+`|https?:\/\/\S+|(?:~|\.{1,2})?\/[A-Za-z0-9_.\-~\/]+|(?<![A-Za-z0-9_-])--?[A-Za-z][A-Za-z0-9_-]*|(?<![A-Za-z0-9_])[A-Za-z_][A-Za-z0-9_]*(?:[._][A-Za-z0-9_]+)+(?![A-Za-z0-9_])|(?<![A-Za-z0-9_])[a-z]+[A-Z][A-Za-z0-9_]*(?![A-Za-z0-9_])|[0-9]+(?:[.,:][0-9]+)*(?:[   ]?%)?/g;
const clean = (t) => (t.endsWith('%') ? t.replace(/[   ]/g, '') : t);
function spans(text) {
  return [...String(text ?? '').matchAll(TOKEN)].map((m) => ({ token: clean(m[0]), start: m.index, end: m.index + m[0].length }));
}
const tally = (text) => spans(text).reduce((m, s) => m.set(s.token, (m.get(s.token) || 0) + 1), new Map());

// The tokens of `src` the polish has fewer of than the transcript, leaving out `explained` ones
// (a recognition fix the service accounts for; the clients do the same).
export function lostTokens(src, out, explained = []) {
  const before = tally(src), after = tally(out), ok = new Set(explained);
  return protectedTokens(src).filter((t) => !ok.has(t) && (after.get(t) || 0) < (before.get(t) || 0));
}

// Chinese text gets Chinese commas: the recogniser writes ASCII ones (中国的话,70年). Hesitation
// sounds standing alone (然后嗯，) go: they are never content, and the polish around has none.
function tidy(piece) {
  return piece.replace(/(?<=\p{Script=Han}),|,(?=\p{Script=Han})/gu, '，').replace(/(?<=\p{Script=Han})\s+(?=\p{Script=Han})/gu, '')
    .replace(/(?<![\p{Script=Han}])[嗯呃]+[，,]?|[嗯呃]+(?=[，,。！？])/gu, '');
}

// Replace the polish's counterpart of src[s, e) by the transcript's own words. The counterpart is
// found through the units the two texts share: from the last shared unit before the stretch to the
// first shared unit after it. Returns { text, from, to } (the replaced range of the transcript), or
// null when the stretch has no units or the replacement would take over most of the polish.
export function spliceSource(src, out, s, e, { maxShare = 0.6 } = {}) {
  src = String(src ?? ''); out = String(out ?? '');
  const { A, B, pairs } = alignUnits(src, out);
  const inside = A.map((u, i) => [u, i]).filter(([u]) => u.start < e && u.end > s).map(([, i]) => i);
  if (!inside.length) return null;
  const first = inside[0], last = inside[inside.length - 1];
  let prev = null, next = null;
  for (const p of pairs) { if (p[0] < first) prev = p; else if (p[0] > last) { next = p; break; } }
  const srcFrom = prev ? A[prev[0]].end : 0, srcTo = next ? A[next[0]].start : src.length;
  const outFrom = prev ? B[prev[1]].end : 0, outTo = next ? B[next[1]].start : out.length;
  // A splice this big is not a repair: the polish has little to do with the transcript there.
  if ((outTo - outFrom) > out.length * maxShare && out.length > 40) return null;
  let piece = tidy(src.slice(srcFrom, srcTo));
  const before = out.slice(0, outFrom), after = out.slice(outTo);
  // Keep the polish's sentence ending on either side when the transcript's stretch has none:
  // "…高考。" + "70年代" reads "…高考。70年代", not "…高考70年代".
  const lastOut = out.slice(outFrom, outTo).match(/[。！？!?\n]\s*$/u);
  if (lastOut && !/[。！？!?.\n，,；;：:…]\s*$/u.test(piece)) piece += lastOut[0];
  return { text: before + piece + after, from: srcFrom, to: srcTo };
}

// Put back clauses of the transcript the checks could not find in the polish (unresolved gaps),
// each at its place, in the speaker's words. `clauses`: [{ start, end }] offsets in `src`.
export function restoreClauses(src, out, clauses) {
  let text = String(out ?? '');
  const done = [];
  // From the end of the transcript backwards: each splice only changes the polish after the
  // previous anchor, and the alignment is computed again for each one.
  for (const c of [...clauses].sort((a, b) => b.start - a.start)) {
    const r = spliceSource(src, text, c.start, c.end);
    if (r) { text = r.text; done.push(c); }
  }
  return { text, restored: done };
}

// Make the polish keep every protected token of each transcript in `sources` (the recognised text;
// on a second pass also the original transcript). A token the polish lost, and that nothing
// accounts for, gets its sentence back from the transcript. `explain(src, out)` returns the tokens
// accounted for (guard.mjs explainedTokens). Returns { text, reverted, lost } where `lost` is
// what is still missing (empty when the polish is safe to show).
export function keepTokens(sources, out, { explain = () => [], maxRounds = 12 } = {}) {
  let text = String(out ?? '');
  let reverted = 0;
  for (let round = 0; round < maxRounds; round++) {
    let changed = false;
    for (const src of sources) {
      const lost = lostTokens(src, text, explain(src, text));
      if (!lost.length) continue;
      // The occurrences of a lost token whose counterpart in the polish does not hold it.
      const want = lost[0];
      const { A, B, pairs } = alignUnits(src, text);
      const toB = new Map(pairs);
      const occ = spans(src).filter((x) => x.token === want);
      const matched = pairs.map(([i]) => i);
      let target = null;
      for (const x of occ) {
        const inside = A.map((u, i) => [u, i]).filter(([u]) => u.start < x.end && u.end > x.start).map(([, i]) => i);
        if (!inside.length) { target = x; break; }
        const prevA = [...matched].reverse().find((i) => i < inside[0]), nextA = matched.find((i) => i > inside[inside.length - 1]);
        const from = prevA == null ? 0 : B[toB.get(prevA)].end, to = nextA == null ? text.length : B[toB.get(nextA)].start;
        if (!spans(text.slice(from, to)).some((y) => y.token === want)) { target = x; break; }
      }
      target ??= occ[occ.length - 1];
      const r = target && spliceSource(src, text, target.start, target.end);
      if (!r || r.text === text) return { text: String(out ?? ''), reverted: 0, lost };
      text = r.text; reverted++; changed = true;
      break;
    }
    if (!changed) return { text, reverted, lost: [] };
  }
  const lost = sources.flatMap((src) => lostTokens(src, text, explain(src, text)));
  return lost.length ? { text: String(out ?? ''), reverted: 0, lost } : { text, reverted, lost: [] };
}

// Offsets of a clause list made by fidelity.mjs clauses() (they concatenate to the transcript).
export function clauseOffsets(list) {
  const res = [];
  let at = 0;
  for (const c of list) { res.push({ start: at, end: at + c.length }); at += c.length; }
  return res;
}

// Pieces of about `size` characters for polishing a long dictation piece by piece (proxy.mjs
// polishInPieces): cut at sentence ends, a sentence much longer than that at commas; a short tail
// joins the last piece. The pieces concatenate to the text.
export function piecesOf(text, size = 200) {
  const sentences = String(text ?? '').split(/(?<=[。！？\n])|(?<=[.!?])(?=\s)/u).flatMap((s) => (s.length > size * 1.5 ? s.split(/(?<=[，,；;])/u) : [s]));
  const out = [];
  let cur = '';
  for (const s of sentences) {
    if (cur && cur.length + s.length > size) { out.push(cur); cur = ''; }
    cur += s;
  }
  if (cur.trim()) { if (out.length && cur.trim().length < size / 4) out[out.length - 1] += cur; else out.push(cur); }
  return out.filter((p) => p.trim());
}
