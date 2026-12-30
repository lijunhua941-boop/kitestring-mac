import {makeIO,atomic,root} from './guardian.mjs';
import fs from 'node:fs/promises';
import path from 'node:path';
const c=JSON.parse(await fs.readFile(path.join(root,'config.example.json')));
c.tailscale=process.argv[2] || c.tailscale;
c.recheckMs=600000;
const io=makeIO(c);
const s=await io.status();
if(s.BackendState!=='Running') throw Error('Connect Tailscale first');
// This owner's exit nodes, in order of preference: [["name","tailnet ip"], …]. Never in the repository.
const exits=JSON.parse(await fs.readFile(path.join(root,'exits.local.json')));
if(!Array.isArray(exits)||!exits.length) throw Error('exits.local.json needs at least one [name, ip]');
c.nodes=exits.map(([name,ip])=>{
  const peer=Object.values(s.Peer).find(p=>p.ExitNodeOption && p.TailscaleIPs.includes(ip));
  if(!peer?.ID) throw Error('Missing exit node '+name+' '+ip);
  return {name,ip,id:peer.ID};
});
await atomic(path.join(root,'config.local.json'),c);
if(!s.ExitNodeStatus?.ID && process.argv.includes('--enable')) await io.setExit(c.nodes[0].ip);
else if(s.ExitNodeStatus?.ID && !c.nodes.some(n=>n.id===s.ExitNodeStatus.ID)) throw Error('Unmanaged exit selected');
