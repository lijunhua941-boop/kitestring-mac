// Noise and silence on the main recognition path (2026-11-07). Pure functions; proxy.mjs calls
// them on the final result of a dictation, after the first decode (and the mixed repair, when
// that ran). Two of Whisper's ways of filling far-away or empty audio with words, measured on 14
// days of production decodes (tests/evidence/voice-noise-2026-11-07.txt):
//
//  - a loop: one phrase written over and over (「X，X，X，X…」), the far-microphone incident of 11-04;
//  - a stock line alone: the whole result is 「Thank you.」 / 「谢谢。」 / 「字幕…」 on a clip with no
//    speech in it;
//  - punctuation alone (「.」「。」, 19 of 96 non-speech clips on the ruler): nothing to insert.
//
// Neither is removed on the text alone: a loop is collapsed to one occurrence only when the second
// engine (ASR2) heard the same audio without repeating it; a stock line is cleared only when the
// audio itself has no speech in it and ASR2 heard nothing. Without ASR2 both stay.

const LETTER = /[\p{L}\p{N}]/u;

// Loop thresholds: a unit of at least 3 letters/digits with 2 or more different ones (对对对,
// 哈哈哈 are not loops), said at least 4 times in a row, covering at least 15% of the text. At most
// 20 letters: the loops in 14 days of decodes had units of 3-11; whole sentences (41-51 letters)
// read again and again were test recordings, really said.
export const LOOP_MIN_UNIT = 3, LOOP_MAX_UNIT = 20, LOOP_MIN_COUNT = 4, LOOP_MIN_SHARE = 0.15;

// Letters and digits of `text`, lower-cased, each with its position in `text`.
function letters(text) {
  const chars = [], at = [];
  const t = [...String(text || '')];
  let pos = 0;
  for (const c of t) {
    if (LETTER.test(c)) { chars.push(c.toLowerCase()); at.push(pos); }
    pos += c.length;
  }
  return { chars, at };
}

// Runs of one unit repeated back to back in a letter sequence, longest span first, not
// overlapping. Each: { start, unit, count } in letter positions.
function runsIn(chars, { minUnit = LOOP_MIN_UNIT, maxUnit = LOOP_MAX_UNIT, minCount = LOOP_MIN_COUNT } = {}) {
  const n = chars.length, found = [];
  for (let i = 0; i + minUnit * minCount <= n; i++) {
    let best = null;
    for (let u = minUnit; u <= maxUnit && i + u * minCount <= n; u++) {
      if (chars[i + u] !== chars[i]) continue;
      let k = 1;
      while (i + (k + 1) * u <= n) {
        let same = true;
        for (let j = 0; j < u; j++) if (chars[i + k * u + j] !== chars[i + j]) { same = false; break; }
        if (!same) break;
        k++;
      }
      if (k >= minCount && (!best || k * u > best.count * best.unit)) best = { start: i, unit: u, count: k };
    }
    if (best && new Set(chars.slice(best.start, best.start + best.unit)).size >= 2) found.push(best);
  }
  // Keep the longest spans; drop any that overlaps one already kept.
  found.sort((a, b) => b.unit * b.count - a.unit * a.count || a.start - b.start);
  const kept = [];
  for (const r of found) {
    const end = r.start + r.unit * r.count;
    if (kept.every((k) => end <= k.start || r.start >= k.start + k.unit * k.count)) kept.push(r);
  }
  return kept.sort((a, b) => a.start - b.start);
}

// The loops of a decode: runs covering at least LOOP_MIN_SHARE of its letters. Each comes back
// with its unit's letters (for comparing with ASR2) and its share; [] when there is none.
export function findLoops(text, opts = {}) {
  const { chars } = letters(text);
  const share = opts.minShare ?? LOOP_MIN_SHARE;
  if (!chars.length) return [];
  return runsIn(chars, opts)
    .filter((r) => (r.unit * r.count) / chars.length >= share)
    .map((r) => ({ ...r, key: chars.slice(r.start, r.start + r.unit).join(''), share: +((r.unit * r.count) / chars.length).toFixed(3) }));
}

