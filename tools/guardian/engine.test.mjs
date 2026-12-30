import test from 'node:test';
import assert from 'node:assert/strict';
import {Guardian,freshState} from './engine.mjs';
function fixture() {
  const c = {nodes:[{id:'ec',ip:'100.64.0.1',name:'EC'},{id:'us',ip:'100.64.0.2',name:'US'}],failureThreshold:3,cooldownMs:120000,settleMs:5};
  const env = {id:'ec', healthy:false,online:true,ping:true,time:1000000,backend:'Running',switches:[], records:[]};
  const io = {
    now:()=>env.time, sleep:async()=>{},
    status:async()=>({BackendState:env.backend,ExitNodeStatus:env.id ? {ID:env.id} : null,Peer:{p:{ID:'us',ExitNodeOption:true,Online:env.online},q:{ID:'ec',ExitNodeOption:true,Online:true}}}),
    probe:async()=>({ok:typeof env.healthy === 'function' ? env.healthy() : env.healthy}),
    ping:async()=>env.ping,
    setExit:async ip=>{env.switches.push(ip);env.id=c.nodes.find(n=>n.ip===ip).id;},
    save:async s=>env.records.push(structuredClone(s))
  };
  return {c,env,io,g:new Guardian(c,io)};
}
test('Healthy connection stays on manually chosen node',async()=>{
  const {env,g}=fixture();env.id='us';env.healthy=true;
  for(let i=0;i<5;i++) await g.tick();
  assert.deepEqual(env.switches,[]);assert.equal(g.s.phase,'healthy');
});
test('Three consecutive failures trigger switch, verified using HTTPS',async()=>{
  const {env,g}=fixture();env.healthy=()=>env.id==='us';
  await g.tick();await g.tick();assert.deepEqual(env.switches,[]);
  await g.tick();assert.deepEqual(env.switches,['100.64.0.2']);assert.equal(g.s.phase,'failover-verified');
  assert.equal(g.s.pending,null);
});
test('A good cycle resets the consecutive failure count',async()=>{
  const {env,g}=fixture();await g.tick();await g.tick();env.healthy=true;await g.tick();env.healthy=false;await g.tick();
  assert.equal(g.s.failures,1);assert.deepEqual(env.switches,[]);
});
test('Offline and unreachable backup is never selected',async()=>{
  const {env,g}=fixture();env.online=false;env.ping=false;
  for(let i=0;i<5;i++)await g.tick();
  assert.equal(g.s.phase,'no-backup');assert.deepEqual(env.switches,[]);
});
test('Stale offline control-plane bit does not exclude pingable backup',async()=>{
  const {env,g}=fixture();env.online=false;env.healthy=()=>env.id==='us';
  for(let i=0;i<3;i++)await g.tick();
  assert.equal(g.s.phase,'failover-verified');
});
test('Online backup may be tried when ping is filtered',async()=>{
  const {env,g}=fixture();env.ping=false;env.healthy=()=>env.id==='us';
  for(let i=0;i<3;i++)await g.tick();assert.equal(g.s.phase,'failover-verified');
});
test('Bad backup rolls back and cooldown prevents a switching loop',async()=>{
  const {env,g}=fixture();for(let i=0;i<8;i++)await g.tick();
  assert.deepEqual(env.switches,['100.64.0.2','100.64.0.1']);assert.equal(g.s.phase,'cooldown');
  env.time+=120001;env.healthy=()=>env.id==='us';await g.tick();assert.equal(g.s.phase,'failover-verified');
});
test('None or unmanaged selection pauses',async()=>{
  for(const id of [null,'other']) {const {env,g}=fixture();env.id=id;await g.tick();assert.equal(g.s.phase,'paused');assert.deepEqual(env.switches,[]);}
});
test('Stopped or logged-out Tailscale is not reconfigured',async()=>{
  const {env,g}=fixture();env.backend='NeedsLogin';await g.tick();assert.equal(g.s.phase,'waiting-tailscale');assert.deepEqual(env.switches,[]);
});
test('Manual selection during a candidate ping is respected',async()=>{
  const {env,io,g}=fixture();io.ping=async()=>{env.id=null;return true;};
  for(let i=0;i<3;i++)await g.tick();assert.deepEqual(env.switches,[]);
});
test('Manual selection during verification prevents rollback',async()=>{
  const {env,io,g}=fixture();io.setExit=async ip=>{env.switches.push(ip);env.id=null;};
  for(let i=0;i<3;i++)await g.tick();assert.deepEqual(env.switches,['100.64.0.2']);assert.equal(g.s.pending,null);
});
test('Restart during a successful transaction verifies and keeps candidate',async()=>{
  const {c,env,io}=fixture();env.id='us';env.healthy=true;
  const g=new Guardian(c,io,{...freshState(),pending:{from:'ec',to:'us'}});
  await g.tick();assert.equal(g.s.phase,'failover-verified');assert.deepEqual(env.switches,[]);
});
test('Restart during a failed transaction rolls back original',async()=>{
  const {c,env,io}=fixture();env.id='us';
  const g=new Guardian(c,io,{...freshState(),pending:{from:'ec',to:'us'}});
  await g.tick();assert.deepEqual(env.switches,['100.64.0.1']);
});
test('A set failure retains the persisted journal',async()=>{
  const {io,g,env}=fixture();io.setExit=async()=>{throw new Error('permission denied');};
  await g.tick();await g.tick();await assert.rejects(g.tick(),/permission denied/);
  assert.equal(env.records.at(-1).pending.to,'us');
  await g.tick();assert.equal(g.s.pending,null);
});
test('Failure to persist intent prevents network mutation',async()=>{
  const {io,g,env}=fixture();await g.tick();await g.tick();
  const save=io.save;io.save=async s=>{if(s.pending)throw new Error('disk full');await save(s);};
  await assert.rejects(g.tick(),/disk full/);assert.deepEqual(env.switches,[]);
});
test('Failover also works from secondary back to primary',async()=>{
  const {env,g}=fixture();env.id='us';env.healthy=()=>env.id==='ec';
  for(let i=0;i<3;i++)await g.tick();
  assert.deepEqual(env.switches,['100.64.0.1']);assert.equal(g.s.phase,'failover-verified');
});
test('Healthy HTTPS wins over a stale offline status',async()=>{
  const {env,g}=fixture();env.online=false;env.ping=false;env.healthy=true;
  for(let i=0;i<5;i++)await g.tick();assert.deepEqual(env.switches,[]);assert.equal(g.s.phase,'healthy');
});
function triple(){
  const f=fixture();
  f.c.nodes.push({id:'cl',name:'CL',ip:'100.64.0.3'});
  f.c.recheckMs=600000;
  const status=f.io.status;
  f.io.status=async()=>{const s=await status();s.Peer.r={ID:'cl',Online:true,ExitNodeOption:true};return s};
  return f;
}
async function cycle(g){for(let i=0;i<3;i++)await g.tick()}
test('third after bad HTTPS',async()=>{
  const {g,env}=triple();env.healthy=()=>env.id==='cl';await cycle(g);
  assert.deepEqual(env.switches,['100.64.0.2','100.64.0.3']);assert.equal(g.s.phase,'failover-verified');
});
test('third after CLI refusal',async()=>{
  const {g,env,io}=triple();const set=io.setExit;
  io.setExit=async ip=>{if(ip.endsWith('.2'))throw Error('unavailable');await set(ip)};
  env.healthy=()=>env.id==='cl';await cycle(g);assert.equal(env.id,'cl');
});
test('all down restores original',async()=>{
  const {g,env}=triple();await cycle(g);assert.equal(env.id,'ec');assert.equal(env.switches.length,3);
});
test('primary returns after three pings',async()=>{
  const {g,env}=triple();env.id='cl';env.healthy=true;await cycle(g);assert.equal(env.id,'ec');
});
test('failed recovery keeps working backup and delays retry',async()=>{
  const {g,env}=triple();env.id='cl';env.healthy=()=>env.id==='cl';await cycle(g);await cycle(g);
  assert.equal(env.id,'cl');assert.equal(env.switches.length,2);
});
test('new outage bypasses previous successful switch cooldown',async()=>{
  const {g,env}=triple();env.healthy=()=>env.id==='us';await cycle(g);
  env.healthy=()=>env.id==='cl';await cycle(g);assert.equal(env.id,'cl');
});

