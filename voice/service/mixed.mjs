// Mixed-language dictation (build 55). Whisper decodes a recording as one language: when the
// speaker switches between Chinese, English and Spanish by sentence, the other language's
// stretches come back missing, translated into the main language, or as the classic subtitle
// hallucination (请不吝点赞…, which cleanText then removes: an empty result). On the synthetic
// code-switch bench (voice/tools/codeswitch_bench.py) 16 of 40 language stretches were lost.
//
// The service decodes once as before; only when that decode shows signs of mixing or loss
// (`suspect`) does it decode each pause-separated stretch on its own, without the Chinese
// instruction prompt, as a language census. The per-stretch result replaces the first one only
// when the census finds two or more languages (or the first decode was empty); otherwise the
// first decode stands, unchanged. Pure functions here; the Whisper calls live in proxy.mjs.

import { joinText } from './text.mjs';

const RATE = 16000;

// PCM samples of a 16 kHz mono s16 WAV (ffmpeg may write a LIST chunk before `data`).
export function wavPcm(wav) {
  let at = 12;
  while (at + 8 <= wav.length) {
    const id = wav.toString('ascii', at, at + 4), size = wav.readUInt32LE(at + 4);
    if (id === 'data') {
      const end = Math.min(wav.length, at + 8 + size);
      return new Int16Array(wav.buffer.slice(wav.byteOffset + at + 8, wav.byteOffset + end - ((end - at - 8) % 2)));
    }
    at += 8 + size + (size % 2);
  }
  return new Int16Array(0);
}

export function wavOf(pcm) {
  const head = Buffer.alloc(44);
  head.write('RIFF', 0); head.writeUInt32LE(36 + pcm.length * 2, 4); head.write('WAVEfmt ', 8);
  head.writeUInt32LE(16, 16); head.writeUInt16LE(1, 20); head.writeUInt16LE(1, 22);
  head.writeUInt32LE(RATE, 24); head.writeUInt32LE(RATE * 2, 28); head.writeUInt16LE(2, 32); head.writeUInt16LE(16, 34);
  head.write('data', 36); head.writeUInt32LE(pcm.length * 2, 40);
  return Buffer.concat([head, Buffer.from(pcm.buffer, pcm.byteOffset, pcm.length * 2)]);
}

export function sliceWav(pcm, startMs, endMs) {
  return wavOf(pcm.subarray(Math.max(0, Math.floor(startMs * RATE / 1000)), Math.min(pcm.length, Math.ceil(endMs * RATE / 1000))));
}

// Speech level of a recording in dBFS: the 90th-percentile 30 ms frame, so pauses and a few
// loud clicks do not decide it. -Infinity for silence. Build 64: a far-away microphone (11-04, a
// Bluetooth earbud on the desk took the input) gave Whisper repetition loops; the client is told.
export function speechLevel(pcm, { frameMs = 30, pct = 0.9 } = {}) {
  const n = Math.round(RATE * frameMs / 1000), frames = Math.floor(pcm.length / n);
  if (!frames) return -Infinity;
  const rms = new Float64Array(frames);
  for (let f = 0; f < frames; f++) { let s = 0; for (let i = f * n; i < (f + 1) * n; i++) s += pcm[i] * pcm[i]; rms[f] = Math.sqrt(s / n); }
  rms.sort();
  const v = rms[Math.min(frames - 1, Math.floor(frames * pct))];
  return v > 0 ? 20 * Math.log10(v / 32768) : -Infinity;
}

