import fs from 'node:fs/promises';
import path from 'node:path';
import os from 'node:os';
import {execFile} from 'node:child_process';
import {promisify} from 'node:util';
import {root, dataDir, loadConfig} from './guardian.mjs';
const exec = promisify(execFile);
const domain = `gui/${process.getuid()}`;
const label = 'org.kitestring.exit-node-guardian';
const watcher = label + '.watchdog';
const agents = path.join(os.homedir(), 'Library/LaunchAgents');
const esc = s => String(s).replaceAll('&','&amp;').replaceAll('<','&lt;').replaceAll('>','&gt;').replaceAll('"','&quot;');
const launch = async (...args) => exec('/bin/launchctl',args,{timeout:15000,killSignal:'SIGKILL'});
function plist(name, args, keepAlive) {
  return `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>${name}</string>
<key>ProgramArguments</key><array>${args.map(v=>`<string>${esc(v)}</string>`).join('')}</array>
<key>RunAtLoad</key><true/>
${keepAlive ? '<key>KeepAlive</key><true/><key>ThrottleInterval</key><integer>10</integer>' : '<key>StartInterval</key><integer>60</integer>'}
<key>WorkingDirectory</key><string>${esc(root)}</string>
<key>EnvironmentVariables</key><dict><key>PATH</key><string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin</string><key>TAILSCALE_BE_CLI</key><string>1</string></dict>
<key>ProcessType</key><string>Background</string>
<key>ExitTimeOut</key><integer>10</integer>
<key>StandardOutPath</key><string>/dev/null</string>
<key>StandardErrorPath</key><string>${esc(path.join(dataDir,'service-errors.log'))}</string>
</dict></plist>\n`;
}
async function unload(name) {
  let pid;
  try { const {stdout} = await launch('print',`${domain}/${name}`); pid = Number(stdout.match(/\n\s*pid = (\d+)/)?.[1]); }
  catch (error) {
    if (String(error.stderr).includes('Could not find service')) return;
    throw error;
  }
  await launch('bootout',`${domain}/${name}`);
  // bootout may return before a running job has actually terminated.
  if (pid) {
    const deadline = Date.now() + 20000;
    while (true) {
      try { process.kill(pid, 0); }
      catch (error) { if (error.code === 'ESRCH') break; throw error; }
      if (Date.now() > deadline) throw new Error(`Timed out unloading ${name}`);
      await new Promise(r=>setTimeout(r,250));
    }
  }
  await new Promise(r=>setTimeout(r,500));
}
async function main() {
  const command = process.argv[2];
  if (command === 'watch') {
    // A second launchd job restarts the main job if its heartbeat stalls.
    // It never loads a model or requires network access.
    try {
      const stat = await fs.stat(path.join(dataDir,'service-errors.log'));
      if (stat.size > 2 * 1024 * 1024) await fs.truncate(path.join(dataDir,'service-errors.log'),0);
    } catch (e) { if (e.code !== 'ENOENT') throw e; }
    let age = Infinity;
    try {
      const state = JSON.parse(await fs.readFile(path.join(dataDir,'state.json'),'utf8'));
      const heartbeat = Date.parse(state.heartbeatAt);
      if (Number.isFinite(heartbeat)) age = Date.now()-heartbeat;
    } catch (e) { if (e.code !== 'ENOENT' && !(e instanceof SyntaxError)) throw e; }
    if (age > 180000) {
      // Only restart an already loaded service; respect an explicit stop/uninstall.
      await launch('print',`${domain}/${label}`);
      await launch('kickstart','-k',`${domain}/${label}`);
    }
    return;
  }
  if (!['install','uninstall'].includes(command)) throw new Error('Use install, uninstall or watch');
  if (command === 'install') await loadConfig();
  await fs.mkdir(agents,{recursive:true});
  await fs.mkdir(dataDir,{recursive:true,mode:0o700});
  await unload(watcher);
  await unload(label);
  let nodeBinary = process.execPath;
  for (const candidate of ['/opt/homebrew/bin/node', '/usr/local/bin/node']) {
    try { if (await fs.realpath(candidate) === await fs.realpath(process.execPath)) { nodeBinary = candidate; break; } }
    catch (e) { if (e.code !== 'ENOENT') throw e; }
  }
  for (const name of [label,watcher]) {
    const file = path.join(agents,name+'.plist');
    if (command === 'uninstall') {
      await fs.rm(file,{force:true});
    } else {
      const args = name === label ? [nodeBinary,path.join(root,'guardian.mjs'),'run'] : [nodeBinary,path.join(root,'service.mjs'),'watch'];
      const tmp = file+'.tmp';
      await fs.writeFile(tmp,plist(name,args,name===label),{mode:0o644});
      await fs.rename(tmp,file);
      await exec('/usr/bin/plutil',['-lint',file]);
      await launch('enable',`${domain}/${name}`);
      await launch('bootstrap',domain,file);
      // Give the main service time to establish its first heartbeat.
      if (name === label) await new Promise(r=>setTimeout(r,12000));
    }
  }
  console.log(command === 'install' ? 'Installed and started guardian + heartbeat watchdog.' : 'Removed launchd jobs; Tailscale selection and logs preserved.');
}
main().catch(error=>{console.error(error);process.exitCode=1;});
