"""Deterministic fixtures: no real apps, machine IDs, home directories or commands."""
import http.client
import json
from pathlib import Path
import subprocess
import tempfile
import time
import unittest
from unittest.mock import Mock, patch
import uuid
import sync


def app(n):
    return dict(Version='1.0.' + str(n), Build=str(n), Hash=('%040x' % n))


class Fleet(sync.Rollout):
    def __init__(self, root, machines, manager='A'):
        self.now = self.ticks = 5000
        super().__init__(root, machines, manager, lambda: self.now, lambda: self.ticks)
        self.versions = {k: app(1) for k in 'ABC'}
        self.versions[manager] = app(2)
        self.samples = {k: dict(app=100 + i, server=200 + i, desktop=True, busy=False,
                                voice='off', boot=str(uuid.uuid4())) for i, k in enumerate('ABC')}
        self.updates = []
        self.verified = 0
        self.stopped = set()
        self.fail = None
        self.cancel = False
        self.revalidated = []

    def mh(self, label, op, *args):
        if op == 'run' and args == ('/usr/bin/true',):
            assert label == self.source
            return {}
        if op == 'version':
            if self.fail == 'missing-' + label:
                raise sync.Hold('app unavailable')
            return {'App': dict(self.versions[label], ID=sync.BUNDLE, Team=sync.TEAM, Path=str(self.path(label)))}
        if op == 'run' and args[0] == '/usr/bin/python3':
            if label in self.stopped or self.fail == 'probe-' + label:
                raise sync.Hold('probe failed')
            sample = dict(self.samples[label], version=self.versions[label]['Version'])
            if self.fail == 'helper-' + label:
                sample['version'] = '0.0'
            return {'Message': json.dumps(sample)}
        if op == 'run' and args[0] == '/usr/bin/codesign':
            self.revalidated.append(label)
            return {}
        if op == 'run' and args[-1] == sync.RESUME:
            if self.fail == 'restart':
                raise sync.Hold('resume failed')
            if label in self.stopped:
                self.samples[label]['app'] += 1
                self.stopped.remove(label)
            return {}
        if op == 'run':
            assert 'a.terminate' in args[-1] and str(self.samples[label]['app']) in args[-1]
            assert self.pending(label).exists()
            if self.fail == 'quit':
                raise sync.Hold('quit refused')
            self.stopped.add(label)
            if self.fail == 'changed':
                self.versions[self.source] = app(3)
            if self.cancel:
                raise KeyboardInterrupt()
            return {}
        assert op == 'deploy' and label in self.stopped and self.verified
        self.updates.append(label)
        if self.fail == 'before':
            raise sync.Hold('deploy failed')
        self.versions[label] = dict(self.versions[self.source])
        if self.fail == 'reply':
            raise sync.Hold('ack lost')
        if self.fail == 'server':
            self.samples[label]['server'] += 1
        if self.fail == 'desktop':
            self.samples[label]['desktop'] = False
        if self.fail == 'ignored':
            self.versions[label] = app(1)
        if self.fail == 'third':
            self.versions[label] = app(3)
        return {}

    def check_source(self, src):
        self.verified += 1
        if self.fail == 'signature':
            raise sync.Hold('bad signature')

    def step(self, seconds=300):
        self.now += seconds
        self.ticks += seconds
        self.result = {label: 'not verified' for label in 'ABC'}
        return self.run()


