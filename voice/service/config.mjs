// Settings of one installation (docs/DECISIONS.md 5.19 V6). The defaults are the public
// package's, which Kitestring for Mac runs; a personal install keeps its own values in
// config.json beside the service (or the file DICTATE_CONFIG names), and an environment
// variable of the same meaning wins over both.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const num = (v) => (v === '' || v == null ? NaN : Number(v));
// key: [environment variable, default, kind]; a `path` value may start with ~/.
const KEYS = {
  port: ['DICTATE_PORT', 3005, 'number'],
  whisperUrl: ['WHISPER_URL', 'http://127.0.0.1:3008/inference'],
  asr2Url: ['ASR2_URL', 'http://127.0.0.1:3010/inference'],
  dataDir: ['DICTATE_DATA_DIR', '', 'path'],
  briefFile: ['DICTATE_BRIEF_FILE', '', 'path'],
  // Audio decoding: ffmpeg when named here (also webm/opus from a browser), else macOS afconvert
  // (the iPhone App's m4a and WAV).
  ffmpeg: ['FFMPEG_BIN', '', 'path'],
  claude: ['CLAUDE_BIN', '', 'path'],
  polishModel: ['POLISH_MODEL', 'opus'],
  // Codex (2026-11-16): the polish runs on the Codex login of this Mac when Claude Code is not
  // there, not signed in or (2026-11-20) answering with errors (polishEngine auto), or always
  // (codex). codexModel: a Codex model slug; empty = the user's own Codex default.
  codex: ['CODEX_BIN', '', 'path'],
  codexModel: ['POLISH_CODEX_MODEL', ''],
  // codexTier (2026-11-29): the Codex service tier of a polish. auto = the fastest tier the
  // account's model list offers for that model ("ultrafast"), else the standard one; or a tier id
  // ("ultrafast", "priority", "default").
  codexTier: ['POLISH_CODEX_TIER', 'auto'],
  polishEngine: ['DICTATE_POLISH_ENGINE', 'auto'],
  // Who is dictating, as the polish prompt names them.
  userName: ['DICTATE_USER_NAME', '用户'],
  // Restricted-customer registry (privacy.mjs). Unset: there is none, nothing is restricted. Set
  // but missing or malformed: nothing derived from the dictionary leaves the Mac (fail closed).
  restrictedFile: ['DICTATE_RESTRICTED_FILE', '', 'path'],
  // Learning from the user's edits (2026-11-07, lexicon.mjs): the cold-start ladder. Word
  // corrections (class A) are always on. Polish examples retrieved from earlier edits once this
  // many final texts are in; induced polish rules and the hallucination blacklist once that many
  // and each item passed its replay check. Retrieval and rules failed or did not reach their
  // replay gates on 11-07 (tests/evidence/voice-learn-2026-11-07.txt) and are off by default.
  learnRetrieval: ['DICTATE_LEARN_RETRIEVAL', false, 'bool'],
  learnRetrievalMinFinals: ['DICTATE_LEARN_RETRIEVAL_MIN_FINALS', 30, 'number'],
  learnRules: ['DICTATE_LEARN_RULES', false, 'bool'],
  learnBlacklist: ['DICTATE_LEARN_BLACKLIST', true, 'bool'],
  learnRulesMinFinals: ['DICTATE_LEARN_RULES_MIN_FINALS', 100, 'number'],
};

const expand = (p) => (p.startsWith('~/') ? path.join(os.homedir(), p.slice(2)) : p);

function convert(kind, value) {
  if (kind === 'number') { const n = num(value); return Number.isFinite(n) ? n : undefined; }
  if (kind === 'bool') return value === true || /^(1|true|yes|on)$/i.test(String(value)) ? true : value === false || /^(0|false|no|off)$/i.test(String(value)) ? false : undefined;
  if (kind === 'list') return (Array.isArray(value) ? value : String(value).split(',')).map((s) => String(s).trim().toLowerCase()).filter(Boolean);
  const s = String(value);
  return kind === 'path' ? expand(s) : s;
}

