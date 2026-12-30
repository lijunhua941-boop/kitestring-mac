#!/usr/bin/env python3
"""Second recognition engine (Qwen3-ASR 0.6B int8 via sherpa-onnx), kept loaded
as a tiny local HTTP service so the dictation proxy can get an alternative
hypothesis in parallel with Whisper.

  POST /inference   body: 16-bit PCM WAV (the proxy sends 16 kHz mono)
                    -> {"text": "...", "ms": 123}
  GET  /health      -> {"ok": true, "engine": "qwen3_asr"}

Runs on 127.0.0.1:3010 (ASR2_PORT) under launchd. CPU only; one request
at a time (sherpa streams are not thread-safe), queued otherwise.
"""
import io, json, os, sys, threading, time, glob, socket, select, struct
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import numpy as np
import sherpa_onnx

HERE = os.path.dirname(os.path.abspath(__file__))
PORT = int(os.environ.get('ASR2_PORT', '3010'))
THREADS = int(os.environ.get('ASR2_THREADS', '4'))
MAX_SECONDS = 600
GRACE_SECONDS = 5  # a full 10-minute AAC recording decodes a little over 600 s


# The model folder: models/ beside this file, or ASR2_MODEL_DIR (Kitestring for Mac keeps the
# downloaded model in the user's Application Support).
MODELS = os.environ.get('ASR2_MODEL_DIR') or os.path.join(HERE, 'models')


def load():
    d = sorted(glob.glob(os.path.join(MODELS, 'sherpa-onnx-qwen3-asr-*')))[0]
    files = {os.path.basename(p): p for p in glob.glob(d + '/**/*', recursive=True)}

    def f(*keys):
        for n, p in files.items():
            if all(k in n for k in keys):
                return p
        raise FileNotFoundError(keys)

    return sherpa_onnx.OfflineRecognizer.from_qwen3_asr(
        conv_frontend=f('conv_frontend'), encoder=f('encoder'), decoder=f('decoder'),
        tokenizer=os.path.dirname(f('vocab.json')), num_threads=THREADS)


t0 = time.time()
REC = load()
LOCK = threading.Lock()
ADMISSION = threading.BoundedSemaphore(2)
print(f'asr2 ready in {time.time() - t0:.1f}s on 127.0.0.1:{PORT}', flush=True)


CHUNK_S = 25      # the decoder's output window is ~128 tokens: keep chunks short
SEARCH_S = 6      # look for the quietest 300 ms this far before the cut