class TestSync(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.ids = {k: dict(id=str(uuid.uuid4()), home='/Users/test' + k) for k in 'ABC'}
        self.f = Fleet(self.root, self.ids)
        no_sleep = patch.object(sync.time, 'sleep')
        no_sleep.start()
        self.addCleanup(no_sleep.stop)
        blocked = patch.object(subprocess, 'run', side_effect=AssertionError('unexpected command'))
        blocked.start()
        self.addCleanup(blocked.stop)
        self.blocked = blocked

    def observe(self, n=6):
        for i in range(n):
            self.assertEqual(self.f.step(), 0, (i, self.f.result))

    def test_one_target_per_stable_window(self):
        self.observe()
        self.assertEqual(self.f.updates, [])
        self.observe()
        self.assertEqual(self.f.updates, ['C'])
        self.observe(2)
        self.assertEqual(self.f.updates, ['C', 'B'])
        self.observe(4)
        self.assertEqual(self.f.result['C'], 'current')
        self.assertEqual(self.f.verified, 2)

    def test_c_handover_a_last(self):
        self.f = Fleet(self.root, self.ids, 'C')
        self.observe(7)
        self.assertEqual(self.f.updates, ['B'])
        self.observe(7)
        self.assertEqual(self.f.updates, ['B', 'A'])

    def test_current_only_checks_versions(self):
        self.f.versions = dict.fromkeys('ABC', app(2))
        self.f.fail = 'probe-A'
        self.observe(10)
        self.assertEqual(self.f.verified, 0)

    def test_same_build_split_or_newer_stops_all(self):
        for version in [app(5), dict(app(2), Hash='f' * 40)]:
            self.f.versions['B'] = version
            self.assertEqual(self.f.step(), 1)
        self.assertEqual(self.f.updates, [])

    def test_gap_reboot_clock_and_pid_change_invalidate_evidence(self):
        self.observe()
        self.assertEqual(self.f.step(600), 0)
        self.observe(5)
        self.f.ticks = 0
        self.observe()
        self.f.now += 120
        self.observe()
        self.f.samples['A']['server'] += 1
        self.observe()
        self.assertEqual(self.f.updates, [])

    def test_failure_or_busy_does_not_quit(self):
        for failure in ['signature', 'probe-A', 'probe-C', 'helper-C', 'busy']:
            self.f.fail = None
            self.observe()
            self.f.fail = failure
            self.f.samples['C']['busy'] = failure == 'busy'
            self.assertEqual(self.f.step(), 1, failure)
            self.assertFalse(self.f.pending('C').exists())
        self.assertEqual(self.f.updates, [])
        self.assertEqual(self.f.stopped, set())

    def test_first_target_failure_prevents_second(self):
        self.observe(7)
        self.observe()
        self.f.fail = 'probe-C'
        self.assertEqual(self.f.step(), 1)
        self.f.fail = None
        self.observe()
        self.assertEqual(self.f.updates, ['C'])

    def test_ambiguous_deploy_resumes_once_and_does_not_repeat(self):
        self.observe()
        self.f.fail = 'reply'
        self.assertEqual(self.f.step(), 1)
        self.assertFalse(self.f.stopped)
        self.f.fail = None
        self.observe()
        self.assertEqual(self.f.updates, ['C'])

    def test_failures_during_quit_or_copy_preserve_prior_version(self):
        for failure in ['changed', 'before', 'ignored']:
            self.f = Fleet(self.root, self.ids)
            self.f.backoff('C').unlink(missing_ok=True)  # independent failure scenarios
            self.observe()
            self.f.fail = failure
            self.assertEqual(self.f.step(), 1)
            self.assertEqual(self.f.versions['C'], app(1))
            self.assertFalse(self.f.stopped)
            self.assertFalse(self.f.pending('C').exists())

    def test_late_quit_must_not_acknowledge_the_old_process(self):
        self.observe()
        self.f.fail = 'quit'
        self.assertEqual(self.f.step(), 1)
        self.assertTrue(self.f.pending('C').exists())
        self.assertEqual(self.f.step(), 1)
        self.f.stopped.add('C')
        self.f.fail = None
        self.observe(1)
        self.assertFalse(self.f.pending('C').exists())
        self.assertFalse(self.f.stopped)
        self.assertFalse(self.f.updates)

    def test_changed_while_packing_reopens_verified_install_and_holds(self):
        self.observe()
        self.f.fail = 'third'
        self.assertEqual(self.f.step(), 1)
        self.assertEqual(self.f.revalidated, ['C'])
        self.assertFalse(self.f.stopped)
        self.assertTrue(self.f.pending('C').exists())
        self.assertEqual(self.f.step(), 1)
        self.assertEqual(self.f.updates, ['C'])

    def test_interrupt_still_runs_finally(self):
        self.observe()
        self.f.cancel = True
        with self.assertRaises(KeyboardInterrupt):
            self.f.step()
        self.assertFalse(self.f.stopped)
        self.assertFalse(self.f.updates)
        self.assertFalse(self.f.pending('C').exists())

    def test_marker_survives_lost_response_and_script_restart(self):
        self.observe()
        self.f.fail = 'restart'
        self.assertEqual(self.f.step(), 1)
        self.assertTrue(self.f.pending('C').exists())
        self.assertEqual(self.f.stopped, {'C'})
        self.f.fail = None
        self.observe(1)
        self.assertFalse(self.f.stopped)
        self.assertFalse(self.f.pending('C').exists())
        self.assertEqual(self.f.updates, ['C'])

    def test_interrupted_after_quit_before_copy_recovers_original(self):
        # Simulate an abrupt loss that did not execute finally.
        m = self.f.pending('B')
        sync.save(m, dict(before=app(1), desired=app(2), server=self.f.samples['B']['server'], desktop=True))
        self.f.stopped.add('B')
        self.observe(1)
        self.assertFalse(m.exists())
        self.assertFalse(self.f.stopped)
        self.assertFalse(self.f.updates)

    def test_runtime_drift_not_acknowledged(self):
        for kind in ['server', 'desktop']:
            self.f = Fleet(self.root, self.ids)
            self.f.backoff('C').unlink(missing_ok=True)  # independent failure scenarios
            self.observe()
            self.f.fail = kind
            self.assertEqual(self.f.step(), 1)
            self.assertTrue(self.f.pending('C').exists())
            self.assertEqual(self.f.step(), 1)
            self.assertEqual(self.f.updates, ['C'])
            self.f.pending('C').unlink()

    def test_old_restart_file(self):
        self.f.pending('B').touch()
        self.f.stopped.add('B')
        self.observe(1)
        self.assertFalse(self.f.stopped)

    def test_recovery_does_not_require_source_app_or_other_target(self):
        self.f.pending('C').touch()
        self.f.pending('B').touch()
        self.f.stopped = {'C', 'B'}
        self.f.fail = 'missing-C'
        self.assertEqual(self.f.step(), 1)
        self.assertEqual(self.f.stopped, {'C'})
        self.assertTrue(self.f.pending('C').exists())
        self.assertFalse(self.f.pending('B').exists())
        self.f.fail = 'missing-A'
        self.observe(1)
        self.assertFalse(self.f.stopped)
        self.assertFalse(self.f.updates)

    def test_boot_change_restarts_observation_and_allows_new_service_pid(self):
        self.observe()
        self.f.samples['A']['boot'] = str(uuid.uuid4())
        self.observe()
        self.assertFalse(self.f.updates)
        self.f.fail = 'quit'
        self.assertEqual(self.f.step(), 1)
        self.f.samples['C']['boot'] = str(uuid.uuid4())
        self.f.samples['C']['server'] += 1
        self.observe(1)
        self.assertFalse(self.f.pending('C').exists())
        self.assertFalse(self.f.updates)

    def test_backoff_for_failed_copies_but_not_a_new_build(self):
        self.observe()
        self.f.fail = 'before'
        self.assertEqual(self.f.step(), 1)
        self.observe(11)
        self.assertEqual(self.f.result['C'], 'waiting to retry')
        self.assertEqual(self.f.step(), 1)
        self.observe(23)
        self.assertEqual(self.f.updates, ['C', 'C'])
        self.assertEqual(self.f.step(), 1)
        self.f.versions['A'] = app(3)
        self.f.fail = None
        self.observe(7)
        self.assertEqual(self.f.versions['C'], app(3))
        self.assertFalse(self.f.backoff('C').exists())

    def test_dictation_unknown_or_busy_is_not_idle(self):
        for work in ('busy', 'unknown'):
            self.observe()
            self.f.samples['C']['voice'] = work
            self.assertEqual(self.f.step(), 1)
            self.assertFalse(self.f.pending('C').exists())
            self.assertFalse(self.f.backoff('C').exists())
        self.f.samples['C']['voice'] = 'idle'
        self.observe(7)
        self.assertEqual(self.f.updates, ['C'])

    def test_separate_launches_share_the_system_clock(self):
        self.blocked.stop()
        code = ("import sys;sys.path.insert(0,sys.argv[1]);import sync;"
                "print(sync.Rollout(sync.Path('.'), {}, 'A').uptime())")
        def read():
            return float(subprocess.check_output(['/usr/bin/python3', '-I', '-B', '-c', code,
                                                  str(Path(sync.__file__).parent)], timeout=12))
        before = time.clock_gettime(time.CLOCK_UPTIME_RAW)
        first = read()
        middle = time.clock_gettime(time.CLOCK_UPTIME_RAW)
        second = read()
        after = time.clock_gettime(time.CLOCK_UPTIME_RAW)
        self.assertTrue(before <= first <= middle <= second <= after and first < second)

    def test_shell_syntax_without_running_app_commands(self):
        self.blocked.stop()
        for code in [sync.QUIT.replace('EXPECTED', '234'), sync.RESUME]:
            subprocess.run(['/bin/sh', '-n'], input=code.encode(), check=True, timeout=5)

    def test_command_timeout_and_signature_arguments(self):
        with patch.object(subprocess, 'run', side_effect=subprocess.TimeoutExpired('cmd', 12)):
            with self.assertRaises(sync.Hold):
                sync.call(['/bin/false'], 12)
        r = sync.Rollout(self.root, self.ids, 'A')
        app_path = r.path('A')
        with patch('pathlib.Path.home', return_value=app_path.parent.parent), \
                patch.object(sync, 'call') as call, patch.object(r, 'version', return_value=app(2)):
            r.check_source(app(2))
            call.assert_called_once_with(['/usr/bin/codesign', '--verify', '--deep', '--strict',
                                          '-R=' + sync.REQUIREMENT, str(app_path)], 90)
            with self.assertRaises(sync.Hold):
                r.check_source(app(3))

    def test_registry(self):
        file = self.root / 'machines.json'
        sync.save(file, dict(schema=1, machines=self.ids))
        self.assertEqual(sync.read_registry(file), self.ids)
        file.chmod(0o644)
        with self.assertRaises(sync.Hold):
            sync.read_registry(file)
        self.ids['A'] = self.ids['B']
        sync.save(file, dict(schema=1, machines=self.ids))
        with self.assertRaises(sync.Hold):
            sync.read_registry(file)

    def test_probe_runs_the_actual_embedded_code(self):
        def probe(listeners, stop=False, origin='local-terminal', mismatch=False, health=None):
            conn = Mock()
            reply = conn.getresponse.return_value
            reply.status = 200
            if health is not None:
                config = self.root / 'Library/Application Support/Kitestring/Dictation/state.json'
                config.parent.mkdir(parents=True, exist_ok=True)
                config.write_text(json.dumps(dict(enabled=True, runtime='test')))
                version = self.root / 'Applications/Kitestring.app/Contents/Resources/Dictation/VERSION'
                version.parent.mkdir(parents=True, exist_ok=True)
                version.write_text('test')
                reply.read.return_value = json.dumps(health).encode()
            marker = self.root / '.local/state/vibeterm/desktop/enabled'
            marker.parent.mkdir(parents=True, exist_ok=True)
            marker.touch()
            owner = marker.parent.parent / 'service-stopped'
            if stop:
                owner.touch()
            else:
                owner.unlink(missing_ok=True)

            def command(argv, **kwargs):
                result = ''
                rc = 0
                if argv[0] == '/usr/sbin/sysctl':
                    self.assertEqual(argv[-1], 'kern.bootsessionuuid')
                    result = str(uuid.uuid4())
                elif argv[0] == '/usr/bin/pgrep':
                    if '-x' in argv:
                        result = '122'
                    else:
                        rc = 1
                elif argv[0] == '/bin/ps':
                    result = str(self.root / 'Applications/Kitestring.app/Contents/MacOS/Kitestring')
                elif argv[0] == '/usr/bin/cmp':
                    rc = int(mismatch)
                elif argv[0].endswith('/vibe-host'):
                    result = json.dumps(dict(ok=True, result=dict(helper_version='1.0.1',
                                        server=dict(status='running', running=True, pid=44, origin=origin))))
                elif argv[0] == '/usr/sbin/lsof':
                    result = ('n' + str(marker.with_name('desktop.sock')) + '\n') * listeners
                else:
                    self.fail('unexpected command')
                return subprocess.CompletedProcess(argv, rc, result.encode())

            with patch('pathlib.Path.home', return_value=self.root), patch.object(subprocess, 'run', side_effect=command), \
                    patch.object(http.client, 'HTTPConnection', return_value=conn), patch('builtins.print') as printed:
                try:
                    exec(compile(sync.PROBE, 'probe', 'exec'), {})
                except SystemExit as error:
                    self.assertEqual(error.code, 0)
                return json.loads(printed.call_args[0][0])
        self.assertEqual(probe(0), {'hold': 'listener'})
        self.assertFalse(probe(1)['busy'])
        self.assertTrue(probe(3)['busy'])
        self.assertEqual(probe(1, stop=True), {'hold': 'stopped'})
        self.assertEqual(probe(1, mismatch=True), {'hold': 'helper'})
        self.assertEqual(probe(1, origin='unknown'), {'hold': 'server'})
        self.assertEqual(probe(1, health=dict(ok=True, ready=False, busy=False)), {'hold': 'dictation'})
        for busy, expected in [(False, 'idle'), (True, 'busy'), (0, 'unknown'), (None, 'unknown')]:
            self.assertEqual(probe(1, health=dict(ok=True, ready=True, busy=busy))['voice'], expected)

    def test_entry_lock_and_wrong_source(self):
        row = dict(ID=self.ids['A']['id'], OK=True, App=dict(app(2), ID=sync.BUNDLE, Team=sync.TEAM, Path=str(self.f.path('A'))))
        state = self.root / '.local/state/kitestring-rollout'
        state.mkdir(parents=True)
        status = state / 'status.json'
        status.write_text('{')
        with patch.object(sync, 'TEAM', 'TESTTEAM00'), patch.object(sync.Path, 'home', return_value=self.root), patch.object(sync, 'read_registry', return_value=self.ids), \
             patch.object(sync, 'call', return_value=json.dumps(dict(Results=[row])).encode()) as run, patch('builtins.print'):
            self.assertEqual(sync.main(['--bad']), 2)
            self.assertEqual(sync.main([]), 2)
            with (state / '.sync.lock').open('a') as lock:
                sync.fcntl.flock(lock, sync.fcntl.LOCK_EX)
                self.assertEqual(sync.main(['--source', 'A']), 0)
                run.assert_not_called()
            self.assertEqual(sync.main(['--source', 'C']), 1)
            self.assertEqual(run.call_count, 1)
            self.assertIn('error', json.loads(status.read_bytes()))

    def test_actual_result_validation(self):
        r = sync.Rollout(self.root, self.ids, 'A')
        row = dict(ID=self.ids['A']['id'], OK=True,
                   App=dict(app(2), ID=sync.BUNDLE, Team=sync.TEAM, Path=str(r.path('A'))))
        def output(*rows):
            return patch.object(sync, 'call', return_value=json.dumps(dict(Results=rows)).encode())
        with output(row) as run:
            self.assertEqual(r.version('A'), app(2))
            self.assertEqual(run.call_args[0][0][-1], 'local')
        for bad in [(), (row, row), (dict(row, ID=self.ids['C']['id']),), (dict(row, OK=1),)]:
            with output(*bad), self.assertRaises(sync.Hold):
                r.version('A')
        for key, value in [('Hash', ''), ('Path', '/Applications/Kitestring.app'), ('Team', 'OTHER'), ('Build', '1.0')]:
            with output(dict(row, App=dict(row['App'], **{key: value}))), self.assertRaises(sync.Hold):
                r.version('A')


if __name__ == '__main__':
    unittest.main()
