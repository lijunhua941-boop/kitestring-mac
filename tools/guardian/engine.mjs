// Pure orchestration; all effects are injected for deterministic offline tests.
export function selected(status) { return status.ExitNodeStatus?.ID || null; }
export function freshState() {
  return { hits: 0, retryPrimary: 0, observed: null, failures: 0, lastAttemptAt: 0, pending: null, lastSuccessAt: null };
}
export class Guardian {
  constructor(config, io, state = freshState()) {
    this.c = config; this.io = io; this.s = state;
    // Only consecutive observations made by this running guardian count. A
    // last success before sleep or a restart says nothing about an outage now.
    this.lastObservation = null;
    this.unverifiedSince = null;
  }
  async emit(phase, extra = {}) {
    this.s.phase = phase;
    if (phase === 'selection-changed') {
      this.s.failures = 0; this.s.hits = 0;
    }
    const now = this.io.now();
    const gap = this.lastObservation == null || now < this.lastObservation || now - this.lastObservation > 120000;
    if (gap) this.unverifiedSince = null;
    if (['healthy','paused','failover-verified','selection-changed'].includes(phase)) this.unverifiedSince = null;
    else if (this.unverifiedSince == null) this.unverifiedSince = now;
    // Publish with the heartbeat only. Neither the run nor diagnostic fields
    // are restored as part of a pending node transaction on the next start.
    await this.io.save(this.s, {...extra, unverifiedSince: this.unverifiedSince, observedAt: now});
    this.lastObservation = now;
    return {phase, ...extra};
  }
  async switchTo(node) {
    await this.io.setExit(node.ip);
    await this.io.sleep(this.c.settleMs);
  }
  interrupted(status) {
    // A restarting daemon cannot tell us whether the user changed selection.
    if (status.BackendState !== 'Running') return this.emit('waiting-tailscale');
    if (this.s.pending?.restoring === true) return this.finishRestore(this.s.pending,status);
    this.s.pending = null;
    return this.emit('selection-changed');
  }
  finishRestore(pending, status) {
    if (status.BackendState !== 'Running') return this.emit('waiting-tailscale');
    if (selected(status) === pending.to) return this.emit('set-failed');
    this.s.pending = null;
    const original = this.c.nodes.find(n=>n.id===pending.from);
    if (!original || selected(status) !== original.id) return this.emit('selection-changed');
    this.s.observed = original.id; this.s.failures = 0;
    return this.emit('rollback', {restored: original.name, reason: 'Candidate has no verified internet'});
  }
  async finishPending() {
    let pending = this.s.pending;
    let status = await this.io.status();
    if (status.BackendState !== 'Running') return this.emit('waiting-tailscale');
    if (selected(status) !== pending.to) {
      const previous = pending.active ?? (pending.setFailed === true ? pending.from : null);
      if (!previous || selected(status) !== previous || !this.c.nodes.some(n=>n.id===previous)) {
        return this.interrupted(status);
      }
      // A rejected/timed out command or crash may leave us exactly where
      // we started. Don't replay it or mistake this for a manual change.
      if (previous === pending.from) {
        this.s.pending = null;
        return this.emit('set-failed');
      }
      // This is an intermediate candidate. Verify it again before trying any
      // remaining choices or returning to the original exit.
      pending = this.s.pending = {from:pending.from,to:previous,remaining:pending.remaining};
    }
    // Once observed at the new exit, going back to the previous one is a
    // manual change. Persist that distinction before a long HTTPS probe.
    if (pending.active || pending.setFailed) {
      delete pending.active; delete pending.setFailed;
      const name=id=>this.c.nodes.find(n=>n.id===id)?.name;
      await this.emit('switching',{from:name(pending.from),to:name(pending.to)});
    }
    for (let i=0;i<3;i++) {
      if (i>0) {
        await this.io.sleep(this.c.settleMs);
        status = await this.io.status();
        if (status.BackendState !== 'Running' || selected(status) !== pending.to) return this.interrupted(status);
      }
      const result = await this.io.probe();
      if (result.ok) {
        status = await this.io.status();
        if (status.BackendState !== 'Running' || selected(status) !== pending.to) return this.interrupted(status);
        this.s.pending = null; this.s.observed = pending.to; this.s.failures = 0;
        this.s.lastSuccessAt = this.io.now(); this.s.lastAttemptAt = 0;
        return this.emit('failover-verified');
      }
    }
    return this.attempt(pending.from, pending.to, Array.isArray(pending.remaining) ? pending.remaining : []);
  }
  async attempt(from, active, remaining, recovery=false) {
    const original = this.c.nodes.find(n=>n.id===from);
    while (remaining.length) {
      const candidate = this.c.nodes.find(n=>n.id===remaining[0]);
      remaining = remaining.slice(1);
      if (!candidate || candidate.id===from || candidate.id===active) continue;
      const status = await this.io.status();
      if (status.BackendState!=='Running' || selected(status)!==active) return this.interrupted(status);
      const peer = Object.values(status.Peer || {}).find(p=>p.ID===candidate.id && p.ExitNodeOption);
      if (!peer || (!recovery && !await this.io.ping(candidate.ip) && !peer.Online)) continue;
      const latest = await this.io.status();
      if (latest.BackendState!=='Running' || selected(latest)!==active) return this.interrupted(latest);
      this.s.lastAttemptAt=this.io.now();
      const previous=this.s.pending;
      this.s.pending={from,active,to:candidate.id,remaining};
      try { await this.emit('switching',{from:original.name,to:candidate.name}); }
      catch (error) {
        // Nothing was sent. Keep the prior transaction, if any, for recovery.
        this.s.pending=previous;
        throw error;
      }
      const ready=await this.io.status();
      if (ready.BackendState!=='Running' || selected(ready)!==active) return this.interrupted(ready);
      try { await this.switchTo(candidate); }
      catch(error) {
        if (active === from) this.s.pending.setFailed = true;
        const after=await this.io.status();
        if (after.BackendState!=='Running' || selected(after)!==active) throw error;
        await this.emit('set-failed',{candidate:candidate.name,error:String(error.message)});
        if (remaining.length || active!==from) continue;
        throw error;
      }
      return this.finishPending();
    }
    if (active===from) {
      this.s.pending=null;
      return this.emit('no-backup');
    }
    const now=await this.io.status();
    if (now.BackendState!=='Running' || selected(now)!==active) return this.interrupted(now);
    // Journal remains until the original selection is observed. A successful
    // CLI exit alone cannot prove that, and a timeout can still take effect.
    this.s.pending={from,to:active,remaining:[],restoring:true};
    await this.emit('restoring');
    const ready=await this.io.status();
    if (ready.BackendState!=='Running' || selected(ready)!==active) return this.interrupted(ready);
    await this.switchTo(original);
    return this.finishRestore(this.s.pending,await this.io.status());
  }
  async tick() {
    if (this.s.pending) return this.finishPending();
    const status = await this.io.status();
    if (status.BackendState !== 'Running') {
      this.s.failures = 0;
      return this.emit('waiting-tailscale', {backend: status.BackendState});
    }
    const current = this.c.nodes.find(n => n.id === selected(status));
    if (!current) {
      this.s.observed = selected(status); this.s.failures = 0;
      return this.emit('paused', {reason: 'No managed exit node selected'});
    }
    if (this.s.observed !== current.id) {
      this.s.observed = current.id; this.s.failures = 0;
      // Manual selection gets a fresh grace period and failure counter.
      this.unverifiedSince = null;
      this.s.lastAttemptAt = 0; this.s.hits=0;
    }
    const probe = await this.io.probe();
    const confirmed = await this.io.status();
    if (confirmed.BackendState !== 'Running' || selected(confirmed) !== current.id) return this.interrupted(confirmed);
    if (probe.ok) {
      this.s.failures = 0; this.s.lastSuccessAt = this.io.now();
      // Retrying the primary can follow this success without a separate
      // healthy emission. Never infer it by comparing two wall-clock values.
      this.unverifiedSince = null;
      const primary=this.c.nodes[0];
      if (this.c.recheckMs && current.id!==primary.id && this.io.now()>=this.s.retryPrimary &&
          Object.values(confirmed.Peer || {}).some(p=>p.ID===primary.id && p.ExitNodeOption) &&
          await this.io.ping(primary.ip)) {
        if (++this.s.hits>=3) {
          this.s.hits=0;
          this.s.retryPrimary=this.io.now()+(this.c.recheckMs || 0);
          return this.attempt(current.id,current.id,[primary.id],true);
        }
      } else this.s.hits=0;
      return this.emit('healthy', {node: current.name, probe});
    }
    this.s.hits=0; this.s.failures++;
    await this.emit('degraded', {node: current.name, probe});
    if (this.s.failures < this.c.failureThreshold) return;
    if (this.io.now() - this.s.lastAttemptAt < this.c.cooldownMs) return this.emit('cooldown');
    this.s.retryPrimary=this.io.now()+(this.c.recheckMs || 0);
    return this.attempt(current.id,current.id,this.c.nodes.filter(n=>n.id!==current.id).map(n=>n.id));
  }
}
