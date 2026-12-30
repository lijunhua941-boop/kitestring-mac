#!/usr/bin/env python3
"""Isolated hook/installer checks. No agent credentials or real login items are used."""
import concurrent.futures
import fcntl
import json
import os
from pathlib import Path
import pty
import select
import shlex
import subprocess
import tempfile
import time
import unittest
import uuid

REPO = Path(__file__).resolve().parents[2]

def prewarm(path):
    """macOS assesses a freshly written executable on its first exec (0.4-6 s observed); run each
    fixture once with an argument every fixture rejects, so the helper's own 2-second launch
    deadlines measure the fixture, not the system's first-run scan."""
    import subprocess as _sp
    try: _sp.run([str(path), '--prewarm'], capture_output=True, timeout=30)
    except Exception: pass

HOST = REPO / 'mac/.build/debug/vibe-host'


class Hooks(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='vt-hooks-')
        self.root = Path(self.temp.name)
        self.home = self.root / "h ' quote $literal"
        self.home.mkdir()
        self.share = self.home / '.local/share/vibeterm'
        self.share.mkdir(parents=True)
        self.state = self.root / 'state'
        self.sid = str(uuid.uuid4())
        self.env = dict(os.environ, VIBETERM_LANG='zh-Hans', HOME=str(self.home), VIBETERM_STATE_DIR=str(self.state),
                        VIBETERM_TMUX_SOCKET=str(self.root / 'socket'),
                        VIBETERM_AUTHORIZED_KEYS=str(self.home / '.ssh/authorized_keys'))
        for key in list(self.env):
            if key.startswith('VIBETERM_AGENT_OVERRIDE_') or key in ('VIBETERM_SESSION_ID', 'TMUX', 'SSH_CONNECTION', 'XPC_SERVICE_NAME'):
                self.env.pop(key)
        self.env['VIBETERM_OSASCRIPT'] = str(self.root / 'osascript')
        self.write_script(self.root / 'osascript', '''#!/usr/bin/python3
import json, os, sys
from pathlib import Path
script = sys.stdin.read()
p = Path(os.environ['HOME']) / 'login-items.json'
items = json.loads(p.read_text()) if p.exists() else []
with (p.parent / 'osa-calls').open('a') as out: out.write(script + '\\n')
if os.environ.get('OSA_FAIL'): sys.exit(1)
if os.environ.get('OSA_HANG'):
    if os.environ.get('OSA_IGNORE_TERM'):
        import signal; signal.signal(signal.SIGTERM, signal.SIG_IGN)
    import time; time.sleep(60)
assert sys.argv[1] == '-'
path = sys.argv[2]
if 'make login item' in script:
    assert 'exists login item whose path is itemPath' in script
    assert 'hidden:true' in script
    if path not in items: items.append(path)
elif 'delete every login item whose path is itemPath' in script:
    items = [i for i in items if i != path]
else: sys.exit(2)
p.write_text(json.dumps(items))
''')
        self.env['VIBETERM_TMUX_BIN'] = str(self.root / 'tmux')
        self.write_script(self.root / 'tmux', '''#!/usr/bin/python3
import json, os, sys
from pathlib import Path
args = sys.argv[1:]
root = Path(os.environ['VIBETERM_STATE_DIR']).parent
file = root / 'argv.json'
if args == ['-V']: print('tmux 3.6a'); sys.exit(0)
a = args[5:]
if a and a[0] == '-N': a = a[1:]
if not a: sys.exit(1)
op = a[0]
with (root / 'tmux-calls').open('a') as out: out.write(json.dumps(a) + '\\n')
if op == 'show-options':
    mode = os.environ.get('SERVER_PROBE', '')
    if mode == 'timeout':
        import time; time.sleep(10)
    if mode:
        print('no server running' if mode == 'stopped' else 'permission denied', file=sys.stderr)
        sys.exit(1)
    print('off'); print('123 3.6a')
elif op == 'display-message': print('123')
elif op == 'new-session': file.write_text(json.dumps(a))
elif op == 'list-panes':
    if os.environ.get('FAKE_PANES'): print(os.environ['FAKE_PANES'])
    elif file.exists():
        saved = json.loads(file.read_text())
        name = saved[saved.index('-s')+1]
        print('123\\t%s\\t123\\t%s\\t%s\\t0\\t%%0\\t0\\t120x40' % (name, os.environ['FAKE_PANE_PID'], os.environ.get('FAKE_PANE_DEAD', '0')))
elif op == 'has-session':
    if not file.exists(): print("can't find session", file=sys.stderr); sys.exit(1)
elif op == 'kill-session': file.unlink(missing_ok=True)
elif op == 'kill-server': (root / 'socket').unlink(missing_ok=True)
elif op == 'capture-pane':
    if os.environ.get('CAPTURE_HANG'):
        import time; time.sleep(10)
    for i, word in enumerate(a):
        if word == 'capture-pane':
            screens = json.loads(os.environ.get('FAKE_SCREENS', '{}'))
            print(screens.get(a[i+3], os.environ.get('FAKE_SCREEN', ' Do you want to proceed?\\n ❯ 1. Yes\\n   2. No\\n Esc to cancel · Tab to amend')).replace('\\\\n', '\\n'))
        elif word == 'display-message' and not os.environ.get('CAPTURE_PARTIAL'):
            target = a[i+3]
            if os.environ.get('FAKE_PANES'):
                row = next(line.split('\\t') for line in os.environ['FAKE_PANES'].splitlines() if line.split('\\t')[6] == target)
                name = row[1]
            else:
                saved = json.loads(file.read_text()); name = saved[saved.index('-s')+1]
            fields = {'pid': '456' if os.environ.get('CAPTURE_WRONG_ID') else '123',
                      'pane_pid': os.environ['FAKE_PANE_PID'], 'session_created': '123', 'session_name': name, 'pane_dead': '0'}
            footer = a[i+4]
            for field, value in fields.items(): footer = footer.replace('#{' + field + '}', value)
            print(footer)
    if os.environ.get('CAPTURE_FAIL'): sys.exit(1)
else: sys.exit(1)
''')
        self.env['FAKE_PANE_PID'] = str(os.getpid())
        (self.root / 'socket').touch()
        (self.share / 'tmux.conf').write_text('# VibeTerm managed tmux config v3\n')

    def tearDown(self):
        self.temp.cleanup()

    @staticmethod
    def write_script(path, text):
        path.write_text(text)
        path.chmod(0o755)
        prewarm(path)

    def run_host(self, args, data=b'', env=None):
        return subprocess.run([str(HOST)] + args, input=data, env=env or self.env,
                              capture_output=True, timeout=5)

    def notify(self, event='Stop', agent='claude', payload=None, sid=None):
        env = dict(self.env, VIBETERM_SESSION_ID=sid or self.sid)
        data = json.dumps(payload or {}).encode()
        result = self.run_host(['notify', '--agent', agent, '--event', event], data, env)
        self.assertEqual((result.returncode, result.stdout, result.stderr), (0, b'', b''))
        return result

    @property
    def status(self):
        return self.state / 'status' / (self.sid + '.json')

    def rpc(self, op, params=None):
        result = self.run_host(['rpc'], json.dumps({'v': 1, 'op': op, 'params': params or {}}).encode())
        response = json.loads(result.stdout)
        self.assertTrue(response['ok'], response)
        return response['result']

    def create(self, agent='claude', login=False):
        value = self.rpc('create', {'agent': agent, 'login': login})
        self.sid = value['id']
        return value

    def listed(self):
        return self.rpc('list')['sessions'][0]

    def install(self, *args, fail=False, extra=None):
        env = dict(self.env)
        if fail: env['OSA_FAIL'] = '1'
        env.update(extra or {})
        result = subprocess.run(['/bin/sh', str(REPO / 'scripts/install.sh'), '--prefix-home', str(self.home), *args],
                                env=env, capture_output=True, timeout=90)
        self.assertEqual(result.returncode, 0, result.stdout.decode() + result.stderr.decode())
        return result

    def uninstall(self, fail=False, extra=None):
        env = dict(self.env)
        if fail: env['OSA_FAIL'] = '1'
        env.update(extra or {})
        result = subprocess.run(['/bin/sh', str(REPO / 'scripts/uninstall.sh'), '--prefix-home', str(self.home)],
                                env=env, capture_output=True, timeout=15)
        self.assertEqual(result.returncode, 0, result.stderr.decode())
        return result

    def test_no_identity_or_invalid_identity_never_reads_stdin(self):
        for sid in (None, '../escape', self.sid + '\n', str(uuid.uuid1())):
            env = dict(self.env)
            if sid is not None: env['VIBETERM_SESSION_ID'] = sid
            process = subprocess.Popen([str(HOST), 'notify', '--agent', 'claude', '--event', 'Stop'],
                                       env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            process.wait(timeout=1)  # stdin is deliberately still open
            out, err = process.communicate()
            self.assertEqual((process.returncode, out, err), (0, b'', b''))
            self.assertFalse(self.state.exists())

    def test_mapping_seq_privacy_and_permissions(self):
        events = [('claude', 'UserPromptSubmit', None, 'working', 'prompt'),
                  ('claude', 'Notification', 'permission_prompt', 'waiting', 'permission'),
                  ('claude', 'PostToolUse', None, 'working', 'tool'),
                  ('claude', 'Notification', 'elicitation_dialog', 'waiting', 'question'),
                  ('claude', 'Notification', 'elicitation_url_dialog', 'waiting', 'question'),
                  ('claude', 'Stop', None, 'done', 'stop'),
                  ('codex', 'UserPromptSubmit', None, 'working', 'prompt'),
                  ('codex', 'PermissionRequest', None, 'waiting', 'permission'),
                  ('claude', 'PermissionRequest', None, 'waiting', 'permission'),
                  ('codex', 'PostToolUse', None, 'working', 'tool'),
                  ('codex', 'Stop', None, 'done', 'stop')]
        episode = None
        for seq, (agent, event, notification, activity, reason) in enumerate(events, 1):
            self.notify(event, agent, {'notification_type': notification, 'session_id': str(uuid.uuid4()),
                                     'message': 'SECRET_BODY', 'cwd': '/SECRET_PATH', 'command': 'SECRET_COMMAND'}, self.sid.upper())
            record = json.loads(self.status.read_text())
            # A waiting snapshot also names the seq its waiting episode began at (0.16.6, lock-screen alerts).
            # 0.18.0: `since`, when the turn began (a time, no content), for the "done" alert.
            expected = {'v', 'session_id', 'agent', 'activity', 'reason', 'source', 'at', 'seq', 'since'}
            self.assertEqual(set(record), expected | ({'episode'} if activity == 'waiting' else set()))
            # Claude's Notification right after waiting (a second hook, the same dialog) keeps the
            # episode; any other waiting hook opens a dialog of its own (helper 0.16.7).
            if activity != 'waiting': episode = None
            elif not (episode and agent == 'claude' and event == 'Notification'): episode = seq
            if activity == 'waiting': self.assertEqual(record['episode'], episode, (seq, event))
            self.assertEqual((record['activity'], record['reason'], record['seq']), (activity, reason, seq))
            self.assertEqual(record['session_id'], self.sid)
            self.assertRegex(record['at'], r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$')
            self.assertNotIn('SECRET', self.status.read_text())
        self.assertEqual(self.status.stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.status.parent.stat().st_mode & 0o777, 0o700)
        self.assertFalse((self.state / 'sessions.json').exists())

    def test_claude_failed_or_interrupted_turn_is_not_working_or_successful(self):
        self.create()
        for event, error, reason in [('StopFailure', 'rate_limit', 'rate_limit'), ('StopFailure', 'server_error', 'error'),
                                     ('Interrupt', None, 'interrupt')]:
            self.notify('UserPromptSubmit')
            self.assertEqual(self.listed()['activity'], 'working')
            old = self.status.read_bytes()
            self.notify(event, payload={'agent_id': 'child', 'error': error})
            self.assertEqual(old, self.status.read_bytes())
            self.notify(event, payload={'error': error, 'last_assistant_message': 'SECRET_BODY', 'error_details': 'SECRET_PATH'})
            record = json.loads(self.status.read_text())
            self.assertEqual((record['activity'], record['reason']), ('stopped', reason))
            self.assertGreater(record['seq'], json.loads(old)['seq'])
            self.assertNotIn('SECRET', self.status.read_text())
            self.assertNotIn('activity', self.listed())
            self.notify('UserPromptSubmit')
            self.notify('Stop')
            self.assertEqual(self.listed()['activity'], 'done')

    def test_idle_unknown_and_invalid_input_preserve_done(self):
        self.notify()
        before = self.status.read_bytes()
        for event, notification in [('Notification', 'idle_prompt'), ('Notification', 'other'), ('Bogus', None)]:
            self.notify(event, payload={'notification_type': notification})
            self.assertEqual(self.status.read_bytes(), before)
        env = dict(self.env, VIBETERM_SESSION_ID=self.sid)
        for data in (b'{', b'[]'):
            r = self.run_host(['notify', '--agent', 'claude', '--event', 'Stop'], data, env)
            self.assertEqual((r.returncode, r.stdout, r.stderr), (0, b'', b''))
            self.assertEqual(self.status.read_bytes(), before)
        for args in (['notify'], ['notify', '--agent', 'other', '--event', 'Stop'], ['notify', '--event', 'Stop']):
            r = self.run_host(args, b'{}', env)
            self.assertEqual((r.returncode, r.stdout, r.stderr), (0, b'', b''))

    def test_oversized_activity_invalidates_done_and_recovers(self):
        self.create()
        self.notify('Stop')
        previous = json.loads(self.status.read_text())['seq']
        self.notify('UserPromptSubmit', payload={'prompt': 'x' * 65536})
        self.assertNotIn('activity', self.listed())
        self.notify('UserPromptSubmit')
        self.assertEqual(self.listed()['activity'], 'working')
        self.assertGreater(json.loads(self.status.read_text())['seq'], previous)
        self.notify('Stop')
        self.assertEqual(self.listed()['activity'], 'done')

    def test_oversized_known_events_drop_body_unknown_identity_or_event_does_not(self):
        self.notify('Stop')
        before = self.status.read_bytes()
        self.notify('Bogus', payload={'body': 'x' * 65536})
        self.notify('UserPromptSubmit', agent='other', payload={'body': 'x' * 65536})
        self.notify('UserPromptSubmit', sid='invalid', payload={'body': 'x' * 65536})
        self.notify('PermissionRequest', agent='other', payload={'body': 'x' * 65536})
        self.notify('PermissionRequest', sid='invalid', payload={'body': 'x' * 65536})
        self.assertEqual(self.status.read_bytes(), before)
        # Event and identity come from argv/env, so an oversized PermissionRequest (a Write of a
        # large file) still means "the dialog is open": only its body is dropped. Events whose
        # meaning depends on the body (subagent, notification type, start source) still discard.
        for agent, events in [('claude', ['UserPromptSubmit', 'PostToolUse', 'Stop', 'PermissionRequest', 'Notification', 'SessionStart']),
                              ('codex', ['UserPromptSubmit', 'PostToolUse', 'Stop', 'PermissionRequest', 'SessionStart'])]:
            self.notify('Stop', agent=agent)
            seq = json.loads(self.status.read_text())['seq']
            for event in events:
                self.notify(event, agent=agent, payload={'body': 'x' * 65536})
                if event == 'PermissionRequest':
                    record = json.loads(self.status.read_text())
                    self.assertEqual((record['agent'], record['activity'], record['reason'], record['source']),
                                     (agent, 'waiting', 'permission', agent + ':PermissionRequest'), (agent, event))
                    self.assertGreater(record['seq'], seq)
                    self.assertNotIn('xxxx', self.status.read_text())
                else:
                    self.assertFalse(self.status.exists(), (agent, event))
                self.notify('Stop', agent=agent)
                following = json.loads(self.status.read_text())['seq']
                self.assertGreater(following, seq)
                seq = following
        # Codex's PreToolUse (only request_user_input subscribes it) means a question only with
        # the tool's name from its body: an oversized one changes nothing.
        before = self.status.read_bytes()
        self.notify('PreToolUse', agent='codex', payload={'tool_name': 'request_user_input', 'body': 'x' * 65536})
        self.assertEqual(self.status.read_bytes(), before)

    def test_oversized_permission_request_lists_waiting(self):
        self.create()
        self.notify('Stop')
        self.assertEqual(self.listed()['activity'], 'done')
        self.notify('PermissionRequest', payload={'tool_input': {'content': 'x' * 70000}})
        listed = self.listed()
        self.assertEqual((listed['activity'], listed['activity_reason']), ('waiting', 'permission'))
        # A subagent's oversized dialog counts too (waiting never needed agent_id to be read).
        self.notify('PermissionRequest', payload={'agent_id': 'sub', 'tool_input': {'content': 'x' * 70000}})
        self.assertEqual(self.listed()['activity'], 'waiting')
        # Still verified against the screen: no dialog visible means no waiting.
        self.env['FAKE_SCREEN'] = ' > \\n  ? for shortcuts'
        self.assertNotIn('activity', self.listed())

    def test_unclosed_stdin_is_bounded(self):
        env = dict(self.env, VIBETERM_SESSION_ID=self.sid)
        p = subprocess.Popen([str(HOST), 'notify', '--agent', 'claude', '--event', 'Stop'],
                             env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        p.stdin.write(b'{}'); p.stdin.flush()
        p.wait(timeout=1)
        out, err = p.communicate()
        self.assertEqual((p.returncode, out, err), (0, b'', b''))
        self.assertFalse(self.status.exists())

    def test_readonly_io_and_global_lock_do_not_block(self):
        self.notify()
        before = self.status.read_bytes()
        self.status.parent.chmod(0o500)
        try:
            self.notify('UserPromptSubmit')
            self.assertEqual(self.status.read_bytes(), before)
        finally:
            self.status.parent.chmod(0o700)
        with (self.state / 'state.lock').open('w') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            self.notify('UserPromptSubmit')
            self.assertEqual(json.loads(self.status.read_text())['seq'], 2)
        with (self.status.parent / (self.sid + '.lock')).open('w') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            self.notify()
            self.assertEqual(json.loads(self.status.read_text())['seq'], 2)

    def test_atomic_concurrent_publish(self):
        def notify_ready(event='Stop'):
            # This test measures atomic publication, not the hook's 25 ms stdin deadline.
            # subprocess.run(input=...) writes after spawning; the busy reader and worker
            # threads can delay that write/EOF and legitimately discard the old snapshot.
            # Give each worker its own already-written, seekable input in this fixture.
            # The ordinary notify path and its incomplete-stdin regressions stay unchanged.
            env = dict(self.env, VIBETERM_SESSION_ID=self.sid)
            with tempfile.TemporaryFile(dir=self.root) as stdin:
                stdin.write(b'{}')
                stdin.seek(0)
                result = subprocess.run([str(HOST), 'notify', '--agent', 'claude', '--event', event],
                                        stdin=stdin, env=env, capture_output=True, timeout=5)
            self.assertEqual((result.returncode, result.stdout, result.stderr), (0, b'', b''))

        notify_ready()
        with self.status.open('rb') as old:
            original = old.read()
            notify_ready('UserPromptSubmit')
            old.seek(0)
            self.assertEqual(old.read(), original)  # inode was replaced, never rewritten
        seq = 2
        with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
            work = [pool.submit(notify_ready, 'PostToolUse') for _ in range(40)]
            while not all(f.done() for f in work):
                value = json.loads(self.status.read_text())
                self.assertGreaterEqual(value['seq'], seq)
                seq = value['seq']
            for future in work: future.result()
        self.assertGreater(json.loads(self.status.read_text())['seq'], 2)
        self.assertFalse(list(self.status.parent.glob('*.tmp-*')))

    def test_counter_survives_missing_or_corrupt_snapshot(self):
        self.notify()
        self.status.unlink()
        self.notify()
        self.assertEqual(json.loads(self.status.read_text())['seq'], 2)
        self.status.write_text('broken')
        self.notify()
        self.assertEqual(json.loads(self.status.read_text())['seq'], 3)

    def test_exact_stdin_limit(self):
        env = dict(self.env, VIBETERM_SESSION_ID=self.sid)
        data = b'{"padding":"' + b'x' * (65536 - 14) + b'"}'
        self.assertEqual(len(data), 65536)
        r = self.run_host(['notify', '--agent', 'claude', '--event', 'Stop'], data, env)
        self.assertEqual((r.returncode, r.stdout, r.stderr), (0, b'', b''))
        before = json.loads(self.status.read_text())['seq']
        r = self.run_host(['notify', '--agent', 'claude', '--event', 'Stop'], data + b' ', env)
        self.assertEqual((r.returncode, r.stdout, r.stderr), (0, b'', b''))
        self.assertFalse(self.status.exists())
        self.notify('Stop')
        self.assertGreater(json.loads(self.status.read_text())['seq'], before)

    def test_symlink_and_fifo_status_do_not_escape_or_hang(self):
        self.state.mkdir()
        target = self.root / 'outside'; target.mkdir()
        (self.state / 'status').symlink_to(target, target_is_directory=True)
        self.notify()
        self.assertFalse(list(target.iterdir()))
        (self.state / 'status').unlink()
        (self.state / 'status').mkdir()
        os.mkfifo(self.status)
        self.notify()
        self.assertTrue(self.status.is_file())  # atomic replacement; never opens FIFO to write

    def test_real_dialog_screens_count_as_waiting(self):
        # Screens captured from Claude Code 2.1.287 / Codex 0.160 at phone width (49 columns).
        self.create()
        self.notify('PermissionRequest')
        for fixture in sorted((REPO / 'mac/tests/fixtures').glob('*_49.txt')):
            self.env['FAKE_SCREEN'] = fixture.read_text().replace('\n', '\\n')
            self.assertEqual(self.listed().get('activity'), 'waiting', fixture.name)
        # Narrow screen (large type): Codex's footer wraps.
        self.env['FAKE_SCREEN'] = ' Would you like to run the following command?\\n› 1. Yes, proceed (y)\\n  2. No (esc)\\n  Press enter to confirm or esc to\\n  cancel'
        self.assertEqual(self.listed().get('activity'), 'waiting', 'wrapped footer')
        self.env['FAKE_SCREEN'] = '❯ 1. Yes\\nEnter to select · ↑/↓ to\\nnavigate · Esc to\\ncancel'
        self.assertEqual(self.listed().get('activity'), 'waiting', 'footer wrapped twice')
        self.env['FAKE_SCREEN'] = '› 1. Yes, proceed (y)\\nPress enter to\\nconfirm or esc to cancel'
        self.assertEqual(self.listed().get('activity'), 'waiting', 'opening phrase wraps')
        # A long question: four options with descriptions, cursor far above the footer.
        options = ''.join('  %d. Option %d\\n     ' % (i, i) + 'detail line\\n     ' * 4 for i in range(2, 9))
        self.env['FAKE_SCREEN'] = ' Which one?\\n❯ 1. Option 1\\n     detail\\n' + options + 'Enter to select · ↑/↓ to navigate · Esc to cancel'
        self.assertEqual(self.listed().get('activity'), 'waiting', 'cursor far above the footer')
        del self.env['FAKE_SCREEN']

    def test_subagent_tool_does_not_clear_waiting(self):
        self.create()
        self.notify('PermissionRequest')
        self.notify('PostToolUse', payload={'agent_id': 'sub-1', 'tool_name': 'Read'})
        self.assertEqual(json.loads(self.status.read_text())['activity'], 'waiting')
        self.notify('PermissionRequest', payload={'agent_id': 'sub-1'})
        self.assertEqual(json.loads(self.status.read_text())['activity'], 'waiting')
        self.notify('PostToolUse')
        self.assertEqual(json.loads(self.status.read_text())['activity'], 'working')
        self.notify('Stop', payload={'agent_id': 'sub-1'})
        self.assertEqual(json.loads(self.status.read_text())['activity'], 'working')

    def test_conversation_switch_clears_done_but_compact_preserves_it(self):
        self.create()
        self.notify('Stop')
        for source in ('compact', 'unknown', None):
            self.notify('SessionStart', payload={'source': source})
            self.assertEqual(self.listed()['activity'], 'done')
        self.notify('SessionStart', payload={'source': 'clear', 'agent_id': 'sub-1'})
        self.assertEqual(self.listed()['activity'], 'done')
        seq = 1
        for source in ('clear', 'resume', 'startup', 'fork'):
            self.notify('SessionStart', payload={'source': source})
            self.assertFalse(self.status.exists())
            self.assertNotIn('activity', self.listed())
            self.notify('UserPromptSubmit')
            seq += 1
            self.assertEqual(json.loads(self.status.read_text())['seq'], seq)
        self.rpc('close', {'id': self.sid, 'confirm_number': 1})
        self.notify('SessionStart', payload={'source': 'clear'})
        self.notify('Stop')
        self.assertFalse(self.status.exists(), 'reset must not unretire a closed UUID')

    def test_codex_session_start_and_question(self):
        # Codex 0.163 (measured): SessionStart arrives with the first prompt of a new (also /new),
        # cleared, resumed or forked conversation; its compaction sends no SessionStart.
        self.create('codex')
        self.notify('Stop', agent='codex')
        for source in ('compact', 'unknown', None):
            self.notify('SessionStart', agent='codex', payload={'source': source})
            self.assertEqual(self.listed()['activity'], 'done')
        seq = 1
        for source in ('startup', 'clear', 'resume', 'fork'):
            self.notify('SessionStart', agent='codex', payload={'source': source})
            self.assertFalse(self.status.exists(), source)
            self.notify('UserPromptSubmit', agent='codex')
            seq += 1
            self.assertEqual(json.loads(self.status.read_text())['seq'], seq)
        # request_user_input's PreToolUse opens its question dialog; other tools change nothing.
        self.notify('PreToolUse', agent='codex', payload={'tool_name': 'update_plan', 'tool_input': {}})
        self.assertEqual(json.loads(self.status.read_text())['activity'], 'working')
        self.notify('PreToolUse', agent='codex', payload={'tool_name': 'request_user_input', 'tool_input': {'questions': []}})
        record = json.loads(self.status.read_text())
        self.assertEqual((record['activity'], record['reason'], record['source']), ('waiting', 'question', 'codex:PreToolUse:request_user_input'))
        # Claude's PreToolUse is not subscribed and never means a question.
        self.notify('PreToolUse', agent='claude', payload={'tool_name': 'request_user_input'})
        self.assertEqual(json.loads(self.status.read_text())['reason'], 'question')
        self.env['FAKE_SCREEN'] = (REPO / 'mac/tests/fixtures/codex_question_49.txt').read_text().replace('\n', '\\n')
        listed = self.listed()
        self.assertEqual((listed['activity'], listed['activity_reason']), ('waiting', 'question'))
        # Answered (the dialog gone): not waiting; PostToolUse brings working back.
        self.env['FAKE_SCREEN'] = '› Ask Codex to do anything\\n  gpt-6 high · /tmp'
        self.assertNotIn('activity', self.listed())
        self.notify('PostToolUse', agent='codex', payload={'tool_name': 'request_user_input'})
        self.assertEqual(self.listed()['activity'], 'working')
        del self.env['FAKE_SCREEN']

    def test_list_merge_stale_corrupt_and_cross_session(self):
        self.create()
        self.notify('Notification', payload={'notification_type': 'permission_prompt'})
        valid = json.loads(self.status.read_text())
        listed = self.listed()
        self.assertEqual((listed['state'], listed['activity'], listed['activity_reason']), ('running', 'waiting', 'permission'))
        self.assertEqual(listed['activity_at'], valid['at'])
        cases = [dict(valid, at='2000-01-01T00:00:00Z'), dict(valid, session_id=str(uuid.uuid4())),
                 dict(valid, agent='codex'), dict(valid, v=2), dict(valid, activity='guess'), dict(valid, seq=0)]
        for value in cases:
            self.status.write_text(json.dumps(value))
            self.assertNotIn('activity', self.listed())
        for data in ('broken', 'x'*4097):
            self.status.write_text(data)
            self.assertNotIn('activity', self.listed())
        self.status.write_text(json.dumps(valid))
        # No hook fires on a denied permission or while an approved tool runs: "waiting" is only
        # reported while the dialog is on screen.
        for screen in ('  Interrupted · What should Claude do instead?\\n❯ ', 'compiling…', '',
                       '  Interrupted · What should Claude do instead?\\n❯ 解释 Esc to cancel',
                       'output: press Esc to cancel the build\\n❯ ',
                       '❯ 1. build step\\nEsc to cancel this build',
                       '❯ No, exit is just example text\\nEnter to confirm · Esc to cancel',
                       ' 1. Install deps\\n 2. Run tests\\n Esc to cancel · Tab to amend\\n❯ ',
                       ' Do you want to proceed?\\n ❯ 1. Yes\\n   2. No\\n Esc to cancel\\n\\n x\\n y\\n z\\n ❯ next prompt',
                       # Two typed lines in Claude's input box: border and mode line follow.
                       '────\\n❯ 1. 解释以下提示\\n  Esc to cancel\\n────\\n  ⏸ manual mode on · ? for shortcuts',
                       # Codex input box: its status line follows.
                       '› 1. explain\\n  Press enter to confirm\\n  GPT-6-Astra high fast · ~/proj'):
            self.env['FAKE_SCREEN'] = screen
            self.assertNotIn('activity', self.listed(), screen)
        self.env['FAKE_SCREEN'] = ' Accessing workspace:\\n ❯ No, exit\\n   Yes, I trust this folder\\n Enter to confirm · Esc to cancel'
        self.assertEqual(self.listed()['activity'], 'waiting')
        self.env['FAKE_SCREEN'] = ' Would you like to run the following command?\\n› 1. Yes, proceed (y)\\n  2. No (esc)\\n  Press enter to confirm or esc to cancel'
        self.assertEqual(self.listed()['activity'], 'waiting')
        del self.env['FAKE_SCREEN']
        self.notify('Stop')
        self.env['FAKE_SCREEN'] = 'compiling…'
        self.assertEqual(self.listed()['activity'], 'done', 'only waiting needs the dialog on screen')
        del self.env['FAKE_SCREEN']
        self.status.write_text(json.dumps(valid))
        self.env['FAKE_PANE_DEAD'] = '1'
        self.assertNotIn('activity', self.listed())

    def test_waiting_batch_isolated_bounded_and_readonly(self):
        self.create()
        self.notify('PermissionRequest')
        metadata = self.state / 'sessions.json'
        data = json.loads(metadata.read_text())
        first = data['sessions'][0]
        second_id = str(uuid.uuid4())
        second = dict(first, id=second_id, number=2, tmux_name='vt-' + second_id.replace('-', ''))
        data['sessions'].append(second)
        data['next_number'] = 3
        metadata.write_text(json.dumps(data))
        self.notify('PermissionRequest', sid=second_id)
        self.env['FAKE_PANES'] = '\n'.join('123\t%s\t123\t%s\t0\t0\t%%%d\t0\t120x40' %
            (s['tmux_name'], os.getpid(), i + 8) for i, s in enumerate(data['sessions']))
        self.env['FAKE_SCREENS'] = json.dumps({'%8': 'working…', '%9': '❯ 1. Yes\nEsc to cancel · Tab to amend'})
        calls = self.root / 'tmux-calls'
        calls.write_text('')
        sessions = self.rpc('list')['sessions']
        self.assertNotIn('activity', sessions[0])
        self.assertEqual(sessions[1]['activity'], 'waiting')
        recorded = [json.loads(line) for line in calls.read_text().splitlines()]
        self.assertEqual(len(recorded), 2)  # list-panes + a single batch for both screens
        self.assertEqual(recorded[1].count('capture-pane'), 2)
        self.assertIn('%8', recorded[1])
        self.assertIn('%9', recorded[1])
        for mode in ('CAPTURE_PARTIAL', 'CAPTURE_FAIL', 'CAPTURE_HANG', 'CAPTURE_WRONG_ID'):
            self.env[mode] = '1'
            started = time.monotonic()
            self.assertTrue(all('activity' not in s for s in self.rpc('list')['sessions']), mode)
            self.assertLess(time.monotonic() - started, 3, mode)
            del self.env[mode]
        self.notify('Stop')
        self.notify('Stop', sid=second_id)
        calls.write_text('')
        self.assertTrue(all(s['activity'] == 'done' for s in self.rpc('list')['sessions']))
        self.assertEqual(len(calls.read_text().splitlines()), 1)

    def test_pane_start_filters_old_status_even_when_metadata_is_older(self):
        self.create()
        self.notify()
        metadata = self.state / 'sessions.json'
        data = json.loads(metadata.read_text())
        data['sessions'][0]['created_at'] = '1990-01-01T00:00:00Z'
        metadata.write_text(json.dumps(data))
        value = json.loads(self.status.read_text())
        value['at'] = '2000-01-01T00:00:00Z'
        self.status.write_text(json.dumps(value))
        self.assertNotIn('activity', self.listed())

    # Lock-screen alerts (helper 0.16.6, mac/Sources/VibeHostCore/Push.swift): a local mock relay.
    def relay(self, statuses=None):
        import http.server, threading
        received, lock = [], threading.Lock()
        class Handler(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers['content-length'])))
                with lock: received.append(body)
                code = (statuses or {}).get(body.get('token'), 200)
                self.send_response(code); self.send_header('content-type', 'application/json'); self.end_headers()
                self.wfile.write(json.dumps({'ok': code == 200}).encode())
            def log_message(self, *args): pass
        server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        self.env.update(VIBETERM_PUSH_URL='http://127.0.0.1:%d/v1/notify' % server.server_address[1],
                        VIBETERM_PUSH_GRACE_MS='0', VIBETERM_PUSH_COOLDOWN_MS='0')
        return received

    def wait_for(self, received, count):
        """Until `count` requests arrived (at most 10 s), then a moment for any extra one."""
        deadline = time.time() + 10
        while len(received) < count and time.time() < deadline: time.sleep(0.05)
        time.sleep(0.5)
        return list(received)

    def quiet(self, received, seconds=2.0):
        """What arrived while nothing more should (push-send has no grace in these tests)."""
        time.sleep(seconds)
        return list(received)

    TOKEN = 'ab' * 32

    def register(self, token=None, device=None, labels=True):
        params = {'device_id': device or str(uuid.uuid4()), 'token': token or self.TOKEN, 'topic': 'com.example.kite',
                  'env': 'sandbox', 'show_labels': labels, 'locale': 'zh-Hans'}
        return self.rpc('push_register', params), params['device_id']

    def test_push_registration_validation_and_storage(self):
        file = self.state / 'push/devices.json'
        for bad in ({'token': 'AB' * 32}, {'token': 'ab' * 31 + 'a'}, {'token': 'ab' * 20}, {'topic': 'nodots'},
                    {'env': 'staging'}, {'device_id': 'x'}, {'show_labels': 1}):
            params = dict({'device_id': str(uuid.uuid4()), 'token': self.TOKEN, 'topic': 'com.example.kite', 'env': 'sandbox'}, **bad)
            result = self.run_host(['rpc'], json.dumps({'v': 1, 'op': 'push_register', 'params': params}).encode())
            self.assertEqual(json.loads(result.stdout)['error']['code'], 'bad_request', bad)
        self.assertFalse(file.exists())
        value, device = self.register()
        self.assertEqual(value, {'registered': True, 'devices': 1})
        self.assertEqual(file.stat().st_mode & 0o777, 0o600)
        self.assertEqual(file.parent.stat().st_mode & 0o777, 0o700)
        before = file.read_bytes()
        self.register(device=device)  # every connect: no rewrite
        self.assertEqual(file.read_bytes(), before)
        status = self.rpc('push_status', {'device_id': device})
        self.assertTrue(status['registered'])
        self.assertNotIn(self.TOKEN, json.dumps(status))
        self.assertEqual(status['devices'][0]['device_id'], device)
        # The same token under a new device id replaces the old entry; at most eight phones.
        self.register(device=str(uuid.uuid4()))
        self.assertEqual(len(self.rpc('push_status')['devices']), 1)
        for i in range(10): self.register(token='%02x' % i * 32)
        self.assertEqual(len(self.rpc('push_status')['devices']), 8)
        for d in self.rpc('push_status')['devices']:
            self.assertTrue(self.rpc('push_unregister', {'device_id': d['device_id']})['unregistered'])
        self.assertFalse(file.exists())
        self.assertFalse(self.rpc('push_unregister', {'device_id': device})['unregistered'])

    def test_usage_alert_only_accepts_this_test_and_never_replays_it(self):
        second = 'ef' * 32
        statuses = {self.TOKEN: 410, second: 503}
        received = self.relay(statuses)
        host = self.rpc('hello')['host_id']
        for token in statuses:
            self.rpc('push_register', dict(device_id=str(uuid.uuid4()), token=token, brief_key=self.BRIEF_KEY,
                                          topic='com.example.kite', env='sandbox'))
        root = self.state / 'usage'
        root.mkdir(mode=0o700, parents=True, exist_ok=True)
        journal = root / 'state.json'
        pending = dict(id='ordinary', at=time.time(), title='Fixture', body='Queued notice', urgent=True, done=False, delivered=[])
        original = json.dumps({'outbox': [pending]})
        journal.write_text(original)
        packet = {'v': 1, 'op': 'usage_manager', 'params': {'action': 'test', 'host_id': host}}
        result = json.loads(self.run_host(['rpc'], json.dumps(packet).encode()).stdout)
        self.assertEqual(result.get('error', {}).get('code'), 'usage_push')
        self.assertEqual(len(received), 2)
        self.assertEqual(journal.read_text(), original)
        self.assertEqual(self.rpc('usage_manager', dict(action='history'))['events'], [])
        statuses[second] = 200
        answer = self.rpc('usage_manager', packet['params'])
        self.assertEqual(answer['health']['receivers'], 1)
        self.assertEqual(len(received), 3)
        self.assertTrue(all(p['kind'] == 'done' for p in received))
        self.assertEqual(journal.read_text(), original)
        self.assertEqual(len(self.rpc('usage_manager', dict(action='history'))['events']), 1)

    def test_tool_alerts_retry_each_phone_and_skip_unconfigured_services(self):
        import datetime
        second = 'ef'*32
        statuses = {second:503}
        received = self.relay(statuses)
        self.create()
        for token in [self.TOKEN,second]:
            self.rpc('push_register',dict(device_id=str(uuid.uuid4()),token=token,
                     topic='com.example.kite',env='sandbox',tool_alerts=True))
        root = self.home / '.local/state/kite-tools'
        root.mkdir(mode=0o700,parents=True)
        for item in ['enabled-v1','versions.py']:
            (root/item).touch(mode=0o600)
        cli = self.home/'bin/kite-tools'
        cli.parent.mkdir(exist_ok=True)
        cli.touch(mode=0o700)
        now = int(time.time())
        def poll(n):
            env = dict(self.env,VIBETERM_TEST_TOOL_TIME=str(now+n))
            subprocess.run([str(REPO/'mac/.build/debug/vibe-host-tests')],env=env,capture_output=True,check=True,timeout=8)
        poll(0)
        poll(35)
        self.assertEqual(received,[])
        stamp = datetime.datetime.fromtimestamp(now+40,datetime.timezone.utc).isoformat()
        (root/'upgrade-fleet.json').write_text(json.dumps(dict(id=str(uuid.uuid4()),action='upgrade-all',outcome='ok',at=stamp)))
        poll(40)
        self.assertEqual(len(received),2)
        statuses.clear()
        poll(80)
        poll(115)
        self.assertEqual([x['token'] for x in received].count(second),2)
        self.assertEqual([x['token'] for x in received].count(self.TOKEN),1)
        statuses[second]=503
        cli.unlink()
        poll(120)
        poll(155)
        self.assertEqual(len(received),3)
        poll(425)
        self.assertEqual(len(received),5)
        statuses.clear()
        poll(460)
        poll(495)
        self.assertEqual(len(received),6)
        self.assertEqual(received[-1]['token'],second)
        self.assertNotIn(second,(root/'alerts.json').read_text())

    def test_tool_alerts_disk_uses_two_real_readings_and_a_consistent_threshold(self):
        received = self.relay()
        self.create()
        _, device = self.register()
        self.rpc('push_register',dict(device_id=device,token=self.TOKEN,topic='com.example.kite',
                                       env='sandbox',tool_alerts=True,brief_key=self.BRIEF_KEY))
        root = self.home / '.local/state/kite-tools'
        root.mkdir(mode=0o700, parents=True)
        for item in ['enabled-v1','versions.py']:
            (root/item).touch(mode=0o600)
        cli = self.home / 'bin/kite-tools'
        cli.parent.mkdir(exist_ok=True)
        cli.touch(mode=0o700)
        now = int(time.time())
        def poll(n, free):
            env = dict(self.env, VIBETERM_TEST_TOOL_TIME=str(now+n), VIBETERM_TEST_FREE=str(free))
            subprocess.run([str(REPO/'mac/.build/debug/vibe-host-tests')],env=env,capture_output=True,check=True,timeout=8)
        poll(0, 40_000_000_000)
        poll(121, 40_000_000_000)
        poll(130, 14_000_000_000)
        poll(260, -1)
        poll(270, 39_999_999_999)
        poll(389, 39_999_999_999)
        self.assertEqual(received, [])
        poll(391, 39_999_999_999)
        self.assertEqual(len(received), 1)
        self.assertNotIn('磁盘', json.dumps(received[0], ensure_ascii=False))
        opened = subprocess.run([str(REPO/'mac/.build/debug/vibe-host-tests'),'',received[0]['enc']],
                                env={'VIBETERM_TEST_OPEN_ENC_KEY':self.BRIEF_KEY},
                                capture_output=True,check=True,timeout=8)
        self.assertIn('磁盘', json.loads(opened.stdout)['body'])
        poll(520, 13_000_000_000)
        self.assertEqual(len(received), 1)

    def test_tool_alerts_say_each_step_of_a_reserve_once(self):
        received = self.relay()
        self.create()
        _, device = self.register()
        self.rpc('push_register',dict(device_id=device,token=self.TOKEN,topic='com.example.kite',
                                       env='sandbox',tool_alerts=True,brief_key=self.BRIEF_KEY))
        root = self.home / '.local/state/kite-tools'
        root.mkdir(mode=0o700, parents=True)
        for item in ['enabled-v1','versions.py']:
            (root/item).touch(mode=0o600)
        cli = self.home / 'bin/kite-tools'
        cli.parent.mkdir(exist_ok=True)
        cli.touch(mode=0o700)
        state = Path(self.env['VIBETERM_STATE_DIR'])
        (state/'disk-keep.json').write_text('{"gb":100}')
        now = int(time.time())
        def poll(n, free):
            env = dict(self.env, VIBETERM_TEST_TOOL_TIME=str(now+n), VIBETERM_TEST_FREE=str(free))
            subprocess.run([str(REPO/'mac/.build/debug/vibe-host-tests')],env=env,capture_output=True,check=True,timeout=8)
        def body(i):
            return json.loads(subprocess.run([str(REPO/'mac/.build/debug/vibe-host-tests'),'',received[i]['enc']],
                env={'VIBETERM_TEST_OPEN_ENC_KEY':self.BRIEF_KEY},capture_output=True,check=True,timeout=8).stdout)['body']
        for n in (0, 121, 250): poll(n, 70_000_000_000)      # cleaning by itself: nobody is bothered
        self.assertEqual(received, [])
        for n in (300, 421, 550): poll(n, 59_000_000_000)
        self.assertEqual(len(received), 1)
        self.assertIn('已暂停新的构建', body(0))
        for n in (600, 721, 850): poll(n, 29_000_000_000)    # worse: said although the first was said
        self.assertEqual(len(received), 2)
        self.assertIn('快满了', body(1))
        (state/'disk-guard.json').write_text('{"at":5,"services":["x.main"]}')
        for n in (900, 931, 970): poll(n, 120_000_000_000)
        self.assertEqual(len(received), 3)
        self.assertIn('x.main', body(2))

    def test_tool_alerts_opt_in_deduplication_privacy_and_recovery(self):
        import datetime
        received = self.relay()
        self.create()
        _, device = self.register()
        root = self.home / '.local/state/kite-tools'
        root.mkdir(mode=0o700, parents=True)
        (root / 'enabled-v1').touch(mode=0o600)
        (root / 'versions.py').touch(mode=0o600)
        cli = self.home / 'bin/kite-tools'
        cli.parent.mkdir(exist_ok=True)
        cli.touch(mode=0o700)
        now = int(time.time())
        tests = REPO / 'mac/.build/debug/vibe-host-tests'
        def poll(n):
            env = dict(self.env,VIBETERM_TEST_TOOL_TIME=str(now+n))
            subprocess.run([str(tests)],env=env,capture_output=True,check=True,timeout=6)
        def optimal(n, signed_in=True):
            stamp = datetime.datetime.fromtimestamp(now+n,datetime.timezone.utc).isoformat()
            for file,data in [
                    (root.parent/'agentlink/status.json',{'schema':'agentlink.status/1','context':'gui',
                        'checked_at':stamp,'overall':'ok','claude':{'logged_in':signed_in},'codex':{'logged_in':True}}),
                    (self.home/'Library/Application Support/ExitNodeGuardian/state.json',
                        {'phase':'healthy','heartbeatAt':stamp,'probe':{'ok':True}})]:
                file.parent.mkdir(parents=True,exist_ok=True)
                file.write_text(json.dumps(data))
        def operation(n, status):
            value = dict(id=str(uuid.uuid4()),action='upgrade-b',outcome=status,
                at=datetime.datetime.fromtimestamp(now+n,datetime.timezone.utc).isoformat(),extra='DO_NOT_SEND')
            (root/'upgrade-fleet.json').write_text(json.dumps(value))
        optimal(0)
        operation(0,'failed')
        poll(0)
        self.assertEqual(received,[])
        params = dict(device_id=device,token=self.TOKEN,topic='com.example.kite',env='sandbox',
                      tool_alerts=True,brief_key=self.BRIEF_KEY)
        self.rpc('push_register',params)
        self.register(token='cd'*32)
        poll(1)
        poll(35)
        self.assertEqual(len(received),1)
        self.assertEqual(received[0]['kind'],'waiting')
        self.assertNotIn('session',received[0])
        self.assertNotIn('DO_NOT_SEND',json.dumps(received))
        self.assertNotIn('upgrade-b',json.dumps(received))
        opened = subprocess.run([str(tests),'',received[0]['enc']],env={'VIBETERM_TEST_OPEN_ENC_KEY':self.BRIEF_KEY},
                                capture_output=True,check=True,timeout=8)
        self.assertIn('Mac B',json.loads(opened.stdout)['title'])
        body = lambda n: json.loads(subprocess.run([str(tests),'',received[n]['enc']],
            env={'VIBETERM_TEST_OPEN_ENC_KEY':self.BRIEF_KEY},capture_output=True,check=True,timeout=8).stdout)['body']
        # A lost login: two different samples, two minutes. One cached sample is never enough.
        optimal(40,False)
        poll(40)
        poll(300)
        self.assertEqual(len(received),1)
        optimal(310,False)
        poll(311)
        self.assertEqual(len(received),2)
        self.assertIn('Claude Code',body(1))
        # Recovery and a second loss inside the hour stay silent; after it the owner is told again.
        optimal(400)
        poll(400)
        optimal(420,False)
        poll(420)
        optimal(600,False)
        poll(600)
        self.assertEqual(len(received),2)
        optimal(4000,False)
        poll(4000)
        self.assertEqual(len(received),3)
        optimal(4100)
        poll(4100)
        # The exit guardian heals itself. Hours of short blips never interrupt.
        def guardian(n, quiet, phase="degraded", start=None):
            optimal(n)
            stamp = datetime.datetime.fromtimestamp(now+n,datetime.timezone.utc).isoformat()
            (self.home/'Library/Application Support/ExitNodeGuardian/state.json').write_text(json.dumps(
                dict(phase=phase,heartbeatAt=stamp,lastSuccessAt=(now+n-quiet)*1000,probe={'ok':False},
                     unverifiedSince=(now+start)*1000 if start is not None else None, observedAt=(now+n)*1000)))
            poll(n)
        guardian(4130,9200,'paused')
        guardian(4140,9210,'degraded',4140)
        guardian(4175,9245,'error',4140)
        self.assertEqual(len(received),3, 'time paused is not downtime')
        for n in range(4200,4801,40):
            guardian(n,n-4100,'error' if (n//40)%2 else 'degraded',4200)
        self.assertEqual(len(received),3)
        guardian(4810,710,'error',4200)
        poll(4842)
        self.assertEqual(len(received),3, 'one failing heartbeat seen twice is still one observation')
        guardian(4850,750,'error',4200)
        self.assertEqual(len(received),4)
        self.assertIn('网络出口',body(3))
        optimal(4900)
        operation(4900,'ok')
        poll(4901)
        self.assertEqual(received[-1]['kind'],'done')
        self.assertEqual(len(received),5)
        # A lost lease is actionable even if a worker never reached its finalizer.
        optimal(4940)
        operation(4940,'pending')
        poll(4941)
        self.assertEqual(len(received),5)
        poll(4972)
        poll(5010)
        self.assertEqual(len(received),6)
        self.assertEqual(received[-1]['kind'],'waiting')
        def witness(n, **rows):
            optimal(n)
            stamp = datetime.datetime.fromtimestamp(now+n,datetime.timezone.utc).isoformat()
            (root/'presence.json').write_text(json.dumps(dict(host='A',at=stamp,
                rows={'visibleA':{'state':'ok'},**{k:{'state':v} for k,v in rows.items()}})))
            poll(n)
        witness(5050,visibleB='blocked')
        witness(5300,visibleB='blocked')
        self.assertEqual(len(received),6)
        witness(5660,visibleB='blocked')
        self.assertEqual(len(received),7)
        self.assertIn('Mac B',body(6))
        # Worth knowing, not worth a notification: only the tool center shows these.
        for n in (5700,5900,6400):
            witness(n,visibleB='ok',assistant='absent',skills='absent',relay='blocked',pastJobs='warning')
        self.assertEqual(len(received),7)
        self.rpc('push_register',dict(params,tool_alerts=False))
        operation(6500,'failed')
        poll(6501)
        self.assertEqual(len(received),7)

    def test_push_registration_locale_is_optional_and_never_fails(self):
        # Latin American Spanish (numeric region), a script subtag, none, and ones that are not tags.
        for locale in ('es-419', 'zh-Hans-CN', None, 'zh Hans;', 42, ''):
            params = {'device_id': str(uuid.uuid4()), 'token': self.TOKEN, 'topic': 'com.example.kite', 'env': 'sandbox'}
            if locale is not None: params['locale'] = locale
            self.assertEqual(self.rpc('push_register', params), {'registered': True, 'devices': 1}, locale)
        self.assertNotIn('locale', (self.state / 'push/devices.json').read_text())

    def test_push_alerts_once_per_waiting_episode(self):
        received = self.relay()
        self.create()
        _, device = self.register()
        host = json.loads((self.state / 'sessions.json').read_text())['host_id']
        self.notify('UserPromptSubmit')
        self.notify('PermissionRequest', payload={'tool_name': 'Bash', 'tool_input': {'command': 'SECRET_COMMAND'}})
        got = self.wait_for(received, 1)
        self.assertEqual(len(got), 1, got)
        self.assertEqual(got[0], {'token': self.TOKEN, 'topic': 'com.example.kite', 'env': 'sandbox', 'kind': 'approval',
                                  'session': self.sid, 'mac': host, 'agent': 'claude'})
        # No sessionLabel although names are on: the title was derived from the folder (the account
        # name for a home-directory session), which is a path and never leaves the Mac.
        # Claude's own Notification for the same dialog ~6 s later: the same episode, no second alert.
        self.notify('Notification', payload={'notification_type': 'permission_prompt', 'message': 'SECRET_BODY'})
        self.assertEqual(len(self.quiet(received)), 1)
        # Answered, then a plan to review, then a question: one alert each.
        # (Each alert arrives before the dialog is answered: the sender checks the screen first.)
        self.notify('PostToolUse')
        self.notify('PermissionRequest', payload={'tool_name': 'ExitPlanMode'})
        self.wait_for(received, 2)
        self.notify('PostToolUse')
        self.notify('Notification', payload={'notification_type': 'elicitation_dialog'})
        got = self.wait_for(received, 3)
        self.assertEqual([g['kind'] for g in got], ['approval', 'plan', 'question'], got)
        self.assertNotIn('SECRET', json.dumps(got))
        # Cooldown (default 10 s): a new episode right after an alert does not alert again.
        self.env.pop('VIBETERM_PUSH_COOLDOWN_MS')
        self.notify('UserPromptSubmit'); self.notify('PermissionRequest')
        self.assertEqual(len(self.quiet(received)), 3)
        self.env['VIBETERM_PUSH_COOLDOWN_MS'] = '0'
        # idle_prompt and Stop never alert.
        self.notify('Stop')
        self.notify('Notification', payload={'notification_type': 'idle_prompt'})
        self.assertEqual(len(self.quiet(received)), 3)

    def test_push_done_only_after_a_long_turn_and_only_where_wanted(self):
        # 0.18.0: a turn that ran at least the minimum (60 s; 0.6 s here) alerts when it ends.
        received = self.relay()
        self.env['VIBETERM_PUSH_DONE_MIN_MS'] = '600'
        self.create()
        _, device = self.register()
        host = json.loads((self.state / 'sessions.json').read_text())['host_id']
        # A quick reply: read on the spot, no alert.
        self.notify('UserPromptSubmit'); self.notify('Stop')
        self.assertEqual(self.quiet(received, 1.0), [])
        # A long turn, through tools and a dialog: its start is the prompt's time.
        self.notify('UserPromptSubmit')
        time.sleep(0.4); self.notify('PostToolUse')
        time.sleep(0.4); self.notify('PostToolUse')
        self.notify('Stop')
        got = self.wait_for(received, 1)
        self.assertEqual(got, [{'token': self.TOKEN, 'topic': 'com.example.kite', 'env': 'sandbox', 'kind': 'done',
                                'session': self.sid, 'mac': host, 'agent': 'claude'}])
        # A second Stop (no new turn) and a subagent's Stop: nothing more.
        self.notify('Stop')
        self.notify('Stop', payload={'agent_id': 'sub-1'})
        self.assertEqual(len(self.quiet(received, 1.0)), 1)
        # The phone turned it off (push_register done:false): nothing; status says so.
        params = {'device_id': device, 'token': self.TOKEN, 'topic': 'com.example.kite', 'env': 'sandbox', 'done': False}
        self.rpc('push_register', params)
        self.assertFalse(self.rpc('push_status')['devices'][0]['done'])
        self.notify('UserPromptSubmit'); time.sleep(0.8); self.notify('Stop')
        self.assertEqual(len(self.quiet(received, 1.0)), 1)
        result = self.run_host(['rpc'], json.dumps({'v': 1, 'op': 'push_register', 'params': dict(params, done='yes')}).encode())
        self.assertEqual(json.loads(result.stdout)['error']['code'], 'bad_request')

    def test_push_label_only_for_a_title_someone_gave(self):
        received = self.relay()
        self.create()
        self.register()
        self.assertEqual(self.listed()['title'], "h ' quote $literal")   # derived from the home folder
        self.notify('PermissionRequest')
        got = self.wait_for(received, 1)
        self.assertEqual(len(got), 1)
        self.assertNotIn('sessionLabel', got[0])
        # Renamed (on the phone or with vibeterm rename): that name is the user's to show.
        self.rpc('rename', {'id': self.sid, 'title': 'Release notes'})
        self.notify('PostToolUse'); self.notify('PermissionRequest')
        got = self.wait_for(received, 2)
        self.assertEqual(got[1].get('sessionLabel'), 'Release notes', got)
        # A given name equal to the folder's is left out as well.
        self.rpc('rename', {'id': self.sid, 'title': "h ' quote $literal"})
        self.notify('PostToolUse'); self.notify('PermissionRequest')
        got = self.wait_for(received, 3)
        self.assertNotIn('sessionLabel', got[2])
        # Created with a title (vibeterm claude --title): sent.
        value = self.rpc('create', {'agent': 'claude', 'title': 'Docs pass'})
        self.notify('PermissionRequest', sid=value['id'])
        got = self.wait_for(received, 4)
        self.assertEqual(got[3].get('sessionLabel'), 'Docs pass', got)

    def test_push_dialog_gone_from_the_screen_sends_nothing(self):
        # Denied at the Mac during the grace (no hook fires) or approved and still running (no
        # event until PostToolUse): the snapshot still says waiting, but the screen has no dialog.
        received = self.relay()
        self.create()
        self.register()
        self.env['FAKE_SCREEN'] = '⏺ Bash(make test)\n  ⎿  Running…\n❯ \n  ? for shortcuts'
        self.notify('PermissionRequest')
        self.assertEqual(self.quiet(received), [])
        self.assertEqual(json.loads(self.status.read_text())['activity'], 'waiting')
        self.assertEqual(json.loads((self.state / 'push/devices.json').read_text()).get('sent', {}), {},
                         'no cooldown taken for an alert that was not sent')
        # The screen cannot be read (tmux failed, or another pane answers): unknown → no alert.
        del self.env['FAKE_SCREEN']
        for mode in ('CAPTURE_FAIL', 'CAPTURE_WRONG_ID'):
            self.env[mode] = '1'
            self.notify('PostToolUse'); self.notify('PermissionRequest')
            self.assertEqual(self.quiet(received, 1.5), [], mode)
            del self.env[mode]
        # The dialog on screen: the alert goes out.
        self.notify('PostToolUse'); self.notify('PermissionRequest')
        self.assertEqual(len(self.wait_for(received, 1)), 1)

    def test_push_new_dialog_after_a_denial_alerts_again(self):
        # Helper 0.16.7 (Codex review 3 of build 79): a denial fires no hook, so the next dialog's
        # hook follows a waiting snapshot from seconds ago. It must still alert; Claude's own
        # Notification for a dialog already announced must not.
        received = self.relay()
        self.create()
        self.register()
        self.notify('PermissionRequest', payload={'tool_name': 'Bash'})
        self.assertEqual(len(self.wait_for(received, 1)), 1)
        # Denied at the Mac (no hook), then a plan to review: a PermissionRequest is always a dialog of its own.
        self.notify('PermissionRequest', payload={'tool_name': 'ExitPlanMode'})
        got = self.wait_for(received, 2)
        self.assertEqual([g['kind'] for g in got], ['approval', 'plan'], got)
        record = json.loads(self.status.read_text())
        self.assertEqual(record['episode'], record['seq'])
        self.notify('Notification', payload={'notification_type': 'permission_prompt'})
        self.assertEqual(len(self.quiet(received)), 2, 'the same dialog twice: one alert')
        # Only Notifications (settings without PermissionRequest): the sender finds the dialog
        # gone (denied during the grace), so it ends the episode and the next dialog alerts.
        self.notify('PostToolUse')
        self.env['FAKE_SCREEN'] = '⏺ Bash(make test)\n  ⎿  Running…\n❯ \n  ? for shortcuts'
        self.notify('Notification', payload={'notification_type': 'permission_prompt'})
        self.assertEqual(len(self.quiet(received)), 2)
        ended_at = json.loads(self.status.read_text())['episode']
        stored = json.loads((self.state / 'push/devices.json').read_text())
        self.assertEqual(stored['ended'][self.sid]['episode'], ended_at)
        del self.env['FAKE_SCREEN']
        self.notify('Notification', payload={'notification_type': 'permission_prompt'})
        record = json.loads(self.status.read_text())
        self.assertEqual(record['episode'], record['seq'], 'a new episode after the one that ended')
        got = self.wait_for(received, 3)
        self.assertEqual(len(got), 3, got)
        # Its own later Notification (that sender alerted, so the episode goes on): nothing more.
        self.notify('Notification', payload={'notification_type': 'permission_prompt'})
        self.assertEqual(json.loads(self.status.read_text())['episode'], record['seq'])
        self.assertEqual(len(self.quiet(received)), 3)

    def test_push_codex_dialogs_each_alert(self):
        # Codex has no second hook for a dialog: an approval denied, then a question, alerts twice.
        received = self.relay()
        self.create('codex')
        self.register()
        self.notify('PermissionRequest', 'codex')
        self.wait_for(received, 1)
        self.notify('PreToolUse', 'codex', {'tool_name': 'request_user_input'})
        got = self.wait_for(received, 2)
        self.assertEqual([g['kind'] for g in got], ['approval', 'question'], got)

    def test_push_codex_question_and_labels_off(self):
        received = self.relay()
        self.create('codex')
        self.register(labels=False)
        self.notify('PreToolUse', 'codex', {'tool_name': 'request_user_input'})
        got = self.wait_for(received, 1)
        self.assertEqual(len(got), 1)
        self.assertEqual((got[0]['kind'], got[0]['agent']), ('question', 'codex'))
        self.assertNotIn('sessionLabel', got[0])

    def test_push_new_episode_does_not_validate_an_older_sender(self):
        # An approval answered during the grace, then a plan opened before the approval's sender
        # wakes: only the plan alerts (the old sender must not send "approval" for the plan's dialog,
        # nor take its cooldown). A second hook of the plan's dialog keeps the episode.
        received = self.relay()
        self.env['VIBETERM_PUSH_GRACE_MS'] = '1500'
        self.create()
        self.register()
        self.notify('PermissionRequest', payload={'tool_name': 'Bash'})
        self.notify('PostToolUse')
        self.notify('PermissionRequest', payload={'tool_name': 'ExitPlanMode'})
        record = json.loads(self.status.read_text())
        self.assertEqual((record['seq'], record['episode']), (3, 3))
        self.notify('Notification', payload={'notification_type': 'permission_prompt'})
        record = json.loads(self.status.read_text())
        self.assertEqual((record['seq'], record['episode']), (4, 3), 'the same dialog: the same episode')
        got = self.quiet(received, 3.5)
        self.assertEqual([g['kind'] for g in got], ['plan'], got)

    def test_push_answered_within_grace_or_closed_sends_nothing(self):
        received = self.relay()
        self.env['VIBETERM_PUSH_GRACE_MS'] = '700'
        self.create()
        self.register()
        self.notify('PermissionRequest')
        self.notify('PostToolUse')   # answered at the Mac before the grace ran out
        self.assertEqual(self.quiet(received, 2.5), [])
        # The session's record went (closed) before the grace ran out. (Not `close` itself: with the
        # fake tmux its pane is this test process, and close would sweep this process's session.)
        self.notify('PermissionRequest')
        store = self.state / 'sessions.json'
        value = json.loads(store.read_text()); value['sessions'] = []
        store.write_text(json.dumps(value))
        self.assertEqual(self.quiet(received, 2.5), [])

    def test_push_unregistered_token_is_dropped_and_no_devices_costs_nothing(self):
        received = self.relay({self.TOKEN: 410})
        self.create()
        self.notify('PermissionRequest')
        time.sleep(0.5)
        self.assertFalse((self.state / 'push').exists())
        self.assertEqual(received, [])
        self.notify('PostToolUse')
        self.register()
        self.notify('PermissionRequest')
        self.assertEqual(len(self.wait_for(received, 1)), 1)
        self.assertEqual(self.rpc('push_status')['devices'], [])
        self.assertFalse((self.state / 'push/devices.json').exists())

    def test_push_feature_and_cli(self):
        result = self.run_host(['push', 'status'], env=dict(self.env, VIBETERM_LANG='en'))
        self.assertEqual(result.returncode, 0)
        self.assertIn(b'No phone has lock-screen alerts on', result.stdout)
        received = self.relay({'cd' * 32: 410})
        self.register()
        self.register(token='cd' * 32)
        result = self.run_host(['push', 'test'], env=dict(self.env, VIBETERM_LANG='en'))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertEqual(sorted(r['kind'] for r in received), ['waiting', 'waiting'])
        self.assertTrue(all(set(r) == {'token', 'topic', 'env', 'kind'} for r in received), received)
        self.assertIn(b'was removed', result.stdout)
        self.assertEqual(len(self.rpc('push_status')['devices']), 1)
        self.assertEqual(self.run_host(['push', 'off']).returncode, 0)
        self.assertEqual(self.rpc('push_status')['devices'], [])

    # Session briefs (helper 0.19.0, mac/Sources/VibeHostCore/Brief.swift, docs/SESSION_BRIEF.md).
    BRIEF_KEY = 'AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8='   # bytes 0..31

    def brief(self):
        return self.listed().get('brief')

    def brief_stub(self, answer, sleep=0):
        """A stand-in for the model: records its input, folder and environment, answers `answer`."""
        path = self.root / 'brief-stub'
        quoted = answer.replace("'", "'\\''")
        self.write_script(path, """#!/bin/sh
[ "$1" = --prewarm ] && exit 0
cat "$1" > '%(r)s/stub-in.txt'
pwd -P > '%(r)s/stub-cwd.txt'
env > '%(r)s/stub-env.txt'
echo x >> '%(r)s/stub-calls.txt'
sleep %(s)s
printf '%%s' '%(a)s' > "$2"
""" % {'r': self.root, 's': sleep, 'a': quoted})
        self.env['VIBETERM_BRIEF_STUB'] = str(path)
        return path

    def stub_calls(self):
        p = self.root / 'stub-calls.txt'
        return len(p.read_text().splitlines()) if p.exists() else 0

    def wait_brief(self, check, seconds=10):
        deadline = time.time() + seconds
        while time.time() < deadline:
            b = self.brief() or {}
            if check(b): return b
            time.sleep(0.05)
        return self.brief() or {}

    def open_enc(self, enc, key=None):
        tests = REPO / 'mac/.build/debug/vibe-host-tests'
        r = subprocess.run([str(tests), self.sid, enc], env={'VIBETERM_TEST_OPEN_ENC_KEY': key or self.BRIEF_KEY},
                           capture_output=True, timeout=10)
        self.assertEqual(r.returncode, 0, r.stderr)
        return json.loads(r.stdout)

    def test_brief_prompt_tail_stale_and_clear(self):
        self.create()
        self.assertIsNone(self.brief())
        self.notify('UserPromptSubmit', payload={'prompt': '  fix   the\nlist\tpage  '})
        b = self.brief()
        self.assertEqual(b['prompt'], 'fix the list page')
        self.assertRegex(b['prompt_at'], r'^\d{4}-\d{2}-\d{2}T')
        self.assertEqual(set(b), {'prompt', 'prompt_at'})
        file = self.state / 'brief' / (self.sid + '.json')
        self.assertEqual(file.stat().st_mode & 0o777, 0o600)
        self.assertEqual(file.parent.stat().st_mode & 0o777, 0o700)
        # A short turn: the end of the agent's last message, no model.
        self.notify('Stop', payload={'last_assistant_message': 'Looking.\n\nThe list page is red now.'})
        b = self.brief()
        self.assertEqual((b['progress'], b['source'], b['stale']), ('The list page is red now.', 'tail', False))
        self.assertNotIn('needs_you', b)
        # A new prompt: the summary is stale until the next Stop; a subagent's Stop changes nothing.
        self.notify('UserPromptSubmit', payload={'prompt': '/model opus'})
        b = self.brief()
        self.assertEqual((b['prompt'], b['stale'], b['progress']), ('/model opus', True, 'The list page is red now.'))
        self.notify('Stop', payload={'agent_id': 'sub-1', 'last_assistant_message': 'sub'})
        self.assertTrue(self.brief()['stale'])
        self.notify('Stop', payload={'last_assistant_message': 'Switched.'})
        self.assertEqual((self.brief()['progress'], self.brief()['stale']), ('Switched.', False))
        # /clear: the summary goes, the instruction stays; compaction keeps both.
        self.notify('SessionStart', payload={'source': 'compact'})
        self.assertEqual(self.brief()['progress'], 'Switched.')
        self.notify('SessionStart', payload={'source': 'clear'})
        self.assertEqual(self.brief(), {'prompt': '/model opus', 'prompt_at': b['prompt_at']})
        # A prompt too large for the hook to read: no instruction (never an older one).
        self.notify('UserPromptSubmit', payload={'prompt': 'x' * 65536})
        self.assertNotIn('prompt', self.brief() or {})
        # Codex sends `prompt` too.
        self.notify('UserPromptSubmit', agent='codex', payload={'prompt': 'codex prompt', 'turn_id': 't'})
        self.assertEqual(self.brief()['prompt'], 'codex prompt')

    def test_brief_ai_summary_fallbacks_and_isolation(self):
        self.create()
        self.env.update(VIBETERM_BRIEF_MIN_MS='300', VIBETERM_PUSH_GRACE_MS='0')
        self.brief_stub('{"progress": "List page red", "needs_you": "Confirm the detail page"}')
        def turn(prompt, reply):
            self.notify('UserPromptSubmit', payload={'prompt': prompt})
            time.sleep(0.4)
            self.notify('Stop', payload={'last_assistant_message': reply})
        turn('make the tags red', 'Done with the list page. Should I change the detail page too?')
        b = self.wait_brief(lambda b: b.get('source') == 'ai')
        self.assertEqual((b['progress'], b['needs_you'], b['stale'], b['prompt']),
                         ('List page red', 'Confirm the detail page', False, 'make the tags red'))
        prompt = (self.root / 'stub-in.txt').read_text()
        self.assertIn('make the tags red', prompt)
        self.assertIn('Should I change the detail page too?', prompt)
        cwd = (self.root / 'stub-cwd.txt').read_text().strip()
        self.assertTrue(cwd.startswith(os.path.realpath(self.state / 'brief/work') + '/'), cwd)
        self.assertNotIn('VIBETERM_SESSION_ID', (self.root / 'stub-env.txt').read_text())
        self.assertEqual(os.listdir(self.state / 'brief/work'), [])
        self.assertFalse((self.state / 'brief' / (self.sid + '.last')).exists())
        self.assertEqual(json.loads((self.state / 'brief/usage.json').read_text())['count'], 1)
        log = (self.state / 'brief/usage.log').read_text()
        self.assertIn('"kind":"summary"', log)
        self.assertNotIn('red', log)
        self.assertNotIn('detail', log)
        # The previous summary goes into the next call.
        turn('and the detail page', 'Changed the detail page as well.')
        self.wait_brief(lambda b: b.get('stale') is False and b.get('prompt') == 'and the detail page')
        self.assertIn('List page red', (self.root / 'stub-in.txt').read_text())
        # A model that takes too long, or answers nonsense: the tail.
        self.env['VIBETERM_BRIEF_MODEL_MS'] = '500'
        self.brief_stub('{"progress": "late", "needs_you": null}', sleep=3)
        turn('slow one', 'First part.\n\nThe slow reply ends here.')
        b = self.wait_brief(lambda b: b.get('prompt') == 'slow one' and b.get('stale') is False)
        self.assertEqual((b['progress'], b['source']), ('The slow reply ends here.', 'tail'))
        self.assertNotIn('needs_you', b)
        self.env.pop('VIBETERM_BRIEF_MODEL_MS')
        self.brief_stub('I could not do that')
        turn('nonsense', 'Reply.\n\nNonsense fallback.')
        b = self.wait_brief(lambda b: b.get('prompt') == 'nonsense' and b.get('stale') is False)
        self.assertEqual((b['progress'], b['source']), ('Nonsense fallback.', 'tail'))
        # Off: no call at all.
        calls = self.stub_calls()
        self.assertFalse(self.rpc('brief_config', {'ai': False})['ai'])
        turn('off now', 'Reply.\n\nNo model used.')
        b = self.wait_brief(lambda b: b.get('prompt') == 'off now' and b.get('stale') is False)
        self.assertEqual((b['progress'], b['source']), ('No model used.', 'tail'))
        self.assertEqual(self.stub_calls(), calls)
        # A new prompt while the model runs: its result is not written over the new turn.
        self.rpc('brief_config', {'ai': True})
        self.brief_stub('{"progress": "stale result", "needs_you": null}', sleep=1)
        turn('first', 'Reply one.')
        time.sleep(0.3)
        self.notify('UserPromptSubmit', payload={'prompt': 'second'})
        time.sleep(2)
        b = self.brief()
        self.assertEqual((b['prompt'], b['stale']), ('second', True))
        self.assertNotEqual(b.get('progress'), 'stale result')

    def test_push_register_brief_key(self):
        file = self.state / 'push/devices.json'
        base = {'device_id': str(uuid.uuid4()), 'token': self.TOKEN, 'topic': 'com.example.kite', 'env': 'sandbox'}
        for bad in ('AAAA', 'x' * 44, 42, None, 'A' * 100):
            result = self.run_host(['rpc'], json.dumps({'v': 1, 'op': 'push_register', 'params': dict(base, brief_key=bad)}).encode())
            self.assertEqual(json.loads(result.stdout)['error']['code'], 'bad_request', bad)
        self.rpc('push_register', base)
        plain = file.read_bytes()
        self.assertNotIn(b'brief', plain)
        status = self.rpc('push_status', {'device_id': base['device_id']})
        self.assertEqual((status['brief'], status['devices'][0]['brief']), (False, False))
        self.rpc('push_register', dict(base, brief_key=self.BRIEF_KEY.replace('+', '-').replace('/', '_').rstrip('=')))
        stored = json.loads(file.read_text())['devices'][0]
        self.assertEqual(stored['brief_key'], self.BRIEF_KEY)
        self.assertEqual(file.stat().st_mode & 0o777, 0o600)
        before = file.read_bytes()
        self.rpc('push_register', dict(base, brief_key=self.BRIEF_KEY))   # every connect: no rewrite
        self.assertEqual(file.read_bytes(), before)
        status = self.rpc('push_status', {'device_id': base['device_id']})
        self.assertTrue(status['brief'] and status['devices'][0]['brief'])
        self.assertNotIn(self.BRIEF_KEY[:20], json.dumps(status))
        # "" or absent: no summaries, the key is dropped.
        self.rpc('push_register', dict(base, brief_key=''))
        self.assertNotIn(b'brief', file.read_bytes())
        self.assertFalse(self.rpc('push_status', {'device_id': base['device_id']})['brief'])

    def test_push_enc_done_and_approval(self):
        received = self.relay()
        self.env.update(VIBETERM_PUSH_DONE_MIN_MS='300', VIBETERM_BRIEF_MIN_MS='300')
        self.brief_stub('{"progress": "Tags are red", "needs_you": "Check the phone home screen"}')
        self.create()
        keyed, plain = str(uuid.uuid4()), str(uuid.uuid4())
        self.rpc('push_register', {'device_id': keyed, 'token': self.TOKEN, 'topic': 'com.example.kite', 'env': 'sandbox',
                                   'brief_key': self.BRIEF_KEY})
        other = 'cd' * 32
        self.rpc('push_register', {'device_id': plain, 'token': other, 'topic': 'com.example.kite', 'env': 'sandbox'})
        host = json.loads((self.state / 'sessions.json').read_text())['host_id']
        self.notify('UserPromptSubmit', payload={'prompt': 'make tags red'})
        time.sleep(0.4)
        self.notify('Stop', payload={'last_assistant_message': 'All tags are red. Please check the home screen.'})
        got = self.wait_for(received, 2)
        self.assertEqual(len(got), 2, got)
        by = {g['token']: g for g in got}
        base = {'topic': 'com.example.kite', 'env': 'sandbox', 'kind': 'done', 'session': self.sid, 'mac': host, 'agent': 'claude'}
        self.assertEqual(by[other], dict(base, token=other))      # no key: exactly as before
        enc = by[self.TOKEN].pop('enc')
        self.assertEqual(by[self.TOKEN], dict(base, token=self.TOKEN))
        self.assertRegex(enc, r'^[A-Za-z0-9_-]{1,1400}$')
        self.assertNotIn('red', json.dumps(got))
        opened = self.open_enc(enc)
        self.assertEqual(opened, {'v': 1, 'progress': 'Tags are red', 'needs_you': 'Check the phone home screen', 'title': "h ' quote $literal"})
        with self.assertRaises(AssertionError):
            self.open_enc(enc, key='AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=')
        # An approval: the tool and its command, encrypted; the other phone gets the generic alert.
        self.notify('UserPromptSubmit', payload={'prompt': 'push it'})
        self.notify('PermissionRequest', payload={'tool_name': 'Bash', 'tool_input': {'command': 'git push origin main'}})
        got = self.wait_for(received, 4)[2:]
        self.assertEqual(len(got), 2, got)
        by = {g['token']: g for g in got}
        self.assertNotIn('enc', by[other])
        self.assertEqual(self.open_enc(by[self.TOKEN]['enc']), {'v': 1, 'body': 'Bash: git push origin main', 'title': "h ' quote $literal"})
        self.assertNotIn('git push', json.dumps(got))
        self.assertFalse((self.state / 'brief' / (self.sid + '.wait')).exists())
        # A question (Claude's AskUserQuestion through its permission dialog): the question, encrypted.
        self.notify('PostToolUse')
        self.notify('PermissionRequest', payload={'tool_name': 'AskUserQuestion',
                                                  'tool_input': {'questions': [{'question': 'Which colour for the tags?', 'header': 'Colour'}]}})
        got = self.wait_for(received, 6)[4:]
        self.assertEqual(len(got), 2, got)
        by = {g['token']: g for g in got}
        self.assertEqual(by[self.TOKEN]['kind'], 'question')
        self.assertNotIn('enc', by[other])
        self.assertEqual(self.open_enc(by[self.TOKEN]['enc']), {'v': 1, 'body': 'Which colour for the tags?', 'title': "h ' quote $literal"})
        self.assertNotIn('colour', json.dumps(got))

    def test_close_and_gone_retire_late_hooks(self):
        for close in (True, False):
            created = self.create()
            self.notify()
            if close:
                self.rpc('close', {'id': self.sid, 'confirm_number': created['number']})
            else:
                (self.root / 'argv.json').unlink()
                self.assertEqual(self.listed()['state'], 'gone')
            self.assertFalse(self.status.exists())
            self.notify('UserPromptSubmit')
            self.assertFalse(self.status.exists())
            if not close: self.rpc('close', {'id': self.sid, 'confirm_number': created['number']})

    def test_notify_is_not_an_ssh_operation(self):
        r = self.run_host(['ssh-gate'], env=dict(self.env, SSH_ORIGINAL_COMMAND='vibe-host notify --agent claude --event Stop'))
        self.assertEqual(r.returncode, 126)
        self.assertFalse(self.state.exists())

    def test_injection_and_install_lifecycle(self):
        originals = {'.claude/settings.json': '{"hooks":{}}', '.claude/settings.local.json': '{}',
                     '.codex/config.toml': 'notify = ["user-command"]\n', '.codex/hooks.json': '{"hooks":{}}'}
        for name, content in originals.items():
            path = self.home / name
            path.parent.mkdir(exist_ok=True)
            path.write_text(content)
        self.install()
        settings = json.loads((self.share / 'claude-hooks.json').read_text())
        self.assertEqual(set(settings), {'hooks'})
        self.assertEqual((self.share / 'claude-hooks.json').stat().st_mode & 0o777, 0o644)
        self.assertTrue({'Stop', 'StopFailure', 'Interrupt'}.issubset(settings['hooks']))
        for event, groups in settings['hooks'].items():
            cmd = shlex.split(groups[0]['hooks'][0]['command'])
            self.assertEqual(cmd, [str(self.share / 'bin/vibe-host'), 'notify', '--agent', 'claude', '--event', event])
        self.assertEqual(self.rpc('hello')['hooks'], {'claude': True, 'codex': True})
        installed = self.share / 'claude-hooks.json'
        original_settings = installed.read_text()
        for broken in ({event: [] for event in settings['hooks']},
                       {event: groups for event, groups in settings['hooks'].items() if event != 'PermissionRequest'}):
            installed.write_text(json.dumps({'hooks': broken}))
            self.assertFalse(self.rpc('hello')['hooks']['claude'])
        installed.write_text(original_settings.replace('notify --agent claude --event Stop', 'notify --agent claude --event Bogus'))
        self.assertFalse(self.rpc('hello')['hooks']['claude'])
        installed.write_text(original_settings)
        args_by_agent = {}
        for agent in ('claude', 'codex', 'shell'):
            self.create(agent)
            args = json.loads((self.root / 'argv.json').read_text())
            args_by_agent[agent] = args
            if agent == 'claude':
                self.assertEqual(args[args.index('vibeterm')+1:], ['--settings', str(self.share / 'claude-hooks.json')])
                self.assertIn('exec claude "$@"', args)
            elif agent == 'codex':
                self.assertIn('exec codex --no-alt-screen "$@"', args)
                injected = args[args.index('vibeterm')+1:]
                self.assertEqual(len(injected), 12)
                # The first four keep their 0.11.3 form (Codex remembers its trust per hook).
                for i, event in enumerate(('UserPromptSubmit', 'PermissionRequest', 'PostToolUse', 'Stop', 'SessionStart', 'PreToolUse')):
                    self.assertEqual(injected[2*i], '-c')
                    matcher = 'matcher="^request_user_input$",' if event == 'PreToolUse' else ''
                    self.assertTrue(injected[2*i+1].startswith('hooks.%s=[{%shooks=[{type="command",command=' % (event, matcher)), injected[2*i+1])
                    literal = injected[2*i+1].split('command=', 1)[1][:-4]
                    cmd = shlex.split(json.loads(literal))
                    self.assertEqual(cmd, [str(self.share / 'bin/vibe-host'), 'notify', '--agent', 'codex', '--event', event])
            else:
                self.assertNotIn('--settings', args)
                self.assertNotIn('-c', args[args.index('--')+1:])
        self.assertIn('VIBETERM_STATE_DIR=' + str(self.state), args_by_agent['claude'])
        self.create('claude', login=True)
        args = json.loads((self.root / 'argv.json').read_text())
        self.assertEqual(args[args.index('vibeterm')+1:], [])
        # Remote Codex terminal login (codex login --device-auth clears auth first) is refused.
        before_login = (self.root / 'argv.json').read_bytes()
        rejected = self.run_host(['rpc'], json.dumps({'v': 1, 'op': 'create', 'params': {'agent': 'codex', 'login': True}}).encode())
        response = json.loads(rejected.stdout)
        self.assertFalse(response['ok'])
        self.assertEqual(response['error']['code'], 'auth_update_required')
        self.assertEqual((self.root / 'argv.json').read_bytes(), before_login)
        r = self.run_host(['codex', '--detach', '--cwd', str(self.home), '--', '--model', 'user model'])
        self.assertEqual(r.returncode, 0, r.stderr)
        args = json.loads((self.root / 'argv.json').read_text())
        self.assertEqual(args[-2:], ['--model', 'user model'])
        self.assertEqual(args[args.index('vibeterm')+1:-2], args_by_agent['codex'][args_by_agent['codex'].index('vibeterm')+1:])
        self.install()
        executable = self.share / 'bin/vibe-host'
        inode = executable.stat().st_ino
        backups = sorted((self.share / 'backup').iterdir())
        self.install('--no-login-item')
        self.assertEqual(executable.stat().st_ino, inode, 'identical install should preserve the executable inode')
        self.assertEqual(sorted((self.share / 'backup').iterdir()), backups, 'identical install should not accumulate backups')
        self.assertEqual(json.loads((self.home / 'login-items.json').read_text()), [str(self.share / 'vibeterm-start.command')])
        (self.root / 'argv.json').unlink()  # all fake panes gone, uninstall is safe
        self.uninstall()
        self.assertEqual(json.loads((self.home / 'login-items.json').read_text()), [])
        for name in ('claude-hooks.json', 'vibeterm-start.command', '.login-item-installed'):
            self.assertFalse((self.share / name).exists())
        for name, content in originals.items():
            self.assertEqual((self.home / name).read_text(), content)

    def test_missing_hooks_skip_injection(self):
        for agent in ('claude', 'codex'):
            self.create(agent)
            args = json.loads((self.root / 'argv.json').read_text())
            self.assertEqual(args[args.index('vibeterm')+1:], [])
        self.assertEqual(self.rpc('hello')['hooks'], {'claude': False, 'codex': False})
        (self.share / 'bin').mkdir()
        (self.share / 'bin/vibe-host').symlink_to(HOST)
        (self.share / 'claude-hooks.json').write_text('{bad')
        self.create('claude')
        args = json.loads((self.root / 'argv.json').read_text())
        self.assertEqual(args[args.index('vibeterm')+1:], [])
        self.assertEqual(self.rpc('hello')['hooks'], {'claude': False, 'codex': True})

    def test_server_probe_distinguishes_failure_from_stopped(self):
        for mode, status in (('', 'running'), ('stopped', 'stopped'), ('failed', 'failed'), ('timeout', 'timed_out')):
            self.env['SERVER_PROBE'] = mode
            started = time.monotonic()
            info = self.rpc('hello')
            self.assertLess(time.monotonic() - started, 4)
            self.assertEqual(info['server']['status'], status)
            self.assertEqual(info['server']['running'], status == 'running')
            if mode in ('failed', 'timeout'):
                self.assertEqual(info['server']['error_code'], 'tmux_failed')
                self.assertFalse(info['native_scroll'])
                calls = self.root / 'tmux-calls'
                calls.write_text('')
                for operation, params in (('create', {'agent': 'claude'}), ('create', {'agent': 'claude', 'allow_background_server': True})):
                    response = json.loads(self.run_host(['rpc'], json.dumps({'v': 1, 'op': operation, 'params': params}).encode()).stdout)
                    self.assertEqual(response['error']['code'], 'tmux_failed')
                self.assertNotEqual(self.run_host(['start']).returncode, 0)
                self.assertNotEqual(self.run_host(['stop-server']).returncode, 0)
                self.assertNotIn('start-server', calls.read_text())
                self.assertNotIn('kill-server', calls.read_text())
            else:
                self.assertNotIn('error_code', info['server'])
        self.env['SERVER_PROBE'] = 'failed'
        checks = self.rpc('doctor')['checks']
        origin = next(c for c in checks if c['id'] == 'server_origin')
        self.assertEqual(origin['status'], 'warn')
        self.assertIn('无法确认', origin['message'])
        self.assertNotIn('未运行', origin['message'])
        del self.env['SERVER_PROBE']
        (self.root / 'socket').unlink()
        self.assertEqual(self.rpc('hello')['server']['status'], 'stopped')
        (self.root / 'socket').touch()
        self.env['VIBETERM_TMUX_BIN'] = str(self.root / 'missing-tmux')
        self.assertEqual(self.rpc('hello')['server']['error_code'], 'tmux_missing')

    def test_login_item_diagnostic_codes(self):
        self.env['SERVER_PROBE'] = 'stopped'
        for recorded in (False, True):
            script = self.share / 'vibeterm-start.command'
            if recorded:
                self.write_script(script, '#!/bin/sh\nexit 0\n')
                (self.share / '.login-item-installed').write_text(str(script) + '\n')
            check = next(c for c in self.rpc('doctor')['checks'] if c['id'] == 'login_item')
            self.assertEqual(check.get('message_code'), 'login_item_recorded' if recorded else 'login_item_missing')
            self.assertEqual(check.get('message_params'), {} if recorded else {'command': 'vibeterm start'})
            self.assertEqual(check['status'], 'info' if recorded else 'warn')
            self.assertTrue(check['message'], 'old apps retain readable fallback text')

    def test_polish7_size_lifecycle_and_diagnostic_presentation(self):
        result = subprocess.run(['/usr/bin/python3', str(REPO / 'mac/tests/polish7_checks.py'), '-v'],
                                capture_output=True, timeout=90)
        self.assertEqual(result.returncode, 0, result.stdout.decode() + result.stderr.decode())

    def test_login_item_skip_and_failure_tolerance(self):
        skipped = self.install('--no-login-item')
        self.assertIn('已跳过登录项设置'.encode(), skipped.stdout)
        self.assertFalse((self.home / 'osa-calls').exists())
        self.assertFalse((self.share / '.login-item-installed').exists())
        failed = self.install(fail=True)
        self.assertIn('系统设置'.encode(), failed.stderr)
        self.assertFalse((self.share / '.login-item-installed').exists())
        self.install()
        self.assertTrue((self.share / '.login-item-installed').exists())
        self.install(fail=True)
        self.assertTrue((self.share / '.login-item-installed').exists(), 'last successful record is not a live-state assertion')
        result = self.uninstall(fail=True)
        self.assertIn('手动移除'.encode(), result.stderr)
        self.assertFalse((self.share / 'vibeterm-start.command').exists())
        # An automation consent nobody answers (SSH, unattended) cannot hold the install.
        hang = {'OSA_HANG': '1', 'OSA_IGNORE_TERM': '1', 'VIBETERM_OSASCRIPT_TIMEOUT': '2'}
        started = time.monotonic()
        hung = self.install(extra=hang)
        self.assertIn('系统设置'.encode(), hung.stderr)
        self.assertLess(time.monotonic() - started, 60)
        started = time.monotonic()
        self.uninstall(extra=hang)
        self.assertLess(time.monotonic() - started, 15)

    def test_start_command_exits_and_targets_own_window(self):
        bin_dir = self.home / '.local/bin'; bin_dir.mkdir(parents=True)
        self.write_script(bin_dir / 'vibeterm', '#!/bin/sh\n[ "$1" = start ]\n')
        r = subprocess.run(['/bin/zsh', str(REPO / 'scripts/vibeterm-start.command')],
                           env=self.env, stdin=subprocess.DEVNULL, capture_output=True, timeout=2)
        self.assertEqual(r.returncode, 0)
        self.assertFalse((self.home / 'osa-calls').exists())
        self.write_script(bin_dir / 'vibeterm', '#!/bin/sh\nexit 7\n')
        r = subprocess.run(['/bin/zsh', str(REPO / 'scripts/vibeterm-start.command')],
                           env=self.env, stdin=subprocess.DEVNULL, capture_output=True, timeout=2)
        self.assertEqual(r.returncode, 7)
        self.assertIn('vibeterm doctor'.encode(), r.stderr)
        self.assertIn('会话服务未能启动'.encode(), r.stderr)
        # 0.14.0: the customer's language, chosen as install.sh chooses it; LC_ALL=C is English.
        def failure(**lang):
            env = {k: v for k, v in self.env.items() if k not in ('VIBETERM_LANG', 'LC_ALL', 'LC_MESSAGES', 'LANG')}
            env.update(lang)
            return subprocess.run(['/bin/zsh', str(REPO / 'scripts/vibeterm-start.command')],
                                  env=env, stdin=subprocess.DEVNULL, capture_output=True, timeout=2).stderr.decode()
        self.assertEqual(failure(LANG='en_US.UTF-8'), 'The session service could not start. Run vibeterm doctor in a terminal on the Mac, follow what it says, then run vibeterm start.\n')
        self.assertTrue(failure(LANG='es_ES.UTF-8').startswith('El servicio de sesiones no se pudo iniciar.'))
        self.assertTrue(failure(LANG='zh_CN.UTF-8', VIBETERM_LANG='es').startswith('El servicio'))
        self.assertTrue(failure(LC_ALL='C', LANG='zh_CN.UTF-8').startswith('The session service'))
        self.assertTrue(failure().startswith('The session service'))
        master, slave = pty.openpty()
        process = subprocess.Popen(['/bin/zsh', str(REPO / 'scripts/vibeterm-start.command')],
            env=dict(self.env, TERM_PROGRAM='Apple_Terminal'), stdin=slave, stdout=slave, stderr=slave)
        os.close(slave)
        try:
            output = b''
            deadline = time.monotonic() + 3
            while '按回车'.encode() not in output and time.monotonic() < deadline:
                if select.select([master], [], [], 0.1)[0]: output += os.read(master, 4096)
            self.assertIn('按回车'.encode(), output)
            self.assertIsNone(process.poll(), 'interactive failure must remain readable until acknowledged')
            os.write(master, b'\n')
            self.assertEqual(process.wait(timeout=2), 7)
            self.assertFalse((self.home / 'osa-calls').exists())
        finally:
            if process.poll() is None: process.kill(); process.wait()
            os.close(master)

    def test_applescript_sources_compile_without_execution(self):
        for name in ('install.sh', 'uninstall.sh', 'vibeterm-start.command'):
            script = (REPO / 'scripts' / name).read_text()
            source = script.split("<<'APPLESCRIPT'", 1)[1].split('\n', 1)[1].split('\nAPPLESCRIPT', 1)[0]
            result = subprocess.run(['/usr/bin/osacompile', '-o', str(self.root / (name + '.scpt')), '-'],
                                    input=source.encode(), env=self.env, capture_output=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stderr.decode())


if __name__ == '__main__':
    unittest.main()
