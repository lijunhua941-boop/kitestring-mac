#!/usr/bin/env python3
"""Size cleanup fault injection and production diagnostic mapping, all in temporary homes."""
import fcntl
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest

REPO = Path(__file__).resolve().parents[2]

def prewarm(path):
    """macOS assesses a freshly written executable on its first exec (0.4-6 s observed); run each
    fixture once with an argument every fixture rejects, so the helper's own 2-second launch
    deadlines measure the fixture, not the system's first-run scan."""
    import subprocess as _sp
    try: _sp.run([str(path), '--prewarm'], capture_output=True, timeout=30)
    except Exception: pass

HOST = REPO / 'mac/.build/debug/vibe-host'


class Polish7(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='vt-polish7-')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.home = self.root / 'home'
        self.home.mkdir()
        self.state = self.root / 'state'
        self.env = dict(os.environ, VIBETERM_LANG='zh-Hans', HOME=str(self.home), VIBETERM_STATE_DIR=str(self.state),
                        VIBETERM_TMUX_SOCKET=str(self.root / 'socket'),
                        VIBETERM_TMUX_BIN=str(self.root / 'tmux'),
                        VIBETERM_AUTHORIZED_KEYS=str(self.home / '.ssh/authorized_keys'),
                        VIBETERM_OSASCRIPT='/usr/bin/true')
        (self.root / 'socket').touch()
        fake = self.root / 'tmux'
        fake.write_text('#!' + sys.executable + '''
import json, os, sys
from pathlib import Path
root = Path(os.environ['VIBETERM_TMUX_SOCKET']).parent
args = sys.argv[6:]
if args[0] == '-N': args = args[1:]
with (root / 'calls').open('a') as out: out.write(json.dumps(args) + '\\n')
mode = os.environ.get('RESET_FAULT', '')
op = args[0]
if op == 'set-hook':
    if mode == 'hooks': sys.exit(1)
    if mode == 'timeout':
        import time; time.sleep(10)
    if mode == 'absent':
        print('no server running', file=sys.stderr); sys.exit(1)
    if '-g' in args:
        (root / 'hooks').write_text('\\n'.join(args[i+2] + ' ' + args[i+3]
            for i, item in enumerate(args) if item == 'set-hook'))
elif op == 'show-options': print('off'); print('123 3.6a')
elif op == 'show-hooks':
    if (root / 'hooks').exists(): print((root / 'hooks').read_text())
    print('vibeterm-hooks-end')
    print('123\\t/dev/ttys999\\tvt-test\\t' + ('' if (root / 'cleared').exists() else 'ignore-size'))
elif op == 'list-clients':
    if mode == 'list': sys.exit(1)
    if not (root / 'cleared').exists(): print('123\\t/dev/ttys999\\tvt-test\\tignore-size')
    elif mode == 'unknown': print('123\\t/dev/ttys999\\tvt-test\\t')
elif op == 'refresh-client':
    if mode == 'flags': sys.exit(1)
    (root / 'cleared').touch()
    if mode == 'disappeared': sys.exit(1)
elif op != 'select-window': sys.exit(1)
''')
        fake.chmod(0o700); prewarm(fake)

    def test_reset_propagates_tmux_failures(self):
        for mode in ('hooks', 'list', 'flags', 'timeout'):
            with self.subTest(mode=mode):
                result = subprocess.run([HOST, 'size-reset'], env=dict(self.env, RESET_FAULT=mode),
                                        capture_output=True, timeout=12)
                self.assertNotEqual(result.returncode, 0, mode + ' failure was swallowed')
                self.assertIn('尺寸'.encode(), result.stderr)

    def test_reset_lock_timeout_and_marker_failure_are_reported(self):
        size = self.state / 'size'
        size.mkdir(parents=True)
        with (size / 'lock').open('w') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            started = time.monotonic()
            result = subprocess.run([HOST, 'size-reset'], env=self.env, capture_output=True, timeout=8)
            self.assertNotEqual(result.returncode, 0)
            self.assertGreaterEqual(time.monotonic() - started, 2.5)
            self.assertLess(time.monotonic() - started, 6)
        self.assertTrue((size / 'disabled').exists())
        self.assertFalse((self.root / 'calls').exists(), 'lock timeout must not race a sync')
        (size / 'disabled').unlink()
        (size / 'disabled').mkdir()  # Atomic marker replacement must fail, not pretend disabled.
        result = subprocess.run([HOST, 'size-reset'], env=self.env, capture_output=True, timeout=8)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.root / 'calls').exists())

    def test_reset_retries_disappeared_client_and_accepts_absent_server(self):
        result = subprocess.run([HOST, 'size-reset'], env=dict(self.env, RESET_FAULT='disappeared'),
                                capture_output=True, timeout=12)
        self.assertEqual(result.returncode, 0, result.stderr)

        calls = [json.loads(line) for line in (self.root / 'calls').read_text().splitlines()]
        self.assertGreaterEqual(sum(c[0] == 'list-clients' for c in calls), 2,
                                'must relist after a client disappears')
        self.assertLessEqual(sum(c[0] == 'list-clients' for c in calls), 4)
        result = subprocess.run([HOST, 'size-reset'], env=dict(self.env, RESET_FAULT='absent'),
                                capture_output=True, timeout=12)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_install_sync_checks_hooks_and_does_not_guess_unknown_clients(self):
        for _ in range(2):
            result = subprocess.run([HOST, 'size-sync', '--install'], env=dict(self.env, RESET_FAULT='unknown'),
                                    capture_output=True, timeout=12)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn('手机重新进入会话'.encode(), result.stderr)
        calls = [json.loads(line) for line in (self.root / 'calls').read_text().splitlines()]
        self.assertEqual(sum(c[0] == 'set-hook' for c in calls), 1, 'hooks reinstalled on stable sync')
        self.assertEqual(sum(c[0] == 'refresh-client' for c in calls), 1, 'unchanged flags recalculated')
        self.assertNotIn('ignore-size', [word for c in calls if c[0] == 'refresh-client' for word in c])
        (self.root / 'hooks').unlink()
        result = subprocess.run([HOST, 'size-sync', '--install'], env=dict(self.env, RESET_FAULT='hooks'),
                                capture_output=True, timeout=12)
        self.assertNotEqual(result.returncode, 0, 'failed hook installation must be reported')

    def lifecycle_fixture(self):
        repo = self.root / 'repo'
        scripts = repo / 'scripts'
        scripts.mkdir(parents=True)
        # The installer also ships the zsh startup files of shell sessions.
        (scripts / 'zsh').mkdir()
        for name in ('.zshenv', '.zprofile', '.zshrc', '.zlogin'):
            (scripts / 'zsh' / name).write_text((REPO / 'scripts/zsh' / name).read_text())
        for name in ('install.sh', 'uninstall.sh', 'vibeterm-start.command'):
            if os.environ.get('VT_POLISH7_BASELINE'):
                text = subprocess.check_output(['git', 'show', 'HEAD:scripts/' + name], cwd=REPO, text=True)
            else:
                text = (REPO / 'scripts' / name).read_text()
            # Sandboxed macOS denies binding Unix sockets. Substitute only the socket file
            # predicate for this shell orchestration test; PTY tests cover genuine sockets.
            (scripts / name).write_text(text.replace('[ -S ', '[ -e '))
        source = repo / 'mac/.build/release/vibe-host'
        source.parent.mkdir(parents=True)
        source.write_text('''#!/bin/sh
case "$1" in
  install) exec '@REAL_HOST@' "$@" ;;
  version) echo 0.1.0 ;;
  uninstall-check) exit 3 ;;
  size-reset) echo called >> "$VIBETERM_STATE_DIR/reset-calls"; [ "${RESET_FAIL:-0}" = 0 ] ;;
  size-sync) printf '%s\\n' "$*" >> "$VIBETERM_STATE_DIR/sync-calls" ;;
  deauthorize) touch "$VIBETERM_STATE_DIR/deauthorized" ;;
  *) exit 1 ;;
esac
''')
        # vibe-host install (0.11.0+) writes the files: the real helper runs it and installs this
        # stub (staged by install.sh as the helper) in its place.
        source.write_text(source.read_text().replace('@REAL_HOST@', str(HOST)))
        source.chmod(0o700)
        stub = self.root / 'bin'
        stub.mkdir()
        (stub / 'swift').write_text('#!/bin/sh\nexit 0\n')
        (stub / 'swift').chmod(0o700); prewarm(stub / 'swift')
        self.env['PATH'] = str(stub) + ':/usr/bin:/bin:/usr/sbin:/sbin'
        self.state.mkdir(exist_ok=True)
        return scripts

    def bind_socket(self, path):
        """A real Unix socket file: the installer (Swift, 0.11.0+) checks the type like `[ -S ]`."""
        import socket as _socket
        path = Path(path)
        if path.exists() or path.is_symlink(): path.unlink()
        server = _socket.socket(_socket.AF_UNIX, _socket.SOCK_STREAM)
        try: server.bind(str(path))
        except OSError as error: self.skipTest(f'cannot bind a Unix socket here: {error}')
        self.addCleanup(server.close)

    def test_installer_syncs_surviving_server(self):
        scripts = self.lifecycle_fixture()
        self.bind_socket(self.root / 'socket')
        result = subprocess.run(['/bin/sh', scripts / 'install.sh', '--prefix-home', self.home],
                                env=self.env, capture_output=True, timeout=10)
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = self.state / 'sync-calls'
        self.assertTrue(calls.exists(), 'installer never restored sizing for the surviving server')
        self.assertEqual(calls.read_text().splitlines(), ['size-sync --install'])
        # Match Paths when only the state directory is overridden, with no socket override.
        del self.env['VIBETERM_TMUX_SOCKET']
        (self.state / 'tmux').mkdir()
        self.bind_socket(self.state / 'tmux/vt.sock')
        result = subprocess.run(['/bin/sh', scripts / 'install.sh', '--prefix-home', self.home],
                                env=self.env, capture_output=True, timeout=10)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(calls.read_text().splitlines(), ['size-sync --install'] * 2)

    def test_uninstaller_failure_keeps_recoverable_install(self):
        scripts = self.lifecycle_fixture()
        subprocess.run(['/bin/sh', scripts / 'install.sh', '--prefix-home', self.home],
                       env=self.env, check=True, capture_output=True, timeout=10)
        def attempt():
            return subprocess.run(['/bin/sh', scripts / 'uninstall.sh', '--prefix-home', self.home,
                                   '--force-keep-sessions'], env=dict(self.env, RESET_FAIL='1'),
                                  capture_output=True, timeout=10)

        # The current installer leaves a source receipt. A helper without an
        # uninstall probe must refuse this mixed installation before any reset.
        source = self.home / '.local/share/vibeterm/.source.json'
        receipt = source.read_bytes()
        reset = self.state / 'reset-calls'
        refused = attempt()
        self.assertNotEqual(refused.returncode, 0)
        self.assertIn('卸载未完成'.encode(), refused.stderr)
        self.assertIn(b'.source.json', refused.stderr)
        self.assertEqual(source.read_bytes(), receipt)
        self.assertFalse(reset.exists())
        self.assertFalse((self.state / 'deauthorized').exists())

        # Recreate the pre-receipt layout in the temporary home. Verify the
        # legacy path actually calls size-reset and stops when it fails.
        source.unlink()
        result = attempt()
        self.assertEqual(reset.read_text().splitlines(), ['called'])
        self.assertNotEqual(result.returncode, 0, 'uninstaller ignored a failed size-reset')
        self.assertIn('卸载已取消'.encode(), result.stderr)
        for name in ('bin/vibe-host', 'tmux.conf', '.installed-by-vibeterm', 'vibeterm-start.command'):
            self.assertTrue((self.home / '.local/share/vibeterm' / name).exists(), name)
        self.assertFalse((self.state / 'deauthorized').exists(), 'failure must precede deauthorization')

    def test_mac_diagnostic_mapping_and_wire_compatibility(self):
        """Verify the CLI contract from the Mac side. The separate phone suite checks rendering."""
        rows = []
        for lang in ('en', 'es', 'zh-Hans'):
            result = subprocess.run([str(HOST), 'doctor', '--json'], env=dict(self.env, VIBETERM_LANG=lang),
                                    timeout=30, capture_output=True, text=True)
            self.assertIn(result.returncode, (0, 1))
            report = json.loads(result.stdout)
            self.assertEqual(report['v'], 1)
            self.assertEqual(report['ok'], result.returncode == 0)
            checks = report['checks']
            self.assertEqual(report['failed'], sum(x['status'] == 'fail' for x in checks))
            self.assertEqual(report['warned'], sum(x['status'] == 'warn' for x in checks))
            items = [c for c in checks if c['id'] == 'login_item']
            self.assertEqual(len(items), 1)
            self.assertTrue(items[0]['message'])
            rows.append(items[0])
        self.assertEqual(len({r['status'] for r in rows}), 1)
        self.assertEqual(len({r['message'] for r in rows}), 3)


if __name__ == '__main__':
    unittest.main()
