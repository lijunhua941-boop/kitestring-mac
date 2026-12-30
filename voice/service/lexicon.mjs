// Personal vocabulary for dictation: terms mined from optional local sources, corrections
// learned from the user's own edits, and a log of dictations.
//
//   terms        what Whisper is nudged toward (prompt) and the cleanup model may see
//                (only rows with local_only = 0 ever leave the Mac)
//   corrections  "wrong -> right" pairs extracted from edits; applied locally by plain
//                string replacement once seen twice (status 'active')
//   dictations   raw / polished / final text per dictation (and the recognition hints its polish
//                check needs), kept 90 days, local only

import { DatabaseSync } from 'node:sqlite';
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { createPrivacyFilter } from './privacy.mjs';
import { pinyin } from 'pinyin-pro';
import { normSyl } from './hints.mjs';
import { appKind } from './text.mjs';

const ACTIVATE_AFTER = 2;
const RETENTION_DAYS = 90;
// whisper.cpp keeps only the last ~223 prompt tokens. The estimate below was
// calibrated against Whisper's multilingual tokenizer on the real term list and
// over-counts (2026-10-05: estimate <=200 -> real 151-173 tokens, 30-36 terms),
// so the real prompt stays under ~200 tokens, base sentence included.
const WHISPER_TOKEN_BUDGET = 200;
// Of which, at most this much for the previously recognised text (about 30 Chinese characters).
const PREVIOUS_TOKEN_BUDGET = 48;
// The end of `text` that fits `budget` tokens, starting after a punctuation mark when one is
// near the cut so the prompt does not begin mid-word. Whitespace and newlines collapse to spaces.
export function previousTail(text, budget) {
  const s = String(text || '').replace(/\s+/g, ' ').trim();
  if (!s || budget <= 0) return '';
  const chars = [...s];
  let start = chars.length, used = 0;
  while (start > 0) {
    const c = tokens(chars[start - 1]);
    if (used + c > budget) break;
    used += c; start--;
  }
  if (start === 0) return s;
  const kept = chars.slice(start);
  // Prefer starting right after a sentence or clause break inside the first third.
  const cut = kept.findIndex((c, i) => i < kept.length / 3 && /[。！？；，、.!?;,]/.test(c));
  return (cut >= 0 ? kept.slice(cut + 1) : kept).join('').trim();
}

// `learn` (optional) switches parts of the learning policy off, for the replay's comparison
// with the policy before 2026-11-07: { distinctDays, reverts, breaker } (all on by default).
// `ladder` (optional): the cold-start ladder's settings (config.mjs learn*).
export const LADDER_DEFAULTS = { retrieval: false, retrievalMinFinals: 30, rules: false, blacklist: true, rulesMinFinals: 100 };
export function openLexicon(file, { privacy = createPrivacyFilter(), learn = {}, ladder = {} } = {}) {
  fs.mkdirSync(path.dirname(file), { recursive: true, mode: 0o700 });
  const db = new DatabaseSync(file);
  db.exec(`
    PRAGMA journal_mode = WAL;
    CREATE TABLE IF NOT EXISTS terms (
      id INTEGER PRIMARY KEY,
      term TEXT NOT NULL UNIQUE COLLATE NOCASE,
      category TEXT NOT NULL DEFAULT 'other',
      lang TEXT NOT NULL DEFAULT 'mixed',
      variants TEXT NOT NULL DEFAULT '[]',
      weight INTEGER NOT NULL DEFAULT 1,
      local_only INTEGER NOT NULL DEFAULT 1,
      enabled INTEGER NOT NULL DEFAULT 1,
      source TEXT NOT NULL DEFAULT 'user',
      user_edited INTEGER NOT NULL DEFAULT 0,
      hits INTEGER NOT NULL DEFAULT 0,
      last_hit INTEGER,
      updated_at INTEGER NOT NULL
    );
    CREATE TABLE IF NOT EXISTS corrections (
      id INTEGER PRIMARY KEY,
      wrong TEXT NOT NULL,
      right TEXT NOT NULL,
      count INTEGER NOT NULL DEFAULT 1,
      status TEXT NOT NULL DEFAULT 'candidate',  -- candidate | active | rejected
      last_seen INTEGER NOT NULL,
      UNIQUE (wrong, right)
    );
    CREATE TABLE IF NOT EXISTS dictations (
      id TEXT PRIMARY KEY,
      created_at INTEGER NOT NULL,
      source TEXT, app TEXT, lang TEXT,
      raw TEXT, inserted TEXT, polished TEXT, final TEXT,
      ms_whisper INTEGER, ms_polish INTEGER
    );
    -- Second-pass edits: what the user asked to change after a polish, and the
    -- generalisable preference (if any) the model distilled from it.
    CREATE TABLE IF NOT EXISTS revisions (
      id INTEGER PRIMARY KEY,
      dictation_id TEXT,
      created_at INTEGER NOT NULL,
      raw TEXT, before TEXT, instruction TEXT NOT NULL, after TEXT NOT NULL,
      rule_id INTEGER
    );
    CREATE TABLE IF NOT EXISTS rules (
      id INTEGER PRIMARY KEY,
      text TEXT NOT NULL,
      status TEXT NOT NULL DEFAULT 'active',  -- active | rejected | replaced
      hits INTEGER NOT NULL DEFAULT 0,
      source TEXT NOT NULL DEFAULT 'revision',
      created_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL
    );
  `);
  const cols = new Set(db.prepare('PRAGMA table_info(revisions)').all().map(r => r.name));
  for (const [name, type] of [['request_id','TEXT'], ['replaces_rule_id','INTEGER'], ['created_rule','INTEGER'], ['undone','INTEGER DEFAULT 0']]) {
    if (!cols.has(name)) db.exec(`ALTER TABLE revisions ADD COLUMN ${name} ${type}`);
  }
  if (!cols.has('translated')) db.exec('ALTER TABLE revisions ADD COLUMN translated INTEGER DEFAULT 0');
  if (!cols.has('kind')) db.exec("ALTER TABLE revisions ADD COLUMN kind TEXT DEFAULT 'revise'");
  // Translations are kept apart from polishes: they must never become polish
  // examples, rules or word-level corrections.
  const dcols = new Set(db.prepare('PRAGMA table_info(dictations)').all().map(r => r.name));
  if (!dcols.has('translated')) db.exec('ALTER TABLE dictations ADD COLUMN translated TEXT');
  if (!dcols.has('translate_to')) db.exec('ALTER TABLE dictations ADD COLUMN translate_to TEXT');
  db.exec('CREATE UNIQUE INDEX IF NOT EXISTS revision_request ON revisions(request_id)');
  migrateLearning(db);
  db.prepare('DELETE FROM dictations WHERE created_at < ?').run(Date.now() - RETENTION_DAYS * 86400e3);
  const lex = new Lexicon(db, privacy, { distinctDays: true, reverts: true, breaker: true, ...learn });
  lex.ladderConfig = { ...LADDER_DEFAULTS, ...ladder };
  lex.backfillSignals();
  return lex;
}

// The learning loop's columns and tables (2026-11-07). Columns are only ever added, with
// defaults, so an existing database opens unchanged; opening it again changes nothing.
//   dictations.shown_client  what the client said was on screen (feedback `shown`)
//   dictations.channel       how the final text was read: app | accessibility | keyboard
//   dictations.evidence      how much that reading counts (keyboard 0.5: short, lossy context)
//   dictations.app_kind      text.mjs appKind of the target app
//   dictations.final_state   sent | unknown (an emptied field: sent, or cleared by hand?)
//   dictations.applied       JSON ids of the corrections that replaced text in this dictation
//   corrections.hits/undone  replacements made / replacements the user turned back
function migrateLearning(db) {
  const add = (table, cols) => {
    const have = new Set(db.prepare(`PRAGMA table_info(${table})`).all().map((r) => r.name));
    for (const [name, type] of cols) if (!have.has(name)) db.exec(`ALTER TABLE ${table} ADD COLUMN ${name} ${type}`);
  };
  add('dictations', [['shown_client', 'TEXT'], ['channel', 'TEXT'], ['evidence', 'REAL'], ['app_kind', 'TEXT'], ['final_state', 'TEXT'], ['applied', 'TEXT'], ['seq', 'INTEGER']]);
  add('corrections', [['hits', 'INTEGER NOT NULL DEFAULT 0'], ['undone', 'INTEGER NOT NULL DEFAULT 0'], ['first_seen', 'INTEGER'], ['last_hit', 'INTEGER'], ['last_seq', 'INTEGER'],
    ['last_day', 'TEXT'], ['days', 'INTEGER NOT NULL DEFAULT 1'], ['manual', 'INTEGER NOT NULL DEFAULT 0']]);
  db.exec('CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT)');
  // One row per learned item applied to a dictation, and whether the user turned it back: the
  // circuit breaker's window (kind A: corrections).
  db.exec(`CREATE TABLE IF NOT EXISTS learn_apps (id INTEGER PRIMARY KEY, kind TEXT NOT NULL, item_id INTEGER NOT NULL,
    dictation_id TEXT, at INTEGER NOT NULL, undone INTEGER NOT NULL DEFAULT 0, UNIQUE (kind, item_id, dictation_id))`);
  // classifySpans() of every final text (90 days, like the dictations): the polish's examples and
  // rules are drawn from B and C; D is only counted.
  db.exec(`CREATE TABLE IF NOT EXISTS edit_signals (id INTEGER PRIMARY KEY, dictation_id TEXT, created_at INTEGER NOT NULL, day TEXT,
    cls TEXT NOT NULL, kind TEXT NOT NULL, app_kind TEXT, lang TEXT, wrong TEXT, right TEXT, tail INTEGER, raw_tail INTEGER, weight REAL)`);
  db.exec('CREATE INDEX IF NOT EXISTS edit_signals_dictation ON edit_signals(dictation_id)');
  add('edit_signals', [['induced', 'INTEGER NOT NULL DEFAULT 0']]);
  // The user's own hallucination blacklist (learning step 7): endings the recogniser produced and
  // the user deleted, cut off the end of whole results once seen twice and replay-checked.
  db.exec(`CREATE TABLE IF NOT EXISTS blacklist (id INTEGER PRIMARY KEY, key TEXT NOT NULL UNIQUE, text TEXT NOT NULL, count REAL NOT NULL DEFAULT 0,
    days INTEGER NOT NULL DEFAULT 1, last_day TEXT, status TEXT NOT NULL DEFAULT 'candidate', hits INTEGER NOT NULL DEFAULT 0, undone INTEGER NOT NULL DEFAULT 0,
    first_seen INTEGER, last_seen INTEGER, last_hit INTEGER, last_seq INTEGER)`);
  add('dictations', [['stripped', 'TEXT']]);
  // The recognition hints the polish check needs (saveHints), so a polish after a restart is judged
  // as the one before it.
  add('dictations', [['hints', 'TEXT']]);
  // Rule induction attempts (learning step 6): which signals, what came out, how its replay went.
  db.exec(`CREATE TABLE IF NOT EXISTS inductions (id INTEGER PRIMARY KEY, at INTEGER NOT NULL, app_kind TEXT, dictations TEXT, rule TEXT,
    rule_id INTEGER, passed INTEGER NOT NULL DEFAULT 0, improved INTEGER, worse INTEGER, flips INTEGER, calls INTEGER)`);
  // Polishes that did not reach the user (2026-11-20): what the engine or the validator said and,
  // for a refused answer, the answer itself. Local only and kept as long as the dictations are, so a
  // rise in failures can be read from what actually happened instead of guessed from log counts.
  db.exec(`CREATE TABLE IF NOT EXISTS polish_failures (id INTEGER PRIMARY KEY, at INTEGER NOT NULL, dictation_id TEXT, engine TEXT,
    kind TEXT NOT NULL, reason TEXT, chars INTEGER, ms INTEGER, source TEXT, output TEXT)`);
  db.exec('UPDATE corrections SET first_seen = last_seen WHERE first_seen IS NULL');
  db.exec("UPDATE corrections SET last_day = date(last_seen / 1000, 'unixepoch', 'localtime') WHERE last_day IS NULL");
  // Decay counts dictations from here on for rows learned before the counter existed.
  db.exec('UPDATE corrections SET last_seq = 0 WHERE last_seq IS NULL');
}