test('outage evidence starts after a pause and covers alternating errors, independent of the last good probe',async()=>{
  const {env,g,io}=fixture();
  const records=[];
  io.save=async (s,extra)=>records.push({...s,...extra});
  env.healthy=true; await g.tick();
  env.id=null; env.time+=3600000; await g.tick();
  assert.equal(records.at(-1).unverifiedSince,null);
  env.id='ec';env.healthy=false;env.time+=15000;await g.tick();
  const start=env.time;
  assert.equal(records.at(-1).unverifiedSince,start);
  for(let n=1;n<=41;n++){
    env.time+=15000;
    await g.emit(n%2?'degraded':'error');
    const sample=records.at(-1);
    assert.equal(sample.observedAt-sample.unverifiedSince,n*15000);
    assert.equal(sample.observedAt-sample.unverifiedSince>600000,n>40);
  }
  env.time+=15000;await g.emit('failover-verified');
  assert.equal(records.at(-1).unverifiedSince,null);
  assert.equal(env.switches.length,0);
});
test('sleep, a clock jump backwards, restart and a new selection break continuous error evidence',async()=>{
  const {env,g,io,c}=fixture();
  let last;
  io.save=async (s,extra)=>{last={...s,...extra}};
  await g.emit('error');
  env.time+=120000;await g.emit('error');
  assert.equal(last.observedAt-last.unverifiedSince,120000);
  for(const delta of [120001,-1]){
    env.time+=delta;await g.emit('error');
    assert.equal(last.observedAt,last.unverifiedSince);
  }
  env.time+=15000;
  const next=new Guardian(c,io,structuredClone(g.s));
  await next.emit('error');
  assert.equal(last.observedAt,last.unverifiedSince);
  env.time+=15000;await next.emit('selection-changed');
  assert.equal(last.unverifiedSince,null);
  env.time+=15000;await next.emit('error');
  assert.equal(last.observedAt,last.unverifiedSince);
  env.time+=15000;env.healthy=true;await next.tick();
  assert.equal(last.unverifiedSince,null);
});

