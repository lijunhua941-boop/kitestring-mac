import { createRequire } from 'node:module';
import OpenCC from 'opencc-js';
const require = createRequire(import.meta.url);

// Traditional -> Simplified, so 佩雷斯農業 matches 佩雷斯农业.
let toSimplified = (s) => s;
try { const t2s = OpenCC.Converter({ from: 't', to: 'cn' }), tw2s = OpenCC.Converter({ from: 'tw', to: 'cn' }); toSimplified = (s) => tw2s(t2s(s)); } catch {}

// Compare names case-, width-, accent-, punctuation- and script-insensitively:
// "Agricola Perez" matches "Agrícola Pérez".
const cache = new Map();
export function normName(s) {
  s = String(s ?? '');
  const hit = cache.get(s);
  if (hit !== undefined) return hit;
  const out = toSimplified(s.normalize('NFKD').replace(/\p{M}/gu, '').normalize('NFKC')).toLowerCase().replace(/[\p{P}\p{S}\p{Z}\s]/gu, '');
  if (s.length <= 200) { if (cache.size > 5000) cache.clear(); cache.set(s, out); }
  return out;
}

// The restricted-customer registry decides what may leave the Mac.
//  - restricted(text): text mentions a registered name/alias (only meaningful when ready);
//  - shareable(text):  registry loaded AND no restricted name in text. A missing or
//    malformed registry makes nothing shareable (fail closed per request) but is
//    never persisted anywhere: callers compute eligibility at read time.
// `entries` undefined: read the registry from `file`; no `file` means the installation has none
// (the public package, docs/DECISIONS.md 5.19): ready, `registry` false, and only `extra` is
// restricted. A caller that needs a real registry (lexicon/build_brief.mjs) checks `registry`.
export function createPrivacyFilter(entries, { extra = [], file = '' } = {}) {
  let ready = true, registry = true;
  if (entries === undefined && !file) { entries = []; registry = false; }
  else if (entries === undefined) {
    try { entries = require(file).RESTRICTED_CUSTOMER_IDENTITIES; }
    catch { entries = []; ready = false; }
  }
  if (!Array.isArray(entries)) { entries = []; ready = false; }
  if (registry && (!entries.length || entries.some(r => !r || typeof r !== 'object' || (r.aliases != null && !Array.isArray(r.aliases))))) { entries = []; ready = false; }
  const terms = [...new Set(entries.flatMap(r => [r.name, r.canonical_name, ...(r.aliases || [])]).filter(Boolean).map(normName).filter(Boolean))];
  if (registry && !terms.length) ready = false;
  // Contacts of restricted customers (brief.json `adjacent`) are kept local too.
  for (const t of extra) { const n = normName(t); if (n.length >= 4 && !terms.includes(n)) terms.push(n); }
  const restricted = (text) => { const n = normName(text); return terms.some(t => n.includes(t)); };
  return {
    ready,
    registry,
    restricted: (text) => ready && restricted(text),
    shareable: (text) => ready && !restricted(text),
  };
}
