#!/usr/bin/env python3
"""`vibe-host dictate` through the SSH gate against a stub dictation service (never the real one)."""
import http.server
import json
import os
from pathlib import Path
import subprocess
import tempfile
import threading
import time
import unittest
import urllib.parse

# The assertions read the helper's Chinese messages: pin its language (it otherwise follows
# LANG, and on a Mac whose shell is in English every message came back in English).
os.environ['VIBETERM_LANG'] = 'zh-Hans'

REPO = Path(__file__).resolve().parents[2]
HOST = REPO / 'mac/.build/debug/vibe-host'


class Stub(http.server.BaseHTTPRequestHandler):
    calls = []
    polish = {'text': '今天下午3点开会。'}
    polish_status = 200
    polish_delay = 0
    partial = (200, {'commitText': '今天下午', 'commitEndMs': 2400, 'live': '三点开'})
    final = None
    feedback = (200, {'ok': True, 'learned': 1})

    health = {'ok': True, 'ready': True}

    pace = None

    def trickle(self, seconds, result):
        body = json.dumps(result).encode()
        self.send_response(200)
        self.send_header('content-length', str(seconds + len(body)))
        self.end_headers()
        try:
            for _ in range(seconds):
                self.wfile.write(b' ')
                self.wfile.flush()
                time.sleep(1)
            self.wfile.write(body)
        except (ConnectionResetError, BrokenPipeError):
            pass

    def do_GET(self):
        if Stub.pace == 'health':
            return self.trickle(15, {'ok': True, 'ready': True})
        if self.path == '/dictate/health' and self.headers.get('x-happy-dictate') == '1':
            self.reply(200, Stub.health)
        else:
            self.reply(404, {'error': 'not here'})

    def do_POST(self):
        if Stub.pace == 'cancel':
            return self.trickle(12, {'ok': True})
        length = int(self.headers.get('content-length', 0))
        if Stub.pace == 'upload':
            for _ in range(14):
                self.rfile.read(32768)
                time.sleep(1)
            self.rfile.read(length - 14 * 32768)
            return self.trickle(13, Stub.partial[1])
        body = self.rfile.read(length)
        Stub.calls.append({'path': self.path, 'headers': dict(self.headers), 'body': body})
        if self.path.startswith('/v1/dictate/polish'):
            if Stub.polish_delay: time.sleep(Stub.polish_delay)
            self.reply(Stub.polish_status, Stub.polish)
        elif self.path == '/v1/dictate/feedback':
            self.reply(*Stub.feedback)
        elif self.path.startswith('/v1/dictate/partial'):
            self.reply(*Stub.partial)
        elif Stub.final:
            self.reply(*Stub.final)
        else:
            self.reply(200, {'text': '今天下午三点开会，嗯', 'id': 'd42'})

    def reply(self, status, obj):
        data = json.dumps(obj, ensure_ascii=False).encode()
        self.send_response(status); self.send_header('content-type', 'application/json')
        self.send_header('content-length', str(len(data))); self.end_headers(); self.wfile.write(data)

    def log_message(self, *a): pass


class Redirect(http.server.BaseHTTPRequestHandler):
    """A service that answers every request with a redirect to the stub (S-6: never followed)."""
    target = ''
    hits = 0

    def do_GET(self): self.go()
    def do_POST(self):
        self.rfile.read(int(self.headers.get('content-length', 0)))
        self.go()

    def go(self):
        Redirect.hits += 1
        self.send_response(307); self.send_header('location', Redirect.target + self.path)
        self.send_header('content-length', '0'); self.end_headers()

    def log_message(self, *a): pass