// How well the speech stands above the room: speech level (90th-percentile frame) minus the
// noise floor (10th percentile). Measured 11-04 on a real 35 s dictation made far-away (echo,
// room noise, attenuated): 28 dB and 15 dB still recognised; 7 dB gave the same repetition loop
// as the earbud incident, below 5 dB only 「谢谢大家」. Real recordings under 3 s have little floor
// to measure (9 dB on clean one-liners), so only longer ones are judged.
// 2026-11-07: the SNR alone flagged 34 of 59 real recordings of 3 s or more (56%; 59% of the
// phone's in production), all near the mouth: speech at -10 to -18 dBFS that hardly pauses, so
// the 10th-percentile frame is speech too and the SNR reads 4-8 dB. What sets a far microphone
// apart is the level: the ruler's far set is at -52 dBFS (SNR 8-10.4, one missed at 10), real
// recordings never under -33. Quiet now needs both: under 15 dB above the room and under -35 dBFS.
// A quiet but clean Mac microphone (-50 dBFS, the floor far below) stays fine. A hint only.
export const QUIET_SNR_DB = 15, QUIET_DB = -35, QUIET_MIN_MS = 3000;
export function audioQuality(pcm) {
  const db = speechLevel(pcm), floor = speechLevel(pcm, { pct: 0.1 });
  const snr = Number.isFinite(db) ? db - (Number.isFinite(floor) ? floor : -96) : 0;
  const ms = pcm.length * 1000 / RATE;
  return { db: Number.isFinite(db) ? Math.round(db * 10) / 10 : -96, snr: Math.round(snr * 10) / 10, quiet: ms >= QUIET_MIN_MS && snr < QUIET_SNR_DB && db < QUIET_DB };
}

// Speech stretches separated by pauses: 20 ms frames, energy over an adaptive floor (the 10th
// percentile frame, so steady fan noise raises it). Pauses shorter than `minPauseMs` do not
// split; stretches shorter than `minMs` join their neighbour; at most `max` stretches (the
// shortest pauses are closed first). Steady noise leaves no pause: one stretch or none, no census.
export function speechStretches(pcm, { frameMs = 20, minPauseMs = 120, minMs = 1200, max = 8, padMs = 120 } = {}) {
  const n = Math.round(RATE * frameMs / 1000), frames = Math.floor(pcm.length / n);
  if (!frames) return [];
  const rms = new Float64Array(frames);
  for (let f = 0; f < frames; f++) {
    let s = 0;
    for (let i = f * n; i < (f + 1) * n; i++) s += pcm[i] * pcm[i];
    rms[f] = Math.sqrt(s / n);
  }
  const sorted = [...rms].sort((a, b) => a - b);
  const floor = sorted[Math.floor(frames / 10)], peak = sorted[Math.floor(frames * 0.95)];
  const threshold = Math.max(floor * 3, floor + (peak - floor) * 0.08, 150);
  let spans = [];
  let cur = null;
  for (let f = 0; f < frames; f++) {
    if (rms[f] <= threshold) continue;
    const t = f * frameMs;
    if (cur && t - cur.end < minPauseMs) cur.end = t + frameMs;
    else { if (cur) spans.push(cur); cur = { start: t, end: t + frameMs }; }
  }
  if (cur) spans.push(cur);
  spans = spans.filter((s) => s.end - s.start >= 100);
  const merge = (i) => { spans[i] = { start: spans[i].start, end: spans[i + 1].end }; spans.splice(i + 1, 1); };
  // Too-short stretches join the neighbour across the shorter pause.
  for (let i = 0; i < spans.length && spans.length > 1;) {
    if (spans[i].end - spans[i].start >= minMs) { i++; continue; }
    const left = i > 0 ? spans[i].start - spans[i - 1].end : Infinity, right = i < spans.length - 1 ? spans[i + 1].start - spans[i].end : Infinity;
    if (left <= right) { merge(i - 1); i = Math.max(0, i - 1); } else merge(i);
  }
  while (spans.length > max) {
    let best = 0;
    for (let i = 1; i < spans.length - 1; i++) if (spans[i + 1].start - spans[i].end < spans[best + 1].start - spans[best].end) best = i;
    merge(best);
  }
  const total = pcm.length * 1000 / RATE;
  return spans.map((s) => ({ start: Math.max(0, s.start - padMs), end: Math.min(total, s.end + padMs) }));
}

