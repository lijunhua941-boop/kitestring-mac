// Bounded cancellation-aware queue. Higher priorities (final ASR) go first; when
// the queue is full, a higher-priority request evicts the newest waiting
// lower-priority one (that one fails with `busy` and its client retries later).
const busy = () => Object.assign(new Error('busy'), { status: 503, code: 'busy' });
export class RequestGate {
  constructor(limit, maxWaiting) { this.limit = limit; this.maxWaiting = maxWaiting; this.active = 0; this.queue = []; }
  get waiting() { return this.queue.length; }
  acquire(signal, priority = 0) {
    if (signal?.aborted) return Promise.reject(signal.reason || new Error('cancelled'));
    if (this.active < this.limit) { this.active++; return Promise.resolve(this.releaseOnce()); }
    if (this.queue.length >= this.maxWaiting) {
      // The queue is sorted by priority (stable), so the last entry is the newest lowest-priority one.
      const victim = this.queue[this.queue.length - 1];
      if (!victim || victim.priority >= priority) return Promise.reject(busy());
      this.queue.pop();
      victim.signal?.removeEventListener('abort', victim.abort);
      victim.reject(busy());
    }
    return new Promise((resolve, reject) => {
      const entry = {resolve, reject, priority, signal};
      entry.abort = () => { this.queue = this.queue.filter(e => e !== entry); reject(signal.reason || new Error('cancelled')); };
      signal?.addEventListener('abort', entry.abort, {once: true});
      this.queue.push(entry); this.queue.sort((a,b) => b.priority-a.priority);
    });
  }
  releaseOnce() {
    let done = false;
    return () => {
      if (done) return; done = true;
      const next = this.queue.shift();
      if (next) { next.signal?.removeEventListener('abort', next.abort); next.resolve(this.releaseOnce()); }
      else this.active--;
    };
  }
}