// `text` with each loop written once: from the end of its first occurrence to the end of its last,
// everything goes (the separators between occurrences too); what follows the last stays.
export function collapseLoops(text, loops) {
  const t = String(text || '');
  if (!loops?.length) return t;
  const { at } = letters(t);
  let out = '', from = 0;
  for (const r of loops) {
    const cut = at[r.start + r.unit - 1] + 1, resume = at[r.start + r.unit * r.count - 1] + 1;
    out += t.slice(from, cut);
    from = resume;
  }
  // A loop that ran to the end leaves its separator hanging (然后再说，): dropped.
  return (out + t.slice(from)).replace(/\s{2,}/gu, ' ').replace(/[\s,，、;；]+$/u, '').trim();
}

// Does the second engine repeat this loop too? Yes when its text has the same unit three or more
// times, or a loop of its own (any share). Then the repetition was probably said.
export function altRepeats(alt, loop) {
  const { chars } = letters(alt);
  const s = chars.join('');
  let n = 0;
  for (let i = s.indexOf(loop.key); i >= 0; i = s.indexOf(loop.key, i + loop.key.length)) n++;
  if (n >= 3) return true;
  return runsIn(chars, { minCount: 3 }).length > 0;
}

// ASR2 said there was nothing: no text, or only its "no speech" words.
export function altEmpty(alt) {
  const t = String(alt ?? '').replace(/[\s\p{P}\p{S}]+/gu, ' ').trim().toLowerCase();
  return !t || /^(?:language(?: none)?|none|speech)$/u.test(t);
}

// The whole result is one of Whisper's stock lines on empty audio: a closing (Thank you., 谢谢。,
// Gracias.), a subtitle credit, or a bare "you"/"bye"/"okay".
const STOCK_LINE = /^(?:thank you(?: (?:very|so) much)?(?: (?:all|everyone))?(?: for (?:watching|listening))?|thanks(?: (?:for watching|for listening|a lot))?|the end|bye(?: bye)?|you|okay|ok|gracias(?: por (?:ver|mirar|su atención))?|muchas gracias|adiós|subt[ií]tulos.*|amara\.org.*|谢谢(?:观看|收看|收听|大家|你|您|各位)?|謝謝(?:觀看|收看|大家|你|您)?|感谢(?:观看|收看|收听|聆听|大家|各位)|字幕.*|请不吝.*|(?:欢迎)(?:观看|收看|订阅).*)$/iu;
export function stockLine(text) {
  const t = String(text || '').replace(/[\s\p{P}\p{S}]+/gu, ' ').trim();
  return !!t && STOCK_LINE.test(t);
}

// Whisper itself rates every segment as no speech (no_speech_prob over `min`, its own skip
// threshold being 0.6). Without segments or probabilities: not known, so false.
export const NO_SPEECH_MIN = 0.6;
export function allNoSpeech(segments, min = NO_SPEECH_MIN) {
  if (!Array.isArray(segments) || !segments.length) return false;
  return segments.every((sg) => sg && sg.no_speech_prob != null && sg.no_speech_prob !== '' && Number(sg.no_speech_prob) > min);
}

// Nothing in the audio stands above its floor: the speech frame (90th percentile) less than 6 dB
// over the quiet one (mixed.mjs audioQuality). Silence, hiss, room noise and an 8 kHz Bluetooth band
// read 0-5 dB on the ruler; real one-liners 9 dB at the least, the ruler's closings ~50 dB.
// Needed because this whisper-server's no_speech_prob is ~1e-10 on every segment, digital silence
// included (measured 2026-11-07), so Whisper's own rating never says "no speech".
export const FLAT_SNR_DB = 6;
export function flatAudio(quality) {
  return !!quality && Number.isFinite(Number(quality.snr)) && Number(quality.snr) < FLAT_SNR_DB;
}

// The final-path guard. `alt` is ASR2's text for the same audio, `null` when it did not run or
// failed (then nothing is changed); `audio` the recording's audioQuality; `whole` false for the tail
// of a streamed dictation. Returns { text, code }: code is a short log word, '' when nothing was
// found ('punct-cleared' / 'loop-kept' / 'loop-noalt' / 'loop-collapsed' / 'stock-cleared' / 'stock-kept').
export function guardResult(text, { segments = null, alt = null, whole = true, audio = null } = {}) {
  const t = String(text || '');
  if (!t.trim()) return { text: t, code: '' };
  if (whole && !LETTER.test(t)) return { text: '', code: 'punct-cleared' };
  if (whole && stockLine(t)) {
    // No speech: Whisper says so for every segment, or nothing in the audio stands above its floor.
    if (alt == null || !(allNoSpeech(segments) || flatAudio(audio))) return { text: t, code: 'stock-kept' };
    return altEmpty(alt) ? { text: '', code: 'stock-cleared' } : { text: t, code: 'stock-kept' };
  }
  const loops = findLoops(t);
  if (!loops.length) return { text: t, code: '' };
  if (alt == null) return { text: t, code: 'loop-noalt' };
  if (loops.some((r) => altRepeats(alt, r))) return { text: t, code: 'loop-kept' };
  return { text: collapseLoops(t, loops), code: 'loop-collapsed' };
}