// A pause inside the first `overlapMs` of a decode slice (the audio re-sent in front of a committed
// point so the decoder has context): the quietest 160 ms between `minMs` from the slice start and
// `keepMs` before the committed point, if it is quiet against the loud frames of that stretch (a
// tenth of the 95th-percentile frame: a fricative or a quiet speaker's words are not; a stop
// closure is shorter than 160 ms). A slice that starts mid-word makes Whisper hear a few wrong
// characters first (还没有收到确认 → 你还要确认, replayed live rounds, build 58) and the sentence end
// is then kept twice; started at a pause it re-decodes the overlap as it was committed. The
// committed point keeps at least `keepMs` of audio in front of it (Whisper's segment ends run late
// at times). Returns the cut position in ms, or 0 for none.
export function pauseIn(pcm, overlapMs, { minMs = 300, keepMs = 1000, frameMs = 20, spanMs = 160 } = {}) {
  const n = Math.round(RATE * frameMs / 1000), span = Math.round(spanMs / frameMs);
  const last = Math.min(Math.floor(pcm.length / n), Math.floor(overlapMs / frameMs));
  const lo = Math.floor(minMs / frameMs), hi = Math.min(last, Math.floor((overlapMs - keepMs) / frameMs)) - span;
  if (hi < lo) return 0;
  const rms = new Float64Array(last);
  for (let f = 0; f < last; f++) { let s = 0; for (let i = f * n; i < (f + 1) * n; i++) s += pcm[i] * pcm[i]; rms[f] = Math.sqrt(s / n); }
  const sorted = [...rms].sort((a, b) => a - b), peak = sorted[Math.floor((last - 1) * 0.95)];
  const threshold = Math.max(peak * 0.1, 40);
  let best = -1, bestE = Infinity;
  for (let f = lo; f <= hi; f++) {
    let e = 0;
    for (let k = 0; k < span; k++) e = Math.max(e, rms[f + k]);
    if (e < bestE) { bestE = e; best = f; }
  }
  if (best < 0 || bestE > threshold) return 0;
  return (best + Math.floor(span / 2)) * frameMs;
}