test('a success before a large backwards jump cannot hide later errors',async()=>{
  const {env,g,io}=fixture();
  let last;
  io.save=async (s,extra)=>{last={...s,...extra}};
  env.healthy=true;await g.tick();
  env.time-=900000;
  const first=env.time;
  for(let i=0;i<=11;i++){
    env.time=first+i*60000;
    await g.emit('error');
  }
  assert.equal(last.observedAt-last.unverifiedSince,660000);
  assert.ok(last.lastSuccessAt>env.time);
  env.id='us'; env.healthy=false; await g.tick();
  assert.equal(last.unverifiedSince,env.time);
});

test('repeated CLI refusals at the original exit keep outage evidence across cooldowns',async()=>{
  const {env,g,io}=triple();
  const start=env.time;
  let attempts=0, sample;
  io.save=async (s,extra)=>{sample={...structuredClone(s),...extra}};
  io.setExit=async()=>{attempts++;throw Error('permission denied')};
  for(let i=0;i<=48;i++){
    try { await g.tick(); }
    catch (error) { assert.match(error.message,/permission denied/);await g.emit('error'); }
    assert.equal(sample.unverifiedSince,start);
    assert.equal(env.id,'ec');
    env.time+=15000;
  }
  assert.ok(attempts>=10);
  assert.ok(sample.observedAt-sample.unverifiedSince>600000);
  env.healthy=true;await g.tick();await g.tick();
  assert.equal(sample.unverifiedSince,null);
});
test('manual changes after CLI refusal clear the failure run without a rollback',async()=>{
  const {g,env,io}=triple();
  io.setExit=async()=>{throw Error('permission denied')};
  await assert.rejects(cycle(g),/permission denied/);
  assert.equal(g.s.pending.to,'cl');
  env.id='us';env.time+=15000;
  await g.tick();
  assert.equal(g.s.phase,'selection-changed');
  assert.equal(g.s.pending,null);assert.equal(g.unverifiedSince,null);
  await g.tick();
  assert.equal(g.unverifiedSince,env.time);
  assert.equal(g.s.failures,1);
  assert.deepEqual(env.switches,[]);
});
test('timed-out switch that took effect is verified on the next tick',async()=>{
  const {g,env,io}=fixture();
  io.setExit=async()=>{throw Error('timeout')};
  await assert.rejects(cycle(g),/timeout/);
  env.id='us';env.healthy=true;env.time+=15000;
  await g.tick();
  assert.equal(g.s.phase,'failover-verified');assert.equal(g.s.pending,null);
  assert.equal(g.unverifiedSince,null);assert.deepEqual(env.switches,[]);
});

