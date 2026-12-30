import fs from 'node:fs/promises';
import path from 'node:path';
import os from 'node:os';
import net from 'node:net';
import {fileURLToPath} from 'node:url';
import {execFile} from 'node:child_process';
import {promisify} from 'node:util';
import {Guardian, freshState} from './engine.mjs';
const exec = promisify(execFile);
export const root = path.dirname(fileURLToPath(import.meta.url));
export const dataDir = path.join(os.homedir(), 'Library/Application Support/ExitNodeGuardian');
const stateFile = path.join(dataDir, 'state.json');
const logFile = path.join(dataDir, 'events.jsonl');
export async function atomic(file, value) {
  const tmp = `${file}.${process.pid}.tmp`;
  await fs.writeFile(tmp, JSON.stringify(value, null, 2) + '\n', {mode: 0o600});
  await fs.rename(tmp, file);
}
export async function loadConfig() {
  const c = JSON.parse(await fs.readFile(path.join(root, 'config.local.json'), 'utf8'));
  if (!path.isAbsolute(c.tailscale) || c.nodes?.length !== 3 || new Set(c.nodes.map(n=>n.id)).size !== 3 ||
      !c.nodes.every(n=>typeof n.id === 'string' && n.id && typeof n.name === 'string' && net.isIP(n.ip)) ||
      !Array.isArray(c.probes) || c.probes.length < 2 || !c.probes.every(p=>new URL(p.url).protocol === 'https:' && Number.isInteger(p.status))) {
    throw new Error('Invalid config: expected absolute CLI, three distinct nodes, and HTTPS probes');
  }
  for (const field of ['recheckMs','intervalMs','failureThreshold','cooldownMs','settleMs','commandTimeoutMs','probeTimeoutMs','quorum','lockPort']) {
    if (!Number.isSafeInteger(c[field]) || c[field] < 1) throw new Error(`Invalid ${field}`);
  }
  if (c.quorum > c.probes.length || c.lockPort > 65535) throw new Error('Invalid quorum/port');
  return c;
}
export function makeIO(c) {
  let lastLogKey = '', lastLogAt = 0;
  const run = async (binary, args, timeout = c.commandTimeoutMs) => {
    const {stdout} = await exec(binary, args, {timeout, killSignal: 'SIGKILL', maxBuffer: 1024 * 1024,
      env: {...process.env, TAILSCALE_BE_CLI: '1'}, encoding: 'utf8'});
    return stdout;
  };
  return {
    now: Date.now,
    sleep: ms => new Promise(resolve => setTimeout(resolve, ms)),
    status: async () => JSON.parse(await run(c.tailscale, ['status', '--json'])),
    setExit: ip => run(c.tailscale, ['set', `--exit-node=${ip}`]),
    ping: async ip => {
      try { await run(c.tailscale, ['ping','--c=1','--until-direct=false','--timeout=4s',ip], 6000); return true; }
      catch { return false; }
    },
    probe: async () => {
      const results = await Promise.all(c.probes.map(async p => {
        try {
          const output = await run('/usr/bin/curl', ['--disable','--noproxy','*','--silent','--show-error',
            '--connect-timeout','4','--max-time',String(c.probeTimeoutMs / 1000),
            '--output','/dev/null','--write-out','%{http_code}',p.url], c.probeTimeoutMs + 1000);
          return {host: new URL(p.url).hostname, ok: Number(output) === p.status, status: Number(output)};
        } catch (error) { return {host: new URL(p.url).hostname, ok: false, error: String(error.code || 'timeout')}; }
      }));
      return {ok: results.filter(r=>r.ok).length >= c.quorum, results};
    },
    save: async (state, extra) => {
      const now = Date.now();
      const record = {...state, ...extra, heartbeatAt: new Date(now).toISOString(), pid: process.pid};
      await atomic(stateFile, record);
      const key = `${state.phase}:${state.observed}:${extra.error || ''}`;
      if (key !== lastLogKey || now - lastLogAt > 300000) {
        try {
          const stat = await fs.stat(logFile);
          if (stat.size > 2 * 1024 * 1024) await fs.rename(logFile, logFile + '.1');
        } catch (error) { if (error.code !== 'ENOENT') throw error; }
        await fs.appendFile(logFile, JSON.stringify(record) + '\n', {mode: 0o600});
        lastLogKey = key; lastLogAt = now;
      }
    }
  };
}
async function readState() {
  try { return JSON.parse(await fs.readFile(stateFile, 'utf8')); }
  catch (e) { if (e.code === 'ENOENT') return freshState(); throw e; }
}
async function main() {
  const command = process.argv[2] || 'run';
  if (command === 'status') {
    const state = await readState();
    console.log(JSON.stringify({...state, heartbeatAgeSeconds: state.heartbeatAt ? Math.round((Date.now()-Date.parse(state.heartbeatAt))/1000) : null},null,2));
    return;
  }
  const c = await loadConfig(), io = makeIO(c);
  if (command === 'check') {
    const [status, probe] = await Promise.all([io.status(),io.probe()]);
    console.log(JSON.stringify({backend:status.BackendState, selected:status.ExitNodeStatus, probe,
      nodes:c.nodes.map(n=>({...n, online:Object.values(status.Peer || {}).find(p=>p.ID===n.id)?.Online ?? null}))},null,2));
    return;
  }
  if (command !== 'run') throw new Error('Use run, status or check');
  // Kernel-released singleton: no stale PID files after a crash, no request API.
  const lock = net.createServer(socket=>socket.destroy());
  await new Promise((resolve,reject)=>{lock.once('error',reject);lock.listen(c.lockPort,'127.0.0.1',resolve);});
  await fs.mkdir(dataDir,{recursive:true,mode:0o700});
  let state;
  try { state = await readState(); }
  catch (error) {
    // Preserve corrupt data for inspection; safely restart observation.
    await fs.rename(stateFile, `${stateFile}.corrupt-${Date.now()}`);
    state = freshState();
  }
  state = {...freshState(), ...state};
  // Do not import transient diagnostic fields back into persistent engine state.
  state = Object.fromEntries(Object.keys(freshState()).map(k=>[k,state[k]]));
  if (state.pending && (!c.nodes.some(n=>n.id===state.pending.from) || !c.nodes.some(n=>n.id===state.pending.to))) throw new Error('Pending switch does not match config');
  const guardian = new Guardian(c,io,state);
  let stopping = false;
  process.on('SIGTERM',()=>{stopping = true;});
  process.on('SIGINT',()=>{stopping = true;});
  while (!stopping) {
    try { await guardian.tick(); }
    catch (error) { await guardian.emit('error',{error: String(error.message).slice(0,500)}); }
    if (!stopping) await io.sleep(c.intervalMs);
  }
  lock.close();
}
if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const fatal = error => { console.error(new Date().toISOString(), String(error?.stack || error)); process.exit(1); };
  process.on('uncaughtException',fatal);
  process.on('unhandledRejection',fatal);
  main().catch(fatal);
}