// ---- a foreign sentence inside Chinese (2026-11-11) ----
// Whisper sometimes writes a stretch of Chinese speech as an English sentence that was never said
// ("I'm not going to be a good one." for 把你Fable5.2的, "Can't be on the way.", "Yes, sir."): in 30
// days, 114 of 2492 dictations (4.6%), mostly in auto, about half from the mixed-language repair
// deciding a short stretch with an English name in it was English. The polish then either kept
// it or translated it into Chinese that was never said. A stray is a run of three or more Latin
// words with English function words in it (or a two-word stock line), in a text that is mostly
// Chinese outside it, and with no dictionary term in it. Only the second engine decides: where it
// heard the same audio as Chinese and not those words, its words go in (aligned like guard.mjs);
// where it heard nothing there, the run goes. It stays when the second engine heard the words too
// (said on purpose: 标题写keyboard crash), heard other foreign words, or the alignment is poor.
import { alignUnits } from './guard.mjs';

const FUNCTION_WORDS = new Set(("i i'm im you you're he she it it's we they me my your his her our their them the a an to of in on at for with from "
  + "by is are was were be been am not no do does did don't doesn't didn't can can't cannot will won't would should could have has had "
  + "going gonna so and or but if that this there what which who how why when where yes yeah oh okay ok sir just get got way one about all "
  // German and French ones too (Whisper's other languages in a Chinese dictation: 「Der Trombol oben
  // zählt.」「il faudra jouer une croix.」); not Spanish, which the user really speaks, and whose
  // names the second engine writes in Chinese characters.
  + "der die das und ist nicht ich wir sie oben zählt il elle je nous vous est pas une faudra avec dans pour").split(' '));
const STOCK_PAIRS = /^(?:yes,? sir|thank you|oh my god|i see|you know|bye bye|oh yeah|okay okay)[.!?]?$/i;
// Whisper's subtitle-credit lines (a news site's name in capitals), with no function word in them.
const STOCK_CREDIT = /^ming pao(?: (?:canada|toronto|news))?[.!?]?$/i;
const HAN = /\p{Script=Han}/gu;