// Content units, as the bench scores them: a Han character, a Latin word, a digit run.
export function contentUnits(text) {
  return (String(text || '').match(/[㐀-鿿]|[0-9]+|[\p{Script=Latin}\p{M}']+/gu) || []).length;
}

// Roughly how long the text takes to say: a Han character ~0.22 s, a Latin word ~0.36 s, a
// number ~0.4 s. Compares decodes across scripts (a Spanish stretch translated into Chinese has
// more units than the same stretch in Spanish words, not more speech).
export function spokenSeconds(text) {
  const t = String(text || '');
  return (t.match(/[\u3400-\u9fff]/g) || []).length * 0.22 + (t.match(/[\p{Script=Latin}\p{M}']+/gu) || []).length * 0.36 + (t.match(/[0-9]+/g) || []).length * 0.4;
}

// Slowest plausible dictation rate, units per second of speech (TTS and the user's recordings run
// 2–3× faster): below it the decode probably skipped a stretch.
const MIN_RATE = { zh: 1.6, auto: 1.6, en: 0.9, es: 0.9 };

// Signs that the first decode lost or mistranslated part of a mixed recording.
export function suspectMixed({ text, detectedP, speechMs, lang }) {
  if (!String(text || '').trim()) return speechMs >= 600 ? 'empty' : null;
  if (Number.isFinite(detectedP) && detectedP < 0.95) return 'uncertain';
  if (speechMs >= 4000 && contentUnits(text) / (speechMs / 1000) < (MIN_RATE[lang] || 1.6)) return 'short';
  return null;
}

// Speech the first decode has no segment for: stretches minus the segments' time spans, holes of
// at least `minMs` (an English sentence between two Chinese ones that Whisper skipped). Segment
// times are in seconds. `atSegment`: how many of the given segments come before the hole (counted
// in the list as given: a zero-length punctuation segment counts too, or the hole lands inside the
// sentence before it).
export function uncoveredSpeech(stretches, segments, { minMs = 1200, max = 3 } = {}) {
  const spans = (segments || []).map((sg) => [Number(sg.start) * 1000, Number(sg.end) * 1000]).filter(([a, b]) => Number.isFinite(a) && Number.isFinite(b) && b > a).sort((x, y) => x[0] - y[0]);
  const holes = [];
  for (const st of stretches) {
    let at = st.start;
    for (const [a, b] of spans) {
      if (b <= at || a >= st.end) continue;
      if (a - at >= minMs) holes.push({ start: at, end: a });
      at = Math.max(at, b);
    }
    if (st.end - at >= minMs) holes.push({ start: at, end: st.end });
  }
  const list = segments || [];
  return holes.slice(0, max).map((h) => {
    const at = list.findIndex((sg) => !(Number(sg.end) * 1000 <= h.start + 1));
    return { ...h, atSegment: at < 0 ? list.length : at };
  });
}

// Whisper also hides skipped speech inside a segment: the words after the gap get stretched over
// it (网 0.65 s, 络 0.74 s, 断 0.74 s where a character takes 0.1–0.25 s). A run of words each far
// longer than plausible (Han 0.45 s per character, a Latin word 0.9 s; punctuation absorbs pauses
// and is skipped), together `minExcessMs` longer than such words take (0.2 s, 0.4 s), splits its segment at the run's first
// word: segments come back with the split made and the holes between them. Only where a segment's
// words spell exactly its text (otherwise the split point is unknown).
export function splitAtSmears(segments, { minExcessMs = 1000 } = {}) {
  const out = [], holes = [];
  // [longest plausible, typical] seconds for a word; the excess is counted over the typical length.
  const span = (w) => { const han = (w.match(/[\u3400-\u9fff]/g) || []).length; return han ? [han * 0.45, han * 0.2] : /[\p{L}\p{N}]/u.test(w) ? [0.9, 0.4] : null; };
  for (const sg of segments || []) {
    const words = Array.isArray(sg.words) ? sg.words : [];
    const spelled = words.map((w) => String(w.word ?? '')).join('');
    let cut = -1, hole = null;
    if (words.length > 1 && spelled.trim() === String(sg.text ?? '').trim()) {
      for (let i = 1; i < words.length && cut < 0; i++) {
        if (!span(String(words[i].word ?? ''))) continue; // a run starts at a word, not punctuation
        let j = i, excess = 0;
        while (j < words.length) {
          const w = String(words[j].word ?? ''), d = Number(words[j].end) - Number(words[j].start), lim = span(w);
          if (!lim) { j++; continue; }
          if (!(d > lim[0])) break;
          excess += d - lim[1]; j++;
        }
        // The hole starts where the word before the run ended (the run began smearing there).
        if (j > i && excess * 1000 >= minExcessMs) { cut = i; hole = { start: Number(words[i - 1].end) * 1000, end: Number(words[j - 1].end) * 1000 }; }
      }
    }
    if (cut < 0) { out.push(sg); continue; }
    out.push({ ...sg, end: Number(words[cut].start), text: words.slice(0, cut).map((w) => w.word).join(''), words: words.slice(0, cut) });
    holes.push({ ...hole, atSegment: out.length });
    out.push({ ...sg, start: Number(words[cut].start), text: words.slice(cut).map((w) => w.word).join(''), words: words.slice(cut) });
  }
  return { segments: out, holes };
}

// Build 67: a hole the decode without a prompt calls English or Spanish, between Chinese sentences,
// can be Chinese hesitation: Whisper then writes a fluent English translation of it (这个……这个……
// → "I don't know about that.", the last seconds of a dictation → "All right, here we go.", the user's
// real recordings 11-07). Whisper's own signs do not tell it from real English: detected English at
// p 0.50-0.95 (real English holes of the code-switch bench 0.62-1.00), and a Chinese decode of the
// same audio likelier in two of three (as in one of three real English holes). The second engine
// (Qwen3-ASR) transcribes and does not translate: on those holes it heard 那个，这个 and 呃; on the
// bench's real English holes the English words, or under babble Chinese words, never hesitation.
// Whether its text is nothing but hesitation sounds (or nothing).
const HESITATION = /^(?:嗯|呃|额|啊|哦|噢|喔|唉|哎|诶|欸|嗯哼|那个|这个|那|这|就是|然后|um|uh|uhm|erm|er|hmm|mm|eh)+$/u;
export function onlyHesitation(text) {
  return HESITATION.test(String(text ?? '').toLowerCase().replace(/[\s\p{P}\p{S}]+/gu, '') || '嗯');
}

// Timestamps past the end of the audio (one segment 0–30 s for a 7 s clip): Whisper lost track
// of where it was, and what it skipped cannot be located.
export function impossibleTiming(segments, audioMs) {
  return (segments || []).some((sg) => Number(sg.end) * 1000 > audioMs + 1500);
}

// Whisper splits segments inside a word (Necesitamos 40 ca|jas, no 14.) and its text joins
// segments with newlines, which become spaces ("ca jas"). A segment that starts with a lowercase
// Latin letter or closing punctuation, without the leading space Whisper gives a new word,
// continues the previous one.
export function mergeWordSplits(segments) {
  const out = [];
  for (const sg of segments || []) {
    const text = String(sg?.text ?? ''), prev = out[out.length - 1];
    if (prev && /[\p{Script=Latin}\p{M}0-9]$/u.test(prev.text) && /^(?:(?=\p{Script=Latin})\p{Ll}|[,.;:!?%)\]}»”’])/u.test(text)) {
      prev.text += text; prev.end = sg.end;
      if (Array.isArray(sg.words)) prev.words = [...(prev.words || []), ...sg.words];
    } else out.push({ ...sg, text });
  }
  return out;
}

// Group consecutive stretches of the same census language (each decoded once more together).
export function languageRuns(census) {
  const runs = [];
  for (const c of census) {
    const last = runs[runs.length - 1];
    if (last && last.lang === c.lang) { last.end = c.end; last.items.push(c); }
    else runs.push({ lang: c.lang, start: c.start, end: c.end, items: [c] });
  }
  return runs;
}

// A phrase of four or more letters/digits said twice in a row (不是13箱不是13箱): Whisper looping.
export function repeats(text) {
  return /(\p{L}[\p{L}\p{N}]{3,}?)\1/u.test(String(text || '').replace(/[^\p{L}\p{N}]/gu, ''));
}

// Pieces in different languages: Whisper's own output puts a space between Han and Latin text
// (确认地址 We need), none after Chinese punctuation (确认地址。We need).
export function joinPieces(a, b) {
  a = String(a || '').trim(); b = String(b || '').trim();
  if (!a || !b) return a || b;
  const han = /[\u3400-\u9fff]/u;
  const latinEnd = /[\p{Script=Latin}\p{M}0-9.,!?:;%)\]}»”’]$/u, latinStart = /^[\p{Script=Latin}0-9¿¡(\[«“]/u;
  if ((han.test(a.slice(-1)) && latinStart.test(b)) || (latinEnd.test(a) && han.test(b[0]))) return a + ' ' + b;
  return joinText(a, b);
}

// `text` without what it repeats of its neighbours: the end of `before` at its start, the start of
// `after` at its end (a hole decoded with padding hears a little of both). Compared on letters and
// digits, at least two of them.
export function trimOverlap(before, text, after) {
  const key = (t) => [...String(t || '')].map((c, i) => [c, i]).filter(([c]) => /[\p{L}\p{N}]/u.test(c));
  const t = [...String(text || '')];
  const k = key(text), b = key(before).map(([c]) => c.toLowerCase()).join(''), a = key(after).map(([c]) => c.toLowerCase()).join('');
  const chars = k.map(([c]) => c.toLowerCase()).join('');
  let head = 0, tail = 0;
  for (let n = Math.min(chars.length, b.length); n >= 2; n--) if (b.endsWith(chars.slice(0, n))) { head = n; break; }
  for (let n = Math.min(chars.length - head, a.length); n >= 2; n--) if (a.startsWith(chars.slice(chars.length - n))) { tail = n; break; }
  const from = head ? k[head - 1][1] + 1 : 0, to = tail ? k[k.length - tail][1] : t.length;
  return t.slice(from, to).join('').replace(/^[\s,，、.。;；:：!！?？]+/u, '').trim();
}

// The first decode already has what each census stretch heard: at least `cover` of every piece's
// content units (Han characters, words without accents, digit runs) are in it, and it is not
// padded beyond the pieces (a stretch said once and translated as well). Then the first decode
// was right in both languages (a dictionary prompt helps it) and the census, decoded without that
// prompt, can only lose words (no quince → Nukinthi, real lexicon, build 56).
// A negation or number a piece has must be in the first decode as often (the first decode can lose
// one too: a "not" the census heard is not given up for a closer match elsewhere).
// Build 58 (independent reviews of build 57): a piece that is null was judged noise and is not
// compared; a piece with no units (Chinese without its prompt can come back empty) proves nothing,
// so the first decode is not kept. Units are drawn from one pool across the pieces (a sentence
// heard twice must be there twice). Numbers are compared by value, whatever their spelling (15,
// 十五, fifteen, quince, 3万 and 三万 are the same number; one/una/一 are too common as words to
// count). A half-translated stretch (Keep the 原始 recording) shows as two or more Han characters
// the first decode has over the pieces and a word (not an article) a piece has over it, with no
// more than a slip's worth of Han missed. Negations include sin/ningún/without/neither/nor/nope
// and Traditional 沒/無; a curly apostrophe is an apostrophe (don’t) and quotes are not part of a word.
const NEGATION = /^(?:no|not|never|none|nothing|nobody|nope|neither|nor|cannot|without|\w+n't|nunca|ni|nada|nadie|jamas|tampoco|sin|ningun[oa]?s?|不|没|沒|別|别|未|无|無|非|勿|莫|否)$/u;
const ARTICLE = /^(?:a|an|the|el|la|los|las|un|una|unos|unas|de|del|al|y|e|o|u|to|of|and|lo)$/u;
const HAN = /[㐀-鿿]/u, LATIN = /\p{Script=Latin}/u;
const ZH_DIGIT = { '零': 0, '〇': 0, '一': 1, '二': 2, '两': 2, '三': 3, '四': 4, '五': 5, '六': 6, '七': 7, '八': 8, '九': 9 };
const ZH_UNIT = { '十': 10, '百': 100, '千': 1000, '万': 10000, '亿': 100000000 };
// 二十五 → 25, 十五 → 15, 三万 → 30000, 一百二十 → 120, 两 → 2; a run of digits alone (二零二五) stays digit by digit.
function zhNumber(run) {
  const chars = [...run];
  if (!chars.some((c) => c in ZH_UNIT)) return chars.map((c) => ZH_DIGIT[c]).join('');
  let total = 0, section = 0, num = 0;
  for (const c of chars) {
    if (c in ZH_DIGIT) num = ZH_DIGIT[c];
    else if (c === '万' || c === '亿') { total = (total + section + num) * ZH_UNIT[c]; section = 0; num = 0; }
    else { section += (num || (c === '十' ? 1 : 0)) * ZH_UNIT[c]; num = 0; }
  }
  return String(total + section + num);
}
const EN_NUM = { zero: 0, one: 1, two: 2, three: 3, four: 4, five: 5, six: 6, seven: 7, eight: 8, nine: 9, ten: 10, eleven: 11, twelve: 12, thirteen: 13, fourteen: 14, fifteen: 15, sixteen: 16, seventeen: 17, eighteen: 18, nineteen: 19, twenty: 20, thirty: 30, forty: 40, fifty: 50, sixty: 60, seventy: 70, eighty: 80, ninety: 90 };
const ES_NUM = { cero: 0, un: 1, uno: 1, una: 1, dos: 2, tres: 3, cuatro: 4, cinco: 5, seis: 6, siete: 7, ocho: 8, nueve: 9, diez: 10, once: 11, doce: 12, trece: 13, catorce: 14, quince: 15, dieciseis: 16, diecisiete: 17, dieciocho: 18, diecinueve: 19, veinte: 20, treinta: 30, cuarenta: 40, cincuenta: 50, sesenta: 60, setenta: 70, ochenta: 80, noventa: 90, cien: 100, ciento: 100 };
const ES_HUNDREDS = { dos: 200, tres: 300, cuatro: 400, quin: 500, seis: 600, sete: 700, ocho: 800, nove: 900 };
const MULT = { hundred: 100, hundreds: 100, thousand: 1000, thousands: 1000, million: 1000000, millions: 1000000, mil: 1000, millon: 1000000, millones: 1000000 };
function wordValue(w) {
  if (w in EN_NUM) return EN_NUM[w];
  if (w in ES_NUM) return ES_NUM[w];
  const v = w.match(/^veinti(\p{L}+)$/u); if (v && v[1] in ES_NUM && ES_NUM[v[1]] < 10) return 20 + ES_NUM[v[1]];
  if (/^quinient[oa]s$/u.test(w)) return 500;
  const h = w.match(/^(dos|tres|cuatro|seis|sete|ocho|nove)cient[oa]s$/u); if (h) return ES_HUNDREDS[h[1]];
  return null;
}
// A run of number words (twenty five, cuarenta y cinco, one hundred and five, dos mil) as one value.
function wordsValue(words) {
  let total = 0, current = 0;
  for (const w of words) {
    if (w === 'y' || w === 'and') continue;
    if (w in MULT) { const m = MULT[w]; if (m >= 1000) { total += (current || 1) * m; current = 0; } else current = (current || 1) * m; }
    else current += wordValue(w);
  }
  return String(total + current);
}
const isNumberWord = (w) => wordValue(w) != null || w in MULT;
// Whether a text spells a number in words: a run of two or more Chinese numerals, or a number word
// worth 2 or more (not one/un/una/uno/一, which are words first).
const spellsNumbers = (t) => {
  const raw = String(t || '').normalize('NFKC').normalize('NFD').replace(/\p{M}/gu, '').toLowerCase();
  if (/[零〇一二三四五六七八九十百千万亿两]{2,}/u.test(raw)) return true;
  return (raw.match(/[\p{Script=Latin}]+/gu) || []).some((w) => { const v = wordValue(w); return (v != null && v >= 2) || w in MULT; });
};
// Content units: a Han character, a digit run, a Latin word; accents, case, full-width forms and
// curly apostrophes folded, quotes around a word dropped, every number as digits.
const units = (t) => {
  const raw = String(t || '').normalize('NFKC').normalize('NFD').replace(/\p{M}/gu, '').toLowerCase().replace(/[’‘]/g, "'").replace(/(\d),(\d{3})(?!\d)/g, '$1$2');
  const toks = (raw.match(/[零〇一二三四五六七八九十百千万亿两]+|[㐀-鿿]|[0-9]+|[\p{Script=Latin}']+/gu) || []).map((u) => u.replace(/^'+|'+$/g, '')).filter(Boolean);
  const out = [];
  for (let i = 0; i < toks.length; i++) {
    const u = toks[i];
    if (/^[零〇一二三四五六七八九十百千万亿两]+$/u.test(u)) { out.push(zhNumber(u)); continue; }
    if (/^[0-9]+$/.test(u) && /^[万亿千百]+$/u.test(toks[i + 1] || '')) { out.push(String(Number(u) * [...toks[i + 1]].reduce((n, c) => n * ZH_UNIT[c], 1))); i++; continue; }
    if (isNumberWord(u)) {
      let j = i + 1;
      while (j < toks.length && (isNumberWord(toks[j]) || ((toks[j] === 'y' || toks[j] === 'and') && isNumberWord(toks[j + 1] || '')))) j++;
      out.push(wordsValue(toks.slice(i, j))); i = j - 1; continue;
    }
    out.push(u);
  }
  return out;
};
const critical = (u) => NEGATION.test(u) || (/^[0-9]+$/.test(u) && Number(u) >= 2);
export function firstHasCensus(first, pieces, { cover = 0.7, extra = 1.15 } = {}) {
  const heard = pieces.filter((p) => p != null).map(units);
  if (!heard.length || heard.some((p) => !p.length)) return false;
  // A first decode that spells a number in words (二十五, cuarenta, forty) where a piece has digits is
  // one the prompt did not reach (数量是二十五香 against the census's 数量是25箱, acceptance corpus under
  // auto; Necesitamos cuarenta caras against 40 cajas, dev set with the production lexicon, build 58):
  // the decode with the prompt writes digits and the right words, so not kept. One/una/一 are words.
  if (spellsNumbers(first) && pieces.some((p) => p != null && /[0-9０-９]/u.test(String(p)))) return false;
  const mine = units(first);
  if (mine.length > extra * heard.reduce((n, p) => n + p.length, 0)) return false;
  const pool = new Map();
  for (const u of mine) pool.set(u, (pool.get(u) || 0) + 1);
  const must = new Map();
  for (const u of heard.flat()) if (critical(u)) must.set(u, (must.get(u) || 0) + 1);
  if ([...must].some(([u, n]) => (pool.get(u) || 0) < n)) return false;
  const missed = [];
  for (const p of heard) {
    let found = 0;
    for (const u of p) { const n = pool.get(u) || 0; if (n) { pool.set(u, n - 1); found++; } else missed.push(u); }
    if (found < cover * p.length) return false;
  }
  const left = [...pool].filter(([, n]) => n > 0).map(([u]) => u);
  const han = (list) => list.filter((u) => HAN.test(u)), words = (list) => list.filter((u) => LATIN.test(u) && !ARTICLE.test(u));
  const lh = han(left), lw = words(left), mh = han(missed), mw = words(missed);
  if ((lh.length >= 2 && mw.length >= 1 && mh.length <= lh.length / 2) || (lw.length >= 2 && mh.length >= 1 && mw.length <= lw.length / 2)) return false;
  return true;
}

// Finding 4: a decode without the instruction prompt hears words in noise and pauses ("Thank you.",
// "谢谢观看", "Gracias."), the stock phrases of Whisper's training subtitles. Such a decode, or one
// whose every segment Whisper itself rates as no speech (no_speech_prob > 0.6 with avg_logprob
// below -1, its own skip rule), is not speech to insert.
const STOCK = /^(?:thank you(?: (?:very|so) much)?(?: for (?:watching|listening))?|thanks(?: for watching)?|bye(?: bye)?|you|okay|ok|gracias(?: por ver)?|subt[ií]tulos.*|amara\.org.*|谢谢(?:观看|收看|大家|你|您)?|字幕.*|请不吝.*|(?:感谢|欢迎)(?:观看|收看|订阅).*)$/iu;
export function hallucinated(data) {
  const text = String(data?.text || '').replace(/[\s\p{P}]+/gu, ' ').trim();
  if (!text) return false;
  if (STOCK.test(text)) return true;
  const segs = Array.isArray(data?.segments) ? data.segments : [];
  return segs.length > 0 && segs.every((sg) => Number(sg.no_speech_prob) > 0.6 && Number(sg.avg_logprob) < -1);
}
