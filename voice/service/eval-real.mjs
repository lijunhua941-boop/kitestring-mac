// The real test set (build 64): recordings paired with the text the user actually sent. On only
// when `<data>/eval-real/` exists (this Mac); nothing is kept anywhere else. Each whole-recording
// dictation is held in `<data>/recent-audio/` for at most a day (newest 60); when its feedback
// arrives, the recording and the sent text move to `eval-real/` (newest 500 kept). The test set
// is read by eval/ruler.mjs. Local files only, never uploaded.
import fs from 'node:fs';
import path from 'node:path';

const HOLD_MS = 24 * 60 * 60 * 1000, HOLD_MAX = 60, KEEP_MAX = 500;

export function createEvalReal(dataDir) {
  const realDir = path.join(dataDir, 'eval-real'), holdDir = path.join(dataDir, 'recent-audio');
  const enabled = () => fs.existsSync(realDir);
  const valid = (id) => typeof id === 'string' && /^[a-f0-9-]{36}$/.test(id);
  // Oldest first beyond `max` or `maxAge`, by name stem (an id's audio and json go together).
  const prune = (dir, max, maxAge) => {
    let names;
    try { names = fs.readdirSync(dir).filter((n) => !n.startsWith('.')); } catch { return; }
    const stems = new Map();
    for (const n of names) {
      const stem = n.split('.')[0];
      try { const t = fs.statSync(path.join(dir, n)).mtimeMs; stems.set(stem, Math.max(stems.get(stem) || 0, t)); } catch {}
    }
    const now = Date.now();
    const sorted = [...stems].sort((a, b) => b[1] - a[1]);
    const drop = new Set(sorted.filter(([, t], i) => i >= max || (maxAge && now - t > maxAge)).map(([s]) => s));
    for (const n of names) if (drop.has(n.split('.')[0])) fs.rmSync(path.join(dir, n), { force: true });
  };
  return {
    enabled,
    hold(id, audio) {
      if (!enabled() || !valid(id) || !audio?.length) return;
      try {
        fs.mkdirSync(holdDir, { recursive: true, mode: 0o700 });
        const file = path.join(holdDir, `${id}.audio`), tmp = `${file}.tmp`;
        fs.writeFileSync(tmp, audio, { mode: 0o600 });
        fs.renameSync(tmp, file);
        prune(holdDir, HOLD_MAX, HOLD_MS);
      } catch {}
    },
    // `row`: the dictation as stored (raw, lang, source, app). Returns whether a pair was kept.
    keep(id, { final, shown, row }) {
      if (!enabled() || !valid(id) || typeof final !== 'string' || !final.trim()) return false;
      const src = path.join(holdDir, `${id}.audio`);
      if (!fs.existsSync(src)) return false;
      try {
        fs.renameSync(src, path.join(realDir, `${id}.audio`));
        const meta = { id, at: new Date().toISOString(), lang: row?.lang || null, source: row?.source || null, app: row?.app || null, raw: row?.raw || null, shown: shown || null, final };
        const file = path.join(realDir, `${id}.json`);
        fs.writeFileSync(`${file}.tmp`, JSON.stringify(meta, null, 1), { mode: 0o600 });
        fs.renameSync(`${file}.tmp`, file);
        prune(realDir, KEEP_MAX, 0);
        return true;
      } catch { return false; }
    },
  };
}