test('restart drops a rejected intent without reapplying it or inheriting outage duration',async()=>{
  const {c,g,env,io}=fixture();
  io.setExit=async()=>{throw Error('rejected')};
  await assert.rejects(cycle(g),/rejected/);
  env.time+=720000;
  const resumed=new Guardian(c,io,env.records.at(-1));
  await resumed.tick();
  assert.equal(resumed.s.pending,null);
  assert.equal(resumed.s.phase,'set-failed');
  assert.equal(resumed.unverifiedSince,env.time);
  assert.deepEqual(env.switches,[]);
});
test('losing status immediately after a rejected set does not interrupt observations',async()=>{
  const {g,env,io}=fixture();
  const status=io.status;
  const start=env.time;await g.tick();env.time+=15000;
  io.setExit=async()=>{io.status=async()=>{throw Error('unavailable')};throw Error('rejected')};
  await g.tick();await assert.rejects(g.tick(),/unavailable/);await g.emit('error');
  io.status=status;env.time+=15000;await g.tick();
  assert.equal(g.s.phase,'set-failed');assert.equal(g.unverifiedSince,start);
});
test('rollback that took effect after a timeout preserves evidence without replay',async()=>{
  const {g,env,io}=fixture();
  const start=env.time;const set=io.setExit;
  io.setExit=async ip=>{await set(ip);if(env.id==='ec')throw Error('timeout')};
  await assert.rejects(cycle(g),/timeout/);await g.emit('error');
  env.time+=15000;await g.tick();
  assert.equal(g.s.phase,'rollback');assert.equal(g.s.pending,null);
  assert.equal(g.unverifiedSince,start);assert.equal(env.switches.length,2);
});
test('rollback requires an observed selection and respects a different manual one',async()=>{
  for(const id of ['us','other']){
    const {g,env,io}=fixture();
    const set=io.setExit;
    io.setExit=async ip=>{await set(ip);if(env.id==='ec')env.id=id};
    await cycle(g);
    assert.equal(g.s.phase,id==='us'?'set-failed':'selection-changed');
    assert.equal(g.s.pending!==null,id==='us');
    assert.equal(env.switches.length,2);
  }
});
test('a failed write before switching does not masquerade as a manual selection',async()=>{
  const {g,env,io}=fixture();
  const start=env.time;const save=io.save;
  io.save=async s=>{if(s.phase==='switching')throw Error('disk full');await save(s)};
  await assert.rejects(cycle(g),/disk full/);await g.emit('error');
  env.time+=15000;await g.tick();
  assert.equal(g.s.phase,'cooldown');assert.equal(g.s.pending,null);
  assert.equal(g.unverifiedSince,start);assert.deepEqual(env.switches,[]);
});

test('a transient Tailscale restart anywhere in a failed three-node transaction keeps the way back',async()=>{
  async function run(interruptAt) {
    const {g,env,io}=triple();
    const start=env.time;
    await g.tick();await g.tick();
    const status=io.status;
    let reads=0;
    io.status=async()=>{
      const s=await status();
      if(++reads===interruptAt)s.BackendState='Starting';
      return s;
    };
    await g.tick();
    const total=reads;
    if(interruptAt){
      assert.equal(g.s.phase,'waiting-tailscale','step '+interruptAt);
      assert.equal(g.unverifiedSince,start,'step '+interruptAt);
      env.time+=15000;
      await g.tick();
      assert.equal(env.id,'ec','step '+interruptAt);
      assert.equal(g.s.pending,null,'step '+interruptAt);
      assert.equal(g.unverifiedSince,start,'step '+interruptAt);
    }
    return total;
  }
  const steps=await run(0);
  assert.ok(steps>10);
  for(let i=1;i<=steps;i++)await run(i);
});

