// Business background for the polish model (lexicon/brief.json, built nightly by
// lexicon/build_brief.mjs from optional local sources). `always` goes into the system prompt;
// topic packs are picked per dictation by trigger words and sent as <background>.
// Lines are re-checked against the restricted registry at load time, so a stale
// file can never send a name that has since become restricted.
import fs from 'node:fs';
import { normName } from './privacy.mjs';

export function readBriefFile(file) {
  try { return JSON.parse(fs.readFileSync(file, 'utf8')); } catch { return null; }
}

export function createBrief(data, privacy) {
  const ok = (line) => privacy.shareable(line);
  const keep = (text) => String(text || '').split('\n').filter((l) => l.trim() && ok(l)).join('\n');
  const always = data ? keep(data.always) : '';
  const packs = (data?.packs || []).map((p) => ({
    id: String(p.id), title: String(p.title || p.id), text: keep(p.text),
    triggers: (p.triggers || []).map(String).filter(Boolean).map((t) => ({ raw: t, norm: normName(t), latin: /^[\p{Script=Latin}\d\s.-]+$/u.test(t) })),
  })).filter((p) => p.text && p.triggers.length);

  // Score = distinct triggers present; long triggers (4+ chars) count double.
  // Latin triggers must match on word boundaries (WF must not match "workflow").
  function select(text, { max = 2, minScore = 2 } = {}) {
    if (!packs.length || !text) return [];
    const norm = normName(text);
    const lower = String(text).normalize('NFKD').replace(/\p{M}/gu, '').toLowerCase();
    const scored = packs.map((p) => {
      let score = 0;
      for (const t of p.triggers) {
        const hit = t.latin
          ? new RegExp(`(^|[^a-z0-9])${t.raw.normalize('NFKD').replace(/\p{M}/gu, '').toLowerCase().replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}(?![a-z0-9])`).test(lower)
          : t.norm && norm.includes(t.norm);
        if (hit) score += t.raw.length >= 4 ? 2 : 1;
      }
      return { p, score };
    }).filter((x) => x.score >= minScore).sort((a, b) => b.score - a.score);
    return scored.slice(0, max).map((x) => x.p);
  }

  return { always, packs, select, sha: data?.sha || '', adjacent: Array.isArray(data?.adjacent) ? data.adjacent.map(String) : [] };
}