class Dictate(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Stub)
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()
        cls.url = 'http://127.0.0.1:%d' % cls.server.server_address[1]

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()

    def setUp(self):
        Stub.pace = None
        Stub.health = {'ok': True, 'ready': True}
        Stub.calls = []; Stub.polish = {'text': '今天下午3点开会。'}; Stub.polish_status = 200; Stub.polish_delay = 0
        Stub.partial = (200, {'commitText': '今天下午', 'commitEndMs': 2400, 'live': '三点开'}); Stub.final = None
        Stub.feedback = (200, {'ok': True, 'learned': 1})

    def run_gate(self, header, audio, url=None):
        env = dict(os.environ, SSH_ORIGINAL_COMMAND='vibe-host dictate', VIBETERM_DICTATE_URL=url or self.url)
        data = json.dumps(header).encode() + b'\n' + audio
        r = subprocess.run([str(HOST), 'ssh-gate'], input=data, env=env, capture_output=True, timeout=60)
        self.assertEqual(r.returncode, 0, r.stderr)
        return json.loads(r.stdout)

    def test_recognises_and_polishes(self):
        audio = bytes(range(256)) * 40
        out = self.run_gate({'v': 1, 'lang': 'zh', 'polish': True, 'size': len(audio), 'seconds': 3}, audio)
        self.assertEqual(out['result'], {'text': '今天下午3点开会。', 'raw': '今天下午三点开会，嗯', 'polished': True})
        first, second = Stub.calls
        self.assertTrue(first['path'].startswith('/v1/dictate?'))
        self.assertIn('lang=zh', first['path']); self.assertIn('source=kitestring', first['path'])
        self.assertEqual(first['headers'].get('x-happy-dictate'), '1')
        self.assertEqual(first['body'], audio, 'the audio is forwarded byte for byte')
        self.assertEqual(json.loads(second['body']), {'text': '今天下午三点开会，嗯', 'lang': 'zh', 'id': 'd42', 'app': 'Kitestring'})

    def test_without_polish_one_call(self):
        out = self.run_gate({'v': 1, 'lang': 'en', 'polish': False, 'size': 3}, b'abc')
        self.assertEqual(out['result']['text'], '今天下午三点开会，嗯')
        self.assertEqual(len(Stub.calls), 1)

    def test_failed_or_refused_polish_keeps_text(self):
        for status, reply in [(500, {'error': 'x'}), (200, {'text': None, 'busy': True})]:
            Stub.calls = []; Stub.polish_status = status; Stub.polish = reply
            out = self.run_gate({'v': 1, 'lang': 'zh', 'polish': True, 'size': 3}, b'abc')
            self.assertEqual(out['result'], {'text': '今天下午三点开会，嗯', 'raw': '今天下午三点开会，嗯', 'polished': False})

    def test_dictation_endpoint_setting(self):
        # helper 0.10.4: `vibeterm dictation use <url>` sends this Mac's dictation to another
        # service (the other Mac's tailnet entrance); only loopback http or https *.ts.net, health-checked.
        with tempfile.TemporaryDirectory() as state:
            env = {k: v for k, v in os.environ.items() if k != 'VIBETERM_DICTATE_URL'}
            env['VIBETERM_STATE_DIR'] = state
            def cli(*args):
                return subprocess.run([str(HOST), 'dictation', *args], env=env, capture_output=True, text=True, timeout=30)
            for bad in ['http://example.com', 'https://example.com', 'http://user@127.0.0.1:1', 'https://mac.ts.net/x', 'https://mac.ts.net?a=1', 'ftp://mac.ts.net']:
                r = cli('use', bad)
                self.assertNotEqual(r.returncode, 0, bad)
                self.assertFalse(os.path.exists(os.path.join(state, 'dictation.json')), bad)
            r = cli('use', 'http://127.0.0.1:9')
            self.assertNotEqual(r.returncode, 0, 'an endpoint that does not answer is not saved')
            self.assertFalse(os.path.exists(os.path.join(state, 'dictation.json')))
            for reply in [{'ok': False}, {'ok': 1}, {'ok': True, 'ready': False},
                          {'ok': True, 'ready': None}, {'ok': True, 'ready': 'yes'}, {'ok': True, 'ready': 1}]:
                Stub.health = reply
                self.assertNotEqual(cli('use', self.url).returncode, 0, reply)
                self.assertFalse(os.path.exists(os.path.join(state, 'dictation.json')))
            Stub.health = {'ok': True}
            self.assertEqual(cli('use', self.url).returncode, 0, 'legacy service')
            Stub.health = {'ok': True, 'ready': True}
            r = cli('use', self.url + '/')
            self.assertEqual(r.returncode, 0, r.stderr)
            path = os.path.join(state, 'dictation.json')
            self.assertEqual(json.load(open(path)), {'url': self.url})
            self.assertEqual(os.stat(path).st_mode & 0o777, 0o600)
            self.assertIn(self.url, cli().stdout)
            # The gate uses the setting (no environment override): the request reaches the stub.
            env_gate = dict(env, SSH_ORIGINAL_COMMAND='vibe-host dictate')
            data = json.dumps({'v': 1, 'lang': 'zh', 'polish': False, 'size': 3}).encode() + b'\n' + b'abc'
            r = subprocess.run([str(HOST), 'ssh-gate'], input=data, env=env_gate, capture_output=True, timeout=60)
            self.assertTrue(json.loads(r.stdout)['ok'], r.stdout)
            self.assertTrue(Stub.calls and Stub.calls[-1]['path'].startswith('/v1/dictate'))
            # A hand-edited file with a disallowed URL is ignored: dictation is off (helper 0.10.11).
            with open(path, 'w') as f: json.dump({'url': 'http://example.com'}, f)
            self.assertIn('未开启', cli().stdout)
            # `local` writes this Mac's service explicitly (no health check: installers run it early).
            self.assertEqual(cli('local').returncode, 0)
            self.assertEqual(json.load(open(path)), {'url': 'http://127.0.0.1:3005'})
            self.assertEqual(cli('local', '3006').returncode, 0)
            self.assertEqual(json.load(open(path)), {'url': 'http://127.0.0.1:3006'})
            self.assertNotEqual(cli('local', 'x/y').returncode, 0)
            self.assertEqual(cli('off').returncode, 0)
            self.assertFalse(os.path.exists(path))
            self.assertIn('未开启', cli().stdout)

    def test_redirects_are_not_followed(self):
        # S-6: the recording goes only to the configured address, never where a reply points.
        server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Redirect)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            Redirect.target = self.url; Redirect.hits = 0
            url = 'http://127.0.0.1:%d' % server.server_address[1]
            out = self.run_gate({'v': 1, 'lang': 'zh', 'polish': False, 'size': 3}, b'abc', url=url)
            self.assertEqual(out['error']['code'], 'dictation_failed', out)
            self.assertEqual(Redirect.hits, 1)
            self.assertEqual(Stub.calls, [], 'the audio must not reach the redirect target')
        finally:
            server.shutdown()

    def test_tailnet_name_must_resolve_to_tailnet(self):
        # S-6: *.ts.net is also Funnel's public suffix: `use` keeps a name only when it resolves
        # to 100.64.0.0/10 (or loopback); this Mac's own 127.0.0.1:3005 stays accepted.
        with tempfile.TemporaryDirectory() as state:
            env = {k: v for k, v in os.environ.items() if k != 'VIBETERM_DICTATE_URL'}
            env['VIBETERM_STATE_DIR'] = state
            def cli(*args, resolve=''):
                return subprocess.run([str(HOST), 'dictation', *args], env=dict(env, VIBETERM_TEST_RESOLVE=resolve),
                                      capture_output=True, text=True, timeout=30)
            for answer in ['mac.tail1.ts.net=203.0.113.9', 'mac.tail1.ts.net=100.101.2.3,203.0.113.9', '']:
                r = cli('use', 'https://mac.tail1.ts.net:10000', resolve=answer)
                self.assertNotEqual(r.returncode, 0, answer)
                self.assertIn('100.64.0.0/10', r.stderr, answer)
                self.assertFalse(os.path.exists(os.path.join(state, 'dictation.json')))
            # A tailnet address passes the address check; it is then health-checked (nothing answers here).
            r = cli('use', 'https://mac.tail1.ts.net:10000', resolve='mac.tail1.ts.net=100.101.2.3,fd7a:115c:a1e0::1')
            self.assertNotEqual(r.returncode, 0)
            self.assertNotIn('100.64.0.0/10', r.stderr)
            path = os.path.join(state, 'dictation.json')
            with open(path, 'w') as f: json.dump({'url': 'http://127.0.0.1:3005'}, f)
            self.assertIn('http://127.0.0.1:3005（本机）', cli().stdout)

    def test_off_by_default(self):
        # helper 0.10.11: no setting, no environment override → nothing is sent anywhere; the phone
        # gets dictation_unavailable and recognises on device.
        with tempfile.TemporaryDirectory() as state:
            Stub.calls = []
            env = {k: v for k, v in os.environ.items() if k != 'VIBETERM_DICTATE_URL'}
            env.update(VIBETERM_STATE_DIR=state, SSH_ORIGINAL_COMMAND='vibe-host dictate')
            data = json.dumps({'v': 1, 'lang': 'zh', 'polish': True, 'size': 3}).encode() + b'\n' + b'abc'
            r = subprocess.run([str(HOST), 'ssh-gate'], input=data, env=env, capture_output=True, timeout=60)
            out = json.loads(r.stdout)
            self.assertEqual(out['error']['code'], 'dictation_unavailable', out)
            self.assertEqual(Stub.calls, [])

    def test_no_service(self):
        out = self.run_gate({'v': 1, 'lang': 'zh', 'polish': True, 'size': 3}, b'abc', url='http://127.0.0.1:9')
        self.assertEqual(out['error']['code'], 'dictation_unavailable')
        self.assertEqual(out['error']['message'], '这台 Mac 上没有运行听写服务', 'no ui: Chinese, as before')

    def test_bad_endpoint_override_is_off(self):
        # 0.16.1 (D-9): the environment override is held to the file's rule; a value no URL can
        # be built from is "off" (a JSON error), not a crash the phone sees as bad_response.
        for bad in ['::bad', 'http://[', 'http://example.com', 'not a url']:
            out = self.run_gate({'v': 1, 'lang': 'zh', 'polish': False, 'size': 3}, b'abc', url=bad)
            self.assertEqual(out['error']['code'], 'dictation_unavailable', (bad, out))
        self.assertEqual(Stub.calls, [])

    def test_stalled_upload_ends_as_incomplete(self):
        # 0.16.1 (D-5): a phone that stops sending while the connection stays open (a suspended
        # App, a link that died quietly) no longer keeps the process until sshd gives up: no byte
        # for the idle time (30 s; 1 s here) ends the request as `incomplete`, which the phone
        # retries. Nothing reaches the service.
        env = dict(os.environ, SSH_ORIGINAL_COMMAND='vibe-host dictate', VIBETERM_DICTATE_URL=self.url,
                   VIBETERM_TEST_DICTATE_IDLE_MS='1000')
        for sent in [json.dumps({'v': 1, 'mode': 'partial', 'lang': 'zh', 'size': 1000}).encode() + b'\n' + b'x' * 10,
                     b'{"v":1,"mode":"partial"']:   # mid-body, and mid-header
            p = subprocess.Popen([str(HOST), 'ssh-gate'], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
            try:
                p.stdin.write(sent); p.stdin.flush()
                started = time.monotonic()
                out = p.stdout.read()   # stdin stays open: only the idle limit can end this
                p.wait(timeout=10)
                elapsed = time.monotonic() - started
            finally:
                p.stdin.close(); p.stdout.close(); p.stderr.close()
                if p.poll() is None: p.kill(); p.wait()
            self.assertEqual(json.loads(out)['error']['code'], 'incomplete', (sent, out))
            self.assertTrue(0.9 <= elapsed < 8, elapsed)
        self.assertEqual(Stub.calls, [])

    def test_errors_in_app_language(self):
        # helper 0.14.0: `ui` is the App's language (`lang` stays the spoken one); English and
        # Spanish screens get the error in their language, Chinese byte for byte as before.
        for ui, expected in [('en', 'The dictation service isn’t running on this Mac.'),
                             ('es', 'El servicio de dictado no está en marcha en este Mac.'),
                             ('zh-Hans', '这台 Mac 上没有运行听写服务')]:
            out = self.run_gate({'v': 1, 'lang': 'es', 'ui': ui, 'polish': True, 'size': 3}, b'abc', url='http://127.0.0.1:9')
            self.assertEqual(out['error'], {'code': 'dictation_unavailable', 'message': expected, 'layer': out['error']['layer']}, ui)
        for header, audio in [({'v': 1, 'lang': 'en', 'ui': 'en', 'polish': True, 'size': 5}, b'abc'),
                              ({'v': 1, 'mode': 'nope', 'lang': 'en', 'ui': 'es', 'size': 3}, b'abc'),
                              ({'v': 1, 'lang': 'en', 'ui': 'en', 'polish': True, 'size': 25 * 1024 * 1024}, b'abc')]:
            message = self.run_gate(header, audio)['error']['message']
            self.assertNotRegex(message, '[\u4e00-\u9fff]', (header, message))

    def test_bad_requests(self):
        for header, audio, code in [
            ({'v': 1, 'lang': 'xx', 'polish': True, 'size': 3}, b'abc', 'bad_request'),
            ({'v': 1, 'lang': 'zh', 'polish': 'yes', 'size': 3}, b'abc', 'bad_request'),
            ({'v': 1, 'lang': 'zh', 'polish': True, 'size': 25 * 1024 * 1024}, b'abc', 'too_large'),
            ({'v': 1, 'lang': 'zh', 'polish': True, 'size': 5}, b'abc', 'incomplete'),
            ({'v': 1, 'lang': 'zh', 'polish': True, 'size': 2}, b'abc', 'bad_request'),
            ({'v': 2, 'lang': 'zh', 'polish': True, 'size': 3}, b'abc', 'unsupported_version'),
        ]:
            out = self.run_gate(header, audio)
            self.assertEqual(out.get('error', {}).get('code'), code, (header, out))
        self.assertEqual(Stub.calls, [], 'nothing reaches the service from a bad request')


    # Live modes (helper 0.6.0): what the App's streaming recognition uses.
    def test_partial_round(self):
        audio = b'RIFF' + bytes(4000)
        committed = '我们先看部署'
        out = self.run_gate({'v': 1, 'mode': 'partial', 'lang': 'zh', 'size': len(audio), 'from_ms': 3000, 'base_ms': 500, 'expect_ms': 4100, 'committed': committed}, audio)
        self.assertEqual(out['result'], {'commitText': '今天下午', 'commitEndMs': 2400, 'live': '三点开'})
        (call,) = Stub.calls
        self.assertTrue(call['path'].startswith('/v1/dictate/partial?'))
        q = dict(urllib.parse.parse_qsl(urllib.parse.urlsplit(call['path']).query))
        self.assertEqual(q, {'lang': 'zh', 'base_ms': '500', 'expect_ms': '4100', 'commit': '1', 'from_ms': '3000'})
        self.assertEqual(urllib.parse.unquote(call['headers']['x-hd-committed']), committed, 'committed text sent as an ASCII header')
        self.assertTrue(call['headers']['x-hd-committed'].isascii())
        self.assertEqual(call['body'], audio)

    def test_unknown_session_adds_no_context(self):
        # Best effort: a session id that names nothing still recognises, without x-hd-screen.
        audio = b'RIFF' + bytes(4000)
        for session in ['not-a-uuid', '00000000-0000-4000-8000-000000000000', 7]:
            Stub.calls = []
            out = self.run_gate({'v': 1, 'mode': 'partial', 'lang': 'zh', 'size': len(audio), 'from_ms': 0, 'session': session}, audio)
            self.assertTrue(out['ok'], out)
            (call,) = Stub.calls
            self.assertNotIn('x-hd-screen', {k.lower() for k in call['headers']})

    def test_phone_screen_context(self):
        # Kite Voice (helper 0.16.3): the keyboard's text around the cursor, for no session here.
        audio = b'RIFF' + bytes(4000)
        Stub.calls = []
        screen = '问一下  玮拓\n那边 ' + 'x' * 900
        out = self.run_gate({'v': 1, 'mode': 'partial', 'lang': 'zh', 'size': len(audio), 'from_ms': 0, 'screen': screen}, audio)
        self.assertTrue(out['ok'], out)
        (call,) = Stub.calls
        sent = urllib.parse.unquote(call['headers']['x-hd-screen'])
        self.assertTrue(call['headers']['x-hd-screen'].isascii())
        self.assertEqual(len(sent), 800, 'the newest 800 characters')
        self.assertEqual(sent, ('问一下 玮拓 那边 ' + 'x' * 900)[-800:])

    def test_partial_busy_and_undecodable(self):
        Stub.partial = (503, {'error': 'busy'})
        out = self.run_gate({'v': 1, 'mode': 'partial', 'lang': 'zh', 'size': 3}, b'abc')
        self.assertEqual(out['error']['code'], 'dictation_busy')
        Stub.partial = (200, {'segments': [], 'error': 'undecodable'})
        out = self.run_gate({'v': 1, 'mode': 'partial', 'lang': 'zh', 'size': 3, 'from_ms': 5000, 'base_ms': 2000}, b'abc')
        self.assertEqual(out['error']['code'], 'undecodable')

    def test_final_tail(self):
        Stub.final = (200, {'text': '三点开会。', 'id': 'd7', 'tail': True})
        out = self.run_gate({'v': 1, 'mode': 'final', 'lang': 'zh', 'size': 3, 'seconds': 9, 'from_ms': 6000, 'base_ms': 3500, 'committed': '今天下午'}, b'abc')
        self.assertEqual(out['result'], {'text': '三点开会。', 'tail': True, 'id': 'd7'})
        q = dict(urllib.parse.parse_qsl(urllib.parse.urlsplit(Stub.calls[0]['path']).query))
        self.assertEqual((q['from_ms'], q['tail'], q['base_ms'], q['source']), ('6000', '1', '3500', 'kitestring'))
        self.assertEqual(len(Stub.calls), 1, 'the final does not polish (the App asks separately)')

    def test_final_job_headers(self):
        Stub.final = (200, {'text': 'Ready.', 'tail': False})
        header = {'v': 1, 'mode': 'final', 'lang': 'en', 'size': 3, 'request_key': 'a' * 64, 'review': True, 'recording_id': '12345678-1234-1234-1234-123456789abc'}
        self.assertTrue(self.run_gate(header, b'abc')['ok'])
        headers = Stub.calls[-1]['headers']
        self.assertEqual(headers['x-hd-request-key'], 'a' * 64)
        self.assertEqual(headers['x-hd-recording-id'], header['recording_id'])
        self.assertEqual(headers['x-hd-review'], '1')
        for bad in ['wrong', 'z' * 64]:
            self.assertEqual(self.run_gate({**header, 'request_key': bad}, b'abc')['error']['code'], 'bad_request')
        Stub.final = (409, {'error': 'conflict'})
        self.assertEqual(self.run_gate(header, b'abc')['error']['code'], 'dictation_conflict')
        for ui, expected in [('en', 'The dictation request changed'), ('es', 'La solicitud de dictado ha cambiado')]:
            self.assertIn(expected, self.run_gate({**header, 'ui': ui}, b'abc')['error']['message'])

    def test_cancel_recording_is_header_only(self):
        recording = '12345678-1234-1234-1234-123456789ABC'
        header = {'v': 1, 'mode': 'cancel', 'size': 0, 'recording_id': recording}
        self.assertEqual(self.run_gate(header, b'')['result'], {'ok': True})
        self.assertEqual(Stub.calls[-1]['path'], '/v1/dictate/cancel')
        self.assertEqual(json.loads(Stub.calls[-1]['body']), {'recording_id': recording.lower()})
        self.assertEqual(Stub.calls[-1]['headers']['x-happy-dictate'], '1')
        for changed, payload in [({'recording_id': 'invalid'}, b''), ({'size': 1}, b'x'), ({}, b'x')]:
            self.assertEqual(self.run_gate({**header, **changed}, payload)['error']['code'], 'bad_request')

    def test_active_responses_have_a_total_deadline(self):
        Stub.pace = 'cancel'
        header = {'v': 1, 'mode': 'cancel', 'size': 0, 'recording_id': '12345678-1234-1234-1234-123456789ABC'}
        start = time.monotonic()
        self.assertEqual(self.run_gate(header, b'')['error']['code'], 'dictation_timeout')
        self.assertLess(time.monotonic() - start, 11)
        Stub.pace = 'health'
        with tempfile.TemporaryDirectory() as state:
            env = {k: v for k, v in os.environ.items() if k != 'VIBETERM_DICTATE_URL'}
            env['VIBETERM_STATE_DIR'] = state
            p = subprocess.run([str(HOST), 'dictation', 'use', self.url], env=env, capture_output=True, timeout=14)
            self.assertNotEqual(p.returncode, 0)
            self.assertFalse(os.path.exists(os.path.join(state, 'dictation.json')))

    def test_upload_has_separate_room_in_the_deadline(self):
        Stub.pace = 'upload'
        audio = b'RIFF' + bytes(16 * 32768)
        # 14 s of upload and 13 s of service > the partial's 25 s, but fits with the transfer.
        out = self.run_gate({'v': 1, 'mode': 'partial', 'lang': 'zh', 'size': len(audio)}, audio)
        self.assertEqual(out['result'], Stub.partial[1])

    def test_deadline_is_retryable(self):
        audio = b'RIFF' + bytes(4000)
        for mode in ['partial', 'final']:
            Stub.partial = (504, {'error': 'timeout'})
            Stub.final = (504, {'error': 'timeout'})
            out = self.run_gate({'v': 1, 'mode': mode, 'lang': 'zh', 'size': len(audio)}, audio)
            self.assertEqual(out['error']['code'], 'dictation_timeout')

    def test_final_without_committed_is_whole(self):
        out = self.run_gate({'v': 1, 'mode': 'final', 'lang': 'zh', 'size': 3, 'from_ms': 6000, 'base_ms': 3500}, b'abc')
        self.assertEqual(out['result']['tail'], False)
        q = dict(urllib.parse.parse_qsl(urllib.parse.urlsplit(Stub.calls[0]['path']).query))
        self.assertNotIn('from_ms', q); self.assertNotIn('base_ms', q)
        self.assertNotIn('x-hd-committed', Stub.calls[0]['headers'])

    def test_final_undecodable_tail(self):
        Stub.final = (422, {'error': 'undecodable'})
        out = self.run_gate({'v': 1, 'mode': 'final', 'lang': 'zh', 'size': 3, 'from_ms': 6000, 'base_ms': 3500, 'committed': '甲'}, b'abc')
        self.assertEqual(out['error']['code'], 'undecodable')

    def test_polish_mode_and_guard(self):
        text = '把 ~/bin/run.sh 的 --port 改成 8080 吧'.encode()
        Stub.polish = {'text': '把 ~/bin/run.sh 的 --port 改成 8080。'}
        out = self.run_gate({'v': 1, 'mode': 'polish', 'lang': 'zh', 'size': len(text), 'id': 'd9'}, text)
        self.assertEqual(out['result'], {'text': '把 ~/bin/run.sh 的 --port 改成 8080。', 'polished': True})
        self.assertEqual(json.loads(Stub.calls[0]['body'])['id'], 'd9')
        Stub.polish = {'text': '把 run.sh 的端口改成 8080。'}
        out = self.run_gate({'v': 1, 'mode': 'polish', 'lang': 'zh', 'size': len(text)}, text)
        self.assertEqual(out['result']['polished'], False)
        self.assertEqual(out['result']['text'], text.decode().strip(), 'a polish that drops a path or flag is not used')
        self.assertEqual(out['result']['note'], 'guarded')
        Stub.polish = {'text': '开会', 'shrunk': True}
        out = self.run_gate({'v': 1, 'mode': 'polish', 'lang': 'zh', 'size': len(text)}, text)
        self.assertEqual((out['result']['polished'], out['result']['note']), (False, 'shrunk'))

    def test_polish_explained_tokens(self):
        # Helper 0.16.5: a token the service accounted for (a recognition fix) does not refuse the polish.
        text = '后面有8个我可以自己修吗 OPS5.5'.encode()
        Stub.polish = {'text': '后面有bug，我可以自己修吗？Opus5.5', 'explained': ['8', 'OPS5.5']}
        out = self.run_gate({'v': 1, 'mode': 'polish', 'lang': 'zh', 'size': len(text)}, text)
        self.assertEqual(out['result'], {'text': '后面有bug，我可以自己修吗？Opus5.5', 'polished': True})
        # Only those: another lost token still refuses it, and a path, flag or URL is never explained.
        Stub.polish = {'text': '后面有bug，我可以自己修吗？', 'explained': ['8']}
        out = self.run_gate({'v': 1, 'mode': 'polish', 'lang': 'zh', 'size': len(text)}, text)
        self.assertEqual((out['result']['polished'], out['result']['note'], out['result']['lost']), (False, 'guarded', ['OPS5.5']))
        text = '把 ~/bin/run.sh 的 --port 改成 8080 吧'.encode()
        Stub.polish = {'text': '把 run.sh 的端口改成 8080。', 'explained': ['~/bin/run.sh', '--port']}
        out = self.run_gate({'v': 1, 'mode': 'polish', 'lang': 'zh', 'size': len(text)}, text)
        self.assertEqual((out['result']['polished'], out['result']['note']), (False, 'guarded'))
        # On a second pass the explanation covers the last polish and the original alike.
        body = json.dumps({'text': '明天2 点开会。', 'raw': '明天2 点开会'}, ensure_ascii=False).encode()
        Stub.polish = {'text': '明天两点开会。', 'explained': ['2']}
        out = self.run_gate({'v': 1, 'mode': 'polish', 'lang': 'zh', 'size': len(body), 'again': True}, body)
        self.assertEqual(out['result'], {'text': '明天两点开会。', 'polished': True})

    def test_polish_again(self):
        # 再润色 (helper 0.6.1): the payload is JSON {text: the last polish, raw: the recognised original}.
        raw = '把 ~/bin/run.sh 的 --port 改成 8080 吧 嗯'
        body = json.dumps({'text': '把 ~/bin/run.sh 的 --port 改成 8080。', 'raw': raw}, ensure_ascii=False).encode()
        Stub.polish = {'text': '把 ~/bin/run.sh 的 --port 改成 8080 吧。'}
        out = self.run_gate({'v': 1, 'mode': 'polish', 'lang': 'zh', 'size': len(body), 'id': 'd9', 'again': True}, body)
        self.assertEqual(out['result'], {'text': '把 ~/bin/run.sh 的 --port 改成 8080 吧。', 'polished': True})
        sent = json.loads(Stub.calls[0]['body'])
        self.assertEqual((sent['text'], sent['raw'], sent['again'], sent['id']), ('把 ~/bin/run.sh 的 --port 改成 8080。', raw, True, 'd9'))
        # The guard holds the original's tokens, not the last polish's.
        Stub.polish = {'text': '把 run.sh 的端口改成 8080 吧。'}
        out = self.run_gate({'v': 1, 'mode': 'polish', 'lang': 'zh', 'size': len(body), 'again': True}, body)
        self.assertEqual((out['result']['polished'], out['result']['note']), (False, 'guarded'))
        self.assertEqual(out['result']['text'], '把 ~/bin/run.sh 的 --port 改成 8080。', 'the last polish stays')
        # ...and the last polish's too: a number the first pass wrote may not change in the second.
        body2 = json.dumps({'text': '明天3点开会。', 'raw': '明天三点开会'}, ensure_ascii=False).encode()
        Stub.polish = {'text': '明天4点开会。'}
        out = self.run_gate({'v': 1, 'mode': 'polish', 'lang': 'zh', 'size': len(body2), 'again': True}, body2)
        self.assertEqual((out['result']['polished'], out['result']['note'], out['result']['text']), (False, 'guarded', '明天3点开会。'))
        out = self.run_gate({'v': 1, 'mode': 'polish', 'lang': 'zh', 'size': 5, 'again': True}, b'plain')
        self.assertEqual(out['error']['code'], 'bad_request', 'again needs JSON with text and raw')
        out = self.run_gate({'v': 1, 'mode': 'polish', 'lang': 'zh', 'size': 13, 'again': True}, b'{"text":"x"}\n')
        self.assertEqual(out['error']['code'], 'bad_request')

    def test_polish_failure_is_typed(self):
        # Build 54: why a polish did not happen reaches the App (it used to be "unavailable" for all),
        # so a refused result, a timeout and a text too long are told apart from a service that is down.
        text = '今天下午三点开会'.encode()
        for status, reply, note in [(200, {'text': None, 'failed': 'rejected'}, 'rejected'),
                                    (200, {'text': None, 'failed': 'timeout'}, 'timeout'),
                                    (200, {'text': None}, 'unavailable'),
                                    (413, {'error': 'text too long', 'failed': 'too_long'}, 'too_long'),
                                    (500, {'error': 'boom'}, 'failed'),
                                    (200, {'text': None, 'busy': True}, 'busy')]:
            Stub.polish_status = status; Stub.polish = reply
            out = self.run_gate({'v': 1, 'mode': 'polish', 'lang': 'zh', 'size': len(text)}, text)
            self.assertEqual((out['result']['text'], out['result']['polished'], out['result']['note']), (text.decode(), False, note), reply)
        out = self.run_gate({'v': 1, 'mode': 'polish', 'lang': 'zh', 'size': len(text)}, text, url='http://127.0.0.1:9')
        self.assertEqual(out['result']['note'], 'unavailable', 'no service: kept, unavailable')

    def test_polish_retry_reuse_and_long_payload(self):
        text = '今天下午三点开会'.encode()
        self.run_gate({'v': 1, 'mode': 'polish', 'lang': 'zh', 'size': len(text), 'reuse': True}, text)
        self.assertIs(json.loads(Stub.calls[-1]['body']).get('reuse'), True, 'a retry may reuse a finished polish')
        self.run_gate({'v': 1, 'mode': 'polish', 'lang': 'zh', 'size': len(text)}, text)
        self.assertNotIn('reuse', json.loads(Stub.calls[-1]['body']), '再润色 asks for a new round')
        # A long English dictation with its original (again) is over the old 64 KiB.
        long = ('Please send the updated quote before Friday. ' * 900).strip()
        body = json.dumps({'text': long, 'raw': long}).encode()
        self.assertGreater(len(body), 64 * 1024)
        Stub.polish = {'text': long}
        out = self.run_gate({'v': 1, 'mode': 'polish', 'lang': 'en', 'size': len(body), 'again': True}, body)
        self.assertNotIn('error', out, out)

    def test_polish_waits_for_the_service_deadline(self):
        # The service gives a polish at least 45 s; the helper used to give up after 20 s + 0.04 s
        # per character (20.3 s here) and report the service as unavailable.
        Stub.polish_delay = 21.5
        text = '今天下午三点开会'.encode()
        out = self.run_gate({'v': 1, 'mode': 'polish', 'lang': 'zh', 'size': len(text)}, text)
        self.assertEqual(out['result'], {'text': '今天下午3点开会。', 'polished': True})

    def test_final_passes_audio_level(self):
        # App build 64: the service's level of the recording reaches the App (numbers and a flag only).
        Stub.final = (200, {'text': '开会', 'id': 'd7', 'tail': False, 'audio': {'db': -52.5, 'quiet': True, 'samples': [1, 2]}})
        out = self.run_gate({'v': 1, 'mode': 'final', 'lang': 'zh', 'size': 3}, b'abc')
        self.assertEqual(out['result'], {'text': '开会', 'tail': False, 'id': 'd7', 'audio': {'db': -52.5, 'quiet': True}})
        for audio in [None, 'loud', {'db': 'x', 'quiet': 'yes'}]:
            Stub.final = (200, {'text': '开会', 'tail': False, **({} if audio is None else {'audio': audio})})
            out = self.run_gate({'v': 1, 'mode': 'final', 'lang': 'zh', 'size': 3}, b'abc')
            self.assertNotIn('audio', out['result'], audio)

    def test_capture_fields_and_client(self):
        # Helper 0.16.4 (Kite Voice build 8): capture fields reach the service as headers (plain words
        # only) and "client": "murmur" keeps Kite Voice's dictations apart; anything else stays kitestring.
        Stub.final = (200, {'text': '开会', 'id': 'd8', 'tail': False})
        self.run_gate({'v': 1, 'mode': 'final', 'lang': 'zh', 'size': 3, 'vp': True, 'input': 'bluetoothHFP', 'mic_mode': 'voiceIsolation', 'client': 'murmur'}, b'abc')
        call = Stub.calls[-1]
        headers = {k.lower(): v for k, v in call['headers'].items()}
        self.assertEqual((headers.get('x-hd-vp'), headers.get('x-hd-input'), headers.get('x-hd-mic-mode')), ('1', 'bluetoothHFP', 'voiceIsolation'))
        self.assertIn('source=murmur', call['path'])
        self.run_gate({'v': 1, 'mode': 'final', 'lang': 'zh', 'size': 3, 'vp': False, 'input': 'a b\r\nx', 'mic_mode': 'x' * 33, 'client': 'other'}, b'abc')
        call = Stub.calls[-1]
        headers = {k.lower(): v for k, v in call['headers'].items()}
        self.assertEqual(headers.get('x-hd-vp'), '0')
        self.assertNotIn('x-hd-input', headers); self.assertNotIn('x-hd-mic-mode', headers)
        self.assertIn('source=kitestring', call['path'])

    def test_feedback_mode(self):
        # App build 64: what the user sent of a dictation, to the service's feedback endpoint, once.
        body = json.dumps({'id': 'd42', 'final': '今天下午4点开会', 'shown': '今天下午3点开会。', 'revised': True}, ensure_ascii=False).encode()
        out = self.run_gate({'v': 1, 'mode': 'feedback', 'size': len(body)}, body)
        self.assertEqual(out['result'], {'ok': True})
        call = Stub.calls[-1]
        self.assertEqual(call['path'], '/v1/dictate/feedback')
        self.assertEqual(call['headers'].get('x-happy-dictate'), '1')
        self.assertEqual(json.loads(call['body']), {'id': 'd42', 'final': '今天下午4点开会', 'shown': '今天下午3点开会。', 'revised': True})
        # Already taken (the service accepts a dictation once): not an error, ok false.
        Stub.feedback = (200, {'ok': False})
        self.assertEqual(self.run_gate({'v': 1, 'mode': 'feedback', 'size': len(body)}, body)['result'], {'ok': False})
        # Helper 0.16.4 (App build 68): channel passed on; an odd value is left out.
        with_channel = json.dumps({'id': 'd44', 'final': 'x', 'shown': 'x', 'revised': False, 'channel': 'app', 'extra': 1}).encode()
        self.run_gate({'v': 1, 'mode': 'feedback', 'size': len(with_channel)}, with_channel)
        self.assertEqual(json.loads(Stub.calls[-1]['body']), {'id': 'd44', 'final': 'x', 'shown': 'x', 'revised': False, 'channel': 'app'})
        for odd in ['App', '', 'x' * 17, 7, 'a b']:
            payload = json.dumps({'id': 'd45', 'final': 'x', 'channel': odd}).encode()
            self.run_gate({'v': 1, 'mode': 'feedback', 'size': len(payload)}, payload)
            self.assertNotIn('channel', json.loads(Stub.calls[-1]['body']), odd)
        # Kite Voice build 8: outcome kept/unknown passed on; anything else left out.
        for outcome, sent in [('unknown', True), ('kept', True), ('deleted', False)]:
            payload = json.dumps({'id': 'd46', 'final': '', 'channel': 'keyboard', 'outcome': outcome}).encode()
            self.run_gate({'v': 1, 'mode': 'feedback', 'size': len(payload)}, payload)
            self.assertEqual(json.loads(Stub.calls[-1]['body']).get('outcome'), outcome if sent else None, outcome)
        minimal = json.dumps({'id': 'd43', 'final': 'x'}).encode()
        self.run_gate({'v': 1, 'mode': 'feedback', 'size': len(minimal)}, minimal)
        self.assertEqual(json.loads(Stub.calls[-1]['body']), {'id': 'd43', 'final': 'x', 'revised': False})
        Stub.feedback = (500, {'error': 'boom'})
        self.assertEqual(self.run_gate({'v': 1, 'mode': 'feedback', 'size': len(body)}, body)['error']['code'], 'dictation_failed')
        calls = len(Stub.calls)
        for payload in [b'plain', json.dumps({'final': 'x'}).encode(), json.dumps({'id': 'x' * 65, 'final': 'x'}).encode(),
                        json.dumps({'id': 'd1', 'final': 3}).encode()]:
            self.assertEqual(self.run_gate({'v': 1, 'mode': 'feedback', 'size': len(payload)}, payload)['error']['code'], 'bad_request', payload)
        self.assertEqual(self.run_gate({'v': 1, 'mode': 'feedback', 'size': 0}, b'')['error']['code'], 'bad_request')
        self.assertEqual(self.run_gate({'v': 1, 'mode': 'feedback', 'size': 64 * 1024 + 1}, b'')['error']['code'], 'too_large')
        self.assertEqual(self.run_gate({'v': 1, 'mode': 'feedback', 'size': len(body) + 1}, body)['error']['code'], 'incomplete')
        self.assertEqual(len(Stub.calls), calls, 'nothing malformed reaches the service')

    def test_unknown_mode(self):
        out = self.run_gate({'v': 1, 'mode': 'stream', 'lang': 'zh', 'size': 3}, b'abc')
        self.assertEqual(out['error']['code'], 'bad_request')
        self.assertEqual(Stub.calls, [])


if __name__ == '__main__':
    unittest.main(verbosity=2)