test('losing contact after a second candidate refusal can still recover, even across restart',async()=>{
  for(const restart of [false,true]){
    const {c,g,env,io}=triple();
    const status=io.status, set=io.setExit;
    io.setExit=async ip=>{
      if(ip.endsWith('.3')){io.status=async()=>{throw Error('status lost')};throw Error('rejected')}
      await set(ip);
    };
    await assert.rejects(cycle(g),/status lost/);
    const before=structuredClone(env.records.at(-1));
    assert.equal(env.id,'us');
    io.status=status;
    const resumed=restart?new Guardian(c,io,before):g;
    await resumed.tick();
    assert.equal(env.id,'ec');assert.equal(resumed.s.phase,'rollback');
    assert.equal(resumed.s.pending,null);assert.equal(env.switches.length,2);
  }
});
test('a failed second candidate never causes a blind rollback over restored internet',async()=>{
  const {c,env,io}=triple();env.id='us';env.healthy=true;
  const g=new Guardian(c,io,{...freshState(),pending:{from:'ec',active:'us',to:'cl',remaining:[]}});
  await g.tick();
  assert.equal(g.s.phase,'failover-verified');assert.equal(g.s.pending,null);
  assert.deepEqual(env.switches,[]);
});
test('restoring replay respects the selected node, including a delayed change during a probe',async()=>{
  for(const id of ['us','ec','cl','later']){
    const {c,env,io}=triple();env.id=id==='later'?'us':id;
    if(id==='later')io.probe=async()=>{env.id='ec';return {ok:true}};
    const g=new Guardian(c,io,{...freshState(),pending:{from:'ec',to:'us',remaining:[],restoring:true}});
    await g.tick();
    assert.equal(g.s.phase,id==='cl'?'selection-changed':'rollback',id);
    assert.equal(g.s.pending,null);
    assert.equal(env.switches.length,id==='us'?1:0);
  }
});
test('failure to record restoring leaves the journal recoverable and the network untouched',async()=>{
  const {g,env,io}=fixture();
  const save=io.save;
  io.save=async s=>{if(s.phase==='restoring')throw Error('disk full');await save(s)};
  await assert.rejects(cycle(g),/disk full/);
  assert.deepEqual(env.switches,['100.64.0.2']);
  io.save=save;await g.tick();
  assert.equal(env.id,'ec');assert.equal(g.s.pending,null);assert.equal(g.s.phase,'rollback');
});
test('a manual change during journal persistence cancels the planned mutation',async()=>{
  for(const phase of ['switching','restoring']){
    const {g,env,io}=fixture();
    const save=io.save;
    io.save=async s=>{await save(s);if(s.phase===phase)env.id=null};
    await cycle(g);
    assert.equal(env.id,null);
    assert.equal(g.s.phase,'selection-changed');
    assert.equal(env.switches.length,phase==='switching'?0:1);
  }
});
test('a selection changed during the normal probe cannot inherit its success or failure',async()=>{
  for(const healthy of [true,false]){
    const {g,env,io}=fixture();
    await g.tick();await g.tick();
    io.probe=async()=>{env.id='us';return {ok:healthy}};
    await g.tick();
    assert.equal(g.s.phase,'selection-changed');assert.equal(g.s.lastSuccessAt,null);
    assert.deepEqual(env.switches,[]);
  }
});

test('a manual change and immediate return earn a fresh grace period',async()=>{
  const {g,env,io}=fixture();
  await g.tick();await g.tick();
  const probe=io.probe;
  io.probe=async()=>{env.id='us';return {ok:false}};
  await g.tick();assert.equal(g.s.phase,'selection-changed');
  env.id='ec';io.probe=probe;
  await g.tick();assert.equal(g.s.failures,1);assert.deepEqual(env.switches,[]);
});
test('interrupt every status read during failover and proactive primary recovery',async()=>{
  for(const recovery of [false,true]){
    const run=async (step,throws)=>{
      const {g,env,io}=triple();
      const from=recovery?'us':'ec', to=recovery?'ec':'us';
      env.id=from;env.healthy=()=>recovery || env.id===to;
      await g.tick();await g.tick();
      const status=io.status;
      let reads=0;
      io.status=async()=>{
        const s=await status();
        if(++reads===step){
          if(throws)throw Error('no status');
          s.BackendState='Starting';
        }
        return s;
      };
      try { await g.tick(); }
      catch(error) { assert.equal(error.message,'no status');await g.emit('error') }
      const total=reads;
      if(!step){assert.equal(g.s.phase,'failover-verified');return total}
      assert.equal(g.s.phase,throws?'error':'waiting-tailscale');
      assert.equal(g.s.lastSuccessAt===null,!recovery);
      const changed=env.id===to;
      env.time+=15000;
      await g.tick();
      assert.equal(g.s.pending,null);
      assert.ok(env.switches.length<=1);
      if(changed){
        assert.equal(g.s.phase,'failover-verified');assert.equal(env.id,to);
        assert.equal(g.unverifiedSince,null);
      }
    };
    const steps=await run(0,false);
    for(const throws of [false,true])for(let i=1;i<=steps;i++)await run(i,throws);
  }
});