export function strayRuns(text, { known = [] } = {}) {
  const t = String(text ?? '');
  const runs = [];
  const knownLow = known.map((k) => String(k || '').toLowerCase().trim()).filter((k) => k.length >= 3 && /[a-z]/.test(k));
  for (const m of t.matchAll(/[A-Za-z][A-Za-z']*(?:[ ,.!?;:-]+[A-Za-z][A-Za-z']*)+[.!?]?/g)) {
    const words = m[0].toLowerCase().match(/[a-z][a-z']*/g) || [];
    const fn = words.filter((w) => FUNCTION_WORDS.has(w)).length;
    const sentence = words.length >= 3 && fn >= 1 && fn >= words.length / 4;
    if (!sentence && !(words.length === 2 && STOCK_PAIRS.test(m[0].trim())) && !STOCK_CREDIT.test(m[0].trim())) continue;
    const low = ` ${m[0].toLowerCase().replace(/[^a-z']+/g, ' ')} `;
    if (knownLow.some((k) => low.includes(` ${k.replace(/[^a-z']+/g, ' ').trim()} `))) continue;
    runs.push({ start: m.index, end: m.index + m[0].length, text: m[0], words });
  }
  // Kana inside Chinese: Whisper's Japanese subtitle lines (「ご视聴ありがとうございました」), four
  // kana or more, possibly with kanji between them.
  for (const m of t.matchAll(/[\p{Script=Hiragana}\p{Script=Katakana}ー][\p{Script=Hiragana}\p{Script=Katakana}ー\p{Script=Han}]*[\p{Script=Hiragana}\p{Script=Katakana}ー]/gu)) {
    if ((m[0].match(/[\p{Script=Hiragana}\p{Script=Katakana}]/gu) || []).length >= 4) runs.push({ start: m.index, end: m.index + m[0].length, text: m[0], words: [] });
  }
  if (!runs.length) return [];
  runs.sort((x, y) => x.start - y.start);
  // Mostly Chinese outside the runs.
  let rest = t; for (const r of [...runs].reverse()) rest = rest.slice(0, r.start) + rest.slice(r.end);
  const han = (rest.match(HAN) || []).length, latin = (rest.match(/[A-Za-z]/g) || []).length;
  return han >= 6 && han >= latin ? runs : [];
}

// Puts the second engine's hearing where a stray was. Returns { text, replaced, dropped, kept }.
export function replaceStray(text, alt, runs) {
  let t = String(text ?? '');
  const a = String(alt ?? '');
  const res = { text: t, replaced: 0, dropped: 0, kept: 0 };
  if (!runs.length || !a.trim()) { res.kept = runs.length; return res; }
  const { A, B, pairs } = alignUnits(t, a);
  const inRun = (u) => runs.some((r) => u.start < r.end && u.end > r.start);
  const outside = A.filter((u) => !inRun(u)).length;
  // The two texts must be about the same audio: most of what Whisper heard outside the runs
  // matched in order.
  if (!outside || pairs.length < outside * 0.6) { res.kept = runs.length; return res; }
  const toB = new Map(pairs);
  const altLow = a.toLowerCase();
  for (const r of [...runs].reverse()) {
    const content = r.words.filter((w) => w.length >= 3 && !FUNCTION_WORDS.has(w));
    const heard = content.filter((w) => new RegExp(`(?<![a-z])${w.replace(/'/g, "'")}(?![a-z])`).test(altLow)).length;
    if (content.length ? heard >= content.length / 2 : r.words.filter((w) => altLow.includes(w)).length >= 2) { res.kept++; continue; }
    // Anchors: the nearest matched units either side that are part of two in a row in both texts
    // (a lone 我 matches anywhere); everything between them is replaced, in both texts.
    const solid = (i) => toB.has(i) && ((toB.has(i + 1) && toB.get(i + 1) === toB.get(i) + 1) || (toB.has(i - 1) && toB.get(i - 1) === toB.get(i) - 1));
    let p = -1, n = -1;
    for (let i = 0; i < A.length; i++) { if (A[i].end <= r.start && solid(i)) p = i; if (n < 0 && A[i].start >= r.end && solid(i)) n = i; }
    const from = p >= 0 ? B[toB.get(p)].end : 0, to = n >= 0 ? B[toB.get(n)].start : a.length;
    const cutFrom = p >= 0 ? A[p].end : 0, cutTo = n >= 0 ? A[n].start : t.length;
    const span = a.slice(from, Math.max(from, to));
    const rep = span.replace(/^[\s\p{P}]+|[\s\p{P}]+$/gu, '');
    const stop = (span.match(/([，,。！？!?；;])[\s\p{P}]*$/u) || [])[1] || '';
    if (/[A-Za-z]{3,}/.test(rep) && !/\p{Script=Han}/u.test(rep)) { res.kept++; continue; }     // other foreign words
    const repHan = (rep.match(HAN) || []).length;
    if (repHan > r.words.length * 2.5 + 6) { res.kept++; continue; }                             // alignment off
    // Whisper's own words between the anchors and the run stay out of it when they are its
    // punctuation only; otherwise they go with the run (the engines disagreed there too).
    const lead = t.slice(cutFrom, r.start), trail = t.slice(r.end, cutTo);
    let before = t.slice(0, /[\p{L}\p{N}]/u.test(lead) ? cutFrom : r.start), after = t.slice(/[\p{L}\p{N}]/u.test(trail) ? cutTo : r.end);
    if (!rep) {
      // Nothing heard there: the run goes with one of the separators around it.
      before = before.replace(/\s+$/u, '');
      if (/[，,、。！？!?]$/u.test(before) || !before) after = after.replace(/^\s*[，,、。．.！？!?]?\s*/u, '');
      else after = after.replace(/^\s+/u, '');
      res.dropped++;
    } else {
      before = before.replace(/\s+$/u, ''); after = after.replace(/^\s+/u, '');
      // The second engine's punctuation after its words, when Whisper's text has none there.
      after = rep + (stop && after && !/^[\p{P}]/u.test(after) ? stop : '') + after;
      res.replaced++;
    }
    t = before + after;
  }
  res.text = t;
  return res;
}
