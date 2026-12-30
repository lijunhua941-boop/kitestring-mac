// Recognition hints for the cleanup model, all computed locally:
//  - uncertain spans: words Whisper itself was unsure about (low token prob);
//  - phonetic candidates: dictionary terms whose pinyin matches a stretch of
//    the transcript (江苏到远 ~ 江苏道远), found by retrieval instead of
//    dumping the whole dictionary into the prompt;
//  - exact-pinyin fixes for long terms, applied deterministically (they also
//    cover restricted customer names, which never go to the cloud).
import { pinyin } from 'pinyin-pro';

const CJK = /[㐀-鿿]/;

// Fuzzy-sound normalisation for regional Chinese accents and ASR
// confusions: zh/z, ch/c, sh/s, n/l, -ng/-n, f/h.
export function normSyl(s) {
  return s.replace(/^zh/, 'z').replace(/^ch/, 'c').replace(/^sh/, 's').replace(/^l/, 'n').replace(/^h(?=u)/, 'f')
    .replace(/ang$/, 'an').replace(/eng$/, 'en').replace(/ing$/, 'in').replace(/ong$/, 'on');
}

const sylls = (text) => pinyin(text, { toneType: 'none', type: 'array', nonZh: 'removed', v: true });

// ---- uncertain spans from whisper verbose_json words ----
export function uncertainSpans(segments, { threshold = 0.45, max = 12 } = {}) {
  const spans = [];
  for (const sg of segments || []) {
    let cur = '';
    for (const w of sg.words || []) {
      const word = String(w.word || '');
      if (!word.trim() || /^\[.*\]$/.test(word.trim())) continue;
      if (typeof w.probability === 'number' && w.probability < threshold) cur += word;
      else if (cur) { spans.push(cur.trim()); cur = ''; }
    }
    if (cur) spans.push(cur.trim());
  }
  return [...new Set(spans.filter((s) => s && /[\p{L}\p{N}]/u.test(s)))].slice(0, max);
}

// ---- phonetic index over dictionary terms ----
export class PhoneticIndex {
  constructor(entries) {
    // entries: [{ term, shareable, weight }] ; also accepts alias → term pairs
    this.items = [];
    for (const e of entries) {
      const src = e.alias || e.term;
      if (!CJK.test(src)) continue;
      const cjk = src.replace(/[^㐀-鿿]/g, '');
      if (cjk.length < 2 || cjk.length > 8) continue;
      const py = sylls(cjk);
      if (py.length !== cjk.length) continue;
      this.items.push({ term: e.term, src: cjk, py, norm: py.map(normSyl), shareable: !!e.shareable, weight: e.weight || 1, noFix: !!e.noFix });
    }
  }

  // Scan CJK runs of `text`; returns { fixes: [{from,to}], candidates: [{heard, pinyin, term}] }
  // Fixes are applied locally and may target restricted (local-only) names;
  // candidates go to the cloud model and therefore only name shareable terms.
  scan(text, { maxCandidates = 15 } = {}) {
    const fixes = new Map(), candidates = [];
    const runs = String(text).match(/[㐀-鿿]+/g) || [];
    const seen = new Set(), ambiguous = new Set();
    for (const run of runs) {
      const py = sylls(run);
      if (py.length !== run.length) continue;
      const norm = py.map(normSyl);
      for (const it of this.items) {
        const L = it.src.length;
        for (let i = 0; i + L <= run.length; i++) {
          const heard = run.slice(i, i + L);
          // A transliteration alias heard exactly is the strongest hint there is:
          // offer it (as a candidate only); a native term heard exactly needs nothing.
          if (heard === it.term || (heard === it.src && !it.noFix)) continue;
          let exact = 0, fuzzy = 0, miss = 0;
          for (let k = 0; k < L; k++) {
            if (py[i + k] === it.py[k]) exact++;
            else if (norm[i + k] === it.norm[k]) fuzzy++;
            else miss++;
          }
          const key = heard + '→' + it.term;
          if (seen.has(key)) continue;
          // Same pinyin for a 3+ char term: near-certain, fix locally, unless
          // two different terms sound exactly the same (then leave it alone).
          // Transliteration aliases of foreign terms (noFix) are only ever candidates:
          // a real Chinese phrase can sound the same.
          if (miss === 0 && fuzzy === 0 && L >= 3 && !it.noFix) {
            seen.add(key);
            const prev = fixes.get(heard);
            if (prev && prev !== it.term) ambiguous.add(heard);
            else fixes.set(heard, it.term);
            if (!it.shareable) continue;
          }
          // Otherwise a candidate for the model (shareable terms only); short
          // terms must match on sound, longer ones may miss one syllable.
          const ok = miss === 0 ? (L >= 2) : (miss === 1 && L >= 4 && exact >= L - 2);
          if (ok && it.shareable) {
            seen.add(key);
            candidates.push({ heard, pinyin: py.slice(i, i + L).join(' '), term: it.term, score: miss * 2 + fuzzy - it.weight * 0.1 });
          }
        }
      }
    }
    candidates.sort((a, b) => a.score - b.score);
    const fixList = [...fixes].filter(([from]) => !ambiguous.has(from)).map(([from, to]) => ({ from, to }));
    const fixed = new Set(fixList.map((f) => f.from));
    return {
      fixes: fixList,
      candidates: candidates.filter((c) => !fixed.has(c.heard)).slice(0, maxCandidates).map(({ score, ...c }) => c),
    };
  }
}

export function applyFixes(text, fixes) {
  let out = text;
  // Text already reading as the target is left alone: 厄瓜多 → 厄瓜多尔 must not
  // turn an existing 厄瓜多尔 into 厄瓜多尔尔.
  for (const f of fixes) out = f.to.includes(f.from)
    ? out.split(f.to).map((part) => part.split(f.from).join(f.to)).join(f.to)
    : out.split(f.from).join(f.to);
  return out;
}
