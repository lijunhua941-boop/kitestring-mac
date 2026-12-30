// Process-local polish jobs (build 54). The model turn of a polish takes seconds to minutes; on a
// weak link the answer is often lost or the client gives up, and every retry used to start the same
// slow turn again from nothing. So:
//  - identical requests in flight share one job (a retry never doubles the work);
//  - a job whose clients all went away keeps running for a short grace (`abandonMs`) so that their
//    retry can join it, and is cancelled after that: an abandoned job does not hold a slot;
//  - a finished polish is kept a short while, text only, for a retry that says it may reuse it
//    (`reuse`). Without it (再润色, the user asking for a new round) a new job runs.
// Refused or failed results are never kept: retrying them is a real new attempt.
export class PolishJobs {
  constructor({maxCompleted = 32, maxBytes = 512 * 1024, ttlMs = 10 * 60_000, abandonMs = 20_000} = {}) {
    Object.assign(this, {maxCompleted, maxBytes, ttlMs, abandonMs});
    this.running = new Map(); this.done = new Map(); this.bytes = 0;
  }
  prune() {
    const now = Date.now();
    for (const [key, entry] of this.done) if (entry.expires <= now) this.drop(key);
  }
  drop(key) {
    const entry = this.done.get(key);
    if (!entry) return;
    this.done.delete(key); this.bytes -= entry.bytes;
  }
  // `start(signal)` returns the job's promise of {result, ok}; it is called only when nothing can
  // be shared, and may return null (no capacity: the caller answers busy). Returns null or
  // {promise, leave}: `leave()` when this client is gone before the answer.
  run(key, {reuse = false} = {}, start) {
    this.prune();
    const live = this.running.get(key);
    if (live) return this.join(live, true);
    if (reuse && this.done.has(key)) {
      const {result} = this.done.get(key);
      return {promise: Promise.resolve({result, ok: true, reused: true}), leave() {}};
    }
    const ctl = new AbortController();
    const job = start(ctl.signal);
    if (!job) return null;
    const entry = {ctl, waiters: 0, timer: null};
    entry.promise = job.then((v) => {
      if (v.ok) this.keep(key, v.result);
      return v;
    }).finally(() => { clearTimeout(entry.timer); if (this.running.get(key) === entry) this.running.delete(key); });
    this.running.set(key, entry);
    return this.join(entry, false);
  }
  join(entry, joined) {
    entry.waiters++; clearTimeout(entry.timer); entry.timer = null;
    let left = false;
    const leave = () => {
      if (left) return;
      left = true;
      if (--entry.waiters > 0) return;
      entry.timer = setTimeout(() => entry.ctl.abort(Object.assign(new Error('abandoned'), {code: 'abort'})), this.abandonMs);
      entry.timer.unref?.();
    };
    return {promise: entry.promise.then((v) => (joined ? {...v, joined: true} : v)), leave};
  }
  keep(key, result) {
    const bytes = Buffer.byteLength(JSON.stringify(result));
    if (bytes > this.maxBytes) return;
    this.drop(key);
    this.done.set(key, {result, bytes, expires: Date.now() + this.ttlMs}); this.bytes += bytes;
    for (const k of this.done.keys()) {
      if (this.bytes <= this.maxBytes && this.done.size <= this.maxCompleted) break;
      this.drop(k);
    }
  }
}

// How long a polish turn may stay silent before its process counts as stuck (no stream event at
// all). Measured on the production log 2026-10-02..11-08: short polishes take 2.6 s at the median
// and 6.7 s at p95 in all (the first event comes before that); the first turn of a process (the
// warm-up) 3.2 s median, 6.5 s p90, 16 s p99, 26 s max. 38 times a worker was killed after a flat
// 8 s, mostly on its first turn after minutes of idle and with the Mac busy, and 11 of the 15
// failed polishes were a retry killed for the same reason. So: `base` for a worker that has
// answered before on an idle Mac; twice that for a process's first turn (start-up and the
// system-prompt cache write); three times under load (recognition or the second engine running,
// or the other polish slot busy), which covers 8-20 s first events. A retry has no first-event
// limit: it gets the rest of the request's deadline, so a truly hung pair is still released then.
export function firstEventPatience({ base = 8000, firstTurn = false, load = false, retry = false } = {}) {
  if (retry) return Infinity;
  return base * (load ? 3 : firstTurn ? 2 : 1);
}

// What an engine's error answer is about, as a category: its text is never logged or kept.
export function engineErrorKind(text, status = null) {
  const s = String(text || '').replace(/[’‘]/g, "'");
  const code = Number(status) || 0;
  if (/hit your .{0,40}limit|usage limit|limit reached|rate.?limit|quota/i.test(s) || code === 429) return 'limit';
  if (/can't receive replies|account|billing|credit balance|payment|subscription/i.test(s)) return 'account';
  if (/log ?in\b|logged out|sign(ed)? ?(in|out)|authenticat|oauth|unauthori[sz]ed|credential|api key/i.test(s) || code === 401 || code === 403) return 'auth';
  if (/overloaded|unavailable|internal server/i.test(s) || code >= 500) return 'overloaded';
  return 'error';
}