// How a final text was read, and how much it counts. Older clients send no channel: Kite Voice
// (source murmur) is the keyboard, DictationMenu (mac) reads the field through accessibility.
export const CHANNELS = { app: 1, accessibility: 1, keyboard: 0.5 };
export function channelOf(channel, source) {
  if (Object.hasOwn(CHANNELS, channel)) return channel;
  return source === 'murmur' ? 'keyboard' : source === 'mac' ? 'accessibility' : 'app';
}
// The local calendar day of a time (activation counts different days, not 24-hour spans).
export function localDay(ms) {
  const d = new Date(ms);
  return `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}-${String(d.getDate()).padStart(2, '0')}`;
}
const bare = (t) => String(t || '').replace(/[\p{P}\p{S}\s]/gu, '');
// Forgetting (decay): the clock is the dictation count.
const DECAY_DICTATIONS = 300, DECAY_SCORE = 0.2, DECAY_DAYS = 60;
// Rolling window of the circuit breaker, and the share of undone applications that trips it.
export const BREAKER_WINDOW = 50, BREAKER_RATE = 0.05;

// Endings worth blacklisting: 2 to 24 letters or characters, deleted from the end of what the
// recogniser produced.
const BLACKLIST_MIN = 2, BLACKLIST_MAX = 24, BLACKLIST_AFTER = 2;
// Where `key` (bare form) starts at the end of `text`, punctuation and spaces skipped; -1 if not.
function tailStart(text, key) {
  const t = [...text], k = [...key];
  let i = t.length, j = k.length;
  while (i > 0 && j > 0) {
    const c = t[i - 1];
    if (/[\p{P}\p{S}\s]/u.test(c)) { i--; continue; }
    if (c.toLowerCase() !== k[j - 1]) return -1;
    i--; j--;
  }
  return j ? -1 : t.slice(0, i).join('').length;
}

// A correction's match: Latin words only at word edges (as applyCorrections replaces them).
function matcher(s) {
  const escaped = s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
  return new RegExp(/[A-Za-z]/.test(s) ? `(?<![\\p{Script=Latin}\\p{N}])${escaped}(?![\\p{Script=Latin}\\p{N}])` : escaped, 'gu');
}
export const occurrences = (text, s) => (s ? (String(text || '').match(matcher(s)) || []).length : 0);
// The old spelling outside the corrected one (巴沙 inside 巴沙木 is not 巴沙).
const outside = (text, wrong, right) => (right.includes(wrong) ? String(text || '').split(right).reduce((n, p) => n + occurrences(p, wrong), 0) : occurrences(text, wrong));
// Corrections the user turned back: what was shown had the corrected spelling, and the text
// sent has more of the old spelling and less of the corrected one.
export function revertedCorrections(shown, final, corrections) {
  return corrections.filter((c) => occurrences(shown, c.right) > 0
    && outside(final, c.wrong, c.right) > outside(shown, c.wrong, c.right)
    && occurrences(final, c.right) < occurrences(shown, c.right));
}
// A replacement counts for a dictation when it happened this recently before the dictation (or
// its polish) was logged and the text kept the corrected spelling.
const FIRED_WINDOW_MS = 15 * 60e3;

const isCjk = (s) => /[㐀-鿿]/.test(s);

// Common English words (macOS system word list) never get rewritten as names.
let ENGLISH = null;
function englishWord(w) {
  if (!ENGLISH) {
    ENGLISH = new Set();
    try { for (const line of fs.readFileSync('/usr/share/dict/words', 'utf8').split('\n')) if (line) ENGLISH.add(line.toLowerCase()); } catch {}
    for (const w2 of ['email', 'emails', 'app', 'apps', 'ok', 'okay', 'prompt', 'review', 'chatgpt', 'claude', 'openai', 'google']) ENGLISH.add(w2);
  }
  return ENGLISH.has(w);
}
// Consonant skeleton: catches vowel/doubling slips (scapps ~ skaps).
const skeleton = (w) => w.replace(/c(?=[aou])|ck|q/g, 'k').replace(/ph/g, 'f').replace(/[aeiouy]/g, '').replace(/(.)\1+/g, '$1');
function editDistance(a, b) {
  const dp = Array.from({ length: b.length + 1 }, (_, j) => j);
  for (let i = 1; i <= a.length; i++) {
    let prev = dp[0]; dp[0] = i;
    for (let j = 1; j <= b.length; j++) {
      const tmp = dp[j];
      dp[j] = Math.min(dp[j] + 1, dp[j - 1] + 1, prev + (a[i - 1] === b[j - 1] ? 0 : 1));
      prev = tmp;
    }
  }
  return dp[b.length];
}

// Conservative Whisper token estimate: common CJK characters are 1-2 tokens,
// Latin words cost about one token plus a fraction per letter (capitals,
// digits and accented letters split more), punctuation one or two.
function tokens(s) {
  let n = 0;
  for (const [w] of String(s).matchAll(/[㐀-鿿]|[A-Za-z0-9À-ɏ]+|\S/gu)) {
    if (/[㐀-鿿]/.test(w)) n += 1.5;
    else if (/^[A-Za-z0-9À-ɏ]+$/.test(w)) { n += 1; for (const c of w) n += /[a-z]/.test(c) ? 0.25 : /[A-Z]/.test(c) ? 0.6 : /[0-9]/.test(c) ? 0.5 : 1.5; }
    else n += /[\x21-\x7e]|[、，。：]/.test(w) ? 1 : 2;
  }
  return n;
}
export const whisperTokens = (s) => Math.ceil(tokens(s));