def split_points(audio, sr):
    """Cut long audio into <= CHUNK_S pieces at the quietest spot before each boundary."""
    n = len(audio)
    if n <= sr * (CHUNK_S + 5):
        return [(0, n)]
    win = int(sr * 0.3)
    pieces, start = [], 0
    while n - start > sr * (CHUNK_S + 5):
        hi = start + sr * CHUNK_S
        lo = max(start + sr * 5, hi - sr * SEARCH_S)
        best, best_e = hi, None
        for i in range(lo, hi - win, win // 3):
            e = float(np.mean(audio[i:i + win] ** 2))
            if best_e is None or e < best_e:
                best, best_e = i + win // 2, e
        pieces.append((start, best))
        start = best
    pieces.append((start, n))
    return pieces


def join_transcripts(chunks):
    """Join adjacent text boundaries without assuming one language for the clip.

    Latin words need a separator even when the recording starts with Chinese,
    an accented letter, or inverted Spanish punctuation. Han/Han boundaries
    and Han/number boundaries do not need an added space. Opening brackets,
    inverted question/exclamation marks and opening curly quotes attach to the
    following chunk; closing punctuation, curly quotes and ellipses attach to
    the preceding chunk. Latin text after closing punctuation keeps a separator.
    Straight quotation marks are ambiguous and are not reinterpreted here.
    This only supplies boundary whitespace; it never translates or rewrites words.
    """
    def han(char):
        return '\u3400' <= char <= '\u9fff' or '\U00020000' <= char <= '\U000323af'

    opening = '([{¿¡“‘«‹（【《「『'
    closing = '.,!?;:%)]}”’»›…。，、！？；：％）】》」』'
    cjk_punctuation = '。，、！？；：％）】》」』”’»›…'
    out = ''
    for chunk in chunks:
        chunk = chunk.strip()
        if not chunk:
            continue
        if not out:
            out = chunk
            continue
        left, right = out[-1], chunk[0]
        attached = (left in opening or right in closing or
                    (han(left) and (han(right) or right.isdigit() or right in '（【《「『“‘')) or
                    (left.isdigit() and han(right)) or
                    (left in cjk_punctuation and han(right)))
        out += ('' if attached else ' ') + chunk
    return out


def read_wav(wav_bytes):
    """Samples as float32 in [-1, 1) and the rate, as soundfile.read(dtype='float32') gives them
    for 16-bit PCM, plain or WAVE_FORMAT_EXTENSIBLE (what afconvert writes); the standard library
    only, so no libsndfile to ship."""
    b = memoryview(wav_bytes)
    if len(b) < 12 or bytes(b[:4]) != b'RIFF' or bytes(b[8:12]) != b'WAVE':
        raise ValueError('not a WAV')
    at, fmt, data = 12, None, None
    while at + 8 <= len(b):
        cid, size = bytes(b[at:at + 4]), struct.unpack_from('<I', b, at + 4)[0]
        body = b[at + 8:at + 8 + size]
        if cid == b'fmt ':
            fmt = body
        elif cid == b'data':
            data = body
            break
        at += 8 + size + (size & 1)
    if fmt is None or data is None or len(fmt) < 16:
        raise ValueError('WAV without fmt or data')
    tag, channels, sr, _, _, bits = struct.unpack_from('<HHIIHH', fmt)
    if tag == 0xFFFE and len(fmt) >= 26:
        tag = struct.unpack_from('<H', fmt, 24)[0]  # the sub-format GUID starts with the format code
    if tag != 1 or bits != 16 or channels < 1:
        raise ValueError(f'WAV format {tag}, {bits}-bit; 16-bit PCM expected')
    usable = len(data) - len(data) % (2 * channels)
    audio = np.frombuffer(data[:usable], dtype='<i2').astype(np.float32) / np.float32(32768)
    if channels > 1:
        audio = audio.reshape(-1, channels).mean(axis=1)
    return audio, sr


def transcribe(wav_bytes, cancelled=lambda: False):
    audio, sr = read_wav(wav_bytes)
    if len(audio) > sr * (MAX_SECONDS + GRACE_SECONDS):
        raise ValueError('audio exceeds 600 seconds')
    out = []
    if not LOCK.acquire(timeout=10):
        raise TimeoutError('ASR queue timeout')
    try:
        for a, b in split_points(audio, sr):
            if cancelled():
                raise ConnectionAbortedError("caller disconnected")
            s = REC.create_stream()
            s.accept_waveform(sr, audio[a:b])
            REC.decode_stream(s)
            t = s.result.text.strip()
            if t and t.lower() not in ('language', 'speech'):
                out.append(t)
    finally:
        LOCK.release()
    return join_transcripts(out)


class H(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):  # quiet; the proxy logs what matters
        pass

    def _json(self, code, obj):
        body = json.dumps(obj, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header('content-type', 'application/json; charset=utf-8')
        self.send_header('content-length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == '/health':
            return self._json(200, {'ok': True, 'engine': 'qwen3_asr'})
        self._json(404, {'error': 'not found'})

    def do_POST(self):
        if self.path != '/inference':
            return self._json(404, {'error': 'not found'})
        n = int(self.headers.get('content-length') or 0)
        if n <= 44 or n > 50 * 1024 * 1024:
            return self._json(400, {'error': 'bad body'})
        if not ADMISSION.acquire(blocking=False):
            return self._json(503, {'error': 'busy'})
        try:
            self.connection.settimeout(15)
            data = self.rfile.read(n)
            if len(data) != n:
                return self._json(400, {'error': 'incomplete audio'})
            t = time.time()
            def cancelled():
                readable, _, _ = select.select([self.connection], [], [], 0)
                if not readable:
                    return False
                try:
                    return self.connection.recv(1, socket.MSG_PEEK | socket.MSG_DONTWAIT) == b''
                except (BlockingIOError, TimeoutError):
                    return False
            text = transcribe(data, cancelled)
            self._json(200, {'text': text, 'truncated': False, 'ms': int((time.time() - t) * 1000)})
        except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError):
            pass  # caller disconnected; no retry or new work
        except TimeoutError:
            # Waited too long for the engine: busy, not broken (the proxy skips
            # the alternative instead of marking ASR2 down).
            try: self._json(503, {'error': 'busy'})
            except (BrokenPipeError, ConnectionResetError): pass
        except Exception as e:
            try: self._json(500, {'error': type(e).__name__})
            except (BrokenPipeError, ConnectionResetError): pass
        finally:
            ADMISSION.release()


if __name__ == '__main__':
    ThreadingHTTPServer.daemon_threads = True
    ThreadingHTTPServer(('127.0.0.1', PORT), H).serve_forever()
