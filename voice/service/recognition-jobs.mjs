// Process-local final jobs. Completed entries retain text only, never audio.
// Reuse requires the same audio/semantics; the first attempt owns derived context.
const failure = (code, status) => Object.assign(new Error(code), {code, status});
export class RecognitionJobs {
  constructor({maxActive = 4, maxCompleted = 32, maxBytes = 512 * 1024, ttlMs = 15 * 60_000, deadlineMs = 240_000, maxCancelled = 128} = {}) {
    Object.assign(this, {maxActive, maxCompleted, maxBytes, ttlMs, deadlineMs, maxCancelled});
    this.entries = new Map(); this.cancelled = new Map(); this.active = 0; this.bytes = 0;
  }
  prune() {
    const now = Date.now();
    for (const [key, entry] of this.entries) if (entry.done && entry.expires <= now) this.remove(key, entry);
    for (const [id, expiry] of this.cancelled) if (expiry <= now) this.cancelled.delete(id);
  }
  remove(key, entry) {
    if (this.entries.get(key) !== entry) return;
    this.entries.delete(key); clearTimeout(entry.expiryTimer);
    if (entry.done) this.bytes -= entry.bytes;
  }
  // Explicit user discard, including when its upload has not arrived yet. Bounded
  // tombstones prevent late upload completion from reviving cancelled work.
  cancelRecording(id) {
    this.prune(); this.cancelled.delete(id); this.cancelled.set(id, Date.now() + this.ttlMs);
    while (this.cancelled.size > this.maxCancelled) this.cancelled.delete(this.cancelled.keys().next().value);
    for (const [key, entry] of this.entries) if (entry.recordingID === id) {
      entry.ctl.abort(failure('cancelled', 409));
      if (entry.done) this.remove(key, entry);
    }
  }
  run(key, fingerprint, work, recordingID = null) {
    this.prune();
    if (recordingID && this.cancelled.has(recordingID)) return Promise.reject(failure('cancelled', 409));
    const old = this.entries.get(key);
    if (old) {
      if (old.fingerprint !== fingerprint || old.recordingID !== recordingID) return Promise.reject(failure('conflict', 409));
      return old.promise;
    }
    if (this.active >= this.maxActive) return Promise.reject(failure('busy', 503));
    const ctl = new AbortController(), started = Date.now();
    let timer;
    const arm = ms => {
      clearTimeout(timer);
      timer = setTimeout(() => ctl.abort(failure('timeout', 504)), Math.max(1, Math.min(this.deadlineMs, ms) - (Date.now() - started)));
      timer.unref?.();
    };
    arm(this.deadlineMs);
    const entry = {fingerprint, recordingID, ctl, done: false};
    this.entries.set(key, entry); this.active++;
    let aborted;
    const abortPromise = new Promise((_, reject) => {
      aborted = () => reject(ctl.signal.reason);
      ctl.signal.addEventListener('abort', aborted, {once: true});
    });
    // The public deadline is hard even if a dependency ignores AbortSignal. Its
    // capacity slot remains occupied until actual work settles, bounding orphans.
    const workPromise = Promise.resolve().then(() => {
      ctl.signal.throwIfAborted();
      return work(ctl.signal, arm);
    }).then(result => {
      ctl.signal.throwIfAborted();
      if (result.status !== 200) { this.remove(key, entry); return result; }
      const bytes = Buffer.byteLength(JSON.stringify(result));
      if (bytes > this.maxBytes) { this.remove(key, entry); return result; }
      entry.done = true; entry.bytes = bytes; entry.expires = Date.now() + this.ttlMs; this.bytes += bytes;
      entry.expiryTimer = setTimeout(() => this.remove(key, entry), this.ttlMs);
      entry.expiryTimer.unref?.();
      for (const [k, e] of this.entries) {
        const completed = [...this.entries.values()].filter(v => v.done).length;
        if (this.bytes <= this.maxBytes && completed <= this.maxCompleted) break;
        if (e.done) this.remove(k, e);
      }
      return result;
    }).catch(error => { this.remove(key, entry); throw error; }).finally(() => {
      clearTimeout(timer); ctl.signal.removeEventListener('abort', aborted); this.active--;
    });
    entry.promise = Promise.race([workPromise, abortPromise]);
    return entry.promise;
  }
}