// Tokens for diffing: CJK characters one by one, Latin words, punctuation.
function tokenize(s) {
  return s.match(/[㐀-鿿]|[A-Za-z0-9áéíóúñüÁÉÍÓÚÑÜ'_.-]+|\s+|[^\s]/g) || [];
}

// Longest-common-subsequence diff -> replaced spans [{wrong, right, before, after}]
// plus the share of tokens left unchanged (similarity), used to tell a
// mis-recognition fix from a rewrite.
export function diffSpans(a, b) {
  return diff(a, b).spans;
}

export function diff(a, b) {
  let x = tokenize(a), y = tokenize(b);
  const originalMax = Math.max(1, x.length, y.length);
  let prefix = 0, suffix = 0;
  while (prefix < Math.min(x.length, y.length) && x[prefix] === y[prefix]) prefix++;
  while (suffix < Math.min(x.length, y.length) - prefix && x[x.length - 1 - suffix] === y[y.length - 1 - suffix]) suffix++;
  const before = x[prefix - 1] || '', after = suffix ? x[x.length - suffix] : '';
  x = x.slice(prefix, x.length - suffix); y = y.slice(prefix, y.length - suffix);
  if (x.length * y.length > 400_000) return { spans: [], similarity: 0 };
  const dp = Array.from({ length: x.length + 1 }, () => new Uint16Array(y.length + 1));
  for (let i = x.length - 1; i >= 0; i--)
    for (let j = y.length - 1; j >= 0; j--)
      dp[i][j] = x[i] === y[j] ? dp[i + 1][j + 1] + 1 : Math.max(dp[i + 1][j], dp[i][j + 1]);
  const spans = [];
  let i = 0, j = 0, wa = [], wb = [], prev = before;
  const flush = (next) => {
    if (wa.length || wb.length) spans.push({ wrong: wa.join('').trim(), right: wb.join('').trim(), before: prev, after: next || '' });
    wa = []; wb = [];
  };
  while (i < x.length || j < y.length) {
    if (i < x.length && j < y.length && x[i] === y[j]) { flush(x[i]); prev = x[i]; i++; j++; }
    else if (j < y.length && (i >= x.length || dp[i][j + 1] >= dp[i + 1][j])) wb.push(y[j++]);
    else wa.push(x[i++]);
  }
  flush(after);
  const similarity = (dp[0][0] + prefix + suffix) / originalMax;
  return { spans, similarity };
}

// A single-character CJK fix (老顾 -> 老谷) is learned together with a
// neighbouring character so that it stays specific.
export function widen(span) {
  const { wrong, right, before, after } = span;
  if (isCjk(wrong) && wrong.length === 1 && isCjk(right)) {
    if (isCjk(before)) return { wrong: before + wrong, right: before + right };
    if (isCjk(after)) return { wrong: wrong + after, right: right + after };
  }
  return { wrong, right };
}

// A replaced span is worth learning when it looks like a mis-recognised word,
// not a rewrite: both sides short, non-empty, and not just punctuation/space.
export function learnable({ wrong, right }) {
  if (!wrong || !right || wrong === right) return false;
  if (/^[\p{P}\s]+$/u.test(wrong) || /^[\p{P}\s]+$/u.test(right)) return false;
  // Numbers changing is a change of mind, not a mis-hearing.
  const numeric = /[0-9零一二两三四五六七八九十百千万点半]/;
  if (numeric.test(wrong) && numeric.test(right)) return false;
  const len = (s) => (isCjk(s) ? s.replace(/\s/g, '').length : s.split(/\s+/).length);
  if (len(wrong) > (isCjk(wrong) ? 8 : 4) || len(right) > (isCjk(right) ? 8 : 4)) return false;
  // A single CJK character swap is too ambiguous to replace blindly everywhere.
  if (isCjk(wrong) && wrong.length < 2) return false;
  // Adding or dropping words around the original (mail → hotmail) is an edit, not a mishearing.
  if (right.includes(wrong) || wrong.includes(right)) return false;
  // Chinese on one side, Latin on the other: the Chinese side must be a real
  // transliteration (外部扣定 → vibe coding), not a stray character (CatStream → 户).
  if (isCjk(wrong) !== isCjk(right) && (isCjk(wrong) ? wrong : right).replace(/[^㐀-鿿]/g, '').length < 2) return false;
  // Chinese for Chinese: a mishearing sounds alike (俄罗多尔 ~ 厄瓜多尔); a different
  // word (大家 → 客户) is User rewording, which must not be replayed everywhere.
  if (isCjk(wrong) && isCjk(right) && soundShare(wrong, right) < 0.5) return false;
  return true;
}

// Share of a piece's character pairs found in `src` (one character: whether it is there):
// whether a span is something the speaker actually said.
export function coverage(piece, src) {
  const p = [...bare(piece).toLowerCase()], s = bare(src).toLowerCase();
  if (!p.length) return 1;
  if (p.length < 2) return s.includes(p[0]) ? 1 : 0;
  let hit = 0;
  for (let i = 0; i < p.length - 1; i++) if (s.includes(p[i] + p[i + 1])) hit++;
  return hit / (p.length - 1);
}

// Texts compared the way the ruler does: case, punctuation, symbols, spaces and filler sounds
// ignored; and their edit distance in characters.
const FILLERS = /[嗯呃啊哦额唉]|那个|就是说/g;
export const normText = (s) => String(s || '').normalize('NFKC').toLowerCase().replace(FILLERS, '').replace(/[\p{P}\p{S}\s]/gu, '');
export function charDistance(a, b) {
  const A = [...a], B = [...b];
  if (!A.length) return B.length;
  if (!B.length) return A.length;
  let prev = new Uint32Array(B.length + 1).map((_, j) => j), cur = new Uint32Array(B.length + 1);
  for (let i = 1; i <= A.length; i++) {
    cur[0] = i;
    for (let j = 1; j <= B.length; j++) cur[j] = Math.min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (A[i - 1] === B[j - 1] ? 0 : 1));
    [prev, cur] = [cur, prev];
  }
  return prev[B.length];
}

// Character 2- and 3-gram overlap of two texts (Dice, 0..1): how alike two dictations are.
export function textSimilarity(a, b) {
  const grams = (t) => { const c = [...bare(t).toLowerCase()], g = new Set(); for (let n = 2; n <= 3; n++) for (let i = 0; i + n <= c.length; i++) g.add(c.slice(i, i + n).join('')); return g; };
  const x = grams(a), y = grams(b);
  if (!x.size || !y.size) return 0;
  let both = 0;
  for (const g of x) if (y.has(g)) both++;
  return (2 * both) / (x.size + y.size);
}
// Retrieval limits: examples are short so the polish turn stays cheap.
const EXAMPLE_MAX_CHARS = 300, EXAMPLE_MIN_SIMILARITY = 0.05;

// What one edit says, from the three texts of a dictation: what was recognised (raw), what the
// user saw (shown: the polish, or raw) and what they sent (final). Per changed span:
//   A  a misrecognised word (learnable, as the corrections table learns it)
//   B  the polish added something the user deleted (the deleted text was never said)
//   C  the polish dropped or changed what was said, and the user put it back
//   D  the user changed their mind: deleted what they said, typed new text, reworded (not learned)
// `whole`: unknown (nothing sent), same, revert (the whole polish turned back to raw: one C),
// rewrite (similarity < 0.6: one D), or edited.
export function classifySpans(raw, shown, final) {
  raw = String(raw || ''); shown = shown == null || shown === '' ? raw : String(shown); final = String(final ?? '');
  if (!bare(final)) return { whole: 'unknown', spans: [] };
  if (bare(shown) === bare(final)) return { whole: 'same', spans: [] };
  const polished = bare(shown) !== bare(raw);
  const d = diff(shown, final);
  const whole = (cls, kind) => ({ whole: kind, spans: [{ cls, kind, wrong: shown, right: final, tail: false, rawTail: false }] });
  // Back to exactly what was said: the polish as a whole was refused, unless all the user did
  // was delete what the polish had added (B, below).
  const reverted = polished && bare(final) === bare(raw);
  const rawEnd = bare(raw);
  const spans = [];
  const content = d.spans.filter((sp) => bare(sp.wrong) || bare(sp.right));
  content.forEach((sp, i) => {
    const w = bare(sp.wrong), r = bare(sp.right);
    // At the very end of the text (punctuation after it does not count).
    const tail = i === content.length - 1 && (w ? bare(shown).endsWith(w) : bare(final).endsWith(r));
    const base = { wrong: sp.wrong, right: sp.right, tail, rawTail: false };
    if (!r) {
      const said = !polished || coverage(sp.wrong, raw) >= 0.5;
      spans.push({ ...base, cls: said ? 'D' : 'B', kind: 'del', rawTail: tail && said && rawEnd.endsWith(w) });
    } else if (!w) {
      spans.push({ ...base, cls: polished && coverage(sp.right, raw) >= 0.5 ? 'C' : 'D', kind: 'add' });
    } else if (polished && coverage(sp.right, raw) >= 0.8 && coverage(sp.wrong, raw) < 0.5) {
      spans.push({ ...base, cls: 'C', kind: 'sub' });
    } else {
      const wd = widen(sp);
      spans.push(learnable(wd) ? { ...base, cls: 'A', kind: 'sub', wrong: wd.wrong, right: wd.right } : { ...base, cls: 'D', kind: 'sub' });
    }
  });
  // Only polish additions deleted, or only the end cut off: an edit, however much of a short
  // text that was (a closing the polish added; a stock phrase Whisper heard in the silence).
  if (spans.length && (spans.every((x) => x.cls === 'B') || (spans.length === 1 && spans[0].kind === 'del' && spans[0].tail))) return { whole: 'edited', spans };
  if (reverted) return whole('C', 'revert');
  if (d.similarity < 0.6) return whole('D', 'rewrite');
  return { whole: 'edited', spans };
}

// Is (shown → final) an edit worth imitating? Not when User only cut text
// off (a copy of part of it), deleted a lot (content, not style), or went back
// toward the raw transcript (he preferred the original wording).
export function isStyleEdit(shown, final, raw) {
  const core = (t) => String(t).replace(/[\p{P}\s]/gu, '');
  const s = core(shown), f = core(final);
  if (!f || s.startsWith(f) || s.endsWith(f)) return false;
  if (s.length - f.length > Math.max(4, s.length * 0.05)) return false;
  // Much new text (typed on after the dictation) is content, not a better rendering.
  if (f.length - s.length > Math.max(8, s.length * 0.15)) return false;
  if (raw && diff(raw, final).similarity > diff(shown, final).similarity) return false;
  return true;
}

// Share of syllables two Chinese strings have in common (accent-tolerant, in order).
export function soundShare(a, b) {
  const sy = (s) => pinyin(s.replace(/[^㐀-鿿]/g, ''), { toneType: 'none', type: 'array', v: true }).map(normSyl);
  const x = sy(a), y = sy(b);
  if (!x.length || !y.length) return 0;
  // longest common subsequence
  const d = Array.from({ length: x.length + 1 }, () => new Array(y.length + 1).fill(0));
  for (let i = 1; i <= x.length; i++) for (let j = 1; j <= y.length; j++)
    d[i][j] = x[i - 1] === y[j - 1] ? d[i - 1][j - 1] + 1 : Math.max(d[i - 1][j], d[i][j - 1]);
  return d[x.length][y.length] / Math.max(x.length, y.length);
}

class Lexicon {
  constructor(db, privacy, policy) {
    this.privacy = privacy;
    this.policy = policy;
    this.db = db;
    this._active = null;
    this._fired = new Map(); // correction id -> when it last replaced text
  }

  meta(key, value) {
    if (value === undefined) return this.db.prepare('SELECT value FROM meta WHERE key = ?').get(key)?.value ?? null;
    this.db.prepare('INSERT INTO meta (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value').run(key, String(value));
  }

  // Corrections that replaced text shortly before `now` and whose spelling `text` kept become
  // hits of dictation `id` (once each).
  _countHits(id, text, now) {
    if (!id || !text || !this._fired.size) return;
    const row = this.db.prepare('SELECT applied, seq FROM dictations WHERE id = ?').get(id);
    if (!row) return;
    const applied = new Set(row.applied ? JSON.parse(row.applied) : []);
    const fresh = [];
    for (const [cid, at] of this._fired) {
      if (now - at > FIRED_WINDOW_MS) { this._fired.delete(cid); continue; }
      if (applied.has(cid)) continue;
      const c = this.activeCorrections().find((x) => x.id === cid);
      if (c && text.includes(c.right)) { applied.add(cid); fresh.push(cid); }
    }
    if (!fresh.length) return;
    this.db.prepare('UPDATE dictations SET applied = ? WHERE id = ?').run(JSON.stringify([...applied]), id);
    const hit = this.db.prepare('UPDATE corrections SET hits = hits + 1, last_hit = ?, last_seq = ? WHERE id = ?');
    const app = this.db.prepare("INSERT OR IGNORE INTO learn_apps (kind, item_id, dictation_id, at) VALUES ('A', ?, ?, ?)");
    for (const cid of fresh) { hit.run(now, row.seq ?? null, cid); app.run(cid, id, now); }
  }

  // Edit signals of one dictation (replacing any earlier ones).
  _writeSignals(id, { raw, shown, final, appKind: kind, lang, weight, now }) {
    const { spans } = classifySpans(raw, shown, final);
    this.db.prepare('DELETE FROM edit_signals WHERE dictation_id = ?').run(id);
    const ins = this.db.prepare('INSERT INTO edit_signals (dictation_id, created_at, day, cls, kind, app_kind, lang, wrong, right, tail, raw_tail, weight) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)');
    for (const s of spans) ins.run(id, now, localDay(now), s.cls, s.kind, kind || '', lang || null, s.wrong.slice(0, 2000), s.right.slice(0, 2000), s.tail ? 1 : 0, s.rawTail ? 1 : 0, weight);
    return spans;
  }
  // Once per database: classify the finals an older service stored (no signals yet).
  backfillSignals() {
    // The ladder counts final texts ever sent (retention never lowers it).
    if (this.meta('finals_total') == null) this.meta('finals_total', this.db.prepare("SELECT count(*) AS n FROM dictations WHERE final IS NOT NULL AND translate_to IS NULL AND trim(final) <> ''").get().n);
    if (this.meta('signals_backfilled')) return 0;
    let n = 0;
    this.db.exec('BEGIN');
    try {
      const rows = this.db.prepare(`SELECT id, created_at, source, app, lang, raw, inserted, polished, final, shown_client, channel FROM dictations
        WHERE final IS NOT NULL AND translate_to IS NULL AND id NOT IN (SELECT dictation_id FROM edit_signals WHERE dictation_id IS NOT NULL)`).all();
      const kindOf = this.db.prepare('UPDATE dictations SET app_kind = ? WHERE id = ? AND app_kind IS NULL');
      for (const r of rows) {
        const ch = channelOf(r.channel, r.source);
        kindOf.run(appKind(r.app || '') || '', r.id);
        n += this._writeSignals(r.id, { raw: r.raw || r.inserted, shown: r.shown_client || r.polished || r.inserted, final: r.final, appKind: appKind(r.app || ''), lang: r.lang, weight: CHANNELS[ch], now: r.created_at }).length;
      }
      this.meta('signals_backfilled', Date.now());
      this.db.exec('COMMIT');
    } catch (e) { this.db.exec('ROLLBACK'); throw e; }
    return n;
  }
  // Up to `limit` earlier dictations of the same app kind where the user undid what the polish
  // did (B: deleted what it added; C: put back what it dropped), most like `raw` first, for the
  // polish turn as examples. Only what happened before `before`; nothing that names a
  // restricted customer (none at all while the registry cannot be read).
  polishExamples({ raw, app = '', id = null, before = Date.now(), limit = 3 }) {
    const rows = this.db.prepare(`SELECT d.id, d.raw, d.inserted, d.polished, d.shown_client, d.final, max(e.weight) AS weight,
        group_concat(DISTINCT e.cls) AS classes FROM edit_signals e JOIN dictations d ON d.id = e.dictation_id
      WHERE e.cls IN ('B', 'C') AND e.app_kind = ? AND e.created_at < ? AND d.id IS NOT ? AND d.translate_to IS NULL
      GROUP BY d.id`).all(appKind(app || '') || '', before, id);
    const out = [];
    for (const r of rows) {
      const ex = { raw: r.raw || r.inserted || '', shown: r.shown_client || r.polished || r.inserted || '', final: r.final || '', classes: r.classes };
      if ([ex.raw, ex.shown, ex.final].some((t) => !t || t.length > EXAMPLE_MAX_CHARS || !this.privacy.shareable(t))) continue;
      const sim = textSimilarity(raw, ex.raw);
      if (sim < EXAMPLE_MIN_SIMILARITY) continue;
      out.push({ ...ex, score: sim * (r.weight ?? 1) });
    }
    return out.sort((a, b) => b.score - a.score).slice(0, limit);
  }

  // Where this user is on the cold-start ladder: class A from day 0; examples from
  // retrievalMinFinals final texts; rules and the blacklist from rulesMinFinals.
  ladder() {
    const c = this.ladderConfig, finals = Number(this.meta('finals_total') || 0);
    return { finals, A: true, retrieval: !!c.retrieval && finals >= c.retrievalMinFinals, rules: !!c.rules && finals >= c.rulesMinFinals,
      blacklist: !!c.blacklist && finals >= c.rulesMinFinals, config: { ...c } };
  }
  dictationTime(id) {
    return (id && this.db.prepare('SELECT created_at FROM dictations WHERE id = ?').get(id)?.created_at) || null;
  }

  // Rule induction (learning step 6): per app kind, B/C dictations not yet used for a rule, when
  // there are at least `minSignals` of them on at least `minDays` days. Newest first, at most
  // `max`, none naming a restricted customer.
  inductionGroups({ minSignals = 3, minDays = 2, max = 6 } = {}) {
    const rows = this.db.prepare(`SELECT d.id, d.app, d.lang, d.raw, d.inserted, d.polished, d.shown_client, d.final, e.app_kind, min(e.day) AS day, max(e.created_at) AS at
      FROM edit_signals e JOIN dictations d ON d.id = e.dictation_id WHERE e.cls IN ('B', 'C') AND e.induced = 0 AND d.translate_to IS NULL
      GROUP BY d.id ORDER BY at DESC`).all();
    const groups = new Map();
    for (const r of rows) {
      const d = { id: r.id, app: r.app || '', lang: r.lang, raw: r.raw || r.inserted || '', shown: r.shown_client || r.polished || r.inserted || '', final: r.final || '', day: r.day };
      if ([d.raw, d.shown, d.final].some((t) => !t || t.length > EXAMPLE_MAX_CHARS || !this.privacy.shareable(t))) continue;
      if (!groups.has(r.app_kind)) groups.set(r.app_kind, []);
      groups.get(r.app_kind).push(d);
    }
    return [...groups].filter(([, ds]) => ds.length >= minSignals && new Set(ds.map((d) => d.day)).size >= minDays)
      .map(([appKind, ds]) => ({ appKind, dictations: ds.slice(0, max) }));
  }
  // Texts of this app kind the user sent exactly as polished: a rule must leave them alone.
  unchangedSamples(kind, n = 4) {
    const out = [];
    for (const r of this.db.prepare(`SELECT id, app, lang, raw, inserted, polished, shown_client, final FROM dictations
        WHERE final IS NOT NULL AND polished IS NOT NULL AND translate_to IS NULL AND coalesce(app_kind, '') = ? ORDER BY created_at DESC LIMIT 200`).all(kind || '')) {
      const d = { id: r.id, app: r.app || '', lang: r.lang, raw: r.raw || r.inserted || '', shown: r.shown_client || r.polished, final: r.final };
      if (!bare(d.final) || bare(d.shown) !== bare(d.final) || d.raw.length > EXAMPLE_MAX_CHARS || ![d.raw, d.final].every((t) => this.privacy.shareable(t))) continue;
      out.push(d);
      if (out.length >= n) break;
    }
    return out;
  }
  recordInduction({ appKind: kind, dictationIds, rule, ruleId = null, passed, improved, worse, flips, calls, now = Date.now() }) {
    this.db.prepare('INSERT INTO inductions (at, app_kind, dictations, rule, rule_id, passed, improved, worse, flips, calls) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)')
      .run(now, kind || '', JSON.stringify(dictationIds), rule || null, ruleId, passed ? 1 : 0, improved ?? null, worse ?? null, flips ?? null, calls ?? null);
    const mark = this.db.prepare("UPDATE edit_signals SET induced = 1 WHERE dictation_id = ? AND cls IN ('B', 'C')");
    for (const id of dictationIds) mark.run(id);
    this.meta('last_induction', now);
  }
  inductionSummary() {
    return this.db.prepare('SELECT count(*) AS attempts, coalesce(sum(passed), 0) AS passed, coalesce(sum(calls), 0) AS calls FROM inductions').get();
  }

  signalSummary() {
    const out = { A: 0, B: 0, C: 0, D: 0 };
    for (const r of this.db.prepare('SELECT cls, count(*) AS n FROM edit_signals GROUP BY cls').all()) out[r.cls] = r.n;
    out.dictations = this.db.prepare('SELECT count(DISTINCT dictation_id) AS n FROM edit_signals').get().n;
    return out;
  }

  // ---- blacklist (learning step 7) ----
  _blacklistActive() {
    if (!this._bl) this._bl = this.db.prepare("SELECT id, key FROM blacklist WHERE status = 'active' ORDER BY length(key) DESC").all();
    return this._bl;
  }
  // The end of a whole recognition result without an ending this user keeps deleting. Never the
  // whole text, never mid-text. Off below the ladder's step (config learnBlacklist).
  stripLearnedTail(text) {
    if (!text || !this.ladder().blacklist) return text;
    for (const b of this._blacklistActive()) {
      const at = tailStart(text, b.key);
      if (at < 0) continue;
      const kept = text.slice(0, at).replace(/[\s,，;；、:：]+$/u, '');
      if (!bare(kept)) continue;
      (this._strippedNow ||= new Map()).set(b.id, Date.now());
      return kept;
    }
    return text;
  }
  // Learn from this dictation's signals: endings of the recognised text the user deleted.
  _mineBlacklist(spans, weight, now) {
    const up = this.db.prepare(`INSERT INTO blacklist (key, text, count, days, last_day, first_seen, last_seen) VALUES (?, ?, ?, 1, ?, ?, ?)
      ON CONFLICT(key) DO UPDATE SET count = count + excluded.count, days = days + (excluded.last_day IS NOT last_day), last_day = excluded.last_day, last_seen = excluded.last_seen`);
    for (const s of spans) {
      if (s.kind !== 'del' || !s.tail || !s.rawTail) continue;
      const key = bare(s.wrong).toLowerCase(), n = [...key].length;
      if (n < BLACKLIST_MIN || n > BLACKLIST_MAX) continue;
      up.run(key, s.wrong.trim().slice(0, 80), weight, localDay(now), now, now);
    }
    this._promoteBlacklist();
  }
  // Candidates seen BLACKLIST_AFTER times become active when the history says stripping them
  // would never have changed a text the user sent: no final ends with the ending, and no
  // recognised text has it anywhere but at its very end. Rejected and demoted ones stay down.
  _promoteBlacklist() {
    if (!this.ladder().blacklist || this.breaker('H').paused) return;
    const cands = this.db.prepare("SELECT id, key FROM blacklist WHERE status IN ('candidate', 'inactive') AND count >= ?").all(BLACKLIST_AFTER);
    if (!cands.length) return;
    const hist = this.db.prepare('SELECT raw, inserted, final, final_state FROM dictations').all();
    for (const c of cands) {
      const safe = hist.every((h) => {
        const raw = bare(h.raw || h.inserted).toLowerCase(), fin = bare(h.final).toLowerCase();
        if (fin && fin.length > c.key.length && fin.endsWith(c.key)) return false;
        const at = raw.indexOf(c.key);
        return at < 0 || at === raw.length - c.key.length;
      });
      if (safe) this.db.prepare("UPDATE blacklist SET status = 'active' WHERE id = ?").run(c.id);
    }
    this._bl = null;
  }
  // Endings stripped from the dictation just logged: one hit each.
  _countStripped(id, now) {
    if (!this._strippedNow?.size) return;
    const ids = [];
    for (const [bid, at] of this._strippedNow) if (now - at <= FIRED_WINDOW_MS) ids.push(bid);
    this._strippedNow.clear();
    if (!ids.length) return;
    this.db.prepare('UPDATE dictations SET stripped = ? WHERE id = ?').run(JSON.stringify(ids), id);
    const seq = this.db.prepare('SELECT seq FROM dictations WHERE id = ?').get(id)?.seq ?? null;
    for (const bid of ids) {
      this.db.prepare('UPDATE blacklist SET hits = hits + 1, last_hit = ?, last_seq = ? WHERE id = ?').run(now, seq, bid);
      this.db.prepare("INSERT OR IGNORE INTO learn_apps (kind, item_id, dictation_id, at) VALUES ('H', ?, ?, ?)").run(bid, id, now);
    }
  }
  // A stripped ending the user typed back: undone, demoted at once.
  _blacklistUndo(id, strippedJson, final) {
    const ids = strippedJson ? JSON.parse(strippedJson) : [];
    let n = 0;
    for (const bid of ids) {
      const b = this.db.prepare('SELECT key FROM blacklist WHERE id = ?').get(bid);
      const f = bare(final).toLowerCase();
      if (!b || !f.endsWith(b.key)) continue;
      this.db.prepare("UPDATE blacklist SET undone = undone + 1, status = CASE WHEN status = 'active' THEN 'demoted' ELSE status END WHERE id = ?").run(bid);
      this.db.prepare("UPDATE learn_apps SET undone = 1 WHERE kind = 'H' AND item_id = ? AND dictation_id = ?").run(bid, id);
      n++;
    }
    if (n) this._bl = null;
    return n;
  }

  // The circuit breaker of one kind of learned item: over its last BREAKER_WINDOW applications,
  // more than BREAKER_RATE of them turned back pauses automatic activation of that kind.
  breaker(kind) {
    const rows = this.db.prepare('SELECT undone FROM learn_apps WHERE kind = ? ORDER BY id DESC LIMIT ?').all(kind, BREAKER_WINDOW);
    const undone = rows.reduce((n, r) => n + (r.undone ? 1 : 0), 0);
    return { kind, window: rows.length, hits: rows.length, undone, paused: this.policy.breaker && undone > BREAKER_RATE * rows.length };
  }

  // Applied corrections the final text turned back: each is counted, demoted at once (a
  // tombstone: never activated again automatically; the user adding it again restores it).
  _detectReverts(id, appliedJson, shown, final, now) {
    const applied = appliedJson ? JSON.parse(appliedJson) : [];
    const cands = this.db.prepare(`SELECT id, wrong, right, status FROM corrections WHERE status = 'active' OR id IN (${applied.map(() => '?').join(',') || 'NULL'})`).all(...applied);
    const reverted = revertedCorrections(shown, final, cands);
    for (const c of reverted) {
      this.db.prepare("UPDATE corrections SET undone = undone + 1, status = CASE WHEN status = 'active' THEN 'demoted' ELSE status END WHERE id = ?").run(c.id);
      const r = this.db.prepare("UPDATE learn_apps SET undone = 1 WHERE kind = 'A' AND item_id = ? AND dictation_id = ?").run(c.id, id);
      if (!r.changes) this.db.prepare("INSERT OR IGNORE INTO learn_apps (kind, item_id, dictation_id, at, undone) VALUES ('A', ?, ?, ?, 1)").run(c.id, id, now);
    }
    if (reverted.length) this._active = null;
    return reverted;
  }

  // ---- import ----
  importTerms(items) {
    const up = this.db.prepare(`
      INSERT INTO terms (term, category, lang, variants, weight, local_only, source, updated_at)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(term) DO UPDATE SET
        category = excluded.category, lang = excluded.lang, variants = excluded.variants,
        weight = excluded.weight, local_only = excluded.local_only, source = excluded.source,
        updated_at = excluded.updated_at
      WHERE terms.user_edited = 0`);
    let n = 0;
    const keep = new Set(items.map((t) => String(t.term)));
    const tx = () => {
      // Imported rows the current lexicon no longer contains (renamed, re-cased,
      // dropped by curation) are stale; delete them first so the upsert below
      // inserts the current spelling (the term index is case-insensitive).
      // the user's own edits stay.
      for (const r of this.db.prepare("SELECT id, term FROM terms WHERE user_edited = 0 AND source <> 'user'").all()) {
        if (!keep.has(r.term)) this.db.prepare('DELETE FROM terms WHERE id = ?').run(r.id);
      }
      for (const t of items) {
        up.run(t.term, t.category || 'other', t.lang || 'mixed', JSON.stringify(t.variants || []),
          t.weight || 1, (t.local_only || this.privacy.restricted(t.term)) ? 1 : 0, t.source || 'import', Date.now());
        n++;
      }
    };
    this.db.exec('BEGIN');
    try {
      tx();
      // Only a name the loaded registry actually lists is pinned local. A missing
      // or malformed registry changes nothing on disk (reads fail closed instead).
      for (const row of this.db.prepare('SELECT id, term FROM terms WHERE local_only = 0').all()) {
        if (this.privacy.restricted(row.term)) this.db.prepare('UPDATE terms SET local_only = 1 WHERE id = ?').run(row.id);
      }
      this.db.exec('COMMIT');
    } catch (e) { this.db.exec('ROLLBACK'); throw e; }
    return n;
  }

  // ---- read paths used per dictation ----
  activeCorrections() {
    if (!this._active) {
      this._active = this.db.prepare(
        "SELECT id, wrong, right FROM corrections WHERE status = 'active' ORDER BY length(wrong) DESC").all();
    }
    return this._active;
  }

  // Deterministic, local: learned corrections plus term variants.
  applyCorrections(text, lang = 'auto') {
    const out = this._replace(text, this.activeCorrections(), true);
    return lang === 'es' ? out : this.fuzzyLatinNames(out);
  }
  // Only the given corrections, nothing recorded (the replay's per-item attribution).
  applyCorrectionsOnly(text, list) { return this._replace(text, list, false); }

  _replace(text, list, record) {
    let out = text;
    for (const { id, wrong, right } of list) {
      // Word edges are Latin letters/digits only: Chinese right next to a Latin
      // word (接入CatStream做) is still a boundary.
      const re = matcher(wrong);
      // Noted when it actually replaced something; logDictation/logPolish turn that into one
      // hit for the dictation, however many partial rounds applied it.
      const sub = () => { if (record) this._fired.set(id, Date.now()); return right; };
      // Never extend text that already reads as the correction (巴沙 → 巴沙木 on 巴沙木).
      out = right.includes(wrong) ? out.split(right).map((p) => p.replace(re, sub)).join(right) : out.replace(re, sub);
    }
    return out;
  }

  // Latin-script proper nouns the recogniser spelled slightly wrong or in the
  // wrong case (SCAPPS → DemoKco, DemoLco → DemoLco, SampleApp → SampleApp).
  // Runs locally for every term, including customer names that never go to
  // the cloud. Ordinary English words (system word list) are left alone, and
  // short tokens must match closely.
  fuzzyLatinNames(text) {
    if (!/[A-Za-z]{3,}/.test(text)) return text;
    const names = this._latinNames();
    if (!names.length) return text;
    text = this._joinSplitNames(text, names);
    return text.replace(/(?<![\p{Script=Latin}\p{N}])[A-Za-z][A-Za-z0-9]{2,}(?![\p{Script=Latin}\p{N}])/gu, (tok) => {
      const low = tok.toLowerCase();
      const exact = names.find((n) => n.key === low);
      if (exact) return exact.fuzzy ? exact.term : tok;
      if (tok.length < 4 || englishWord(low)) return tok;
      let best = null, tied = false;
      for (const n of names) {
        if (!n.fuzzy) continue;
        if (Math.abs(n.key.length - low.length) > 2 || n.key[0] !== low[0] && n.skel[0] !== skeleton(low)[0]) continue;
        // Spelling distance decides; an identical consonant skeleton (scapps ~
        // skaps) counts as one edit. Skeletons that merely look alike do not
        // (lasagna ≠ allison).
        let d = editDistance(low, n.key);
        if (skeleton(low) === n.skel) d = Math.min(d, 1);
        const limit = n.key.length <= 5 ? 1 : n.key.length <= 9 ? 2 : 3;
        if (d <= limit && (!best || d < best.d)) { best = { d, term: n.term }; tied = false; }
        else if (best && d === best.d && n.term !== best.term) tied = true;
      }
      // Only explicit name-like spelling is eligible; ordinary lowercase words stay intact.
      return best && !tied && /[A-Z]/.test(tok) ? best.term : tok;
    });
  }

  // The recogniser sometimes splits a name in two (WINNERPL US, SK APS). Two
  // adjacent Latin words are joined only when the joined form is one of the user's
  // names (exactly, or one edit away), it is written name-like (has a capital),
  // and at least one piece is not a word in its own right.
  _joinSplitNames(text, names) {
    const re = /(?<![\p{Script=Latin}\p{N}])[A-Za-z][A-Za-z0-9]*(?![\p{Script=Latin}\p{N}])/gu;
    const toks = [...text.matchAll(re)].map((m) => ({ s: m.index, e: m.index + m[0].length, w: m[0] }));
    if (toks.length < 2) return text;
    const isWord = (w) => w.length > 1 && (englishWord(w.toLowerCase()) || names.some((n) => n.key === w.toLowerCase()));
    let out = '', at = 0;
    for (let i = 0; i + 1 < toks.length; i++) {
      const a = toks[i], b = toks[i + 1];
      if (text.slice(a.e, b.s) !== ' ' || !/[A-Z]/.test(a.w + b.w)) continue;
      const joined = (a.w + b.w).toLowerCase();
      // Two real words join only into an exact name, both capitalised (Sample App → SampleApp).
      const bothWords = isWord(a.w) && isWord(b.w);
      if (joined.length < 5 || (bothWords && !(/^[A-Z]/.test(a.w) && /^[A-Z]/.test(b.w)))) continue;
      let hit = null;
      for (const n of names) {
        if (!n.fuzzy || Math.abs(n.key.length - joined.length) > 1) continue;
        const d = n.key === joined ? 0 : editDistance(joined, n.key);
        if (d <= (bothWords ? 0 : n.key.length >= 6 ? 1 : 0) && (!hit || d < hit.d)) hit = { d, term: n.term };
      }
      if (!hit) continue;
      out += text.slice(at, a.s) + hit.term; at = b.e; i++; // b is consumed
    }
    return out + text.slice(at);
  }

  _latinNames() {
    if (!this._latin || Date.now() - this._latinAt > 60_000) {
      // the user's own spellings first, then by weight; first names of people
      // ("Allison" from "Allison Loor") count as names too.
      // Every dictionary word is protected from being "corrected" into another
      // (do not replace one brand with a near match). Only names are fuzzy-match targets.
      const rows = this.db.prepare(
        "SELECT term, category, weight, source FROM terms WHERE enabled = 1 ORDER BY user_edited DESC, weight DESC, hits DESC").all();
      const seenKeys = new Set();
      this._latin = [];
      for (const r of rows) {
        const words = /^[A-Za-z][A-Za-z0-9]{2,}$/.test(r.term) ? [r.term]
          : r.category === 'person' ? r.term.split(/\s+/).slice(0, 1).filter((w) => /^[A-Z][a-z]{4,}$/.test(w)) : [];
        for (const t of words) {
          const key = t.toLowerCase();
          if (seenKeys.has(key) || englishWord(key)) continue;
          seenKeys.add(key);
          // Generic industry vocabulary (source 'domain') is protected but never a
          // fuzzy target: VERDE must not become Vercel.
          this._latin.push({ term: t, key, skel: skeleton(key), fuzzy: r.source !== 'domain' && ['company', 'person', 'tech', 'business'].includes(r.category) && r.weight >= 2 });
        }

      }
      // Then each word of a multi-word term (Madera verde, cámara de secado) is
      // protected too, after real terms so it never shadows one (DemoMco vs DemoMco).
      for (const r of rows) {
        if (!/\s/.test(r.term)) continue;
        for (const w of r.term.split(/\s+/)) {
          const key = w.toLowerCase();
          if (/^[a-z][a-z0-9]{2,}$/.test(key) && !seenKeys.has(key)) { seenKeys.add(key); this._latin.push({ term: w, key, skel: skeleton(key), fuzzy: false }); }
        }
      }
      this._latinAt = Date.now();
    }
    return this._latin;
  }

  // Names visible where User is dictating: dictionary terms that appear in
  // the screen text, plus Latin proper nouns (Capitalised / ALLCAPS /
  // CamelCase, not ordinary English words). Highest priority for Whisper.
  screenNames(text, max = 12) {
    if (!text) return [];
    const low = text.toLowerCase();
    const out = [];
    for (const r of this.db.prepare('SELECT term FROM terms WHERE enabled = 1 ORDER BY weight DESC').all()) {
      if (r.term.length >= 2 && low.includes(r.term.toLowerCase()) && !out.includes(r.term)) out.push(r.term);
      if (out.length >= max) return out;
    }
    for (const m of text.match(/\b(?:[A-Z][a-z]+[A-Z][A-Za-z]+|[A-Z]{3,}|[A-Z][a-z]{2,})\b/g) || []) {
      if (!englishWord(m.toLowerCase()) && !out.includes(m)) out.push(m);
      if (out.length >= max) break;
    }
    return out;
  }

  // `previous`: the text already recognised before this audio (a live round's committed tail).
  // Whisper treats its prompt as the preceding transcript, so this keeps the language, the
  // script and the spelling of names consistent from one round to the next; it goes last.
  whisperPrompt(lang, base, extra = [], previous = '') {
    const prev = previousTail(previous, PREVIOUS_TOKEN_BUDGET);
    const picked = [];
    // Screen names are reserved first so the prompt never exceeds the budget.
    const reserved = extra.slice(0, 12).reduce((n, t) => n + tokens(t) + 1, 0);
    let budget = WHISPER_TOKEN_BUDGET - tokens(base) - tokens(lang === 'en' ? ' Terms: .' : lang === 'es' ? ' Términos: .' : '常用词：。') - Math.min(reserved, 60) - tokens(prev);
    const add = (t) => {
      if (!t || picked.includes(t)) return;
      const c = tokens(t) + 1; // + separator
      if (c > budget) return;
      picked.push(t);
      budget -= c;
    };
    // Priority, each with a quota so no single kind crowds out the rest:
    // 1. what User has corrected before, 2. terms he actually used recently,
    // 3. seed and hand-added terms, 4. a few top mined terms per category.
    const q = (sql, ...args) => this.db.prepare(sql).all(...args);
    for (const r of q("SELECT right FROM corrections WHERE status = 'active' ORDER BY last_seen DESC LIMIT 15")) add(r.right);
    for (const r of q('SELECT term FROM terms WHERE enabled = 1 AND hits > 0 ORDER BY last_hit DESC LIMIT 15')) add(r.term);
    for (const r of q("SELECT term FROM terms WHERE enabled = 1 AND source IN ('seed', 'user') ORDER BY weight DESC, hits DESC LIMIT 25")) add(r.term);
    const prefer = lang === 'es' ? 'es' : lang === 'en' ? 'en' : 'zh';
    for (const [cat, n] of [['person', 8], ['company', 6], ['tech', 4], ['business', 4], ['other', 6]]) {
      for (const r of q(`SELECT term FROM terms WHERE enabled = 1 AND category = ? AND source NOT IN ('seed', 'user')
          ORDER BY weight DESC, (lang = ? OR lang = 'mixed') DESC, hits DESC LIMIT ?`, cat, prefer, n)) add(r.term);
    }
    // Names on screen go last (Whisper weighs the end of its prompt most).
    let room = Math.min(reserved, 60);
    const screen = extra.filter((t) => { if (!t) return false; const c = tokens(t) + 1; if (c > room) return false; room -= c; return true; });
    const latin = lang === 'en' || lang === 'es';
    const withPrev = (p) => (prev ? `${p}${latin ? ' ' : ''}${prev}` : p);
    if (!picked.length && !screen.length) return withPrev(base);
    // Whisper weighs the end of its prompt most, so the highest-priority terms
    // (corrections, recent use, seeds) go last, nearest the audio.
    const terms = picked.reverse().filter((t) => !screen.includes(t)).concat(screen);
    if (lang === 'en') return withPrev(`${base} Terms: ${terms.join(', ')}.`);
    if (lang === 'es') return withPrev(`${base} Términos: ${terms.join(', ')}.`);
    return withPrev(`${base}常用词：${terms.join('、')}。`);
  }

  // Only terms explicitly marked shareable go to the cloud cleanup model.
  polishGlossary(limit = 140) {
    return this.db.prepare(
      "SELECT term FROM terms WHERE enabled = 1 AND local_only = 0 AND length(term) <= 32 AND (category IN ('person','company','tech','business') OR source = 'user') ORDER BY (source = 'user') DESC, weight DESC, hits DESC, term LIMIT ?")
      .all(limit * 4).map((r) => r.term).filter(t => this.privacy.shareable(t)).slice(0, limit);
  }

  // ---- dictation log & learning ----
  logDictation({ source, app, lang, raw, inserted, msWhisper, now = Date.now() }) {
    const id = crypto.randomUUID();
    // A dictation counter that retention never lowers: the clock decay runs on.
    const seq = Number(this.meta('dictation_seq') || 0) + 1;
    this.meta('dictation_seq', seq);
    this.db.prepare(`INSERT INTO dictations (id, created_at, source, app, lang, raw, inserted, ms_whisper, seq)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`).run(id, now, source || null, app || null, lang, raw, inserted, msWhisper, seq);
    this._countHits(id, raw, now);
    this._countStripped(id, now);
    return id;
  }

  logPolish(id, polished, msPolish, now = Date.now()) {
    if (!id) return;
    this.db.prepare('UPDATE dictations SET polished = ?, ms_polish = ? WHERE id = ?').run(polished, msPolish, id);
    this._countHits(id, polished, now);
  }
  // One polish that failed or was refused. `kind`: engine (the engine answered with an error),
  // rejected (the validator refused the answer; `output` is that answer), shrunk (clauses nobody
  // could account for), failed (what the client was told). `source`: the text that was to be
  // polished, kept only when no dictation row holds it (a polish without an id).
  logPolishFailure({ id = null, engine = null, kind, reason = null, chars = null, ms = null, source = null, output = null }, now = Date.now()) {
    try {
      this.db.prepare('INSERT INTO polish_failures (at, dictation_id, engine, kind, reason, chars, ms, source, output) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)')
        .run(now, id, engine, kind, reason == null ? null : String(reason).slice(0, 2000), chars, ms, id ? null : source, output);
    } catch {}
  }
  polishFailures({ since = 0, limit = 500 } = {}) {
    return this.db.prepare('SELECT * FROM polish_failures WHERE at >= ? ORDER BY at DESC LIMIT ?').all(since, limit);
  }
  logTranslation(id, text, to, ms) {
    if (id) this.db.prepare('UPDATE dictations SET translated = ?, translate_to = ?, ms_polish = ? WHERE id = ?').run(text, to, ms, id);
  }
  // What recognition knew about a dictation that the polish and its check use: `filled` (what the
  // mixed-language recovery put into holes, not lost when the polish drops it) and `uncertain`
  // (spans Whisper was unsure of). Pieces of the dictation's own recognised text, in its own local-only
  // row (deleted with it after RETENTION_DAYS, like `raw`); never the second engine's text, the
  // screen or the context. Capped: a hint list is small or it is not a hint.
  saveHints(id, { filled = [], uncertain = [] } = {}) {
    if (!id) return;
    const list = (a, n, len) => (Array.isArray(a) ? a : []).filter((x) => typeof x === 'string' && x.trim() && x.length <= len).slice(0, n);
    const h = { filled: list(filled, 20, 2000), uncertain: list(uncertain, 40, 40) };
    this.db.prepare('UPDATE dictations SET hints = ? WHERE id = ?').run(h.filled.length || h.uncertain.length ? JSON.stringify(h) : null, id);
  }
  // The hints of a dictation from its record (after a restart, or once the in-memory ones expired):
  // { lang, app, filled, uncertain }, or null for an unknown id.
  dictationHints(id) {
    const row = id && this.db.prepare('SELECT lang, app, hints FROM dictations WHERE id = ?').get(id);
    if (!row) return null;
    let h = {};
    try { h = JSON.parse(row.hints || '{}') || {}; } catch {}
    return { lang: row.lang || null, app: row.app || '', filled: Array.isArray(h.filled) ? h.filled : [], uncertain: Array.isArray(h.uncertain) ? h.uncertain : [] };
  }
  // The language recognition heard for a dictation (survives restarts and the 30-minute hints).
  dictationLang(id) {
    return (id && this.db.prepare('SELECT lang FROM dictations WHERE id = ?').get(id)?.lang) || null;
  }
  isTranslated(id) {
    return !!(id && this.db.prepare('SELECT translate_to FROM dictations WHERE id = ?').get(id)?.translate_to);
  }

  // the user's final text for a dictation: learn corrections and term usage from it.
  // `channel` (optional): app | accessibility | keyboard, how the client read the final text.
  feedback(id, final, shownByClient, revised = false, { channel, outcome, now = Date.now() } = {}) {
    const row = this.db.prepare('SELECT raw, inserted, polished, final, translate_to, source, app, lang, applied, stripped FROM dictations WHERE id = ?').get(id);
    if (!row || row.final != null || typeof final !== 'string') return { ok: false };
    final = final.slice(0, 6000);
    const ch = channelOf(channel, row.source);
    const clientShown = typeof shownByClient === 'string' && shownByClient ? shownByClient.slice(0, 6000) : null;
    // An emptied field says nothing: the text may have been sent, or cleared by hand.
    // Kite Voice build 8 says so itself (outcome unknown: the field it inserted into was emptied).
    const state = bare(final) && outcome !== 'unknown' ? 'sent' : 'unknown';
    this.db.prepare('UPDATE dictations SET final = ?, shown_client = ?, channel = ?, evidence = ?, app_kind = ?, final_state = ? WHERE id = ?')
      .run(final, clientShown, ch, CHANNELS[ch], appKind(row.app || '') || '', state, id);
    // Edits to a translation are about the other language, not about recognition.
    if (row.translate_to) return { ok: true, learned: 0, translated: true };
    if (state === 'unknown') return { ok: true, learned: 0, unknown: true };
    this.meta('finals_total', Number(this.meta('finals_total') || 0) + 1);
    // A second-pass revision already captured this change as an example/rule;
    // do not also mine it for word-level corrections.
    if (revised) return { ok: true, learned: 0, revised: true };
    // Compare with what was on screen last (the client knows whether the polished
    // version replaced the raw one, or was switched back).
    const shown = clientShown || (row.polished || row.inserted);
    const signals = this._writeSignals(id, { raw: row.raw || row.inserted, shown, final, appKind: appKind(row.app || ''), lang: row.lang, weight: CHANNELS[ch], now });
    const learned = [];
    let example = false, undone = this._blacklistUndo(id, row.stripped, final);
    this._mineBlacklist(signals, CHANNELS[ch], now);
    if (shown && final && shown !== final) {
      const reverted = this.policy.reverts ? this._detectReverts(id, row.applied, shown, final, now) : [];
      undone += reverted.length;
      const weight = CHANNELS[ch];
      // New pairs need ACTIVATE_AFTER observations on at least two different days (the same text
      // edited twice in one sitting is one opinion), and no paused breaker. Rejected and demoted
      // pairs are tombstones: their status never changes here.
      const activate = this.policy.breaker && this.breaker('A').paused ? 0 : 1;
      const minDays = this.policy.distinctDays ? 2 : 1;
      const seq = Number(this.meta('dictation_seq') || 0);
      const up = this.db.prepare(`
        INSERT INTO corrections (wrong, right, count, status, last_seen, first_seen, last_day, days, last_seq) VALUES (?, ?, ?, 'candidate', ?, ?, ?, 1, ?)
        ON CONFLICT(wrong, right) DO UPDATE SET count = count + excluded.count, last_seen = excluded.last_seen, last_seq = excluded.last_seq,
          days = days + (excluded.last_day IS NOT last_day), last_day = excluded.last_day,
          status = CASE WHEN status IN ('candidate', 'inactive') AND ? = 1 AND count + excluded.count >= ${ACTIVATE_AFTER}
            AND days + (excluded.last_day IS NOT last_day) >= ? THEN 'active' ELSE status END`);
      const d = diff(shown, final);
      // Mostly rewritten: the user changed their mind; nothing to learn.
      const spans = d.similarity >= 0.6 ? d.spans.map(widen).filter(learnable) : [];
      const seen = new Set();
      for (const s of spans) {
        // The undo itself (老谷 → 老顾 right after 老顾 → 老谷 was turned back) is not a new pair.
        if (reverted.some((c) => c.wrong === s.right && c.right === s.wrong)) continue;
        const key = s.wrong + '\u0000' + s.right;
        if (seen.has(key)) continue; // one dictation is one observation
        seen.add(key);
        up.run(s.wrong, s.right, weight, now, now, localDay(now), seq, activate, minDays);
        learned.push(s);
      }
      this._active = null;
      // What User copied after editing is the text he really wanted: keep it as a
      // style example for the polish model (raw → final), unless it was a rewrite
      // from scratch or too long for the prompt. Shown on the dictionary page, removable.
      const raw = row.raw || row.inserted;
      if (d.similarity >= 0.5 && raw && raw.length <= 400 && final.length <= 600 && isStyleEdit(shown, final, raw)) {
        this.db.prepare("INSERT INTO revisions (dictation_id, created_at, raw, before, instruction, after, kind) VALUES (?, ?, ?, ?, '手动修改后复制', ?, 'copy')")
          .run(id, now, raw, shown, final);
        example = true;
      }
    }
    // Usage: which known terms User actually kept.
    const hit = this.db.prepare('UPDATE terms SET hits = hits + 1, last_hit = ? WHERE id = ?');
    for (const t of this.db.prepare('SELECT id, term FROM terms WHERE enabled = 1').all()) {
      if (final.toLowerCase().includes(t.term.toLowerCase())) hit.run(now, t.id);
    }
    return { ok: true, learned: learned.length, example, undone };
  }

  // ---- dictionary page ----
  // ---- preference rules & second-pass revisions ----
  activeRules() {
    return this.db.prepare("SELECT id, text, hits FROM rules WHERE status = 'active' ORDER BY id").all();
  }
  addRule(text, source = 'revision') {
    text = String(text || '').trim().slice(0, 120);
    if (!text) return null;
    const dup = this.db.prepare("SELECT id FROM rules WHERE status = 'active' AND text = ?").get(text);
    if (dup) return dup.id;
    const r = this.db.prepare('INSERT INTO rules (text, status, source, created_at, updated_at) VALUES (?, ?, ?, ?, ?)')
      .run(text, 'active', source, Date.now(), Date.now());
    return Number(r.lastInsertRowid);
  }
  setRule(id, { status, text }) {
    if (status) this.db.prepare('UPDATE rules SET status = ?, updated_at = ? WHERE id = ?').run(status, Date.now(), id);
    if (typeof text === 'string' && text.trim()) this.db.prepare('UPDATE rules SET text = ?, updated_at = ? WHERE id = ?').run(text.trim().slice(0, 120), Date.now(), id);
  }
  // Deleting a rule retires its examples but never re-activates the rule it
  // replaced: only undoing the replacing revision itself does that.
  deleteRule(id) {
    this.db.exec('BEGIN');
    try {
      this.db.prepare('UPDATE revisions SET undone = 1 WHERE rule_id = ? AND undone = 0').run(id);
      this.db.prepare('DELETE FROM rules WHERE id = ?').run(id);
      this.db.exec('COMMIT');
    } catch (e) { this.db.exec('ROLLBACK'); throw e; }
  }
  addRevision({ dictationId, raw, before, instruction, after, ruleId }) {
    const r = this.db.prepare('INSERT INTO revisions (dictation_id, created_at, raw, before, instruction, after, rule_id) VALUES (?, ?, ?, ?, ?, ?, ?)')
      .run(dictationId || null, Date.now(), raw || null, before || null, instruction, after, ruleId || null);
    return Number(r.lastInsertRowid);
  }
  recentRevisions(n = 5) {
    return this.db.prepare("SELECT id, dictation_id, created_at, raw, before, instruction, after, rule_id, translated, kind FROM revisions WHERE undone = 0 AND (rule_id IS NULL OR rule_id IN (SELECT id FROM rules WHERE status = 'active')) ORDER BY id DESC LIMIT ?").all(n);
  }

  // What may go to the cloud model: rules and examples that mention no
  // restricted name. Nothing when the registry is unavailable.
  cloudRules() {
    return this.activeRules().filter((r) => this.privacy.shareable(r.text));
  }
  cloudRevisions(n = 5) {
    return this.recentRevisions(n * 4).filter((r) => r.raw && r.after && !r.translated && this.privacy.shareable(r.raw) && this.privacy.shareable(r.after)).slice(0, n);
  }

  revisionResult(requestId) {
    const r = this.db.prepare('SELECT * FROM revisions WHERE request_id = ?').get(requestId);
    return r ? { text: r.after, rule: r.rule_id && !r.undone ? this.db.prepare('SELECT id, text FROM rules WHERE id = ?').get(r.rule_id) : null, revisionId: r.id } : null;
  }
  commitRevision({ requestId, dictationId, raw, before, instruction, text, rule, replaces, translated = false }) {
    // A revision of a translation teaches nothing about Chinese polishing: no rule, no example.
    if (translated) { rule = null; replaces = null; }
    this.db.exec('BEGIN');
    try {
      let result = this.revisionResult(requestId);
      if (result) { this.db.exec('COMMIT'); return result; }
      const old = replaces ? this.db.prepare("SELECT id FROM rules WHERE id = ? AND status = 'active'").get(replaces) : null;
      const existing = rule ? this.db.prepare("SELECT id FROM rules WHERE text = ? AND status = 'active'").get(rule) : null;
      const ruleId = rule ? this.addRule(rule) : null;
      if (old && old.id !== ruleId && ruleId) this.setRule(old.id, { status: 'replaced' });
      const id = this.addRevision({ dictationId, raw, before, instruction, after: text, ruleId });
      this.db.prepare('UPDATE revisions SET request_id = ?, replaces_rule_id = ?, created_rule = ?, translated = ? WHERE id = ?').run(requestId, old && old.id !== ruleId && ruleId ? old.id : null, ruleId && !existing ? 1 : 0, translated ? 1 : 0, id);
      if (translated) this.db.prepare('UPDATE dictations SET translated = ? WHERE id = ?').run(text, dictationId);
      else this.logPolish(dictationId, text, null);
      result = this.revisionResult(requestId);
      this.db.exec('COMMIT'); return result;
    } catch(e) { this.db.exec('ROLLBACK'); throw e; }
  }
  undoRevision(id) {
    this.db.exec('BEGIN');
    try {
      const r = this.db.prepare('SELECT * FROM revisions WHERE id = ?').get(id);
      if (!r || r.undone) { this.db.exec('COMMIT'); return; }
      const later = r.rule_id && this.db.prepare('SELECT id FROM revisions WHERE id > ? AND undone = 0 AND (rule_id = ? OR replaces_rule_id = ?)').get(id, r.rule_id, r.rule_id);
      if (later) throw Object.assign(new Error('请先撤销后续偏好修改'), {status:409});
      if (r.rule_id && r.created_rule) this.setRule(r.rule_id, {status:'rejected'});
      if (r.replaces_rule_id) this.setRule(r.replaces_rule_id, {status:'active'});
      this.db.prepare('UPDATE revisions SET undone = 1 WHERE id = ?').run(id);
      this.db.exec('COMMIT');
    } catch(e) { this.db.exec('ROLLBACK'); throw e; }
  }
  // Forgetting (learning step 8), on the dictation count as clock (librime): a learned item's
  // score is exp(-dictations since its last hit or sighting / 300) x (1 + hits) - 3 x undone; below
  // 0.2 and 60 days without a hit it goes inactive (not deleted, not a tombstone: learned again,
  // it comes back). Items the user added by hand never decay.
  decay(now = Date.now()) {
    const seq = Number(this.meta('dictation_seq') || 0);
    const stale = (r) => {
      const last = Math.max(r.last_hit || 0, r.last_seen || 0, r.first_seen || 0);
      const score = Math.exp(-Math.max(0, seq - (r.last_seq || 0)) / DECAY_DICTATIONS) * (1 + (r.hits || 0)) - 3 * (r.undone || 0);
      return score < DECAY_SCORE && now - last >= DECAY_DAYS * 86400e3;
    };
    let n = 0;
    for (const [table, extra] of [['corrections', 'AND manual = 0'], ['blacklist', '']]) {
      for (const r of this.db.prepare(`SELECT id, hits, undone, last_hit, last_seen, first_seen, last_seq FROM ${table} WHERE status = 'active' ${extra}`).all()) {
        if (stale(r)) { this.db.prepare(`UPDATE ${table} SET status = 'inactive' WHERE id = ?`).run(r.id); n++; }
      }
    }
    if (n) { this._active = null; this._bl = null; }
    return n;
  }

  prune(now = Date.now()) {
    this.decay(now);
    this.db.prepare('DELETE FROM dictations WHERE created_at < ?').run(now - RETENTION_DAYS * 86400e3);
    // Rules are durable preferences; revision examples have the same 90-day retention as transcripts.
    this.db.prepare('DELETE FROM revisions WHERE created_at < ?').run(now - RETENTION_DAYS * 86400e3);
    this.db.prepare('DELETE FROM polish_failures WHERE at < ?').run(now - RETENTION_DAYS * 86400e3);
    // Edit signals (the examples' and rules' material) go with their dictations.
    this.db.prepare('DELETE FROM edit_signals WHERE created_at < ?').run(now - RETENTION_DAYS * 86400e3);
  }

  list() {
    return {
      rules: this.db.prepare("SELECT id, text, status, hits, source, created_at FROM rules WHERE status <> 'replaced' ORDER BY status, id DESC").all(),
      revisions: this.recentRevisions(30),
      terms: this.db.prepare('SELECT id, term, category, lang, variants, weight, local_only, enabled, source, hits FROM terms ORDER BY weight DESC, hits DESC, term').all(),
      corrections: this.db.prepare('SELECT id, wrong, right, count, status, last_seen, hits, undone, days, first_seen, last_hit FROM corrections ORDER BY status, last_seen DESC').all(),
      blacklist: this.db.prepare('SELECT id, text, count, days, status, hits, undone, last_seen, last_hit FROM blacklist ORDER BY status, last_seen DESC').all(),
      learning: { signals: this.signalSummary(), breaker: { A: this.breaker('A'), H: this.breaker('H') }, ladder: this.ladder(), inductions: this.inductionSummary() },
      stats: this.db.prepare(`SELECT count(*) AS dictations, sum(final IS NOT NULL) AS with_feedback,
        avg(ms_whisper) AS ms_whisper, avg(ms_polish) AS ms_polish FROM dictations`).get(),
    };
  }

  upsertTerm({ term, category, weight, local_only, enabled }) {
    this._latin = null;
    term = String(term || '').trim();
    if (this.privacy.restricted(term)) local_only = 1;
    if (!term || term.length > 60) throw Object.assign(new Error('bad term'), { status: 400 });
    this.db.prepare(`
      INSERT INTO terms (term, category, weight, local_only, enabled, source, user_edited, updated_at)
      VALUES (?, ?, ?, ?, ?, 'user', 1, ?)
      ON CONFLICT(term) DO UPDATE SET
        category = coalesce(?, category), weight = coalesce(?, weight), local_only = coalesce(?, local_only),
        enabled = coalesce(?, enabled), user_edited = 1, updated_at = excluded.updated_at`)
      .run(term, category || 'other', weight ?? 2, local_only ?? 1, enabled ?? 1, Date.now(),
        category ?? null, weight ?? null, local_only ?? null, enabled ?? null);
  }

  deleteTerm(id) {
    this._latin = null;
    this.db.prepare('DELETE FROM terms WHERE id = ?').run(id);
  }

  setBlacklist(id, status) {
    if (!['active', 'rejected', 'candidate'].includes(status)) throw Object.assign(new Error('bad status'), { status: 400 });
    this.db.prepare('UPDATE blacklist SET status = ? WHERE id = ?').run(status, id);
    this._bl = null;
  }

  setCorrection(id, status) {
    if (!['active', 'rejected', 'candidate', 'demoted'].includes(status)) throw Object.assign(new Error('bad status'), { status: 400 });
    this.db.prepare('UPDATE corrections SET status = ? WHERE id = ?').run(status, id);
    this._active = null;
  }

  addCorrection(wrong, right) {
    wrong = String(wrong || '').trim(); right = String(right || '').trim();
    if (!wrong || !right || wrong === right) throw Object.assign(new Error('bad correction'), { status: 400 });
    this.db.prepare(`INSERT INTO corrections (wrong, right, count, status, last_seen, first_seen, manual) VALUES (?, ?, ${ACTIVATE_AFTER}, 'active', ?, ?, 1)
      ON CONFLICT(wrong, right) DO UPDATE SET status = 'active', manual = 1, last_seen = excluded.last_seen`).run(wrong, right, Date.now(), Date.now());
    this._active = null;
  }
}