// Claude Code where its installers put it: the native installer, Homebrew, npm's usual prefixes.
export function findClaude(home = os.homedir(), exists = fs.existsSync) {
  return [path.join(home, '.local/bin/claude'), '/opt/homebrew/bin/claude', '/usr/local/bin/claude', path.join(home, '.claude/local/claude'), path.join(home, '.npm-global/bin/claude')]
    .find((p) => exists(p)) || '';
}

// Codex where its installers put it: the standalone installer, Homebrew, npm's usual prefixes.
export function findCodex(home = os.homedir(), exists = fs.existsSync) {
  return [path.join(home, '.local/bin/codex'), '/opt/homebrew/bin/codex', '/usr/local/bin/codex', path.join(home, '.npm-global/bin/codex')]
    .find((p) => exists(p)) || '';
}

export const POLISH_ENGINES = ['auto', 'claude', 'codex'];

export function loadConfig({ here, env = process.env, home = os.homedir(), exists = fs.existsSync } = {}) {
  const file = env.DICTATE_CONFIG ? expand(env.DICTATE_CONFIG) : here ? path.join(here, 'config.json') : '';
  let fromFile = {};
  if (file && exists(file)) {
    try { fromFile = JSON.parse(fs.readFileSync(file, 'utf8')); }
    catch (e) { throw new Error(`config ${file}: ${e.message}`); }
    const unknown = Object.keys(fromFile).filter((k) => !(k in KEYS) && !k.startsWith('_'));
    if (unknown.length) throw new Error(`config ${file}: unknown ${unknown.join(', ')}`);
  }
  const cfg = { file: file && exists(file) ? file : '', set: new Set() };
  for (const [key, [name, fallback, kind]] of Object.entries(KEYS)) {
    let value;
    if (env[name] != null && env[name] !== '') value = convert(kind, env[name]);
    else if (fromFile[key] != null) value = convert(kind, fromFile[key]);
    if (value !== undefined) cfg.set.add(key);
    cfg[key] = value ?? (kind === 'list' ? [] : fallback);
  }
  if (here) {
    if (!cfg.dataDir) cfg.dataDir = path.join(here, 'data');
    if (!cfg.briefFile) cfg.briefFile = path.join(here, 'lexicon', 'brief.json');
  }
  // A configured path that is not there is no Claude Code (the polish says so), not a guess elsewhere.
  if (cfg.set.has('claude')) { if (!exists(cfg.claude)) cfg.claude = ''; }
  else cfg.claude = ''; // Explicit opt-in via CLAUDE_BIN.
  if (cfg.set.has('codex')) { if (!exists(cfg.codex)) cfg.codex = ''; }
  else cfg.codex = ''; // Explicit opt-in via CODEX_BIN.
  if (!POLISH_ENGINES.includes(cfg.polishEngine)) throw new Error(`config: polishEngine must be one of ${POLISH_ENGINES.join(', ')}`);
  return cfg;
}

// The Codex service tier of a polish (2026-11-29). `auto`: "ultrafast" when this account's model
// list (Codex's own cache, ~/.codex/models_cache.json) offers it for the polish model (empty: the
// `model` of ~/.codex/config.toml), else nothing (Codex's standard speed; "priority" costs extra
// usage, so it is never chosen by itself). A tier id is used as given; "default" = standard.
export function codexTier(tier, model, { home = os.homedir(), read = (p) => fs.readFileSync(p, 'utf8') } = {}) {
  if (tier && tier !== 'auto') return tier === 'default' ? null : tier;
  const codexHome = process.env.CODEX_HOME || path.join(home, '.codex');
  let slug = model;
  if (!slug) {
    try { slug = /^\s*model\s*=\s*"([^"]+)"/m.exec(read(path.join(codexHome, 'config.toml')))?.[1] || ''; } catch { slug = ''; }
  }
  if (!slug) return null;
  try {
    const models = JSON.parse(read(path.join(codexHome, 'models_cache.json'))).models;
    const entry = Array.isArray(models) ? models.find((m) => m?.slug === slug) : null;
    const tiers = entry?.service_tiers ?? entry?.supported_service_tiers ?? [];
    return Array.isArray(tiers) && tiers.some((t) => (t?.id ?? t) === 'ultrafast') ? 'ultrafast' : null;
  } catch { return null; }
}
